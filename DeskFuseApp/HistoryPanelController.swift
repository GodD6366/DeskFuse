import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

/// Persists whether the floating clipboard panel opens as a bottom horizontal
/// dock or a vertical 440pt panel, using the exact same UserDefaults key as v1.
enum HistoryPanelLayoutPreference {
    static let horizontalKey = "deskfuse.clipboard.bottomPanelHorizontal"
    private static let existingDefaultsKeys = [
        "df.native.lastPage",
        "deskfuse.lastPage",
        "deskfuse.clipboard.displayMode",
    ]
    private static let existingDirectoryItems = [
        "history.sqlite",
        "identity.p256.key",
        "Peers",
        "Transfers",
        "Workflows",
        "Settings/preferences.json",
        "Identity",
        "History",
    ]

    static var isHorizontal: Bool {
        (UserDefaults.standard.object(forKey: horizontalKey) as? Bool) ?? true
    }

    static func setHorizontal(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: horizontalKey)
    }

    static func resolveInitialHorizontal(
        existingInstall: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if let stored = defaults.object(forKey: horizontalKey) as? Bool {
            return stored
        }
        return !existingInstall
    }

    static func isExistingInstall(
        runtimeDirectory: URL,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Bool {
        for relative in existingDirectoryItems {
            let path = runtimeDirectory.appendingPathComponent(relative).path
            if fileManager.fileExists(atPath: path) {
                return true
            }
        }
        for key in existingDefaultsKeys where defaults.object(forKey: key) != nil {
            return true
        }
        return false
    }

    @discardableResult
    static func seedDefaultIfNeeded(
        runtimeDirectory: URL,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Bool {
        if let stored = defaults.object(forKey: horizontalKey) as? Bool {
            return stored
        }
        let existing = isExistingInstall(
            runtimeDirectory: runtimeDirectory,
            defaults: defaults,
            fileManager: fileManager
        )
        let resolved = resolveInitialHorizontal(existingInstall: existing, defaults: defaults)
        defaults.set(resolved, forKey: horizontalKey)
        return resolved
    }
}

/// Borderless non-activating panel that can still become key for search typing,
/// keyboard navigation, and Space Quick Look control, matching v1 `ClipboardPointerPanel`.
private final class HistoryFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    weak var history: HistoryPanelModel?

    override func sendEvent(_ event: NSEvent) {
        guard let history, history.isDockMode else { return super.sendEvent(event) }
        switch event.type {
        case .leftMouseDown:
            history.dockReorder.begin(event, rows: history.rows)
        case .leftMouseDragged:
            let starting = history.dockReorder.drag == nil
            history.dockReorder.update(event, count: history.rows.count)
            if starting, history.dockReorder.drag != nil {
                history.dismissDockHoverPreview(suppressPointer: true)
            }
        case .leftMouseUp:
            super.sendEvent(event)
            history.finishDockReorder(event)
            return
        default:
            break
        }
        super.sendEvent(event)
    }
}

/// Remembers the last non-DeskFuse frontmost application from launch, so the
/// menu path can still paste into the app that was active before the menu was
/// opened. Building this tracker does not touch the pasteboard or permissions.
@MainActor
final class HistoryPanelTargetTracker {
    static let shared = HistoryPanelTargetTracker()

    private var targetValue: NativeWorkflowPasteTarget?
    private var observer: NSObjectProtocol?
    private var started = false

    private init() {}

    var target: NativeWorkflowPasteTarget? { targetValue }

    func start() {
        guard !started else { return }
        started = true
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[
                NSWorkspace.applicationUserInfoKey
            ] as? NSRunningApplication else {
                return
            }
            let processIdentifier = app.processIdentifier
            let bundleIdentifier = app.bundleIdentifier
            let localizedName = app.localizedName
            let launchDate = app.launchDate
            Task { @MainActor in
                HistoryPanelTargetTracker.shared.recordActivation(
                    processIdentifier: processIdentifier,
                    bundleIdentifier: bundleIdentifier,
                    localizedName: localizedName,
                    launchDate: launchDate
                )
            }
        }
    }

    func rememberCurrent() {
        guard let target = NativeWorkflowPasteController.captureFrontmost(),
              !NativeWorkflowPasteController.isDeskFuse(target) else {
            return
        }
        targetValue = target
    }

    func stop() {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
        started = false
    }

    private func recordActivation(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        localizedName: String?,
        launchDate: Date?
    ) {
        if processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }
        if let own = Bundle.main.bundleIdentifier,
           bundleIdentifier == own {
            return
        }
        targetValue = NativeWorkflowPasteTarget(
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            localizedName: localizedName
                ?? bundleIdentifier
                ?? "未知应用",
            launchDate: launchDate
        )
    }
}

@MainActor
final class HistoryPanelController: NSWindowController, NSWindowDelegate {
    private static let verticalWidth: CGFloat = 440
    private static let dockHeight: CGFloat = 320

    private let runtime: AppRuntime
    let model: HistoryPanelModel
    private var hostingController: NSHostingController<HistoryPanelView>?
    private var actionTask: Task<Void, Never>?
    private var actionToken: UUID?
    private var presentedTarget: NativeWorkflowPasteTarget?
    private var outsideClickMonitor: Any?
    private var localMouseMonitor: Any?
    private var keyDownMonitor: Any?
    private var flagsMonitor: Any?
    private var dockWheelMonitor: Any?
    private var wheelGestureSearch: HistoryPagination.Query?
    private var resignActiveObserver: NSObjectProtocol?
    private var closingForPaste = false
    private(set) var isPresented = false
    var autoDismissEnabled = true
    var didClose: (() -> Void)?

