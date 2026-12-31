import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Dedicated window subclass for remote application proxy windows so Escape
/// and local shortcuts route cleanly to the remote app canvas.
@MainActor
final class RemoteProxyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 控制条只接收自己的鼠标操作，键盘和输入法焦点始终留在远程画布。
@MainActor
private final class RemoteAppControlsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class RemoteAppWindowModel: ObservableObject, RemoteResolutionModel {
    let isWindowsHost: Bool
    @Published var appName: String
    @Published var windowTitle: String
    @Published var peerName: String
    @Published var appIcon: NSImage?
    @Published var isStreaming = false
    @Published var isConnecting = true
    @Published var failureMessage: String?
    @Published var failureCode: RemoteFailureCode = .generic
    @Published var inputPermitted = false
    @Published var controlPaused = false
    var canControl: Bool { isStreaming && inputPermitted && !controlPaused && applicationState == .active }
    var controlsVisible: Bool { controlPaused || controlsRevealed || capsuleHovered || menuOpen || !isStreaming }
    @Published var manualQuality: RemoteQualityPreset?
    @Published var supports4K = false
    @Published var stats = RemoteStreamStats()
    @Published var availableWindows: [RemoteAppWindowInfo] = []
    @Published var activeWindowID: UInt32?
    @Published var showsMenuBar = false
    @Published var hasMenuBar = false
    @Published var applicationState: RemoteApplicationWindowState = .active
    @Published var crossAppHint: RemoteCrossAppHint?
    @Published var controlsRevealed = false
    @Published var controlsOutside = false
    @Published var capsuleHovered = false {
        didSet { onCapsuleHoverChanged?(capsuleHovered) }
    }
    @Published var menuOpen = false
    @Published var titlebarTint: RemoteTitlebarTint?
    /// 跟随远端窗口真实圆角裁切，避免两层圆角之间露出黑边。
    @Published var windowCornerRadius: CGFloat = DFRadius.window
    @Published var seamlessNativeChrome: Bool {
        didSet {
            guard oldValue != seamlessNativeChrome else { return }
            UserDefaults.standard.set(seamlessNativeChrome, forKey: Self.chromeModeDefaultsKey)
            onChromeStyleChanged?(seamlessNativeChrome)
        }
    }

    @Published var clarity: RemoteAppClarity {
        didSet {
            guard oldValue != clarity else { return }
            UserDefaults.standard.set(clarity.rawValue, forKey: Self.clarityDefaultsKey)
            onClarityChanged?()
        }
    }
    var onClarityChanged: (() -> Void)?
    var onChromeStyleChanged: ((Bool) -> Void)?
    private static let clarityDefaultsKey = "df.native.remoteApp.clarity"
    var onCapsuleHoverChanged: ((Bool) -> Void)?
    private static let chromeModeDefaultsKey = "df.native.remoteApp.seamlessChrome"

    init(app: RemoteAppInfo, peerName: String, isWindowsHost: Bool) {
        self.isWindowsHost = isWindowsHost
        self.appName = app.name
        self.windowTitle = app.name
        self.peerName = peerName
        self.appIcon = app.iconPNG.flatMap { NSImage(data: $0) }
        self.clarity = UserDefaults.standard.string(forKey: Self.clarityDefaultsKey)
            .flatMap(RemoteAppClarity.init(rawValue:)) ?? .auto
        if UserDefaults.standard.object(forKey: Self.chromeModeDefaultsKey) != nil {
            self.seamlessNativeChrome = UserDefaults.standard.bool(forKey: Self.chromeModeDefaultsKey)
        } else {
            self.seamlessNativeChrome = true
        }
    }
}

/// Standalone native-feeling macOS proxy window backed by a dedicated per-application
/// `CGVirtualDisplay` on the host Mac. Captures the entire virtual display (defaulting
/// to `visibleFrame` with one-click remote menu bar reveal) so popups, Quick Look previews,
/// Open/Save sheets, context menus, and IME windows all work natively.
@MainActor
final class RemoteApplicationWindowController: NSWindowController, NSWindowDelegate {
    let sessionID = UUID()
    let app: RemoteAppInfo
    private var dockTile: RemoteAppDockTile?
    let appKey: String
    let peerID: DeviceID

