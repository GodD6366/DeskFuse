import AppKit
@preconcurrency import ApplicationServices
import Combine
import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import QuartzCore
import SwiftUI

// MARK: - PermissionFlow-compatible Floating Authorization Controller

/// Opens a macOS System Settings privacy pane and, for floating-guide panes
/// (Accessibility, Input Monitoring, Screen Recording), displays a non-activating
/// floating panel docked beneath System Settings' content area:
/// - macOS < 27.3: drag-and-drop card to drag `DeskFuse.app` directly into the list.
/// - macOS 27.3+: app-picker guidance with one-click Copy App Path (`⇧⌘G` paste flow),
///   matching `PermissionFlow` v3.1.0.
@MainActor
final class PermissionFlowGuideController: ObservableObject {
    private static let systemSettingsBundleIdentifier = "com.apple.systempreferences"
    private static let systemSettingsApplicationURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")

    let operatingSystemVersion: OperatingSystemVersion

    @Published var currentPermission: DeskFusePermission?
    @Published var isSettingsFrontmost = false
    @Published private(set) var isDraggingApp = false
    @Published private(set) var isAwaitingSettingsWindow = false
    @Published private(set) var isGrantedCelebration = false
    @Published private(set) var grantedRequiresRelaunch = false
    @Published var appBundleURL: URL? {
        didSet {
            guard oldValue != appBundleURL,
                  let panel, panel.isVisible, !isAwaitingSettingsWindow,
                  currentPickerGuide != nil, let frame = tracker.currentFrame else { return }
            panel.rebuildContent()
            panel.snap(to: frame)
        }
    }

    var onPermissionGranted: ((DeskFusePermission) -> Void)?
    var onGuideClosed: (() -> Void)?

