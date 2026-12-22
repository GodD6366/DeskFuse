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

@MainActor
final class RemoteAppWindowModel: ObservableObject {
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
    @Published var quality: RemoteQualityPreset = .ultra
    @Published var supports4K = false
    @Published var stats = RemoteStreamStats()
    @Published var availableWindows: [RemoteAppWindowInfo] = []
    @Published var activeWindowID: UInt32?
    @Published var showsMenuBar = false
    @Published var hasMenuBar = false
    @Published var applicationState: RemoteApplicationWindowState = .active
    @Published var crossAppHint: RemoteCrossAppHint?
    @Published var controlsRevealed = false
    @Published var capsuleHovered = false {
        didSet { onCapsuleHoverChanged?(capsuleHovered) }
    }
    @Published var menuOpen = false
    @Published var titlebarTint: RemoteTitlebarTint?
    /// 跟随远端窗口真实圆角裁切，避免两层圆角之间露出黑边。
    @Published var windowCornerRadius: CGFloat = DFRadius.card
    @Published var seamlessNativeChrome: Bool {
        didSet {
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

    private var resizeDebounceTask: Task<Void, Never>?
    private var hideControlsTask: Task<Void, Never>?
    private var crossAppDismissTask: Task<Void, Never>?
    private let initialWindowFrame: NSRect
    private var hasPresentedInitialFrame = false
    private var hasSyncedInitialSize = false
    private var isSyncingLocalWindowSize = false
    private var userHasResized = false
    private var lastSurfaceShowsMenuBar = false
    /// 对端最近一次上报的画面逻辑尺寸与缩放，用来判断本机窗口是否已经贴合画面。
    private var surfaceSize = CGSize.zero
    private var surfaceScale: Double = 0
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
        updateStreamPauseState()
    }

    func focus() {
        present()
        if model.canControl { computerSession?.focusWindow(sessionID: sessionID) }
    }

    func reconnect() {
        model.supports4K = false
        if model.quality == .uhd { model.quality = .ultra }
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
            onToggleMenuBar: { [weak self] in
                guard let self else { return }
                let next = !self.model.showsMenuBar
                self.model.showsMenuBar = next
                self.computerSession?.setMenuBarVisible(sessionID: self.sessionID, visible: next)
            },
            onSelectWindow: { [weak self] windowID in
                guard let self else { return }
                self.computerSession?.focusAppWindow(sessionID: self.sessionID, windowID: windowID)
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
            onSelectQuality: { [weak self] quality in
                guard let self else { return }
                self.model.quality = quality
                self.computerSession?.updateQuality(sessionID: self.sessionID, quality: quality)
            },
            onRefreshKeyFrame: { [weak self] in
                guard let self else { return }
                self.computerSession?.requestKeyFrame(sessionID: self.sessionID)
            },
            onToggleControl: { [weak self] in self?.toggleControl() },
            onMinimize: { [weak self] in self?.window?.miniaturize(nil) },
            onCloseWindow: { [weak self] in self?.window?.close() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        hosting.preferredContentSize = initialWindowFrame.size
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingController = hosting
        window.contentViewController = hosting
        window.initialFirstResponder = canvasView
    }

    private func applyChromeStyle() {
        guard let window else { return }
        let seamless = model.seamlessNativeChrome
        if seamless {
            window.styleMask = [.borderless, .closable, .miniaturizable, .resizable]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.appearance = nil
            canvasView.cornerRadius = model.windowCornerRadius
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
            canvasView.cornerRadius = 0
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
            quality: model.quality,
            callbacks: callbacks
        )
    }

    private func handleSurfaceUpdate(_ meta: RemoteSurfaceMetadata) {
        model.supports4K = meta.supports4K == true
        model.windowTitle = meta.title
        model.inputPermitted = meta.inputPermitted
        model.showsMenuBar = meta.showsMenuBar
        model.hasMenuBar = meta.hasMenuBar
        model.applicationState = meta.applicationState
        updateInputState()
        if let wid = meta.windowID { model.activeWindowID = wid }
        if let windows = meta.availableWindows { model.availableWindows = windows }
        if let radius = meta.windowCornerRadius {
            let clamped = CGFloat(min(40, max(0, radius)))
            if model.windowCornerRadius != clamped {
                model.windowCornerRadius = clamped
                if model.seamlessNativeChrome { canvasView.cornerRadius = clamped }
            }
        }
        if let tint = meta.titlebarTint {
            model.titlebarTint = tint
            if let window { applyTitlebarTint(to: window) }
        }
        window?.title = "\(meta.title) — \(model.peerName)"

        let firstSurface = !hasSyncedInitialSize
        let menuBarToggled = hasSyncedInitialSize && (meta.showsMenuBar != lastSurfaceShowsMenuBar)
        lastSurfaceShowsMenuBar = meta.showsMenuBar
        hasSyncedInitialSize = true
        surfaceSize = CGSize(width: meta.logicalWidth, height: meta.logicalHeight)
        surfaceScale = meta.scaleFactor

        if menuBarToggled || !userHasResized {
            syncLocalWindowSize(
                logicalWidth: meta.logicalWidth,
                logicalHeight: meta.logicalHeight,
                preserveTopLeft: menuBarToggled
            )
        } else if firstSurface {
            // 用户在画面接通前就改过窗口尺寸：让远端画面跟随窗口，而不是把窗口拽回去留黑边。
            scheduleDebouncedVirtualResize()
        } else if let window, !window.styleMask.contains(.fullScreen) {
            // 被控端应用可能因自身最小尺寸限制而撑大了虚拟屏：保持本机窗口与远端画面比例贴合，避免黑边与裁切。
            let content = window.contentLayoutRect.size
            if content.width > 1, content.height > 1, meta.logicalWidth > 1, meta.logicalHeight > 1 {
                let localAspect = content.width / content.height
                let remoteAspect = meta.logicalWidth / meta.logicalHeight
                if abs(localAspect - remoteAspect) / max(remoteAspect, 0.01) > 0.02 {
                    syncLocalWindowSize(
                        logicalWidth: meta.logicalWidth,
                        logicalHeight: meta.logicalHeight,
                        preserveTopLeft: true,
                        fitInsideCurrentContent: content
                    )
                }
            }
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
            guard let self, !self.closed, let window = self.window else { return }
            let content = window.contentLayoutRect.size
            let ratio = max(0.25, self.viewScale)
            let size = CGSize(width: content.width / ratio, height: content.height / ratio)
            let scale = self.model.clarity.scaleFactor(backing: Double(window.backingScaleFactor))
            // 窗口已经贴合远端画面时不再请求，避免对端反复重排应用窗口。
            guard abs(size.width - self.surfaceSize.width) > 2
                || abs(size.height - self.surfaceSize.height) > 2
                || abs(scale - self.surfaceScale) > 0.05 else { return }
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
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
    }

    // 拖拽、缩放按钮、快捷键放大、进出全屏都会走到这里：窗口尺寸一变就让远端虚拟屏跟随，
    // 否则窗口和画面比例不一致，窗口里会留黑边。
    // 本机程序化贴合远端画面（isSyncingLocalWindowSize）不回推对端，防止首帧触发反馈缩裁。
    func windowDidResize(_ notification: Notification) {
        guard !isSyncingLocalWindowSize else { return }
        if !hasSyncedInitialSize {
            userHasResized = true
            return
        }
        userHasResized = true
        scheduleDebouncedVirtualResize()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        scheduleDebouncedVirtualResize()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        updateStreamPauseState()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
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
    let onToggleMenuBar: () -> Void
    let onSelectWindow: (UInt32) -> Void
    let onActivateOrNewWindow: () -> Void
    let onOpenCrossApp: (RemoteCrossAppHint) -> Void
    let onDismissCrossApp: () -> Void
    let onSelectQuality: (RemoteQualityPreset) -> Void
    let onRefreshKeyFrame: () -> Void
    let onToggleControl: () -> Void
    let onMinimize: () -> Void
    let onCloseWindow: () -> Void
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
            RoundedRectangle(cornerRadius: model.seamlessNativeChrome ? model.windowCornerRadius : 0, style: .continuous)
                .fill(model.isStreaming ? Color.black.opacity(0.92) : Color(nsColor: .windowBackgroundColor))
        }
        .clipShape(RoundedRectangle(cornerRadius: model.seamlessNativeChrome ? model.windowCornerRadius : 0, style: .continuous))
        .overlay {
            if model.seamlessNativeChrome {
                RoundedRectangle(cornerRadius: model.windowCornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.18 : 0.14), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: DFSpace.xs) {
                floatingCapsule
                    .padding(.top, DFSpace.s)
                    .opacity(model.controlsVisible ? 1 : 0)
                    .animation(DFMotion.snappy, value: model.controlsVisible)
                    .allowsHitTesting(model.controlsVisible)

                if let hint = model.crossAppHint, model.isStreaming {
                    crossAppBanner(hint)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(DFMotion.snappy, value: model.crossAppHint)
        }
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

    private var floatingCapsule: some View {
        HStack(spacing: DFSpace.xs) {
            RemoteWindowDragHandle(
                icon: model.appIcon,
                title: model.appName,
                subtitle: model.peerName
            )
            .frame(height: 26)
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

            Menu {
                if model.canControl && (model.hasMenuBar || model.showsMenuBar) {
                    Button {
                        onToggleMenuBar()
                    } label: {
                        if model.showsMenuBar {
                            Label("显示远程系统菜单栏", systemImage: "checkmark")
                        } else {
                            Text("显示远程系统菜单栏")
                        }
                    }
                    Divider()
                }

                if model.canControl && model.availableWindows.count > 1 {
                    Section("置前应用窗口") {
                        ForEach(model.availableWindows) { win in
                            Button {
                                onSelectWindow(win.windowID)
                            } label: {
                                if win.windowID == model.activeWindowID {
                                    Label(win.title, systemImage: "checkmark")
                                } else {
                                    Text(win.title)
                                }
                            }
                        }
                    }
                }

                Section("分辨率") {
                    ForEach(RemoteQualityPreset.allCases) { preset in
                        Button {
                            onSelectQuality(preset)
                        } label: {
                            if preset == model.quality {
                                Label(preset.title, systemImage: "checkmark")
                            } else {
                                Text(preset.title)
                            }
                        }
                        .disabled(preset == .uhd && !model.supports4K)
                    }
                    Button("刷新画面（重新同步关键帧）", action: onRefreshKeyFrame)
                }

                if !model.isWindowsHost {
                    Section("清晰度") {
                        ForEach(RemoteAppClarity.allCases) { option in
                            Button {
                                model.clarity = option
                            } label: {
                                if option == model.clarity {
                                    Label(option.title, systemImage: "checkmark")
                                } else {
                                    Text(option.title)
                                }
                            }
                        }
                    }
                }

                Section("窗口外观") {
                    Button {
                        model.seamlessNativeChrome = true
                    } label: {
                        if model.seamlessNativeChrome {
                            Label("无缝本机应用样式", systemImage: "checkmark")
                        } else {
                            Text("无缝本机应用样式")
                        }
                    }
                    Button {
                        model.seamlessNativeChrome = false
                    } label: {
                        if !model.seamlessNativeChrome {
                            Label("融合标准标题栏", systemImage: "checkmark")
                        } else {
                            Text("融合标准标题栏")
                        }
                    }
                }

                Divider()
                Button("重新连接", action: onReconnect)
                Button("最小化本机窗口（⌃⌥⌘M）", action: onMinimize)
                Button("关闭远程窗口（⌃⌥⌘W）", action: onCloseWindow)
            } label: {
                Image(systemName: "ellipsis")
                    .font(DFType.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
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
        // 胶囊压在远端应用标题栏上，底色可能是深也可能是浅：固定用深色玻璃配白字，任何底上都能看清。
        .background(DFPalette.glassFloatingSurface(.dark), in: Capsule())
        .overlay(Capsule().strokeBorder(DFPalette.glassBlockBorder(.dark), lineWidth: DFMetrics.hairline))
        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 3)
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

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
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
