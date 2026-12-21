import AppIntents
import Foundation
import SwiftUI

@main
@MainActor
struct XingheBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = AppSettings.shared
    @StateObject private var relay = RelayClient()
    @StateObject private var notifications = NotificationCoordinator.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(relay)
                .environmentObject(notifications)
                .onOpenURL { url in
                    if url.isFileURL {
                        InboxRouter.handle(urls: [url])
                    } else {
                        URLRouter.shared.handle(url)
                    }
                }
        }
    }
}

// MARK: - Siri / Shortcuts bridge

private struct HuaweiAgentConfig {
    let baseURL: String
    let token: String
    let sourceDeviceId: String
    let targetDeviceId: String

    static func load(defaults: UserDefaults = .standard) -> HuaweiAgentConfig? {
        let shared = ContinuityShared.settingsDefaults
        func stored(_ key: String) -> String {
            let value = shared.string(forKey: key) ?? defaults.string(forKey: key) ?? ""
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let directBase = stored(ContinuitySettingsKey.directBaseURL)
        let directToken = stored(ContinuitySettingsKey.directToken)
        let agentPort = shared.integer(forKey: ContinuitySettingsKey.agentPort)
        let directHost = URLComponents(string: directBase)?.host
        let directURL: String
        if let directHost, !directHost.isEmpty, agentPort > 0, !directToken.isEmpty {
            directURL = "http://\(directHost):\(agentPort)"
        } else {
            directURL = ""
        }

        // Siri is a LAN-only direct feature. Do not silently route commands
        // through the optional relay when the BLE endpoint is unavailable.
        let baseURL = directURL
        let token = directToken
        let sourceDeviceId = stored(ContinuitySettingsKey.deviceId).isEmpty
            ? "iphone-demo"
            : stored(ContinuitySettingsKey.deviceId)
        let targetDeviceId = stored(ContinuitySettingsKey.targetDeviceId).isEmpty
            ? "huawei-demo"
            : stored(ContinuitySettingsKey.targetDeviceId)
        guard !baseURL.isEmpty, !token.isEmpty, !sourceDeviceId.isEmpty, !targetDeviceId.isEmpty,
              let components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            return nil
        }
        return HuaweiAgentConfig(
            baseURL: baseURL,
            token: token,
            sourceDeviceId: sourceDeviceId,
            targetDeviceId: targetDeviceId
        )
    }
}

private enum HuaweiAgentError: LocalizedError {
    case notConfigured
    case featureDisabled
    case invalidURL
    case invalidResponse
    case http(Int, String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先连接蓝牙，等待华为写入局域网直连地址。"
        case .featureDisabled:
            return "请先在星河桥控制中心开启 Siri 指令。"
        case .invalidURL:
            return "华为直连地址无效。"
        case .invalidResponse:
            return "华为返回了无法解析的结果。"
        case .http(let status, let message):
            return "华为 HTTP \(status)：\(message)"
        case .failed(let message):
            return message
        }
    }
}

private struct HuaweiAgentClient {
    struct CommandResult {
        let status: String
        let detail: String
    }

