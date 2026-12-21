import SwiftUI
import UIKit

struct HuaweiGalleryView: View {
    @StateObject private var server = HuaweiGalleryServer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("分布式图库-华为图库", systemImage: "photo.stack")
                .font(.headline)

            HStack(spacing: 8) {
                Circle()
                    .fill(server.running ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(server.status)
                    .font(.subheadline)
                    .foregroundStyle(server.running ? Color.green : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                infoRow("相册", "\(server.albumCount) 个")
                infoRow("照片/视频", "\(server.photoCount) 项")
                infoRow("权限", server.authStatus)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("服务地址")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(pingAddress)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .textSelection(.enabled)
            }

            Text("Token: \(server.token)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if server.running {
                VStack(alignment: .leading, spacing: 8) {
                    Text("元数据访问")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if server.metadataShare != nil {
                        Button("关闭完整元数据共享") {
                            server.setMetadataSharing(false)
                        }
                        .buttonStyle(.bordered)
                        Text("已开启，30 分钟内有效。二维码会自动带上元数据密钥，请让华为重新扫码。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("允许访问所有元数据") {
                            server.setMetadataSharing(true)
                        }
                        .buttonStyle(.borderedProminent)
                        Text("开启后，扫码者可读取已授权图库的拍摄位置、相册、识别文字、分类和文件特征；30 分钟后自动关闭。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if server.localScan != nil {
                    Button("取消统计") { server.cancelLocalScan() }
                } else if server.metadataShare == nil {
                    Button("统计本机全部元数据") { server.countMetadata() }
                }
                if !server.metadataStatus.isEmpty {
                    Text(server.metadataStatus).font(.caption.monospacedDigit()).textSelection(.enabled)
                }
                Text("仅统计时不发送数据。按每个媒体和相册的 UTF-8 JSON 字节求和，不含文件及缩略图。计算需读取本机原件并识别图像，请保持前台。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("服务由控制中心的“分布式图库-华为图库”功能管理。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("请返回本页上方，通过“功能开关”启动华为图库。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if server.authStatus == "仅部分照片" {
                Text("仅部分照片：请到 设置 → 星河桥 → 照片 选择「完全访问」")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }

            if !server.lastRequest.isEmpty {
                Text("最近请求：\(server.lastRequest)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Text("保持本 App 在前台才能提供图库服务。华为手机连上本机热点或同一 Wi-Fi 后，用它显示的地址访问。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task { await server.refreshCounts() }
    }

    private var pingAddress: String {
        "http://\(server.localIP):\(server.port)/v1/ping?t=\(server.token)"
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit())
        }
    }
}
