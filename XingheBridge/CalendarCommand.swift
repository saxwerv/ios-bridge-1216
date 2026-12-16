import Foundation

enum CalendarCommandTarget: UInt8, Equatable, Sendable {
    case calendar = 0
    case reminder = 1

    var displayName: String {
        switch self {
        case .calendar:
            return "日历"
        case .reminder:
            return "提醒事项"
        }
    }
}

enum CalendarCommandError: Error, Equatable, LocalizedError {
    case frameTooShort(Int)
    case invalidFrameType(UInt8)
    case unsupportedVersion(UInt8)
    case invalidTarget(UInt8)
    case unsupportedFlags(UInt8)
    case zeroRequestId
    case invalidDuration(UInt16)
    case invalidAlarm(UInt16)
    case missingAlarmSentinel(UInt16)
    case titleEmpty
    case titleTooLong(Int)
    case titleContainsNUL
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .frameTooShort(let count):
            return "日程帧过短（\(count) 字节）"
        case .invalidFrameType(let value):
            return String(format: "日程帧类型错误（0x%02X）", value)
        case .unsupportedVersion(let version):
            return "不支持的日程协议版本（\(version)）"
        case .invalidTarget(let target):
            return "不支持的日程目标（\(target)）"
        case .unsupportedFlags(let flags):
            return String(format: "不支持的日程标志（0x%02X）", flags)
        case .zeroRequestId:
            return "日程 requestId 不能为 0"
        case .invalidDuration(let minutes):
            return "日程时长无效（\(minutes) 分钟）"
        case .invalidAlarm(let minutes):
            return "提前提醒分钟数无效（\(minutes)）"
        case .missingAlarmSentinel(let minutes):
            return "无提前提醒时 alarmMinutesBefore 必须为 0xFFFF（收到 \(minutes)）"
        case .titleEmpty:
            return "日程标题为空"
        case .titleTooLong(let bytes):
            return "日程标题过长（\(bytes) 字节）"
        case .titleContainsNUL:
            return "日程标题包含 NUL"
        case .invalidUTF8:
            return "日程标题不是有效 UTF-8"
        }
    }
}

struct CalendarCommand: Equatable, Sendable {
    static let frameType: UInt8 = 0x40
    static let version: UInt8 = 0x01
    static let minimumLength = 17
    static let maximumTitleBytes = 120

    let type: UInt8
    let protocolVersion: UInt8
    let target: CalendarCommandTarget
    let flags: UInt8
    let requestId: UInt32
    let startEpochSeconds: UInt32
    let durationMinutes: UInt16
    let alarmMinutesBefore: UInt16
    let title: String

    var hasAlarm: Bool {
        flags & 0x01 != 0
    }

    init(
        requestId: UInt32,
        target: CalendarCommandTarget,
        startEpochSeconds: UInt32,
        durationMinutes: UInt16,
        alarmMinutesBefore: UInt16,
        title: String
    ) {
        self.type = Self.frameType
        self.protocolVersion = Self.version
        self.target = target
        self.requestId = requestId
        self.startEpochSeconds = startEpochSeconds
        self.durationMinutes = durationMinutes
        self.alarmMinutesBefore = alarmMinutesBefore > 0
            ? alarmMinutesBefore
            : UInt16.max
        self.flags = self.alarmMinutesBefore == UInt16.max ? 0 : 0x01
        self.title = title
    }

    static func parse(_ frame: Data) throws -> CalendarCommand {
        try CalendarCommand(frame: frame)
    }

    init(frame: Data) throws {
        let bytes = [UInt8](frame)
        guard bytes.count >= Self.minimumLength else {
            throw CalendarCommandError.frameTooShort(bytes.count)
        }
        guard bytes[0] == Self.frameType else {
            throw CalendarCommandError.invalidFrameType(bytes[0])
        }
        guard bytes[1] == Self.version else {
            throw CalendarCommandError.unsupportedVersion(bytes[1])
        }
        guard let target = CalendarCommandTarget(rawValue: bytes[2]) else {
            throw CalendarCommandError.invalidTarget(bytes[2])
        }

        let flags = bytes[3]
        guard flags & 0xFE == 0 else {
            throw CalendarCommandError.unsupportedFlags(flags)
        }

        let requestId = UInt32(bytes[4])
            | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16)
            | (UInt32(bytes[7]) << 24)
        guard requestId != 0 else {
            throw CalendarCommandError.zeroRequestId
        }

        let startEpochSeconds = UInt32(bytes[8])
            | (UInt32(bytes[9]) << 8)
            | (UInt32(bytes[10]) << 16)
            | (UInt32(bytes[11]) << 24)
        let durationMinutes = UInt16(bytes[12])
            | (UInt16(bytes[13]) << 8)
        guard durationMinutes >= 1, durationMinutes <= 1440 else {
            throw CalendarCommandError.invalidDuration(durationMinutes)
        }

        let alarmMinutesBefore = UInt16(bytes[14])
            | (UInt16(bytes[15]) << 8)
        if flags & 0x01 != 0 {
            guard alarmMinutesBefore <= 10080 else {
                throw CalendarCommandError.invalidAlarm(alarmMinutesBefore)
            }
        } else {
            guard alarmMinutesBefore == UInt16.max else {
                throw CalendarCommandError.missingAlarmSentinel(alarmMinutesBefore)
            }
        }

        let titleBytes = Array(bytes[Self.minimumLength...])
        guard !titleBytes.isEmpty else {
            throw CalendarCommandError.titleEmpty
        }
        guard titleBytes.count <= Self.maximumTitleBytes else {
            throw CalendarCommandError.titleTooLong(titleBytes.count)
        }
        guard !titleBytes.contains(0) else {
            throw CalendarCommandError.titleContainsNUL
        }
        guard let title = String(bytes: titleBytes, encoding: .utf8),
              !title.isEmpty else {
            throw CalendarCommandError.invalidUTF8
        }

        self.type = bytes[0]
        self.protocolVersion = bytes[1]
        self.target = target
        self.flags = flags
        self.requestId = requestId
        self.startEpochSeconds = startEpochSeconds
        self.durationMinutes = durationMinutes
        self.alarmMinutesBefore = alarmMinutesBefore
        self.title = title
    }
}
