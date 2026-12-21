import Combine
import Foundation
import UIKit
import os

enum CrossClipboardFeatureFlag {
    private static let key = "xinghebridge.crossClipboardEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
    }
}

enum CrossClipboardPendingStore {
    static let storageKey = "xinghebridge.crossClipboardPendingRequest"
    static let shared = Storage()

    static func requestId(for nonce: UInt32) -> String {
        "pull-" + String(nonce, radix: 16)
    }

    static func record(
        nonce: UInt32,
        now: Date = Date(),
        ttl: TimeInterval = 15
    ) {
        shared.record(nonce: nonce, now: now, ttl: ttl)
    }

    static func consume() -> String? {
        shared.consume()
    }

    static func current() -> (
        requestId: String,
        requestedAt: Date,
        expiresAt: Date
    )? {
        shared.current()
    }

    static func clear() {
        shared.clear()
    }

    static func clearIfMatching(_ requestId: String) {
        shared.clearIfMatching(requestId)
    }

    final class Storage {
        private struct PendingRequest {
            let requestId: String
            let requestedAt: Date
            let expiresAt: Date
        }

        private enum LoadOutcome {
            case empty
            case stale
            case valid(PendingRequest)
        }

        private let lock = NSLock()
        private let stores: [UserDefaults]
        // Every UserDefaults mutation hops onto this serial queue so callers on
        // bleQueue or the main thread never wait on defaults I/O or on any
        // observer it triggers. Serial execution keeps writes in commit order.
        private let writeQueue = DispatchQueue(
            label: "com.example.xinghebridge.cross-clipboard-store"
        )
        // Guarded by `lock`. Once init finishes, this is the single source of
        // truth for all reads; `lock` never spans UserDefaults access.
        private var pending: PendingRequest?

        init(
            sharedDefaults: UserDefaults? = ContinuityShared.sharedDefaults,
            standardDefaults: UserDefaults = .standard
        ) {
            let preferred = sharedDefaults ?? standardDefaults
            var resolved = [preferred]
            if standardDefaults !== preferred {
                resolved.append(standardDefaults)
            }
            stores = resolved

            let now = Date()
            var newest: PendingRequest?
            var staleStores: [UserDefaults] = []
            for store in resolved {
                switch Self.loadPending(from: store, at: now) {
                case .empty:
                    continue
                case .stale:
                    staleStores.append(store)
                case .valid(let candidate):
                    if let existing = newest {
                        if candidate.requestedAt > existing.requestedAt {
                            newest = candidate
                        }
                    } else {
                        newest = candidate
                    }
                }
            }
            pending = newest
            if !staleStores.isEmpty {
                writeQueue.async {
                    for store in staleStores {
                        store.removeObject(
                            forKey: CrossClipboardPendingStore.storageKey
                        )
                    }
                }
            }
        }

        func record(
            nonce: UInt32,
            now: Date = Date(),
            ttl: TimeInterval = 15
        ) {
            let requestedAt = now
            let expiresAt = now.addingTimeInterval(ttl)
            let requestId = CrossClipboardPendingStore.requestId(for: nonce)
            let payload: [String: Any] = [
                "requestId": requestId,
                "requestedAt": requestedAt.timeIntervalSince1970,
                "expiresAt": expiresAt.timeIntervalSince1970,
            ]

            lock.lock()
            pending = PendingRequest(
                requestId: requestId,
                requestedAt: requestedAt,
                expiresAt: expiresAt
            )
            schedulePersist(payload)
            lock.unlock()
        }

        func consume() -> String? {
            let now = Date()
            lock.lock()
            let snapshot = pending
            pending = nil
            scheduleRemoveAll()
            lock.unlock()

            guard let snapshot, snapshot.expiresAt > now else {
                return nil
            }
            return snapshot.requestId
        }

