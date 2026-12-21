import Combine
import CoreBluetooth
import Foundation
import UIKit
import os

// 星河桥 advertises a writable characteristic; the HarmonyOS phone is the central.
// A 5-byte write (0x01 + LE uint32 sequence) raises the local notification.
final class XingheBLE: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    static let shared = XingheBLE()

    @Published private(set) var status = "蓝牙未启动"
    @Published private(set) var ready = false
    @Published private(set) var started = false
    @Published private(set) var connectedCount: Int = 0
    @Published private(set) var pairedHuaweiName: String = ""
    /// True whenever a paired device id is stored, even if the display name
    /// was cleared by an older build. The pairing UI must key off this flag,
    /// otherwise the "解除配对" button disappears while `already_paired`
    /// still blocks the Huawei.
    @Published private(set) var hasStoredPairing: Bool = false
    @Published private(set) var ownerName: String = ""
    var onInvite: ((UInt32, Date) -> Void)?
    var onHeartbeat: (() -> Void)?
    var onClipboardSyncRequest: ((UInt32, Date) -> Void)?
    var onClipboardPullRequest: ((UInt32, Date) -> Void)?
    var onHuaweiClipboardUpdate: ((UInt32, Date) -> Void)?
    var onHuaweiContentPush: ((String, String, String, String, UInt32?) -> Void)?
    var onCalendarCommand: ((CalendarCommand) -> Void)?

    private let serviceID = CBUUID(string: "7F1B3400-C7DA-40FF-83DC-8D72E32F8870")
    private let inviteID = CBUUID(string: "7F1B3401-C7DA-40FF-83DC-8D72E32F8870")
    private let restoreIdentifier = "com.example.xinghebridge.ble-peripheral"
    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "BLE")
    private let bleQueue = DispatchQueue(
        label: "com.example.xinghebridge.ble-peripheral"
    )
    /// Serializes pairing/endpoint persistence so BLE callbacks never block
    /// on UserDefaults I/O.
    private let storeQueue = DispatchQueue(
        label: "com.example.xinghebridge.ble-pairing-store",
        qos: .utility
    )
    private var manager: CBPeripheralManager?
    private var inviteCharacteristic: CBMutableCharacteristic?
    private var ownerCentral: CBCentral?
    private var ownerLeaseDeadline: Date?
    private var pairedHuaweiDeviceId: String?
    private var pairedHuaweiNameValue: String?
    private var ownerNameValue: String = ""
    private let pairedHuaweiDeviceIdKey = "ble.pairedHuaweiDeviceId"
    private let pairedHuaweiNameKey = "ble.pairedHuaweiName"
    private var lastSequence: UInt32?
    private var lastInviteTime: TimeInterval?
    private var heartbeatCount: Int = 0
    private var lastHeartbeatAt: Date?
    private var pendingClipboardFrame: Data?
    private var pendingControlFrame: Data?
    private var pendingHeartbeatFrame: Data?
    private var pendingPairResultFrame: Data?
    private var pendingPairResultCentral: CBCentral?
    private var lastSyncRequestSequence: UInt32?
    private var lastSyncRequestTime: TimeInterval?
    private var lastHuaweiClipboardNonce: UInt32?
    private var lastHuaweiClipboardTime: TimeInterval?
    /// 最近一次心跳距今的秒数，用于判断链路是否还在保活
    @Published private(set) var heartbeatAge: Int = -1

    private override init() {
        super.init()
        let defaults = UserDefaults.standard
        pairedHuaweiDeviceId = defaults.string(forKey: pairedHuaweiDeviceIdKey)
        pairedHuaweiNameValue = defaults.string(forKey: pairedHuaweiNameKey)
        pairedHuaweiName = pairedHuaweiNameValue ?? ""
        hasStoredPairing =
            pairedHuaweiDeviceId != nil || !pairedHuaweiName.isEmpty
    }

    private var pairCode: String {
        let raw = AppSettings.shared.deviceId
            .filter { $0.isLetter || $0.isNumber }
            .uppercased()
        let code = String(raw.prefix(4))
        return code.isEmpty ? "XHBR" : code
    }

    private var advertisedName: String {
        "XHBR-\(pairCode)"
    }

    func start() {
        if started {
            if let manager, manager.state == .poweredOn {
                if inviteCharacteristic != nil {
                    startAdvertisingIfNeeded(manager)
                } else {
                    publishService(manager)
                }
            }
            return
        }
        onMain {
            self.started = true
            self.status = self.pairedHuaweiName.isEmpty
                ? "正在启动蓝牙广播"
                : "等待已配对的 \(self.pairedHuaweiName) 连接"
        }
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        Stage0Diagnostics.log("idle_timer_disabled_for_ble")
        logger.notice("peripheral start requested")
        Stage0Diagnostics.log(
            "peripheral_start process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
        manager = CBPeripheralManager(
            delegate: self,
            queue: bleQueue,
            options: [CBPeripheralManagerOptionRestoreIdentifierKey: restoreIdentifier]
        )
    }

    func stop() {
        guard started else { return }
        onMain {
            self.started = false
            self.connectedCount = 0
            self.ready = false
            self.status = "蓝牙已断开"
        }
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        logger.notice("peripheral stop requested")
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager = nil
        inviteCharacteristic = nil
        pendingPairResultFrame = nil
        pendingPairResultCentral = nil
        clearOwner(keepPairing: true, status: "蓝牙已断开")
    }

    func clearPairing() {
        onMain {
            self.pairedHuaweiName = ""
            self.hasStoredPairing = false
            self.ownerName = ""
            self.status = "已解除配对"
        }
        bleQueue.async {
            self.pairedHuaweiDeviceId = nil
            self.pairedHuaweiNameValue = nil
            self.ownerNameValue = ""
            self.removeStoredPairing()
        }
    }

    /// 用户点“我要发送”时的配对请求。
    /// 本机是 BLE peripheral，华为手机是 central，只有“写入”方向的数据通道，
    /// 没有可靠的“下发”通道，所以这里只更新状态，不伪造发送成功。
    func sendInviteIfPossible() {
        guard started else {
            onMain { self.status = "蓝牙未启动，请先开启蓝牙接收" }
            logger.notice("invite request ignored: peripheral not started")
            return
        }
        onMain { self.status = "已发出配对请求" }
        logger.notice("invite request prepared, connected=\(self.connectedCount)")
    }

    /// 发送一个不含正文的剪贴板事件帧。
    ///
    /// 帧格式（14 字节）：
    /// `0x10 | flags | epoch(4, LE) | cursor(8, LE)`
    /// 华为收到后按 epoch/cursor 去 relay 拉取正文。
    func notifyClipboard(epoch: UInt32, cursor: UInt64, isOTP: Bool, direct: Bool) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            logger.notice("clipboard notify skipped: peripheral not ready")
            return
        }

        var flags: UInt8 = isOTP ? 0x01 : 0x00
        if direct {
            flags |= 0x02
        }
        var frame = Data([0x10, flags])
        var epochValue = epoch.littleEndian
        var cursorValue = cursor.littleEndian
        withUnsafeBytes(of: &epochValue) {
            frame.append(contentsOf: $0)
        }
        withUnsafeBytes(of: &cursorValue) {
            frame.append(contentsOf: $0)
        }

        let sent = notifyOwner(
            frame,
            peripheral: peripheral,
            characteristic: characteristic
        )
        if !sent {
            pendingClipboardFrame = frame
            logger.notice("clipboard notify queued cursor=\(cursor)")
        } else {
            pendingClipboardFrame = nil
            logger.notice("clipboard notify sent cursor=\(cursor)")
        }
    }

    /// Tell the Huawei central that the continuity HTTP listener is ready.
    /// The central uses this short BLE frame to probe immediately instead of
    /// waiting for its next 12-second retry.
    func notifyContinuityReady() {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            return
        }
        let sent = notifyOwner(
            Data([0x03, 0x00, 0x00, 0x00, 0x00]),
            peripheral: peripheral,
            characteristic: characteristic
        )
        logger.notice("continuity ready notify sent=\(sent)")
    }

    /// Confirm that the content frame reached the iPhone handler and the local
    /// notification was handed to the system. Huawei retries on missing ACK.
    func notifyContentAck(deliveryId: UInt32) {
        guard deliveryId > 0 else { return }
        bleQueue.async {
            guard let peripheral = self.manager,
                  let characteristic = self.inviteCharacteristic else {
                return
            }
            var frame = Data([0x31])
            var value = deliveryId.littleEndian
            withUnsafeBytes(of: &value) {
                frame.append(contentsOf: $0)
            }
            let sent = self.notifyOwner(
                frame,
                peripheral: peripheral,
                characteristic: characteristic
            )
            self.logger.notice(
                "content ack sent delivery=\(deliveryId) sent=\(sent)"
            )
        }
    }

    /// 日程命令的 ACK 单独实现，保证日程桥不依赖内容推送模块是否合并。
    func notifyCalendarAck(deliveryId: UInt32) {
        guard deliveryId > 0 else { return }
        bleQueue.async {
            guard let peripheral = self.manager,
                  let characteristic = self.inviteCharacteristic else {
                return
            }
            var frame = Data([0x31])
            var value = deliveryId.littleEndian
            withUnsafeBytes(of: &value) {
                frame.append(contentsOf: $0)
            }
            _ = self.notifyOwner(
                frame,
                peripheral: peripheral,
                characteristic: characteristic
            )
        }
    }

    /// 日程结果控制帧（0x20 + JSON），不依赖内容推送队列。
    func notifyCalendarResult(_ json: String) {
        guard let peripheral = manager,
              let characteristic = inviteCharacteristic else {
            return
        }
        var frame = Data([0x20])
        frame.append(contentsOf: Data(json.utf8))
        guard frame.count <= 180 else {
            logger.notice("calendar result too large bytes=\(frame.count)")
            return
        }
        _ = notifyOwner(
            frame,
            peripheral: peripheral,
            characteristic: characteristic
        )
    }

    private func notifyHeartbeatAck(sequence: UInt32) {
        guard let peripheral = manager,
              let characteristic = inviteCharacteristic else {
            return
        }
        var frame = Data([0x04])
        var value = sequence.littleEndian
        withUnsafeBytes(of: &value) {
            frame.append(contentsOf: $0)
        }
        let sent = notifyOwner(
            frame,
            peripheral: peripheral,
            characteristic: characteristic
        )
        if sent {
            pendingHeartbeatFrame = nil
            logger.notice("heartbeat ack sent sequence=\(sequence)")
        } else {
            pendingHeartbeatFrame = frame
            logger.notice("heartbeat ack queued sequence=\(sequence)")
        }
    }

    /// Sends a compact JSON control event (gallery/files change) to the
    /// Huawei central. Frame format: 0x20 + UTF-8 JSON.
    func notifyControlEvent(_ json: String) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            logger.notice("control event skipped: peripheral not ready")
            return
        }
        var frame = Data([0x20])
        frame.append(contentsOf: Data(json.utf8))
        guard frame.count <= 180 else {
            logger.notice("control event too large bytes=\(frame.count)")
            return
        }
        let sent = notifyOwner(
            frame,
            peripheral: peripheral,
            characteristic: characteristic
        )
        if sent {
            pendingControlFrame = nil
            logger.notice("control event sent bytes=\(frame.count)")
        } else {
            pendingControlFrame = frame
            logger.notice("control event queued bytes=\(frame.count)")
        }
    }

    private func flushPendingClipboardFrame(_ peripheral: CBPeripheralManager) {
        guard let characteristic = inviteCharacteristic else { return }
        if let heartbeat = pendingHeartbeatFrame,
           notifyOwner(
               heartbeat,
               peripheral: peripheral,
               characteristic: characteristic
           ) {
            pendingHeartbeatFrame = nil
            logger.notice("pending heartbeat ack flushed")
        }
        if let control = pendingControlFrame,
           notifyOwner(
               control,
               peripheral: peripheral,
               characteristic: characteristic
           ) {
            pendingControlFrame = nil
            logger.notice("pending control event flushed")
        }
        guard let frame = pendingClipboardFrame else { return }
        if notifyOwner(
            frame,
            peripheral: peripheral,
            characteristic: characteristic
        ) {
            pendingClipboardFrame = nil
            logger.notice("pending clipboard notify flushed")
        }
    }

    private func isOwner(_ central: CBCentral) -> Bool {
        guard let ownerCentral,
              ownerCentral.identifier == central.identifier,
              let ownerLeaseDeadline else {
            return false
        }
        return ownerLeaseDeadline > Date()
    }

    private func renewOwnerLease(_ central: CBCentral, name: String? = nil) {
        guard ownerCentral?.identifier == central.identifier else { return }
        ownerLeaseDeadline = Date().addingTimeInterval(15)
        if let name, !name.isEmpty {
            ownerNameValue = name
            onMain { self.ownerName = name }
        }
    }

    private func claimOwner(
        _ central: CBCentral,
        name: String?,
        status text: String = "华为手机已连接"
    ) -> Bool {
        expireOwnerIfNeeded()
        if let ownerCentral,
           ownerCentral.identifier != central.identifier,
           let deadline = ownerLeaseDeadline,
           deadline > Date() {
            return false
        }
        ownerCentral = central
        ownerLeaseDeadline = Date().addingTimeInterval(15)
        let resolvedName: String
        if let name, !name.isEmpty {
            resolvedName = name
        } else if !ownerNameValue.isEmpty {
            resolvedName = ownerNameValue
        } else {
            resolvedName = pairedHuaweiNameValue ?? ""
        }
        ownerNameValue = resolvedName
        onMain {
            self.ownerName = resolvedName
            self.connectedCount = 1
            self.ready = true
            self.status = text
        }
        return true
    }

    private func clearOwner(keepPairing: Bool, status text: String) {
        ownerCentral = nil
        ownerLeaseDeadline = nil
        ownerNameValue = ""
        onMain {
            self.ownerName = ""
            self.connectedCount = 0
            self.ready = false
            self.status = text
        }
        if !keepPairing {
            onMain {
                self.pairedHuaweiName = ""
                self.hasStoredPairing = false
            }
            bleQueue.async {
                self.pairedHuaweiDeviceId = nil
                self.pairedHuaweiNameValue = nil
                self.removeStoredPairing()
            }
        }
    }

    private func expireOwnerIfNeeded() {
        guard let deadline = ownerLeaseDeadline, deadline <= Date() else { return }
        let name = pairedHuaweiNameValue ?? ""
        clearOwner(
            keepPairing: true,
            status: name.isEmpty
                ? "已就绪，等待华为连接"
                : "已配对，等待 \(name) 连接"
        )
        logger.notice("owner lease expired")
    }

    @discardableResult
    private func notifyOwner(
        _ data: Data,
        peripheral: CBPeripheralManager,
        characteristic: CBMutableCharacteristic
    ) -> Bool {
        guard let ownerCentral else { return false }
        return peripheral.updateValue(
            data,
            for: characteristic,
            onSubscribedCentrals: [ownerCentral]
        )
    }

    private func handlePairRequest(
        _ data: Data,
        central: CBCentral,
        peripheral: CBPeripheralManager
    ) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              (dictionary["type"] as? String) == "blePair",
              let deviceId = (dictionary["deviceId"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !deviceId.isEmpty else {
            return false
        }
        let name = (dictionary["deviceName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        expireOwnerIfNeeded()
        if let pairedHuaweiDeviceId,
           pairedHuaweiDeviceId != deviceId {
            sendPairResult(
                ok: false,
                central: central,
                peripheral: peripheral,
                reason: "already_paired"
            )
            logger.notice("pair request rejected: already paired")
            return true
        }
        let displayName = name.isEmpty ? "华为手机" : name
        guard claimOwner(
            central,
            name: displayName,
            status: "已配对并连接 \(displayName)"
        ) else {
            sendPairResult(
                ok: false,
                central: central,
                peripheral: peripheral,
                reason: "busy"
            )
            return true
        }
        var acceptedPairing: (deviceId: String, displayName: String)?
        if pairedHuaweiDeviceId == nil {
            pairedHuaweiDeviceId = deviceId
            pairedHuaweiNameValue = displayName
            acceptedPairing = (deviceId: deviceId, displayName: displayName)
        } else if (pairedHuaweiNameValue ?? "").isEmpty {
            // Older builds could clear the name but keep the id. Restore the
            // display name on the next successful pair so the UI stays
            // consistent and "解除配对" remains reachable.
            pairedHuaweiNameValue = displayName
            acceptedPairing = (deviceId: deviceId, displayName: displayName)
        }
        sendPairResult(
            ok: true,
            central: central,
            peripheral: peripheral,
            reason: ""
        )
        if let acceptedPairing {
            publishAcceptedPairing(
                deviceId: acceptedPairing.deviceId,
                displayName: acceptedPairing.displayName
            )
        }
        return true
    }

    /// Persists the pairing off `bleQueue` and mirrors it to SwiftUI on main.
    private func publishAcceptedPairing(deviceId: String, displayName: String) {
        let deviceIdKey = pairedHuaweiDeviceIdKey
        let nameKey = pairedHuaweiNameKey
        storeQueue.async {
            let defaults = UserDefaults.standard
            defaults.set(deviceId, forKey: deviceIdKey)
            defaults.set(displayName, forKey: nameKey)
        }
        onMain {
            self.pairedHuaweiName = displayName
            self.hasStoredPairing = true
        }
    }

    private func removeStoredPairing() {
        let deviceIdKey = pairedHuaweiDeviceIdKey
        let nameKey = pairedHuaweiNameKey
        storeQueue.async {
            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: deviceIdKey)
            defaults.removeObject(forKey: nameKey)
        }
    }

    private func sendPairResult(
        ok: Bool,
        central: CBCentral,
        peripheral: CBPeripheralManager,
        reason: String
    ) {
        guard let characteristic = inviteCharacteristic else {
            logger.error(
                "pair result skipped: characteristic missing ok=\(ok) reason=\(reason, privacy: .public)"
            )
            return
        }
        // Keep this result inside the default 20-byte BLE notification
        // payload. The Huawei reads the full endpoint JSON separately after
        // the grant, so the result only needs the decision.
        var frame = Data([0x05, ok ? 0x01 : 0x00])
        frame.append(ok ? 0x00 : 0x02)
        let sent = peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: [central]
        )
        if sent {
            pendingPairResultFrame = nil
            pendingPairResultCentral = nil
            logger.notice(
                "pair result sent ok=\(ok) reason=\(reason, privacy: .public) bytes=\(frame.count)"
            )
        } else {
            pendingPairResultFrame = frame
            pendingPairResultCentral = central
            logger.notice(
                "pair result queued ok=\(ok) reason=\(reason, privacy: .public) bytes=\(frame.count)"
            )
        }
    }

    private func flushPendingPairResult(_ peripheral: CBPeripheralManager) {
        guard let frame = pendingPairResultFrame,
              let central = pendingPairResultCentral,
              let characteristic = inviteCharacteristic else {
            return
        }
        if peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: [central]
        ) {
            pendingPairResultFrame = nil
            pendingPairResultCentral = nil
            logger.notice("pending pair result flushed bytes=\(frame.count)")
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard started else { return }
        logger.notice("peripheral state=\(peripheral.state.rawValue)")
        Stage0Diagnostics.log(
            "peripheral_state state=\(peripheral.state.rawValue) " +
            "process=\(Stage0Diagnostics.processId)"
        )
        switch peripheral.state {
        case .poweredOn:
            if inviteCharacteristic != nil {
                startAdvertisingIfNeeded(peripheral)
            } else {
                publishService(peripheral)
            }
        case .poweredOff:
            fail("蓝牙已关闭")
        case .unauthorized:
            fail("蓝牙未授权")
        case .unsupported:
            fail("设备不支持蓝牙")
        default:
            fail("等待蓝牙")
        }
    }

    private func fail(_ text: String) {
        onMain {
            self.ready = false
            self.status = text
        }
    }

    /// CoreBluetooth callbacks can run on `bleQueue` while the app is in the
    /// background. Publish UI state on the main queue without moving the
    /// notification/content-push path back onto the suspended main queue.
    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func publishService(_ peripheral: CBPeripheralManager) {
        let characteristic = CBMutableCharacteristic(
            type: inviteID,
            properties: [.read, .write, .writeWithoutResponse, .notify],
            value: nil,
            permissions: [.readable, .writeable]
        )
        let service = CBMutableService(type: serviceID, primary: true)
        service.characteristics = [characteristic]
        inviteCharacteristic = characteristic
        peripheral.removeAllServices()
        peripheral.add(service)
        onMain { self.status = "正在注册蓝牙服务" }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard started, service.uuid == serviceID else { return }
        if let error {
            logger.error("add service failed: \(error.localizedDescription, privacy: .public)")
            onMain { self.status = "蓝牙服务注册失败" }
            return
        }
        startAdvertisingIfNeeded(peripheral)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        let receivedAt = Date()
        logger.notice("write requests=\(requests.count)")
        expireOwnerIfNeeded()
        for request in requests {
            guard request.characteristic.uuid == inviteID else {
                if request.characteristic.properties.contains(.write) {
                    peripheral.respond(to: request, withResult: .success)
                }
                continue
            }
            guard let data = request.value, !data.isEmpty else {
                if request.characteristic.properties.contains(.write) {
                    peripheral.respond(to: request, withResult: .success)
                }
                continue
            }
            if data.count > 5, data.first == 0x7B,
               handlePairRequest(data, central: request.central, peripheral: peripheral) {
                if request.characteristic.properties.contains(.write) {
                    peripheral.respond(to: request, withResult: .success)
                }
                continue
            }
            guard let ownerCentral,
                  ownerCentral.identifier == request.central.identifier else {
                if request.characteristic.properties.contains(.write) {
                    peripheral.respond(
                        to: request,
                        withResult: .insufficientAuthentication
                    )
                }
                logger.notice("write rejected: no paired owner")
                continue
            }
            renewOwnerLease(request.central)
            if request.characteristic.properties.contains(.write) {
                peripheral.respond(to: request, withResult: .success)
            }
            if data.count > 5, data.first == 0x7B {
                handleEndpointWrite(data)
                continue
            }
            if data.count > 1, data.first == 0x30 {
                handleContentPush(Data(data.dropFirst()))
                continue
            }
            if data.first == CalendarCommand.frameType {
                do {
                    let command = try CalendarCommand.parse(data)
                    logger.notice(
                        "calendar command received request=\(command.requestId) target=\(command.target.rawValue)"
                    )
                    Stage0Diagnostics.log(
                        "calendar_command request=\(command.requestId) " +
                        "target=\(command.target.rawValue) " +
                        "duration=\(command.durationMinutes) " +
                        "alarm=\(command.alarmMinutesBefore)"
                    )
                    onMain { self.status = "收到华为日程命令" }
                    onCalendarCommand?(command)
                } catch {
                    logger.notice(
                        "calendar command ignored reason=\(error.localizedDescription, privacy: .public) bytes=\(data.count)"
                    )
                    Stage0Diagnostics.log(
                        "calendar_command_invalid bytes=\(data.count) " +
                        "reason=\(error.localizedDescription)"
                    )
                }
                continue
            }
            guard data.count == 5 else { continue }
            let bytes = [UInt8](data)

            // 0x02：心跳帧。唯一作用是让系统把进程唤醒执行一次回调，
            // 从而让随后的 HTTP 请求有窗口被处理。不触发通知。
            if bytes[0] == 2 {
                heartbeatCount += 1
                lastHeartbeatAt = Date()
                if heartbeatCount == 1 || heartbeatCount % 20 == 0 {
                    logger.notice("[XHBR] heartbeat count=\(self.heartbeatCount)")
                }
                setHeartbeatAge(0)
                let sequence = UInt32(bytes[1]) |
                    (UInt32(bytes[2]) << 8) |
                    (UInt32(bytes[3]) << 16) |
                    (UInt32(bytes[4]) << 24)
                self.notifyHeartbeatAck(sequence: sequence)
                onHeartbeat?()
                continue
            }

            // 0x12：华为复制了新文本。只发一个 5 字节唤醒信号，
            // 正文由星河桥后台从华为 18090 拉取后写入 UIPasteboard。
            if bytes[0] == 0x12 {
                let nonce = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                    (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
                let now = ProcessInfo.processInfo.systemUptime
                if nonce == lastHuaweiClipboardNonce,
                   let lastHuaweiClipboardTime,
                   now - lastHuaweiClipboardTime < 1.5 {
                    logger.notice(
                        "huawei clipboard update ignored duplicate nonce=\(nonce)"
                    )
                    continue
                }
                lastHuaweiClipboardNonce = nonce
                lastHuaweiClipboardTime = now
                logger.notice("[XHBR] huawei clipboard update nonce=\(nonce)")
                Stage0Diagnostics.log(
                    "huawei_clipboard_update nonce=\(nonce) " +
                    "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                    "process=\(Stage0Diagnostics.processId) " +
                    "app_state=\(Stage0Diagnostics.applicationState())"
                )
                onHuaweiClipboardUpdate?(nonce, receivedAt)
                continue
            }

            // 0x11：华为请求 iPhone 读取当前剪贴板。星河桥在后台无法可靠地
            // 直接读 UIPasteboard，因此这里只投递一条本地通知，让用户配置的
            // Shortcuts 通知自动化去读取剪贴板并回传。
            if bytes[0] == 0x11 {
                let nonce = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                    (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
                let now = ProcessInfo.processInfo.systemUptime
                if nonce == lastSyncRequestSequence,
                   let lastSyncRequestTime,
                   now - lastSyncRequestTime < 1.5 {
                    logger.notice("clipboard sync request ignored duplicate nonce=\(nonce)")
                    continue
                }
                lastSyncRequestSequence = nonce
                lastSyncRequestTime = now
                logger.notice("[XHBR] clipboard sync request nonce=\(nonce)")
                Stage0Diagnostics.log(
                    "clipboard_sync_request nonce=\(nonce) " +
                    "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                    "process=\(Stage0Diagnostics.processId) " +
                    "app_state=\(Stage0Diagnostics.applicationState())"
                )
                onMain { self.status = "收到剪贴板同步请求" }
                onClipboardSyncRequest?(nonce, receivedAt)
                continue
            }

            guard bytes[0] == 1 else { continue }
            let sequence = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
            guard sequence != 0, sequence != lastSequence else { continue }
            let now = ProcessInfo.processInfo.systemUptime
            if let lastInviteTime, now - lastInviteTime < 1 { continue }
            lastSequence = sequence
            lastInviteTime = now
            // 高位为 1 的 0x01 是旧版兼容的剪贴板同步请求：
            // build 54 会把它当普通邀请弹通知，新版本则走专用文案。
            if sequence & 0x80000000 != 0 {
                logger.notice("[XHBR] clipboard sync legacy invite seq=\(sequence)")
                Stage0Diagnostics.log(
                    "clipboard_sync_legacy_invite seq=\(sequence) " +
                    "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                    "process=\(Stage0Diagnostics.processId) " +
                    "app_state=\(Stage0Diagnostics.applicationState())"
                )
                onMain { self.status = "收到剪贴板同步请求" }
                onClipboardSyncRequest?(sequence, receivedAt)
                continue
            }
            logger.notice("invite frame received sequence=\(sequence)")
            Stage0Diagnostics.log(
                "write_received seq=\(sequence) " +
                "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                "process=\(Stage0Diagnostics.processId) " +
                "app_state=\(Stage0Diagnostics.applicationState())"
            )
            onMain { self.status = "已收到蓝牙邀请" }
            onInvite?(sequence, receivedAt)
        }
    }

    /// Fixed 32-byte endpoint frame. BLE reads are not HTTP: HarmonyOS can
    /// return only the tail of a long characteristic read, so keep this value
    /// short and self-contained.
    private func endpointFrame() -> Data? {
        let currentIP = FileBridgeServer.shared.currentIPAddress()
        var data = Data(count: 32)
        data[0] = 0x01
        data[1] = 0x00
        let octets = currentIP.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4 {
            data.replaceSubrange(2..<6, with: octets)
        }
        func putPort(_ value: Int, at offset: Int) {
            let port = UInt16(clamping: max(0, min(65535, value)))
            data[offset] = UInt8(port & 0xff)
            data[offset + 1] = UInt8((port >> 8) & 0xff)
        }
        putPort(Int(FileBridgeServer.continuityPort), at: 6)
        putPort(Int(FileBridgeServer.clipboardPort), at: 8)
        putPort(Int(GalleryServer.shared.port), at: 10)
        putPort(Int(FileBridgeServer.filesPort), at: 12)
        let tokenBytes = Array(FileBridgeServer.shared.token.utf8.prefix(8))
        for index in 0..<8 {
            data[14 + index] = index < tokenBytes.count ? tokenBytes[index] : 0
        }
        let codeBytes = Array(pairCode.utf8.prefix(4))
        for index in 0..<4 {
            data[22 + index] = index < codeBytes.count ? codeBytes[index] : 0
        }
        logger.notice("endpoint frame bytes=\(data.count)")
        return data
    }

    /// 华为把当前局域网地址写回来，供分享扩展在直推/调试时使用。
    private func handleEndpointWrite(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              (dictionary["type"] as? String) == "huaweiEndpoint",
              let ip = (dictionary["ip"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty,
              let port = dictionary["port"] as? Int,
              port > 0,
              let token = (dictionary["token"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            logger.notice("huawei endpoint write ignored")
            return
        }
        let baseURL = "http://\(ip):\(port)"
        let advertisedFilesPort = dictionary["filesPort"] as? Int
        let filesPortCandidate = advertisedFilesPort ?? HuaweiMountManager.defaultFilesPort
        let filesPort = filesPortCandidate > 0 ? filesPortCandidate : HuaweiMountManager.defaultFilesPort
        let advertisedAgentPort = dictionary["agentPort"] as? Int
        let agentPortCandidate = advertisedAgentPort ?? 18087
        let agentPort = agentPortCandidate > 0 ? agentPortCandidate : 18087
        // 日历自动同步入站端口（华为 18086）；缺省回落到默认值。
        let advertisedCalendarPort = dictionary["calendarPort"] as? Int
        let calendarPort = advertisedCalendarPort ?? CalendarChangePusher.defaultPort
        let resolvedCalendarPort = calendarPort > 0
            ? calendarPort
            : CalendarChangePusher.defaultPort
        // 跨OS剪贴板回传入站端口（华为 18088）；兼容 pullPort/crossClipboardPort。
        let pullPortCandidates = [
            dictionary["pullPort"] as? Int,
            dictionary["crossClipboardPort"] as? Int,
        ]
        let pullPort = pullPortCandidates
            .compactMap { $0 }
            .first(where: { $0 > 0 }) ?? 18088
        let trimmedDeviceId = (dictionary["deviceId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDeviceId: String? = (trimmedDeviceId?.isEmpty ?? true)
            ? nil
            : trimmedDeviceId
        storeQueue.async {
            let defaults = ContinuityShared.sharedDefaults ?? UserDefaults.standard
            defaults.set(baseURL, forKey: ContinuitySettingsKey.directBaseURL)
            defaults.set(token, forKey: ContinuitySettingsKey.directToken)
            defaults.set(agentPort, forKey: ContinuitySettingsKey.agentPort)
            defaults.set(
                resolvedCalendarPort,
                forKey: ContinuitySettingsKey.calendarPushPort
            )
            defaults.set(pullPort, forKey: ContinuitySettingsKey.crossClipboardPort)
            if let targetDeviceId {
                defaults.set(
                    targetDeviceId,
                    forKey: ContinuitySettingsKey.targetDeviceId
                )
            }
            HuaweiMountManager.shared.updateEndpoint(
                host: ip,
                filesPort: filesPort,
                token: token
            )
        }
        logger.notice(
            "huawei endpoint stored base=\(baseURL, privacy: .public) filesPort=\(filesPort, privacy: .public)"
        )
    }

    /// Huawei -> iPhone URL/text push. Frame: 0x30 + UTF-8 JSON.
    private func handleContentPush(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload)
                as? [String: Any],
              (object["type"] as? String) == "continuity.push",
              let kind = object["kind"] as? String,
              let value = (object["value"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            logger.notice("content push ignored: invalid payload")
            return
        }
        let eventId = (object["eventId"] as? String) ?? UUID().uuidString
        let title = (object["title"] as? String) ?? "华为分享"
        let body = value
        let targetURL = kind == "text" ? "xinghebridge://open" : value
        let deliveryId: UInt32?
        if let number = object["deliveryId"] as? NSNumber {
            deliveryId = number.uint32Value
        } else if let text = object["deliveryId"] as? String {
            deliveryId = UInt32(text)
        } else {
            deliveryId = nil
        }
        logger.notice(
            "content push received kind=\(kind, privacy: .public) event=\(eventId, privacy: .public)"
        )
        onHuaweiContentPush?(eventId, title, body, targetURL, deliveryId)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        expireOwnerIfNeeded()
        guard request.characteristic.uuid == inviteID,
              let data = endpointFrame() else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        if let ownerCentral,
           ownerCentral.identifier != request.central.identifier {
            peripheral.respond(
                to: request,
                withResult: .insufficientAuthentication
            )
            logger.notice("read rejected: central is not the owner")
            return
        }
        if ownerCentral == nil {
            peripheral.respond(
                to: request,
                withResult: .insufficientAuthentication
            )
            logger.notice("read rejected: no paired owner")
            return
        }
        renewOwnerLease(request.central)
        guard request.offset >= 0, request.offset <= data.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        let slice = data.subdata(in: request.offset..<data.count)
        request.value = slice
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushPendingPairResult(peripheral)
        flushPendingClipboardFrame(peripheral)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        willRestoreState dict: [String: Any]
    ) {
        let keys = dict.keys.sorted().joined(separator: ",")
        Stage0Diagnostics.log(
            "peripheral_will_restore process=\(Stage0Diagnostics.processId) keys=\(keys)"
        )
        guard let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] else {
            return
        }
        let restoredOurService = services.contains {
            $0.uuid == serviceID
        }
        guard restoredOurService else { return }
        // CoreBluetooth can restore a stale GATT database after an app
        // upgrade. Re-publish the service so the characteristic, CCCD and
        // read permissions are recreated from the current build instead of
        // trusting the old peripheral state.
        inviteCharacteristic = nil
        Stage0Diagnostics.log(
            "peripheral_restored_service republish=\(inviteID.uuidString)"
        )
        if peripheral.state == .poweredOn {
            publishService(peripheral)
        } else {
            onMain {
                self.ready = false
                self.status = "正在恢复蓝牙服务"
            }
        }
    }

    private func setHeartbeatAge(_ value: Int) {
        onMain { self.heartbeatAge = value }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == inviteID else { return }
        expireOwnerIfNeeded()
        flushPendingPairResult(peripheral)
        if let ownerCentral,
           ownerCentral.identifier != central.identifier {
            sendPairResult(
                ok: false,
                central: central,
                peripheral: peripheral,
                reason: "busy"
            )
            logger.notice("central subscribed rejected: owner already exists")
            return
        }
        if ownerCentral == nil {
            logger.notice("central subscribed, waiting for pair request")
        } else {
            renewOwnerLease(central)
            flushPendingClipboardFrame(peripheral)
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == inviteID else { return }
        guard ownerCentral?.identifier == central.identifier else {
            logger.notice("non-owner central unsubscribed")
            return
        }
        // Keep advertising after the paired owner drops. Stopping here makes
        // the Huawei scan forever with nothing to connect to; keeping the
        // peripheral discoverable lets the existing pairing reconnect without
        // the user tapping "开始连接" again.
        logger.notice("owner central unsubscribed, keeping advertising for reconnect")
        let name = pairedHuaweiNameValue ?? ""
        clearOwner(
            keepPairing: true,
            status: name.isEmpty
                ? "已就绪，等待华为连接"
                : "等待已配对的 \(name) 连接"
        )
        startAdvertisingIfNeeded(peripheral)
    }

    private func startAdvertisingIfNeeded(_ peripheral: CBPeripheralManager) {
        guard !peripheral.isAdvertising else {
            onMain {
                self.ready = true
                if !self.ownerName.isEmpty {
                    self.status = "已配对并连接 \(self.ownerName)"
                } else {
                    self.status = self.pairedHuaweiName.isEmpty
                        ? "已就绪，等待华为连接"
                        : "等待已配对的 \(self.pairedHuaweiName) 连接"
                }
            }
            Stage0Diagnostics.log("advertising_already_active process=\(Stage0Diagnostics.processId)")
            return
        }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceID],
            CBAdvertisementDataLocalNameKey: advertisedName
        ])
        logger.notice("advertising started")
        Stage0Diagnostics.log(
            "advertising_start process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
        onMain {
            self.ready = false
            self.status = "正在启动蓝牙广播"
        }
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager,
        error: Error?
    ) {
        guard started else { return }
        if let error {
            onMain {
                self.ready = false
                self.status = "蓝牙广播失败"
            }
            logger.error(
                "advertising failed: \(error.localizedDescription, privacy: .public)"
            )
            Stage0Diagnostics.log(
                "advertising_failed process=\(Stage0Diagnostics.processId) " +
                "error=\(error.localizedDescription)"
            )
            return
        }
        onMain {
            self.ready = true
            if !self.ownerName.isEmpty {
                self.status = "已配对并连接 \(self.ownerName)"
            } else {
                self.status = self.pairedHuaweiName.isEmpty
                    ? "已就绪，等待华为连接"
                    : "等待已配对的 \(self.pairedHuaweiName) 连接"
            }
        }
        Stage0Diagnostics.log(
            "advertising_ok process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
    }
}

enum Stage0Diagnostics {
    static let processId = String(UUID().uuidString.prefix(8))
    private static let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "Stage0"
    )

    static func log(_ message: String) {
        logger.notice("[STAGE0] \(message, privacy: .public)")
    }

    static func unixMilliseconds(_ date: Date = Date()) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func recordLaunch() {
        let defaults = UserDefaults.standard
        let count = defaults.integer(forKey: "stage0.launchCount") + 1
        defaults.set(count, forKey: "stage0.launchCount")
        defaults.set(Date().timeIntervalSince1970, forKey: "stage0.lastLaunchAt")
        log(
            "process_launch process=\(processId) count=\(count) " +
            "app_state=\(applicationState())"
        )
    }

    static func applicationState() -> String {
        // CoreBluetooth delivers background callbacks on `bleQueue`. Reading
        // UIApplication off the main thread is unsafe, so log the conservative
        // background state from the BLE queue.
        if !Thread.isMainThread {
            return "background"
        }
        switch UIApplication.shared.applicationState {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
}