    init(
        runtime: AppRuntime,
        onOpenMainWindow: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {},
        onFeedback: @escaping () -> Void = { DeskFuseSupport.feedback() },
        onQuit: @escaping () -> Void = { MainRunLoopTerminationScheduler.scheduleDefaultTerminate() }
    ) {
        self.runtime = runtime
        model = HistoryPanelModel(runtime: runtime)

        let panel = HistoryFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.verticalWidth, height: 640),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.isMovable = false

        super.init(window: panel)
        panel.delegate = self
        panel.history = model

        model.onQuickPreviewPaste = { [weak self] id in
            self?.requestCopy(id, paste: true, plainText: false)
        }
        model.hostWindowProvider = { [weak self] in
            self?.window
        }

        let root = HistoryPanelView(
            model: model,
            onCopy: { [weak self] id in self?.requestCopy(id, paste: false, plainText: false) },
            onCommitSelection: { [weak self] in self?.commitSelection(paste: true) },
            onPaste: { [weak self] id in self?.requestCopy(id, paste: true, plainText: false) },
            onPastePlainText: { [weak self] id in self?.requestCopy(id, paste: true, plainText: true) },
            onSave: { [weak self] entry in self?.saveEntry(entry) },
            onEditContent: { [weak self] entry, point in self?.editEntry(entry, at: point) },
            onOpenInPreview: { [weak self] entry in self?.openInPreview(entry) },
            onSendToPeer: { [weak self] entry, peerID in self?.sendEntry(entry, to: peerID) },
            onRunWorkflow: { [weak self] entry, flow in self?.runWorkflow(flow, on: entry) },
            onToggleLayout: { [weak self] in self?.toggleLayout() },
            onOpenMainWindow: onOpenMainWindow,
            onOpenSettings: onOpenSettings,
            onFeedback: onFeedback,
            onQuit: onQuit,
            onClose: { [weak self] in self?.closePanel() }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.view.autoresizingMask = [.width, .height]
        self.hostingController = hosting
        if #available(macOS 26.0, *), !DFDeveloper.galleryCapture {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: panel.frame.size))
            glass.style = .regular
            glass.cornerRadius = DFRadius.glassShell
            glass.tintColor = nil
            glass.autoresizingMask = [.width, .height]
            glass.contentView = hosting.view
            panel.contentView = glass
        } else {
            panel.contentViewController = hosting
        }
    }

    required init?(coder: NSCoder) {
        fatalError("Programmatic history panel")
    }

    var panelWindow: NSWindow? { window }

    func present(
        atPointer: Bool = true,
        statusButton: NSStatusBarButton? = nil,
        forceDockMode: Bool? = nil
    ) {
        HistoryPanelTargetTracker.shared.rememberCurrent()
        presentedTarget = HistoryPanelTargetTracker.shared.target
        closingForPaste = false

        let dockMode = forceDockMode ?? HistoryPanelLayoutPreference.isHorizontal
        let screen = targetScreen(atPointer: atPointer, statusButton: statusButton)
        model.prepareForPresentation(dockMode: dockMode, pasteTargetName: presentedTarget?.localizedName)

        if let screen {
            applyLayoutFrame(dockMode: dockMode, screen: screen, atPointer: atPointer, statusButton: statusButton)
        }

        window?.hasShadow = true
        window?.appearance = NSApp.appearance

        if dockMode && autoDismissEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let panel = window {
            let targetFrame = panel.frame
            var startFrame = targetFrame
            startFrame.origin.y -= 28
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.makeKey()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1
            }
        } else {
            window?.alphaValue = 1
            window?.orderFrontRegardless()
            window?.makeKey()
        }
        isPresented = true
        releaseInitialSearchFocus()
        installMonitors(dockMode: dockMode)
    }

    /// 面板成为 key window 时 AppKit 会默认聚焦第一个文本框；打开时把焦点交还给窗口，
    /// 让空格快速查看、方向键与退格删除直接作用于卡片，敲字时再自动转入搜索框（同 v1）。
    private func releaseInitialSearchFocus() {
        let panel = window
        for delay in [0.0, 0.08] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak panel] in
                guard let self, let panel, self.isPresented, panel.attachedSheet == nil,
                      !HistoryPanelInputPromptController.shared.isVisible,
                      panel.firstResponder is NSTextView else { return }
                panel.makeFirstResponder(nil)
            }
        }
    }

    func toggleLayout() {
        model.finishDockReorder()
        model.dismissDockHoverPreview(suppressPointer: true)
        model.dismissBubblePreview()
        let nextDock = !model.isDockMode
        HistoryPanelLayoutPreference.setHorizontal(nextDock)
        model.isDockMode = nextDock
        model.dockRevealed = true
        guard isPresented, let screen = currentPanelScreen() else { return }
        if nextDock {
            applyLayoutFrame(dockMode: true, screen: screen, atPointer: false, statusButton: nil)
        } else {
            applyVerticalInPlaceFrame(screen: screen)
        }
        installDockWheelMonitor()
        window?.hasShadow = true
        window?.orderFrontRegardless()
        window?.makeKey()
    }

    func closePanel() {
        actionTask?.cancel()
        actionTask = nil
        actionToken = nil
        closingForPaste = false
        removeMonitors()
        isPresented = false
        window?.hasShadow = true
        model.resetTransientState()
        window?.orderOut(nil)
    }

    func teardown() {
        closePanel()
        model.release()
        window?.close()
        didClose?()
    }

    private func ownsInteractionWindow(_ candidate: NSWindow?) -> Bool {
        guard let candidate, let panel = window else { return false }
        if candidate === panel { return true }
        if candidate === panel.attachedSheet || candidate.sheetParent === panel { return true }
        if candidate === HistoryPanelQuickLookBubbleController.shared.window { return true }
        if candidate === HistoryPanelQuickPreviewController.shared.window { return true }
        if candidate === HistoryDockHoverPreviewController.shared.window { return true }
        if candidate === HistoryPanelInputPromptController.shared.window { return true }
        if HistoryPanelContentEditorController.shared.owns(candidate) { return true }
        return false
    }

    private func containsInteractionWindow(at point: NSPoint) -> Bool {
        if let panel = window, panel.isVisible, panel.frame.contains(point) { return true }
        if let sheet = window?.attachedSheet, sheet.isVisible, sheet.frame.contains(point) { return true }
        if let preview = HistoryPanelQuickPreviewController.shared.window, preview.frame.contains(point) { return true }
        if let hover = HistoryDockHoverPreviewController.shared.window, hover.frame.contains(point) { return true }
        if let bubble = HistoryPanelQuickLookBubbleController.shared.window, bubble.frame.contains(point) { return true }
        if let prompt = HistoryPanelInputPromptController.shared.window, prompt.frame.contains(point) { return true }
        if HistoryPanelContentEditorController.shared.containsWindow(at: point) { return true }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        model.finishDockReorder()
        guard isPresented, autoDismissEnabled, !closingForPaste else { return }
        if HistoryPanelMenuSession.isTracking { return }
        if window?.attachedSheet != nil { return }
        if HistoryPanelInputPromptController.shared.isVisible { return }
        if ownsInteractionWindow(NSApp.keyWindow) { return }
        // 若应用不再活跃或焦点切到主窗口等无关窗口，则收起面板。
        closePanel()
    }

    func windowWillClose(_ notification: Notification) {
        removeMonitors()
        isPresented = false
        actionTask?.cancel()
        actionTask = nil
        model.release()
        didClose?()
    }

    // MARK: - Positioning

    private func targetScreen(atPointer: Bool, statusButton: NSStatusBarButton?) -> NSScreen? {
        if let statusButton, let buttonScreen = statusButton.window?.screen {
            return buttonScreen
        }
        if atPointer {
            let mouse = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
                return screen
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func currentPanelScreen() -> NSScreen? {
        window?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private static func dockWidth(for visibleWidth: CGFloat) -> CGFloat {
        min(visibleWidth, max(360, visibleWidth - 16))
    }

    private func applyLayoutFrame(
        dockMode: Bool,
        screen: NSScreen,
        atPointer: Bool,
        statusButton: NSStatusBarButton?
    ) {
        guard let panel = window else { return }
        let area = screen.visibleFrame
        if dockMode {
            let width = Self.dockWidth(for: area.width)
            let frame = NSRect(
                x: area.midX - width / 2,
                y: area.minY,
                width: width,
                height: Self.dockHeight
            )
            panel.setFrame(frame, display: true)
            return
        }

        let visible = area.insetBy(dx: 8, dy: 8)
        let width = min(Self.verticalWidth, visible.width)
        let height = min(780, max(360, visible.height - 40))

        let origin: NSPoint
        if let statusButton, let buttonWindow = statusButton.window {
            let buttonRect = buttonWindow.convertToScreen(statusButton.convert(statusButton.bounds, to: nil))
            let preferredX = buttonRect.midX - width / 2
            let x = min(max(preferredX, visible.minX), max(visible.minX, visible.maxX - width))
            let y = max(visible.minY, min(buttonRect.minY - height - 6, visible.maxY - height))
            origin = NSPoint(x: x, y: y)
        } else if atPointer {
            let mouse = NSEvent.mouseLocation
            let preferredX = mouse.x + 12 + width <= visible.maxX ? mouse.x + 12 : mouse.x - width - 12
            let x = min(max(preferredX, visible.minX), max(visible.minX, visible.maxX - width))
            let y = min(max(mouse.y + 16 - height, visible.minY), max(visible.minY, visible.maxY - height))
            origin = NSPoint(x: x, y: y)
        } else {
            let x = area.maxX - width - 8
            let y = area.maxY - height - 8
            origin = NSPoint(x: x, y: y)
        }

        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
    }

    private func applyVerticalInPlaceFrame(screen: NSScreen) {
        guard let panel = window else { return }
        let area = screen.visibleFrame
        let width = min(Self.verticalWidth, area.width - 16)
        let height = min(780, max(360, area.height - 40))
        let frame = NSRect(
            x: area.maxX - width - 8,
            y: area.maxY - height - 8,
            width: width,
            height: height
        )
        panel.setFrame(frame, display: true)
    }

    // MARK: - Event Monitors

    private func installMonitors(dockMode: Bool) {
        removeMonitors()
        if autoDismissEnabled {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isPresented, !self.closingForPaste, !HistoryPanelMenuSession.isTracking else { return }
                    let mouse = NSEvent.mouseLocation
                    if self.containsInteractionWindow(at: mouse) {
                        return
                    }
                    if self.window?.attachedSheet != nil {
                        return
                    }
                    self.closePanel()
                }
            }
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.isPresented, !self.closingForPaste, !HistoryPanelMenuSession.isTracking else { return }
                    if let clicked = event.window, !self.ownsInteractionWindow(clicked) {
                        self.closePanel()
                    }
                }
                return event
            }
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isPresented, !self.closingForPaste else { return }
                    self.closePanel()
                }
            }
        }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                self.model.commandHeld = event.modifierFlags.contains(.command)
            }
            return event
        }
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isPresented, let panel = self.window, event.window === panel,
                      panel.attachedSheet == nil,
                      !HistoryPanelInputPromptController.shared.isVisible else {
                    return false
                }
                return self.handleKeyDown(event)
            }
            return handled ? nil : event
        }
        installDockWheelMonitor()
    }

    private func installDockWheelMonitor() {
        removeDockWheelMonitor()
        dockWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isPresented,
                      let panel = self.window, event.window === panel else {
                    return false
                }
                // Don't forward the previous results' trackpad inertia to the new scroll view.
                if event.phase.contains(.began) {
                    self.wheelGestureSearch = self.model.loadedSearch
                } else if !event.momentumPhase.isEmpty, self.wheelGestureSearch != self.model.loadedSearch {
                    return true
                }
                return self.forwardWheelToHorizontal(event, in: panel)
            }
            return consumed ? nil : event
        }
    }

    private func removeDockWheelMonitor() {
        if let dockWheelMonitor {
            NSEvent.removeMonitor(dockWheelMonitor)
            self.dockWheelMonitor = nil
            wheelGestureSearch = nil
        }
    }

    private func removeMonitors() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
            self.keyDownMonitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        removeDockWheelMonitor()
    }

    /// 将横版悬浮窗上的垂直滚轮与离散横向滚轮（如 Logi MX Master 侧边拇指滚轮）
    /// 统一转发到水平 NSScrollView；在非激活 NSPanel 中，AppKit 常会丢弃非精密横向滚轮事件。
    private func forwardWheelToHorizontal(_ event: NSEvent, in panel: NSWindow) -> Bool {
        let precise = event.hasPreciseScrollingDeltas
        let scale: CGFloat = precise ? 1 : 22

        var rawY = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.deltaY
        var rawX = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.deltaX
        if rawX == 0, let cg = event.cgEvent {
            let pointX = cg.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            let lineX = cg.getDoubleValueField(.scrollWheelEventDeltaAxis2)
            rawX = pointX != 0 ? CGFloat(pointX) : CGFloat(lineX)
        }
        if rawY == 0, let cg = event.cgEvent {
            let pointY = cg.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let lineY = cg.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            rawY = pointY != 0 ? CGFloat(pointY) : CGFloat(lineY)
        }

        guard let contentView = panel.contentView else { return false }
        let location = contentView.convert(event.locationInWindow, from: nil)
        let scrollView = findHorizontalScrollView(at: location, in: contentView)
            ?? (model.isDockMode ? findWidestHorizontalScrollView(in: contentView) : nil)
        guard let scrollView, let documentView = scrollView.documentView else { return false }

        let deltaY = rawY * scale
        let deltaX = rawX * scale

        if model.isDockMode, abs(deltaY) > 0.1 || abs(deltaX) > 0.1 {
            model.dismissDockHoverPreview(suppressPointer: true)
        }

        let horizontalStep: CGFloat
        if abs(deltaY) > abs(deltaX), abs(deltaY) > 0.1 {
            horizontalStep = deltaY
        } else if abs(deltaX) > 0.1 {
            // 触控板横向滑动（带手势阶段）在应用激活时保留系统原生惯性；
            // 鼠标横向滚轮没有阶段——包括被滚轮平滑改写成像素滚动的 MX Master 拇指滚轮——
            // 以及非激活浮窗场景，直接由本监控驱动，避免被系统丢弃。
            let trackpad = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            guard !trackpad || !NSApp.isActive else { return false }
            horizontalStep = deltaX
        } else {
            return false
        }

        let clipBounds = scrollView.contentView.bounds
        let maxX = max(0, documentView.frame.width - clipBounds.width)
        guard maxX > 0.5 else { return false }
        let nextX = min(max(0, clipBounds.origin.x - horizontalStep), maxX)
        scrollView.contentView.scroll(to: NSPoint(x: nextX, y: clipBounds.origin.y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        return true
    }

    private func findHorizontalScrollView(at location: NSPoint, in root: NSView) -> NSScrollView? {
        var cursor: NSView? = root.hitTest(location)
        while let view = cursor {
            if let scrollView = view as? NSScrollView, isHorizontalOnlyScrollView(scrollView) {
                return scrollView
            }
            cursor = view.superview
        }
        return nil
    }

    private func findWidestHorizontalScrollView(in root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ view: NSView) {
            if let scrollView = view as? NSScrollView, isHorizontalOnlyScrollView(scrollView) {
                if best == nil || scrollView.frame.width > best!.frame.width {
                    best = scrollView
                }
            }
            for child in view.subviews {
                walk(child)
            }
        }
        walk(root)
        return best
    }

    private func isHorizontalOnlyScrollView(_ scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let clipBounds = scrollView.contentView.bounds
        let canScrollHorizontal = documentView.frame.width > clipBounds.width + 0.5
        let canScrollVertical = documentView.frame.height > clipBounds.height + 0.5
        return canScrollHorizontal && !canScrollVertical
    }

    // MARK: - Keyboard Contract (与 v1 MenuBarClipboardView.handleKey 完全对齐)

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if model.dockReorder.drag != nil {
            if event.keyCode == 53 { model.finishDockReorder() }
            return true
        }
        if window?.attachedSheet != nil || HistoryPanelInputPromptController.shared.isVisible || model.pendingDeleteEntry != nil { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let fieldEditor = window?.firstResponder as? NSTextView
        if fieldEditor?.hasMarkedText() == true { return false }
        let editingText = fieldEditor != nil

        if modifiers == .command {
            let char = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if char == "f" {
                model.requestFocus()
                return true
            }
            if char == "c" {
                if editingText, (fieldEditor?.selectedRange.length ?? 0) > 0 {
                    return false
                }
                if model.selectedEntry != nil {
                    commitSelection(paste: false)
                    return true
                }
            }
            if !editingText, char == "t", let entry = model.selectedEntry {
                model.requestTitleEdit(entry)
                return true
            }
            if !editingText, char == "s", let entry = model.selectedEntry {
                saveEntry(entry)
                return true
            }
            if !editingText, char == "e", let entry = model.selectedEntry {
                editEntry(entry, at: nil)
                return true
            }
            if !editingText, char == "o", let entry = model.selectedEntry, HistoryMasonryLayout.hasImage(entry) {
                openInPreview(entry)
                return true
            }
            if let digit = Int(char), (1...9).contains(digit), model.rows.indices.contains(digit - 1) {
                let target = model.rows[digit - 1]
                model.select(target.id, followPreview: false)
                requestCopy(target.id, paste: true, plainText: false)
                return true
            }
        }

        // Return pastes; Option+Return copies without pasting.
        if event.keyCode == 36 || event.keyCode == 76 {
            if modifiers == .shift, !model.batchMode, let entry = model.selectedEntry,
               entry.formats.contains("public.utf8-plain-text"), !HistoryMasonryLayout.hasImage(entry) {
                requestCopy(entry.id, paste: true, plainText: true)
                return true
            }
            if modifiers.isEmpty || modifiers == .option {
                commitSelection(paste: modifiers.isEmpty)
                return true
            }
        }
        if event.keyCode == 49, modifiers.isEmpty, !editingText, model.batchMode {
            model.toggleFocusedCheckmark()
            return true
        }

        // 未聚焦搜索框时敲击可打印字符，自动聚焦搜索框并把本次按键输入进去。
        if !editingText, modifiers.isEmpty || modifiers == .shift, startsTyping(event) {
            beginTyping(event)
            return true
        }

        let extending = modifiers == .shift && (123...126).contains(event.keyCode)
        guard modifiers.isEmpty || (extending && !editingText) else { return false }

        // Space 切换系统快速查看（搜索框未聚焦时生效）。
        if event.keyCode == 49 {
            guard !editingText else { return false }
            model.toggleSystemQuickLook()
            return true
        }

        let displayMode = HistoryPanelView.currentDisplayMode()
        switch event.keyCode {
        case 53: // Esc：先关快速查看、悬停预览或预览气泡，再清筛选，最后关面板
            if HistoryPanelQuickPreviewController.shared.close() {
                return true
            }
            if model.dismissDockHoverPreview(suppressPointer: true) {
                return true
            }
            if model.dismissBubblePreview() {
                return true
            }
            if model.batchMode {
                model.toggleBatchMode()
            } else if !model.query.isEmpty {
                model.query = ""
            } else if model.listID != nil || model.favoritesOnly || model.selectedKind != nil {
                model.selectFilter()
            } else {
                closePanel()
            }
            return true
        case 51, 117: // Backspace / Forward Delete
            if editingText { return false }
            model.deleteSelected()
            return true
        case 126: // Up arrow
            guard !model.isDockMode else { return false }
            window?.makeFirstResponder(nil)
            model.move(.up, displayMode: displayMode, extending: extending)
            return true
        case 125: // Down arrow
            guard !model.isDockMode else { return false }
            window?.makeFirstResponder(nil)
            model.move(.down, displayMode: displayMode, extending: extending)
            return true
        case 123: // Left arrow
            guard !editingText else { return false }
            guard model.isDockMode || displayMode == .grid else { return false }
            window?.makeFirstResponder(nil)
            model.move(.left, displayMode: displayMode, extending: extending)
            return true
        case 124: // Right arrow
            guard !editingText else { return false }
            guard model.isDockMode || displayMode == .grid else { return false }
            window?.makeFirstResponder(nil)
            model.move(.right, displayMode: displayMode, extending: extending)
            return true
        default:
            return false
        }
    }

    private func startsTyping(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let scalar = event.characters?.unicodeScalars.first else { return false }
        if scalar == " " || CharacterSet.controlCharacters.contains(scalar) { return false }
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    private func beginTyping(_ event: NSEvent) {
        model.dismissDockHoverPreview(suppressPointer: true)
        model.requestFocus()
        let panel = window
        DispatchQueue.main.async {
            guard let editor = panel?.firstResponder as? NSTextView else { return }
            editor.moveToEndOfDocument(nil)
            editor.keyDown(with: event)
        }
    }

    // MARK: - Copy & Paste (含纯文本粘贴与跨设备按需拉取)

    private func commitSelection(paste: Bool) {
        guard !model.copying else { return }
        let ids = model.batchMode ? model.batch.ids : []
        guard let id = model.batchMode ? ids.first : model.selection else { return }
        requestCopy(id, paste: paste, plainText: false, batch: ids)
    }

    private func requestCopy(_ id: UUID, paste: Bool, plainText: Bool, batch: [UUID] = []) {
        model.dismissDockHoverPreview(suppressPointer: true)
        guard model.actionGeneration(for: id) != nil else {
            model.showStatus("剪贴板记录正在更新，请稍后重新选择。", error: true)
            return
        }
        actionTask?.cancel()
        let token = UUID()
        actionToken = token
        actionTask = Task { [weak self] in
            guard let self else { return }
            await self.copy(id, paste: paste, plainText: plainText, token: token, batch: batch)
            if self.actionToken == token { self.actionTask = nil }
        }
    }

    private func isActionAdmitted(_ token: UUID) -> Bool {
        isPresented && !runtime.isStopping && actionToken == token && !Task.isCancelled
    }

    private func ensureLocalMaterialized(_ id: UUID, token: UUID) async throws -> MaterializedClipboard {
        guard let session = runtime.session else { throw AppActionError.sessionUnavailable }
        do {
            return try await session.publication(id)
        } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
            guard let devices = runtime.devices else { throw original }
            if actionToken == token {
                model.showStatus("正在从来源设备获取内容…", copying: true)
            }
            let fetched: Bool? = await devices.fetchClipboard(historyID: id, allowPreempt: true)
            guard isActionAdmitted(token) else { throw CancellationError() }
            if fetched == nil, original == .missingBlob { throw original }
            switch fetched {
            case true?:
                return try await session.publication(id)
            case false?:
                throw HistoryPanelActionFailure.message("来源设备未能提供内容，可能已过期。请在对端重新复制。")
            case nil:
                throw HistoryPanelActionFailure.message("来源设备未连接，内容尚未保存在本机。连接后再试。")
            }
        }
    }

    private func copy(_ id: UUID, paste: Bool, plainText: Bool, token: UUID, batch: [UUID]) async {
        guard isActionAdmitted(token) else { return }
        guard !runtime.isStopping else {
            model.showStatus("DeskFuse 正在退出，未复制。", error: true)
            return
        }
        model.showStatus(paste ? "正在复制并准备粘贴…" : "正在准备内容…", copying: true)
        defer {
            if actionToken == token {
                model.finishCopy()
            }
        }
        do {
            if batch.count > 1 {
                try await runtime.copyOrdered(batch) {
                    self.isActionAdmitted(token) && self.model.batch.ids == batch
                }
            } else if plainText {
                let materialized = try await ensureLocalMaterialized(id, token: token)
                guard isActionAdmitted(token) else { return }
                guard let bytes = materialized.bytes["public.utf8-plain-text"],
                      let text = String(data: bytes, encoding: .utf8), !text.isEmpty else {
                    throw HistoryPanelActionFailure.message("这条记录没有可用的纯文本，请使用原格式粘贴。")
                }
                try await runtime.copyPlainText(text, historyID: id)
            } else {
                do {
                    try await runtime.copy(id, admitted: { [weak self] in self?.isActionAdmitted(token) == true })
                } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
                    _ = try await ensureLocalMaterialized(id, token: token)
                    guard isActionAdmitted(token) else { return }
                    try await runtime.copy(id, admitted: { [weak self] in self?.isActionAdmitted(token) == true })
                }
            }
        } catch is CancellationError {
            return
        } catch let failure as OrderedClipboardError {
            guard isActionAdmitted(token) else { return }
            model.showStatus(failure.message, error: true)
            return
        } catch let failure as HistoryPanelActionFailure {
            guard actionToken == token else { return }
            model.showStatus(failure.localizedDescription, error: true)
            return
        } catch AppActionError.clipboardChanged {
            guard isActionAdmitted(token) else { return }
            model.showStatus("准备内容时剪贴板发生变化，未覆盖新复制。请重试。", error: true)
            return
        } catch AppActionError.sessionUnavailable {
            guard actionToken == token else { return }
            model.showStatus("历史库当前不可用，未复制。请重新打开 DeskFuse 后再试。", error: true)
            return
        } catch {
            guard actionToken == token else { return }
            runtime.recordFailure(error)
            model.showStatus(HistoryPresentation.recovery(error), error: true)
            return
        }

        guard isActionAdmitted(token) else { return }
        guard paste else {
            model.showStatus("已复制到剪贴板。")
            closePanel()
            return
        }

        guard let target = presentedTarget else {
            model.showStatus("内容已复制，但没有记录到可粘贴的原应用。请手动粘贴。", error: true)
            return
        }

        guard isActionAdmitted(token) else { return }
        let generation = runtime.board.changeCount
        closingForPaste = true
        model.dismissDockHoverPreview(suppressPointer: true)
        model.dismissBubblePreview()
        HistoryPanelQuickPreviewController.shared.close()
        window?.orderOut(nil)
        // A nonactivating panel can own keyboard focus while the target is
        // already frontmost. Allow focus to return before posting Command-V.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(600))
        var failure = NativeWorkflowPasteController.preflight(target)
        if failure == .targetNotFrontmost {
            _ = activate(target)
        } else if failure == nil, !batch.isEmpty {
            try? await Task.sleep(for: .milliseconds(30))
        }
        while failure == .targetNotFrontmost,
              actionToken == token,
              !Task.isCancelled,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
            if Task.isCancelled || actionToken != token {
                closingForPaste = false
                return
            }
            failure = NativeWorkflowPasteController.preflight(target)
        }
        guard actionToken == token, !Task.isCancelled else {
            closingForPaste = false
            return
        }
        if failure == nil {
            failure = NativeWorkflowPasteController.paste(
                into: target,
                expectedChangeCount: generation,
                pasteboard: runtime.board
            )
        }

        guard !Task.isCancelled else {
            closingForPaste = false
            return
        }
        closingForPaste = false
        if let failure {
            DFLog.warning("clipboard", "panel paste not sent reason=\(failure)")
            if failure == .accessibilityDenied, !runtime.ephemeral {
                closePanel()
                PermissionCoordinator.shared.ensurePermissions(.clipboardAutoPaste, preferInWindow: false)
                return
            }
            model.showStatus(pasteFailureMessage(failure, target: target), error: true)
            restorePanel()
            return
        }
        DFLog.info("clipboard", "panel paste shortcut posted count=\(max(1, batch.count))")
        closePanel()
    }

    // MARK: - 保存、编辑、在预览中打开、发送到设备与工作流（与 v1 ClipboardItemActions 对齐）

    private func loadMaterializedForAction(_ entry: HistoryEntry) async throws -> MaterializedClipboard {
        try await Self.loadMaterializedForAction(entry, runtime: runtime)
    }

    private static func loadMaterializedForAction(_ entry: HistoryEntry, runtime: AppRuntime) async throws -> MaterializedClipboard {
        guard let session = runtime.session else { throw AppActionError.sessionUnavailable }
        do {
            return try await session.publication(entry.id)
        } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
            guard let devices = runtime.devices, await devices.fetchClipboard(historyID: entry.id) == true else {
                throw original
            }
            return try await session.publication(entry.id)
        }
    }

    private func saveEntry(_ entry: HistoryEntry) {
        guard !entry.formats.contains(FinderHistoryReference.format) else { return }
        closePanel()
        Self.saveFile(entry, runtime: runtime)
    }

    /// Popup and main history cards export the same full payload. A preview may
    /// be truncated and must never be substituted for the original content.
    static func saveFile(_ entry: HistoryEntry, runtime: AppRuntime) {
        Task { @MainActor in
            do {
                let materialized = try await loadMaterializedForAction(entry, runtime: runtime)
                let choices: [(String, String, UTType)]
                if HistoryMasonryLayout.hasImage(entry) {
                    choices = [("public.png", "剪贴板图片.png", .png), ("public.tiff", "剪贴板图片.tiff", .tiff)]
                } else {
                    choices = [("public.utf8-plain-text", "剪贴板文本.txt", .plainText),
                               ("public.rtf", "剪贴板文本.rtf", .rtf), ("public.html", "剪贴板文本.html", .html)]
                }
                guard let (key, name, type) = choices.first(where: { materialized.bytes[$0.0]?.isEmpty == false }),
                      let data = materialized.bytes[key] else { throw HistoryError.missingBlob }
                let panel = NSSavePanel()
                panel.allowedContentTypes = [type]
                panel.canCreateDirectories = true
                panel.nameFieldStringValue = name
                NSApp.activate(ignoringOtherApps: true)
                let url: URL? = await withCheckedContinuation { continuation in
                    panel.begin { response in
                        continuation.resume(returning: response == .OK ? panel.url : nil)
                    }
                }
                guard let url else { return }
                try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
            } catch {
                runtime.recordFailure(error)
                let alert = NSAlert()
                alert.messageText = "无法保存剪贴板内容"
                alert.informativeText = error is HistoryError
                    ? "没有取得完整内容，请连接来源设备后重试。"
                    : "请检查目标文件夹的写入权限和可用空间后重试。"
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    private func openInPreview(_ entry: HistoryEntry) {
        guard HistoryMasonryLayout.hasImage(entry) else { return }
        closePanel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let materialized = try await self.loadMaterializedForAction(entry)
                let isPNG = materialized.bytes["public.png"] != nil
                guard let data = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"] else { return }
                let ext = isPNG ? "png" : "tiff"
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("DeskFuse-Preview", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: folder,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let url = folder.appendingPathComponent("deskfuse-preview-\(entry.id.uuidString.prefix(8)).\(ext)")
                try data.write(to: url, options: .atomic)
                if let previewApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
                    _ = try await NSWorkspace.shared.open([url], withApplicationAt: previewApp, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.open(url)
                }
            } catch {
                self.runtime.recordFailure(error)
            }
        }
    }

    private func editEntry(_ entry: HistoryEntry, at point: NSPoint?) {
        model.dismissDockHoverPreview(suppressPointer: true)
        if HistoryMasonryLayout.hasImage(entry) {
            openInPreview(entry)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let materialized = try await self.loadMaterializedForAction(entry)
                let text = materialized.bytes["public.utf8-plain-text"]
                    .map { String(decoding: $0, as: UTF8.self) } ?? entry.preview
                let rtf = materialized.bytes["public.rtf"] ?? Data()
                let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayTitle = custom.isEmpty ? HistoryMasonryLayout.panelClipboardTitle(entry) : custom
                HistoryPanelContentEditorController.shared.present(
                    entryID: entry.id,
                    title: displayTitle,
                    text: text,
                    rtf: rtf,
                    at: point,
                    panelVisible: self.isPresented
                ) { [weak self] attributed in
                    guard let self, let session = self.runtime.session else { return }
                    let styledRTF = HistoryPanelContentEditorController.extractStyledRTF(from: attributed)
                    let plainString = attributed.string
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        do {
                            let newID = try await session.saveEditedText(
                                replacing: entry.id,
                                text: plainString,
                                rtf: styledRTF,
                                title: custom.isEmpty ? nil : custom,
                                favorite: entry.favorite,
                                listIDs: entry.listIDs,
                                sourceAppID: entry.sourceAppID
                            )
                            self.model.selection = newID
                            self.runtime.historyChanged()
                        } catch {
                            self.model.showStatus(HistoryPresentation.recovery(error), error: true)
                        }
                    }
                }
            } catch {
                self.model.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    private func sendEntry(_ entry: HistoryEntry, to peerID: DeviceID) {
        guard let peerSession = runtime.peerSession(forFingerprint: peerID.fingerprint) else {
            model.showStatus("目标设备未连接。", error: true)
            return
        }
        guard peerSession.canSendClipboard else {
            model.showStatus("此设备未开启剪贴板发送，请在设备页调整同步方向。", error: true)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.loadMaterializedForAction(entry)
                try await peerSession.sendClipboardHistory(entry.id)
                self.closePanel()
            } catch {
                self.model.showStatus("发送到设备失败，请确认连接状态后重试。", error: true)
            }
        }
    }

    private func runWorkflow(_ definition: WorkflowDefinition, on entry: HistoryEntry) {
        guard let workflows = runtime.workflows else {
            model.showStatus("工作流会话尚未就绪。", error: true)
            return
        }
        let pasteTarget = definition.steps.last?.kind == .paste ? presentedTarget : nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.runtime.beginManualWorkflowRun() else {
                self.model.showStatus("已有工作流正在运行，请稍后重试。", error: true)
                return
            }
            defer { self.runtime.endManualWorkflowRun() }
            self.model.showStatus("正在运行工作流“\(definition.name)”…", copying: true)
            var temporaryInput: NativeWorkflowTemporaryInput?
            var result: WorkflowExecutionResult?
            defer {
                temporaryInput?.remove()
                result?.lease?.close()
                self.model.finishCopy()
            }
            do {
                let materialized = try await self.loadMaterializedForAction(entry)
                let generation = self.runtime.board.changeCount
                let input: WorkflowInput
                if HistoryMasonryLayout.hasImage(entry) {
                    let isPNG = materialized.bytes["public.png"] != nil
                    guard let data = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"] else {
                        throw HistoryError.missingBlob
                    }
                    let temp = try await NativeWorkflowClipboardInput.materializeImage(
                        data,
                        type: isPNG ? "public.png" : "public.tiff",
                        baseDirectory: self.runtime.directory.appendingPathComponent("WorkflowInputs", isDirectory: true)
                    )
                    temporaryInput = temp
                    input = .files([temp.url])
                } else {
                    let text = materialized.bytes["public.utf8-plain-text"]
                        .map { String(decoding: $0, as: UTF8.self) } ?? entry.preview
                    input = .text(text)
                }
                if definition.steps.last?.kind == .paste {
                    self.closingForPaste = true
                    self.window?.orderOut(nil)
                    if let target = pasteTarget {
                        _ = self.activate(target)
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                }
                let executed = try await workflows.run(
                    NativeWorkflowRunRequest(workflowID: definition.id, input: input)
                )
                result = executed
                guard self.runtime.workflows === workflows else { throw NativeWorkflowError.closed }
                let publication = try await self.runtime.publishWorkflowResult(
                    executed,
                    expectedGeneration: generation,
                    pasteTarget: pasteTarget
                )
                self.closingForPaste = false
                if case .unavailable(let failure) = publication.paste, let target = pasteTarget {
                    if failure == .accessibilityDenied, !self.runtime.ephemeral {
                        self.closePanel()
                        PermissionCoordinator.shared.ensurePermissions(.workflowPaste, preferInWindow: false)
                        return
                    }
                    self.restorePanel()
                    self.model.showStatus(self.pasteFailureMessage(failure, target: target), error: true)
                    return
                }
                self.closePanel()
            } catch {
                self.closingForPaste = false
                if !self.isPresented { self.restorePanel() }
                self.model.showStatus(WorkflowPresentation.message(error), error: true)
            }
        }
    }

    private func restorePanel() {
        window?.orderFrontRegardless()
        window?.makeKey()
        isPresented = true
    }

    private func activate(_ target: NativeWorkflowPasteTarget) -> Bool {
        guard let app = NSRunningApplication(
            processIdentifier: target.processIdentifier
        ), !app.isTerminated, !NativeWorkflowPasteController.isDeskFuse(target),
              app.bundleIdentifier == target.bundleIdentifier,
              let expected = target.launchDate, app.launchDate == expected else {
            return false
        }
        return app.activate(options: [])
    }

    private func pasteFailureMessage(
        _ failure: NativeWorkflowPasteFailure,
        target: NativeWorkflowPasteTarget
    ) -> String {
        switch failure {
        case .targetNotCaptured:
            return "内容已复制，但没有记录到原应用。请手动粘贴。"
        case .targetIsDeskFuse:
            return "原应用是 DeskFuse 自身，未自动粘贴。内容已复制。"
        case .targetTerminated:
            return "原应用 \(target.localizedName) 已退出。内容已复制，请手动粘贴。"
        case .targetNotFrontmost:
            return "未能把 \(target.localizedName) 切回前台。内容已复制，请手动粘贴。"
        case .accessibilityDenied:
            return "未获得辅助功能权限，未自动粘贴。内容已复制，请在原应用按 ⌘V。"
        case .clipboardChanged:
            return "复制后剪贴板又发生变化，未自动粘贴。请重新选择一条历史。"
        case .pasteboardUnavailable:
            return "剪贴板当前不可用，未自动粘贴。请重试。"
        case .eventInjectionFailed:
            return "无法向 \(target.localizedName) 发送粘贴按键。内容已复制，请手动粘贴。"
        }
    }
}

private enum HistoryPanelActionFailure: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}