    static func send(
        action: String,
        params: [String: String],
        waitSeconds: Int = 12
    ) async throws -> CommandResult {
        guard AgentFeatureFlag.isEnabled else {
            throw HuaweiAgentError.featureDisabled
        }
        guard let config = HuaweiAgentConfig.load() else {
            throw HuaweiAgentError.notConfigured
        }
        guard let url = RelayEndpoint.url(
            baseURL: config.baseURL,
            path: "/agent/command",
            queryItems: [URLQueryItem(name: "wait", value: String(waitSeconds))]
        ) else {
            throw HuaweiAgentError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(waitSeconds + 5)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let payload: [String: Any] = [
            "taskId": UUID().uuidString,
            "sourceDeviceId": config.sourceDeviceId,
            "targetDeviceId": config.targetDeviceId,
            "action": action,
            "params": params,
            "nonce": UUID().uuidString,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HuaweiAgentError.invalidResponse
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let message = (object?["error"] as? String) ?? String(data: data, encoding: .utf8) ?? "未知错误"
            throw HuaweiAgentError.http(http.statusCode, String(message.prefix(300)))
        }
        guard let object = object else {
            throw HuaweiAgentError.invalidResponse
        }
        let status = (object["status"] as? String) ?? "dispatched"
        let result = object["result"] as? [String: Any]
        let detail = (result?["detail"] as? String)
            ?? (object["note"] as? String)
            ?? ""
        if status == "failed" {
            throw HuaweiAgentError.failed(detail.isEmpty ? "华为执行失败。" : detail)
        }
        return CommandResult(status: status, detail: detail)
    }
}

struct FindHuaweiIntent: AppIntent {
    static var title: LocalizedStringResource = "找华为"
    static var description = IntentDescription("让已配对的华为手机响铃并振动。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(action: "ring", params: [:])
            if result.status == "success" {
                return .result(dialog: "已让华为响铃。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct NavigateHomeIntent: AppIntent {
    static var title: LocalizedStringResource = "华为导航回家"
    static var description = IntentDescription("在华为手机上打开地图并搜索“家”。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(
                action: "navigate",
                params: ["destination": "家"]
            )
            if result.status == "success" {
                return .result(dialog: "已在华为打开回家的地图。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct NavigateHuaweiIntent: AppIntent {
    static var title: LocalizedStringResource = "华为打开地图"
    static var description = IntentDescription("在华为手机上搜索一个目的地。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "目的地", description: "例如：天安门、公司、家")
    var destination: String

    init() {}

    init(destination: String) {
        self.destination = destination
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(
                action: "navigate",
                params: ["destination": destination]
            )
            if result.status == "success" {
                return .result(dialog: "已在华为打开 \(destination) 的地图。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

private enum VerificationCodeExtractor {
    private static let keywordPattern = #"(?i)(?:验证码|校验码|动态码|动态密码|动态口令|确认码|安全码|登录码|verification\s*code|security\s*code|verification\s*pin|(?<![A-Za-z])passcode(?![A-Za-z])|(?<![A-Za-z])code(?![A-Za-z])|(?<![A-Za-z])otp(?![A-Za-z]))"#
    private static let candidatePattern = #"(?<![0-9])[0-9]{4,8}(?![0-9])"#

    static func extract(from text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.range(
            of: #"^[0-9]{4,8}$"#,
            options: .regularExpression
        ) != nil {
            return [trimmed]
        }
        guard let keywordRegex = try? NSRegularExpression(pattern: keywordPattern),
              let candidateRegex = try? NSRegularExpression(pattern: candidatePattern) else {
            return []
        }
        let ns = trimmed as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let keywords = keywordRegex.matches(in: trimmed, range: fullRange)
        guard !keywords.isEmpty else { return [] }
        let candidates = candidateRegex.matches(in: trimmed, range: fullRange)
        guard !candidates.isEmpty else { return [] }

        var results: [String] = []
        var seen = Set<String>()
        for keyword in keywords {
            let keywordEnd = NSMaxRange(keyword.range)
            let after = candidates.first {
                $0.range.location >= keywordEnd &&
                $0.range.location - keywordEnd <= 48
            }
            let before = candidates.last {
                NSMaxRange($0.range) <= keyword.range.location &&
                keyword.range.location - NSMaxRange($0.range) <= 24
            }
            guard let candidate = after ?? before else { continue }
            let code = ns.substring(with: candidate.range)
            if seen.insert(code).inserted {
                results.append(code)
            }
        }
        if results.isEmpty, candidates.count == 1 {
            results.append(ns.substring(with: candidates[0].range))
        }
        return results
    }
}

struct SetHuaweiClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "发文字到华为"
    static var description = IntentDescription("把一段文字写入华为手机的系统剪贴板。若文字包含验证码，只发送提取出的验证码数字。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "文本")
    var text: String

    init() {}

    init(text: String) {
        self.text = text
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let codes = VerificationCodeExtractor.extract(from: text)
            let outgoingText = codes.isEmpty ? text : codes.joined(separator: "\n")
            let result = try await HuaweiAgentClient.send(
                action: "clipboard.set",
                params: ["text": outgoingText]
            )
            if result.status == "success" {
                return .result(dialog: "已写入华为剪贴板。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct ReturnCrossClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "回传跨OS剪贴板"
    static var description = IntentDescription("把当前剪贴板内容回传给已发起拉取请求的华为手机。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "文本")
    var text: String

    init() {}

    init(text: String) {
        self.text = text
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let pending = CrossClipboardPendingStore.current() else {
            return .result(dialog: "华为当前没有待响应的跨OS剪贴板拉取请求。")
        }
        let requestId = pending.requestId
        do {
            let outcome = try await CrossClipboardClient.sendResult(
                requestId: requestId,
                text: text
            )
            let success = outcome.ok && outcome.matched
            let dialog: String
            if !outcome.ok {
                dialog = "回传失败：\(outcome.message)"
            } else if outcome.matched {
                CrossClipboardPendingStore.clearIfMatching(requestId)
                dialog = "已把剪贴板回传给华为。"
            } else {
                CrossClipboardPendingStore.clearIfMatching(requestId)
                dialog = "华为已忽略过期请求。"
            }
            await MainActor.run {
                CrossClipboardBridge.shared.noteResult(
                    success: success,
                    message: dialog
                )
            }
            return .result(dialog: IntentDialog(stringLiteral: dialog))
        } catch {
            let dialog = "回传失败：\(error.localizedDescription)"
            await MainActor.run {
                CrossClipboardBridge.shared.noteResult(
                    success: false,
                    message: dialog
                )
            }
            return .result(dialog: IntentDialog(stringLiteral: dialog))
        }
    }
}

@available(iOS 16.4, *)
struct XingheAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: FindHuaweiIntent(),
            phrases: [
                "用\(.applicationName)找我的华为",
            ],
            shortTitle: "找华为",
            systemImageName: "iphone.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: NavigateHomeIntent(),
            phrases: [
                "用\(.applicationName)让华为导航回家",
            ],
            shortTitle: "华为回家",
            systemImageName: "map"
        )
        AppShortcut(
            intent: NavigateHuaweiIntent(),
            phrases: [
                "用\(.applicationName)在华为打开地图",
            ],
            shortTitle: "华为地图",
            systemImageName: "map"
        )
        AppShortcut(
            intent: SetHuaweiClipboardIntent(),
            phrases: [
                "用\(.applicationName)把文字发到华为",
            ],
            shortTitle: "发到华为",
            systemImageName: "doc.on.clipboard"
        )
        AppShortcut(
            intent: ReturnCrossClipboardIntent(),
            phrases: [
                "用\(.applicationName)回传跨OS剪贴板",
            ],
            shortTitle: "跨OS剪贴板",
            systemImageName: "doc.on.clipboard"
        )
    }
}

// MARK: - Shortcut presets

struct XingheShortcutPreset: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let iCloudURL: URL
    let shortcutName: String?
    let systemImage: String
    let primaryButtonTitle: String
    let importHint: String
}

enum XingheShortcutCatalog {
    static let verificationCodeToHuawei = XingheShortcutPreset(
        id: "verification-code-to-huawei",
        title: "验证码自动发到华为",
        subtitle: "收到含“验证码”的短信通知时，自动提取验证码数字写入华为系统剪贴板。",
        iCloudURL: URL(
            string: "https://www.icloud.com/shortcuts/cd8f170938814afe976d9b1a83eec24a"
        )!,
        shortcutName: nil,
        systemImage: "message.badge.filled.fill",
        primaryButtonTitle: "获取并导入",
        importHint: "点击后会在“快捷指令”中打开并确认导入。导入后确认自动化为“收到短信通知（正文包含‘验证码’）时运行”，动作调用“星河桥 · 发文字到华为”；星河桥会自动提取验证码，只把数字发给华为，并关闭“运行前询问”。如果系统只导入了动作、没有创建自动化，请在“快捷指令 → 自动化”里手动添加短信通知触发并调用它。"
    )

    static let crossClipboardReturn = XingheShortcutPreset(
        id: "cross-clipboard-return",
        title: "回传跨OS剪贴板",
        subtitle: "收到“星河桥”的跨OS剪贴板拉取通知时，读取 iPhone 剪贴板并回传给已发起请求的华为手机。",
        iCloudURL: URL(
            string: "https://www.icloud.com/shortcuts/fc56cbff94624458a4d27d6dbca521d0"
        )!,
        shortcutName: "回传跨OS剪贴板",
        systemImage: "doc.on.clipboard",
        primaryButtonTitle: "获取并导入",
        importHint: "点击后在“快捷指令”中确认导入。导入后确认自动化由“星河桥”通知触发（支持标题过滤时匹配“跨OS剪贴板拉取”），动作依次为“获取剪贴板”→“星河桥 · 回传跨OS剪贴板”，并关闭“运行前询问”。"
    )

    static let all: [XingheShortcutPreset] = [
        verificationCodeToHuawei,
        crossClipboardReturn,
    ]
}

enum XingheShortcutURL {
    static func run(name: String) -> URL? {
        shortcutURL(host: "run-shortcut", name: name)
    }

    private static func shortcutURL(host: String, name: String) -> URL? {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = host
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        return components.url
    }
}
