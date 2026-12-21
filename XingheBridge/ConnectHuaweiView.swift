import SwiftUI
import UIKit

/// 二维码按功能拆分：接续 18081、剪贴板 18082、图库 18080、文管 18083、日程 18084。
enum XingheConnectFeature: String, CaseIterable, Identifiable, Hashable {
    case continuity
    case clipboard
    case gallery
    case huaweiGallery
    case files
    case calendar

    var id: String { rawValue }

    var title: String {
        switch self {
        case .continuity: return "接续"
        case .clipboard: return "剪贴板"
        case .gallery: return "图库"
        case .huaweiGallery: return "华为图库"
        case .files: return "文管"
        case .calendar: return "日程"
        }
    }

    var port: UInt16 {
        switch self {
        case .continuity: return FileBridgeServer.continuityPort
        case .clipboard: return FileBridgeServer.clipboardPort
        case .gallery: return GalleryServer.shared.port
        case .huaweiGallery: return HuaweiGalleryServer.shared.port
        case .files: return FileBridgeServer.filesPort
        case .calendar: return CalendarBridgeServer.port
        }
    }

    var systemImage: String {
        switch self {
        case .continuity: return "arrow.triangle.branch"
        case .clipboard: return "doc.on.clipboard"
        case .gallery: return "photo.on.rectangle.angled"
        case .huaweiGallery: return "photo.stack"
        case .files: return "folder.badge.gearshape"
        case .calendar: return "calendar.badge.plus"
        }
    }

    /// Only iPhone-hosted features have a meaningful iPhone QR. Continuity and
    /// clipboard are hosted by Huawei on 18081/18082 and use the BLE endpoint.
    static let displayed: [XingheConnectFeature] = [
        .gallery,
        .huaweiGallery,
        .files,
        .calendar,
    ]
}

enum XingheConnectQR {
    static func url(
        feature: XingheConnectFeature,
        ip: String,
        token: String,
        deviceId: String
    ) -> String {
        "xhbr://connect?v=3&feature=\(feature.rawValue)&port=\(feature.port)" +
            "&ip=\(ip)&t=\(token)&id=\(deviceId)"
    }
}

/// 一张功能专用的二维码卡片。每个功能始终显示自己的 QR，不再用 Picker 切换。
struct FeatureQRCard: View {
    let feature: XingheConnectFeature
    let ip: String
    let token: String
    let deviceId: String
    var compact: Bool = false

    @ObservedObject private var huaweiGallery = HuaweiGalleryServer.shared
    @State private var copied = false