    private weak var computerSession: RemoteComputerSession?
    private let model: RemoteAppWindowModel
    private let canvasView = RemoteVideoCanvasView(mode: .application)
    private var hostingController: NSHostingController<RemoteAppWindowOverlayView>?
    private let controlsPanel = RemoteAppControlsPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )

    private var resizeDebounceTask: Task<Void, Never>?
    private var hideControlsTask: Task<Void, Never>?
    private var crossAppDismissTask: Task<Void, Never>?
    private let initialWindowFrame: NSRect
    private var hasPresentedInitialFrame = false
    private var hasSyncedInitialSize = false
    private var isSyncingLocalWindowSize = false
    private var userHasResized = false
    private var userContentSize: CGSize?
    private var awaitingResize = false
    private var lastSurfaceShowsMenuBar = false
    /// 对端最近一次上报的画面逻辑尺寸与缩放，用来判断本机窗口是否已经贴合画面。
    private var surfaceSize = CGSize.zero
    private var surfaceScale: Double = 0
    private var remoteCornerRadius: CGFloat = DFRadius.window
    /// 本机窗口相对远端画面的显示缩放（<= 1）。远端窗口比本机屏幕大时只在本机等比缩小显示，
    /// 远端应用保持原尺寸；本机窗口尺寸换算回远端逻辑尺寸时要除以它，避免把远端窗口改小。
    private var viewScale: CGFloat = 1
    private var streamPaused = false
    private var closed = false

    var onClose: ((UUID) -> Void)?

    init(app: RemoteAppInfo, session: RemoteComputerSession) {
        self.app = app
        self.appKey = app.appKey
        self.peerID = session.peerID
        self.computerSession = session
        self.model = RemoteAppWindowModel(app: app, peerName: session.peerName, isWindowsHost: session.isWindowsHost)

        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 120, y: 120, width: 1440, height: 900)
        let scale = Double(screen?.backingScaleFactor ?? 2.0)
        let initialLayout = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: app.primaryWindowSize,
            clientVisibleSize: visible.size,
            clientScaleFactor: scale
        )
        let targetW = initialLayout.clientContentSize.width
        let targetH = initialLayout.clientContentSize.height
        let initialRect = NSRect(
            x: (visible.midX - targetW / 2).rounded(),
            y: (visible.midY - targetH / 2).rounded(),
            width: targetW,
            height: targetH
        )
        self.initialWindowFrame = initialRect
        self.viewScale = CGFloat(initialLayout.viewScale)

        let window = RemoteProxyWindow(
            contentRect: initialRect,
            styleMask: [.borderless, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(app.name) — \(session.peerName)"
        // 下限与对端虚拟屏的最小逻辑尺寸一致，窗口再小对端也跟随不了，会留黑边。
        let minContentSize = NSSize(
            width: CGFloat(RemoteVirtualDisplayLayout.appMinLogicalWidth),
            height: CGFloat(RemoteVirtualDisplayLayout.appMinLogicalHeight)
        )
        window.minSize = minContentSize
        window.contentMinSize = minContentSize
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = false

        super.init(window: window)
        window.delegate = self

        setupContentHierarchy(in: window)
        configureCanvasCallbacks()
        model.onClarityChanged = { [weak self] in self?.scheduleDebouncedVirtualResize() }
        model.onChromeStyleChanged = { [weak self] _ in
            self?.applyChromeStyle()
        }
        model.onCapsuleHoverChanged = { [weak self] hovered in
            self?.updateHoverReveal(nearTop: hovered)
        }
        applyChromeStyle()
        // Re-apply initial frame AFTER assigning contentViewController and chrome style
        // so AppKit does not shrink the proxy window to minSize.
        applyWindowFrame(initialRect, to: window, display: false)
        startStreaming()
        dockTile = RemoteAppDockTile(
            sessionID: sessionID,
            app: app,
            peerName: session.peerName,
            onActivate: { [weak self] in self?.present() },
            onQuit: { [weak self] in self?.window?.close() }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Programmatic window controller")
    }

    var displayTitle: String { "\(model.appName) — \(model.peerName)" }
    var displayIcon: NSImage? { model.appIcon }

    func present() {
        if !hasPresentedInitialFrame {
            hasPresentedInitialFrame = true
            if let window {
                applyWindowFrame(initialWindowFrame, to: window, display: false)
            }
        }
        showWindow(nil)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(canvasView)
        NSApp.activate(ignoringOtherApps: true)
        layoutControls()
        updateStreamPauseState()
    }

    func focus() {
        present()
        if model.canControl { computerSession?.focusWindow(sessionID: sessionID) }
    }

    func reconnect() {
        model.supports4K = false
        model.failureMessage = nil
        model.failureCode = .generic
        model.isConnecting = true
        model.isStreaming = false
        model.inputPermitted = false
        updateInputState()
        model.applicationState = .active
        canvasView.resetDisplay()
        startStreaming()
    }

    // MARK: - View Hierarchy & Chrome

    private func setupContentHierarchy(in window: NSWindow) {
        let rootView = RemoteAppWindowOverlayView(
            model: model,
            canvas: canvasView,
            onReconnect: { [weak self] in self?.reconnect() },
            onFallbackDesktop: { [weak self] in
                guard let self, let session = self.computerSession else { return }
                RemoteWindowManager.shared.openFallbackPhysicalDesktop(session: session)
                self.window?.close()
            },
            onActivateOrNewWindow: { [weak self] in
                guard let self else { return }
                self.computerSession?.activateOrNewWindow(sessionID: self.sessionID)
            },
            onOpenCrossApp: { [weak self] hint in
                guard let self, let session = self.computerSession else { return }
                self.dismissCrossAppHint()
                let appInfo = session.appInfo(for: hint)
                RemoteWindowManager.shared.openApplication(appInfo, session: session)
            },
            onDismissCrossApp: { [weak self] in
                self?.dismissCrossAppHint()
            },
            onCloseWindow: { [weak self] in self?.window?.close() },
            onVisibilityChange: { [weak self] in self?.layoutControls() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hosting.preferredContentSize = initialWindowFrame.size
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingController = hosting
        window.contentViewController = hosting
        window.initialFirstResponder = canvasView

        let bar = RemoteAppControlBar(
            model: model,
            onToggleMenuBar: { [weak self] in self?.toggleMenuBar() },
            onToggleControl: { [weak self] in self?.toggleControl() },
            onShowOptions: { [weak self] in self?.showOptionsMenu() },
            onCloseWindow: { [weak self] in self?.window?.close() }
        )
        let barHost = NSHostingController(rootView: bar)
        barHost.sizingOptions = []
        controlsPanel.isOpaque = false
        controlsPanel.backgroundColor = .clear
        controlsPanel.hasShadow = true
        controlsPanel.hidesOnDeactivate = false
        controlsPanel.isReleasedWhenClosed = false
        controlsPanel.acceptsMouseMovedEvents = true
        controlsPanel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        controlsPanel.contentViewController = barHost
    }

    /// 子窗口不参与画布尺寸计算，内外切换时不会重设远程分辨率或改变输入坐标。
    private func layoutControls() {
        guard !closed, let window, window.isVisible, !window.isMiniaturized,
              model.controlsVisible, let screen = window.screen ?? NSScreen.main else {
            detachControls()
            return
        }
        let visible = screen.visibleFrame
        let content = window.convertToScreen(window.contentLayoutRect)
        let height = DFMetrics.controlHeight
        let width = min(600, content.width, visible.width)
        let outside = !window.styleMask.contains(.fullScreen) && window.frame.maxY + height <= visible.maxY
        let above = min(window.frame.maxY + DFSpace.xs, visible.maxY - height)
        let x = min(max((content.midX - width / 2).rounded(), visible.minX), visible.maxX - width)
        let y = outside ? above : min(content.maxY, visible.maxY) - DFSpace.s - height
        let frame = NSRect(x: x, y: max(y, visible.minY), width: width, height: height)
        if model.controlsOutside != outside { model.controlsOutside = outside }
        if controlsPanel.frame != frame { controlsPanel.setFrame(frame, display: true) }
        if controlsPanel.parent !== window {
            window.addChildWindow(controlsPanel, ordered: .above)
        }
        if !controlsPanel.isVisible { controlsPanel.orderFront(nil) }
    }

    private func detachControls() {
        guard let parent = controlsPanel.parent else { return }
        parent.removeChildWindow(controlsPanel)
        controlsPanel.orderOut(nil)
        if model.capsuleHovered { model.capsuleHovered = false }
    }

    private func toggleMenuBar() {
        model.showsMenuBar.toggle()
        computerSession?.setMenuBarVisible(sessionID: sessionID, visible: model.showsMenuBar)
    }

    private func showOptionsMenu() {
        guard !model.menuOpen, controlsPanel.isVisible else { return }
        model.menuOpen = true
        defer {
            model.menuOpen = false
            // 系统菜单跟踪期间可能收不到退出悬停事件。
            model.capsuleHovered = controlsPanel.isVisible && controlsPanel.frame.contains(NSEvent.mouseLocation)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if model.canControl && (model.hasMenuBar || model.showsMenuBar) {
            menu.desktopAction("显示远程系统菜单栏", checked: model.showsMenuBar, action: toggleMenuBar)
            menu.addItem(.separator())
        }
        if model.canControl && model.availableWindows.count > 1 {
            menu.addItem(.sectionHeader(title: "置前应用窗口"))
            for appWindow in model.availableWindows {
                menu.desktopAction(appWindow.title, checked: appWindow.windowID == model.activeWindowID) {
                    self.computerSession?.focusAppWindow(sessionID: self.sessionID, windowID: appWindow.windowID)
                }
            }
            menu.addItem(.separator())
        }
        menu.addItem(.sectionHeader(title: "分辨率"))
        menu.addResolutionOptions(model: model, pixels: canvasView.videoSize) { [weak self] selection in
            guard let self, let quality = self.model.selectQuality(selection) else { return }
            self.computerSession?.updateQuality(sessionID: self.sessionID, quality: quality)
        }
        menu.addItem(.separator())
        menu.desktopAction("刷新画面（重新同步关键帧）") {
            self.computerSession?.requestKeyFrame(sessionID: self.sessionID)
        }
        if !model.isWindowsHost {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "清晰度"))
            for option in RemoteAppClarity.allCases {
                menu.desktopAction(option.title, checked: model.clarity == option) { self.model.clarity = option }
            }
        }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "窗口外观"))
        menu.desktopAction("无缝本机应用样式", checked: model.seamlessNativeChrome) {
            self.model.seamlessNativeChrome = true
        }
        menu.desktopAction("融合标准标题栏", checked: !model.seamlessNativeChrome) {
            self.model.seamlessNativeChrome = false
        }
        menu.addItem(.separator())
        menu.desktopAction("重新连接", action: reconnect)
        menu.desktopAction("最小化本机窗口（⌃⌥⌘M）") { self.window?.miniaturize(nil) }
        menu.desktopAction("关闭远程窗口（⌃⌥⌘W）") { self.window?.close() }
        let anchor = NSPoint(x: controlsPanel.frame.maxX - menu.size.width, y: controlsPanel.frame.minY - DFSpace.xs)
        menu.popUp(positioning: nil, at: anchor, in: nil)
    }

    private func applyChromeStyle() {
        guard let window else { return }
        let seamless = model.seamlessNativeChrome
        if seamless {
            window.styleMask = [.borderless, .closable, .miniaturizable, .resizable]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.appearance = nil
        } else {
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isOpaque = true
            applyTitlebarTint(to: window)
            window.standardWindowButton(.closeButton)?.isHidden = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isHidden = false
        }
        updateWindowCorners()
        layoutControls()
    }

    private func updateWindowCorners() {
        guard let window else { return }
        let content = window.contentLayoutRect.size
        let scale = surfaceSize.width > 0 && surfaceSize.height > 0
            ? min(content.width / surfaceSize.width, content.height / surfaceSize.height) : viewScale
        let backing = max(1, window.backingScaleFactor)
        let radius = model.seamlessNativeChrome && !window.styleMask.contains(.fullScreen)
            ? min(40, (remoteCornerRadius * scale * backing).rounded(.up) / backing) : 0
        if model.windowCornerRadius != radius { model.windowCornerRadius = radius }
        if canvasView.cornerRadius != radius { canvasView.cornerRadius = radius }
        if let layer = hostingController?.view.layer, layer.cornerRadius != radius {
            layer.cornerCurve = .continuous
            layer.cornerRadius = radius
            layer.masksToBounds = radius > 0
            window.invalidateShadow()
        }
    }

    private func applyTitlebarTint(to window: NSWindow) {
        guard !model.seamlessNativeChrome else { return }
        if let tint = model.titlebarTint {
            window.backgroundColor = NSColor(srgbRed: tint.r, green: tint.g, blue: tint.b, alpha: 1.0)
            window.appearance = NSAppearance(named: tint.isDark ? .darkAqua : .aqua)
        } else {
            window.backgroundColor = .windowBackgroundColor
            window.appearance = NSApp.appearance
        }
    }

    // MARK: - Streaming & Input Wiring

    private func configureCanvasCallbacks() {
        canvasView.isInputEnabled = false
        canvasView.bindSession(computerSession, sessionID: sessionID, owner: self)
        canvasView.onLocalShortcut = { [weak self] shortcut in
            guard let self else { return false }
            switch shortcut {
            case .releaseControl:
                if !self.model.controlPaused { self.toggleControl() }
                return true
            case .closeWindow:
                self.window?.close()
                return true
            case .minimizeWindow:
                self.window?.miniaturize(nil)
                return true
            case .toggleFullScreenOrZoom:
                self.window?.zoom(nil)
                return true
            }
        }
        canvasView.onPointerHover = { [weak self] localPoint, viewSize in
            guard let self else { return }
            let nearTop = localPoint.x >= 0 && (viewSize.height - localPoint.y) <= 44
            self.updateHoverReveal(nearTop: nearTop)
        }
        canvasView.onStatsUpdate = { [weak self] stats in
            self?.model.stats = stats
        }
    }

    private func updateInputState() {
        guard canvasView.isInputEnabled != model.canControl else { return }
        canvasView.isInputEnabled = model.canControl
        if !model.canControl { canvasView.releaseAllLocalState() }
    }

    private func toggleControl() {
        guard model.isStreaming, model.inputPermitted else { return }
        model.controlPaused.toggle()
        updateInputState()
        window?.makeFirstResponder(canvasView)
        if model.canControl {
            computerSession?.focusWindow(sessionID: sessionID)
            updateHoverReveal(nearTop: false)
        }
    }

    private func updateHoverReveal(nearTop: Bool, hideDelay: Duration = .milliseconds(360)) {
        guard !closed else { return }
        if nearTop || model.capsuleHovered {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            if !model.controlsRevealed {
                model.controlsRevealed = true
            }
        } else if model.controlsRevealed && !model.menuOpen && !model.capsuleHovered {
            hideControlsTask?.cancel()
            hideControlsTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: hideDelay) } catch { return }
                guard let self, !self.model.menuOpen, !self.model.capsuleHovered else { return }
                self.model.controlsRevealed = false
            }
        }
    }

    private func startStreaming() {
        guard let computerSession else {
            model.isConnecting = false
            model.failureMessage = "设备连接已断开。"
            model.failureCode = .generic
            return
        }

        let screen = window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 120, y: 120, width: 1440, height: 900)
        let scale = model.clarity.scaleFactor(backing: Double(window?.backingScaleFactor ?? screen?.backingScaleFactor ?? 2.0))

        let callbacks = RemoteViewerCallbacks(
            onSurface: { [weak self] meta in
                self?.handleSurfaceUpdate(meta)
            },
            onVideoFrame: { [weak self] frame in
                guard let self else { return }
                if !self.model.isStreaming {
                    self.model.isStreaming = true
                    self.updateInputState()
                    self.model.controlsRevealed = true
                    self.updateHoverReveal(nearTop: false, hideDelay: .seconds(3))
                    self.model.isConnecting = false
                    self.model.failureMessage = nil
                    self.model.failureCode = .generic
                }
                self.canvasView.enqueue(frame)
            },
            onCursor: { [weak self] cursor in
                self?.canvasView.updateRemoteCursor(cursor)
            },
            onCrossAppActivated: { [weak self] hint in
                self?.presentCrossAppHint(hint)
            },
            onAppWindowDragged: { [weak self] in
                self?.canvasView.takeOverWindowDrag()
            },
            onFailure: { [weak self] message, code in
                guard let self else { return }
                if code == .appExited {
                    self.window?.close()
                    return
                }
                self.model.isConnecting = false
                self.model.isStreaming = false
                self.updateInputState()
                self.model.failureMessage = message
                self.model.failureCode = code
            },
            onStopped: { [weak self] in
                guard let self else { return }
                self.model.isConnecting = false
                self.model.isStreaming = false
                self.updateInputState()
                self.model.failureMessage = "远程应用会话已结束。"
                self.model.failureCode = .generic
            }
        )
        computerSession.startApplicationSession(
            sessionID: sessionID,
            appID: app.id,
            bundleIdentifier: app.bundleIdentifier,
            clientMaxWidth: Int(visible.width.rounded()),
            clientMaxHeight: Int(visible.height.rounded()),
            scaleFactor: scale,
            showsMenuBar: model.showsMenuBar,
            quality: model.effectiveQuality,
            callbacks: callbacks
        )
    }

    private func handleSurfaceUpdate(_ meta: RemoteSurfaceMetadata) {
        if let quality = model.updateResolutionSupport(meta.supports4K == true) {
            computerSession?.updateQuality(sessionID: sessionID, quality: quality)
        }
        model.windowTitle = meta.title
        model.inputPermitted = meta.inputPermitted
        model.showsMenuBar = meta.showsMenuBar
        model.hasMenuBar = meta.hasMenuBar
        model.applicationState = meta.applicationState
        updateInputState()
        if let wid = meta.windowID { model.activeWindowID = wid }
        if let windows = meta.availableWindows { model.availableWindows = windows }
        if meta.showsMenuBar {
            remoteCornerRadius = 0
        } else if let radius = meta.windowCornerRadius, radius.isFinite,
                  radius > 0 || !meta.isVirtualDisplay {
            remoteCornerRadius = min(40, max(0, CGFloat(radius)))
        } else {
            // 旧版虚拟屏把不透明的桌面背景误报成直角。
            remoteCornerRadius = model.isWindowsHost ? DFRadius.control : DFRadius.window
        }
        defer { updateWindowCorners() }
        if let tint = meta.titlebarTint {
            model.titlebarTint = tint
            if let window { applyTitlebarTint(to: window) }
        }
        window?.title = "\(meta.title) — \(model.peerName)"

        let firstSurface = !hasSyncedInitialSize
        let menuBarToggled = hasSyncedInitialSize && (meta.showsMenuBar != lastSurfaceShowsMenuBar)
        let logicalSize = CGSize(width: meta.logicalWidth, height: meta.logicalHeight)
        lastSurfaceShowsMenuBar = meta.showsMenuBar
        surfaceScale = meta.scaleFactor
        // 自动升档、标题和圆角更新也会重发画面信息，不能打断正在进行的窗口调整。
        guard firstSurface || menuBarToggled || surfaceSize != logicalSize || awaitingResize else { return }
        awaitingResize = false
        hasSyncedInitialSize = true
        surfaceSize = logicalSize

        if firstSurface && (userHasResized || window?.styleMask.contains(.fullScreen) == true) {
            scheduleDebouncedVirtualResize()
        } else if menuBarToggled || !userHasResized {
            syncLocalWindowSize(
                logicalWidth: meta.logicalWidth,
                logicalHeight: meta.logicalHeight,
                preserveTopLeft: !firstSurface
            )
        } else if let window, !window.inLiveResize, !window.styleMask.contains(.fullScreen) {
            // 弹窗展开和收起都会改变画面比例。始终以用户最后选的尺寸为上限，避免每次都缩小一圈。
            syncLocalWindowSize(
                logicalWidth: meta.logicalWidth,
                logicalHeight: meta.logicalHeight,
                preserveTopLeft: true,
                fitInsideCurrentContent: userContentSize ?? window.contentLayoutRect.size
            )
        }
    }

    private func applyWindowFrame(_ frame: NSRect, to window: NSWindow, display: Bool) {
        isSyncingLocalWindowSize = true
        defer { isSyncingLocalWindowSize = false }
        window.setFrame(frame, display: display, animate: false)
    }

    private func syncLocalWindowSize(
        logicalWidth: Double,
        logicalHeight: Double,
        preserveTopLeft: Bool,
        fitInsideCurrentContent: CGSize? = nil
    ) {
        guard let window,
              logicalWidth.isFinite, logicalHeight.isFinite,
              logicalWidth >= 60, logicalHeight >= 48,
              !window.styleMask.contains(.fullScreen) else { return }

        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 60, y: 60, width: 1440, height: 900)
        let chromeW = max(0, window.frame.width - window.contentLayoutRect.width)
        let chromeH = max(0, window.frame.height - window.contentLayoutRect.height)
        let screenMaxW = max(360, visible.width - chromeW - 24)
        let screenMaxH = max(280, visible.height - chromeH - 24)
        let maxContentW = fitInsideCurrentContent.map { min(screenMaxW, max(CGFloat(RemoteVirtualDisplayLayout.appMinLogicalWidth), $0.width)) } ?? screenMaxW
        let maxContentH = fitInsideCurrentContent.map { min(screenMaxH, max(CGFloat(RemoteVirtualDisplayLayout.appMinLogicalHeight), $0.height)) } ?? screenMaxH

        let scale = min(1.0, min(maxContentW / logicalWidth, maxContentH / logicalHeight))
        viewScale = scale
        let targetW = (logicalWidth * scale).rounded() + chromeW
        let targetH = (logicalHeight * scale).rounded() + chromeH

        if abs(window.frame.width - targetW) <= 1 && abs(window.frame.height - targetH) <= 1 {
            return
        }

        let originX: CGFloat
        let originY: CGFloat
        if preserveTopLeft {
            originX = min(max(window.frame.minX, visible.minX + 12), max(visible.minX + 12, visible.maxX - targetW - 12))
            originY = min(max(window.frame.maxY - targetH, visible.minY + 12), max(visible.minY + 12, visible.maxY - targetH - 12))
        } else {
            originX = (visible.midX - targetW / 2).rounded()
            originY = (visible.midY - targetH / 2).rounded()
        }
        applyWindowFrame(NSRect(x: originX, y: originY, width: targetW, height: targetH), to: window, display: true)
    }

    private func presentCrossAppHint(_ hint: RemoteCrossAppHint) {
        model.crossAppHint = hint
        crossAppDismissTask?.cancel()
        crossAppDismissTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self else { return }
            if self.model.crossAppHint == hint {
                self.model.crossAppHint = nil
            }
        }
    }

    private func dismissCrossAppHint() {
        crossAppDismissTask?.cancel()
        crossAppDismissTask = nil
        model.crossAppHint = nil
    }

    private func scheduleDebouncedVirtualResize() {
        guard !closed, hasSyncedInitialSize, !model.isWindowsHost else { return }
        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, !self.closed, let window = self.window, !window.inLiveResize else { return }
            let content = window.contentLayoutRect.size
            let ratio = max(0.25, self.viewScale)
            let size = CGSize(width: content.width / ratio, height: content.height / ratio)
            let scale = self.model.clarity.scaleFactor(backing: Double(window.backingScaleFactor))
            // 窗口已经贴合远端画面时不再请求，避免对端反复重排应用窗口。
            guard abs(size.width - self.surfaceSize.width) > 2
                || abs(size.height - self.surfaceSize.height) > 2
                || abs(scale - self.surfaceScale) > 0.05 else { return }
            self.awaitingResize = true
            self.computerSession?.resizeVirtualDisplay(
                sessionID: self.sessionID,
                width: Int(size.width.rounded()),
                height: Int(size.height.rounded()),
                scaleFactor: scale
            )
        }
    }

    private func updateStreamPauseState() {
        guard !closed, let window else { return }
        let shouldPause = window.isMiniaturized || !window.occlusionState.contains(.visible)
        guard shouldPause != streamPaused else { return }
        streamPaused = shouldPause
        computerSession?.setStreamPaused(sessionID: sessionID, paused: shouldPause)
    }

    // MARK: - NSWindowDelegate

    func windowWillStartLiveResize(_ notification: Notification) {
        userHasResized = true
        awaitingResize = false
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        userContentSize = window?.contentLayoutRect.size
        scheduleDebouncedVirtualResize()
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        userHasResized = true
        return true
    }

    // 拖拽、缩放按钮、快捷键放大、进出全屏都会走到这里：窗口尺寸一变就让远端虚拟屏跟随，
    // 否则窗口和画面比例不一致，窗口里会留黑边。
    // 本机程序化贴合远端画面（isSyncingLocalWindowSize）不回推对端，防止首帧触发反馈缩裁。
    func windowDidResize(_ notification: Notification) {
        updateWindowCorners()
        layoutControls()
        // 安装内容视图、切换标题栏也会触发通知。首帧前只认用户实际拖拽或缩放，
        // 避免把目录尚无窗口信息时的临时尺寸回写到远端。
        guard !isSyncingLocalWindowSize, let window, !window.inLiveResize else { return }
        guard hasSyncedInitialSize || userHasResized else { return }
        userHasResized = true
        if !window.styleMask.contains(.fullScreen) { userContentSize = window.contentLayoutRect.size }
        scheduleDebouncedVirtualResize()
    }

    func windowDidMove(_ notification: Notification) { layoutControls() }

    func windowDidChangeScreen(_ notification: Notification) { layoutControls() }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        updateWindowCorners()
        layoutControls()
        scheduleDebouncedVirtualResize()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        detachControls()
        updateStreamPauseState()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        layoutControls()
        updateStreamPauseState()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateStreamPauseState()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        window?.makeFirstResponder(canvasView)
        updateStreamPauseState()
        if model.canControl { computerSession?.focusWindow(sessionID: sessionID) }
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView.releaseAllLocalState()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        detachControls()
        controlsPanel.close()
        resizeDebounceTask?.cancel()
        hideControlsTask?.cancel()
        crossAppDismissTask?.cancel()
        canvasView.releaseAllLocalState()
        canvasView.resetDisplay()
        dockTile?.stop()
        dockTile = nil
        computerSession?.stopViewerSession(sessionID: sessionID)
        onClose?(sessionID)
    }
}

