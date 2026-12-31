import AppKit
import SwiftUI
import Combine

final class FloatingPanel: NSPanel {
    private var dragOrigin: NSPoint?
    private var dragStartMouse: NSPoint?
    private var isWindowDragging = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 整个浮窗都能拖：在窗口层处理鼠标，不再让 SwiftUI 手势和窗口移动互相打架
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            // 点击浮窗的第一次按下就让它成为 key window，不能吞掉一次点击
            if !isKeyWindow { makeKey() }
            dragOrigin = frame.origin
            dragStartMouse = NSEvent.mouseLocation
            isWindowDragging = false
            super.sendEvent(event)

        case .leftMouseDragged:
            guard let origin = dragOrigin, let start = dragStartMouse else {
                super.sendEvent(event)
                return
            }
            let current = NSEvent.mouseLocation
            let dx = current.x - start.x
            let dy = current.y - start.y

            if !isWindowDragging, hypot(dx, dy) > 3 {
                isWindowDragging = true
                Log.write("拖动浮窗")
            }

            if isWindowDragging {
                setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
            } else {
                super.sendEvent(event)
            }

        case .leftMouseUp:
            if isWindowDragging {
                isWindowDragging = false
                dragOrigin = nil
                dragStartMouse = nil
                // 不转发 up，避免拖动结束后又触发一次点击
                NotificationCenter.default.post(name: .panelDragEnded, object: nil)
            } else {
                dragOrigin = nil
                dragStartMouse = nil
                super.sendEvent(event)
            }

        default:
            super.sendEvent(event)
        }
    }
}

/// 浮窗不是 key window 时，第一次点击也要直接交给 SwiftUI，
/// 否则要先点一下「激活」浮窗、第二下才会触发点击动作。
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 小型浮窗：只列出 AI，点击行打开对应的 AI 应用
final class PanelController {

    private let panel: FloatingPanel
    private let store: TaskStore
    private let actions: PanelActions
    private let hoverPreview = HoverPreviewController()

    private var hasRestoredFrame = false
    private var cancellables = Set<AnyCancellable>()
    private var dragObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private let frameKey = "panelFrame"

    var onVisibilityChange: ((Bool) -> Void)?
    var isVisible: Bool { panel.isVisible }
    var frame: NSRect { panel.frame }

