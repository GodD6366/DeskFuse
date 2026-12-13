import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Dedicated window subclass for fullscreenable Remote Desktop sessions.
/// Prevents Escape from accidentally exiting macOS fullscreen so Escape reaches the remote Mac.
@MainActor
final class RemoteDesktopNSWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        // Intentionally ignore Escape at window level; Escape is forwarded to the remote desktop.
    }
}

@MainActor
final class RemoteDesktopWindowModel: ObservableObject {
    @Published var peerName: String
    @Published var displayName: String
    @Published var activeDisplayID: UInt32
    @Published var isVirtualDisplay: Bool
    let isWindowsHost: Bool
    @Published var availableDisplays: [RemoteDisplayInfo]
    @Published var isStreaming = false
    @Published var isConnecting = true
    @Published var failureMessage: String?
    @Published var inputPermitted = true {
        didSet {
            if oldValue != inputPermitted { onControlEnabledChanged?(canControl) }
        }
    }
    var canControl: Bool { inputPermitted && controlEnabled }
    @Published var controlEnabled = true {
        didSet { onControlEnabledChanged?(canControl) }
    }
    @Published private var windowedScale: RemoteScaleMode = .fit
    @Published private var fullScreenScale: RemoteScaleMode = .fill
    var scaleMode: RemoteScaleMode {
        get { isFullScreen ? fullScreenScale : windowedScale }
        set {
            if isFullScreen { fullScreenScale = newValue } else { windowedScale = newValue }
            onScaleModeChanged?(newValue)
        }
    }
    @Published var dynamicResolutionEnabled: Bool {
        didSet {
            guard oldValue != dynamicResolutionEnabled else { return }
            if !isVirtualDisplay {
                UserDefaults.standard.set(dynamicResolutionEnabled, forKey: Self.dynamicResolutionDefaultsKey)
            }
            onDynamicResolutionChanged?(dynamicResolutionEnabled)
        }
    }
    /// 关闭动态分辨率时固定使用的逻辑分辨率；nil 表示远端原始分辨率。
    @Published var fixedResolution: RemoteResolutionPreset? {
        didSet {
            guard !isVirtualDisplay else { return }
            UserDefaults.standard.set(fixedResolution?.rawValue, forKey: Self.fixedResolutionDefaultsKey)
        }
    }
    @Published var resolutionHiDPI: Bool {
        didSet { UserDefaults.standard.set(resolutionHiDPI, forKey: Self.resolutionHiDPIDefaultsKey) }
    }
    @Published var quality: RemoteQualityPreset = .ultra
    @Published var supports4K = false
    @Published var stats = RemoteStreamStats()
    @Published var rttMilliseconds: UInt64?
    @Published var isFullScreen = false {
        didSet { onScaleModeChanged?(scaleMode) }
    }
    @Published var toolbarPinned = false
    @Published var toolbarExpanded = true
    @Published var toolbarHovered = false {
        didSet { onToolbarHoverChanged?(toolbarHovered) }
    }
    @Published var showStatsPopover = false

    var onControlEnabledChanged: ((Bool) -> Void)?
    var onScaleModeChanged: ((RemoteScaleMode) -> Void)?
    var onDynamicResolutionChanged: ((Bool) -> Void)?
    var onToolbarHoverChanged: ((Bool) -> Void)?
    private static let dynamicResolutionDefaultsKey = "df.native.remoteDesktop.dynamicResolution"
    private static let fixedResolutionDefaultsKey = "df.native.remoteDesktop.fixedResolution"
    private static let resolutionHiDPIDefaultsKey = "df.native.remoteDesktop.resolutionHiDPI"

    var menuOpen = false

    init(
        peerName: String,
        display: RemoteDisplayInfo,
        allDisplays: [RemoteDisplayInfo],
        isVirtual: Bool = false,
        isWindowsHost: Bool = false
    ) {
        self.peerName = peerName
        self.displayName = display.name
        self.activeDisplayID = display.displayID
        self.isVirtualDisplay = isVirtual || display.isVirtual
        self.isWindowsHost = isWindowsHost
        self.availableDisplays = allDisplays.isEmpty ? [display] : allDisplays
        let defaults = UserDefaults.standard
        if isWindowsHost {
            self.fixedResolution = nil
            self.resolutionHiDPI = true
            self.dynamicResolutionEnabled = false
        } else {
            self.fixedResolution = (isVirtual || display.isVirtual) ? nil
                : defaults.string(forKey: Self.fixedResolutionDefaultsKey).flatMap(RemoteResolutionPreset.init(rawValue:))
            self.resolutionHiDPI = defaults.object(forKey: Self.resolutionHiDPIDefaultsKey) == nil
                ? true : defaults.bool(forKey: Self.resolutionHiDPIDefaultsKey)
            if isVirtual || display.isVirtual {
                self.dynamicResolutionEnabled = true
            } else if UserDefaults.standard.object(forKey: Self.dynamicResolutionDefaultsKey) != nil {
                self.dynamicResolutionEnabled = UserDefaults.standard.bool(forKey: Self.dynamicResolutionDefaultsKey)
            } else {
                self.dynamicResolutionEnabled = false
            }
        }
    }
}

