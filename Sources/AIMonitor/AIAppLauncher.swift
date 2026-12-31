import AppKit

/// 点击浮窗中的 AI 行时，打开该 AI 自己的应用（而不是 AI Monitor 的界面）。
enum AIAppLauncher {

    /// 每个 AI 对应的应用 bundle id，按优先级排列。
    /// Claude Code 没有独立桌面应用时，它运行在 VS Code 里；找不到时最后回退到终端。
    private static let bundleIDsByProvider: [String: [String]] = [
        "Claude Code": ["com.anthropic.claudefordesktop", "com.microsoft.VSCode"],
        "Codex": ["com.openai.codex"],
        "DeepSeek Harness": ["com.deepseek.dsh"],
        "Muse": ["com.meta.endo"],
    ]

    private static let fallbackBundleID = "com.apple.Terminal"

    static func bundleIDs(for provider: String) -> [String] {
        bundleIDsByProvider[provider] ?? []
    }

    /// 打开 AI 对应的应用窗口；用 LaunchServices 打开，已在运行时也会被带到前台。
    @discardableResult
    static func open(provider: String) -> Bool {
        var candidates = bundleIDs(for: provider)
        candidates.append(fallbackBundleID)

        for bundleID in candidates {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                continue
            }
            let launched = NSWorkspace.shared.open(url)
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated }) {
                if running.isHidden { running.unhide() }
                running.activate(options: [.activateAllWindows])
            }
            Log.write("打开 \(provider) 应用: \(url.path) success=\(launched)")
            return launched
        }

        Log.write("未找到 \(provider) 对应的应用")
        return false
    }
}