    init(store: TaskStore,
         onOpenMain: @escaping (String?) -> Void,
         onOpenApp: @escaping (String) -> Void) {
        self.store = store
        self.actions = PanelActions()

        let initialRows = CompactRows.models(
            tasks: store.tasks,
            enabled: AppConfig.shared.enabledProviders
        ).count
        let size = CompactLayout.panelSize(rows: initialRows)

        panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.acceptsMouseMovedEvents = true

        actions.openMain = { [weak self] provider in
            self?.hoverPreview.hide()
            onOpenMain(provider)
        }
        actions.openApp = { [weak self] provider in
            self?.hoverPreview.hide()
            onOpenApp(provider)
        }
        actions.hide = { [weak self] in self?.hide() }
        actions.hoverProvider = { [weak self] provider, hovering in
            guard let self, hovering else { return }
            self.showHoverPreview(for: provider)
        }

        let hosting = FirstMouseHostingView(rootView: CompactView(store: store, actions: actions))
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting

        restoreFrame()
        bindLayoutChanges()
        refreshLayout()

        dragObserver = NotificationCenter.default.addObserver(
            forName: .panelDragEnded,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.clampToScreen()
            self.saveFrame()
        }

        // 拖动浮窗时收起旁边的任务气泡，避免气泡停在旧位置
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            self?.hoverPreview.hide()
        }
    }

    deinit {
        if let dragObserver { NotificationCenter.default.removeObserver(dragObserver) }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
    }

    // MARK: - 显示 / 隐藏

    func show() {
        hoverPreview.hide()
        if !hasRestoredFrame {
            applyDefaultPosition()
            hasRestoredFrame = true
        }
        refreshLayout()
        panel.orderFrontRegardless()
        clampToScreen()
        Log.write("浮窗显示: \(Int(panel.frame.width))x\(Int(panel.frame.height))")
        onVisibilityChange?(true)
    }

    func hide() {
        hoverPreview.hide()
        panel.orderOut(nil)
        onVisibilityChange?(false)
    }

    func toggle() {
        if panel.isVisible { hide() } else { show() }
    }

    // MARK: - 布局

    private func bindLayoutChanges() {
        store.$tasks
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshLayout()
                self?.refreshHoverPreview()
            }
            .store(in: &cancellables)

        AppConfig.shared.$enabledProviders
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.hoverPreview.hide()
                self?.refreshLayout()
            }
            .store(in: &cancellables)
    }

    /// 根据 AI 行数调整窗口高度，并保持顶部位置不变
    private func refreshLayout() {
        let rows = CompactRows.models(
            tasks: store.tasks,
            enabled: AppConfig.shared.enabledProviders
        ).count
        let size = CompactLayout.panelSize(rows: rows)
        let old = panel.frame
        guard old.width != size.width || old.height != size.height else { return }

        hoverPreview.hide()
        let frame = NSRect(
            x: old.origin.x,
            y: old.maxY - size.height,
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true, animate: false)
        if panel.isVisible { clampToScreen() }
    }

    // MARK: - 悬停任务气泡

    /// 调试用：不依赖鼠标，直接展开第一个 AI 的气泡（用于离屏截图）
    func debugShowHoverPreviewForFirstRow() {
        let rows = CompactRows.models(
            tasks: store.tasks,
            enabled: AppConfig.shared.enabledProviders
        )
        guard let first = rows.first, let index = rows.firstIndex(where: { $0.id == first.id }) else { return }
        let tasks = store.tasks.filter { $0.provider == first.provider }
        hoverPreview.show(
            provider: first.provider,
            tasks: tasks,
            anchor: rowRect(for: index),
            onOpen: {},
            trackMouse: false
        )
    }

    private func showHoverPreview(for provider: String) {
        guard panel.isVisible,
              let index = rowIndex(for: provider) else {
            hoverPreview.hide()
            return
        }

        let tasks = store.tasks.filter { $0.provider == provider }
        hoverPreview.show(
            provider: provider,
            tasks: tasks,
            anchor: rowRect(for: index),
            onOpen: { [weak self] in
                self?.actions.openMain(provider)
            }
        )
    }

    private func refreshHoverPreview() {
        guard hoverPreview.isVisible else { return }
        guard let provider = hoverPreview.provider,
              panel.isVisible,
              let index = rowIndex(for: provider) else {
            hoverPreview.hide()
            return
        }

        let tasks = store.tasks.filter { $0.provider == provider }
        hoverPreview.update(provider: provider, tasks: tasks, anchor: rowRect(for: index))
    }

    private func rowIndex(for provider: String) -> Int? {
        CompactRows.models(
            tasks: store.tasks,
            enabled: AppConfig.shared.enabledProviders
        ).firstIndex { $0.provider == provider }
    }

    /// 行的屏幕坐标（含浮窗 8pt 阴影边距）
    private func rowRect(for index: Int) -> NSRect {
        let frame = panel.frame
        let top = frame.maxY - CompactLayout.shadowPadding
        let maxY = top - CompactLayout.headerHeight - CGFloat(index) * CompactLayout.rowHeight
        return NSRect(
            x: frame.minX + CompactLayout.shadowPadding,
            y: maxY - CompactLayout.rowHeight,
            width: CompactLayout.cardWidth,
            height: CompactLayout.rowHeight
        )
    }

    // MARK: - 位置

    private func applyDefaultPosition() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: visible.maxX - size.width - 20,
            y: visible.maxY - size.height - 12
        ))
    }

    private func restoreFrame() {
        guard let raw = UserDefaults.standard.string(forKey: frameKey) else { return }
        let stored = NSRectFromString(raw)
        guard stored.width > 50, stored.height > 30 else { return }

        // 尺寸以当前内容为准，只恢复位置
        let frame = NSRect(origin: stored.origin, size: panel.frame.size)
        let intersects = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
        guard intersects else { return }

        panel.setFrame(frame, display: false)
        hasRestoredFrame = true
    }

    private func saveFrame() {
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameKey)
    }

    /// 保证窗口至少有一部分留在屏幕内
    private func clampToScreen() {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var origin = panel.frame.origin
        let size = panel.frame.size
        let minVisible: CGFloat = 60

        origin.x = min(origin.x, visible.maxX - minVisible)
        origin.x = max(origin.x, visible.minX - size.width + minVisible)
        origin.y = min(origin.y, visible.maxY - minVisible)
        origin.y = max(origin.y, visible.minY - size.height + minVisible)
        panel.setFrameOrigin(origin)
    }
}


extension Notification.Name {
    static let panelDragEnded = Notification.Name("AIMonitorPanelDragEnded")
}