// MARK: - SwiftUI Overlay & Native Window Drag Handle

private struct RemoteAppWindowOverlayView: View {
    @ObservedObject var model: RemoteAppWindowModel
    let canvas: RemoteVideoCanvasView
    let onReconnect: () -> Void
    let onFallbackDesktop: () -> Void
    let onActivateOrNewWindow: () -> Void
    let onOpenCrossApp: (RemoteCrossAppHint) -> Void
    let onDismissCrossApp: () -> Void
    let onCloseWindow: () -> Void
    let onVisibilityChange: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            RemoteCanvasRepresentable(canvas: canvas)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !model.isStreaming {
                statusOverlay
            } else if model.applicationState == .emptyWindows {
                emptyWindowsOverlay
            }
        }
        .background {
            RoundedRectangle(cornerRadius: model.windowCornerRadius, style: .continuous)
                .fill(model.isStreaming ? Color.black.opacity(0.92) : Color(nsColor: .windowBackgroundColor))
        }
        .clipShape(RoundedRectangle(cornerRadius: model.windowCornerRadius, style: .continuous))
        .overlay {
            if model.seamlessNativeChrome {
                RoundedRectangle(cornerRadius: model.windowCornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.18 : 0.14), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.controlsVisible) { _, _ in onVisibilityChange() }
        .overlay(alignment: .top) {
            if let hint = model.crossAppHint, model.isStreaming {
                crossAppBanner(hint)
                    .padding(.top, model.controlsVisible && !model.controlsOutside
                             ? DFMetrics.controlHeight + DFSpace.m : DFSpace.s)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(DFMotion.snappy, value: model.crossAppHint)
        .overlay(alignment: .bottom) {
            if model.isStreaming && !model.inputPermitted {
                HStack(spacing: DFSpace.xs) {
                    Image(systemName: "hand.raised")
                        .font(DFType.caption)
                    Text("对端未允许输入，当前仅可观看")
                        .font(DFType.caption)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, DFSpace.xs + 2)
                .background(DFPalette.glassFloatingSurface(.dark), in: Capsule())
                .overlay(Capsule().strokeBorder(DFPalette.glassBlockBorder(.dark), lineWidth: DFMetrics.hairline))
                .environment(\.colorScheme, .dark)
                .padding(.bottom, DFSpace.m)
                .allowsHitTesting(false)
            }
        }
    }

    private var statusOverlay: some View {
        VStack(spacing: DFSpace.m) {
            if let icon = model.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 56, height: 56)
            } else {
                Image(systemName: "macwindow")
                    .font(DFType.icon(.display))
                    .foregroundStyle(DFPalette.secondaryText(scheme))
            }

            if model.isConnecting {
                ProgressView()
                    .controlSize(.small)
                Text("正在为 \(model.appName) 准备远程窗口…")
                    .font(DFType.bodyMedium)
                Text("来自 \(model.peerName)")
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
            } else {
                Text(model.failureMessage ?? "远程应用连接已中断")
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
                    .textSelection(.enabled)
                HStack(spacing: DFSpace.s) {
                    if model.failureCode == .virtualDisplayUnavailable {
                        Button("改用物理屏远程桌面", action: onFallbackDesktop)
                            .buttonStyle(.df(.primary, compact: true))
                        Button("重试", action: onReconnect)
                            .buttonStyle(.df(.secondary, compact: true))
                    } else if model.failureCode == .concurrencyLimitReached {
                        Button("重试", action: onReconnect)
                            .buttonStyle(.df(.secondary, compact: true))
                    } else {
                        Button("重新连接", action: onReconnect)
                            .buttonStyle(.df(.primary, compact: true))
                    }
                    Button("关闭窗口", action: onCloseWindow)
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .padding(DFSpace.xl)
    }

    private var emptyWindowsOverlay: some View {
        VStack(spacing: DFSpace.m) {
            if let icon = model.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 48, height: 48)
            } else {
                Image(systemName: "macwindow.badge.plus")
                    .font(DFType.icon(.display))
                    .foregroundStyle(DFPalette.secondaryText(scheme))
            }

            VStack(spacing: DFSpace.xs) {
                Text("「\(model.appName)」已无可见窗口")
                    .font(DFType.bodyMedium)
                Text("应用仍在远端运行，你可以新建窗口或结束本次远程会话以释放虚拟屏。")
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            HStack(spacing: DFSpace.s) {
                Button("新建 / 唤起窗口", action: onActivateOrNewWindow)
                    .buttonStyle(.df(.primary, compact: true))
                    .disabled(model.controlPaused || !model.inputPermitted)
                Button("结束远程会话", action: onCloseWindow)
                    .buttonStyle(.df(.secondary, compact: true))
            }
        }
        .padding(DFSpace.xl)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
        )
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.35 : 0.16), radius: 16, y: 6)
    }

    private func crossAppBanner(_ hint: RemoteCrossAppHint) -> some View {
        HStack(spacing: DFSpace.s) {
            Image(systemName: "arrow.up.forward.app")
                .font(DFType.caption.weight(.semibold))
                .foregroundStyle(DFPalette.systemAccent)
            Text("对端已打开「\(hint.appName)」")
                .font(DFType.caption.weight(.medium))
                .lineLimit(1)
            Button("以远程应用打开") {
                onOpenCrossApp(hint)
            }
            .buttonStyle(.df(.primary, compact: true))
            Button(action: onDismissCrossApp) {
                Image(systemName: "xmark")
                    .font(DFType.tiny.weight(.bold))
                    .foregroundStyle(.primary.opacity(0.78))
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("忽略提示")
        }
        .padding(.leading, DFSpace.m)
        .padding(.trailing, DFSpace.xs + 2)
        .padding(.vertical, DFSpace.xs + 1)
        .background(DFPalette.glassFloatingSurface(.dark), in: Capsule())
        .overlay(Capsule().strokeBorder(DFPalette.glassBlockBorder(.dark), lineWidth: DFMetrics.hairline))
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 3)
        .environment(\.colorScheme, .dark)
    }
}