    private let appBundleURLResolver: @MainActor () -> URL?
    private let tracker = SystemSettingsWindowTracker()
    private var panel: PermissionGuideFloatingPanel?
    private var pendingLaunchSourceFrame: CGRect?
    private var previousFrontmostApplicationPID: pid_t?
    private var previousFrontmostApplicationBundleIdentifier: String?
    private var grantWatchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        appBundleURLResolver: @escaping @MainActor () -> URL? = { PermissionFlowGuideController.resolveHostAppBundleURL() }
    ) {
        self.operatingSystemVersion = operatingSystemVersion
        self.appBundleURLResolver = appBundleURLResolver
        self.appBundleURL = appBundleURLResolver()
        updateFrontmostAppState()
        bindTrackerCallbacks()
        observeFrontmostApplication()
    }

    var isGuiding: Bool {
        currentPermission != nil && panel != nil
    }

    var currentPickerGuide: DeskFusePermission.PickerGuide? {
        currentPermission?.pickerGuide(operatingSystemVersion: operatingSystemVersion)
    }

    /// Opens the target System Settings privacy pane and starts the floating
    /// guide for supported panes.
    func authorize(
        _ permission: DeskFusePermission,
        sourceFrameInScreen: CGRect? = nil
    ) {
        closePanel(returnToPreviousApp: false, notifyClosed: false)

        rememberPreviousFrontmostApplication()
        currentPermission = permission
        isGrantedCelebration = false
        grantedRequiresRelaunch = false
        appBundleURL = appBundleURLResolver()
        pendingLaunchSourceFrame = sourceFrameInScreen

        Self.openSystemSettings(url: permission.settingsURL)

        guard permission.supportsFloatingGuide else { return }

        tracker.startTracking()
        showPanel()
        startGrantWatch(for: permission)
    }

    func closePanel(returnToPreviousApp: Bool = false, notifyClosed: Bool = true) {
        grantWatchTask?.cancel()
        grantWatchTask = nil
        tracker.stopTracking()
        isAwaitingSettingsWindow = false
        isDraggingApp = false
        isGrantedCelebration = false
        grantedRequiresRelaunch = false
        panel?.close()
        panel = nil
        pendingLaunchSourceFrame = nil
        let hadPermission = currentPermission != nil
        currentPermission = nil

        if returnToPreviousApp {
            reactivatePreviousFrontmostApplication()
        }
        if notifyClosed, hadPermission {
            onGuideClosed?()
        }
    }

    func syncAppearance(_ appearance: NSAppearance?) {
        panel?.appearance = appearance
    }

    func setPanelDragging(_ isDragging: Bool) {
        isDraggingApp = isDragging
        panel?.setDraggingPassthrough(isDragging)
    }

    func keepSettingsVisible() {
        Self.activateSystemSettings()
        panel?.orderFrontRegardless()
    }

    func reopenCurrentSettingsPane() {
        guard let currentPermission else { return }
        Self.openSystemSettings(url: currentPermission.settingsURL)
        panel?.orderFrontRegardless()
    }

    /// Captures the current pointer screen frame so the floating panel launches
    /// smoothly from the clicked authorization button.
    static func currentClickSourceFrameInScreen() -> CGRect? {
        let point = NSEvent.mouseLocation
        return CGRect(x: point.x - 16, y: point.y - 14, width: 32, height: 28)
    }

    // MARK: - Private

    private func showPanel() {
        if panel == nil {
            let created = PermissionGuideFloatingPanel(controller: self)
            created.appearance = NSApp.appearance
            panel = created
        }
        guard let panel else { return }

        if let settingsFrame = tracker.currentFrame {
            presentPanel(panel, for: settingsFrame)
            return
        }

        isAwaitingSettingsWindow = true
        panel.rebuildContent()
        panel.showWaiting(anchoredAt: pendingLaunchSourceFrame)
    }

    private func presentPanel(_ panel: PermissionGuideFloatingPanel?, for settingsFrame: CGRect) {
        guard let panel else { return }

        if isAwaitingSettingsWindow {
            isAwaitingSettingsWindow = false
            panel.rebuildContent()
        }

        if let sourceFrame = pendingLaunchSourceFrame {
            panel.present(from: sourceFrame, to: settingsFrame)
            pendingLaunchSourceFrame = nil
        } else {
            panel.snap(to: settingsFrame)
        }
    }

    private func startGrantWatch(for permission: DeskFusePermission) {
        grantWatchTask?.cancel()
        grantWatchTask = Task { @MainActor [weak self] in
            // Avoid closing immediately if the user re-opened Settings for an already-granted permission.
            let initiallyGranted = DeskFusePermissionSnapshot.isGrantedNow(permission)
            guard !initiallyGranted else { return }

            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled, let self, self.currentPermission == permission else { return }
                tick += 1

                let offMain = await Task.detached(priority: .utility) {
                    DeskFusePermissionSnapshot.isPreflightGrantedOffMain(permission)
                }.value
                guard !Task.isCancelled, self.currentPermission == permission else { return }
                if offMain ?? DeskFusePermissionSnapshot.isGrantedNow(permission) {
                    self.handlePermissionGranted(permission, requiresRelaunch: false)
                    return
                }

                // Every second tick (~1.3s), probe fresh TCC state via a short-lived child process
                // so grants that macOS caches negatively in-process (Input Monitoring / Screen Recording)
                // are detected immediately as soon as the user flips the switch or drops the app.
                if tick % 2 == 0, permission.supportsFloatingGuide {
                    let freshProbe = await Task.detached(priority: .utility) {
                        DeskFusePermissionProbe.probeViaFreshProcess()
                    }.value
                    guard !Task.isCancelled, self.currentPermission == permission, let freshProbe else { continue }
                    switch permission {
                    case .accessibility:
                        if freshProbe.accessibility {
                            let liveNow = DeskFusePermissionSnapshot.isGrantedNow(.accessibility)
                            self.handlePermissionGranted(permission, requiresRelaunch: !liveNow)
                            return
                        }
                    case .inputMonitoring:
                        if freshProbe.listen {
                            let liveNow = await Task.detached(priority: .utility) {
                                MacInputEnvironment.probeLiveListenAccessAfterTCCGrant()
                            }.value
                            guard !Task.isCancelled, self.currentPermission == permission else { return }
                            self.handlePermissionGranted(permission, requiresRelaunch: !liveNow)
                            return
                        }
                    case .screenRecording:
                        if freshProbe.screenRecording {
                            let liveNow = await ScreenCaptureAccessState.probeLive()
                            guard !Task.isCancelled, self.currentPermission == permission else { return }
                            if liveNow {
                                Task { @MainActor in
                                    await ScreenWallpaper.shared.refresh()
                                }
                            }
                            self.handlePermissionGranted(permission, requiresRelaunch: !liveNow)
                            return
                        }
                    case .location, .microphone:
                        break
                    }
                }
            }
        }
    }

    private func handlePermissionGranted(_ permission: DeskFusePermission, requiresRelaunch: Bool) {
        isGrantedCelebration = true
        grantedRequiresRelaunch = requiresRelaunch
        isAwaitingSettingsWindow = false
        panel?.rebuildContent()
        if let frame = tracker.currentFrame {
            panel?.snap(to: frame)
        }
        onPermissionGranted?(permission)

        grantWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(requiresRelaunch ? 1100 : 850))
            guard !Task.isCancelled, let self, self.currentPermission == permission else { return }
            self.closePanel(returnToPreviousApp: true)
        }
    }

    private func bindTrackerCallbacks() {
        tracker.onFrameChange = { [weak self] frame in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.presentPanel(self.panel, for: frame)
            }
        }
        tracker.onTrackingEnded = { [weak self] in
            Task { @MainActor [weak self] in
                self?.closePanel(returnToPreviousApp: false)
            }
        }
    }

    private func observeFrontmostApplication() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateFrontmostAppState()
            }
            .store(in: &cancellables)
    }

    private func updateFrontmostAppState() {
        isSettingsFrontmost =
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.systemSettingsBundleIdentifier
    }

    private func rememberPreviousFrontmostApplication() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        guard frontmost?.bundleIdentifier != Self.systemSettingsBundleIdentifier else { return }
        previousFrontmostApplicationPID = frontmost?.processIdentifier
        previousFrontmostApplicationBundleIdentifier = frontmost?.bundleIdentifier
    }

    private func reactivatePreviousFrontmostApplication() {
        defer {
            previousFrontmostApplicationPID = nil
            previousFrontmostApplicationBundleIdentifier = nil
        }
        if let pid = previousFrontmostApplicationPID,
           let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
            return
        }
        if let bundleID = previousFrontmostApplicationBundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate(options: [.activateIgnoringOtherApps])
            return
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func resolveHostAppBundleURL() -> URL? {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        return bundleURL.pathExtension.lowercased() == "app" ? bundleURL : nil
    }

    private static func openSystemSettings(url: URL) {
        NSWorkspace.shared.openApplication(
            at: systemSettingsApplicationURL,
            configuration: NSWorkspace.OpenConfiguration()
        ) { @Sendable _, _ in }
        NSWorkspace.shared.open(url)
        activateSystemSettings()
    }

    private static func activateSystemSettings() {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: systemSettingsBundleIdentifier)
            .first?
            .activate(options: [.activateIgnoringOtherApps])
    }
}