        func current() -> (
            requestId: String,
            requestedAt: Date,
            expiresAt: Date
        )? {
            let now = Date()
            lock.lock()
            guard let snapshot = pending else {
                lock.unlock()
                return nil
            }
            if snapshot.expiresAt <= now {
                pending = nil
                scheduleRemoveAll()
                lock.unlock()
                return nil
            }
            lock.unlock()
            return (
                requestId: snapshot.requestId,
                requestedAt: snapshot.requestedAt,
                expiresAt: snapshot.expiresAt
            )
        }

        func clear() {
            lock.lock()
            pending = nil
            scheduleRemoveAll()
            lock.unlock()
        }

        func clearIfMatching(_ requestId: String) {
            let now = Date()
            lock.lock()
            guard let snapshot = pending else {
                lock.unlock()
                return
            }
            let matches = snapshot.requestId == requestId
            let expired = snapshot.expiresAt <= now
            if matches || expired {
                pending = nil
                scheduleRemoveAll()
            }
            lock.unlock()
        }

        /// Callers hold `lock`, so queued disk writes follow the exact order of
        /// the in-memory mutations they mirror. Enqueuing never touches
        /// UserDefaults and never blocks, and the queued block touches neither
        /// `lock` nor `pending`, so it cannot re-enter or invert the lock.
        private func schedulePersist(_ payload: [String: Any]) {
            let stores = self.stores
            writeQueue.async {
                let key = CrossClipboardPendingStore.storageKey
                for store in stores {
                    store.set(payload, forKey: key)
                }
            }
        }

        private func scheduleRemoveAll() {
            let stores = self.stores
            writeQueue.async {
                let key = CrossClipboardPendingStore.storageKey
                for store in stores {
                    store.removeObject(forKey: key)
                }
            }
        }

        private static func loadPending(
            from defaults: UserDefaults,
            at now: Date
        ) -> LoadOutcome {
            guard let payload = defaults.dictionary(
                forKey: CrossClipboardPendingStore.storageKey
            ) else {
                return .empty
            }
            guard let requestId = payload["requestId"] as? String,
                  !requestId.isEmpty,
                  let requestedAt = epoch(payload["requestedAt"]),
                  let expiresAt = epoch(payload["expiresAt"]),
                  expiresAt > now.timeIntervalSince1970 else {
                return .stale
            }
            return .valid(
                PendingRequest(
                    requestId: requestId,
                    requestedAt: Date(timeIntervalSince1970: requestedAt),
                    expiresAt: Date(timeIntervalSince1970: expiresAt)
                )
            )
        }

        private static func epoch(_ value: Any?) -> Double? {
            if let number = value as? NSNumber {
                return number.doubleValue
            }
            return value as? Double
        }
    }
}

struct CrossClipboardSendOutcome {
    let ok: Bool
    let matched: Bool
    let message: String
}

private enum CrossClipboardClientError: LocalizedError {
    case notConfigured
    case invalidEndpoint
    case invalidResponse
    case network(String)
    case http(Int, String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先连接华为，等待蓝牙写入直连地址和 Token。"
        case .invalidEndpoint:
            return "华为跨OS剪贴板地址无效。"
        case .invalidResponse:
            return "华为返回了无法解析的跨OS剪贴板结果。"
        case .network(let message):
            return message
        case .http(let status, let message):
            return message.isEmpty
                ? "华为返回 HTTP \(status)，跨OS剪贴板回传失败。"
                : "华为 HTTP \(status)：\(message)"
        case .rejected(let message):
            return message.isEmpty
                ? "华为未接受本次跨OS剪贴板回传。"
                : message
        }
    }
}

private struct CrossClipboardPullResultRequest: Encodable {
    let requestId: String
    let text: String
    let fetchedAt: Int64
}

private struct CrossClipboardPullResultResponse: Decodable {
    let ok: Bool
    let matched: Bool?
    let error: String?
}

private struct CrossClipboardPullResultErrorResponse: Decodable {
    let error: String?
}

enum CrossClipboardClient {
    static let defaultPort = 18088

