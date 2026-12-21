import AppIntents
import Combine
import SwiftUI
import UIKit

struct FeatureRow: View {
    let feature: FeatureModule
    @ObservedObject private var modules = ModuleManager.shared

    private var isActive: Bool {
        modules.activeFeature == feature
    }

    private var isRunning: Bool {
        modules.isPreciselyRunning(feature)
    }

    private var statusText: String {
        if isRunning { return "运行中" }
        if isActive, modules.state.isBusy { return modules.state.title }
        if isActive { return "异常" }
        return "未开启"
    }

    private var statusColor: Color {
        if isRunning { return .green }
        if !isActive { return .secondary }
        switch modules.state {
        case .starting, .stopping: return .blue
        case .error: return .red
        case .off, .running: return .orange
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: feature.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? XHPalette.primaryBlue : XHPalette.secondaryText)
                .frame(width: 34, height: 34)
                .background(
                    (isActive ? XHPalette.primaryBlue : XHPalette.secondaryText)
                        .opacity(0.10)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(feature.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                Text(feature.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(statusText)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(statusColor.opacity(0.10))
                .clipShape(Capsule())
        }
        .padding(.vertical, 3)
    }
}

struct FeatureDetailView: View {
    let feature: FeatureModule

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var notifications: NotificationCoordinator
    @ObservedObject private var bluetooth = XingheBLE.shared
    @ObservedObject private var modules = ModuleManager.shared
    @ObservedObject private var clipboard = ClipboardSync.shared
    @ObservedObject private var crossClipboard = CrossClipboardBridge.shared
    @ObservedObject private var fileServer = FileBridgeServer.shared
    @ObservedObject private var gallery = GalleryServer.shared
    @ObservedObject private var huaweiGallery = HuaweiGalleryServer.shared

    @State private var showConnect = false
    @State private var showFileManager = false
    @State private var message = ""
    @AppStorage("xinghe.shortcutRunName") private var customShortcutName = ""
    private let crossClipboardRefreshTimer = Timer.publish(
        every: 1,
        on: .main,
        in: .common
    ).autoconnect()

    private var isActive: Bool {
        modules.isPreciselyRunning(feature)
    }

    private var isSelectedButMismatched: Bool {
        modules.activeFeature == feature && !isActive
    }

    private var bleConnected: Bool {
        bluetooth.connectedCount > 0
    }

    private var requiresBLE: Bool {
        feature != .calendar && feature != .huaweiGallery
    }

    private var calendarAuthState: CalendarKitWriter.AuthState {
        CalendarKitWriter.currentAuthStateValue()
    }

    private var calendarAuthReady: Bool {
        calendarAuthState == .authorized || calendarAuthState == .limited
    }

    private var calendarAuthText: String {
        switch calendarAuthState {
        case .authorized: return "已允许（完全访问）"
        case .limited: return "已允许（仅写入）"
        case .denied: return "已拒绝"
        case .notDetermined: return "尚未授权"
        case .unavailable: return "设备不支持"
        }
    }

    var body: some View {
        List {
            Section {
                connectionBanner
            }

            Section("使用前必读") {
                guideContent
            }

            Section("连接与资源") {
                resourceRows
            }

            Section("功能开关") {
                primaryButton
                if !modules.lastError.isEmpty {
                    Text(modules.lastError)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
                if isSelectedButMismatched {
                    Text(listeningMismatchText)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                    Button("强制切回\(feature.title)") {
                        Task {
                            await modules.activate(feature, force: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if feature == .continuity {
                Section {
                    receivedHuaweiContent
                } header: {
                    HStack {
                        Label("华为发来的内容", systemImage: "tray.full.fill")
                        Spacer()
                        Text("\(notifications.receivedEvents.count) 条")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if feature == .agent {
                Section {
                    agentShortcutsContent
                } header: {
                    Label("快捷指令与自动化", systemImage: "square.stack.3d.up.fill")
                }
            }

            if feature == .crossClipboard {
                Section {
                    crossClipboardShortcutSetup
                } header: {
                    Label("独立快捷指令", systemImage: "square.stack.3d.up.fill")
                }
            }

            if isActive {
                Section("使用中") {
                    activeContent
                }
            }

            if let qrFeature = connectFeature {
                FeatureConnectSection(
                    qrFeature: qrFeature,
                    token: connectToken(for: qrFeature),
                    isActive: isActive,
                    ip: fileServer.currentIPAddress(),
                    deviceId: settings.deviceId,
                    hint: qrHintText
                )
            }

            Section("常见问题") {
                faqContent
            }
        }
        .listStyle(.insetGrouped)
        .onAppear {
            notifications.reloadReceivedEvents()
            crossClipboard.refresh()
        }
        .onReceive(crossClipboardRefreshTimer) { _ in
            guard feature == .crossClipboard else { return }
            crossClipboard.refresh()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.willEnterForegroundNotification
            )
        ) { _ in
            notifications.reloadReceivedEvents()
        }
        .navigationTitle(feature.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showConnect) {
            NavigationStack {
                ConnectHuaweiView()
                    .environmentObject(settings)
                    .environmentObject(notifications)
            }
        }
        .sheet(isPresented: $showFileManager) {
            FileFolderManagerView()
        }
    }

    // MARK: - 连接横幅

    private var connectionBanner: some View {
        Button {
            showConnect = true
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(bannerDotColor)
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 3) {
                    Text(bannerTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(currentFeatureLine)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private var bannerDotColor: Color {
        if feature == .calendar || feature == .huaweiGallery {
            return modules.isPreciselyRunning(feature)
                ? Color.green
                : Color.orange
        }
        return bleConnected ? Color.green : Color.orange
    }

    private var bannerTitle: String {
        if feature == .calendar {
            return modules.isPreciselyRunning(.calendar)
                ? "日程服务 · 运行中"
                : "日程服务 · 等待开启"
        }
        if feature == .huaweiGallery {
            return modules.isPreciselyRunning(.huaweiGallery)
                ? "华为图库 · 运行中"
                : "华为图库 · 等待开启"
        }
        return bleConnected
            ? "蓝牙保活 · 已连接"
            : "蓝牙保活 · 等待连接"
    }

    private var currentFeatureLine: String {
        if let active = modules.activeFeature {
            let detail = modules.isPreciselyRunning(active)
                ? "运行中"
                : "未就绪"
            return "当前：\(active.title) · \(detail)"
        }
        return "当前：仅蓝牙保活"
    }

    // MARK: - 使用说明

    @ViewBuilder
    private var guideContent: some View {
        switch feature {
        case .clipboard:
            guideStep(1, "iPhone 打开星河桥", "允许蓝牙和通知。蓝牙保活显示“已连接”后，iPhone 的剪贴板变化会在心跳窗口内被读取。")
            guideStep(2, "华为打开 BLELive", "BLELive 监听 18082；iPhone 读取剪贴板后直接 POST 到华为，失败才走 BLE/relay 兜底。")
            guideStep(3, "复制后取用", "在 iPhone 复制文本，然后让华为亮屏或点“请求 iPhone 同步剪贴板”。iOS 后台静默读取仍受系统限制。")
        case .crossClipboard:
            guideStep(1, "开启跨OS剪贴板", "允许蓝牙和通知，保持蓝牙保活连接。华为发起拉取时会发送独立通知“跨OS剪贴板拉取”，由新建的独立快捷指令自动化回传当前剪贴板。")
            guideStep(2, "新建独立快捷指令", "在“快捷指令”App 新建独立快捷指令和自动化（例如命名“跨OS剪贴板”），不要复用“验证码自动发到华为”；自动化选择“收到来自星河桥的通知”，通知来源选“星河桥”（支持标题过滤的系统可再匹配“跨OS剪贴板拉取”），依次添加“获取剪贴板”，搜索“星河桥”并添加“星河桥 · 回传跨OS剪贴板”，最后关闭“运行前询问”。")
            guideStep(3, "回到华为使用", "在华为 BLELive 打开“跨OS剪贴板”，解锁或点“粘贴 iPhone”时主动拉取；内容先进入预览，点击后才上屏，不覆盖华为系统剪贴板。")
        case .continuity:
            guideStep(1, "先连蓝牙", "两端蓝牙保活显示已连接。接续 18081 由华为监听，iPhone 只保存 BLE 发来的华为地址，不监听本机 18081。")
            guideStep(2, "iPhone 开启接续", "在控制中心开启“跨设备接续”，确认已收到华为直推地址和 Token。")
            guideStep(3, "从分享面板发送", "Safari 或其他 App 分享网页、文本或文件，选择“发送到华为”。华为 BLELive 的接续页会出现卡片。")
        case .files:
            guideStep(1, "iPhone 开启文管", "开启“分布式文管”后，18083 只会开放 `/v1/fs` 路由；共享目录授权一次即可长期使用。")
            guideStep(2, "华为扫码或手填", "BLELive → 分布式文管 → 点“扫码连接文管”，扫 iPhone 的文管二维码（18083）；也可手动填 IP、18083、Token。")
            guideStep(3, "浏览与传输", "华为可以列目录、预览、下载、上传、改名和删除；iPhone 需要保持星河桥前台。")
        case .gallery:
            guideStep(1, "iPhone 开启图库", "开启“分布式图库”，允许照片访问；18080 只会在该功能开启时监听。")
            guideStep(2, "华为进入图库页", "BLELive → 分布式图库 → 点“扫码连接图库”，扫 iPhone 的图库二维码（18080）；也可手动填 IP、18080、Token。")
            guideStep(3, "浏览与保存", "在华为看相册、时刻、搜索和预览；可以把照片保存到华为，也可以从华为相册上传到 iPhone。")
        case .huaweiGallery:
            guideStep(1, "iPhone 开启华为图库", "开启“分布式图库-华为图库”，允许照片访问；无需先连蓝牙，18080 只会在该功能开启时监听。")
            guideStep(2, "华为系统图库连接", "BLELive → 分布式图库-华为图库 → 扫本页的华为图库二维码，或手动填写 IP、18080、Token 和 xhbr:// 路由。")
            guideStep(3, "浏览与保存", "在华为系统图库里看相册、时刻、搜索和预览；也可以把照片保存到华为，或从华为相册上传到 iPhone。")
        case .calendar:
            guideStep(1, "iPhone 开启日程", "开启“日程同步”，允许完整日历访问；18084 只会在该功能开启时监听。")
            guideStep(2, "连同一个局域网", "iPhone 与发送端连同一 WiFi/热点，记下本页显示的 http://IP:18084 和 Token。")
            guideStep(3, "发送日程", "用 curl 或脚本 POST /v1/calendar/event?t=Token，iPhone 用 EventKit 写入本机日历。")
        case .agent:
            guideStep(1, "连接蓝牙", "两端蓝牙保活显示已连接；华为通过 BLE 把 IP 和 18087 直连端口写给 iPhone。")
            guideStep(2, "开启 Siri 指令", "在控制中心开启 Siri 指令；不需要配置 Relay。")
            guideStep(3, "对 Siri 说话", "例如“用星河桥找我的华为”“用星河桥让华为导航回家”。华为 BLELive 需要保持在线。")
            guideStep(4, "添加快捷指令或自动化", "在下方“快捷指令与自动化”获取验证码自动发到华为；也可打开快捷指令，自行添加星河桥动作。")
        }
    }

    private func guideStep(_ index: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(XHPalette.primaryBlue))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 资源状态

    @ViewBuilder
    private var resourceRows: some View {
        if feature == .calendar {
            resourceRow(
                "日历权限",
                value: calendarAuthText,
                ok: calendarAuthReady
            )
        } else if feature == .huaweiGallery {
            resourceRow(
                "华为图库服务",
                value: huaweiGallery.running ? "运行中" : "未开启",
                ok: huaweiGallery.running
            )
            resourceRow(
                "局域网地址",
                value: huaweiGallery.localIP,
                ok: huaweiGallery.localIP != "-"
            )
        } else {
            resourceRow(
                "蓝牙保活",
                value: bleConnected ? "已连接" : "等待连接",
                ok: bleConnected
            )
        }

        if feature == .crossClipboard {
            resourceRow(
                "华为回传端口",
                value: crossClipboard.endpointText(),
                ok: ContinuityConfig.load().isDirectConfigured
            )
            resourceRow(
                "待响应请求",
                value: crossClipboard.hasPendingRequest
                    ? crossClipboard.pendingRequestId
                    : "无",
                ok: !crossClipboard.hasPendingRequest
            )
            resourceRow(
                "最近响应",
                value: crossClipboard.lastResultMessage.isEmpty
                    ? "暂无"
                    : crossClipboard.lastResultMessage,
                ok: !crossClipboard.lastResultMessage.isEmpty
            )
        }

        if let port = feature.servicePort {
            resourceRow(
                (feature == .continuity || feature == .clipboard)
                    ? "华为接收端"
                    : "本机监听",
                value: portStatusText(port, for: feature),
                ok: portIsReady(port, for: feature)
            )
        }

        if feature != .agent,
           feature != .gallery,
           feature != .huaweiGallery,
           feature != .crossClipboard {
            resourceRow(
                "局域网地址",
                value: FileBridgeServer.shared.currentIPAddress(),
                ok: FileBridgeServer.shared.currentIPAddress() != "-"
            )
        }

        resourceRow(
            "Relay",
            value: settings.isConfigured ? "已配置" : "未配置",
            ok: settings.isConfigured
        )

        if feature == .continuity {
            resourceRow(
                "共享存储",
                value: settings.sharedGroupAvailable ? "App Group 已启用" : "不可用",
                ok: settings.sharedGroupAvailable
            )
        }
    }

    private func portIsReady(
        _ port: String,
        for feature: FeatureModule
    ) -> Bool {
        if port == "18080" {
            switch feature {
            case .gallery:
                return gallery.running && gallery.port == 18080
            case .huaweiGallery:
                return huaweiGallery.running && huaweiGallery.port == 18080
            default:
                return false
            }
        }
        if port == "18084" {
            return CalendarBridgeServer.shared.running
        }
        if port == "18081" || port == "18082" {
            if port == "18081" {
                return continuityReceiverConfigured
                    && modules.continuityProbeAt != nil
            }
            return continuityReceiverConfigured
        }
        guard let scope = bridgeScope(for: feature) else { return false }
        return fileServer.isListening(scope: scope)
    }

    private func portStatusText(
        _ port: String,
        for feature: FeatureModule
    ) -> String {
        if port == "18080" {
            switch feature {
            case .gallery:
                return gallery.running ? "已监听 18080" : "未监听 18080"
            case .huaweiGallery:
                return huaweiGallery.running ? "已监听 18080" : "未监听 18080"
            default:
                return "未监听 18080"
            }
        }
        if port == "18084" {
            if CalendarBridgeServer.shared.running {
                return "已监听 18084 · \(CalendarBridgeServer.shared.localIP)"
            }
            return CalendarBridgeServer.shared.status
        }
        if port == "18081" {
            if modules.isPreciselyRunning(.continuity) {
                return "18081 · 华为已就绪"
            }
            return continuityReceiverConfigured
                ? "18081 · 华为监听（未探测）"
                : "18081 · 等待华为端点"
        }
        if port == "18082" {
            return continuityReceiverConfigured
                ? "18082 · 华为监听"
                : "18082 · 等待华为端点"
        }
        guard let scope = bridgeScope(for: feature) else {
            return "未监听 \(port)"
        }
        if fileServer.isListening(scope: scope) {
            return "实际监听 \(fileServer.listeningPort ?? 0)"
        }
        if let actual = fileServer.listeningPort {
            let occupiedBy = fileServer.listeningScopes
                .map(scopeTitle)
                .sorted()
                .joined(separator: "、")
            return "未监听 \(port)（当前 \(actual) \(occupiedBy)占用）"
        }
        return "未监听 \(port)"
    }

    private func bridgeScope(for feature: FeatureModule) -> FileBridgeScope? {
        switch feature {
        case .files: return .files
        case .continuity: return .continuity
        case .clipboard, .crossClipboard, .gallery, .huaweiGallery, .calendar, .agent: return nil
        }
    }

    private func scopeTitle(_ scope: FileBridgeScope) -> String {
        switch scope {
        case .clipboard: return "剪贴板"
        case .continuity: return "接续兼容"
        case .files: return "文管"
        }
    }

    private var continuityReceiverConfigured: Bool {
        guard bleConnected else { return false }
        return ContinuityConfig.load().isDirectConfigured
    }

    private var listeningMismatchText: String {
        if feature == .continuity || feature == .clipboard {
            let port = feature.servicePort ?? "无"
            if !continuityReceiverConfigured {
                return "\(feature.title)已选择，但华为 \(port) 端点未配置。iPhone 不监听该接收端口属于正常。"
            }
            let reason = modules.lastError.isEmpty
                ? "尚未完成启动校验"
                : modules.lastError
            return "\(feature.title)未就绪：\(reason)"
        }
        if feature == .crossClipboard {
            let reason = modules.lastError.isEmpty
                ? "尚未就绪，请确认蓝牙连接和华为回传端点"
                : modules.lastError
            return "\(feature.title)未就绪：\(reason)"
        }
        if feature == .calendar {
            let reason = modules.lastError.isEmpty
                ? CalendarBridgeServer.shared.status
                : modules.lastError
            return "日程同步未就绪：\(reason)"
        }
        if feature == .gallery {
            let reason = modules.lastError.isEmpty
                ? gallery.status
                : modules.lastError
            return "分布式图库未就绪：\(reason)"
        }
        if feature == .huaweiGallery {
            let reason = modules.lastError.isEmpty
                ? huaweiGallery.status
                : modules.lastError
            return "华为图库未就绪：\(reason)"
        }
        let expected = feature.servicePort ?? "无"
        let actual = fileServer.listeningPort.map { String($0) } ?? "无"
        let scopes = fileServer.listeningScopes
            .map(scopeTitle)
            .sorted()
            .joined(separator: "、")
        return "\(feature.title)已选择，但实际监听 \(actual)（\(scopes.isEmpty ? "无" : scopes)），要求 \(expected)。"
    }

    private func resourceRow(_ title: String, value: String, ok: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 13))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ok ? Color.secondary : Color.orange)
        }
    }

    // MARK: - 开启/停止

    private var primaryButton: some View {
        Button {
            if !bleConnected && requiresBLE {
                showConnect = true
                return
            }
            Task {
                if isActive {
                    await modules.deactivate()
                } else {
                    await modules.activate(
                        feature,
                        force: isSelectedButMismatched
                    )
                }
            }
        } label: {
            HStack(spacing: 8) {
                if modules.isSwitching || modules.state.isBusy {
                    ProgressView()
                        .tint(.white)
                }
                Text(primaryButtonTitle)
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .foregroundStyle(.white)
            .background(
                isActive ? Color.red.opacity(0.88) : XHPalette.primaryBlue
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(modules.isSwitching || modules.state.isBusy)
    }

    private var primaryButtonTitle: String {
        if modules.isSwitching || modules.state.isBusy {
            return modules.state.title
        }
        if !bleConnected && requiresBLE {
            return "去连接华为"
        }
        if isActive {
            return "停止\(feature.title)"
        }
        if isSelectedButMismatched {
            return "强制切回\(feature.title)"
        }
        return "开启\(feature.title)"
    }

    private var connectFeature: XingheConnectFeature? {
        switch feature {
        case .gallery: return .gallery
        case .huaweiGallery: return .huaweiGallery
        case .files: return .files
        case .calendar: return .calendar
        default: return nil
        }
    }

    private func connectToken(for feature: XingheConnectFeature) -> String {
        switch feature {
        case .gallery: return gallery.token
        case .huaweiGallery: return huaweiGallery.token
        case .files: return fileServer.token
        case .calendar: return CalendarBridgeServer.shared.token
        default: return ""
        }
    }

    private var qrHintText: String {
        if isActive && fileServer.currentIPAddress() == "-" {
            return "iPhone 还没有局域网地址，先连接 Wi-Fi 或热点。"
        }
        if !isActive {
            if feature == .gallery && huaweiGallery.running {
                return "华为图库正在占用 18080，先到“分布式图库-华为图库”停止它。"
            }
            if feature == .huaweiGallery && gallery.running {
                return "分布式图库正在占用 18080，先到“分布式图库”停止它。"
            }
            return "先开启\(feature.title)，这里会出现对应的连接二维码。"
        }
        return ""
    }

    // MARK: - 使用中

    @ViewBuilder
    private var activeContent: some View {
        switch feature {
        case .clipboard:
            clipboardContent
        case .crossClipboard:
            crossClipboardContent
        case .continuity:
            continuityContent
        case .files:
            filesContent
        case .gallery:
            galleryContent
        case .huaweiGallery:
            HuaweiGalleryView()
        case .calendar:
            CalendarBridgeView()
        case .agent:
            agentContent
        }
    }

    @ViewBuilder
    private var clipboardContent: some View {
        clipboardControls
        clipboardReadout
    }

    @ViewBuilder
    private var clipboardControls: some View {
        Toggle("后台监听 iPhone 剪贴板", isOn: $clipboard.enabled)
        Toggle("优先使用局域网直连", isOn: $clipboard.directEnabled)

        if !clipboard.directEnabled {
            TextField("huawei-demo", text: $settings.clipboardTargetDeviceId)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Button("立即读取当前剪贴板") {
            clipboard.testRead()
        }

        Button("立即发送当前剪贴板到华为") {
            clipboard.sendCurrentClipboardNow()
        }

        Button("发送剪贴板同步测试通知") {
            Task {
                await notifications.scheduleClipboardSyncRequest(
                    nonce: UInt32.random(in: 1...UInt32.max),
                    receivedAt: Date(),
                    appState: Stage0Diagnostics.applicationState()
                )
            }
        }
    }

    @ViewBuilder
    private var clipboardReadout: some View {
        LabeledContent("状态", value: clipboard.status)
        LabeledContent("后台读取次数", value: "\(clipboard.backgroundReads)")
        LabeledContent("最近字符数", value: "\(clipboard.lastReadCharacters)")

        if let lastReadAt = clipboard.lastReadAt {
            LabeledContent(
                "最近读取",
                value: lastReadAt.formatted(date: .omitted, time: .standard)
            )
        }

        Text(clipboard.lastProbe)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

        if !clipboard.lastError.isEmpty {
            Text(clipboard.lastError)
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }

        Text("iOS 可能在首次读取时弹出“允许粘贴”。系统拒绝时，后台监听无法绕过。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var crossClipboardContent: some View {
        LabeledContent(
            "华为回传端口",
            value: crossClipboard.endpointText()
        )
        LabeledContent(
            "待响应请求",
            value: crossClipboard.hasPendingRequest
                ? crossClipboard.pendingRequestId
                : "无"
        )
        if crossClipboard.hasPendingRequest {
            LabeledContent(
                "过期时间",
                value: crossClipboard.pendingExpiresAt?.formatted(
                    date: .omitted,
                    time: .standard
                ) ?? "未设置"
            )
        }
        LabeledContent(
            "最近响应",
            value: crossClipboard.lastResultMessage.isEmpty
                ? "暂无"
                : crossClipboard.lastResultMessage
        )
        if let lastResultAt = crossClipboard.lastResultAt {
            LabeledContent(
                "响应时间",
                value: lastResultAt.formatted(
                    date: .omitted,
                    time: .standard
                )
            )
        }
        LabeledContent("响应次数", value: "\(crossClipboard.responseCount)")

        Button("用当前剪贴板响应") {
            Task { @MainActor in
                let msg = await crossClipboard.respondWithCurrentClipboard()
                message = msg
            }
        }
        .disabled(!crossClipboard.hasPendingRequest)

        Button("模拟华为拉取") {
            Task { @MainActor in
                message = await crossClipboard.simulatePullRequest()
            }
        }
        .buttonStyle(.bordered)

        Text("回传失败后，只要待响应请求尚未过期，可直接再次点击“用当前剪贴板响应”重试；过期后请让华为重新拉取。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var crossClipboardShortcutSetup: some View {
        Text("可直接一键导入「回传跨OS剪贴板」；也可以手动新建独立快捷指令/自动化（不要复用“验证码自动发到华为”）。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Button("一键导入「回传跨OS剪贴板」") {
            openInShortcuts(XingheShortcutCatalog.crossClipboardReturn.iCloudURL)
        }
        .buttonStyle(.borderedProminent)

        Text("导入后确认：通知来源为“星河桥”（支持标题过滤时匹配“跨OS剪贴板拉取”）→ 获取剪贴板 → 星河桥 · 回传跨OS剪贴板，并关闭“运行前询问”。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Button("打开快捷指令 App") {
            openInShortcuts(URL(string: "shortcuts://")!)
        }
        .buttonStyle(.bordered)

        if #available(iOS 16.4, *) {
            ShortcutsLink()
        }

        Text("“模拟华为拉取”会发送独立通知“跨OS剪贴板拉取”并建立待响应请求，用于验证新快捷指令；自动预拉默认关闭，只支持纯文本。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var continuityContent: some View {
        LabeledContent("待补发", value: "\(ContinuityStore.shared.pendingCount) 条")
        LabeledContent(
            "华为探测",
            value: modules.continuityProbeAt?.formatted(
                date: .omitted,
                time: .standard
            ) ?? "未探测"
        )

        TextField("huawei-demo", text: $settings.continuityTargetDeviceId)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

        Button("立即补发待发送接续") {
            Task { @MainActor in
                let report = await ContinuityDelivery.shared.drain(
                    config: ContinuityConfig.load()
                )
                var parts: [String] = []
                if report.sent > 0 { parts.append("已发送 \(report.sent) 条") }
                if report.expired > 0 { parts.append("已过期 \(report.expired) 条") }
                if report.remaining > 0 { parts.append("剩余 \(report.remaining) 条") }
                if let error = report.error { parts.append("失败：\(error)") }
                message = parts.isEmpty ? "没有待发送记录" : parts.joined(separator: "；")
            }
        }

        Text("分享扩展会把 URL/文件直推华为 18081、文本直推 18082；失败只排队，不自动开启功能。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var receivedHuaweiContent: some View {
        if notifications.receivedEvents.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "tray")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(XHPalette.secondaryText)
                    .frame(width: 34, height: 34)
                    .background(Color.secondary.opacity(0.10))
                    .clipShape(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text("还没有收到华为内容")
                        .font(.system(size: 13, weight: .medium))
                    Text("在华为分享链接、文本或文件后会出现在这里；BLE 已连接时不需要把 BLELive 留在前台。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
        } else {
            ForEach(
                Array(notifications.receivedEvents.prefix(10)),
                id: \.eventId
            ) { event in
                Button {
                    openReceivedEvent(event)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: receivedKind(for: event).icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(receivedKind(for: event).tint)
                            .frame(width: 34, height: 34)
                            .background(receivedKind(for: event).tint.opacity(0.10))
                            .clipShape(
                                RoundedRectangle(
                                    cornerRadius: 10,
                                    style: .continuous
                                )
                            )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(receivedTitle(for: event))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(XHPalette.text)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Text(receivedKind(for: event).label)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(receivedKind(for: event).tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        receivedKind(for: event).tint.opacity(0.10)
                                    )
                                    .clipShape(Capsule())
                            }
                            Text(receivedSubtitle(for: event))
                                .font(.system(size: 11))
                                .foregroundStyle(XHPalette.secondaryText)
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                Text(receivedTime(for: event))
                                    .font(.system(size: 10))
                                    .foregroundStyle(XHPalette.secondaryText)
                                Spacer(minLength: 4)
                                Text(event.targetURL.isEmpty ? "查看" : "打开")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(XHPalette.primaryBlue)
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(XHPalette.primaryBlue)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.07))
                    .clipShape(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
            HStack {
                Button("刷新") {
                    notifications.reloadReceivedEvents()
                }
                .font(.system(size: 12))
                Spacer()
                Button("清空记录", role: .destructive) {
                    notifications.clearReceivedEvents()
                }
                .font(.system(size: 12))
            }
        }
    }

    @MainActor
    private func openReceivedEvent(_ event: BridgeEvent) {
        let target = event.targetURL.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if target.isEmpty || target == "xinghebridge://open" {
            message = event.body.isEmpty
                ? "这条内容没有可打开的链接"
                : event.body
            return
        }
        notifications.handleNotificationTap(targetURL: target)
    }

    private func receivedKind(
        for event: BridgeEvent
    ) -> (label: String, icon: String, tint: Color) {
        let target = event.targetURL.lowercased()
        if target.isEmpty || target.hasPrefix("xinghebridge://") {
            return ("文本", "text.alignleft", .orange)
        }
        if target.contains("bilibili.com") || target.contains("b23.tv") {
            return (
                "B站",
                "play.rectangle.fill",
                Color(red: 0.93, green: 0.30, blue: 0.52)
            )
        }
        if target.contains("douyin.com") || target.contains("iesdouyin.com") {
            return ("抖音", "play.rectangle.fill", .black)
        }
        if target.contains("xiaohongshu.com") || target.contains("xhslink.com") {
            return (
                "小红书",
                "book.fill",
                Color(red: 0.92, green: 0.16, blue: 0.24)
            )
        }
        if target.contains("/v1/fs/") || target.hasPrefix("file://") {
            return ("文件", "doc.fill", .blue)
        }
        return ("网页", "safari.fill", XHPalette.primaryBlue)
    }

    private func receivedTitle(for event: BridgeEvent) -> String {
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = event.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty ||
            title.contains("华为分享") ||
            title.contains("华为内容") {
            if !body.isEmpty { return body }
        }
        if !title.isEmpty { return title }
        return body.isEmpty ? "来自华为的内容" : body
    }

    private func receivedSubtitle(for event: BridgeEvent) -> String {
        let body = event.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty, body != receivedTitle(for: event) {
            return body
        }
        if let host = URL(string: event.targetURL)?.host, !host.isEmpty {
            return host
        }
        return event.targetURL
    }

    private func receivedTime(for event: BridgeEvent) -> String {
        guard let created = event.createdAt else { return "刚刚" }
        let date = Date(timeIntervalSince1970: created)
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder
    private var filesContent: some View {
        LabeledContent("服务状态", value: fileServer.status)
        LabeledContent("共享目录", value: "\(fileServer.rootCount) 个")
        LabeledContent("局域网地址", value: fileServer.localIP)

        Button("管理共享文件夹") {
            showFileManager = true
        }

        Button("复制连接地址") {
            UIPasteboard.general.string =
                "http://\(fileServer.localIP):\(fileServer.port)/v1/fs/ping?t=\(fileServer.token)"
            message = "已复制 \(fileServer.port) 文件服务地址"
        }

        Text("iOS 只允许访问用户亲自选择的目录；iPhone 需要保持星河桥前台。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var galleryContent: some View {
        LabeledContent("服务状态", value: gallery.status)
        LabeledContent("相册", value: "\(gallery.albumCount) 个")
        LabeledContent("照片/视频", value: "\(gallery.photoCount) 项")
        LabeledContent("照片权限", value: gallery.authStatus)

        Button("刷新统计") {
            Task { await gallery.refreshCounts() }
        }

        if gallery.authStatus == "仅部分照片" {
            Text("仅部分照片：请到 设置 → 星河桥 → 照片 选择“完全访问”。")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        }

        Text("18080 只在图库功能开启时监听；华为需要与 iPhone 在同一 Wi-Fi 或热点。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var agentContent: some View {
        LabeledContent("直连地址", value: agentDirectAddress)
        LabeledContent("目标华为", value: settings.continuityTargetDeviceId)
        LabeledContent("本机 Device ID", value: settings.deviceId)

        Button("检查直连") {
            message = agentDirectReady
                ? "华为直连已就绪，可以尝试对 Siri 说“用星河桥找我的华为”。"
                : "请先连接蓝牙，等待华为写入局域网 18087 直连地址。"
        }

        Text("Siri 示例：用星河桥找我的华为；用星河桥让华为导航回家；用星河桥把文字发到华为。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

        Text("Siri 指令走局域网 18087 直连华为，不需要 Relay。华为 BLELive 需要开启 Siri 指令并保持在线。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    private var agentPort: Int {
        ContinuityShared.settingsDefaults.integer(
            forKey: ContinuitySettingsKey.agentPort
        )
    }

    private var agentDirectHost: String {
        URLComponents(string: settings.directBaseURL)?.host ?? ""
    }

    private var agentDirectReady: Bool {
        agentPort > 0 && !agentDirectHost.isEmpty
    }

    private var agentDirectAddress: String {
        guard agentDirectReady else { return "等待蓝牙端点" }
        return "\(agentDirectHost):\(agentPort)"
    }

    // MARK: - Siri 快捷指令与自动化

    @ViewBuilder
    private var agentShortcutsContent: some View {
        ForEach(XingheShortcutCatalog.all) { preset in
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: preset.systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(XHPalette.primaryBlue)
                        .frame(width: 30, height: 30)
                        .background(XHPalette.primaryBlue.opacity(0.10))
                        .clipShape(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(preset.title)
                            .font(.system(size: 14, weight: .semibold))
                        Text(preset.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 10) {
                    Button(preset.primaryButtonTitle) {
                        openInShortcuts(preset.iCloudURL)
                    }
                    .buttonStyle(.borderedProminent)

                    if let shortcutName = preset.shortcutName {
                        Button("运行") {
                            runShortcut(named: shortcutName)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Text(preset.importHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }

        Text("Apple 自带能力")
            .font(.system(size: 12, weight: .semibold))
            .padding(.top, 6)

        appleCapabilityRow(
            "设置苹果闹钟",
            "在“快捷指令”新建快捷指令，添加“时钟 → 创建闹钟”动作并设置时间；也可以直接对 Siri 说“设一个明天早上 7 点的闹钟”。"
        )
        appleCapabilityRow(
            "查找苹果手机",
            "使用系统“查找”App，或对 Apple 的 Siri 说“查找我的 iPhone”。iOS 未向第三方 App 开放 Find My 接口，“播放声音”快捷指令动作只播放音频，不能定位手机；当前星河桥支持反向命令：对 Siri 说“用星河桥找我的华为”。"
        )

        Button("打开“快捷指令”App") {
            if let url = URL(string: "shortcuts://") {
                openInShortcuts(url)
            }
        }
        .buttonStyle(.bordered)

        if #available(iOS 16.4, *) {
            ShortcutsLink()
        }

        Text("打开“快捷指令”后搜索“星河桥”，可把“找我的华为”“让华为导航回家”“在华为打开地图”“发文字到华为”等动作加入自己的快捷指令或自动化。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        runCustomShortcutRow

        Text("验证码自动化需要星河桥已开启“Siri 指令”、允许本地网络权限，且华为 BLELive 的 Siri 指令在线。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var runCustomShortcutRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("运行我的快捷指令")
                .font(.system(size: 12, weight: .semibold))
            HStack(spacing: 8) {
                TextField("快捷指令名称", text: $customShortcutName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("运行") {
                    runShortcut(named: customShortcutName)
                }
                .buttonStyle(.bordered)
                .disabled(
                    customShortcutName.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty
                )
            }
            Text("在“快捷指令”里创建并命名后，在这里填名称即可一键运行；快捷指令里可以包含上面的星河桥动作。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func appleCapabilityRow(
        _ title: String,
        _ detail: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func runShortcut(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = "请先填写快捷指令名称。"
            return
        }
        guard let url = XingheShortcutURL.run(name: trimmed) else {
            message = "快捷指令名称无效。"
            return
        }
        openInShortcuts(url)
    }

    private func openInShortcuts(_ url: URL) {
        UIApplication.shared.open(url) { success in
            guard !success else { return }
            DispatchQueue.main.async {
                self.message = "打不开快捷指令，请确认系统已安装“快捷指令”App。"
            }
        }
    }

    // MARK: - FAQ

    @ViewBuilder
    private var faqContent: some View {
        switch feature {
        case .clipboard:
            Text("华为没有新剪贴板：确认 BLE 已连接、已收到华为端点，且 18082 推送可达；失败会走 BLE/relay 兜底。")
            Text("iOS 后台读不到：非越狱 iOS 没有后台静默读取剪贴板的公开 API；需要打开一次星河桥或使用 Shortcuts 通知自动化。")
        case .crossClipboard:
            Text("未收到回传：确认已新建独立快捷指令和自动化，不复用“验证码自动发到华为”；通知来源为“星河桥”（支持标题过滤的系统可匹配“跨OS剪贴板拉取”），动作依次是“获取剪贴板”→“星河桥 · 回传跨OS剪贴板”，并确认通知权限已开启且关闭“运行前询问”。")
            Text("拉取超时或失败：确认蓝牙已连接、华为 BLELive 的跨OS剪贴板已开启且 18088 可达；专注模式、通知摘要或锁屏权限可能拦截自动化。回传失败时，只要待响应请求未过期即可重试。")
            Text("只支持纯文本；不会覆盖华为系统剪贴板，点击“粘贴 iPhone”后才上屏。")
        case .continuity:
            Text("华为没有卡片：确认 BLE 已连接、华为端点已收到，且 18081 推送未被防火墙拦截。")
            Text("分享失败不算成功：记录会留在 App Group，华为重新在线后主 App 会自动重试。")
        case .files:
            Text("华为连不上 18083：确认星河桥前台、同一 Wi-Fi/热点、端口 18083、Token 正确，且文管功能已开启。")
            Text("iPhone 文件 App 看不到华为：FileProvider 挂载在 iOS 27 上仍可能失败；优先用华为端浏览 iPhone。")
        case .gallery:
            Text("华为看不到相册：确认 18080 已监听、照片权限为完全访问、两端在同一网络。")
            Text("只显示部分照片：到 iOS 设置 → 星河桥 → 照片改为“完全访问”。")
        case .huaweiGallery:
            Text("华为图库连不上 18080：确认只开启“分布式图库-华为图库”，现有“分布式图库”会占用同一端口。")
            Text("只显示部分照片：到 iOS 设置 → 星河桥 → 照片改为“完全访问”。")
        case .calendar:
            Text("连不上 18084：确认日程功能已开启、星河桥在前台、两台设备在同一 WiFi/热点，且请求带 ?t=<Token>。")
            Text("日程没写进去：到 iOS 设置 → 星河桥 → 日历确认权限；读取日程需要“完全访问”，仅写权限只能新增。")
        case .agent:
            Text("Siri 没反应：确认蓝牙已连接、华为端点已收到、BLELive 的 Siri 指令已开启且 18087 可达。")
            Text("不再需要 Relay；Relay 只保留给跨网络接续/分享等旧链路。")
            Text("华为只振动不弹通知：这台设备可能没有系统通知权限，应用内提示和振动仍是有效反馈。")
            Text("设置苹果闹钟：在快捷指令里添加 Apple 自带的“时钟 → 创建闹钟”动作即可，不需要星河桥扩展；如想放进星河桥一键导入，可在手机上创建并分享该快捷指令的 iCloud 链接。")
            Text("查找苹果手机：请用系统“查找”App，或对 Apple 的 Siri 说“查找我的 iPhone”；iOS 未向第三方开放 Find My 接口，“播放声音”快捷指令动作只播放音频，不能定位。")
            Text("验证码自动发到华为：点“获取并导入”后，如询问是否启用自动化请开启并关闭“运行前询问”；旧版 iOS 若只导入了动作，需要手动在“自动化”里添加短信通知触发。")
            Text("运行我的快捷指令没反应：确认名称与“快捷指令”App 里的名字完全一致，且该快捷指令已创建。")
        }
    }
}

struct Stage0InfoView: View {
    var body: some View {
        List {
            Section("阶段 0 测试") {
                Text("阶段 0 是“锁屏后台 BLE 唤醒”的验收工具，不是日常功能。")
                Text("iPhone 端只需要保持星河桥蓝牙保活；具体连接、触发和矩阵由华为 BLELive 的阶段 0 页面执行。")
                Text("已知结论：10 分钟锁屏矩阵未通过，不能把“碰一碰”当成已交付能力。")
                    .foregroundStyle(.orange)
            }
            Section("现在怎么做") {
                Text("1. 两端先连接蓝牙。")
                Text("2. 华为 BLELive → 阶段 0 测试 → 连接 iPhone。")
                Text("3. 按页面提示启动常温或低电量矩阵，期间不要点亮 iPhone。")
            }
        }
        .navigationTitle("阶段 0 测试")
    }
}

private struct FeatureConnectSection: View {
    let qrFeature: XingheConnectFeature
    let token: String
    let isActive: Bool
    let ip: String
    let deviceId: String
    let hint: String

    var body: some View {
        Section("扫码连接") {
            if isActive && ip != "-" {
                FeatureQRCard(
                    feature: qrFeature,
                    ip: ip,
                    token: token,
                    deviceId: deviceId,
                    compact: true
                )
            } else {
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