/// Standalone full-screenable Remote Desktop window inspired by UU Remote & CrossDesk.
/// Features a collapsible/pinnable top floating control pill with display switching,
/// Fit/1:1 scaling, quality presets, system shortcut sender, live FPS/bitrate/RTT stats,
/// native fullscreen toggle, and full mouse/keyboard/IME control.
@MainActor
final class RemoteDesktopWindowController: NSWindowController, NSWindowDelegate {
    let sessionID = UUID()
    let peerID: DeviceID
    private(set) var activeDisplayID: UInt32
    private(set) var isVirtualSession: Bool

    private weak var computerSession: RemoteComputerSession?
    private let model: RemoteDesktopWindowModel
    private let canvasView = RemoteVideoCanvasView(mode: .desktop)
    private var hostingController: NSHostingController<RemoteDesktopOverlayView>?
    private var autoCollapseTask: Task<Void, Never>?
    private var resizeDebounceTask: Task<Void, Never>?
    private var rttTask: Task<Void, Never>?
    private let initialWindowFrame: NSRect
    private var hasPresentedInitialFrame = false
    private var hasSyncedInitialSurface = false
    private var isSyncingWindowFrame = false
    private var userHasResized = false
    private var pendingAspectSnap = true
    private var streamPaused = false
    private var closed = false

    var onClose: ((UUID) -> Void)?

    convenience init(
        virtualFor session: RemoteComputerSession,
        allDisplays: [RemoteDisplayInfo],
        startInFullScreen: Bool = false
    ) {
        let placeholder = RemoteDisplayInfo(
            displayID: 0,
            name: "DeskFuse 虚拟桌面",
            width: Int(RemoteVirtualDisplayLayout.defaultDesktopLogicalSize.width),
            height: Int(RemoteVirtualDisplayLayout.defaultDesktopLogicalSize.height),
            pixelWidth: Int(RemoteVirtualDisplayLayout.defaultDesktopLogicalSize.width * 2),
            pixelHeight: Int(RemoteVirtualDisplayLayout.defaultDesktopLogicalSize.height * 2),
            scaleFactor: 2.0,
            refreshHz: 60.0,
            isMain: false,
            isVirtual: true,
            originX: 0,
            originY: 0
        )
        self.init(
            display: placeholder,
            allDisplays: allDisplays,
            session: session,
            isVirtual: true,
            startInFullScreen: startInFullScreen
        )
    }

