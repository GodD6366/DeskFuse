import AppKit
import ApplicationServices
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

extension DevicesModel {
    static let screenLayoutChangedMessage = "屏幕布局已变化，已回到本机。请重新选择要控制的屏幕。"
    func controlSourceChanged(_ session: DevicesPeerSession, source: NativeInputController) {
        guard controlSession === session, session.inputSource === source else { return }
        let previousPhase = inputPhase
        inputPhase = source.phase
        switch source.phase {
        case .releasing, .idle, .closed:
            // A revocation can clear inputCapture before its queued stop
            // callback runs. Retire this held gesture while we still own it.
            if let id = fileDragSource.dragID, !fileDragSource.hasReleased {
                DFLog.fileDrag(.source, id, "lease-ended-held",
                               "phase=\(source.phase.rawValue) revoked=\(source.revocation?.rawValue ?? "none")")
                fileDragSource.controlEnded()
            }
            mouseHardware.stopInputDiversion()
        case .requesting, .granted, .controlling:
            break
        }
        switch source.phase {
        case .requesting: inputStatus = "正在请求对端允许控制…"
        case .granted: inputStatus = "对端已授予控制，正在准备本机捕获…"
        case .releasing: inputStatus = "已停止捕获，正在等待对端释放确认"
        case .idle:
            if source.denial == nil { inputStatus = "已返回本机" }
            completeBoundaryReturn()
            boundaryCooldown = NativePairingClock.milliseconds + ScreenLayoutLimits.returnRecrossGuardMilliseconds
        case .closed: inputStatus = "控制已停止"
        case .controlling: break
        }
        if let deadline = source.captureDeadline {
            inputCapture?.buffer.updateDeadline(deadline, now: NativePairingClock.milliseconds)
        } else if source.phase != .requesting, source.phase != .granted {
            // While the lease is pending, capture runs ahead on its own short deadline.
            inputCapture?.stop()
        }
        if previousPhase != source.phase {
            // The first offer can precede the receiver's scene selection.
            // Permit one repair per revision when this pair starts sharing.
            if source.phase == .controlling, freeHandoffEnabled, let layout = routingLayout,
               routingLayoutScene == currentInputSceneKey {
                session.allowScreenLayoutReply(scene: currentInputSceneKey, revision: layout.revision)
            }
            DFLog.info("input", "\(session.logTag) controller \(previousPhase.rawValue)→\(source.phase.rawValue) "
                + "captureActive=\(inputCapture?.buffer.isActive == true) starting=\(startingInput) switching=\(switchingInput) "
                + "denial=\(source.denial.map { String(describing: $0) } ?? "none") "
                + "revocation=\(source.revocation?.rawValue ?? "none") failed=\(source.failure != nil)")
        }
        if let failure = source.failure {
            diagnosticError = failure
            inputError = failure == InputControllerError.expired.rawValue
                ? Self.inputFailureMessage(InputControllerError.expired)
                : "键鼠控制已停止。请检查连接和对端授权后重试。"
        } else if let denied = source.denial {
            inputError = Self.denialMessage(denied)
        } else if source.revocation == .secureInput {
            inputError = "对端因安全输入结束了本次控制，设备仍已连接。请更新对方的 DeskFuse，或在关闭密码框后重新开始控制。"
        } else if source.revocation == .permissionRevoked {
            inputError = "对端已停止键鼠控制，请恢复对端的辅助功能/输入监控授权后重新开始控制。"
        }
        if (source.phase == .idle || source.phase == .closed), !startingInput, !switchingInput {
            controlSession = nil
            inputCapture?.stop(); inputCapture = nil
            if inputStackOwner == .control(session.id) { inputStackOwner = nil }
            Task { await releaseInputStackIfIdle() }
            tickInputEnvironment()
        }
    }

    func persistLegacyScreenLayout(_ session: DevicesPeerSession) {
        guard !restoringScreenLayout, !inputLocalDisplayID.isEmpty, !session.inputRemoteDisplayID.isEmpty else { return }
        runtime?.saveScreenLayout(
            peer: session.peer.deviceID,
            layout: PeerScreenLayout(
                localDisplayID: inputLocalDisplayID,
                remoteDisplayID: session.inputRemoteDisplayID,
                side: session.remoteScreenSide
            )
        )
        if !inputControlling, !startingInput, activeLayoutDisplay == nil, activeBoundary == nil {
            loadScreenLayout()
        }
    }

    var arbitraryLayoutStore: ScreenLayoutStore {
        arbitraryLayoutStore(for: currentInputSceneKey)
    }

    func arbitraryLayoutStore(for sceneKey: InputSceneKey) -> ScreenLayoutStore {
        // All reads and writes for one scene share the same serial store.
        if let store = layoutStores[sceneKey] { return store }
        let store = NativeScreenLayout.store(
            directory: directory.appendingPathComponent("ScreenLayouts", isDirectory: true),
            sceneKey: sceneKey
        )
        layoutStores[sceneKey] = store
        return store
    }

    func currentInputPeerContexts(for engine: InputEnvironmentEngine? = nil) -> [String: PeerLinkContext] {
        let resolvedEngine = engine ?? inputEnvironmentEngine
        let sceneStorageKey = resolvedEngine?.effectiveSceneKey.storageKey
            ?? resolvedEngine?.observedSSID
            ?? currentInputSceneStorageKey
        var contexts: [String: PeerLinkContext] = [:]
        for session in sessions where session.mainActive {
            let fp = session.peer.deviceID.fingerprint
            let included: Bool
            if let sceneStorageKey {
                included = runtime?.preferences.screenIncludedPeers(forSceneKey: sceneStorageKey)?.contains(fp) == true
            } else {
                included = runtime?.preferences.isPeerIncludedInScreenLayout(fp) == true
            }
            contexts[fp] = PeerLinkContext(
                locality: session.inputPeerLinkLocality,
                includedInCurrentScene: included
            )
        }
        return contexts
    }