private struct RemoteAppControlBar: View {
    @ObservedObject var model: RemoteAppWindowModel
    let onToggleMenuBar: () -> Void
    let onToggleControl: () -> Void
    let onShowOptions: () -> Void
    let onCloseWindow: () -> Void
    @Environment(\.colorScheme) private var scheme

    private func capsuleAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DFType.caption.weight(.medium))
                .padding(.horizontal, DFSpace.s)
                .frame(height: 24)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    var body: some View {
        HStack(spacing: DFSpace.xs) {
            RemoteWindowDragHandle(
                icon: model.appIcon,
                title: model.appName,
                subtitle: model.peerName
            )
            .frame(maxWidth: .infinity)
            .frame(height: DFMetrics.compactControlHeight)
            .layoutPriority(-1)

            if model.isStreaming && model.stats.fps > 0 && !model.controlPaused {
                Text("\(model.stats.fps) FPS")
                    .font(DFType.tiny.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary.opacity(0.78))
                    .padding(.horizontal, DFSpace.xs)
            }

            if model.canControl && (model.hasMenuBar || model.showsMenuBar) {
                Button(action: onToggleMenuBar) {
                    HStack(spacing: 4) {
                        Image(systemName: "menubar.rectangle")
                            .font(DFType.caption.weight(.medium))
                        Text(model.showsMenuBar ? "隐藏菜单栏" : "菜单栏")
                            .font(DFType.tiny.weight(.medium))
                    }
                    .foregroundStyle(model.showsMenuBar ? DFPalette.systemAccent : .primary)
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: 24)
                    .background(
                        model.showsMenuBar
                            ? DFPalette.systemAccent.opacity(scheme == .dark ? 0.22 : 0.14)
                            : Color.primary.opacity(0.07),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.showsMenuBar ? "隐藏远程菜单栏" : "显示远程菜单栏")
            }

            if model.isStreaming && model.inputPermitted {
                capsuleAction(model.controlPaused ? "恢复控制" : "暂停控制 ⌃⌥Esc", action: onToggleControl)
            }

            Button(action: onShowOptions) {
                Image(systemName: "ellipsis")
                    .font(DFType.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("远程应用选项")

            if model.controlPaused {
                capsuleAction("关闭窗口 ⌃⌥⌘W", action: onCloseWindow)
            } else if model.seamlessNativeChrome {
                Button(action: onCloseWindow) {
                    Image(systemName: "xmark")
                        .font(DFType.tiny.weight(.bold))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭远程窗口")
            }
        }
        .padding(.leading, DFSpace.s)
        .padding(.trailing, DFSpace.xs + 2)
        .padding(.vertical, 3)
        .background(DFPalette.glassFloatingSurface(.dark), in: Capsule())
        .overlay(Capsule().strokeBorder(DFPalette.glassBlockBorder(.dark), lineWidth: DFMetrics.hairline))
        .environment(\.colorScheme, .dark)
        .onHover { hovering in
            model.capsuleHovered = hovering
            if hovering {
                model.controlsRevealed = true
            }
        }
    }
}

struct RemoteCanvasRepresentable: NSViewRepresentable {
    let canvas: RemoteVideoCanvasView
    func makeNSView(context: Context) -> RemoteVideoCanvasView { canvas }
    func updateNSView(_ nsView: RemoteVideoCanvasView, context: Context) {}
}

/// Native window drag region inside the floating capsule so users can drag the
/// simulated local app window freely without stealing clicks from the remote app's own titlebar.
private struct RemoteWindowDragHandle: NSViewRepresentable {
    let icon: NSImage?
    let title: String
    let subtitle: String

    func makeNSView(context: Context) -> DragHandleView {
        let view = DragHandleView()
        view.configure(icon: icon, title: title, subtitle: subtitle)
        return view
    }

    func updateNSView(_ nsView: DragHandleView, context: Context) {
        nsView.configure(icon: icon, title: title, subtitle: subtitle)
    }

    final class DragHandleView: NSView {
        private let stack = NSStackView()
        private let gripView = NSImageView()
        private let iconView = NSImageView()
        private let titleField = NSTextField(labelWithString: "")
        private let peerField = NSTextField(labelWithString: "")

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            gripView.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: "拖动窗口")
            gripView.contentTintColor = NSColor.white.withAlphaComponent(0.55)
            gripView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)

            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 15),
                iconView.heightAnchor.constraint(equalToConstant: 15),
            ])

            titleField.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            titleField.textColor = .white
            titleField.lineBreakMode = .byTruncatingTail
            titleField.maximumNumberOfLines = 1

            peerField.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
            peerField.textColor = NSColor.white.withAlphaComponent(0.78)
            peerField.lineBreakMode = .byTruncatingTail
            peerField.maximumNumberOfLines = 1

            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 5
            stack.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(gripView)
            stack.addArrangedSubview(iconView)
            stack.addArrangedSubview(titleField)
            stack.addArrangedSubview(peerField)
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                stack.topAnchor.constraint(equalTo: topAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: NSSize {
            let fitting = stack.fittingSize
            return NSSize(width: min(260, fitting.width + 8), height: 26)
        }

        func configure(icon: NSImage?, title: String, subtitle: String) {
            iconView.image = icon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: title)
            titleField.stringValue = title
            peerField.stringValue = "· \(subtitle)"
            invalidateIntrinsicContentSize()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            super.hitTest(point) == nil ? nil : self
        }

        override func mouseDown(with event: NSEvent) {
            guard let parent = window?.parent else { return }
            parent.makeKeyAndOrderFront(nil)
            parent.performDrag(with: event)
        }
    }
}

/// 远程应用虚拟屏的渲染倍率：窗口大小不变，只改远端画面的像素密度。
enum RemoteAppClarity: String, CaseIterable, Identifiable {
    case auto, standard, high

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "自动（跟随本机屏幕）"
        case .standard: "标准 1x · 省带宽"
        case .high: "高清 2x · 更锐利"
        }
    }

    func scaleFactor(backing: Double) -> Double {
        switch self {
        case .auto: backing
        case .standard: 1
        case .high: 2
        }
    }
}
