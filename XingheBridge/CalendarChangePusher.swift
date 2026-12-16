import EventKit
import Foundation
import os

/// iPhone 日历变更 → 华为本机日历（单向自动同步）。
///
/// 流程：
/// 1. 监听 EKEventStoreChanged（前台实时）；BLE 心跳兜底补推（后台被唤醒时）。
/// 2. 读取一个较大的时间窗口内全部日程，整批 POST 到华为 18086。
/// 3. 华为侧全量对账：窗口内 upsert + 删除多余的同步日程。
///
/// 防回环 / 防重复：
/// - 每次成功推送后记录本批日程的“指纹”（uid + 起止时间的稳定签名）；
/// - 变更后若读到的指纹与上次一致，说明是华为写回 iOS 触发的变更，跳过；
/// - 只有指纹真正变化时才推送，避免无意义流量。
@MainActor
final class CalendarChangePusher: ObservableObject {
    static let shared = CalendarChangePusher()

    /// 华为侧 CalendarInboundServer 默认端口。
    static let defaultPort: Int = 18086
    private static let syncPath = "/v1/calendar/sync"
    private static let windowBefore: TimeInterval = 30 * 24 * 3600
    private static let windowAfter: TimeInterval = 30 * 24 * 3600
    private static let debounceSeconds: Double = 1.5

    @Published private(set) var status: String = "未开启"
    @Published private(set) var lastPushAt: Date? = nil
    @Published private(set) var lastError: String = ""
    @Published private(set) var pushedCount: Int = 0

    private let store = EKEventStore()
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "CalendarPush"
    )
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    private var changeObserver: NSObjectProtocol?
    private var debounceWork: DispatchWorkItem?
    private var started = false
    private var pushing = false
    private var pending = false

    /// 上次成功推送的日程指纹集合。存在 UserDefaults 以便重启后仍避免重复。
    private var lastFingerprint: String {
        get { UserDefaults.standard.string(forKey: "xhbrCalendarPushFingerprint") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "xhbrCalendarPushFingerprint") }
    }

    private init() {}

    // MARK: - 生命周期

    /// App 启动时调用：仅注册监听，不主动推送。
    func start() {
        guard !started else { return }
        started = true
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.schedulePush(reason: "EKEventStoreChanged") }
        }
        status = "已监听日历变更"
        logger.notice("calendar change observer installed")
    }

    /// BLE 心跳兜底：若有待推标记则重试一次。
    func heartbeatRetry() {
        guard started else { return }
        guard pending else { return }
        Task { @MainActor in
            await self.pushNow(reason: "BLE 心跳补推")
        }
    }

    // MARK: - 触发

    private func schedulePush(reason: String) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.pushNow(reason: reason)
            }
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.debounceSeconds,
            execute: work
        )
    }

    /// 立即执行一次全量对账推送（供手动按钮/心跳重试调用）。
    func pushNow(reason: String) async {
        guard !pushing else {
            pending = true
            return
        }
        guard CalendarKitWriter.currentAuthStateValue() == .authorized else {
            status = "无日历权限，跳过自动同步"
            lastError = "日历权限未授予（需要完全访问）"
            logger.notice("calendar push skipped: no full access")
            return
        }

        let settings = AppSettings.shared
        let base = settings.directBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else {
            status = "华为地址未配置"
            pending = true
            return
        }
        let defaults = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        let port = defaults.integer(forKey: ContinuitySettingsKey.calendarPushPort)
        let resolvedPort = port > 0 ? port : Self.defaultPort
        guard let url = Self.makeURL(base: base, port: resolvedPort) else {
            status = "华为推送地址无效"
            lastError = "无法构造 \(base):\(resolvedPort)\(Self.syncPath)"
            pending = true
            return
        }

        pushing = true
        defer { pushing = false }

        let result = CalendarKitWriter.readItemsForPush(
            store: store,
            before: Self.windowBefore,
            after: Self.windowAfter
        )
        guard result.ok else {
            lastError = result.message
            status = "读取本机日历失败"
            pending = true
            logger.error("calendar push read failed: \(result.message, privacy: .public)")
            return
        }

        // 指纹一致 → 变更来自华为写回，跳过（防回环 / 防重复）
        let fingerprint = Self.fingerprint(of: result.events)
        if !fingerprint.isEmpty && fingerprint == lastFingerprint {
            status = "无实质变更，跳过"
            lastError = ""
            pending = false
            return
        }

        let payload = CalendarSyncPayload(
            windowStart: Int64(Date().addingTimeInterval(-Self.windowBefore).timeIntervalSince1970 * 1000),
            windowEnd: Int64(Date().addingTimeInterval(Self.windowAfter).timeIntervalSince1970 * 1000),
            events: result.events.map { CalendarSyncEvent.from($0) }
        )
        do {
            try await post(payload, to: url, token: settings.directToken)
            lastFingerprint = fingerprint
            lastPushAt = Date()
            pushedCount += 1
            pending = false
            lastError = ""
            status = "已同步 \(result.events.count) 条到华为 · \(reason)"
            logger.notice("calendar push ok count=\(result.events.count) reason=\(reason, privacy: .public)")
        } catch {
            lastError = error.localizedDescription
            status = "推送失败，待 BLE 心跳补推"
            pending = true
            logger.error("calendar push failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 网络

    private func post(_ payload: CalendarSyncPayload, to url: URL, token: String) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))",
                         forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CalendarPushError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw CalendarPushError.http(status: http.statusCode, message: msg)
        }
        guard let decoded = try? JSONDecoder().decode(CalendarSyncResponse.self, from: data),
              decoded.ok else {
            throw CalendarPushError.rejected
        }
    }

    private static func makeURL(base: String, port: Int) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        components.port = port
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + syncPath
        return components.url
    }

    private static func fingerprint(of events: [CalendarReadItem]) -> String {
        var parts: [String] = []
        for ev in events {
            parts.append("\(ev.uid)|\(ev.start)|\(ev.end)|\(ev.title)")
        }
        parts.sort()
        return parts.joined(separator: ";")
    }
}

// MARK: - 传输模型

private struct CalendarSyncPayload: Encodable {
    let windowStart: Int64
    let windowEnd: Int64
    let events: [CalendarSyncEvent]
}

private struct CalendarSyncEvent: Encodable {
    let uid: String
    let title: String
    let start: String
    let end: String
    let location: String
    let notes: String
    let calendar: String
    let reminderMinutes: Int
    let recurrence: String

    static func from(_ item: CalendarReadItem) -> CalendarSyncEvent {
        CalendarSyncEvent(
            uid: item.uid, title: item.title, start: item.start, end: item.end,
            location: item.location, notes: item.notes, calendar: item.calendar,
            reminderMinutes: item.reminderMinutes, recurrence: item.recurrence
        )
    }
}

private struct CalendarSyncResponse: Decodable {
    let ok: Bool
}

private enum CalendarPushError: LocalizedError {
    case invalidResponse
    case rejected
    case http(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "华为未返回有效 HTTP 响应"
        case .rejected: return "华为拒绝了日历同步"
        case let .http(status, message):
            return "HTTP \(status): \(message)"
        }
    }
}