// MARK: - System Settings Window Tracker (CGWindowList + AXObserver)

@MainActor
private final class SystemSettingsWindowTracker {
    private let pollInterval: TimeInterval = 1.0 / 30.0
    private let missingAppThreshold = 12
    private let bundleIdentifier = "com.apple.systempreferences"

    var onFrameChange: ((CGRect) -> Void)?
    var onTrackingEnded: (() -> Void)?
    private(set) var currentFrame: CGRect?

    private var appObserver: AXObserver?
    private var windowObserver: AXObserver?
    private var observedWindow: AXUIElement?
    private var pollTimer: Timer?
    private var hasActiveTrackingTarget = false
    private var missingAppPollCount = 0

    func startTracking() {
        stopTracking()

        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.attachIfNeeded()
            }
        }
        timer.tolerance = pollInterval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        attachIfNeeded()
    }

    func stopTracking() {
        pollTimer?.invalidate()
        pollTimer = nil

        if let observer = appObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }
        if let observer = windowObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }

        appObserver = nil
        windowObserver = nil
        observedWindow = nil
        currentFrame = nil
        hasActiveTrackingTarget = false
        missingAppPollCount = 0
    }

    private func attachIfNeeded() {
        guard let app = runningSettingsApplication() else {
            finishTrackingIfNeededBecauseAppExited()
            return
        }

        hasActiveTrackingTarget = true
        missingAppPollCount = 0

        updateFrameFromWindowServer(for: app.processIdentifier)
        guard AXIsProcessTrusted() else { return }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)

        if appObserver == nil {
            appObserver = makeObserver(for: app.processIdentifier)
            if let appObserver {
                addNotification(kAXMainWindowChangedNotification as CFString, element: appElement, observer: appObserver)
                addNotification(kAXFocusedWindowChangedNotification as CFString, element: appElement, observer: appObserver)
                CFRunLoopAddSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(appObserver),
                    .commonModes
                )
            }
        }

        guard let window = mainWindow(for: appElement) else { return }
        guard !isSameElement(window, observedWindow) else {
            updateCurrentFrame()
            return
        }

        observedWindow = window
        updateWindowObserver(for: app.processIdentifier, window: window)
        updateCurrentFrame()
    }

    private func updateFrameFromWindowServer(for pid: pid_t) {
        guard let frame = windowServerFrame(for: pid) else { return }
        guard currentFrame != frame else { return }
        currentFrame = frame
        onFrameChange?(frame)
    }

    private func updateWindowObserver(for pid: pid_t, window: AXUIElement) {
        if let windowObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(windowObserver),
                .commonModes
            )
        }

        windowObserver = makeObserver(for: pid)
        if let windowObserver {
            addNotification(kAXMovedNotification as CFString, element: window, observer: windowObserver)
            addNotification(kAXResizedNotification as CFString, element: window, observer: windowObserver)
            CFRunLoopAddSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(windowObserver),
                .commonModes
            )
        }
    }

    private func updateCurrentFrame() {
        guard let window = observedWindow,
              let position = pointValue(for: kAXPositionAttribute, element: window),
              let size = sizeValue(for: kAXSizeAttribute, element: window) else {
            return
        }
        let frame = appKitFrame(fromGlobalTopLeftFrame: CGRect(origin: position, size: size))
        guard currentFrame != frame else { return }
        currentFrame = frame
        onFrameChange?(frame)
    }

    private func mainWindow(for appElement: AXUIElement) -> AXUIElement? {
        if let window = elementValue(for: kAXMainWindowAttribute, element: appElement) {
            return window
        }
        if let window = elementValue(for: kAXFocusedWindowAttribute, element: appElement) {
            return window
        }
        return arrayValue(for: kAXWindowsAttribute, element: appElement)?.first
    }

    private func makeObserver(for pid: pid_t) -> AXObserver? {
        var observer: AXObserver?
        let result = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            let tracker = Unmanaged<SystemSettingsWindowTracker>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async {
                tracker.attachIfNeeded()
            }
        }, &observer)
        guard result == .success else { return nil }
        return observer
    }

    private func addNotification(_ name: CFString, element: AXUIElement, observer: AXObserver) {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, element, name, refcon)
    }

    private func elementValue(for key: String, element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func arrayValue(for key: String, element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        let nsArray = value as! NSArray
        var elements: [AXUIElement] = []
        elements.reserveCapacity(nsArray.count)
        for case let item as CFTypeRef in nsArray {
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { continue }
            elements.append(item as! AXUIElement)
        }
        return elements.isEmpty ? nil : elements
    }

    private func pointValue(for key: String, element: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func sizeValue(for key: String, element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private func isSameElement(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
        guard let lhs, let rhs else { return false }
        return CFEqual(lhs, rhs)
    }

    private func runningSettingsApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .max(by: { ($0.activationPolicy == .prohibited ? 0 : 1) < ($1.activationPolicy == .prohibited ? 0 : 1) })
    }

    private func windowServerFrame(for pid: pid_t) -> CGRect? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return nil
        }

        return windows
            .filter { window in
                guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID == pid else { return false }
                let layer = window[kCGWindowLayer as String] as? Int ?? 0
                let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
                return layer == 0 && alpha > 0
            }
            .compactMap { window -> CGRect? in
                guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                      let cgBounds = CGRect(dictionaryRepresentation: bounds) else { return nil }
                let frame = appKitFrame(fromGlobalTopLeftFrame: cgBounds)
                guard frame.width > 320, frame.height > 240 else { return nil }
                return frame
            }
            .max(by: { $0.width * $0.height < $1.width * $1.height })
    }

    private func appKitFrame(fromGlobalTopLeftFrame frame: CGRect) -> CGRect {
        let screens = NSScreen.screens.compactMap { screen -> (frame: CGRect, cgBounds: CGRect)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            return (frame: screen.frame, cgBounds: CGDisplayBounds(displayID))
        }

        let matchedScreen = screens
            .filter { $0.cgBounds.intersects(frame) }
            .max { lhs, rhs in
                let leftArea = lhs.cgBounds.intersection(frame)
                let rightArea = rhs.cgBounds.intersection(frame)
                return leftArea.width * leftArea.height < rightArea.width * rightArea.height
            }

        guard let matchedScreen else { return frame }

        let localX = frame.minX - matchedScreen.cgBounds.minX
        let localY = frame.minY - matchedScreen.cgBounds.minY
        return CGRect(
            x: matchedScreen.frame.minX + localX,
            y: matchedScreen.frame.maxY - localY - frame.height - 3,
            width: frame.width,
            height: frame.height
        )
    }

    private func finishTrackingIfNeededBecauseAppExited() {
        guard hasActiveTrackingTarget || currentFrame != nil else { return }
        missingAppPollCount += 1
        guard missingAppPollCount >= missingAppThreshold else { return }
        stopTracking()
        onTrackingEnded?()
    }
}