    init(
        display: RemoteDisplayInfo,
        allDisplays: [RemoteDisplayInfo],
        session: RemoteComputerSession,
        isVirtual: Bool = false,
        startInFullScreen: Bool = false
    ) {
        self.peerID = session.peerID
        self.activeDisplayID = display.displayID
        self.isVirtualSession = isVirtual
        self.computerSession = session
        self.model = RemoteDesktopWindowModel(
            peerName: session.peerName,
            display: display,
            allDisplays: allDisplays,
            isVirtual: isVirtual,
            isWindowsHost: session.isWindowsHost
        )

        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = screen?.visibleFrame ?? NSRect(x: 60, y: 60, width: 1440, height: 860)
        let initialFrame = RemoteWindowSizing.desktopInitialWindowFrame(
            remoteLogicalSize: CGSize(width: Double(max(1, display.width)), height: Double(max(1, display.height))),
            clientScreenFrame: screenFrame,
            clientVisibleFrame: visible,
            isVirtual: isVirtual
        )
        self.initialWindowFrame = initialFrame

        // Keep a clean dark native titlebar above the remote screen in windowed mode
        // (no .fullSizeContentView) so clicking the remote Mac's top menu bar is never
        // intercepted by the local window's transparent titlebar. In fullscreen mode,
        // macOS hides the titlebar automatically for true edge-to-edge control.
        let window = RemoteDesktopNSWindow(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(session.peerName) — \(display.name)"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.minSize = NSSize(width: 640, height: 400)
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.hasShadow = true

        super.init(window: window)
        window.delegate = self

        setupContentHierarchy(in: window)
        // Re-apply initialFrame AFTER assigning contentViewController because AppKit
        // shrinks NSWindow to NSHostingController's fitting/min size on assignment.
        applyWindowFrame(initialFrame, to: window, display: false)
        configureCallbacks()
        startStreaming()
        startRTTPolling()

        if startInFullScreen {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, !self.closed, self.window?.styleMask.contains(.fullScreen) == false else { return }
                self.window?.toggleFullScreen(nil)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Programmatic window controller")
    }

    var displayTitle: String { "\(model.peerName) — \(model.displayName)" }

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
    }

    func reconnect() {
        model.supports4K = false
        if model.quality == .uhd { model.quality = .ultra }
        model.failureMessage = nil
        model.isConnecting = true
        model.isStreaming = false
        canvasView.resetDisplay()
        startStreaming()
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    // MARK: - Setup

    private func setupContentHierarchy(in window: NSWindow) {
        let rootView = RemoteDesktopOverlayView(
            model: model,
            canvas: canvasView,
            onSwitchDisplay: { [weak self] displayID in
                guard let self else { return }
                self.activeDisplayID = displayID
                self.model.activeDisplayID = displayID
                self.pendingAspectSnap = true
                if let info = self.model.availableDisplays.first(where: { $0.displayID == displayID }) {
                    self.model.displayName = info.name
                    self.window?.title = "\(self.model.peerName) — \(info.name)"
                }
                self.computerSession?.switchDisplay(sessionID: self.sessionID, displayID: displayID)
            },
            onSelectQuality: { [weak self] preset in
                guard let self else { return }
                self.model.quality = preset
                self.computerSession?.updateQuality(sessionID: self.sessionID, quality: preset)
            },
            onSelectResolution: { [weak self] preset, dynamic in
                self?.selectResolution(preset, dynamic: dynamic)
            },
            onToggleHiDPI: { [weak self] enabled in
                self?.setResolutionHiDPI(enabled)
            },
            onRefreshKeyFrame: { [weak self] in
                guard let self else { return }
                self.computerSession?.requestKeyFrame(sessionID: self.sessionID)
            },
            onSendShortcut: { [weak self] shortcut in
                guard let self else { return }
                self.computerSession?.sendSystemShortcut(sessionID: self.sessionID, shortcut: shortcut)
            },
            onToggleFullScreen: { [weak self] in
                self?.toggleFullScreen()
            },
            onReconnect: { [weak self] in
                self?.reconnect()
            },
            onDisconnect: { [weak self] in
                self?.window?.close()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        // Set the initial frame on NSWindow only. AppKit can use a nonzero
        // preferredContentSize as the full-screen limit after the first layout.
        hosting.sizingOptions = []
        self.hostingController = hosting
        window.contentViewController = hosting
        window.initialFirstResponder = canvasView
    }

    private func configureCallbacks() {
        model.onControlEnabledChanged = { [weak self] enabled in
            guard let self else { return }
            self.canvasView.isInputEnabled = enabled
            if !enabled {
                self.canvasView.releaseAllLocalState()
                self.canvasView.updateRemoteCursor(.arrow)
            }
        }
        model.onScaleModeChanged = { [weak self] mode in
            self?.canvasView.scaleMode = mode
        }
        model.onDynamicResolutionChanged = { [weak self] enabled in
            self?.handleDynamicResolutionToggled(enabled)
        }
        model.onToolbarHoverChanged = { [weak self] hovered in
            self?.updateToolbarHover(nearTop: hovered)
        }

        canvasView.bindSession(computerSession, sessionID: sessionID, owner: self)
        canvasView.onLocalShortcut = { [weak self] shortcut in
            guard let self else { return false }
            switch shortcut {
            case .releaseControl:
                self.canvasView.releaseAllLocalState()
                self.window?.makeFirstResponder(nil)
                return true
            case .toggleFullScreenOrZoom:
                self.toggleFullScreen()
                return true
            case .minimizeWindow:
                self.window?.miniaturize(nil)
                return true
            case .closeWindow:
                self.window?.close()
                return true
            }
        }
        canvasView.onPointerHover = { [weak self] localPoint, viewSize in
            guard let self else { return }
            let nearTopCenter = localPoint.x >= 0
                && (viewSize.height - localPoint.y) <= 42
                && abs(localPoint.x - viewSize.width / 2) <= max(240, viewSize.width * 0.32)
            self.updateToolbarHover(nearTop: nearTopCenter)
        }
        canvasView.onStatsUpdate = { [weak self] stats in
            self?.model.stats = stats
        }
    }

    private func updateToolbarHover(nearTop: Bool) {
        if nearTop || model.toolbarHovered {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            if !model.toolbarExpanded {
                model.toolbarExpanded = true
            }
        } else if !model.toolbarPinned && !model.toolbarHovered && !model.showStatsPopover && !model.menuOpen && model.isStreaming && model.toolbarExpanded {
            scheduleToolbarCollapse(delayMilliseconds: 650)
        }
    }

    private func scheduleToolbarCollapse(delayMilliseconds: Int) {
        autoCollapseTask?.cancel()
        autoCollapseTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return }
            guard let self, !self.model.toolbarPinned, !self.model.toolbarHovered, !self.model.showStatsPopover, !self.model.menuOpen, self.model.isStreaming else { return }
            self.model.toolbarExpanded = false
        }
    }

    private func startStreaming() {
        guard let computerSession else {
            model.isConnecting = false
            model.failureMessage = "设备连接已断开。"
            return
        }
        let callbacks = RemoteViewerCallbacks(
            onSurface: { [weak self] meta in
                guard let self else { return }
                self.model.supports4K = meta.supports4K == true
                self.model.displayName = meta.title
                self.model.inputPermitted = meta.inputPermitted
                self.model.isVirtualDisplay = meta.isVirtualDisplay
                self.isVirtualSession = meta.isVirtualDisplay
                if let did = meta.displayID {
                    self.activeDisplayID = did
                    self.model.activeDisplayID = did
                }
                if let displays = meta.availableDisplays, !displays.isEmpty {
                    self.model.availableDisplays = displays
                }
                self.window?.title = "\(self.model.peerName) — \(meta.title)"

                let firstSurface = !self.hasSyncedInitialSurface
                self.hasSyncedInitialSurface = true
                if self.pendingAspectSnap || !self.userHasResized {
                    self.pendingAspectSnap = false
                    self.syncWindowAspectToRemoteSurface(
                        logicalWidth: meta.logicalWidth,
                        logicalHeight: meta.logicalHeight
                    )
                }
                if firstSurface, !self.isVirtualSession, self.model.dynamicResolutionEnabled {
                    self.scheduleDebouncedDynamicResolution(delayMilliseconds: 120)
                } else if firstSurface, self.model.fixedResolution != nil {
                    self.applyFixedResolution()
                }
            },
            onVideoFrame: { [weak self] frame in
                guard let self else { return }
                if !self.model.isStreaming {
                    self.model.isStreaming = true
                    self.model.isConnecting = false
                    self.model.failureMessage = nil
                    if !self.model.toolbarPinned {
                        self.scheduleToolbarCollapse(delayMilliseconds: 2200)
                    }
                }
                self.canvasView.enqueue(frame)
            },
            onCursor: { [weak self] cursor in
                guard let self, self.model.canControl else { return }
                self.canvasView.updateRemoteCursor(cursor)
            },
            onCrossAppActivated: { _ in },
            onFailure: { [weak self] message, _ in
                guard let self else { return }
                self.model.isConnecting = false
                self.model.isStreaming = false
                self.model.toolbarExpanded = true
                self.model.failureMessage = message
            },
            onStopped: { [weak self] in
                guard let self else { return }
                self.model.isConnecting = false
                self.model.isStreaming = false
                self.model.toolbarExpanded = true
                self.model.failureMessage = "远程桌面会话已结束。"
            }
        )
        if isVirtualSession {
            let contentSize = window?.contentLayoutRect.size ?? RemoteVirtualDisplayLayout.defaultDesktopLogicalSize
            let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            computerSession.startVirtualDesktopSession(
                sessionID: sessionID,
                width: Int(contentSize.width.rounded()),
                height: Int(contentSize.height.rounded()),
                scaleFactor: scale,
                quality: model.quality,
                callbacks: callbacks
            )
        } else {
            computerSession.startDesktopSession(
                sessionID: sessionID,
                displayID: activeDisplayID,
                quality: model.quality,
                callbacks: callbacks
            )
        }
    }

    private func startRTTPolling() {
        rttTask?.cancel()
        rttTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.model.rttMilliseconds = self.computerSession?.roundTripMilliseconds
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func applyWindowFrame(_ frame: NSRect, to window: NSWindow, display: Bool) {
        isSyncingWindowFrame = true
        defer { isSyncingWindowFrame = false }
        window.setFrame(frame, display: display, animate: false)
    }

    /// Snaps the windowed remote desktop frame to match the remote display's aspect ratio
    /// (accounting for the real native titlebar height) so no black pillarbox/letterbox bars remain.
    private func syncWindowAspectToRemoteSurface(logicalWidth: Double, logicalHeight: Double) {
        guard let window,
              !window.styleMask.contains(.fullScreen),
              logicalWidth.isFinite, logicalHeight.isFinite,
              logicalWidth >= 60, logicalHeight >= 48 else { return }

        let screen = window.screen ?? NSScreen.main
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = screen?.visibleFrame ?? NSRect(x: 60, y: 60, width: 1440, height: 860)
        let titlebarH = max(0, window.frame.height - window.contentLayoutRect.height)
        let targetFrame = RemoteWindowSizing.desktopInitialWindowFrame(
            remoteLogicalSize: CGSize(width: logicalWidth, height: logicalHeight),
            clientScreenFrame: screenFrame,
            clientVisibleFrame: visible,
            isVirtual: isVirtualSession,
            titlebarHeight: titlebarH
        )
        if abs(window.frame.width - targetFrame.width) <= 2 && abs(window.frame.height - targetFrame.height) <= 2 {
            return
        }
        applyWindowFrame(targetFrame, to: window, display: true)
    }

    private func handleDynamicResolutionToggled(_ enabled: Bool) {
        guard !closed else { return }
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        if enabled {
            pendingAspectSnap = true
            scheduleDebouncedDynamicResolution(delayMilliseconds: 60)
        } else {
            applyFixedResolution()
        }
    }

    /// 手动档位：固定逻辑分辨率；未选档位时恢复远端原始分辨率（虚拟桌面没有原始分辨率，保持当前）。
    private func applyFixedResolution() {
        guard !closed, !model.dynamicResolutionEnabled else { return }
        if let preset = model.fixedResolution {
            pendingAspectSnap = true
            computerSession?.resizeVirtualDisplay(
                sessionID: sessionID,
                width: preset.width,
                height: preset.height,
                scaleFactor: model.resolutionHiDPI ? 2 : 1
            )
        } else if !isVirtualSession {
            pendingAspectSnap = true
            computerSession?.resizeVirtualDisplay(sessionID: sessionID, width: 0, height: 0, scaleFactor: 0)
        }
    }

    func selectResolution(_ preset: RemoteResolutionPreset?, dynamic: Bool) {
        model.fixedResolution = preset
        if model.dynamicResolutionEnabled != dynamic {
            model.dynamicResolutionEnabled = dynamic
        } else if !dynamic {
            applyFixedResolution()
        }
    }

    func setResolutionHiDPI(_ enabled: Bool) {
        guard model.resolutionHiDPI != enabled else { return }
        model.resolutionHiDPI = enabled
        if model.fixedResolution != nil { applyFixedResolution() }
    }

    private func scheduleDebouncedDynamicResolution(delayMilliseconds: Int = 240) {
        guard !closed, model.dynamicResolutionEnabled, (isVirtualSession || hasSyncedInitialSurface) else { return }
        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return }
            guard let self, !self.closed, self.model.dynamicResolutionEnabled, let window = self.window else { return }
            let targetSize: CGSize
            if window.styleMask.contains(.fullScreen), let screen = window.screen {
                targetSize = screen.frame.size
            } else {
                targetSize = window.contentLayoutRect.size
            }
            guard targetSize.width >= 320, targetSize.height >= 240 else { return }
            let scale = Double(window.backingScaleFactor)
            self.computerSession?.resizeVirtualDisplay(
                sessionID: self.sessionID,
                width: Int(targetSize.width.rounded()),
                height: Int(targetSize.height.rounded()),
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

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isSyncingWindowFrame else { return }
        scheduleDebouncedDynamicResolution()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard !isSyncingWindowFrame else { return }
        scheduleDebouncedDynamicResolution()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        model.isFullScreen = true
        window?.makeFirstResponder(canvasView)
        scheduleDebouncedDynamicResolution()
        if !model.toolbarPinned {
            scheduleToolbarCollapse(delayMilliseconds: 1500)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        model.isFullScreen = false
        window?.makeFirstResponder(canvasView)
        scheduleDebouncedDynamicResolution()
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
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView.releaseAllLocalState()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        autoCollapseTask?.cancel()
        resizeDebounceTask?.cancel()
        rttTask?.cancel()
        canvasView.releaseAllLocalState()
        canvasView.resetDisplay()
        computerSession?.stopViewerSession(sessionID: sessionID)
        onClose?(sessionID)
    }
}

// MARK: - UU Remote / CrossDesk Style Floating Top Bar Overlay

struct RemoteDesktopOverlayView: View {
    @ObservedObject var model: RemoteDesktopWindowModel
    let canvas: RemoteVideoCanvasView
    let onSwitchDisplay: (UInt32) -> Void
    let onSelectQuality: (RemoteQualityPreset) -> Void
    let onSelectResolution: (RemoteResolutionPreset?, Bool) -> Void
    let onToggleHiDPI: (Bool) -> Void
    let onRefreshKeyFrame: () -> Void
    let onSendShortcut: (RemoteSystemShortcut) -> Void
    let onToggleFullScreen: () -> Void
    let onReconnect: () -> Void
    let onDisconnect: () -> Void

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            RemoteCanvasRepresentable(canvas: canvas)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()

            if !model.isStreaming {
                statusOverlay
            }
        }
        .overlay(alignment: .top) {
            topControlOverlay
                .padding(.top, model.isFullScreen ? DFSpace.s : DFSpace.xs + 2)
        }
        .overlay(alignment: .bottom) {
            if model.isStreaming && !model.inputPermitted {
                HStack(spacing: DFSpace.xs) {
                    Image(systemName: "hand.raised")
                        .font(DFType.caption)
                    Text(model.isWindowsHost ? "被控 Windows 当前仅可观看" : "被控 Mac 未授予辅助功能权限，当前仅可观看")
                        .font(DFType.caption)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, DFSpace.xs + 2)
                .background(Color.black.opacity(0.72), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: DFMetrics.hairline))
                .padding(.bottom, DFSpace.m)
                .allowsHitTesting(false)
            }
        }
    }

    private var statusOverlay: some View {
        VStack(spacing: DFSpace.m) {
            Image(systemName: "display")
                .font(DFType.icon(.display))
                .foregroundStyle(Color.white.opacity(0.7))
            if model.isConnecting {
                ProgressView()
                    .controlSize(.small)
                    .colorScheme(.dark)
                Text("正在连接 \(model.peerName) 的桌面…")
                    .font(DFType.bodyMedium)
                    .foregroundStyle(.white)
            } else {
                Text(model.failureMessage ?? "远程桌面连接已中断")
                    .font(DFType.detail)
                    .foregroundStyle(Color.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .textSelection(.enabled)
                HStack(spacing: DFSpace.s) {
                    Button("重新连接", action: onReconnect)
                        .buttonStyle(.df(.primary, compact: true))
                    Button("关闭窗口", action: onDisconnect)
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .padding(DFSpace.xl)
    }

    @ViewBuilder
    private var topControlOverlay: some View {
        if model.toolbarExpanded || model.toolbarPinned || !model.isStreaming {
            expandedToolbar
                .transition(.move(edge: .top).combined(with: .opacity))
        } else {
            collapsedPullTab
                .transition(.opacity)
        }
    }

    private var collapsedPullTab: some View {
        Button {
            withAnimation(DFMotion.snappy) { model.toolbarExpanded = true }
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                Circle()
                    .fill(DFPalette.success)
                    .frame(width: 6, height: 6)
                Text(model.peerName)
                    .font(DFType.tiny.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.65))
            }
            .padding(.horizontal, DFSpace.m)
            .frame(height: 22)
            .background(Color.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: DFMetrics.hairline))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                withAnimation(DFMotion.snappy) { model.toolbarExpanded = true }
            }
        }
        .accessibilityLabel("展开远程桌面控制栏")
    }

    private var expandedToolbar: some View {
        HStack(spacing: DFSpace.xs + 2) {
            // Connection indicator & stats button
            Button {
                model.showStatsPopover.toggle()
            } label: {
                HStack(spacing: DFSpace.xs + 1) {
                    Circle()
                        .fill(model.isStreaming ? DFPalette.success : DFPalette.warning)
                        .frame(width: 7, height: 7)
                    Text(model.peerName)
                        .font(DFType.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if model.isStreaming {
                        Text(compactMetricsText)
                            .font(DFType.tiny)
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.72))
                    }
                }
                .padding(.horizontal, DFSpace.s)
                .frame(height: 28)
                .background(Color.white.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $model.showStatsPopover, arrowEdge: .bottom) {
                statsDetailPopover
            }

            toolbarDivider

            Button(action: showControlMenu) {
                toolbarChipLabel(icon: "line.3.horizontal", text: "菜单")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("远控菜单")

            // Control vs View-Only toggle
            Button {
                model.controlEnabled.toggle()
            } label: {
                toolbarChipLabel(
                    icon: model.canControl ? "cursorarrow.click" : "eye",
                    text: model.canControl ? "控制中" : "仅查看",
                    highlighted: !model.canControl
                )
            }
            .buttonStyle(.plain)
            .disabled(!model.inputPermitted)

            toolbarDivider

            // Pin toolbar toggle
            Button {
                model.toolbarPinned.toggle()
            } label: {
                Image(systemName: model.toolbarPinned ? "pin.fill" : "pin")
                    .font(DFType.caption.weight(.medium))
                    .foregroundStyle(model.toolbarPinned ? DFPalette.systemAccent : Color.white.opacity(0.84))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(model.toolbarPinned ? 0.16 : 0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.toolbarPinned ? "取消固定控制栏" : "固定控制栏")

            // Fullscreen toggle
            Button(action: onToggleFullScreen) {
                Image(systemName: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(DFType.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.10), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isFullScreen ? "退出全屏" : "全屏显示")

            // Disconnect button
            Button(action: onDisconnect) {
                Image(systemName: "xmark")
                    .font(DFType.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(DFPalette.danger, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出远控")
        }
        .padding(.horizontal, DFSpace.s)
        .padding(.vertical, DFSpace.xs + 1)
        .background(Color.black.opacity(0.76), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: DFMetrics.hairline))
        .shadow(color: Color.black.opacity(0.42), radius: 14, y: 4)
        .onHover { hovering in
            model.toolbarHovered = hovering
            if hovering {
                model.toolbarExpanded = true
            }
        }
    }

    private var compactMetricsText: String {
        var parts: [String] = []
        if model.stats.fps > 0 { parts.append("\(model.stats.fps) FPS") }
        if let rtt = model.rttMilliseconds { parts.append("\(rtt) ms") }
        return parts.joined(separator: " · ")
    }

    private var statsDetailPopover: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            Text("远程桌面连接信息")
                .font(DFType.section)
            statRow("远端设备", model.peerName)
            statRow("当前显示器", model.displayName)
            statRow("编码格式", model.stats.codecLabel)
            statRow("实时帧率", model.stats.fps > 0 ? "\(model.stats.fps) FPS" : "—")
            statRow("实时码率", model.stats.bitrateMbps > 0 ? String(format: "%.1f Mbps", model.stats.bitrateMbps) : "—")
            statRow("画面分辨率", model.stats.pixelWidth > 0 ? "\(model.stats.pixelWidth) × \(model.stats.pixelHeight)" : "—")
            if !model.isWindowsHost {
                statRow("动态分辨率", model.dynamicResolutionEnabled ? "已开启（随窗口/屏幕匹配）" : "已关闭")
            }
            statRow("网络延迟", model.rttMilliseconds.map { "\($0) ms" } ?? "—")
            Divider()
            Text("快捷键：⌃⌥⌘F 切换全屏 · ⌃⌥Esc 释放焦点 · ⌥+滚轮移动超出窗口的画面")
                .font(DFType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DFSpace.m)
        .frame(width: 270)
    }

    private func shortcutTitle(for shortcut: RemoteSystemShortcut) -> String {
        guard model.isWindowsHost else { return shortcut.title }
        switch shortcut {
        case .spotlight: return "开始 / 搜索（Win）"
        case .appSwitcher: return "切换窗口（Alt + Tab）"
        case .missionControl: return "任务视图（Win + Tab）"
        case .hideApp: return "显示桌面（Win + D）"
        case .forceQuit: return "任务管理器（Ctrl + Shift + Esc）"
        case .lockScreen: return "锁定屏幕（Win + L）"
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(DFType.detail)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(DFType.detail.weight(.medium))
                .monospacedDigit()
        }
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 14)
    }

    private func showControlMenu() {
        guard !model.menuOpen, let window = canvas.window else { return }
        model.menuOpen = true
        defer {
            model.menuOpen = false
            model.onToolbarHoverChanged?(model.toolbarHovered)
        }
        // Keep the toolbar visible for the whole native menu tracking loop.
        let pointer = canvas.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let x = canvas.bounds.contains(pointer) ? pointer.x : canvas.bounds.midX
        makeControlMenu().popUp(positioning: nil, at: NSPoint(x: x, y: canvas.bounds.maxY - 48), in: canvas)
    }

    func makeControlMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let displays = model.availableDisplays
        let active = displays.firstIndex { $0.displayID == model.activeDisplayID }
        let name = active.map { "显示器 \($0 + 1)（\(displays[$0].name)）" } ?? model.displayName
        let screens = menu.desktopSubmenu(name, icon: "display")
        for (index, display) in displays.enumerated() {
            screens.desktopAction("显示器 \(index + 1)（\(display.name)）", checked: index == active) {
                if display.displayID != model.activeDisplayID { onSwitchDisplay(display.displayID) }
            }
        }
        menu.desktopAction("切换下一个屏幕", icon: "rectangle.on.rectangle", enabled: displays.count > 1) {
            guard displays.count > 1 else { return }
            onSwitchDisplay(displays[((active ?? -1) + 1) % displays.count].displayID)
        }
        menu.addItem(.separator())
        let stream = menu.desktopSubmenu("分辨率", icon: "aspectratio")
        let pixels = canvas.videoSize
        if pixels.width > 0 && pixels.height > 0 {
            stream.addItem(withTitle: "当前  \(Int(pixels.width)) × \(Int(pixels.height))",
                           action: nil, keyEquivalent: "").isEnabled = false
            stream.addItem(.separator())
        }
        for preset in RemoteQualityPreset.allCases {
            let available = preset != .uhd || model.supports4K
            stream.desktopAction(preset.title, checked: model.quality == preset, enabled: available) {
                guard preset != .uhd || model.supports4K else { return }
                onSelectQuality(preset)
            }
        }
        if !model.isWindowsHost {
            stream.addItem(.separator())
            let resolution = stream.desktopSubmenu("被控端显示设置", icon: "display")
            resolution.desktopAction("跟随窗口", checked: model.dynamicResolutionEnabled) {
                onSelectResolution(nil, true)
            }
            if !model.isVirtualDisplay {
                resolution.desktopAction("原始分辨率", checked: !model.dynamicResolutionEnabled && model.fixedResolution == nil) {
                    onSelectResolution(nil, false)
                }
            }
            resolution.addItem(.separator())
            for preset in RemoteResolutionPreset.allCases {
                resolution.desktopAction(preset.title, checked: !model.dynamicResolutionEnabled && model.fixedResolution == preset) {
                    onSelectResolution(preset, false)
                }
            }
            resolution.addItem(.separator())
            resolution.desktopAction("高清显示（HiDPI）", checked: model.resolutionHiDPI) {
                onToggleHiDPI(!model.resolutionHiDPI)
            }
        }
        let window = menu.desktopSubmenu("窗口", icon: "macwindow")
        for mode in [RemoteScaleMode.fill, .actualSize, .fit] {
            window.desktopAction(mode.title, checked: model.scaleMode == mode) { model.scaleMode = mode }
        }
        window.addItem(.separator())
        window.desktopAction("固定控制栏", checked: model.toolbarPinned) { model.toolbarPinned.toggle() }

        let security = menu.desktopSubmenu("安全", icon: "shield")
        security.desktopAction("仅查看", checked: !model.canControl, enabled: model.inputPermitted) {
            if model.inputPermitted { model.controlEnabled.toggle() }
        }
        security.desktopAction("锁定远端屏幕", icon: "lock", enabled: model.canControl) {
            if model.canControl { onSendShortcut(.lockScreen) }
        }
        let tools = menu.desktopSubmenu("工具", icon: "wrench.and.screwdriver")
        let shortcuts = tools.desktopSubmenu("发送快捷键", icon: "command")
        for shortcut in RemoteSystemShortcut.allCases where shortcut != .lockScreen {
            shortcuts.desktopAction(shortcutTitle(for: shortcut), enabled: model.canControl) {
                if model.canControl { onSendShortcut(shortcut) }
            }
        }
        tools.desktopAction("刷新画面", icon: "arrow.clockwise", action: onRefreshKeyFrame)
        tools.desktopAction("连接信息", icon: "info.circle") { model.showStatsPopover = true }
        menu.addItem(.separator())
        let fullScreen = menu.desktopAction(model.isFullScreen ? "退出全屏" : "进入全屏",
                                            icon: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                            action: onToggleFullScreen)
        fullScreen.keyEquivalent = "f"
        fullScreen.keyEquivalentModifierMask = [.control, .option, .command]
        menu.addItem(.separator())
        let exit = menu.desktopAction("退出远控", icon: "rectangle.portrait.and.arrow.right", action: onDisconnect)
        exit.attributedTitle = NSAttributedString(string: exit.title, attributes: [.foregroundColor: NSColor(DFPalette.danger)])
        return menu
    }

    private func toolbarChipLabel(
        icon: String,
        text: String,
        highlighted: Bool = false
    ) -> some View {
        HStack(spacing: DFSpace.xs) {
            Image(systemName: icon)
                .font(DFType.caption.weight(.medium))
            Text(text)
                .font(DFType.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, DFSpace.s)
        .frame(height: 28)
        .background(
            highlighted ? DFPalette.warning.opacity(0.36) : Color.white.opacity(0.08),
            in: Capsule()
        )
        .contentShape(Capsule())
    }
}

@MainActor
private final class DesktopMenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke(_ sender: NSMenuItem) { run() }
}

@MainActor
private extension NSMenu {
    @discardableResult
    func desktopAction(_ title: String, icon: String? = nil, checked: Bool = false, enabled: Bool = true,
                       action: @escaping () -> Void) -> NSMenuItem {
        let handler = DesktopMenuAction(action)
        let item = addItem(withTitle: title, action: #selector(DesktopMenuAction.invoke(_:)), keyEquivalent: "")
        item.target = handler
        item.representedObject = handler
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        return item
    }

    func desktopSubmenu(_ title: String, icon: String) -> NSMenu {
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        let item = addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        item.submenu = child
        return child
    }
}

/// 远程桌面手动分辨率档位（逻辑点），远端选最接近的显示模式。
enum RemoteResolutionPreset: String, CaseIterable, Identifiable {
    case w1280x800 = "1280x800", w1440x900 = "1440x900", w1680x1050 = "1680x1050"
    case w1920x1080 = "1920x1080", w2560x1440 = "2560x1440", w3840x2160 = "3840x2160"

    var id: String { rawValue }
    private var parts: [Int] { rawValue.split(separator: "x").compactMap { Int($0) } }
    var width: Int { parts[0] }
    var height: Int { parts[1] }
    var title: String { "\(width) × \(height)" }
}
