import AppKit
@preconcurrency import ApplicationServices
import Combine
import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Single source of truth for macOS permission status, fresh-install onboarding,
/// in-flow contextual permission prompts, and PermissionFlow floating drag guidance.
@MainActor
final class PermissionCoordinator: ObservableObject {
    static let shared = PermissionCoordinator()

    @Published private(set) var snapshot: DeskFusePermissionSnapshot
    @Published private(set) var inWindowRequest: PermissionPromptRequest?
    @Published private(set) var standaloneRequest: PermissionPromptRequest?
    @Published private(set) var guidedPermission: DeskFusePermission?
    @Published private(set) var requestingPermissions: Set<DeskFusePermission> = []
    @Published private(set) var attemptedRelaunchSensitive: Set<DeskFusePermission> = []
    @Published private(set) var lastNotice: String?

    let guideController: PermissionFlowGuideController

    var onOnboardingCompleted: (() -> Void)?
    var isMainWindowVisible: () -> Bool = { false }
    var canRelaunchApp: () -> Bool = { false }
    var onRelaunchRequested: () -> Void = {}
    var isHeadlessMode = false

    private final class FreshProbeBox {
        var value: FreshTCCProbeResult?
    }

    private let snapshotProvider: @MainActor () -> DeskFusePermissionSnapshot
    private let asyncSnapshotProvider: (@MainActor (Bool) async -> DeskFusePermissionSnapshot)?
    private let customAuthorizeHandler: ((DeskFusePermission, CGRect?) -> Void)?
    private let wifiObserver = NativeWifiEnvironmentObserver()
    private var standaloneController: PermissionPromptWindowController?
    private var pendingGrantedAction: (() -> Void)?
    private var autoDismissTask: Task<Void, Never>?
    private var livePollTask: Task<Void, Never>?
    private var liveProbeTask: Task<Void, Never>?
    private let lastFreshTCCProbe: FreshProbeBox
    private var liveObserverCount = 0
    private var cancellables = Set<AnyCancellable>()
    private var currentAppearance: NSAppearance?

    var activeRequest: PermissionPromptRequest? {
        inWindowRequest ?? standaloneRequest
    }