    private static let resultPath = "/v1/clipboard/pull-result"
    private static let requestTimeout: TimeInterval = 8
    private static let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "CrossClipboard"
    )
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = CrossClipboardClient.requestTimeout
        configuration.timeoutIntervalForResource = CrossClipboardClient.requestTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    static var configuredPort: Int {
        settingPort(ContinuitySettingsKey.crossClipboardPort) ?? defaultPort
    }

    static func resolvedHost() -> String? {
        let raw = settingString(ContinuitySettingsKey.directBaseURL)
        guard !raw.isEmpty,
              let components = URLComponents(string: raw),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return host
    }

    static func sendResult(
        requestId: String,
        text: String
    ) async throws -> CrossClipboardSendOutcome {
        let startedAt = Date()
        guard !requestId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CrossClipboardClientError.rejected("缺少华为拉取请求编号。")
        }
        let token = settingString(ContinuitySettingsKey.directToken)
        guard let host = resolvedHost(), !token.isEmpty else {
            throw CrossClipboardClientError.notConfigured
        }
        if !isReachableOnCurrentLan(host: host) {
            let local = localIPv4Address() ?? "-"
            logger.notice(
                "send_failed request=\(requestId, privacy: .public) status=lan_mismatch local=\(local, privacy: .public) host=\(host, privacy: .public)"
            )
            throw CrossClipboardClientError.network(
                "华为地址 \(host) 与 iPhone 当前网络（\(local)）不在同一 Wi-Fi/热点，无法回传。请让两台手机连接同一 Wi-Fi，或由其中一台开启热点。"
            )
        }

        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = configuredPort
        components.path = resultPath
        guard let url = components.url else {
            throw CrossClipboardClientError.invalidEndpoint
        }

        let payload = CrossClipboardPullResultRequest(
            requestId: requestId,
            text: text,
            fetchedAt: Int64((Date().timeIntervalSince1970 * 1000).rounded())
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(payload)

        logger.notice(
            "send_start request=\(requestId, privacy: .public) status=posting"
        )
        do {
            let (data, response) = try await session.data(for: request)
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            guard let http = response as? HTTPURLResponse else {
                logger.notice(
                    "send_failed request=\(requestId, privacy: .public) status=invalid_response latency_ms=\(elapsedMs)"
                )
                throw CrossClipboardClientError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                let message = serverError(from: data) ?? ""
                logger.notice(
                    "send_failed request=\(requestId, privacy: .public) status=http_\(http.statusCode) latency_ms=\(elapsedMs)"
                )
                throw CrossClipboardClientError.http(http.statusCode, message)
            }

            let decoded: CrossClipboardPullResultResponse
            do {
                decoded = try JSONDecoder().decode(
                    CrossClipboardPullResultResponse.self,
                    from: data
                )
            } catch {
                logger.notice(
                    "send_failed request=\(requestId, privacy: .public) status=decode_error latency_ms=\(elapsedMs)"
                )
                throw CrossClipboardClientError.invalidResponse
            }

            let detail = normalized(decoded.error)
            guard decoded.ok else {
                logger.notice(
                    "send_failed request=\(requestId, privacy: .public) status=rejected latency_ms=\(elapsedMs)"
                )
                throw CrossClipboardClientError.rejected(
                    detail ?? "华为未接受本次跨OS剪贴板回传。"
                )
            }

            let matched = decoded.matched ?? false
            let message = matched
                ? "已把剪贴板回传给华为。"
                : "华为已忽略过期请求。"
            let status = matched ? "matched" : "ignored"
            logger.notice(
                "send_ok request=\(requestId, privacy: .public) status=\(status, privacy: .public) latency_ms=\(elapsedMs)"
            )
            return CrossClipboardSendOutcome(
                ok: true,
                matched: matched,
                message: message
            )
        } catch let error as CrossClipboardClientError {
            throw error
        } catch {
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            logger.notice(
                "send_failed request=\(requestId, privacy: .public) status=network_error latency_ms=\(elapsedMs) reason=\(Self.networkReason(error), privacy: .public)"
            )
            throw CrossClipboardClientError.network(Self.networkHint(for: error))
        }
    }

    private static func underlyingURLError(from error: Error) -> URLError? {
        if let urlError = error as? URLError {
            return urlError
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return nil
        }
        return URLError(URLError.Code(rawValue: nsError.code))
    }

    private static func networkHint(for error: Error) -> String {
        if underlyingURLError(from: error)?.code == .timedOut {
            return "连接华为超时（请确认两台手机在同一 Wi-Fi/热点，且华为端已开启跨OS剪贴板）"
        }
        return "无法连接华为（请确认两台手机在同一 Wi-Fi/热点，且华为端已开启跨OS剪贴板）"
    }

    private static func networkReason(_ error: Error) -> String {
        if let urlError = underlyingURLError(from: error) {
            return "urlerror_\(urlError.code.rawValue)"
        }
        let nsError = error as NSError
        return "\(nsError.domain)_\(nsError.code)"
    }

    private static func settingString(_ key: String) -> String {
        let defaults = ContinuityShared.settingsDefaults
        let raw = defaults.string(forKey: key)
            ?? UserDefaults.standard.string(forKey: key)
            ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func settingPort(_ key: String) -> Int? {
        let primary = ContinuityShared.settingsDefaults.integer(forKey: key)
        if primary > 0 {
            return primary
        }
        let fallback = UserDefaults.standard.integer(forKey: key)
        return fallback > 0 ? fallback : nil
    }

    private static func serverError(from data: Data) -> String? {
        if let decoded = try? JSONDecoder().decode(
            CrossClipboardPullResultErrorResponse.self,
            from: data
        ),
           let message = normalized(decoded.error) {
            return String(message.prefix(200))
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<") else {
            return nil
        }
        return String(trimmed.prefix(200))
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func localIPv4Address() -> String? {
        let address = FileBridgeServer.shared.currentIPAddress()
        return ipv4Octets(address) != nil ? address : nil
    }

    /// Fail fast when the stored Huawei endpoint belongs to a different
    /// network. Without this check a stale endpoint makes every pull wait for
    /// the full 8 second URLSession timeout.
    private static func isReachableOnCurrentLan(host: String) -> Bool {
        guard let local = localIPv4Address(),
              let localOctets = ipv4Octets(local) else {
            return true
        }
        guard let hostOctets = ipv4Octets(host) else {
            // Hostnames are left to URLSession.
            return true
        }
        let hostCgnat = isCgnat(hostOctets)
        let localCgnat = isCgnat(localOctets)
        if hostCgnat != localCgnat {
            return false
        }
        if hostCgnat {
            return hostOctets[0] == localOctets[0] &&
                hostOctets[1] == localOctets[1] &&
                hostOctets[2] == localOctets[2]
        }
        return hostOctets[0] == localOctets[0] &&
            hostOctets[1] == localOctets[1]
    }

    private static func ipv4Octets(_ address: String) -> [Int]? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard let value = Int(part), (0...255).contains(value) else {
                return nil
            }
            octets.append(value)
        }
        if octets[0] == 0 || octets[0] == 127 || octets[0] >= 224 {
            return nil
        }
        return octets
    }

    private static func isCgnat(_ octets: [Int]) -> Bool {
        return octets[0] == 100 && (64...127).contains(octets[1])
    }
}