    func initializeInputEnvironment(localDevice: DeviceID) {
        let prefs = runtime?.preferences ?? NativePreferences()
        var engine = InputEnvironmentEngine(
            localDevice: localDevice.fingerprint,
            localControllerEnabled: prefs.inputControllerEnabled,
            localClaimedAtMs: prefs.inputControllerClaimedAtMs,
            rules: prefs.inputWifiControllerRules
        )
        let observer = wifiEnvironmentObserver ?? NativeWifiEnvironmentObserver()
        wifiEnvironmentObserver = observer
        wifiPermissionState = observer.permissionState
        engine.observeLocalSSID(observer.observedSSID)
        inputEnvironmentEngine = engine

        observer.onUpdate = { [weak self] ssid, permission in
            guard let self, !self.stopping else { return }
            self.wifiPermissionState = permission
            self.inputEnvironmentEngine?.observeLocalSSID(ssid)
            self.tickInputEnvironment(broadcastNow: true)
        }
        observer.start()

        inputEnvironmentTickTask?.cancel()
        inputEnvironmentTickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !self.stopping, !Task.isCancelled else { return }
                self.gameMonitor?.refresh()
                // Keep a pre-press generation even after the pointer has rested
                // on a Finder item. The down callback can run after Finder writes.
                if self.boundaryMonitor != nil, self.sharesLocalMouse, !self.inputEmergencyPaused,
                   !self.inputControlling, !self.startingInput, self.receiveOwner == nil {
                    self.fileDragSource.observeIdle()
                }
                self.tickInputEnvironment(broadcastNow: false)
            }
        }
        tickInputEnvironment(broadcastNow: true)
    }

    func sendCurrentInputEnvironment(to session: DevicesPeerSession) {
        guard session.mainActive, session.inputEnvironmentAvailable,
              let message = inputEnvironmentEngine?.presenceMessage() else { return }
        session.sendInputEnvironment(message)
    }

    func receiveInputEnvironment(_ message: InputLeaseWireMessage, from session: DevicesPeerSession) {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        let trusted = Set(peers.map(\.deviceID.fingerprint))
        let peerFP = session.peer.deviceID.fingerprint
        let nowMs = NativePairingClock.milliseconds
        let wallMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
        switch message {
        case let .controllerPresence(isController, ssid, preferred, claimedAtMs, receiverPaused):
            let contexts = currentInputPeerContexts(for: engine)
            let context = contexts[peerFP]
            engine.receivePresence(
                from: peerFP,
                isController: isController,
                ssid: ssid,
                preferred: preferred,
                claimedAtMs: claimedAtMs,
                receiverPaused: receiverPaused,
                nowMs: nowMs,
                trustedPeers: trusted,
                locality: context?.locality ?? session.inputPeerLinkLocality,
                includedInCurrentScene: context?.includedInCurrentScene ?? false
            )
            inputEnvironmentEngine = engine
            tickInputEnvironment(broadcastNow: false)
        case let .controllerSelection(controller, ssid, remember):
            engine.receiveSelection(
                from: peerFP,
                controller: controller,
                ssid: ssid,
                remember: remember,
                trustedPeers: trusted,
                wallClockMs: wallMs
            )
            inputEnvironmentEngine = engine
            tickInputEnvironment(broadcastNow: true)
        case let .forgetControllerEnvironment(ssid):
            engine.receiveForgetEnvironment(from: peerFP, ssid: ssid, trustedPeers: trusted)
            inputEnvironmentEngine = engine
            tickInputEnvironment(broadcastNow: true)
        default:
            break
        }
    }

    var groupPauseEnabled: Bool { runtime?.preferences.groupPauseEnabled == true }
    var inputEmergencyPaused: Bool { runtime?.preferences.inputEmergencyPaused == true }
    var inputSharingPaused: Bool { inputEmergencyPaused || (gameActive && connectionBlocks.isEmpty) }

    private func canControlInput(on session: DevicesPeerSession) -> Bool {
        !inputSharingPaused && inputEnvironment?.peerReceiverPaused.contains(session.id.fingerprint) != true
    }

    func setGroupPauseEnabled(_ enabled: Bool) {
        runtime?.updatePreferences { $0.groupPauseEnabled = enabled }
        objectWillChange.send()
        syncGroupPauseKey()
    }

    private func isSharingInput(with session: DevicesPeerSession) -> Bool {
        let peer = session.id.fingerprint
        guard session.inputAvailable, session.inputEnvironmentAvailable,
              session.inputPeerLinkLocality != .remoteTunnel, !session.isLockScreenConnection,
              let environment = inputEnvironment, !environment.pendingTransition,
              environment.sameDeskPeers.contains(peer) else { return false }
        return receiveOwner === session || controlSession === session ||
            environment.controlledByPeer == peer ||
            (isPeerIncludedInScreenLayout(peer) && (environment.canConfigureLayout || environment.controlledByPeer != nil))
    }

    func syncGroupPauseKey() {
        guard !stopping, groupPauseEnabled, !inputEmergencyPaused, connectionBlocks.isEmpty,
              runtime?.preferences.isFeatureEnabled(.input) == true,
              sessions.contains(where: { isSharingInput(with: $0) }) else {
            groupPauseKey.stop()
            return
        }
        groupPauseKey.start { [weak self] in self?.pauseInputGroup(from: nil) }
    }

    func pauseInputGroup(from sender: DevicesPeerSession?) {
        guard !stopping, groupPauseEnabled, !inputEmergencyPaused, connectionBlocks.isEmpty,
              runtime?.preferences.isFeatureEnabled(.input) == true else { return }
        let shared = sessions.filter { isSharingInput(with: $0) }
        guard !shared.isEmpty else { return }
        if let sender {
            guard sender.groupPauseAvailable, shared.contains(where: { $0 === sender }) else { return }
        } else {
            // Only a physical hold originates a broadcast. Never relay a received command.
            for peer in shared where peer.groupPauseAvailable { peer.sendGroupPause() }
        }
        runtime?.updatePreferences { $0.inputEmergencyPaused = true }
        groupPauseKey.stop()
        stopFreeHandoffMonitor()
        for peer in sessions {
            peer.cancelOutgoingDragsForPause()
            peer.cancelIncomingDragForPause()
        }
        stopInput()
        objectWillChange.send()
        tickInputEnvironment(broadcastNow: true)
    }

    func resumeInputLocally() {
        guard inputEmergencyPaused, connectionBlocks.isEmpty else { return }
        runtime?.updatePreferences { $0.inputEmergencyPaused = false }
        objectWillChange.send()
        if showsInputLayout { loadScreenLayout() }
        tickInputEnvironment(broadcastNow: true)
    }

    var sharesLocalKeyboard: Bool { runtime?.preferences.shareLocalKeyboard != false }
    var sharesLocalMouse: Bool { runtime?.preferences.shareLocalMouse != false }
    var canChangeLocalInput: Bool {
        !startingInput && !switchingInput && !sessions.contains(where: { $0.isReceivingFileDrag || $0.hasHeldFileDrag })
    }

    func setLocalInputSharing(keyboard: Bool, mouse: Bool) {
        guard canChangeLocalInput, keyboard != sharesLocalKeyboard || mouse != sharesLocalMouse else { return }
        // Stop the lease (including held keys/buttons) before changing the capture mask.
        if controlSession != nil { endInputControl() }
        if !mouse && screenCrossing { setScreenCrossing(false) }
        runtime?.updatePreferences {
            $0.shareLocalKeyboard = keyboard
            $0.shareLocalMouse = mouse
        }
        objectWillChange.send()
        syncFreeHandoffMonitor()
        if mouse { autoEnableCrossingIfReady() }
    }

    var freeHandoffEnabled: Bool { runtime?.preferences.inputFreeHandoff == true }

    func setFreeHandoffEnabled(_ enabled: Bool) {
        runtime?.updatePreferences { $0.inputFreeHandoff = enabled }
        objectWillChange.send()
        if enabled, !inputControlling { loadScreenLayout() }
        syncFreeHandoffMonitor()
    }

    private func isLocalDeskTarget(_ peer: DevicesPeerSession) -> Bool {
        let id = peer.id.fingerprint
        guard let env = inputEnvironment, !env.pendingTransition, !env.receiverPausedByUser,
              env.sameDeskPeers.contains(id), !env.peerReceiverPaused.contains(id),
              !peer.isLockScreenConnection, peer.inputPeerLinkLocality != .remoteTunnel,
              peer.inputAvailable, !peer.inputRemoteDisplays.isEmpty else { return false }
        return peers.contains(where: { $0.deviceID == peer.id })
    }

    /// First use on a receiver may have only a controller-supplied layout.
    /// Never reinstate an explicitly removed peer or a peer from a different desk.
    private var handoffPeer: DevicesPeerSession? {
        guard !stopping, !inputSharingPaused, freeHandoffEnabled, sharesLocalKeyboard || sharesLocalMouse, connectionBlocks.isEmpty, !DFDeveloper.enabled,
              runtime?.preferences.isFeatureEnabled(.input) == true,
              let env = inputEnvironment, !env.canConfigureLayout, !env.pendingTransition,
              !env.receiverPausedByUser, controlSession == nil, !startingInput, !switchingInput,
              inputCleanup == nil else { return nil }
        return sessions.first { peer in
            let id = peer.peer.deviceID.fingerprint
            guard peer.inputEnvironmentAvailable, isLocalDeskTarget(peer),
                  receiveOwner == nil || receiveOwner === peer
            else { return false }
            if isPeerIncludedInScreenLayout(id) { return true }
            guard implicitLayoutPeer == id else { return false }
            return receiveOwner === peer || (routingLayoutScene == env.sceneKey &&
                routingLayout?.displays.contains(where: { $0.deviceFingerprint == id }) == true)
        }
    }

    /// Only preview a seam already supplied by the current same-desk controller.
    /// Neither a connection nor a saved preference alone grants layout membership.
    var temporaryHandoffNeighbor: DevicesPeerSession? {
        guard !screenCrossing, freeHandoffEnabled, let id = inputEnvironment?.controlledByPeer,
              !isPeerIncludedInScreenLayout(id), routingLayoutScene == currentInputSceneKey,
              let layout = routingLayout, let peer = handoffPeer, peer.id.fingerprint == id,
              layout.allSeams().contains(where: { seam in
                  seam.source.deviceFingerprint == layout.localDevice && seam.target.deviceFingerprint == id &&
                  inputLocalDisplays.contains(where: { $0.id == seam.source.displayID }) &&
                  peer.inputRemoteDisplays.contains(where: { $0.id == seam.target.displayID })
              }) else { return nil }
        return peer
    }

    func stopFreeHandoffMonitor() {
        if let freeHandoffMonitor { NSEvent.removeMonitor(freeHandoffMonitor) }
        freeHandoffMonitor = nil
        if !screenCrossing { stopBoundaryMonitor() }
    }

    func syncFreeHandoffMonitor() {
        guard handoffPeer != nil else { stopFreeHandoffMonitor(); return }
        // Listen for a physical edge hit without arming capture or reserving the input stack.
        // Reuse this feed after election so the sample that crossed the seam is not lost.
        let permissions = MacInputEnvironment.cached()
        if sharesLocalMouse, permissions.accessibilityTrusted, permissions.listenAccess {
            if boundaryMonitor == nil { startBoundaryMonitor() }
        } else if !screenCrossing {
            stopBoundaryMonitor()
        }
        guard freeHandoffMonitor == nil else { return }
        // Global only: interacting with DeskFuse's own pause/settings controls
        // must never take over the desk. No key values or text are retained.
        freeHandoffMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let cg = event.cgEvent,
                      !MacSyntheticInput.isSynthetic(userData: cg.getIntegerValueField(.eventSourceUserData),
                                                     sourcePID: cg.getIntegerValueField(.eventSourceUnixProcessID)),
                      (event.type == .keyDown ? self.sharesLocalKeyboard : self.sharesLocalMouse),
                      event.type != .keyDown || (!event.isARepeat && (!self.groupPauseEnabled || event.keyCode != 53)),
                      event.type != .scrollWheel || event.momentumPhase.isEmpty
                else { return }
                if event.type == .leftMouseDown, !self.inputControlling, !self.inputEmergencyPaused {
                    // This independent AppKit delivery can arrive after the tap's
                    // down callback ran too early to observe the physical button.
                    self.fileDragSource.observePress(CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown))
                }
                self.takeOverForLocalInput()
            }
        }
    }

    @discardableResult
    private func takeOverForLocalInput(toward target: DevicesPeerSession? = nil) -> Bool {
        gameMonitor?.refresh()
        guard let peer = handoffPeer, receiveOwner?.canYieldToLocalInput != false,
              !fileDragSource.isActive, canChangeLocalInput,
              MacInputEnvironment.cached().accessibilityTrusted, MacInputEnvironment.cached().listenAccess
        else { return false }
        if let target {
            guard isLocalDeskTarget(target), target.inputEnvironmentAvailable,
                  target === peer || isPeerIncludedInScreenLayout(target.id.fingerprint) else { return false }
        }
        let id = peer.id.fingerprint
        if !isPeerIncludedInScreenLayout(id) { addPeerToScreenLayout(id) }
        guard isPeerIncludedInScreenLayout(id) else { return false }
        enableAsInputController(rememberSelection: false)
        guard canConfigureInputLayout, receiveOwner == nil else { return false }
        // Taking over changes input ownership, never the saved layout revision.
        return true
    }

    func selectSharedKeyboardTarget(_ peer: DevicesPeerSession) async {
        guard sharesLocalKeyboard, !sharesLocalMouse, canChangeLocalInput,
              isPeerIncludedInScreenLayout(peer.id.fingerprint),
              !freeHandoffEnabled || isLocalDeskTarget(peer),
              canConfigureInputLayout || takeOverForLocalInput(toward: peer) else { return }
        await beginInputControl(session: peer)
    }

    func enableAsInputController(rememberSelection: Bool = true) {
        guard !stopping, !inputEmergencyPaused, var engine = inputEnvironmentEngine else { return }
        inputError = nil
        // Immediately drop any incoming control before taking over as controller.
        if let owner = receiveOwner {
            owner.revokeInputTarget()
            releaseReceiveOwner(owner)
        }
        for session in sessions where session.inputReceiving {
            try? session.setInputTargetAllowed(false)
        }
        let trusted = Set(peers.map(\.deviceID.fingerprint))
        let connected = Set(sessions.filter(\.mainActive).map(\.peer.deviceID.fingerprint))
        let contexts = currentInputPeerContexts(for: engine)
        let nowMs = NativePairingClock.milliseconds
        let wallMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
        let outgoing = engine.enableLocalController(
            wallClockMs: wallMs,
            nowMs: nowMs,
            trustedPeers: trusted,
            connectedPeers: connected,
            activeIncomingPeer: nil,
            isActivelyControlling: inputControlling,
            peerContexts: contexts,
            rememberSelection: rememberSelection
        )
        let sameDesk = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected).sameDeskPeers
        inputEnvironmentEngine = engine
        for message in outgoing {
            broadcastInputEnvironment(message, sameDeskPeers: sameDesk)
        }
        tickInputEnvironment(broadcastNow: true)
    }

    func stopAsInputController() {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        // Explicit stop must survive the user's next click.
        if freeHandoffEnabled { setFreeHandoffEnabled(false) }
        inputError = nil
        if screenCrossing || controlSession != nil || activeBoundary != nil || activeLayoutDisplay != nil {
            setScreenCrossing(false)
        }
        let trusted = Set(peers.map(\.deviceID.fingerprint))
        let connected = Set(sessions.filter(\.mainActive).map(\.peer.deviceID.fingerprint))
        let contexts = currentInputPeerContexts(for: engine)
        let activeIncoming = receiveOwner?.peer.deviceID.fingerprint
        let nowMs = NativePairingClock.milliseconds
        let outgoing = engine.stopLocalController(
            nowMs: nowMs,
            trustedPeers: trusted,
            connectedPeers: connected,
            activeIncomingPeer: activeIncoming,
            isActivelyControlling: false,
            peerContexts: contexts
        )
        let sameDesk = engine.snapshot(activeIncomingPeer: activeIncoming, connectedPeers: connected).sameDeskPeers
        inputEnvironmentEngine = engine
        for message in outgoing {
            broadcastInputEnvironment(message, sameDeskPeers: sameDesk)
        }
        tickInputEnvironment(broadcastNow: true)
    }

    func closeIncomingInputControl() {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        inputError = nil
        let activeController = receiveOwner?.peer.deviceID.fingerprint ?? inputEnvironment?.controlledByPeer
        for session in sessions where session.inputReceiving {
            try? session.setInputTargetAllowed(false)
        }
        if let owner = receiveOwner {
            owner.revokeInputTarget()
            releaseReceiveOwner(owner)
        }
        let presence = engine.closeIncomingControl(currentController: activeController)
        inputEnvironmentEngine = engine
        broadcastInputEnvironment(presence)
        tickInputEnvironment(broadcastNow: true)
    }

    func resumeIncomingInputControl() {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        inputError = nil
        let presence = engine.resumeIncomingControl()
        inputEnvironmentEngine = engine
        broadcastInputEnvironment(presence)
        tickInputEnvironment(broadcastNow: true)
    }

    func forgetWifiControllerRule(ssid: String) {
        forgetSceneControllerRule(storageKey: ssid)
    }

    func forgetSceneControllerRule(storageKey: String) {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        guard InputSharingEnvironmentRules.isValidSceneStorageKey(storageKey) else { return }
        let message = engine.forgetRule(ssid: storageKey)
        let sameDesk = inputEnvironment?.sameDeskPeers ?? []
        inputEnvironmentEngine = engine
        if let message {
            broadcastInputEnvironment(message, sameDeskPeers: sameDesk)
        }
        tickInputEnvironment(broadcastNow: true)
    }

    func authorizeWifiPermission() {
        let observer = wifiEnvironmentObserver ?? NativeWifiEnvironmentObserver()
        wifiEnvironmentObserver = observer
        if !observer.authorize() {
            inputError = "无法打开定位服务设置，请在系统设置 → 隐私与安全性 → 定位服务中为 DeskFuse 授权。"
        }
        wifiPermissionState = observer.permissionState
    }

    private func broadcastInputEnvironment(_ message: InputLeaseWireMessage, sameDeskPeers: Set<String>? = nil) {
        switch message {
        case .controllerPresence:
            for session in sessions where session.mainActive && session.inputEnvironmentAvailable {
                session.sendInputEnvironment(message)
            }
        case .controllerSelection, .forgetControllerEnvironment:
            let targets = sameDeskPeers ?? inputEnvironment?.sameDeskPeers ?? []
            for session in sessions where session.mainActive && session.inputEnvironmentAvailable {
                guard targets.contains(session.peer.deviceID.fingerprint) else { continue }
                session.sendInputEnvironment(message)
            }
        default:
            for session in sessions where session.mainActive && session.inputEnvironmentAvailable {
                session.sendInputEnvironment(message)
            }
        }
    }

    private func logRole(_ role: InputLocalRoleState) -> String {
        switch role {
        case .activeController: "activeController"
        case .waitingForController: "waitingForController"
        case .controllerSuspended: "controllerSuspended"
        case let .controlled(id): "controlled(\(sessionForFingerprint(id)?.logTag ?? "offline"))"
        case let .controlledPaused(id): "controlledPaused(\(sessionForFingerprint(id)?.logTag ?? "offline"))"
        }
    }

    func tickInputEnvironment(broadcastNow: Bool = false) {
        guard !stopping, var engine = inputEnvironmentEngine else { return }
        let nowMs = NativePairingClock.milliseconds
        let trusted = Set(peers.map(\.deviceID.fingerprint))
        let connected = Set(sessions.filter(\.mainActive).map(\.peer.deviceID.fingerprint))
        let contexts = currentInputPeerContexts(for: engine)
        let activeIncoming = receiveOwner?.peer.deviceID.fingerprint
        let controlling = inputControlling

        let previousCanConfigure = inputEnvironment?.canConfigureLayout ?? false
        let previousSceneKey = inputEnvironment?.sceneKey
        let previousDeskPeers = inputEnvironment?.sameDeskPeers ?? []

        engine.tick(
            nowMs: nowMs,
            trustedPeers: trusted,
            connectedPeers: connected,
            activeIncomingPeer: activeIncoming,
            isActivelyControlling: controlling,
            peerContexts: contexts
        )
        let shouldReloadLayout = engine.consumeLayoutPending(
            activeIncomingPeer: activeIncoming,
            connectedPeers: connected,
            isActivelyControlling: controlling
        )
        let next = engine.snapshot(activeIncomingPeer: activeIncoming, connectedPeers: connected)

        if engine.consumePreferencesDirty(), let runtime {
            var prefs = runtime.preferences
            let changed = prefs.inputControllerEnabled != engine.localControllerEnabled
                || prefs.inputControllerClaimedAtMs != engine.localClaimedAtMs
                || prefs.inputWifiControllerRules != engine.rules
            if changed {
                prefs.inputControllerEnabled = engine.localControllerEnabled
                prefs.inputControllerClaimedAtMs = engine.localClaimedAtMs
                prefs.inputWifiControllerRules = engine.rules
                runtime.updatePreferences(prefs)
            }
        }
        inputEnvironmentEngine = engine

        if inputEnvironment != next {
            if inputEnvironment?.roleState != next.roleState {
                let sceneKind = next.effectiveSSID != nil ? "wifi" : (next.sceneKey.storageKey != nil ? "tb" : "default")
                let previous = inputEnvironment.map { logRole($0.roleState) } ?? "none"
                DFLog.info("input", "role \(previous)→\(logRole(next.roleState)) scene=\(sceneKind) conflict=\(next.conflict) "
                    + "paused=\(next.receiverPausedByUser) pending=\(next.pendingTransition) connected=\(connected.count) crossing=\(screenCrossing)")
            }
            inputEnvironment = next
            pointerControls.selectScene(next.sceneKey)
        }

        syncGroupPauseKey()
        sharedShelf.reconcile()

        // Targets may arrive before presence establishes same-desk membership.
        // In that order the first composition could have filtered out this peer.
        let joinedLayout = freeHandoffEnabled && !next.pendingTransition &&
            next.sameDeskPeers.subtracting(previousDeskPeers).contains { id in
                isPeerIncludedInScreenLayout(id) && sessionForFingerprint(id)?.inputRemoteDisplays.isEmpty == false
            }

        // Enforce strict controller vs controlled separation.
        if next.canConfigureLayout {
            for session in sessions where session.inputReceiving {
                try? session.setInputTargetAllowed(false)
            }
            if let owner = receiveOwner {
                owner.revokeInputTarget()
                releaseReceiveOwner(owner)
            }
            if shouldReloadLayout || !previousCanConfigure || previousSceneKey != next.sceneKey || joinedLayout {
                loadScreenLayout()
            }
            autoEnableCrossingIfReady()
        } else {
            if screenCrossing || controlSession != nil || activeBoundary != nil || activeLayoutDisplay != nil {
                setScreenCrossing(false)
            }
            if let layoutController {
                layoutController.close()
                self.layoutController = nil
            }
            if freeHandoffEnabled, !next.pendingTransition, previousSceneKey != next.sceneKey || joinedLayout {
                loadScreenLayout()
            }
            for session in sessions where session.mainActive {
                let allow = shouldAllowIncomingInput(from: session, roleState: next.roleState)
                if session.inputReceiving != allow {
                    try? session.setInputTargetAllowed(allow)
                }
            }
        }

        syncFreeHandoffMonitor()
        if broadcastNow || nowMs >= lastInputEnvironmentBroadcastMs + 2_000 || lastInputEnvironmentBroadcastMs == 0 {
            lastInputEnvironmentBroadcastMs = nowMs
            broadcastInputEnvironment(engine.presenceMessage())
        }
        synchronizeScreenLayouts()
    }

    func loadScreenLayout(present: Bool = false) {
        layoutLoad?.cancel()
        layoutLoad = nil
        guard identity != nil, !inputLocalDisplays.isEmpty else { return }
        if present, !canConfigureInputLayout { return }
        let sceneKey = currentInputSceneKey
        let store = arbitraryLayoutStore(for: sceneKey)
        let fallbackStore = sceneKey != .defaultScene ? arbitraryLayoutStore(for: .defaultScene) : nil
        let localDisplays = inputLocalDisplays
        let preferred = primaryScreenSession
        var includedPeerSet = Set(includedScreenPeers.map(\.deviceID.fingerprint))
        if let neighbor = implicitLayoutPeer { includedPeerSet.insert(neighbor) }
        var layoutPeers: [ScreenLayoutPeerDisplays] = []
        for session in onlineIncludedScreenSessions where !session.inputRemoteDisplays.isEmpty {
            if let peer = try? ScreenLayoutPeerDisplays(device: session.peer.deviceID, displays: session.inputRemoteDisplays) {
                layoutPeers.append(peer)
            }
        }
        if let preferred, let index = layoutPeers.firstIndex(where: { $0.device.fingerprint == preferred.peer.deviceID.fingerprint }) {
            layoutPeers.insert(layoutPeers.remove(at: index), at: 0)
        }
        var deviceNames: [String: String] = [:]
        if let identity { deviceNames[identity.deviceID.fingerprint] = "本机" }
        for peer in self.peers { deviceNames[peer.deviceID.fingerprint] = peer.name }
        for session in sessions where session.mainActive {
            deviceNames[session.peer.deviceID.fingerprint] = session.peer.name
        }
        layoutLoad = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.layoutLoad = nil
                    self?.synchronizeScreenLayouts()
                }
            }
            do {
                let wifiSaved = try await store.load()
                let rawSaved: ScreenLayout?
                if let wifiSaved {
                    rawSaved = wifiSaved
                } else if let fallbackStore {
                    rawSaved = try? await fallbackStore.load()
                } else {
                    rawSaved = nil
                }
                let saved = rawSaved.flatMap { try? $0.filteringPeers(includedPeerSet) }
                guard !Task.isCancelled, let self, let identity = self.identity, self.currentInputSceneKey == sceneKey else { return }
                let composed = try NativeScreenLayout.compose(
                    localDevice: identity.deviceID,
                    localDisplays: localDisplays,
                    peers: layoutPeers,
                    saved: saved,
                    preferredSide: preferred?.remoteScreenSide
                )
                // Rebuilding a topology is not an edit. A default-scene fallback is only
                // a seed and must never outrank explicit edits in a new scene.
                let layout = try composed.updatingDisplays(composed.displays, revision: wifiSaved?.revision ?? 1)
                if let previous = self.routingLayout, self.layoutHistoryScene == self.currentInputSceneKey,
                   self.layoutHistoryRevision == previous.revision, previous.displays == layout.displays {
                    self.layoutHistoryRevision = layout.revision
                } else {
                    self.layoutUndo.removeAll()
                    self.layoutRedo.removeAll()
                    self.layoutHistoryRevision = nil
                }
                self.routingLayoutScene = sceneKey
                self.routingLayout = layout
                self.usesArbitraryScreenLayout = saved != nil
                if saved != nil { self.alignLegacyScreenSides(layout) }
                let unavailable = self.unavailableLayoutDisplays(layout)
                if present, self.canConfigureInputLayout {
                    self.setScreenCrossing(false)
                    let controller = ScreenLayoutWindowController(
                        store: store,
                        layout: layout,
                        unavailable: unavailable,
                        deviceNames: deviceNames
                    )
                    controller.model.didSave = { [weak self, weak controller] saved in
                        guard let self, self.canConfigureInputLayout, self.currentInputSceneKey == sceneKey,
                              self.layoutController === controller else { return }
                        self.routingLayout = saved
                        self.usesArbitraryScreenLayout = true
                        self.activeLayoutDisplay = nil
                        self.boundaryPoint = nil
                        controller?.model.setUnavailable(self.unavailableLayoutDisplays(saved))
                        self.alignLegacyScreenSides(saved)
                        self.broadcastScreenLayout(saved)
                    }
                    self.layoutController?.close()
                    self.layoutController = controller
                    controller.present()
                } else if let controller = self.layoutController {
                    controller.model.setUnavailable(unavailable)
                }
                if !present {
                    self.autoEnableCrossingIfReady()
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.routingLayout = nil
                self.setScreenCrossing(false)
                self.inputError = NativeScreenLayout.message(for: error)
            }
        }
    }

    func unavailableLayoutDisplays(_ layout: ScreenLayout) -> Set<ScreenLayoutDisplayKey> {
        guard let identity else { return Set(layout.displays.map(\.key)) }
        var available = Set<ScreenLayoutDisplayKey>()
        for display in inputLocalDisplays {
            if let key = try? ScreenLayoutDisplayKey(device: identity.deviceID, displayID: display.id) {
                available.insert(key)
            }
        }
        var visible = onlineIncludedScreenSessions
        if let neighbor = temporaryHandoffNeighbor { visible.append(neighbor) }
        for session in visible {
            for display in session.inputRemoteDisplays {
                if let key = try? ScreenLayoutDisplayKey(device: session.peer.deviceID, displayID: display.id) {
                    available.insert(key)
                }
            }
        }
        return Set(layout.displays.filter { !available.contains($0.key) }.map(\.key))
    }

    // A mirrored layout has already been composed and saved. Joining its author
    // must not start a second load of the previous, local-only layout.
    func includeInCurrentScreenLayout(_ fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty, let runtime else { return false }
        if isPeerIncludedInScreenLayout(fingerprint) { return true }
        var next = runtime.preferences
        next.setPeerIncludedInScreenLayout(
            true,
            fingerprint: fingerprint,
            sceneKey: currentInputSceneStorageKey,
            seedPeers: includedScreenPeers.map(\.deviceID.fingerprint)
        )
        runtime.updatePreferences(next)
        guard isPeerIncludedInScreenLayout(fingerprint) else { return false }
        DFLog.info("input", "屏幕排布加入设备 tag=\(DFLog.tag(fingerprint))")
        objectWillChange.send()
        return true
    }

    func addPeerToScreenLayout(_ fingerprint: String) {
        guard includeInCurrentScreenLayout(fingerprint) else { return }
        tickInputEnvironment(broadcastNow: false)
        loadScreenLayout()
        autoEnableCrossingIfReady()
    }

    func removePeerFromScreenLayout(_ fingerprint: String) {
        guard !fingerprint.isEmpty, let runtime else { return }
        DFLog.info("input", "屏幕排布移出设备 tag=\(DFLog.tag(fingerprint))")
        if controlSession?.peer.deviceID.fingerprint == fingerprint {
            endInputControl()
        }
        let sceneKey = currentInputSceneKey
        let sceneStorageKey = sceneKey.storageKey
        let seedPeers = includedScreenPeers.map(\.deviceID.fingerprint)
        var next = runtime.preferences
        next.setPeerIncludedInScreenLayout(
            false,
            fingerprint: fingerprint,
            sceneKey: sceneStorageKey,
            seedPeers: seedPeers
        )
        if sceneStorageKey == nil {
            next.screenLayouts.removeValue(forKey: fingerprint)
        }
        runtime.updatePreferences(next)
        objectWillChange.send()
        tickInputEnvironment(broadcastNow: false)
        if !screenInputAvailable, screenCrossing {
            setScreenCrossing(false)
        }
        let targetStore = arbitraryLayoutStore(for: sceneKey)
        let includedSet = Set(includedScreenPeers.map(\.deviceID.fingerprint))
        Task { [weak self] in
            guard let self else { return }
            if let existing = try? await targetStore.load(),
               let pruned = try? existing.filteringPeers(includedSet),
               let identity = self.identity {
                let nowMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
                let revision = max(nowMs, pruned.revision &+ 1)
                if let retargeted = try? pruned.retargeted(toLocalDevice: identity.deviceID, revision: revision) {
                    try? await targetStore.save(retargeted)
                }
            }
            self.loadScreenLayout()
        }
    }

    func showScreenLayout() { loadScreenLayout(present: true) }

    func screenLayoutDeviceNames() -> [String: String] {
        var names: [String: String] = [:]
        if let identity { names[identity.deviceID.fingerprint] = "这台 Mac" }
        for peer in peers { names[peer.deviceID.fingerprint] = peer.name }
        for session in sessions where session.mainActive {
            names[session.peer.deviceID.fingerprint] = session.peer.name
        }
        return names
    }

    var canMoveInputScreens: Bool {
        guard showsInputLayout, !inputEmergencyPaused, !stopping, connectionBlocks.isEmpty,
              !savingLayoutMove, layoutLoad == nil, !inputControlling, canChangeLocalInput,
              let env = inputEnvironment, !env.pendingTransition, routingLayoutScene == env.sceneKey else { return false }
        // The engine only consumes layoutPending once this Mac is actually elected.
        // A receiver can edit its own fully loaded scene in the meantime.
        return !env.layoutPending || (freeHandoffEnabled && !env.canConfigureLayout)
    }

    var hasLayoutHistory: Bool {
        canMoveInputScreens &&
            layoutHistoryRevision == routingLayout?.revision && layoutHistoryScene == currentInputSceneKey
    }

    func restoreLayoutMove(redo: Bool) async {
        guard hasLayoutHistory, let previous = redo ? layoutRedo.last : layoutUndo.last else { return }
        await editScreenLayout(historyRedo: redo) { _ in previous }
    }

    func moveDeviceInScreenLayout(deviceFingerprint: String, dx: Double, dy: Double) async {
        await editScreenLayout { current in
            try current.movingDevice(deviceFingerprint: deviceFingerprint, dx: dx, dy: dy,
                                     ignoring: unavailableLayoutDisplays(current))
        }
    }

    func resizeDeviceInScreenLayout(_ device: String, scale: Double, handle: ScreenLayoutResizeHandle) async {
        await editScreenLayout { current in
            try current.resizingDevice(device, scale: scale, handle: handle,
                                       ignoring: unavailableLayoutDisplays(current))
        }
    }

    private func editScreenLayout(historyRedo: Bool? = nil,
                                  edit: (ScreenLayout) throws -> ScreenLayout) async {
        guard canMoveInputScreens, let current = routingLayout, let identity else { return }
        let scene = currentInputSceneKey
        let targetStore = arbitraryLayoutStore(for: scene)
        let keepHistory = hasLayoutHistory
        savingLayoutMove = true
        defer { savingLayoutMove = false }
        do {
            let moved = try edit(current)
            guard moved.displays != current.displays else { return }
            let nowMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
            let revision = max(nowMs, max(current.revision, moved.revision) &+ 1)
            let updated = try moved.retargeted(toLocalDevice: identity.deviceID, revision: revision)
            try await targetStore.save(updated)
            guard currentInputSceneKey == scene, routingLayout?.displays == current.displays, !stopping,
                  showsInputLayout, !inputControlling, !inputEmergencyPaused else { return }
            if !keepHistory { layoutUndo.removeAll(); layoutRedo.removeAll() }
            if historyRedo == nil {
                layoutRedo.removeAll()
                layoutUndo.append(current)
                if layoutUndo.count > 30 { layoutUndo.removeFirst() }
            } else if historyRedo == true {
                _ = layoutRedo.popLast()
                layoutUndo.append(current)
            } else {
                _ = layoutUndo.popLast()
                layoutRedo.append(current)
            }
            layoutHistoryScene = scene
            layoutHistoryRevision = revision
            routingLayout = updated
            usesArbitraryScreenLayout = true
            activeLayoutDisplay = nil
            boundaryPoint = nil
            inputError = nil
            layoutController?.model.apply(updated)
            layoutController?.model.setUnavailable(unavailableLayoutDisplays(updated))

            alignLegacyScreenSides(updated)
            broadcastScreenLayout(updated)
        } catch {
            inputError = NativeScreenLayout.message(for: error)
        }
    }

    func shouldAllowIncomingInput(from session: DevicesPeerSession, roleState: InputLocalRoleState? = nil) -> Bool {
        guard !inputEmergencyPaused else { return false }
        let state = roleState ?? inputRoleState
        if !connectionBlocks.isEmpty {
            // An incoming lease alone can produce .controlled while an
            // election is pending. It cannot authorize lock-screen input.
            guard connectionBlocks == [.lockedScreen],
                  runtime?.preferences.isFeatureEnabled(.input) == true,
                  case .controlled(let controller) = state,
                  inputEnvironment?.selectedController == controller else { return false }
            return controller == session.peer.deviceID.fingerprint
        }
        guard !gameActive else { return false }
        switch state {
        case .activeController, .controlledPaused:
            return false
        case let .controlled(controllerFP):
            return session.peer.deviceID.fingerprint == controllerFP
        case let .controllerSuspended(elected):
            return elected != nil && session.peer.deviceID.fingerprint == elected
        case .waitingForController:
            return !session.inputEnvironmentAvailable
                || (inputEnvironment?.sameDeskPeers.contains(session.peer.deviceID.fingerprint) ?? true)
        }
    }

    /// Automatically arms screen-edge crossing in the background whenever this Mac
    /// is the active controller and at least one peer has an active input session,
    /// without requiring the user to open the window or switch to InputPage.
    func autoEnableCrossingIfReady() {
        guard !stopping, !inputSharingPaused, connectionBlocks.isEmpty,
              canConfigureInputLayout, !DFDeveloper.enabled,
              runtime?.preferences.isFeatureEnabled(.input) != false,
              sharesLocalMouse, screenInputAvailable, !screenCrossing,
              !inputControlling, !startingInput, receiveOwner == nil,
              inputCleanup == nil,
              inputStackOwner == nil || inputStackOwner == .armed,
              onlineIncludedScreenSessions.contains(where: { !$0.inputRemoteDisplays.isEmpty }) else { return }
        let permissions = MacInputEnvironment.cached()
        guard permissions.accessibilityTrusted, permissions.listenAccess else { return }
        setScreenCrossing(true)
    }

    func setScreenCrossing(_ enabled: Bool) {
        if enabled {
            guard !inputSharingPaused, sharesLocalMouse else { return }
            guard canConfigureInputLayout else {
                inputError = "键鼠共享尚未就绪，请先检查接收状态和屏幕排布。"
                return
            }
            let permissions = MacInputEnvironment.current()
            guard inputCleanup == nil, screenInputAvailable, receiveOwner == nil, !inputControlling,
                  inputStackOwner == nil || inputStackOwner == .armed,
                  permissions.accessibilityTrusted, permissions.listenAccess else {
                inputError = inputCleanup != nil
                    ? "正在释放上一次键鼠会话，请稍候再开启跨屏。"
                    : inputStackOwner != nil
                        ? "本机输入锁正在被键鼠接收或控制使用。请先关闭那项操作。"
                        : "请先添加在线屏幕、关闭本机接收控制，并允许辅助功能和输入监控，再开启跨屏。"
                return
            }
            do {
                if inputStackOwner == nil { inputStackOwner = .armed }
                if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
            } catch { recordInput(error); return }
        } else {
            if controlSession != nil || activeBoundary != nil || activeLayoutDisplay != nil { endInputControl() }
            if inputStackOwner == .armed { inputStackOwner = nil; Task { await releaseInputStackIfIdle() } }
        }
        screenCrossing = enabled; boundaryPoint = nil
        if enabled {
            if boundaryMonitor == nil { startBoundaryMonitor() }
        } else { stopBoundaryMonitor() }
    }

    /// Per-peer permission only; the local input lock is claimed when a grant is issued.
    func setInputReceiving(_ allowed: Bool, peer: TrustedPeer) {
        guard let session = pool.session(for: peer.deviceID) else { return }
        if allowed, !CGPreflightPostEventAccess() {
            inputError = "请在系统设置的辅助功能中允许 \(NativeAppIdentity.displayName)，再开启接收。"
        }
        do { try session.setInputTargetAllowed(allowed) } catch { recordInput(error) }
    }

    func setInputReceiving(_ allowed: Bool) {
        guard let peer = primarySession?.peer else { return }
        setInputReceiving(allowed, peer: peer)
    }

    func beginInputControl(entry: InputAnchor? = nil, boundary: ScreenBoundary? = nil) async {
        guard let session = primarySession else { return }
        await beginInputControl(session: session, entry: entry, boundary: boundary)
    }

    func beginInputControl(peer: TrustedPeer, entry: InputAnchor? = nil, boundary: ScreenBoundary? = nil) async {
        guard let session = pool.session(for: peer.deviceID) else { return }
        await beginInputControl(session: session, entry: entry, boundary: boundary)
    }

    func beginInputControl(session: DevicesPeerSession, entry: InputAnchor? = nil,
                           boundary: ScreenBoundary? = nil, crossing: ScreenLayoutCrossing? = nil,
                           displayID: String? = nil, fileDrag: FileDragSourceCoordinator.Carry? = nil) async {
        gameMonitor?.refresh()
        var step = "eligibility"
        @MainActor func blocked(_ reason: String) {
            guard let fileDrag else { return }
            DFLog.fileDrag(.source, fileDrag.summary.dragID, "capture-blocked", "step=\(step) reason=\(reason)")
        }
        guard canConfigureInputLayout else {
            blocked("layout")
            inputError = "暂时无法跨屏，请确认对方已松开按键并允许接收键鼠。"
            return
        }
        guard canControlInput(on: session) else { blocked("paused"); return }
        guard sharesLocalMouse || (sharesLocalKeyboard && fileDrag == nil && crossing == nil && boundary == nil) else {
            blocked("sharing-off"); return
        }
        let requestedID = crossing?.targetKey.displayID ?? displayID
        if !startingInput, let requestedID {
            inputRetryDisplay = try? ScreenLayoutDisplayKey(device: session.id, displayID: requestedID)
        }
        guard !startingInput, !stopping else { blocked(startingInput ? "starting" : "stopping"); return }
        if let owner = controlSession {
            guard fileDrag == nil else { blocked("controlling"); return }
            if owner !== session {
                await switchInputControl(to: session, entry: entry, crossing: crossing, displayID: requestedID)
            } else if let requestedID, owner.inputSource?.lease?.displayID != requestedID {
                endInputControl()
                await beginInputControl(session: session, entry: entry, boundary: boundary, crossing: crossing, displayID: requestedID)
            }
            return
        }
        guard receiveOwner == nil else {
            blocked("receiving")
            inputError = "本机正在接收“\(receiveOwner?.peer.name ?? "设备")”的键鼠。请先关闭接收，再开始控制。"
            return
        }
        guard session.inputAvailable else {
            blocked("input-unavailable")
            inputError = "这台设备的输入会话尚未就绪。"; return
        }
        startingInput = true; inputError = nil; switchingInput = false
        let startedAt = NativePairingClock.milliseconds
        mouseHardware.refreshMXRemap()
        mouseHardware.requestLocalG502Stop()
        mouseHardware.stopInputDiversion()
        inputGeneration += 1; let operation = inputGeneration
        let handoffScene = freeHandoffEnabled && (crossing != nil || boundary != nil || fileDrag != nil || !sharesLocalMouse)
            ? currentInputSceneKey : nil
        @MainActor func dragIssue(_ drag: FileDragSourceCoordinator.Carry) -> String? {
            guard sharesLocalMouse else { return "sharing-off" }
            return session.fileDragAvailabilityIssue ?? drag.invalidReason(forwardsFn: session.inputAppleFnAvailable)
        }
        @MainActor func canStartCapture() -> Bool {
            guard !stopping, operation == inputGeneration, !Task.isCancelled, canControlInput(on: session) else {
                blocked("interrupted"); return false
            }
            guard canConfigureInputLayout, connectionBlocks.isEmpty, controlSession == nil, receiveOwner == nil else {
                blocked("ownership"); return false
            }
            guard !sessions.contains(where: \.inputReleasePending) else { blocked("release-pending"); return false }
            guard session.mainActive, session.inputAvailable else { blocked("input-unavailable"); return false }
            if let fileDrag {
                if let issue = dragIssue(fileDrag) { blocked(issue); return false }
                guard dragEntryAtEdge(crossing: crossing, boundary: boundary) != nil else { blocked("left-edge"); return false }
            }
            guard let scene = handoffScene else { return true }
            let permissions = MacInputEnvironment.cached()
            guard freeHandoffEnabled, currentInputSceneKey == scene, isLocalDeskTarget(session) else { blocked("scene"); return false }
            guard permissions.accessibilityTrusted, permissions.listenAccess else { blocked("permissions"); return false }
            guard runtime?.preferences.isFeatureEnabled(.input) == true,
                  isPeerIncludedInScreenLayout(session.id.fingerprint) else { blocked("peer-disabled"); return false }
            if let crossing {
                guard routingLayoutScene == scene, let layout = routingLayout,
                      layout.display(crossing.targetKey) == crossing.target,
                      layout.seams(from: crossing.source).contains(crossing.seam) else { blocked("layout-changed"); return false }
            }
            return true
        }
        if freeHandoffEnabled { await session.inputEnvironmentDelivery?.value }
        await inputCleanup?.value
        // A freshly elected Mac can already be .armed while the retired receiver
        // is releasing held controls. Wait outside the grant callback, before capture.
        for peer in sessions where peer.inputReleasePending { await peer.waitForInputRelease() }
        let cleanedAt = NativePairingClock.milliseconds
        defer { startingInput = false }
        step = "before-announce"
        guard canStartCapture() else { return }
        // Only announce the summary before the lease. Snapshot and serve after the grant.
        if let fileDrag {
            guard await fileDragSource.start(fileDrag, session: session) else { return }
            step = "after-announce"
            guard canStartCapture() else {
                fileDragSource.aborted()
                return
            }
        }
        guard let display = InputDisplayDescriptor.controlTarget(in: session.inputRemoteDisplays,
                  requestedID: requestedID, preferredID: session.inputRemoteDisplayID) else {
            blocked("no-display")
            if fileDrag != nil { fileDragSource.aborted() }
            inputError = requestedID == nil ? "对端尚未报告可用显示器。" : Self.screenLayoutChangedMessage
            return
        }
        inputRetryDisplay = try? ScreenLayoutDisplayKey(device: session.id, displayID: display.id)
        inputCleanup = nil
        do {
            step = "permissions"
            let permissions = MacInputEnvironment.cached()
            guard permissions.accessibilityTrusted, permissions.listenAccess else { throw MacCaptureError.permissionDenied }
            step = "reserve"
            if inputStackOwner == .armed {
                if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
                inputStackOwner = .control(session.id)
            } else {
                try reserveInputStack(.control(session.id))
            }
            let source = try session.prepareControlSource()
            controlSession = session
            // Freeze and hide the local cursor now instead of after the grant round trip;
            // motion buffers meanwhile. The deadline stays inside the request's 1 s TTL.
            let capture = prepareCapture(session: session, carryingDrag: fileDrag != nil)
            step = "request"
            if let fileDrag { DFLog.fileDrag(.source, fileDrag.summary.dragID, "capture-request") }
            async let captureReady: Void = capture.start()
            if entry != nil && fileDrag == nil { session.requestWakeOnEntry() }
            try await source.request(displayID: display.id, topologyGeneration: session.inputRemoteTopology, bounds: display.bounds)
            step = "capture"
            try await captureReady
            step = "grant"
            let capturedAt = NativePairingClock.milliseconds
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout {
                if fileDrag != nil, capture.buffer.dragCancelledLocally { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let grantedAt = NativePairingClock.milliseconds
            if fileDrag != nil, operation == inputGeneration, controlSession === session, capture.buffer.dragCancelledLocally {
                blocked("local-cancel")
                endInputControl()
                return
            }
            guard operation == inputGeneration, controlSession === session,
                  session.inputSource === source, source.phase == .granted, capture.buffer.isActive else {
                step = "grant phase=\(source.phase.rawValue) active=\(capture.buffer.isActive)"
                throw source.denial ?? InputControllerError.expired
            }
            if let fileDrag {
                if let issue = dragIssue(fileDrag) { step = "claim reason=\(issue)"; throw InputControllerError.expired }
                step = "claim"
                guard fileDragSource.captureStarted(capture, for: fileDrag) else { throw InputControllerError.expired }
            }
            source.motionRateLimit = pointerControls.rateLimit
            step = "begin"
            try source.begin(anchor: entry ?? display.bounds.center, held: fileDrag == nil ? [] : [.button(UInt8(FileDragGate.leftButton))])
            if let fileDrag {
                fileDragSource.lastStage = .inputStarted
                let lease = source.lease.map { DFLog.tag($0.id.uuidString) } ?? "none"
                DFLog.fileDrag(.source, fileDrag.summary.dragID, "capture-started", "lease=\(lease)")
            }
            activeBoundary = boundary; boundaryEnteredAt = NativePairingClock.milliseconds
            activeLayoutDisplay = crossing?.targetKey ?? (boundary == nil ? try? ScreenLayoutDisplayKey(device: session.id, displayID: display.id) : nil)
            inputStatus = "正在控制 \(session.peer.name) · 按 Control+Option+Command+Esc 返回本机"
            drainInputCapture()
            let now = NativePairingClock.milliseconds
            DFLog.info("input", "\(session.logTag) enter total=\(now - startedAt)ms cleanupWait=\(cleanedAt - startedAt)ms "
                + "capture=\(capturedAt - cleanedAt)ms grantWait=\(grantedAt - cleanedAt)ms begin=\(now - grantedAt)ms")
        } catch {
            if let fileDrag {
                let denial: String
                switch error as? InputLeaseDenial {
                case .permissionDenied?: denial = "permission-denied"
                case .busy?: denial = "busy"
                case .wrongTarget?: denial = "wrong-target"
                case .unavailable?: denial = "unavailable"
                case .secureInput?: denial = "secure-input"
                case nil: denial = "none"
                }
                DFLog.fileDrag(.source, fileDrag.summary.dragID, "capture-failed",
                               "step=\(step) denial=\(denial) code=\((error as NSError).code)", warning: true)
                fileDragSource.aborted()
            }
            guard operation == inputGeneration else { return }
            if fileDrag == nil {
                DFLog.info("input", "\(session.logTag) enter failed after \(NativePairingClock.milliseconds - startedAt)ms code=\((error as NSError).code)")
            }
            abortControlAttempt(session: session, error: error)
        }
    }

    func retryInputControl() async {
        if let key = inputRetryDisplay, let session = sessionForFingerprint(key.deviceFingerprint) {
            await beginInputControl(session: session, displayID: key.displayID)
        } else {
            await beginInputControl()
        }
    }

    func prepareCapture(session: DevicesPeerSession, carryingDrag: Bool = false) -> MacInputCapture {
        mouseProfilesModel.stopLocalWheelGlide()
        pointerControls.resetCapture()
        let capture = MacInputCapture(deadline: NativePairingClock.milliseconds + 1_000, forwardsFn: session.inputAppleFnAvailable, forwardsAux: session.inputMacAuxAvailable,
                                      forwardsTrackpad: session.inputTrackpadAvailable,
                                      initiallyHeldButtons: carryingDrag ? [UInt8(FileDragGate.leftButton)] : [],
                                      sharesKeyboard: sharesLocalKeyboard, sharesMouse: sharesLocalMouse) { [weak self] in
            Task { @MainActor in self?.drainInputCapture() }
        }
        inputCapture?.stop()
        inputCapture = capture
        return capture
    }

    func abortControlAttempt(session: DevicesPeerSession, error: any Error) {
        inputCapture?.stop(); inputCapture = nil
        if controlSession === session {
            controlSession = nil
            session.inputSource?.cancelLease()
        }
        if inputStackOwner == .control(session.id) { inputStackOwner = nil }
        inputPhase = .idle
        recordInput(error)
        Task { await releaseInputStackIfIdle() }
    }

    func switchInputControl(to target: DevicesPeerSession, entry: InputAnchor?,
                            crossing: ScreenLayoutCrossing? = nil, displayID: String? = nil) async {
        guard canControlInput(on: target), let old = controlSession, old !== target else { return }
        guard receiveOwner == nil else {
            inputError = "本机正在接收键鼠，无法切换控制。"; return
        }
        startingInput = true; switchingInput = true; inputError = nil
        let startedAt = NativePairingClock.milliseconds
        inputGeneration += 1; let operation = inputGeneration
        defer { startingInput = false; switchingInput = false }
        mouseHardware.stopInputDiversion()
        let capture = inputCapture; inputCapture = nil; capture?.stop()
        let oldSource = old.inputSource
        if oldSource?.phase == .controlling || oldSource?.phase == .granted {
            oldSource?.release()
        } else if oldSource?.phase == .requesting {
            oldSource?.cancelLease()
        }
        inputStatus = "正在释放“\(old.peer.name)”的控制…"
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var released = false
        while operation == inputGeneration, ContinuousClock.now < deadline {
            let phase = oldSource?.phase
            let holding = phase == .releasing || phase == .requesting || phase == .granted
            if !holding, !mouseHardware.helperRunning {
                released = true
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if operation != inputGeneration { await capture?.close(); return }
        guard released else {
            oldSource?.cancelLease()
            controlSession = nil
            inputStackOwner = nil
            inputPhase = .idle
            inputCapture = nil
            completeBoundaryReturn()
            inputError = "释放“\(old.peer.name)”的控制超时，已停在本机，未申请新的控制。"
            await capture?.close()
            Task { await releaseInputStackIfIdle() }
            return
        }
        await capture?.close()
        let releasedAt = NativePairingClock.milliseconds
        guard operation == inputGeneration else { return }
        guard inputStackOwner == .control(old.id) else {
            controlSession = nil
            inputError = "本机输入锁的归属已变化，已停在本机。"
            Task { await releaseInputStackIfIdle() }
            return
        }
        inputStackOwner = .control(target.id)
        controlSession = target
        let requestedID = crossing?.targetKey.displayID ?? displayID
        if let requestedID { inputRetryDisplay = try? ScreenLayoutDisplayKey(device: target.id, displayID: requestedID) }
        guard let display = InputDisplayDescriptor.controlTarget(in: target.inputRemoteDisplays,
                  requestedID: requestedID, preferredID: target.inputRemoteDisplayID) else {
            controlSession = nil; inputStackOwner = nil
            completeBoundaryReturn()
            inputError = Self.screenLayoutChangedMessage
            Task { await releaseInputStackIfIdle() }
            return
        }
        inputRetryDisplay = try? ScreenLayoutDisplayKey(device: target.id, displayID: display.id)
        do {
            let source = try target.prepareControlSource()
            if entry != nil { target.requestWakeOnEntry() }
            try await source.request(displayID: display.id, topologyGeneration: target.inputRemoteTopology, bounds: display.bounds)
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard operation == inputGeneration, controlSession === target,
                  target.inputSource === source, source.phase == .granted else {
                throw source.denial ?? InputControllerError.expired
            }
            let grantedAt = NativePairingClock.milliseconds
            let capture = prepareCapture(session: target)
            try await capture.start()
            guard operation == inputGeneration, controlSession === target, target.inputSource === source,
                  source.phase == .granted, capture.buffer.isActive else { throw InputControllerError.expired }
            source.motionRateLimit = pointerControls.rateLimit
            try source.begin(anchor: entry ?? display.bounds.center)
            activeBoundary = nil
            boundaryReturn = nil
            boundaryEnteredAt = NativePairingClock.milliseconds
            activeLayoutDisplay = crossing?.targetKey ?? (try? ScreenLayoutDisplayKey(device: target.id, displayID: display.id))
            inputStatus = "正在控制 \(target.peer.name) · 按 Control+Option+Command+Esc 返回本机"
            drainInputCapture()
            let now = NativePairingClock.milliseconds
            DFLog.info("input", "\(old.logTag)→\(target.logTag) switch total=\(now - startedAt)ms "
                + "releaseWait=\(releasedAt - startedAt)ms grantWait=\(grantedAt - releasedAt)ms capture=\(now - grantedAt)ms")
        } catch {
            guard operation == inputGeneration else { return }
            DFLog.info("input", "\(target.logTag) switch failed after \(NativePairingClock.milliseconds - startedAt)ms: \(error)")
            inputCapture?.stop(); inputCapture = nil
            controlSession = nil
            inputStackOwner = nil
            target.inputSource?.cancelLease()
            inputPhase = .idle
            completeBoundaryReturn()
            recordInput(error)
            Task { await releaseInputStackIfIdle() }
        }
    }

    func endInputControl() {
        fileDragSource.controlEnded()
        mouseHardware.stopInputDiversion()
        inputGeneration += 1
        let operation = inputGeneration
        let capture = inputCapture; inputCapture = nil
        if let capture, let point = boundaryReturn {
            if capture.stop(returningTo: CGPoint(x: point.x, y: point.y)) { boundaryReturn = nil }
        } else {
            capture?.stop()
        }
        // The cursor lands 7 px inside the seam at once; only drop stale pre-warp samples.
        boundaryCooldown = NativePairingClock.milliseconds + ScreenLayoutLimits.returnRecrossGuardMilliseconds
        guard let session = controlSession else {
            completeBoundaryReturn()
            inputStatus = "已返回本机"
            Task { await releaseInputStackIfIdle() }
            return
        }
        controlSession = nil
        let source = session.inputSource
        source?.cancelLease()
        let returnedAt = NativePairingClock.milliseconds
        inputStatus = "已停止捕获，正在等待对端释放确认"
        if inputStackOwner == .control(session.id) { inputStackOwner = nil }
        let previous = inputCleanup
        let token = UUID()
        inputCleanupToken = token
        inputCleanup = Task { [weak self] in
            await previous?.value
            await capture?.close()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while let phase = session.inputSource?.phase,
                  phase == .releasing || phase == .requesting,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            DFLog.info("input", "\(session.logTag) return releaseAck=\(NativePairingClock.milliseconds - returnedAt)ms "
                + "phase=\(session.inputSource.map { "\($0.phase)" } ?? "none")")
            guard let self else { return }
            if operation == self.inputGeneration, self.controlSession == nil {
                let phase = session.inputSource?.phase
                if phase == .controlling || phase == .granted { session.inputSource?.release() }
                else if phase == .requesting { session.inputSource?.cancelLease() }
                self.inputPhase = .idle
                self.completeBoundaryReturn()
            }
            await self.releaseInputStackIfIdle()
            if self.inputCleanupToken == token {
                self.inputCleanup = nil
                self.inputCleanupToken = nil
            }
            self.autoEnableCrossingIfReady()
        }
    }

    func drainInputCapture() {
        guard let capture = inputCapture, let session = controlSession, let source = session.inputSource else {
            let orphaned = inputCapture != nil
            if orphaned { fileDragSource.controlEnded() }
            inputCapture?.stop(); inputCapture = nil
            if orphaned {
                DFLog.warning("input", "capture orphaned session=\(controlSession != nil) phase=\(inputPhase.rawValue) switching=\(switchingInput)")
            }
            return
        }
        let pending = source.phase == .requesting || source.phase == .granted
        // Keep motion buffered until begin() drains it; a stop is handled once the request resolves.
        if pending, capture.buffer.isActive { return }
        let batch = capture.buffer.drain()
        if let reason = batch.stopped {
            if pending, startingInput, reason == .localStop { return }
            if let id = fileDragSource.dragID { DFLog.fileDrag(.source, id, "capture-stopped", "reason=\(reason.rawValue)") }
            fileDragSource.controlEnded()
            let phase = source.phase
            if source.canCapture { source.release() } else if pending { endInputControl() }
            DFLog.info("input", "\(session.logTag) capture stopped reason=\(reason.rawValue) phase=\(phase.rawValue) mainActive=\(session.mainActive)")
            inputStatus = reason == .emergency ? "已返回本机" : "捕获已停止"
            if reason == .expired {
                recordInput(MacCaptureError.expired)
            } else if reason == .permissionRevoked {
                setScreenCrossing(false)
                recordInput(MacCaptureError.permissionDenied)
            } else if ![.localStop, .emergency].contains(reason) {
                inputError = "系统输入捕获已中断，已停止远端控制。检查输入监控、辅助功能或安全输入状态后重试。"
            }
            return
        }
        guard source.canCapture else {
            if let id = fileDragSource.dragID { DFLog.fileDrag(.source, id, "capture-lost", "phase=\(source.phase.rawValue)") }
            capture.stop()
            DFLog.warning("input", "\(session.logTag) capture gate lost phase=\(source.phase.rawValue) "
                + "mainActive=\(session.mainActive) leased=\(source.lease != nil)")
            return
        }
        do {
            for event in batch.events {
                switch event {
                case let .motion(totals):
                    // Wheel-only frames cannot cross an edge or hand control back.
                    if totals.dx == 0, totals.dy == 0 {
                        try source.move(scrollX: totals.scrollX, scrollY: totals.scrollY)
                        continue
                    }
                    // Scale affects seam positions only. Captured deltas stay in input units.
                    let gain = pointerControls.gain(for: activeLayoutDisplay)
                    let dx = totals.dx * gain
                    let dy = totals.dy * gain
                    let carrying = fileDragSource.isActive && !fileDragSource.hasReleased
                    if let layout = routingLayout, let active = activeLayoutDisplay,
                       carrying || !source.hasHeldControls, NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       case let .cross(crossing) = layout.decision(
                        active: active, previous: source.currentAnchor,
                        current: InputAnchor(x: source.currentAnchor.x + dx, y: source.currentAnchor.y + dy),
                        pointerIsClamped: false, unavailable: unavailableLayoutDisplays(layout)
                       ), carrying || pointerControls.permit(crossing, in: layout, point: source.currentAnchor, dx: dx, dy: dy) {
                        if crossing.intent == .returnLocal {
                            if carrying { DFLog.fileDrag(.source, fileDragSource.dragID, "return-before-release", "route=layout") }
                            boundaryReturn = crossing.entry
                            endInputControl(); return
                        }
                        if !carrying, crossing.intent == .switchRemote,
                           let target = sessionForFingerprint(crossing.target.deviceFingerprint) {
                            if target === session {
                                switchRemoteDisplay(crossing)
                            } else {
                                Task { await self.switchInputControl(to: target, entry: crossing.entry, crossing: crossing) }
                            }
                            return
                        }
                    }
                    if let boundary = activeBoundary, carrying || !source.hasHeldControls,
                       NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       boundary.shouldReturn(anchor: source.currentAnchor, dx: dx, dy: dy),
                       let edge = ScreenLayoutEdge(rawValue: boundary.side.rawValue),
                       carrying || pointerControls.permit(edge.opposite, bounds: boundary.remote, point: source.currentAnchor, dx: dx, dy: dy) {
                        if carrying { DFLog.fileDrag(.source, fileDragSource.dragID, "return-before-release", "route=boundary") }
                        boundaryReturn = boundary.localReturn(from: source.currentAnchor)
                        endInputControl(); return
                    }
                    try source.move(dx: dx, dy: dy, scrollX: totals.scrollX, scrollY: totals.scrollY)
                case let .semantic(captured):
                    guard let event = pointerControls.filter(captured, model: self) else {
                        guard inputCapture === capture, controlSession === session, source.canCapture else { return }
                        continue
                    }
                    var profile: MouseProfile?
                    if case .press(.button) = event, mouseProfilesModel.mappingEnabled,
                       let selected = mouseProfilesModel.selected, session.mouseProfiles?.isAcknowledged(selected) == true {
                        profile = selected
                    }
                    try source.sendCaptured(event, profile: profile)
                    if case .release(.button(0)) = event, fileDragSource.isActive, !fileDragSource.hasReleased {
                        fileDragSource = fileDragSource.releaseButtonAndResumeProbing()
                        // Give the target its native mouse-up before another edge
                        // crossing can end this lease, even within the same batch.
                        boundaryEnteredAt = NativePairingClock.milliseconds
                    }
                }
            }
        } catch {
            if let id = fileDragSource.dragID {
                DFLog.fileDrag(.source, id, "forward-failed", "code=\((error as NSError).code)", warning: true)
            }
            capture.stop(); source.cancelLease(); recordInput(error)
            DFLog.warning("input", "\(session.logTag) capture forwarding failed errorType=\(type(of: error))")
        }
    }

    func switchRemoteDisplay(_ crossing: ScreenLayoutCrossing) {
        guard let session = controlSession else { return }
        endInputControl()
        let operation = inputGeneration
        Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while let self, self.inputGeneration == operation,
                  self.inputControlling || self.mouseHardware.helperRunning,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard let self, self.inputGeneration == operation, self.screenCrossing else { return }
            await self.beginInputControl(session: session, entry: crossing.entry, crossing: crossing)
            if !self.inputControlling { self.activeLayoutDisplay = nil }
        }
    }

    /// Mouse buttons physically down right now.
    static func heldMouseButtons() -> Set<UInt32> {
        // CGMouseButton only names left/right/center; higher buttons cannot be queried this way (same as the capture gate).
        Set((0..<3).filter { index in
            guard let button = CGMouseButton(rawValue: index) else { return false }
            return CGEventSource.buttonState(.hidSystemState, button: button)
        })
    }

    /// A queued announcement may complete after the user has dragged back
    /// into Finder. Never cancel that local drag or enter a different seam.
    private func dragEntryAtEdge(crossing: ScreenLayoutCrossing?, boundary: ScreenBoundary?) -> InputAnchor? {
        guard let location = CGEvent(source: nil)?.location else { return nil }
        let point = InputAnchor(x: location.x, y: location.y)
        if let crossing {
            // Revalidate the selected direction even in a corner with two
            // live seams. Recalculate the landing after sliding along the edge.
            let previous: InputAnchor
            switch crossing.seam.sourceEdge {
            case .left: previous = InputAnchor(x: point.x + 1, y: point.y)
            case .right: previous = InputAnchor(x: point.x - 1, y: point.y)
            case .above: previous = InputAnchor(x: point.x, y: point.y + 1)
            case .below: previous = InputAnchor(x: point.x, y: point.y - 1)
            }
            guard let layout = routingLayout, layout.localDisplay(containing: point)?.key == crossing.source,
                  case let .cross(current) = layout.decision(
                    active: crossing.source, previous: previous, current: point, pointerIsClamped: true,
                    unavailable: unavailableLayoutDisplays(layout), options: .init(localEdgeInset: 8)
                  ), current.seam == crossing.seam else { return nil }
            return current.entry
        }
        guard let boundary else { return nil }
        let others = inputLocalDisplays.map(\.bounds).filter { $0 != boundary.local }
        guard boundary.shouldEnter(previous: boundary.local.center, current: point, otherLocalDisplays: others) else { return nil }
        return boundary.remoteEntry(from: point)
    }

    func reportDragReadFailure(_ error: any Error) {
        let denied = FileDragPasteboard.isAccessDenied(error)
        if denied {
            fileDragAccessIssue = .read
            FileDragToast.show("文件读取被拒绝。请在「键鼠共享」中打开「文件与文件夹」设置。")
        } else if error as? TransferError == .unsafeFile {
            FileDragToast.show("无法读取所选文件，请检查原文件是否可用，或移除符号链接后重试。")
        } else {
            FileDragToast.show("无法准备拖动的文件。请确认文件已下载到本机，一次最多拖动 \(FileDragSummary.maximumItems) 项。")
        }
    }

    /// A drag sample can never fall back to an ordinary crossing with a held button.
    private func beginBoundaryCrossing(to session: DevicesPeerSession, dragPress: UInt32?,
                                       draggedEvent: Bool, entry: InputAnchor, crossing: ScreenLayoutCrossing? = nil,
                                       boundary: ScreenBoundary? = nil, displayID: String? = nil, permitPointer: () -> Bool) async {
        gameMonitor?.refresh()
        guard canControlInput(on: session) else { return }
        var carry: FileDragSourceCoordinator.Carry?
        defer { carry?.dismissProbe() }
        let landing: InputAnchor
        if let press = dragPress {
            let layout = routingLayout
            let scene = currentInputSceneKey
            let forwardsFn = session.inputAppleFnAvailable
            guard let edge = FileDragEdge(layout: layout, crossing: crossing, boundary: boundary) else { return }
            guard !fileDragSource.isActive else {
                if edge.containsPointer(inset: 2) { fileDragSource.traceEdge(press, "edge-blocked", "reason=active") }
                return
            }
            guard Self.heldMouseButtons() == [FileDragGate.leftButton],
                  !MacInputCapture.hasBlockingHeldControls(forwardsFn: forwardsFn, allowingButtons: [FileDragGate.leftButton]) else {
                if edge.containsPointer(inset: 2) {
                    fileDragSource.lastStage = .controlsHeld
                    fileDragSource.traceEdge(press, "edge-blocked", "reason=controls-held")
                }
                return
            }
            if let issue = session.fileDragAvailabilityIssue {
                fileDragSource.reportUnavailable(at: edge, press: press, reason: issue)
                return
            }
            do {
                carry = try await fileDragSource.carryAtEdge(
                    edge, press: press, draggedEvent: draggedEvent, forwardsFn: forwardsFn
                )
            } catch {
                if !Task.isCancelled { reportDragReadFailure(error) }
                return
            }
            guard let drag = carry else { return }
            @MainActor func stopped(_ reason: String) {
                fileDragSource.traceEdge(press, "handoff-blocked", "reason=\(reason)", dragID: drag.summary.dragID)
            }
            // Observe Finder immediately, even during the return guard. Only
            // defer the handoff, since a clamped pointer may never move again.
            let deadline = boundaryCooldown
            if NativePairingClock.milliseconds < deadline {
                fileDragSource.traceEdge(press, "edge-wait", "reason=cooldown", dragID: drag.summary.dragID)
                while NativePairingClock.milliseconds < deadline {
                    guard !Task.isCancelled, !inputEmergencyPaused, !inputControlling, !startingInput,
                          boundaryCooldown == deadline, edge.containsPointer(inset: 8),
                          CGEventSource.buttonState(.hidSystemState, button: .left),
                          CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press else {
                        stopped("cooldown-interrupted")
                        return
                    }
                    do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
                }
                guard boundaryCooldown == deadline else { stopped("cooldown-changed"); return }
            }
            guard !Task.isCancelled, sharesLocalMouse, !inputEmergencyPaused, connectionBlocks.isEmpty,
                  !inputControlling, !startingInput else {
                stopped("input-state cancelled=\(Task.isCancelled) shared=\(sharesLocalMouse) paused=\(inputEmergencyPaused) " +
                        "blocked=\(!connectionBlocks.isEmpty) controlling=\(inputControlling) starting=\(startingInput)")
                return
            }
            if let issue = session.fileDragAvailabilityIssue { stopped(issue); return }
            guard !fileDragSource.isActive else { stopped("active"); return }
            guard currentInputSceneKey == scene, routingLayout == layout else { stopped("layout-changed"); return }
            if let issue = drag.invalidReason(forwardsFn: forwardsFn) { stopped(issue); return }
            guard let currentEntry = dragEntryAtEdge(crossing: crossing, boundary: boundary) else {
                stopped("left-edge")
                return
            }
            landing = currentEntry
        } else {
            guard !MacInputCapture.hasBlockingHeldControls(forwardsFn: session.inputAppleFnAvailable),
                  permitPointer() else { return }
            landing = entry
        }
        guard prepareLocalCrossing(to: session) else {
            if let press = dragPress, let carry {
                fileDragSource.traceEdge(press, "handoff-blocked", "reason=takeover crossing=\(screenCrossing) " +
                    "receiving=\(receiveOwner != nil) configurable=\(canConfigureInputLayout) changeable=\(canChangeLocalInput)",
                    dragID: carry.summary.dragID)
            }
            return
        }
        if let press = dragPress, let carry {
            fileDragSource.traceEdge(press, "handoff", "items=\(carry.summary.items.count) pending=\(session.fileDragPendingCount)",
                                     dragID: carry.summary.dragID)
        }
        let attemptCooldown = NativePairingClock.milliseconds + 1_000
        boundaryCooldown = attemptCooldown
        await beginInputControl(session: session, entry: landing, boundary: boundary, crossing: crossing, displayID: displayID, fileDrag: carry)
        // A new physical press invalidates the pending handoff. Let its own
        // samples pass through normal file detection, never reuse the old carry
        // or clear a return guard installed by a later input transition.
        if let dragPress, let carry, !inputControlling, !startingInput, boundaryCooldown == attemptCooldown,
           CGEventSource.buttonState(.hidSystemState, button: .left),
           CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) != dragPress {
            boundaryCooldown = 0
            DFLog.fileDrag(.source, carry.summary.dragID, "cooldown-cleared", "reason=new-press")
        }
        if crossing != nil, !inputControlling { activeLayoutDisplay = nil }
    }

    private func stopBoundaryMonitor() {
        boundaryMonitor?.cancel()
        boundaryMonitor = nil
        boundaryPoint = nil
    }

    private func prepareLocalCrossing(to session: DevicesPeerSession) -> Bool {
        if freeHandoffEnabled {
            guard isLocalDeskTarget(session),
                  isPeerIncludedInScreenLayout(session.id.fingerprint) || temporaryHandoffNeighbor === session else { return false }
        }
        if !screenCrossing {
            guard takeOverForLocalInput(toward: session) else { return false }
        }
        return screenCrossing && canConfigureInputLayout && receiveOwner == nil && !Task.isCancelled
    }

    private func atLocalEdge(_ point: CGPoint) -> Bool {
        inputLocalDisplays.contains { display in
            let b = display.bounds
            let frame = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            return frame.contains(point) && !frame.insetBy(dx: 2, dy: 2).contains(point)
        }
    }

    /// The monitor can reject a drag before a seam or native probe exists.
    /// Restrict diagnostics to drag samples touching an actual display edge.
    private func traceBlockedEdge(_ sample: MacPointerMonitor.PointerSample, press: UInt32?, reason: @autoclosure () -> String) {
        guard let press, atLocalEdge(sample.location) else { return }
        fileDragSource.traceEdge(press, "routing-blocked", "reason=\(reason())")
    }

    func startBoundaryMonitor() {
        boundaryMonitor?.cancel()
        let pointer = MacPointerMonitor(includeLeftDrag: true) { [weak self] press in
            guard let self, self.sharesLocalMouse, !self.inputControlling, !self.inputEmergencyPaused else { return }
            self.fileDragSource.observePress(press)
        }
        fileDragSource.observeIdle(force: true)
        boundaryMonitor = Task { [weak self] in
            defer { pointer.stop() }
            var lastEdgePress: UInt32?
            for await sample in pointer.samples {
                guard let self else { return }
                guard self.sharesLocalMouse, !Task.isCancelled else { return }
                if sample.buttonChanged {
                    lastEdgePress = nil
                    if sample.leftDragPress == nil { self.fileDragSource.observeIdle(force: true) }
                    continue
                }
                let permissions = MacInputEnvironment.cached()
                guard permissions.accessibilityTrusted, permissions.listenAccess else {
                    self.traceBlockedEdge(sample, press: sample.leftDragPress, reason: "permissions")
                    self.setScreenCrossing(false)
                    self.inputError = "输入权限已撤回，已关闭自动跨屏。"
                    return
                }
                guard self.screenInputAvailable || self.temporaryHandoffNeighbor != nil,
                      !self.inputEmergencyPaused, self.connectionBlocks.isEmpty,
                      (self.screenCrossing ? self.receiveOwner == nil : self.freeHandoffEnabled),
                      !self.inputControlling, !self.startingInput,
                      sample.leftDragPress != nil || NativePairingClock.milliseconds >= self.boundaryCooldown else {
                    self.traceBlockedEdge(sample, press: sample.leftDragPress,
                        reason: "monitor cooldown=\(NativePairingClock.milliseconds < self.boundaryCooldown) " +
                        "available=\(self.screenInputAvailable || self.temporaryHandoffNeighbor != nil) handoff=\(self.freeHandoffEnabled) " +
                        "paused=\(self.inputEmergencyPaused) blocked=\(!self.connectionBlocks.isEmpty) " +
                        "crossing=\(self.screenCrossing) receiving=\(self.receiveOwner != nil) " +
                        "controlling=\(self.inputControlling) starting=\(self.startingInput)")
                    self.boundaryPoint = nil; continue
                }
                let current = InputAnchor(x: sample.location.x, y: sample.location.y)
                // Prepare the native destination on approach, while Finder
                // still has motion to deliver. Only the last two points cross.
                let dragging = CGEventSource.buttonState(.hidSystemState, button: .left)
                let dragPress = dragging ? CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) : nil
                // A queued move must not turn into a free crossing after release
                // or be reassigned to the next physical press.
                guard sample.leftDragPress == dragPress else {
                    self.traceBlockedEdge(sample, press: sample.leftDragPress, reason: dragging ? "press-changed" : "press-ended")
                    continue
                }
                if let dragPress {
                    self.fileDragSource.bindIdleBaseline(to: dragPress)
                } else {
                    self.fileDragSource.observeIdle()
                }
                var previous = ScreenLayout.effectivePreviousAnchor(
                    previous: self.boundaryPoint,
                    current: current,
                    deltaX: sample.deltaX,
                    deltaY: sample.deltaY,
                    preserveClampedAxes: dragging
                )
                // bufferingNewest(1) can keep only a zero-delta sample after
                // a fast drag. Recover a missing direction only at the real
                // display edge, never override an inward move or a new press.
                if let dragPress, dragPress != lastEdgePress, self.atLocalEdge(sample.location) {
                    lastEdgePress = dragPress
                    if sample.deltaX == 0, sample.deltaY == 0, previous == nil || previous == current,
                       let origin = sample.leftDragOrigin, origin != sample.location {
                        previous = InputAnchor(x: origin.x, y: origin.y)
                        self.fileDragSource.traceEdge(dragPress, "edge-direction", "origin=press")
                    }
                }
                self.boundaryPoint = current
                if let layout = self.routingLayout {
                    guard self.routingLayoutScene == self.currentInputSceneKey,
                          let previous, let localDisplay = layout.localDisplay(containing: current) else {
                        self.traceBlockedEdge(sample, press: dragPress, reason: "layout previous=\(previous != nil) scene=\(self.routingLayoutScene == self.currentInputSceneKey)")
                        continue
                    }
                    let unavailable = self.unavailableLayoutDisplays(layout)
                    // A live edge takes precedence over another nearby edge at a corner.
                    var decision = layout.decision(active: localDisplay.key, previous: previous, current: current,
                                                   pointerIsClamped: true, unavailable: unavailable)
                    if dragging, case .stay = decision {
                        decision = layout.decision(active: localDisplay.key, previous: previous, current: current,
                                                   pointerIsClamped: true, unavailable: unavailable,
                                                   options: .init(localEdgeInset: FileDragEdge.approachInset))
                    }
                    guard case let .cross(crossing) = decision,
                          crossing.intent == .enterRemote || crossing.intent == .switchRemote,
                          let target = self.sessionForFingerprint(crossing.target.deviceFingerprint) else {
                        if let dragPress {
                            let reason: String
                            switch decision {
                            case .stay: reason = "no-seam"
                            case .blocked(.targetUnavailable): reason = "target-unavailable"
                            case .blocked(.unknownDisplay): reason = "unknown-display"
                            case .blocked(.ambiguousTargets): reason = "ambiguous-targets"
                            case .blocked(.cornerAmbiguous): reason = "ambiguous-corner"
                            case .cross: reason = "no-target"
                            }
                            self.traceBlockedEdge(sample, press: dragPress, reason: reason)
                        }
                        continue
                    }
                    await self.beginBoundaryCrossing(to: target, dragPress: dragPress, draggedEvent: sample.isDraggedEvent,
                                                     entry: crossing.entry, crossing: crossing) {
                        self.pointerControls.permit(crossing, in: layout, point: current,
                                                    dx: current.x - previous.x, dy: current.y - previous.y)
                    }
                    continue
                }
                // Without a composed layout, only the already elected controller has a legacy seam.
                guard self.screenCrossing,
                      let local = self.inputLocalDisplays.first(where: { $0.id == self.inputLocalDisplayID })
                    ?? self.inputLocalDisplays.first else {
                    self.traceBlockedEdge(sample, press: dragPress, reason: "no-layout")
                    continue
                }
                guard let session = self.onlineIncludedScreenSessions.first(where: { !$0.inputRemoteDisplays.isEmpty }),
                      let remote = session.inputRemoteDisplays.first(where: { $0.id == session.inputRemoteDisplayID })
                        ?? session.inputRemoteDisplays.first else {
                    self.traceBlockedEdge(sample, press: dragPress, reason: "no-remote")
                    continue
                }
                let boundary = ScreenBoundary(local: local.bounds, remote: remote.bounds, side: session.remoteScreenSide)
                let others = self.inputLocalDisplays.filter { $0.id != local.id }.map(\.bounds)
                let inset = dragging ? FileDragEdge.approachInset : ScreenLayoutRoutingOptions.standard.localEdgeInset
                guard let previous, boundary.shouldEnter(previous: previous, current: current, otherLocalDisplays: others,
                                                        edgeInset: inset) else {
                    self.traceBlockedEdge(sample, press: dragPress, reason: "legacy-boundary")
                    continue
                }
                guard let edge = ScreenLayoutEdge(rawValue: boundary.side.rawValue) else { continue }
                await self.beginBoundaryCrossing(to: session, dragPress: dragPress, draggedEvent: sample.isDraggedEvent,
                                                 entry: boundary.remoteEntry(from: current), boundary: boundary, displayID: remote.id) {
                    self.pointerControls.permit(edge, bounds: local.bounds, point: current,
                                                dx: current.x - previous.x, dy: current.y - previous.y, local: true)
                }
            }
            guard let self, !self.stopping, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !self.stopping, !Task.isCancelled else { return }
            self.boundaryMonitor = nil
            if self.screenCrossing { self.startBoundaryMonitor() }
            else { self.syncFreeHandoffMonitor() }
        }
    }

    func startInputEnvironmentMonitor() {
        guard inputEnvironmentMonitor == nil else { return }
        inputEnvironmentMonitor = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopping else { return }
                    if let current = try? Self.localInputDisplays(), current != self.inputLocalDisplays {
                        await self.handleLocalDisplayChange(current)
                    }
                }
            }
        ScreenWallpaper.shared.startMonitoring { [weak self] in
            guard let self, !self.stopping else { return }
            for session in self.sessions where session.mainActive {
                session.reannounceWallpapers()
            }
        }
    }

    func handleLocalDisplayChange(_ displays: [InputDisplayDescriptor]) async {
        // Lock/unlock can refresh localized names or reorder NSScreen.screens.
        // Only a changed display identity or frame invalidates input coordinates.
        if receiveOwner != nil || connectionBlocks == [.lockedScreen],
           displays.count == inputLocalDisplays.count, displays.allSatisfy({ display in
            inputLocalDisplays.contains { $0.id == display.id && $0.bounds == display.bounds }
        }) {
            inputLocalDisplays = displays
            return
        }
        inputLocalDisplays = displays
        if inputLocalDisplayID.isEmpty || !displays.contains(where: { $0.id == inputLocalDisplayID }) {
            inputLocalDisplayID = displays.first?.id ?? ""
        }
        layoutPreview.reset()
        inputTopology &+= 1
        if controlSession != nil || receiveOwner != nil {
            stopInput()
            await inputCleanup?.value
            inputError = Self.screenLayoutChangedMessage
        }
        for session in sessions where session.mainActive {
            await session.refreshInputTopology()
        }
        loadScreenLayout()
    }

    func completeBoundaryReturn() {
        activeBoundary = nil
        activeLayoutDisplay = nil
        guard let point = boundaryReturn else { return }
        boundaryReturn = nil
        let operation = inputGeneration, capture = inputCapture
        Task { [weak self] in
            await capture?.close()
            guard let self, self.inputGeneration == operation, self.controlSession == nil else { return }
            if self.inputCapture === capture { self.inputCapture = nil }
            guard AXIsProcessTrusted() else { return }
            if CGWarpMouseCursorPosition(CGPoint(x: point.x, y: point.y)) != .success {
                self.inputError = "已返回本机，但光标复位未完成。"
            }
            MacInputCapture.recouple()
        }
    }

    func reserveInputStack(_ owner: InputStackOwner) throws {
        if let current = inputStackOwner, current != owner { throw InputArbiterError.ownerConflict }
        guard !sessions.contains(where: \.inputReleasePending) else { throw InputArbiterError.ownerConflict }
        if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
        inputStackOwner = owner
    }

    func releaseInputStackIfIdle() async {
        guard inputStackOwner == nil, let lease = inputStackLease else { return }
        for session in sessions { await session.waitForInputRelease() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while mouseHardware.helperRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard inputStackOwner == nil, inputStackLease === lease, !mouseHardware.helperRunning else { return }
        inputStackLease = nil
        lease.close()
    }

    func stopInput() {
        layoutPreview.reset()
        mouseHardware.refreshMXRemap()
        mouseHardware.requestLocalG502Stop()
        mouseHardware.stopInputDiversion()
        inputGeneration += 1
        stopFreeHandoffMonitor()
        stopBoundaryMonitor()
        fileDragSource.controlEnded()
        screenCrossing = false; boundaryPoint = nil
        layoutLoad?.cancel(); layoutLoad = nil
        layoutController?.close(); layoutController = nil
        routingLayout = nil; routingLayoutScene = nil; activeLayoutDisplay = nil
        usesArbitraryScreenLayout = false
        activeBoundary = nil; boundaryReturn = nil
        let capture = inputCapture; inputCapture = nil; capture?.stop()
        let owner = controlSession; controlSession = nil
        owner?.inputSource?.cancelLease()
        receiveOwner?.revokeInputTarget()
        receiveOwner = nil
        for session in sessions { session.revokeInputTarget() }
        inputStackOwner = nil
        inputPhase = .idle
        inputStatus = ""
        let lease = inputStackLease; inputStackLease = nil
        let retiringSessions = sessions
        let previous = inputCleanup
        let token = UUID()
        inputCleanupToken = token
        inputCleanup = Task { [weak self] in
            await previous?.value
            await capture?.close()
            for session in retiringSessions { await session.waitForInputRelease() }
            await self?.mouseHardware.waitForInputDiversionStop()
            while self?.mouseHardware.helperRunning == true { try? await Task.sleep(for: .milliseconds(100)) }
            lease?.close()
            if let self, self.inputCleanupToken == token {
                self.inputCleanup = nil
                self.inputCleanupToken = nil
            }
        }
    }

    func deliverMouseIntent(_ event: MouseIntentEvent) throws {
        guard inputCanDeliverMouseIntent, let source = controlSession?.inputSource else {
            throw InputControllerError.unavailable
        }
        try source.send(.mouseIntent(event))
    }

    func checkInputDeniedWithoutCapture() async throws -> Bool {
        guard CommandLine.arguments.contains("--pairing-ui-check"), let session = primarySession else {
            throw InputControllerError.unavailable
        }
        return try await session.checkInputDeniedWithoutCapture()
    }

    static func denialMessage(_ denied: InputLeaseDenial) -> String {
        if denied == .wrongTarget { return screenLayoutChangedMessage }
        if denied == .secureInput {
            return "对端因安全输入拒绝了本次控制。请更新对方的 DeskFuse，或在关闭密码框后重试。"
        }
        return denied == .permissionDenied
            ? "请确认对方已开启键鼠共享并允许接收，然后重试。"
            : "对端当前无法授予控制。确认显示器仍可用，且没有其它控制会话后重试。"
    }

    func recordInput(_ error: any Error) {
        recordDiagnostic(error)
        inputError = Self.inputFailureMessage(error)
    }

    static func inputFailureMessage(_ error: any Error) -> String {
        let local = "暂时无法接管键鼠，已回到本机。"
        if let stack = error as? NativeInputStackError {
            switch stack {
            case .alreadyInUse:
                return "另一个 DeskFuse 实例正在使用键鼠。请先退出该实例，再开启键鼠共享。"
            case .unsafeLock, .io:
                return local + "本机的键鼠控制锁不可用，请稍后重试。"
            }
        } else if let capture = error as? MacCaptureError {
            switch capture {
            case .permissionDenied:
                return local + "请在系统设置中允许 \(NativeAppIdentity.displayName) 使用键鼠权限。"
            case .keysHeld:
                return local + "请松开本机所有按键和鼠标按钮后重试。"
            case .secureInput:
                return local + "系统正在使用安全输入。请结束安全输入后重试。"
            case .expired:
                return local + "对端未能及时确认控制，请重新开始控制。"
            case .tapUnavailable:
                return local + "macOS 未能开启键鼠监听，请重新开始控制。"
            case .cursorUnavailable:
                return local + "macOS 未能隐藏本机指针，请重新开始控制。"
            }
        } else if (error as? InputControllerError) == .expired {
            return local + "对端未能及时确认控制，请重新开始控制。"
        } else if let denied = error as? InputLeaseDenial {
            return denialMessage(denied)
        } else if let arbiter = error as? InputArbiterError, arbiter == .ownerConflict {
            return local + "本机正在使用另一项键鼠操作，请结束后重试。"
        } else {
            return local + "请检查连接、对端授权和屏幕布局后重试。"
        }
    }
}