    init(
        snapshotProvider: (@MainActor () -> DeskFusePermissionSnapshot)? = nil,
        guideController: PermissionFlowGuideController? = nil,
        authorizeHandler: ((DeskFusePermission, CGRect?) -> Void)? = nil
    ) {
        let wifi = wifiObserver
        let probeBox = FreshProbeBox()
        self.lastFreshTCCProbe = probeBox
        let resolvedProvider: @MainActor () -> DeskFusePermissionSnapshot = snapshotProvider ?? {
            wifi.refreshNow()
            return DeskFusePermissionSnapshot.current(
                wifiPermission: wifi.permissionState,
                freshTCCProbe: probeBox.value
            )
        }
        self.snapshotProvider = resolvedProvider
        if snapshotProvider == nil {
            self.asyncSnapshotProvider = { probeFreshTCC in
                wifi.refreshNow()
                let wifiState = wifi.permissionState
                let previousInput = MacInputEnvironment.current()
                let needsTCCProbe = probeFreshTCC
                    || !previousInput.accessibilityTrusted
                    || !previousInput.postAccess
                    || !previousInput.listenAccess
                    || !ScreenCaptureAccessState.isGranted

                let freshProbe: FreshTCCProbeResult?
                if needsTCCProbe {
                    let probed = await Task.detached(priority: .utility) {
                        DeskFusePermissionProbe.probeViaFreshProcess()
                    }.value
                    if let probed {
                        probeBox.value = probed
                    }
                    freshProbe = probed ?? probeBox.value
                } else {
                    probeBox.value = nil
                    freshProbe = nil
                }

                // Reconcile live capabilities whenever the fresh out-of-process TCC probe
                // confirms a newly granted (or revoked) permission, avoiding unnecessary prompts
                // while overcoming CoreGraphics's process-lifetime negative preflight cache.
                if let freshProbe {
                    if freshProbe.listen {
                        if !CGPreflightListenEventAccess() {
                            _ = await Task.detached(priority: .utility) {
                                MacInputEnvironment.probeLiveListenAccessAfterTCCGrant()
                            }.value
                        }
                    } else {
                        MacInputEnvironment.setLiveListenAccessVerified(false)
                    }

                    if freshProbe.screenRecording {
                        if !ScreenCaptureAccessState.isGranted {
                            let becameLive = await ScreenCaptureAccessState.probeLive()
                            if becameLive {
                                Task { @MainActor in
                                    await ScreenWallpaper.shared.refresh()
                                }
                            }
                        }
                    } else {
                        ScreenCaptureAccessState.markLiveVerified(false)
                    }
                }

                let sampled = await Task.detached(priority: .utility) {
                    (
                        MacInputEnvironment.current(),
                        NativeAudioCapture.microphonePermission,
                        ScreenCaptureAccessState.isGranted
                    )
                }.value

                return DeskFusePermissionSnapshot.make(
                    inputEnvironment: sampled.0,
                    wifiPermission: wifiState,
                    microphonePermission: sampled.1,
                    screenCaptureAllowed: sampled.2,
                    freshTCCProbe: freshProbe
                )
            }
        } else {
            self.asyncSnapshotProvider = nil
        }
        self.guideController = guideController ?? PermissionFlowGuideController()
        self.customAuthorizeHandler = authorizeHandler
        self.snapshot = resolvedProvider()

        self.wifiObserver.onUpdate = { [weak self] _, _ in
            self?.refresh()
        }

        self.guideController.$currentPermission
            .receive(on: RunLoop.main)
            .sink { [weak self] permission in
                self?.guidedPermission = permission
            }
            .store(in: &cancellables)

        self.guideController.onPermissionGranted = { [weak self] _ in
            self?.refreshLive(probeFreshTCC: true)
        }

        self.guideController.onGuideClosed = { [weak self] in
            self?.refreshLive(probeFreshTCC: true)
        }

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let shouldProbe = self.liveObserverCount > 0
                    || self.activeRequest != nil
                    || !self.attemptedRelaunchSensitive.isEmpty
                    || !self.snapshot.permissionsPendingRelaunch.isEmpty
                self.refreshLive(probeFreshTCC: shouldProbe)
            }
            .store(in: &cancellables)
    }

    // MARK: - Live Snapshot & Polling

    @discardableResult
    func refresh() -> DeskFusePermissionSnapshot {
        MacInputEnvironment.invalidateCache()
        let next = snapshotProvider()
        applySnapshot(next)
        return next
    }

    func refreshAsync(probeFreshTCC: Bool = false) {
        guard let asyncSnapshotProvider else {
            refresh()
            return
        }
        if liveProbeTask != nil, !probeFreshTCC {
            return
        }
        liveProbeTask?.cancel()
        liveProbeTask = Task { @MainActor [weak self] in
            defer { self?.liveProbeTask = nil }
            let next = await asyncSnapshotProvider(probeFreshTCC)
            guard !Task.isCancelled, let self else { return }
            self.applySnapshot(next)
        }
    }

    /// Triggers an immediate synchronous refresh followed by an off-main fresh TCC probe
    /// (breaking through macOS's cached `CGPreflight*` state when permissions were toggled).
    func refreshLive(probeFreshTCC: Bool = true) {
        _ = refresh()
        refreshAsync(probeFreshTCC: probeFreshTCC)
    }

    func beginLiveObservation() {
        liveObserverCount += 1
        refreshLive(probeFreshTCC: true)
        reconcileLivePolling()
    }

    func endLiveObservation() {
        liveObserverCount = max(0, liveObserverCount - 1)
        reconcileLivePolling()
    }

    private func reconcileLivePolling() {
        let shouldPoll = liveObserverCount > 0 || activeRequest != nil
        if shouldPoll, livePollTask == nil {
            livePollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1400))
                    guard !Task.isCancelled, let self else { return }
                    let missingTCC = !self.snapshot.isGranted(.accessibility)
                        || !self.snapshot.isGranted(.inputMonitoring)
                        || !self.snapshot.isGranted(.screenRecording)
                    self.refreshAsync(probeFreshTCC: missingTCC)
                }
            }
        } else if !shouldPoll {
            livePollTask?.cancel()
            livePollTask = nil
        }
    }

    private func applySnapshot(_ next: DeskFusePermissionSnapshot) {
        let changed = next != snapshot
        if changed {
            snapshot = next
        }
        // Clear relaunch hint for any permission that became granted.
        for permission in attemptedRelaunchSensitive where next.isGranted(permission) {
            attemptedRelaunchSensitive.remove(permission)
        }
        evaluateActiveContextualCompletion(with: next)
    }

    private func evaluateActiveContextualCompletion(with current: DeskFusePermissionSnapshot) {
        guard let request = activeRequest, !request.isOnboarding else { return }
        guard current.missing(in: request.requiredPermissions).isEmpty else { return }

        if let action = pendingGrantedAction {
            pendingGrantedAction = nil
            action()
        }

        guard autoDismissTask == nil else { return }
        let targetRequestID = request.id
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.activeRequest?.id == targetRequestID else { return }
            self.dismissActivePrompt(markOnboardingCompleted: false)
        }
    }

    // MARK: - Onboarding & In-Flow Prompts

    /// Runs once on startup after preferences load and migration finishes.
    func evaluateOnboardingIfNeeded(
        completed: Bool,
        migrationBlocking: Bool,
        hasStartupError: Bool
    ) {
        let current = refresh()
        if PermissionOnboardingPolicy.shouldSilentlyMarkCompleted(
            completed: completed,
            snapshot: current,
            isHeadlessCheck: isHeadlessMode,
            migrationBlocking: migrationBlocking,
            hasStartupError: hasStartupError
        ) {
            onOnboardingCompleted?()
            return
        }
        guard PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: completed,
            snapshot: current,
            isHeadlessCheck: isHeadlessMode,
            migrationBlocking: migrationBlocking,
            hasStartupError: hasStartupError
        ) else {
            return
        }
        present(PermissionPromptRequest(kind: .onboarding(manual: false)), preferInWindow: true)
    }

    /// Manually opens the initialization permission modal (e.g. from Settings → Permissions).
    func presentOnboarding(manual: Bool = true) {
        _ = refresh()
        present(PermissionPromptRequest(kind: .onboarding(manual: manual)), preferInWindow: true)
    }

    /// Checks whether all permissions required by `context` are currently granted.
    /// - If granted: runs `onAlreadyGranted` immediately and returns `true`.
    /// - If missing: presents the contextual permission modal (in the main window
    ///   when visible, or as a standalone centered dialog otherwise), runs
    ///   `onGrantedLater` once granted, and returns `false`.
    @discardableResult
    func ensurePermissions(
        _ context: PermissionPromptContext,
        preferInWindow: Bool = true,
        onAlreadyGranted: (() -> Void)? = nil,
        onGrantedLater: (() -> Void)? = nil
    ) -> Bool {
        let current = refresh()
        if current.missing(in: context.permissions).isEmpty {
            onAlreadyGranted?()
            return true
        }
        guard !isHeadlessMode else { return false }
        pendingGrantedAction = onGrantedLater
        present(
            PermissionPromptRequest(kind: .contextual(context)),
            preferInWindow: preferInWindow
        )
        return false
    }

    func dismissActivePrompt(markOnboardingCompleted: Bool) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        pendingGrantedAction = nil
        lastNotice = nil
        let wasOnboarding = activeRequest?.isOnboarding == true
        inWindowRequest = nil
        standaloneRequest = nil
        closeStandaloneWindow()
        guideController.closePanel(returnToPreviousApp: false)
        reconcileLivePolling()

        if markOnboardingCompleted || wasOnboarding {
            onOnboardingCompleted?()
        }
    }

    // MARK: - Unified PermissionFlow Authorization Action

    func requestPermission(
        _ permission: DeskFusePermission,
        sourceFrameInScreen: CGRect? = PermissionFlowGuideController.currentClickSourceFrameInScreen()
    ) {
        lastNotice = nil
        if let customAuthorizeHandler {
            if permission.mayRequireRelaunch {
                attemptedRelaunchSensitive.insert(permission)
            }
            customAuthorizeHandler(permission, sourceFrameInScreen)
            return
        }

        let currentStatus = refresh()[permission]
        switch permission {
        case .accessibility:
            // Register DeskFuse in System Settings' Accessibility list so users can toggle it directly.
            let promptOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if AXIsProcessTrustedWithOptions(promptOptions) {
                refreshLive(probeFreshTCC: true)
                return
            }
            attemptedRelaunchSensitive.insert(.accessibility)
            guideController.authorize(.accessibility, sourceFrameInScreen: sourceFrameInScreen)

        case .inputMonitoring:
            if CGRequestListenEventAccess() {
                refreshLive(probeFreshTCC: true)
                return
            }
            attemptedRelaunchSensitive.insert(.inputMonitoring)
            guideController.authorize(.inputMonitoring, sourceFrameInScreen: sourceFrameInScreen)

        case .screenRecording:
            if CGRequestScreenCaptureAccess() {
                ScreenCaptureAccessState.markLiveVerified(true)
                refreshLive(probeFreshTCC: true)
                return
            }
            attemptedRelaunchSensitive.insert(.screenRecording)
            guideController.authorize(.screenRecording, sourceFrameInScreen: sourceFrameInScreen)

        case .microphone:
            if currentStatus == .notDetermined {
                guard !requestingPermissions.contains(.microphone) else { return }
                requestingPermissions.insert(.microphone)
                Task { @MainActor [weak self] in
                    defer { self?.requestingPermissions.remove(.microphone) }
                    let result = await NativeAudioCapture.requestMicrophonePermission()
                    self?.refresh()
                    if result != .authorized {
                        self?.guideController.authorize(.microphone, sourceFrameInScreen: sourceFrameInScreen)
                    }
                }
            } else {
                guideController.authorize(.microphone, sourceFrameInScreen: sourceFrameInScreen)
            }

        case .location:
            if currentStatus == .notDetermined {
                if !wifiObserver.authorize() {
                    lastNotice = "未能打开系统设置，请手动前往“隐私与安全性 → 定位服务”允许 DeskFuse。"
                }
                refresh()
            } else {
                guideController.authorize(.location, sourceFrameInScreen: sourceFrameInScreen)
            }
        }
    }

    func relaunchApp() {
        guard canRelaunchApp() else { return }
        guideController.closePanel(returnToPreviousApp: false)
        closeStandaloneWindow()
        onRelaunchRequested()
    }

    func syncAppearance(_ appearance: NSAppearance?) {
        currentAppearance = appearance
        guideController.syncAppearance(appearance)
        standaloneController?.window?.appearance = appearance
    }

    func teardown() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        livePollTask?.cancel()
        livePollTask = nil
        liveProbeTask?.cancel()
        liveProbeTask = nil
        pendingGrantedAction = nil
        inWindowRequest = nil
        standaloneRequest = nil
        guideController.closePanel(returnToPreviousApp: false)
        closeStandaloneWindow()
    }

    // MARK: - Presentation Routing

    private func present(_ request: PermissionPromptRequest, preferInWindow: Bool) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        lastNotice = nil

        if preferInWindow && isMainWindowVisible() {
            closeStandaloneWindow()
            standaloneRequest = nil
            inWindowRequest = request
        } else {
            inWindowRequest = nil
            standaloneRequest = request
            showStandaloneWindow(for: request)
        }
        reconcileLivePolling()
    }

    private func showStandaloneWindow(for request: PermissionPromptRequest) {
        guard !isHeadlessMode else { return }
        if standaloneController == nil {
            let controller = PermissionPromptWindowController(coordinator: self)
            controller.didClose = { [weak self] in
                guard let self else { return }
                let wasOnboarding = self.standaloneRequest?.isOnboarding == true
                self.standaloneRequest = nil
                self.pendingGrantedAction = nil
                self.guideController.closePanel(returnToPreviousApp: false)
                self.standaloneController = nil
                self.reconcileLivePolling()
                if wasOnboarding {
                    self.onOnboardingCompleted?()
                }
            }
            standaloneController = controller
        }
        standaloneController?.present(appearance: currentAppearance ?? NSApp.appearance)
    }

    private func closeStandaloneWindow() {
        guard let controller = standaloneController else { return }
        standaloneController = nil
        controller.didClose = nil
        controller.close()
    }
}