    private var url: String {
        let base = XingheConnectQR.url(
            feature: feature,
            ip: ip,
            token: token,
            deviceId: deviceId
        )
        if feature == .huaweiGallery,
           let share = huaweiGallery.metadataShare {
            return base + "&mk=" + share.qrKey
        }
        return base
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: feature.systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(XHPalette.primaryBlue)
                    .frame(width: 30, height: 30)
                    .background(XHPalette.primaryBlue.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(feature.title)二维码")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(XHPalette.text)
                    Text("端口 \(feature.port) · 华为扫这张码")
                        .font(.system(size: 11))
                        .foregroundStyle(XHPalette.secondaryText)
                }
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white)
                    .frame(
                        width: compact ? 168 : 218,
                        height: compact ? 168 : 218
                    )
                QRCodeView(text: url)
                    .frame(
                        width: compact ? 148 : 190,
                        height: compact ? 148 : 190
                    )
            }

            Text(url)
                .font(.system(size: compact ? 8.5 : 10.5, design: .monospaced))
                .foregroundStyle(XHPalette.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Button {
                UIPasteboard.general.string = url
                copied = true
            } label: {
                Text(copied ? "已复制" : "复制\(feature.title)连接码")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(XHPalette.primaryBlue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(XHPalette.primaryBlue.opacity(0.10))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(compact ? 12 : 16)
        .glassCard(radius: 20)
    }
}

/// 蓝牙保活是所有功能的前置条件。这个页面先讲清楚怎么连，
/// 再按功能给华为端二维码补齐各自的局域网端口。
struct ConnectHuaweiView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var notifications: NotificationCoordinator
    @ObservedObject private var bluetooth = XingheBLE.shared
    @ObservedObject private var gallery = GalleryServer.shared
    @ObservedObject private var huaweiGallery = HuaweiGalleryServer.shared
    @ObservedObject private var fileServer = FileBridgeServer.shared
    @ObservedObject private var calendar = CalendarBridgeServer.shared
    @Environment(\.dismiss) private var dismiss

    private var connected: Bool {
        bluetooth.connectedCount > 0
    }

    private var pairingSummary: String {
        if !bluetooth.pairedHuaweiName.isEmpty {
            return "已配对：\(bluetooth.pairedHuaweiName)"
        }
        return bluetooth.hasStoredPairing
            ? "已保存配对记录（设备名缺失，点“解除配对”可重置）"
            : "未配对"
    }

    private var ip: String {
        FileBridgeServer.shared.currentIPAddress()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                introCard
                statusCard
                stepsCard
                featureLinks
                currentQRCard
                directCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
        .background(
            LinearGradient(
                colors: [XHPalette.backgroundTop, XHPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .navigationTitle("连接华为")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("蓝牙用于接续，局域网用于图库")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(XHPalette.text)
            Text("接续、剪贴板和 Siri 依赖蓝牙保活；华为图库、分布式文管和日程走局域网，可按需直接开启；现有分布式图库保持原有控制逻辑。华为 BLELive 需要时再手动连接蓝牙。")
                .font(.system(size: 14))
                .foregroundStyle(XHPalette.secondaryText)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(connected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(connected ? "蓝牙已连接" : "等待华为连接")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(XHPalette.text)
                Spacer()
                Text("\(bluetooth.connectedCount) 台")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(connected ? Color.green : Color.orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        (connected ? Color.green : Color.orange).opacity(0.12)
                    )
                    .clipShape(Capsule())
            }

            Text(bluetooth.status)
                .font(.system(size: 13))
                .foregroundStyle(XHPalette.secondaryText)

            Text(pairingSummary)
            .font(.system(size: 12))
            .foregroundStyle(XHPalette.secondaryText)

            HStack(spacing: 10) {
                Button(bluetooth.started ? "断开连接" : "开始连接") {
                    if bluetooth.started {
                        bluetooth.stop()
                    } else {
                        bluetooth.start()
                    }
                }
                .buttonStyle(.borderedProminent)

                if bluetooth.hasStoredPairing {
                    Button("解除配对") {
                        bluetooth.clearPairing()
                    }
                    .buttonStyle(.bordered)
                }
            }

            Text("通知权限：\(notifications.authorizationStatus)")
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)

            if !notifications.scheduleMessage.isEmpty {
                Text(notifications.scheduleMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(XHPalette.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接步骤")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(XHPalette.text)

            step(1, "iPhone 打开星河桥", "允许蓝牙和通知。星河桥会自动广播 XHBR，不需要先点“我要发送”。")
            step(2, "华为打开 BLELive", "允许蓝牙。BLELive 会扫描并连接最近的星河桥。")
            step(3, "需要时再连蓝牙", "剪贴板、接续和 Siri 要等待“蓝牙已连接”；华为图库只需要同一 Wi-Fi/热点，不要求先连蓝牙。")
            step(4, "进入功能页扫码", "先在图库/华为图库/文管/日程页开启对应功能，再扫该页的二维码。图库与华为图库共用 18080，只能开一个；接续 18081、剪贴板 18082 由华为监听，走 BLE 自动端点。")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private func step(_ index: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(XHPalette.primaryBlue))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(XHPalette.text)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(XHPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var featureLinks: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("按功能连接")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(XHPalette.text)
            Text("二维码已经放到对应功能页。先进入功能并开启，再扫该页的二维码。图库与华为图库共用 18080，一次只能开启一个。")
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(XingheConnectFeature.displayed) { feature in
                NavigationLink {
                    FeatureDetailView(feature: module(for: feature))
                } label: {
                    FeatureLinkRow(
                        feature: feature,
                        running: isRunning(feature)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    @ViewBuilder
    private var currentQRCard: some View {
        if let feature = runningFeature {
            CurrentFeatureQRCard(
                feature: feature,
                ip: ip,
                token: token(for: feature),
                deviceId: settings.deviceId
            )
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("当前没有运行中的局域网功能")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(XHPalette.text)
                Text("先进入上面的功能页开启，再在功能页扫对应的二维码。")
                    .font(.system(size: 12))
                    .foregroundStyle(XHPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .glassCard(radius: 20)
        }
    }

    private var runningFeature: XingheConnectFeature? {
        XingheConnectFeature.displayed.first { isRunning($0) }
    }

    private func isRunning(_ feature: XingheConnectFeature) -> Bool {
        switch feature {
        case .gallery: return gallery.running
        case .huaweiGallery: return huaweiGallery.running
        case .files: return fileServer.isListening(scope: .files)
        case .calendar: return calendar.running
        default: return false
        }
    }

    private func module(for feature: XingheConnectFeature) -> FeatureModule {
        switch feature {
        case .gallery: return .gallery
        case .huaweiGallery: return .huaweiGallery
        case .files: return .files
        case .calendar: return .calendar
        default: return .gallery
        }
    }

    private var directCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网入口")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XHPalette.text)
            directRow("IP", ip)
            directRow("接续（华为监听）", "18081")
            directRow("剪贴板（华为监听）", "18082")
            directRow("分布式图库（iPhone 监听）", "18080")
            directRow("分布式图库-华为图库（iPhone 监听）", "18080")
            directRow("分布式文管（iPhone 监听）", "18083")
            directRow("图库 Token", HuaweiGalleryServer.shared.token)
            directRow("其他 Token", FileBridgeServer.shared.token)
            Text("如果二维码里的 IP 是“-”，先打开任意一个网络功能，或者让 iPhone 连上 Wi-Fi/热点后再进入本页。")
                .font(.system(size: 11))
                .foregroundStyle(XHPalette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private func directRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XHPalette.text)
                .textSelection(.enabled)
        }
    }

    private func token(for feature: XingheConnectFeature) -> String {
        switch feature {
        case .gallery: return gallery.token
        case .huaweiGallery: return huaweiGallery.token
        case .files: return fileServer.token
        case .calendar: return calendar.token
        case .continuity, .clipboard: return FileBridgeServer.shared.token
        }
    }
}

private struct FeatureLinkRow: View {
    let feature: XingheConnectFeature
    let running: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: feature.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(XHPalette.primaryBlue)
                .frame(width: 34, height: 34)
                .background(XHPalette.primaryBlue.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(feature.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(XHPalette.text)
                Text("端口 \(feature.port) · " + (running ? "运行中" : "未开启"))
                    .font(.system(size: 11))
                    .foregroundStyle(XHPalette.secondaryText)
            }

            Spacer(minLength: 8)
            Text(running ? "运行中" : "去开启")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(running ? Color.green : XHPalette.primaryBlue)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

private struct CurrentFeatureQRCard: View {
    let feature: XingheConnectFeature
    let ip: String
    let token: String
    let deviceId: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前运行功能：\(feature.title)")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XHPalette.text)
            FeatureQRCard(
                feature: feature,
                ip: ip,
                token: token,
                deviceId: deviceId,
                compact: true
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