@MainActor
final class CrossClipboardBridge: ObservableObject {
    static let shared = CrossClipboardBridge()

    @Published private(set) var pendingRequestId: String = ""
    @Published private(set) var pendingExpiresAt: Date?
    @Published private(set) var lastResultMessage: String = ""
    @Published private(set) var lastResultAt: Date?
    @Published private(set) var responseCount: Int = 0

    private static let requestTTL: TimeInterval = 15
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "CrossClipboard"
    )

    private init() {
        refresh()
    }

    var hasPendingRequest: Bool {
        guard !pendingRequestId.isEmpty, let pendingExpiresAt else {
            return false
        }
        return pendingExpiresAt > Date()
    }

    func refresh() {
        if let pending = CrossClipboardPendingStore.current() {
            pendingRequestId = pending.requestId
            pendingExpiresAt = pending.expiresAt
        } else {
            pendingRequestId = ""
            pendingExpiresAt = nil
        }
    }

    func clearPending() {
        CrossClipboardPendingStore.clear()
        pendingRequestId = ""
        pendingExpiresAt = nil
        logger.notice("pending_cleared status=cleared")
    }

    func recordPullRequest(nonce: UInt32, receivedAt: Date = Date()) {
        CrossClipboardPendingStore.record(
            nonce: nonce,
            now: receivedAt,
            ttl: Self.requestTTL
        )
        pendingRequestId = CrossClipboardPendingStore.requestId(for: nonce)
        pendingExpiresAt = receivedAt.addingTimeInterval(Self.requestTTL)
        refresh()
        let requestId = CrossClipboardPendingStore.requestId(for: nonce)
        let status = hasPendingRequest ? "pending" : "expired"
        logger.notice(
            "pull_recorded request=\(requestId, privacy: .public) status=\(status, privacy: .public)"
        )
    }

    func noteResult(success: Bool, message: String) {
        lastResultMessage = message
        lastResultAt = Date()
        responseCount += 1
        refresh()
        logger.notice(
            "result_recorded success=\(success) count=\(self.responseCount)"
        )
    }

    func simulatePullRequest() async -> String {
        let nonce = UInt32.random(in: 1...UInt32.max)
        let receivedAt = Date()
        recordPullRequest(nonce: nonce, receivedAt: receivedAt)
        NotificationCoordinator.postCrossClipboardNotificationNow(
            nonce: nonce,
            receivedAt: receivedAt,
            appState: Stage0Diagnostics.applicationState()
        )
        let requestId = CrossClipboardPendingStore.requestId(for: nonce)
        logger.notice(
            "simulate_done request=\(requestId, privacy: .public) status=notification_requested"
        )
        return "已模拟华为拉取请求（\(requestId)），并请求投递“跨OS剪贴板拉取”通知。"
    }

    func respondWithCurrentClipboard() async -> String {
        guard let pending = CrossClipboardPendingStore.current() else {
            pendingRequestId = ""
            pendingExpiresAt = nil
            logger.notice("manual_response status=no_pending_request")
            return "当前没有待响应的华为拉取请求"
        }
        let requestId = pending.requestId
        pendingRequestId = pending.requestId
        pendingExpiresAt = pending.expiresAt

        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            logger.notice(
                "manual_response request=\(requestId, privacy: .public) status=empty_clipboard"
            )
            return "当前剪贴板没有文本，未回传。"
        }

        let startedAt = Date()
        logger.notice(
            "manual_response_started request=\(requestId, privacy: .public) status=sending"
        )
        do {
            let outcome = try await CrossClipboardClient.sendResult(
                requestId: requestId,
                text: text
            )
            let message: String
            let status: String
            let success: Bool
            if !outcome.ok {
                message = "回传失败：\(outcome.message)"
                status = "rejected"
                success = false
            } else if outcome.matched {
                CrossClipboardPendingStore.clearIfMatching(requestId)
                message = "已把剪贴板回传给华为。"
                status = "matched"
                success = true
            } else {
                CrossClipboardPendingStore.clearIfMatching(requestId)
                message = "华为已忽略过期请求。"
                status = "ignored"
                success = false
            }
            noteResult(success: success, message: message)
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            logger.notice(
                "manual_response_done request=\(requestId, privacy: .public) status=\(status, privacy: .public) latency_ms=\(elapsedMs)"
            )
            return message
        } catch {
            let message = "回传失败：\(error.localizedDescription)"
            noteResult(success: false, message: message)
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            logger.notice(
                "manual_response_done request=\(requestId, privacy: .public) status=failed latency_ms=\(elapsedMs)"
            )
            return message
        }
    }

    func endpointText() -> String {
        guard let host = CrossClipboardClient.resolvedHost() else {
            return "等待华为端点"
        }
        return "\(host):\(CrossClipboardClient.configuredPort)"
    }
}