// MARK: - Floating Non-Activating Guide Panel

@MainActor
final class PermissionGuideFloatingPanel: NSPanel {
    private weak var guideController: PermissionFlowGuideController?
    private let hostingView: NSHostingView<AnyView>
    private let sizingView: NSHostingView<AnyView>
    private var sizingWidth: CGFloat?

    private let initialPanelWidth: CGFloat = 420
    private let sidebarWidth: CGFloat = 230
    private let screenInset: CGFloat = 12
    private let minimumPanelHeight: CGFloat = 88
    private let sizingHeightLimit: CGFloat = 4096

    private let animationDuration: TimeInterval = 0.62
    private let animationResponse: Double = 0.62
    private let initialAlpha: CGFloat = 0.90

    private var launchTimer: Timer?
    private var launchRevealTask: Task<Void, Never>?
    private var launchStartTime: CFTimeInterval = 0
    private var launchAnchor = CGPoint.zero
    private var launchFromFrame = NSRect.zero
    private var launchToFrame = NSRect.zero
    private var launchSettingsFrame: CGRect?

    isolated deinit {
        launchTimer?.invalidate()
        launchRevealTask?.cancel()
    }

    init(controller: PermissionFlowGuideController) {
        guideController = controller
        let rootView = AnyView(PermissionGuidePanelView(controller: controller))
        hostingView = NSHostingView(rootView: rootView)
        sizingView = NSHostingView(rootView: rootView)

        super.init(
            contentRect: CGRect(origin: .zero, size: CGSize(width: initialPanelWidth, height: minimumPanelHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.sizingOptions = []
        contentView = hostingView
        setContentSize(CGSize(width: initialPanelWidth, height: measuredPanelHeight(for: initialPanelWidth)))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        guideController?.keepSettingsVisible()
    }

    override func becomeMain() {
        super.becomeMain()
        guideController?.keepSettingsVisible()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            guideController?.keepSettingsVisible()
        }
        super.sendEvent(event)
    }

    func rebuildContent() {
        guard let guideController else { return }
        let view = AnyView(PermissionGuidePanelView(controller: guideController))
        hostingView.rootView = view
        sizingView.rootView = view
        sizingWidth = nil
    }

    func showWaiting(anchoredAt sourceFrameInScreen: CGRect?) {
        stopLaunchAnimation()
        let size = CGSize(width: initialPanelWidth, height: measuredPanelHeight(for: initialPanelWidth))
        let panelFrame: CGRect
        if let sourceFrameInScreen, !sourceFrameInScreen.isEmpty {
            let anchor = CGPoint(x: sourceFrameInScreen.midX, y: sourceFrameInScreen.midY)
            panelFrame = launchSourceFrame(size: size, anchor: anchor)
        } else {
            panelFrame = centeredFrame(size: size)
        }
        place(at: panelFrame, alpha: 1)
    }

    func present(from sourceFrameInScreen: CGRect, to settingsFrame: CGRect) {
        stopLaunchAnimation()

        if sourceFrameInScreen.isEmpty || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            place(at: targetFrame(for: settingsFrame), alpha: 1)
            return
        }

        let alreadyVisible = isVisible && alphaValue > 0.01
        let anchor = CGPoint(x: sourceFrameInScreen.midX, y: sourceFrameInScreen.midY)
        prepareLaunch(from: anchor, to: settingsFrame)

        guard alreadyVisible else {
            alphaValue = 0
            place(at: launchFromFrame, alpha: 0)
            launchRevealTask = Task { @MainActor [weak self] in
                self?.beginVisibleLaunchAnimation()
            }
            return
        }

        place(at: launchFromFrame, alpha: 1)
        launchStartTime = CACurrentMediaTime()
        stepLaunchAnimation()
        startLaunchTimer()
    }

    func prepareLaunch(from anchor: CGPoint, to settingsFrame: CGRect) {
        launchSettingsFrame = settingsFrame
        launchAnchor = anchor
        launchToFrame = targetFrame(for: settingsFrame)
        launchFromFrame = launchSourceFrame(size: launchToFrame.size, anchor: anchor)
    }

    func setDraggingPassthrough(_ isDragging: Bool) {
        ignoresMouseEvents = isDragging
        alphaValue = isDragging ? 0.72 : 1.0
        if isDragging {
            orderBack(nil)
        } else {
            orderFrontRegardless()
        }
    }

    func snap(to settingsFrame: CGRect) {
        let target = targetFrame(for: settingsFrame)
        if launchSettingsFrame != nil {
            launchSettingsFrame = settingsFrame
            launchToFrame = target
            return
        }

        stopLaunchAnimation()
        let sizeChanged = abs(frame.width - target.width) > 0.5 || abs(frame.height - target.height) > 0.5
        setFrame(target, display: sizeChanged)
        if sizeChanged {
            layoutForDisplay()
        }
        orderFrontRegardless()
    }

    override func close() {
        stopLaunchAnimation()
        super.close()
    }

    func targetFrame(for settingsFrame: CGRect) -> CGRect {
        let screenFrame = NSScreen.screens
            .first(where: { $0.frame.intersects(settingsFrame) })?
            .visibleFrame ?? settingsFrame

        let contentMinX = settingsFrame.minX + sidebarWidth
        let availableContentWidth = max(240, settingsFrame.width - sidebarWidth)
        let width = min(availableContentWidth, screenFrame.width - (screenInset * 2))
        let height = measuredPanelHeight(for: width)

        var origin = CGPoint(
            x: contentMinX,
            y: settingsFrame.minY - height - 4
        )

        origin.x = max(screenFrame.minX + screenInset, min(origin.x, screenFrame.maxX - width - screenInset))
        origin.y = max(screenFrame.minY + screenInset, min(origin.y, screenFrame.maxY - height - screenInset))
        return CGRect(origin: origin, size: CGSize(width: width, height: height))
    }

    private func launchSourceFrame(size: CGSize, anchor: CGPoint) -> CGRect {
        clampedToVisibleFrame(
            CGRect(
                x: anchor.x - (size.width * 0.5),
                y: anchor.y - (size.height * 0.5),
                width: size.width,
                height: size.height
            )
        )
    }

    private func centeredFrame(size: CGSize) -> CGRect {
        let screen = NSScreen.main?.visibleFrame ?? CGRect(origin: .zero, size: size)
        return clampedToVisibleFrame(
            CGRect(
                x: screen.midX - (size.width * 0.5),
                y: screen.midY - (size.height * 0.5),
                width: size.width,
                height: size.height
            )
        )
    }

    private func clampedToVisibleFrame(_ rect: CGRect) -> CGRect {
        let screen = NSScreen.screens
            .first { $0.visibleFrame.intersects(rect) }?
            .visibleFrame
            ?? NSScreen.main?.visibleFrame
        guard let screen else { return rect }

        var origin = rect.origin
        let minimumX = screen.minX + screenInset
        let minimumY = screen.minY + screenInset
        let maximumX = max(minimumX, screen.maxX - rect.width - screenInset)
        let maximumY = max(minimumY, screen.maxY - rect.height - screenInset)
        origin.x = min(max(origin.x, minimumX), maximumX)
        origin.y = min(max(origin.y, minimumY), maximumY)
        return CGRect(origin: origin, size: rect.size)
    }

    private func layoutForDisplay() {
        guard let contentView else { return }
        contentView.layoutSubtreeIfNeeded()
        layoutHostingViews(in: contentView)
        displayIfNeeded()
    }

    private func layoutHostingViews(in view: NSView) {
        if let hosting = view as? NSHostingView<AnyView> {
            hosting.layoutSubtreeIfNeeded()
            hosting.needsDisplay = true
        }
        for subview in view.subviews {
            layoutHostingViews(in: subview)
        }
    }

    private func place(at panelFrame: CGRect, alpha: CGFloat) {
        setContentSize(panelFrame.size)
        setFrame(panelFrame, display: true)
        layoutForDisplay()
        alphaValue = alpha
        ignoresMouseEvents = alpha <= 0
        hasShadow = alpha > 0
        orderFrontRegardless()
    }

    private func beginVisibleLaunchAnimation() {
        guard launchSettingsFrame != nil, launchTimer == nil, !Task.isCancelled else { return }
        launchRevealTask = nil
        launchFromFrame = launchSourceFrame(size: launchToFrame.size, anchor: launchAnchor)
        place(at: launchFromFrame, alpha: initialAlpha)
        launchStartTime = CACurrentMediaTime()
        stepLaunchAnimation()
        startLaunchTimer()
    }

    private func startLaunchTimer() {
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepLaunchAnimation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        launchTimer = timer
    }

    func measuredPanelHeight(for width: CGFloat) -> CGFloat {
        // fittingSize otherwise reports the ideal, unwrapped text height.
        // Constrain only the picker guide and reset when returning to a drag card.
        let guideWidth = guideController?.currentPickerGuide == nil ? nil : width
        if sizingWidth != guideWidth {
            sizingWidth = guideWidth
            sizingView.rootView = AnyView(hostingView.rootView.frame(width: guideWidth))
        }
        sizingView.setFrameSize(NSSize(width: width, height: sizingHeightLimit))
        sizingView.layoutSubtreeIfNeeded()
        return max(minimumPanelHeight, sizingView.fittingSize.height)
    }

    private func stepLaunchAnimation() {
        let elapsed = max(0, CACurrentMediaTime() - launchStartTime)
        if elapsed >= animationDuration {
            stopLaunchAnimation()
            alphaValue = 1
            setFrame(launchToFrame, display: true)
            return
        }

        let progress = springProgress(at: elapsed)
        alphaValue = initialAlpha + ((1 - initialAlpha) * progress)
        setFrame(launchFrame(at: progress), display: true)
    }

    private func stopLaunchAnimation() {
        launchSettingsFrame = nil
        launchTimer?.invalidate()
        launchTimer = nil
        launchRevealTask?.cancel()
        launchRevealTask = nil
    }

    private func springProgress(at elapsed: TimeInterval) -> CGFloat {
        let omega = (2 * Double.pi) / animationResponse
        let progress = 1 - exp(-omega * elapsed) * (1 + (omega * elapsed))
        return min(max(progress, 0), 1)
    }

    func launchFrame(at progress: CGFloat) -> CGRect {
        let from = launchFromFrame
        let to = launchToFrame
        let size = CGSize(
            width: from.width + ((to.width - from.width) * progress),
            height: from.height + ((to.height - from.height) * progress)
        )
        let startCenter = CGPoint(x: from.midX, y: from.midY)
        let endCenter = CGPoint(x: to.midX, y: to.midY)
        let midpoint = CGPoint(
            x: (startCenter.x + endCenter.x) * 0.5,
            y: max(startCenter.y, endCenter.y)
        )
        let distance = hypot(endCenter.x - startCenter.x, endCenter.y - startCenter.y)
        let lift = min(140, max(44, distance * 0.18))
        let controlPoint = CGPoint(x: midpoint.x, y: midpoint.y + lift)
        let inverse = 1 - progress
        let center = CGPoint(
            x: (inverse * inverse * startCenter.x)
                + (2 * inverse * progress * controlPoint.x)
                + (progress * progress * endCenter.x),
            y: (inverse * inverse * startCenter.y)
                + (2 * inverse * progress * controlPoint.y)
                + (progress * progress * endCenter.y)
        )
        return CGRect(
            x: center.x - (size.width * 0.5),
            y: center.y - (size.height * 0.5),
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - Native App Bundle Drag Source

private struct PermissionGuideAppDragItemView: NSViewRepresentable {
    let url: URL
    let onDragStateChange: (Bool) -> Void

    func makeNSView(context: Context) -> PermissionGuideDragSourceView {
        let view = PermissionGuideDragSourceView(url: url)
        view.onDragStateChange = onDragStateChange
        return view
    }

    func updateNSView(_ nsView: PermissionGuideDragSourceView, context: Context) {
        nsView.update(url: url)
        nsView.onDragStateChange = onDragStateChange
    }
}

private final class PermissionGuideDragSourceView: NSView, NSDraggingSource {
    private var url: URL
    private let hostingView: NSHostingView<AnyView>
    private var mouseDownPoint: NSPoint?
    private var hasBegunDragging = false

    var onDragStateChange: ((Bool) -> Void)?

    init(url: URL) {
        self.url = url
        self.hostingView = NSHostingView(
            rootView: AnyView(
                PermissionGuideAppDragCard(url: url)
                    .allowsHitTesting(false)
            )
        )
        super.init(frame: .zero)

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(url: URL) {
        guard self.url != url else { return }
        self.url = url
        hostingView.rootView = AnyView(
            PermissionGuideAppDragCard(url: url)
                .allowsHitTesting(false)
        )
        invalidateIntrinsicContentSize()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override var intrinsicContentSize: NSSize {
        let fitting = hostingView.fittingSize
        return NSSize(width: NSView.noIntrinsicMetric, height: max(54, fitting.height))
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        hasBegunDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !hasBegunDragging, let mouseDownPoint else { return }
        let currentPoint = convert(event.locationInWindow, from: nil)
        let distance = hypot(currentPoint.x - mouseDownPoint.x, currentPoint.y - mouseDownPoint.y)
        guard distance > 4 else { return }
        hasBegunDragging = true
        beginAppDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        hasBegunDragging = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        onDragStateChange?(true)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragStateChange?(false)
        mouseDownPoint = nil
        hasBegunDragging = false
    }

    private func beginAppDrag(with event: NSEvent) {
        let writer = AppBundlePasteboardWriter(url: url)
        let draggingItem = NSDraggingItem(pasteboardWriter: writer)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 56, height: 56)
        let dragPoint = convert(event.locationInWindow, from: nil)
        let dragFrame = NSRect(
            x: dragPoint.x - 28,
            y: dragPoint.y - 28,
            width: 56,
            height: 56
        )
        draggingItem.setDraggingFrame(dragFrame, contents: icon)

        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }
}

private final class AppBundlePasteboardWriter: NSObject, NSPasteboardWriting {
    private let url: URL

    init(url: URL) {
        self.url = url
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [
            .fileURL,
            .URL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
            .string,
        ]
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .fileURL, .URL, NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"):
            url.absoluteString
        case NSPasteboard.PasteboardType("NSFilenamesPboardType"):
            [url.path]
        case .string:
            url.path
        default:
            nil
        }
    }
}

private struct PermissionGuideAppDragCard: View {
    let url: URL
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        HStack(spacing: DFSpace.s + 2) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(FileManager.default.displayName(atPath: url.path))
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("按住并向上拖到系统设置列表中")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(1)
            }

            Spacer(minLength: DFSpace.s)

            VStack(spacing: 2) {
                Image(systemName: "hand.draw")
                    .font(DFType.icon(.regular, weight: .medium))
                Text("拖拽")
                    .font(DFType.tiny)
            }
            .foregroundStyle(DFPalette.secondaryText(scheme))
            .padding(.trailing, DFSpace.xs)
        }
        .padding(.horizontal, DFSpace.s + 2)
        .padding(.vertical, DFSpace.s)
        .background(DFPalette.glassSelectedBlockFill(scheme), in: shape)
        .overlay {
            shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1)
    }
}

// MARK: - Floating Guide Panel Content View

struct PermissionGuidePanelView: View {
    @ObservedObject var controller: PermissionFlowGuideController
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        content
            .padding(.top, DFSpace.m - 2)
            .padding(.bottom, DFSpace.m)
            .padding(.horizontal, DFSpace.m)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .dfGlassFloatingSurface(cornerRadius: DFRadius.glassInner)
    }

