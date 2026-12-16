import Combine
import Foundation
import UserNotifications
import os

/// 华为 0x40 日程命令（日历）适配层。
///
/// 帧解析仍在 `CalendarCommand` 完成；这里只负责：
/// 1. requestId 持久幂等（同一帧重发只补回执，不重复建日程）；
/// 2. 把命令转换成 `CalendarEventPayload` 交给 `CalendarKitWriter`；
/// 3. 写入成功后回 `0x31` ACK，再回 `0x20 calendar.result`；
/// 4. 成功/失败都投递一条本地通知。
///
/// 提醒事项（target=1）已停用，收到时只回失败结果，不写 EventKit，也不发 ACK。
@MainActor
final class CalendarBleCommandHandler: ObservableObject {
    static let shared = CalendarBleCommandHandler()

    @Published private(set) var lastDetail: String = ""

    private static let successfulRequestIdsKey =
        "xinghebridge.calendar.successfulRequestIds.v1"
    private static let retainedSuccessCount = 100
    private static let maximumControlJSONBytes = 179
    private static let notesText = "由星河桥从华为日程命令创建"

    private let defaults = UserDefaults.standard
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "CalendarBLE"
    )
    private var recentSuccessfulRequestIds: [UInt32]
    private var handledDetails: [UInt32: String] = [:]
    private var inFlightRequestIds: Set<UInt32> = []

    private init() {
        recentSuccessfulRequestIds = Self.loadSuccessfulRequestIds(
            from: UserDefaults.standard
        )
    }

    /// 挂在 `XingheBLE.onCalendarCommand` 上；收到一帧 0x40 后调用。
    func handle(_ command: CalendarCommand) async {
        if inFlightRequestIds.contains(command.requestId) {
            logger.notice(
                "calendar duplicate in-flight request=\(command.requestId) ignored"
            )
            return
        }

        if recentSuccessfulRequestIds.contains(command.requestId) {
            logger.notice(
                "calendar duplicate successful request=\(command.requestId), resend receipt only"
            )
            XingheBLE.shared.notifyCalendarAck(deliveryId: command.requestId)
            sendResult(
                requestId: command.requestId,
                status: "success",
                detail: handledDetails[command.requestId] ?? "该日程已写入"
            )
            return
        }

        guard command.target == .calendar else {
            let detail = "提醒事项已停用，当前只支持写入日历"
            lastDetail = detail
            logger.notice(
                "calendar reminder command rejected request=\(command.requestId)"
            )
            sendResult(
                requestId: command.requestId,
                status: "failed",
                detail: detail
            )
            postNotification(
                requestId: command.requestId,
                succeeded: false,
                detail: detail
            )
            return
        }

        inFlightRequestIds.insert(command.requestId)
        defer { inFlightRequestIds.remove(command.requestId) }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let startDate = Date(
            timeIntervalSince1970: TimeInterval(command.startEpochSeconds)
        )
        let endDate = startDate.addingTimeInterval(
            TimeInterval(command.durationMinutes) * 60
        )

        let payload = CalendarEventPayload(
            title: command.title,
            start: iso.string(from: startDate),
            end: iso.string(from: endDate),
            notes: Self.notesText,
            location: nil,
            calendarName: nil,
            uid: String(command.requestId),
            reminderMinutes: command.hasAlarm
                ? Int(command.alarmMinutesBefore)
                : 0,
            recurrence: nil
        )

        let result = await CalendarKitWriter.shared.write(payload)
        let detail = String(result.message.prefix(100))
        lastDetail = detail

        if result.ok {
            remember(requestId: command.requestId, detail: detail)
            XingheBLE.shared.notifyCalendarAck(deliveryId: command.requestId)
        }
        sendResult(
            requestId: command.requestId,
            status: result.ok ? "success" : "failed",
            detail: detail
        )
        postNotification(
            requestId: command.requestId,
            succeeded: result.ok,
            detail: detail
        )
        logger.notice(
            "calendar write done request=\(command.requestId) ok=\(result.ok) detail=\(detail, privacy: .public)"
        )
    }

    private func remember(requestId: UInt32, detail: String) {
        recentSuccessfulRequestIds.removeAll { $0 == requestId }
        recentSuccessfulRequestIds.append(requestId)
        handledDetails[requestId] = detail
        if recentSuccessfulRequestIds.count > Self.retainedSuccessCount {
            recentSuccessfulRequestIds = Array(
                recentSuccessfulRequestIds.suffix(Self.retainedSuccessCount)
            )
            let retained = Set(recentSuccessfulRequestIds)
            handledDetails = handledDetails.filter { retained.contains($0.key) }
        }
        defaults.set(
            recentSuccessfulRequestIds.map(Int.init),
            forKey: Self.successfulRequestIdsKey
        )
    }

    private func sendResult(
        requestId: UInt32,
        status: String,
        detail: String
    ) {
        XingheBLE.shared.notifyCalendarResult(
            Self.calendarResultJSON(
                requestId: requestId,
                status: status,
                detail: detail
            )
        )
    }

    private func postNotification(
        requestId: UInt32,
        succeeded: Bool,
        detail: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = succeeded ? "日程已写入" : "日程写入失败"
        content.body = detail
        content.sound = .default
        content.threadIdentifier = "xinghe-calendar"
        content.userInfo = [
            "targetURL": "xinghebridge://open",
            "calendarRequestId": Int(requestId),
        ]
        let request = UNNotificationRequest(
            identifier: "xinghe-calendar-\(requestId)-\(succeeded ? "ok" : "fail")",
            content: content,
            trigger: nil
        )
        let logger = self.logger
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error(
                    "calendar notification failed request=\(requestId) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private static func calendarResultJSON(
        requestId: UInt32,
        status: String,
        detail: String
    ) -> String {
        let prefix =
            "{\"type\":\"calendar.result\",\"requestId\":\(requestId)," +
            "\"status\":\"\(status)\",\"detail\":"
        let suffix = "}"
        var candidate = detail
        var suffixText = ""

        for _ in 0...detail.count {
            guard let literal = jsonStringLiteral(candidate + suffixText) else {
                break
            }
            let json = prefix + literal + suffix
            if json.utf8.count <= maximumControlJSONBytes {
                return json
            }
            guard !candidate.isEmpty else {
                break
            }
            candidate.removeLast()
            suffixText = "…"
        }

        return "{\"type\":\"calendar.result\",\"requestId\":\(requestId)," +
            "\"status\":\"\(status)\",\"detail\":\"已截断\"}"
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: [value],
            options: []
        ), let encoded = String(data: data, encoding: .utf8),
        encoded.hasPrefix("["), encoded.hasSuffix("]") else {
            return nil
        }
        return String(encoded.dropFirst().dropLast())
    }

    private static func loadSuccessfulRequestIds(
        from defaults: UserDefaults
    ) -> [UInt32] {
        guard let values = defaults.array(
            forKey: successfulRequestIdsKey
        ) else {
            return []
        }
        return Array(
            values.compactMap { value -> UInt32? in
                guard let number = value as? NSNumber,
                      let requestId = UInt32(exactly: number.uint64Value),
                      requestId != 0 else {
                    return nil
                }
                return requestId
            }.suffix(retainedSuccessCount)
        )
    }
}
