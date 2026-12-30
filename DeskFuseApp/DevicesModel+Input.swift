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
        NativeScreenLayout.store(
            directory: directory.appendingPathComponent("ScreenLayouts", isDirectory: true),
            sceneKey: sceneKey
        )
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
        fileDragSource.aborted()
        for peer in sessions { peer.cancelIncomingDragForPause() }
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
        !startingInput && !switchingInput && !sessions.contains(where: { $0.isReceivingFileDrag || $0.fileDragSourceID != nil })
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
        guard !stopping, !inputEmergencyPaused, freeHandoffEnabled, sharesLocalKeyboard || sharesLocalMouse, connectionBlocks.isEmpty, !DFDeveloper.enabled,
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
            guard let prefs = runtime?.preferences, env.controlledByPeer == id,
                  !prefs.hasExplicitScreenIncludedPeers(forSceneKey: currentInputSceneStorageKey),
                  !prefs.hasExplicitScreenIncludedPeers(forSceneKey: nil) else { return false }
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

    private func syncFreeHandoffMonitor() {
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
                self.takeOverForLocalInput()
            }
        }
    }

    @discardableResult
    private func takeOverForLocalInput(toward target: DevicesPeerSession? = nil) -> Bool {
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
        // Local edits made while receiving become authoritative only on actual takeover.
        // A receiver will reject a layout which arrives before the controller announcement.
        if usesArbitraryScreenLayout, routingLayoutScene == currentInputSceneKey, let layout = routingLayout {
            let scene = currentInputSceneKey
            let announcements = onlineIncludedScreenSessions.compactMap(\.inputEnvironmentDelivery)
            Task { [weak self] in
                for announcement in announcements { await announcement.value }
                guard let self, !self.stopping, !self.inputEmergencyPaused, self.connectionBlocks.isEmpty,
                      self.currentInputSceneKey == scene, self.routingLayout?.displays == layout.displays,
                      self.canConfigureInputLayout, let env = self.inputEnvironment else { return }
                let included = self.onlineIncludedScreenSessions.filter {
                    env.sameDeskPeers.contains($0.id.fingerprint) && $0.inputPeerLinkLocality != .remoteTunnel
                }
                let allowed = Set(included.map(\.id.fingerprint))
                if !allowed.isEmpty, let shared = try? layout.filteringPeers(allowed) {
                    self.broadcastScreenLayout(shared)
                }
            }
        }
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

        // Enforce strict controller vs controlled separation.
        if next.canConfigureLayout {
            for session in sessions where session.inputReceiving {
                try? session.setInputTargetAllowed(false)
            }
            if let owner = receiveOwner {
                owner.revokeInputTarget()
                releaseReceiveOwner(owner)
            }
            if shouldReloadLayout || !previousCanConfigure || previousSceneKey != next.sceneKey {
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
            if freeHandoffEnabled, !next.pendingTransition, previousSceneKey != next.sceneKey {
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
    }

    func loadScreenLayout(present: Bool = false) {
        layoutLoad?.cancel()
        guard identity != nil, !inputLocalDisplays.isEmpty else { return }
        if present, !canConfigureInputLayout { return }
        let sceneKey = currentInputSceneKey
        let store = arbitraryLayoutStore(for: sceneKey)
        let fallbackStore = sceneKey != .defaultScene ? arbitraryLayoutStore(for: .defaultScene) : nil
        let localDisplays = inputLocalDisplays
        let preferred = primaryScreenSession
        let includedPeerSet = Set(includedScreenPeers.map(\.deviceID.fingerprint))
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
                let layout = try NativeScreenLayout.compose(
                    localDevice: identity.deviceID,
                    localDisplays: localDisplays,
                    peers: layoutPeers,
                    saved: saved,
                    preferredSide: preferred?.remoteScreenSide
                )
                // Composition increments the revision even for an unchanged desk.
                // Keep move history only across identical display geometry in the same scene.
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
                if let saved {
                    self.lastSyncedLayoutRevision = max(self.lastSyncedLayoutRevision, saved.revision)
                }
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
                        guard let self, self.canConfigureInputLayout else { return }
                        self.routingLayout = saved
                        self.usesArbitraryScreenLayout = true
                        self.activeLayoutDisplay = nil
                        self.boundaryPoint = nil
                        controller?.model.setUnavailable(self.unavailableLayoutDisplays(saved))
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

    func addPeerToScreenLayout(_ fingerprint: String) {
        guard !fingerprint.isEmpty, let runtime else { return }
        DFLog.info("input", "屏幕排布加入设备 tag=\(DFLog.tag(fingerprint))")
        let sceneStorageKey = currentInputSceneStorageKey
        let seedPeers = includedScreenPeers.map(\.deviceID.fingerprint)
        var next = runtime.preferences
        next.setPeerIncludedInScreenLayout(
            true,
            fingerprint: fingerprint,
            sceneKey: sceneStorageKey,
            seedPeers: seedPeers
        )
        runtime.updatePreferences(next)
        objectWillChange.send()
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
                let revision = max(nowMs, max(self.lastSyncedLayoutRevision, pruned.revision) &+ 1)
                if let retargeted = try? pruned.retargeted(toLocalDevice: identity.deviceID, revision: revision) {
                    try? await targetStore.save(retargeted)
                    self.lastSyncedLayoutRevision = revision
                    self.broadcastScreenLayout(retargeted)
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
              !savingLayoutMove, !inputControlling, canChangeLocalInput,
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
        await moveDeviceInScreenLayout(deviceFingerprint: previous.localDevice, dx: 0, dy: 0, restoring: previous, redo: redo)
    }

    /// Directly repositions all displays of a device in 2D layout space, attaches flush to
    /// the nearest non-overlapping edge, and persists the updated arbitrary layout.
    func moveDeviceInScreenLayout(deviceFingerprint: String, dx: Double, dy: Double,
                                  restoring: ScreenLayout? = nil, redo: Bool = false) async {
        guard canMoveInputScreens, let current = routingLayout, let identity else { return }
        let scene = currentInputSceneKey
        let targetStore = arbitraryLayoutStore(for: scene)
        let keepHistory = hasLayoutHistory
        savingLayoutMove = true
        defer { savingLayoutMove = false }
        do {
            let moved = try restoring ?? current.movingDevice(
                deviceFingerprint: deviceFingerprint,
                dx: dx,
                dy: dy,
                ignoring: unavailableLayoutDisplays(current)
            )
            let nowMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
            let revision = max(nowMs, max(lastSyncedLayoutRevision, moved.revision) &+ 1)
            let updated = try moved.retargeted(toLocalDevice: identity.deviceID, revision: revision)
            try await targetStore.save(updated)
            guard currentInputSceneKey == scene, routingLayout?.displays == current.displays, !stopping,
                  showsInputLayout, !inputControlling, !inputEmergencyPaused else { return }
            if !keepHistory { layoutUndo.removeAll(); layoutRedo.removeAll() }
            if restoring == nil {
                layoutRedo.removeAll()
                layoutUndo.append(current)
                if layoutUndo.count > 30 { layoutUndo.removeFirst() }
            } else if redo {
                _ = layoutRedo.popLast()
                layoutUndo.append(current)
            } else {
                _ = layoutUndo.popLast()
                layoutRedo.append(current)
            }
            layoutHistoryScene = scene
            layoutHistoryRevision = revision
            lastSyncedLayoutRevision = revision
            routingLayout = updated
            usesArbitraryScreenLayout = true
            activeLayoutDisplay = nil
            boundaryPoint = nil
            inputError = nil
            layoutController?.model.apply(updated)
            layoutController?.model.setUnavailable(unavailableLayoutDisplays(updated))

            // Keep legacy remoteScreenSide roughly aligned when a direct seam connects local & peer.
            let localFingerprint = identity.deviceID.fingerprint
            for session in sessions where session.mainActive {
                let peerFingerprint = session.peer.deviceID.fingerprint
                guard let seam = updated.allSeams().first(where: {
                    $0.source.deviceFingerprint == localFingerprint
                        && $0.target.deviceFingerprint == peerFingerprint
                }) else { continue }
                let side: ScreenSide = switch seam.sourceEdge {
                case .left: .left
                case .right: .right
                case .above: .above
                case .below: .below
                }
                if session.remoteScreenSide != side {
                    restoringScreenLayout = true
                    session.remoteScreenSide = side
                    restoringScreenLayout = false
                }
            }
            broadcastScreenLayout(updated)
        } catch {
            inputError = NativeScreenLayout.message(for: error)
        }
    }

    func broadcastScreenLayout(_ layout: ScreenLayout) {
        guard canConfigureInputLayout else { return }
        let nowMs = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
        let revision = max(nowMs, max(lastSyncedLayoutRevision, layout.revision))
        lastSyncedLayoutRevision = revision
        let sameDesk = inputEnvironment?.sameDeskPeers
        for session in sessions where session.mainActive && session.screenLayoutSyncAvailable {
            let fp = session.peer.deviceID.fingerprint
            guard sameDesk?.contains(fp) ?? true, isPeerIncludedInScreenLayout(fp) else { continue }
            if freeHandoffEnabled, session.inputPeerLinkLocality == .remoteTunnel { continue }
            session.sendScreenLayout(layout, revision: revision)
        }
    }

    func syncSavedScreenLayoutToPeer(_ session: DevicesPeerSession) {
        guard canConfigureInputLayout, session.mainActive, session.screenLayoutSyncAvailable,
              routingLayoutScene == currentInputSceneKey, usesArbitraryScreenLayout, let layout = routingLayout else { return }
        if freeHandoffEnabled, session.inputPeerLinkLocality == .remoteTunnel { return }
        let peerFP = session.peer.deviceID.fingerprint
        guard inputEnvironment?.sameDeskPeers.contains(peerFP) ?? true,
              isPeerIncludedInScreenLayout(peerFP) else { return }
        guard layout.displays.contains(where: { $0.deviceFingerprint == peerFP }) else { return }
        let revision = max(lastSyncedLayoutRevision, max(layout.revision, 1))
        lastSyncedLayoutRevision = revision
        session.sendScreenLayout(layout, revision: revision)
    }

    func receiveRemoteScreenLayout(_ payload: Data, revision: UInt64, from session: DevicesPeerSession) async {
        // Local edits do not authorize a receiver to overwrite the active controller's layout.
        guard !canConfigureInputLayout, !inputEmergencyPaused, !savingLayoutMove,
              inputEnvironment?.controlledByPeer == session.peer.deviceID.fingerprint,
              inputEnvironment?.pendingTransition != true else { return }
        if freeHandoffEnabled, session.inputPeerLinkLocality == .remoteTunnel { return }
        guard !inputControlling, let identity, !inputLocalDisplays.isEmpty else { return }
        guard revision > lastSyncedLayoutRevision else { return }
        let scene = currentInputSceneKey
        let targetStore = arbitraryLayoutStore(for: scene)
        do {
            let remote = try ScreenLayoutStore.decode(payload)
            let retargeted = try remote.retargeted(toLocalDevice: identity.deviceID, revision: revision)
            let sameDesk = inputEnvironment?.sameDeskPeers
            var layoutPeers: [ScreenLayoutPeerDisplays] = []
            for peerSession in sessions where peerSession.mainActive && !peerSession.inputRemoteDisplays.isEmpty {
                let peerFP = peerSession.peer.deviceID.fingerprint
                guard sameDesk?.contains(peerFP) ?? true else { continue }
                if let peer = try? ScreenLayoutPeerDisplays(device: peerSession.peer.deviceID, displays: peerSession.inputRemoteDisplays) {
                    layoutPeers.append(peer)
                }
            }
            let merged = try NativeScreenLayout.compose(
                localDevice: identity.deviceID,
                localDisplays: inputLocalDisplays,
                peers: layoutPeers,
                saved: retargeted,
                preferredSide: primarySession?.remoteScreenSide
            )
            lastSyncedLayoutRevision = revision
            try await targetStore.save(merged)
            guard !stopping, !canConfigureInputLayout, !inputControlling, !inputEmergencyPaused,
                  currentInputSceneKey == scene, revision == lastSyncedLayoutRevision,
                  inputEnvironment?.controlledByPeer == session.id.fingerprint else { return }
            routingLayoutScene = scene
            routingLayout = merged
            usesArbitraryScreenLayout = true
            activeLayoutDisplay = nil
            boundaryPoint = nil
            layoutController?.model.apply(merged)
            layoutController?.model.setUnavailable(unavailableLayoutDisplays(merged))

            let localFingerprint = identity.deviceID.fingerprint
            for peerSession in sessions where peerSession.mainActive {
                let peerFingerprint = peerSession.peer.deviceID.fingerprint
                guard let seam = merged.allSeams().first(where: {
                    $0.source.deviceFingerprint == localFingerprint
                        && $0.target.deviceFingerprint == peerFingerprint
                }) else { continue }
                let side: ScreenSide = switch seam.sourceEdge {
                case .left: .left
                case .right: .right
                case .above: .above
                case .below: .below
                }
                if peerSession.remoteScreenSide != side {
                    restoringScreenLayout = true
                    peerSession.remoteScreenSide = side
                    restoringScreenLayout = false
                }
            }
        } catch {
            recordDiagnostic("remote screen layout sync ignored: \(error)")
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
        guard !stopping, !inputEmergencyPaused, connectionBlocks.isEmpty,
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
            guard !inputEmergencyPaused, sharesLocalMouse else { return }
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
        guard canConfigureInputLayout else {
            inputError = "暂时无法跨屏，请确认对方已松开按键并允许接收键鼠。"
            return
        }
        guard !inputEmergencyPaused, sharesLocalMouse || (sharesLocalKeyboard && fileDrag == nil && crossing == nil && boundary == nil) else { return }
        let requestedID = crossing?.targetKey.displayID ?? displayID
        if !startingInput, let requestedID {
            inputRetryDisplay = try? ScreenLayoutDisplayKey(device: session.id, displayID: requestedID)
        }
        guard !startingInput, !stopping else { return }
        if let owner = controlSession {
            guard fileDrag == nil else { return }
            if owner !== session {
                await switchInputControl(to: session, entry: entry, crossing: crossing, displayID: requestedID)
            } else if let requestedID, owner.inputSource?.lease?.displayID != requestedID {
                endInputControl()
                await beginInputControl(session: session, entry: entry, boundary: boundary, crossing: crossing, displayID: requestedID)
            }
            return
        }
        guard receiveOwner == nil else {
            inputError = "本机正在接收“\(receiveOwner?.peer.name ?? "设备")”的键鼠。请先关闭接收，再开始控制。"
            return
        }
        guard session.inputAvailable else {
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
        @MainActor func dragIsCurrent(_ drag: FileDragSourceCoordinator.Carry) -> Bool {
            sharesLocalMouse && session.fileDragAvailable && drag.isCurrent(forwardsFn: session.inputAppleFnAvailable)
        }
        @MainActor func canStartCapture() -> Bool {
            guard !stopping, operation == inputGeneration, !Task.isCancelled, !inputEmergencyPaused,
                  canConfigureInputLayout, connectionBlocks.isEmpty, controlSession == nil, receiveOwner == nil,
                  !sessions.contains(where: \.inputReleasePending), session.mainActive, session.inputAvailable else { return false }
            if let fileDrag, !dragIsCurrent(fileDrag) { return false }
            guard let scene = handoffScene else { return true }
            let permissions = MacInputEnvironment.cached()
            guard freeHandoffEnabled, currentInputSceneKey == scene, isLocalDeskTarget(session),
                  permissions.accessibilityTrusted, permissions.listenAccess,
                  runtime?.preferences.isFeatureEnabled(.input) == true,
                  isPeerIncludedInScreenLayout(session.id.fingerprint) else { return false }
            if let crossing {
                guard routingLayoutScene == scene, let layout = routingLayout,
                      layout.display(crossing.targetKey) == crossing.target,
                      layout.seams(from: crossing.source).contains(crossing.seam) else { return false }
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
        guard canStartCapture() else { return }
        // Only announce the summary before the lease. Snapshot and serve after the grant.
        if let fileDrag {
            DFLog.info("filedrag", "\(session.logTag) carrying \(fileDrag.summary.items.count) item(s) across")
            guard await fileDragSource.start(fileDrag, session: session) else { return }
            guard canStartCapture() else { fileDragSource.aborted(); return }
        }
        guard let display = InputDisplayDescriptor.controlTarget(in: session.inputRemoteDisplays,
                  requestedID: requestedID, preferredID: session.inputRemoteDisplayID) else {
            if fileDrag != nil { fileDragSource.aborted() }
            inputError = requestedID == nil ? "对端尚未报告可用显示器。" : Self.screenLayoutChangedMessage
            return
        }
        inputRetryDisplay = try? ScreenLayoutDisplayKey(device: session.id, displayID: display.id)
        inputCleanup = nil
        do {
            let permissions = MacInputEnvironment.cached()
            guard permissions.accessibilityTrusted, permissions.listenAccess else { throw MacCaptureError.permissionDenied }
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
            async let captureReady: Void = capture.start()
            if entry != nil && fileDrag == nil { session.requestWakeOnEntry() }
            try await source.request(displayID: display.id, topologyGeneration: session.inputRemoteTopology, bounds: display.bounds)
            try await captureReady
            let capturedAt = NativePairingClock.milliseconds
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout {
                if fileDrag != nil, capture.buffer.dragCancelledLocally { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let grantedAt = NativePairingClock.milliseconds
            if fileDrag != nil, operation == inputGeneration, controlSession === session, capture.buffer.dragCancelledLocally {
                endInputControl()
                return
            }
            guard operation == inputGeneration, controlSession === session,
                  session.inputSource === source, source.phase == .granted, capture.buffer.isActive else {
                throw source.denial ?? InputControllerError.expired
            }
            if let fileDrag {
                guard dragIsCurrent(fileDrag), fileDragSource.captureStarted(capture, for: fileDrag) else {
                    throw InputControllerError.expired
                }
            }
            source.motionRateLimit = pointerControls.rateLimit
            try source.begin(anchor: entry ?? display.bounds.center, held: fileDrag == nil ? [] : [.button(UInt8(FileDragGate.leftButton))])
            activeBoundary = boundary; boundaryEnteredAt = NativePairingClock.milliseconds
            activeLayoutDisplay = crossing?.targetKey ?? (boundary == nil ? try? ScreenLayoutDisplayKey(device: session.id, displayID: display.id) : nil)
            if let key = crossing?.source, let routed = routingLayout?.display(key) {
                layoutCaptureScale = InputAnchor(x: routed.scaleX, y: routed.scaleY)
            }
            inputStatus = "正在控制 \(session.peer.name) · 按 Control+Option+Command+Esc 返回本机"
            drainInputCapture()
            let now = NativePairingClock.milliseconds
            DFLog.info("input", "\(session.logTag) enter total=\(now - startedAt)ms cleanupWait=\(cleanedAt - startedAt)ms "
                + "capture=\(capturedAt - cleanedAt)ms grantWait=\(grantedAt - cleanedAt)ms begin=\(now - grantedAt)ms")
        } catch {
            if fileDrag != nil { fileDragSource.aborted() }
            guard operation == inputGeneration else { return }
            DFLog.info("input", "\(session.logTag) enter failed after \(NativePairingClock.milliseconds - startedAt)ms: \(error)")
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
        guard let old = controlSession, old !== target else { return }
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
                    let activeDisplay = activeLayoutDisplay.flatMap { routingLayout?.display($0) }
                    let gain = pointerControls.gain(for: activeLayoutDisplay)
                    let dx = totals.dx * gain * (activeDisplay.map { layoutCaptureScale.x / $0.scaleX } ?? 1)
                    let dy = totals.dy * gain * (activeDisplay.map { layoutCaptureScale.y / $0.scaleY } ?? 1)
                    let carrying = fileDragSource.isActive && !fileDragSource.hasReleased
                    if let layout = routingLayout, let active = activeLayoutDisplay,
                       carrying || !source.hasHeldControls, NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       case let .cross(crossing) = layout.decision(
                        active: active, previous: source.currentAnchor,
                        current: InputAnchor(x: source.currentAnchor.x + dx, y: source.currentAnchor.y + dy),
                        pointerIsClamped: false, unavailable: unavailableLayoutDisplays(layout)
                       ), carrying || pointerControls.permit(crossing, in: layout, point: source.currentAnchor, dx: dx, dy: dy) {
                        if crossing.intent == .returnLocal {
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
                    if case .release(.button(0)) = event, fileDragSource.isActive { fileDragSource.buttonReleased() }
                }
            }
        } catch {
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

    /// What the buttons/modifiers held at a crossing mean: nothing (ordinary crossing), a Finder file drag to carry
    /// over, or something that must keep the pointer local.
    func fileDragDecision(for session: DevicesPeerSession, sample: MacPointerMonitor.PointerSample) -> FileDragGate.Decision {
        let modifiers = MacInputCapture.hasBlockingHeldControls(
            modifierFlags: CGEventSource.flagsState(.hidSystemState), forwardsFn: session.inputAppleFnAvailable, buttonIsDown: { _ in false })
        let buttons = Self.heldMouseButtons()
        // Never reinterpret an old drag as a normal move, or a queued move as
        // a drag that only began after the pointer had already reached the edge.
        guard !buttons.isEmpty else { return modifiers || sample.leftDragPress != nil ? .blocked : .free }
        guard sample.leftDragPress != nil, session.fileDragAvailable, !fileDragSource.isActive else { return .blocked }
        let probe = FileDragPasteboard.probe(heldButtons: buttons, modifierHeld: modifiers, baseline: fileDragBaseline)
        return FileDragGate.decide(probe, peerSupportsFileDrag: true)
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

    func startBoundaryMonitor() {
        boundaryMonitor?.cancel()
        // Left-drag samples are needed so a Finder drag reaching the edge is seen; `fileDragDecision` still blocks every other drag.
        fileDragBaseline.reset()
        let nextPress = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) &+ 1
        fileDragBaseline.observe(anyButtonDown: !Self.heldMouseButtons().isEmpty, changeCount: FileDragPasteboard.board.changeCount)
        let pointer = MacPointerMonitor(includeLeftDrag: true)
        boundaryMonitor = Task { [weak self] in
            defer { pointer.stop() }
            var baselinePress = nextPress
            for await sample in pointer.samples {
                guard let self else { return }
                guard self.sharesLocalMouse, !Task.isCancelled else { return }
                if sample.buttonChanged {
                    baselinePress = sample.leftDragPress ?? (CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) &+ 1)
                    self.fileDragBaseline.observe(anyButtonDown: false, changeCount: FileDragPasteboard.board.changeCount)
                    continue
                }
                // The newest-only feed may skip an entire up/down pair. A window
                // drag must never inherit files from the previous press.
                if let press = sample.leftDragPress, press != baselinePress { continue }
                let permissions = MacInputEnvironment.cached()
                guard permissions.accessibilityTrusted, permissions.listenAccess else {
                    self.setScreenCrossing(false)
                    self.inputError = "输入权限已撤回，已关闭自动跨屏。"
                    return
                }
                guard self.screenInputAvailable || self.temporaryHandoffNeighbor != nil,
                      !self.inputEmergencyPaused, self.connectionBlocks.isEmpty,
                      (self.screenCrossing ? self.receiveOwner == nil : self.freeHandoffEnabled),
                      !self.inputControlling, !self.startingInput,
                      NativePairingClock.milliseconds >= self.boundaryCooldown else {
                    self.boundaryPoint = nil; continue
                }
                let current = InputAnchor(x: sample.location.x, y: sample.location.y)
                let previous = ScreenLayout.effectivePreviousAnchor(
                    previous: self.boundaryPoint,
                    current: current,
                    deltaX: sample.deltaX,
                    deltaY: sample.deltaY
                )
                self.boundaryPoint = current
                if let layout = self.routingLayout {
                    guard self.routingLayoutScene == self.currentInputSceneKey,
                          let previous, let localDisplay = layout.localDisplay(containing: current),
                          case let .cross(crossing) = layout.decision(
                            active: localDisplay.key, previous: previous, current: current,
                            pointerIsClamped: true, unavailable: self.unavailableLayoutDisplays(layout)
                          ), crossing.intent == .enterRemote || crossing.intent == .switchRemote,
                          let target = self.sessionForFingerprint(crossing.target.deviceFingerprint) else { continue }
                    let held = self.fileDragDecision(for: target, sample: sample)
                    guard held != .blocked, held == .fileDrag || self.pointerControls.permit(
                        crossing, in: layout, point: current, dx: current.x - previous.x, dy: current.y - previous.y
                    ) else { continue }
                    let carry = held == .fileDrag ? FileDragSourceCoordinator.carryFromPasteboard(press: sample.leftDragPress) : nil
                    if held == .fileDrag, carry == nil { DFLog.info("filedrag", "carry unavailable (pasteboard unreadable or selection cannot travel)"); continue }
                    guard self.prepareLocalCrossing(to: target) else { continue }
                    self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                    await self.beginInputControl(session: target, entry: crossing.entry, crossing: crossing, fileDrag: carry)
                    if !self.inputControlling { self.activeLayoutDisplay = nil }
                    continue
                }
                // Without a composed layout, only the already elected controller has a legacy seam.
                guard self.screenCrossing,
                      let local = self.inputLocalDisplays.first(where: { $0.id == self.inputLocalDisplayID })
                    ?? self.inputLocalDisplays.first else { continue }
                guard let session = self.onlineIncludedScreenSessions.first(where: { !$0.inputRemoteDisplays.isEmpty }),
                      let remote = session.inputRemoteDisplays.first(where: { $0.id == session.inputRemoteDisplayID })
                        ?? session.inputRemoteDisplays.first else { continue }
                let boundary = ScreenBoundary(local: local.bounds, remote: remote.bounds, side: session.remoteScreenSide)
                let others = self.inputLocalDisplays.filter { $0.id != local.id }.map(\.bounds)
                guard let previous, boundary.shouldEnter(previous: previous, current: current, otherLocalDisplays: others) else { continue }
                let held = self.fileDragDecision(for: session, sample: sample)
                guard held != .blocked, let edge = ScreenLayoutEdge(rawValue: boundary.side.rawValue),
                      held == .fileDrag || self.pointerControls.permit(edge, bounds: local.bounds, point: current,
                                                                      dx: current.x - previous.x, dy: current.y - previous.y, local: true) else { continue }
                let carry = held == .fileDrag ? FileDragSourceCoordinator.carryFromPasteboard(press: sample.leftDragPress) : nil
                if held == .fileDrag, carry == nil { DFLog.info("filedrag", "carry unavailable (pasteboard unreadable or selection cannot travel)"); continue }
                guard self.prepareLocalCrossing(to: session) else { continue }
                self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                await self.beginInputControl(session: session, entry: boundary.remoteEntry(from: current), boundary: boundary, displayID: remote.id, fileDrag: carry)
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