    @ViewBuilder
    private var content: some View {
        if controller.isGrantedCelebration {
            grantedContent
        } else if controller.isAwaitingSettingsWindow {
            loadingContent
        } else {
            guidingContent
        }
    }

    private var loadingContent: some View {
        let paneTitle = controller.currentPermission?.settingsDisplayTitle(
            operatingSystemVersion: controller.operatingSystemVersion
        ) ?? "权限"
        return HStack(spacing: DFSpace.s + 2) {
            ProgressView()
                .controlSize(.small)
            Text("正在打开「\(paneTitle)」系统设置…")
                .font(DFType.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            closeButton
        }
        .frame(minHeight: 34)
    }

    private var grantedContent: some View {
        HStack(spacing: DFSpace.s + 2) {
            DFIcon(controller.grantedRequiresRelaunch ? .refreshCw : .checkCircle, size: 18, lineWidth: 2.0)
                .foregroundStyle(controller.grantedRequiresRelaunch ? DFPalette.accent : DFPalette.success)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.grantedRequiresRelaunch
                    ? "已检测到「\(controller.currentPermission?.title ?? "所需")」已授权"
                    : "已获得「\(controller.currentPermission?.title ?? "所需")」权限")
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(controller.grantedRequiresRelaunch
                    ? "正在返回 DeskFuse，重新打开应用即可生效…"
                    : "正在返回 DeskFuse…")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 42)
    }

