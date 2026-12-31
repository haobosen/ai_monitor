import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let config = AppConfig.shared
    private let engine = MonitorEngine()
    private let notifier = TaskNotifier()
    private let store = TaskStore()
    private let toastController = CompletionToastController()

    private var panelController: PanelController!
    private var mainWindowController: MainWindowController!
    /// 每个 AI 单独的任务窗口，点击浮窗对应行时打开
    private var providerWindowControllers: [String: MainWindowController] = [:]
    private var menuBarController: MenuBarController!
    private var setupWindowController: SetupWindowController?

    private var isSnapshotMode: Bool { CommandLine.arguments.contains("--snapshot") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        Log.write("应用启动，已启用: \(config.enabledProviders.sorted())")

        mainWindowController = MainWindowController(
            store: store,
            onRefresh: { [weak self] in self?.engine.refresh() },
            onSettings: { [weak self] in self?.presentSetup(mode: .settings) }
        )
        mainWindowController.onVisibilityChange = { [weak self] visible in
            guard let self, visible else { return }
            self.store.clearUnread()
            self.menuBarController?.refreshIcon()
            Log.write("主界面可见性: \(visible)")
        }

        panelController = PanelController(
            store: store,
            onOpenMain: { [weak self] provider in
                guard let self else { return }
                if let provider {
                    self.openProviderWindow(provider)
                } else {
                    self.openMain()
                }
            }
        )
        panelController.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if visible {
                self.store.clearUnread()
                self.menuBarController?.refreshIcon()
            }
            Log.write("浮窗可见性: \(visible)")
        }

        menuBarController = MenuBarController(store: store, actions: MenuBarController.Actions(
            openMain: { [weak self] in self?.openMain() },
            togglePanel: { [weak self] in self?.panelController.toggle() },
            isPanelVisible: { [weak self] in self?.panelController.isVisible ?? false },
            openSettings: { [weak self] in self?.presentSetup(mode: .settings) },
            refresh: { [weak self] in self?.engine.refresh() },
            toggleMute: { [weak self] in
                guard let self else { return }
                self.config.setMuted(!self.config.notificationsMuted)
                self.notifier.isMuted = self.config.notificationsMuted
            },
            isMuted: { [weak self] in self?.config.notificationsMuted ?? false },
            quit: { NSApp.terminate(nil) },
            selectTask: { [weak self] taskID in
                guard let self,
                      let task = self.store.tasks.first(where: { $0.id == taskID }) else { return }
                self.openProviderWindow(task.provider)
            }
        ))

        notifier.isMuted = config.notificationsMuted

        toastController.panelFrameProvider = { [weak self] in
            guard let self, self.panelController.isVisible else { return nil }
            return self.panelController.frame
        }

        if CommandLine.arguments.contains("--dump-menu") {
            print(menuBarController.debugItemTitles().joined(separator: "\n"))
            NSApp.terminate(nil)
            return
        }

        engine.onUpdate = { [weak self] tasks in
            guard let self else { return }
            self.store.apply(tasks)
            if !self.isSnapshotMode {
                TokenLedger.shared.record(tasks: self.store.tasks)
            }
            self.menuBarController.refreshIcon()

            let newlyCompleted = self.notifier.process(tasks)
            let displayedIDs = Set(self.store.tasks.map { $0.id })
            var shownCompletion = false
            for task in newlyCompleted {
                // 被同项目更新会话覆盖的旧任务不弹通知
                guard displayedIDs.contains(task.id) else { continue }
                shownCompletion = true
                self.store.showCompletion(task)
                self.store.highlight(provider: task.provider)
                if !self.isSnapshotMode, !self.hasVisibleTaskWindow {
                    self.toastController.show(task: task, muted: self.config.notificationsMuted) { [weak self] in
                        self?.openProviderWindow(task.provider)
                    }
                }
            }
            if shownCompletion {
                if self.panelController.isVisible || self.hasVisibleTaskWindow {
                    self.store.clearUnread()
                }
                self.menuBarController.refreshIcon()
            }
        }

        engine.setEnabledProviders(config.enabledProviders)
        engine.start(interval: 2.0)

        if config.hasOnboarded {
            if !isSnapshotMode { notifier.requestAuthorization() }
            panelController.show()
        } else {
            presentSetup(mode: .onboarding)
        }

        // 调试：启动后直接打开主界面
        if CommandLine.arguments.contains("--main") {
            openMain()
        }
        if let index = CommandLine.arguments.firstIndex(of: "--provider-window"),
           CommandLine.arguments.count > index + 1 {
            openProviderWindow(CommandLine.arguments[index + 1])
        }

        // 调试：展示完成提示条
        if CommandLine.arguments.contains("--test-toast") {
            toastController.show(task: Self.demoTasks()[0], muted: true) {}
        }

        if isSnapshotMode {
            if CommandLine.arguments.contains("--settings") {
                presentSetup(mode: .settings)
            }
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                self?.performSnapshot()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stop()
        Log.write("应用退出")
    }

    // MARK: - 调试：离屏截图

    private func performSnapshot() {
        let directory = Self.snapshotDirectory()
        var report: [String] = []

        if CommandLine.arguments.contains("--test-hover") {
            panelController.debugShowHoverPreviewForFirstRow()
        }

        let visibleWindows = NSApp.windows.filter { $0.isVisible }
        for (index, window) in visibleWindows.enumerated() {
            let name = "window-\(index).png"
            let ok = SnapshotRenderer.capture(window: window, to: directory.appendingPathComponent(name))
            report.append("\(name):\(ok) \(Int(window.frame.width))x\(Int(window.frame.height))")
        }

        let realStore = TaskStore()
        realStore.apply(store.tasks.isEmpty ? MonitorEngine.scanAll() : store.tasks)
        let realRows = CompactRows.models(tasks: realStore.tasks, enabled: AppConfig.shared.enabledProviders)
        let compactSize = CompactLayout.panelSize(rows: realRows.count)
        let realOK = SnapshotRenderer.capture(
            CompactView(store: realStore, actions: PanelActions()),
            size: compactSize,
            background: .clear,
            to: directory.appendingPathComponent("compact-real.png")
        )
        report.append("compact-real:\(realOK) rows=\(realRows.count) tasks=\(realStore.tasks.count)")

        let demoStore = TaskStore()
        let demoTasks = Self.demoTasks()
        demoStore.apply(demoTasks)
        demoStore.showCompletion(demoTasks[0])
        demoStore.highlight(provider: "Claude Code")
        let demoRows = CompactRows.models(tasks: demoStore.tasks, enabled: AppConfig.shared.enabledProviders)
        let demoOK = SnapshotRenderer.capture(
            CompactView(store: demoStore, actions: PanelActions()),
            size: CompactLayout.panelSize(rows: demoRows.count),
            background: .clear,
            to: directory.appendingPathComponent("compact-demo.png")
        )
        report.append("compact-demo:\(demoOK) rows=\(demoRows.count)")

        let hoverTasks = demoTasks.filter { $0.provider == "Claude Code" }
        let hoverOK = SnapshotRenderer.capture(
            TaskHoverPreview(provider: "Claude Code", tasks: hoverTasks, onOpen: {}),
            size: NSSize(width: 320, height: 420),
            background: .clear,
            to: directory.appendingPathComponent("hover-demo.png")
        )
        report.append("hover-demo:\(hoverOK) tasks=\(hoverTasks.count)")

        let toastOK = SnapshotRenderer.capture(
            ToastView(task: demoTasks[0], onOpen: {}, onClose: {}),
            size: NSSize(width: 340, height: 116),
            background: .clear,
            to: directory.appendingPathComponent("toast-demo.png")
        )
        report.append("toast-demo:\(toastOK)")

        let mainOK = SnapshotRenderer.capture(
            MainView(store: demoStore, provider: nil, onRefresh: {}, onSettings: {}),
            size: NSSize(width: 720, height: 600),
            to: directory.appendingPathComponent("main-demo.png")
        )
        report.append("main-demo:\(mainOK)")

        Log.write("snapshot: " + report.joined(separator: " | "))
        NSApp.terminate(nil)
    }

    private static func snapshotDirectory() -> URL {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--snapshot"), args.count > index + 1 {
            return URL(fileURLWithPath: args[index + 1])
        }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("aimonitor-snapshots")
    }

    private static func demoTasks() -> [AITask] {
        let now = Date()
        return [
            AITask(id: "demo:waiting", provider: "Claude Code",
                   title: "等待确认：执行 npm run build 前需要授权",
                   project: "/Users/haobosen/projects/web-app", status: .waiting,
                   detail: "claude-sonnet-4.5 · 等待工具确认", updatedAt: now.addingTimeInterval(-42),
                   pid: 4321, sourcePath: nil),
            AITask(id: "demo:running", provider: "Claude Code",
                   title: "重构登录页表单校验逻辑，并补充单元测试",
                   project: "/Users/haobosen/projects/web-app", status: .running,
                   detail: "claude-sonnet-4.5 · 12 秒前活跃", updatedAt: now.addingTimeInterval(-12),
                   pid: 4321, sourcePath: nil),
            AITask(id: "demo:dsh", provider: "DeepSeek Harness",
                   title: "给任务监控增加 DeepSeek Harness 适配器",
                   project: "/Users/haobosen/ai_monitor", status: .running,
                   detail: "deepseek-v4.1-flash-1017 · 正在处理第 5 步",
                   updatedAt: now.addingTimeInterval(-8), pid: nil, sourcePath: nil),
            AITask(id: "demo:running2", provider: "Codex",
                   title: "把桌面上的视频素材剪成 20 秒带货短片",
                   project: "/Users/haobosen/Desktop/视频素材", status: .running,
                   detail: "gpt-6.1-sol · 1 分钟前活跃", updatedAt: now.addingTimeInterval(-60),
                   pid: nil, sourcePath: nil),
            AITask(id: "demo:failed", provider: "Codex",
                   title: "生成数据大屏对比维度接口联调",
                   project: "/Users/haobosen/sanjieke/b.study.sanjieke.cn.fe", status: .failed,
                   detail: "gpt-6.1-sol · 运行出错", updatedAt: now.addingTimeInterval(-320),
                   pid: nil, sourcePath: nil),
            AITask(id: "demo:completed", provider: "Claude Code",
                   title: "根据 Figma 设计稿开发公司信息页面",
                   project: "/Users/haobosen/sanjieke/b.manage.sanjike.cn.fe", status: .completed,
                   detail: "DeepSeek-V4.1 · 已完成", updatedAt: now.addingTimeInterval(-600),
                   pid: nil, sourcePath: nil),
        ]
    }

    // MARK: - 主界面 / 设置

    private func openMain() {
        mainWindowController.show()
        store.clearUnread()
        menuBarController?.refreshIcon()
    }

    private var hasVisibleTaskWindow: Bool {
        mainWindowController.isVisible
            || providerWindowControllers.values.contains { $0.isVisible }
    }

    private func openProviderWindow(_ provider: String) {
        let controller = providerWindowController(for: provider)
        controller.show()
        store.clearUnread()
        menuBarController?.refreshIcon()
    }

    private func providerWindowController(for provider: String) -> MainWindowController {
        if let existing = providerWindowControllers[provider] {
            return existing
        }
        let controller = MainWindowController(
            store: store,
            provider: provider,
            onRefresh: { [weak self] in self?.engine.refresh() },
            onSettings: { [weak self] in self?.presentSetup(mode: .settings) }
        )
        controller.onVisibilityChange = { [weak self] visible in
            guard let self, visible else { return }
            self.store.clearUnread()
            self.menuBarController?.refreshIcon()
            Log.write("\(provider) 任务窗口可见性: \(visible)")
        }
        providerWindowControllers[provider] = controller
        return controller
    }

    private func presentSetup(mode: SetupStore.Mode) {
        if let existing = setupWindowController {
            existing.present()
            return
        }

        let isOnboarding = (mode == .onboarding)

        let controller = SetupWindowController(
            mode: mode,
            onFinish: { [weak self] selection in
                guard let self else { return }
                if isOnboarding {
                    self.config.completeOnboarding(with: selection)
                    self.engine.setEnabledProviders(selection)
                    self.dismissSetup()
                    self.panelController.show()
                    self.notifier.requestAuthorization()
                    Log.write("初始化完成，监控: \(selection.sorted())")
                } else {
                    self.config.applySelection(selection)
                    self.engine.setEnabledProviders(selection)
                    self.dismissSetup()
                    Log.write("设置更新，监控: \(selection.sorted())")
                }
            },
            onSkip: { [weak self] in
                guard let self else { return }
                self.config.completeOnboarding(with: self.config.enabledProviders)
                self.engine.setEnabledProviders(self.config.enabledProviders)
                self.dismissSetup()
                self.panelController.show()
                self.notifier.requestAuthorization()
            },
            onToggle: { [weak self] id, isOn in
                guard let self else { return }
                self.config.setEnabled(id, isOn)
                self.engine.setEnabledProviders(self.config.enabledProviders)
            },
            onUserClose: { [weak self] in
                guard let self else { return }
                self.setupWindowController = nil
                self.refreshActivationPolicy()
                if !self.config.hasOnboarded {
                    self.config.completeOnboarding(with: self.config.enabledProviders)
                    self.engine.setEnabledProviders(self.config.enabledProviders)
                    self.panelController.show()
                    self.notifier.requestAuthorization()
                }
            }
        )

        setupWindowController = controller
        controller.present()
        Log.write("打开设置窗口: \(mode == .onboarding ? "初始化" : "设置")")
    }

    private func dismissSetup() {
        setupWindowController?.dismiss()
        setupWindowController = nil
        refreshActivationPolicy()
    }

    /// 有普通窗口（主界面 / 设置）时为常规应用，方便 Cmd+Tab；全部关闭后回到菜单栏应用
    private func refreshActivationPolicy() {
        DispatchQueue.main.async {
            let hasTitledWindow = NSApp.windows.contains {
                $0.isVisible && $0.canBecomeMain
            }
            NSApp.setActivationPolicy(hasTitledWindow ? .regular : .accessory)
        }
    }

    /// 常规应用状态下的最小主菜单；菜单栏运行时不会显示
    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)

        let appMenu = NSMenu(title: "AI 任务监控")
        appMenu.addItem(
            withTitle: "关于 AI 任务监控",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 AI 任务监控",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(
            withTitle: "退出 AI 任务监控",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }
}