    private var guidingContent: some View {
        let guide = controller.currentPickerGuide
        return VStack(alignment: .leading, spacing: DFSpace.s) {
            guidingHeader(guide: guide)

            if let appURL = controller.appBundleURL {
                if guide == nil {
                    PermissionGuideAppDragItemView(url: appURL) { isDragging in
                        controller.setPanelDragging(isDragging)
                    }
                    .frame(maxWidth: .infinity)
                } else if appURL.isFileURL {
                    PermissionGuideAppPathCopyView(url: appURL)
                        .id(appURL)
                }
            } else {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.info, size: 14)
                        .foregroundStyle(DFPalette.accent)
                    Text("当前为开发二进制构建，请在上方系统设置列表中点击「+」手动添加并勾选。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, DFSpace.s + 2)
                .padding(.vertical, DFSpace.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DFPalette.glassTrack(scheme), in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            }
        }
    }

    func guidingHeader(guide: DeskFusePermission.PickerGuide?) -> some View {
        HStack(alignment: .top, spacing: DFSpace.s) {
            if guide != nil {
                DFIcon(.plusCircle, size: 15, lineWidth: 2.0)
                    .foregroundStyle(DFPalette.systemAccent)
                    .padding(.top, 2)
            } else {
                PermissionGuideDirectionArrow(isDragging: controller.isDraggingApp)
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle(for: guide))
                    .font(DFType.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)

                if guide == nil {
                    Text("若列表中已有 DeskFuse，直接打开右侧开关即可。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: DFSpace.xs) {
                if !controller.isSettingsFrontmost {
                    reopenSettingsButton
                } else if guide != nil {
                    // Changing focus doesn't move Settings or trigger a new panel measurement.
                    reopenSettingsButton.hidden()
                }
                closeButton
            }
            .layoutPriority(1)
        }
    }

    private var reopenSettingsButton: some View {
        Button {
            controller.reopenCurrentSettingsPane()
        } label: {
            DFIcon(.settings, size: 14, lineWidth: 1.8)
        }
        .buttonStyle(.dfGlassIcon(size: 26))
        .accessibilityLabel("切回系统设置")
    }

    private var closeButton: some View {
        Button {
            controller.closePanel(returnToPreviousApp: true)
        } label: {
            DFIcon(.x, size: 13, lineWidth: 2.0)
        }
        .buttonStyle(.dfGlassIcon(size: 26))
        .accessibilityLabel("关闭引导并返回 DeskFuse")
    }

    private var appDisplayName: String {
        guard let appURL = controller.appBundleURL else { return "DeskFuse" }
        return FileManager.default.displayName(atPath: appURL.path)
    }

    private func headerTitle(for guide: DeskFusePermission.PickerGuide?) -> AttributedString {
        if let guide {
            return guide.instructions(appName: appDisplayName)
        }
        let paneName = controller.currentPermission?.settingsDisplayTitle(
            operatingSystemVersion: controller.operatingSystemVersion
        ) ?? "权限"
        if controller.appBundleURL != nil {
            return Self.emphasizedTemplate("将 %@ 拖到上方列表中以允许 %@。", arguments: [appDisplayName, paneName])
        } else {
            return Self.emphasizedTemplate("请在上方列表中开启 %@ 的 %@ 权限。", arguments: ["DeskFuse", paneName])
        }
    }

    private static func emphasizedTemplate(_ template: String, arguments: [String]) -> AttributedString {
        var text = AttributedString(template)
        for argument in arguments {
            guard let placeholder = text.range(of: "%@") else { break }
            var emphasized = AttributedString(argument)
            emphasized.inlinePresentationIntent = .stronglyEmphasized
            text.replaceSubrange(placeholder, with: emphasized)
        }
        return text
    }
}

/// Copies the app bundle path on click so users can press `⇧⌘G` and paste in
/// macOS 27.3+'s System Settings app picker.
struct PermissionGuideAppPathCopyView: View {
    let url: URL
    @State private var copied: Bool?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DFSpace.s) {
                copyButton
                pasteHint
                    .frame(idealWidth: 160, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                copyButton
                pasteHint
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                copied = nil
            }
        }
    }

    private var copyButton: some View {
        Button {
            copied = Self.copyPath(url, to: .general)
        } label: {
            HStack(spacing: DFSpace.xs + 1) {
                DFIcon(copied == true ? .check : .copy, size: 12, lineWidth: 1.9)
                    .foregroundStyle(copied == true ? DFPalette.success : DFPalette.systemAccent)
                Text(buttonTitle)
            }
        }
        .buttonStyle(.dfGlassSecondary(compact: true))
        .fixedSize()
    }

    private var pasteHint: some View {
        Text("在文件选取窗口中按 ⇧⌘G，粘贴路径。")
            .font(DFType.caption)
            .dfSecondaryText()
            .fixedSize(horizontal: false, vertical: true)
    }

    private var buttonTitle: String {
        switch copied {
        case true: "已拷贝"
        case false: "拷贝失败"
        case nil: "拷贝 App 路径"
        }
    }

    static func copyPath(_ url: URL, to pasteboard: NSPasteboard) -> Bool {
        guard url.isFileURL else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(url.path, forType: .string)
    }
}

private struct PermissionGuideDirectionArrow: View {
    let isDragging: Bool
    @State private var bobbing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "arrowshape.up.fill")
            .font(DFType.icon(.regular, weight: .bold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(DFPalette.systemAccent)
            .rotationEffect(.degrees(reduceMotion || isDragging ? 0 : (bobbing ? 10 : -10)))
            .offset(y: reduceMotion || isDragging ? 0 : (bobbing ? -2.5 : 1.0))
            .scaleEffect(!reduceMotion && isDragging ? (bobbing ? 1.15 : 0.90) : 1.0)
            .animation(
                reduceMotion
                    ? nil
                    : (isDragging
                        ? .easeInOut(duration: 0.65).repeatForever(autoreverses: true)
                        : .easeInOut(duration: 0.45).repeatForever(autoreverses: true)),
                value: bobbing
            )
            .onAppear {
                guard !reduceMotion else { return }
                bobbing = true
            }
            .onChange(of: isDragging) { _, _ in
                guard !reduceMotion else { return }
                bobbing.toggle()
            }
    }
}
