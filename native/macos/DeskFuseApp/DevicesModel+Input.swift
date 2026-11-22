import AppKit
import ApplicationServices
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

extension DevicesModel {
    func controlSourceChanged(_ session: DevicesPeerSession, source: NativeInputController) {
        guard controlSession === session, session.inputSource === source else { return }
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
            boundaryCooldown = NativePairingClock.milliseconds + 750
        case .closed: inputStatus = "控制已停止"
        case .controlling: break
        }
        if let deadline = source.captureDeadline {
            inputCapture?.buffer.updateDeadline(deadline, now: NativePairingClock.milliseconds)
        } else {
            inputCapture?.stop()
        }
        if let failure = source.failure {
            diagnosticError = failure
            inputError = "键鼠控制已停止。请检查连接和对端授权，再重新连接；仍失败时复制诊断并反馈。"
        } else if let denied = source.denial {
            inputError = denied == .permissionDenied
                ? "对端尚未允许控制。请先在对端开启接收，再重试。"
                : "对端当前无法授予控制。确认显示器仍可用，且没有其它控制会话后重试。"
        }
        if (source.phase == .idle || source.phase == .closed), !startingInput, !switchingInput {
            controlSession = nil
            inputCapture?.stop(); inputCapture = nil
            session.discardControlSource()
            if inputStackOwner == .control(session.id) { inputStackOwner = nil }
            Task { await releaseInputStackIfIdle() }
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
        NativeScreenLayout.store(directory: directory.appendingPathComponent("ScreenLayouts", isDirectory: true))
    }

    func loadScreenLayout(present: Bool = false) {
        layoutLoad?.cancel()
        guard identity != nil, !inputLocalDisplays.isEmpty else { return }
        let store = arbitraryLayoutStore
        let localDisplays = inputLocalDisplays
        let preferred = primarySession
        var layoutPeers: [ScreenLayoutPeerDisplays] = []
        for session in sessions where session.mainActive && !session.inputRemoteDisplays.isEmpty {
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
                let saved = try await store.load()
                guard !Task.isCancelled, let self, let identity = self.identity else { return }
                let layout = try NativeScreenLayout.compose(
                    localDevice: identity.deviceID,
                    localDisplays: localDisplays,
                    peers: layoutPeers,
                    saved: saved,
                    preferredSide: preferred?.remoteScreenSide
                )
                self.routingLayout = layout
                self.usesArbitraryScreenLayout = saved != nil
                let unavailable = self.unavailableLayoutDisplays(layout)
                if present {
                    self.setScreenCrossing(false)
                    let controller = ScreenLayoutWindowController(
                        store: store,
                        layout: layout,
                        unavailable: unavailable,
                        deviceNames: deviceNames
                    )
                    controller.model.didSave = { [weak self, weak controller] saved in
                        guard let self else { return }
                        self.routingLayout = saved
                        self.usesArbitraryScreenLayout = true
                        self.activeLayoutDisplay = nil
                        self.boundaryPoint = nil
                        controller?.model.setUnavailable(self.unavailableLayoutDisplays(saved))
                    }
                    self.layoutController?.close()
                    self.layoutController = controller
                    controller.present()
                } else if let controller = self.layoutController {
                    controller.model.setUnavailable(unavailable)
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
        for session in sessions where session.mainActive {
            for display in session.inputRemoteDisplays {
                if let key = try? ScreenLayoutDisplayKey(device: session.peer.deviceID, displayID: display.id) {
                    available.insert(key)
                }
            }
        }
        return Set(layout.displays.filter { !available.contains($0.key) }.map(\.key))
    }

    func showScreenLayout() { loadScreenLayout(present: true) }

    func setScreenCrossing(_ enabled: Bool) {
        if enabled {
            guard inputCleanup == nil, inputAvailable, receiveOwner == nil, !inputControlling,
                  inputStackOwner == nil || inputStackOwner == .armed,
                  AXIsProcessTrusted(), CGPreflightListenEventAccess() else {
                inputError = inputCleanup != nil
                    ? "正在释放上一次键鼠会话，请稍候再开启跨屏。"
                    : inputStackOwner != nil
                        ? "本机输入锁正在被键鼠接收或控制使用。请先关闭那项操作。"
                        : "请先连接、关闭本机接收控制，并允许辅助功能和输入监控，再开启跨屏。"
                return
            }
            do {
                if inputStackOwner == nil { inputStackOwner = .armed }
                if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
            } catch { recordInput(error); return }
        } else {
            if controlSession != nil { endInputControl() }
            if inputStackOwner == .armed { inputStackOwner = nil; Task { await releaseInputStackIfIdle() } }
        }
        screenCrossing = enabled; boundaryPoint = nil
        if enabled { startBoundaryMonitor() } else { boundaryMonitor?.cancel(); boundaryMonitor = nil }
        if !enabled, activeBoundary != nil || activeLayoutDisplay != nil { endInputControl() }
    }

    func setInputReceiving(_ allowed: Bool, peer: TrustedPeer) {
        guard let session = pool.session(for: peer.deviceID) else { return }
        if !allowed {
            try? session.setInputTargetAllowed(false)
            if receiveOwner === session {
                receiveOwner = nil
                if inputStackOwner == .receive(session.id) { inputStackOwner = nil }
                Task { await releaseInputStackIfIdle() }
            }
            return
        }
        if let owner = receiveOwner, owner !== session {
            inputError = "本机键鼠接收正由“\(owner.peer.name)”使用。请先关闭那边的接收，再开启这台设备。"
            return
        }
        guard inputCleanup == nil else {
            inputError = "正在释放上一次键鼠会话，请稍候再开启接收。"; return
        }
        guard !sessions.contains(where: \.inputReleasePending) else {
            inputError = "上一台设备的按键正在释放，请稍候再开启接收。"; return
        }
        guard inputStackOwner == nil || inputStackOwner == .armed else {
            inputError = "本机输入锁正在被另一项键鼠操作使用。请先关闭它。"; return
        }
        guard !inputControlling else {
            inputError = "本机正在控制另一台设备，不能同时接收键鼠。"; return
        }
        guard session.inputAvailable else {
            inputError = "这台设备的输入会话尚未就绪。"; return
        }
        guard CGPreflightPostEventAccess() else {
            inputError = "请在系统设置的辅助功能中允许 DeskFuse Native Dev，再开启接收。"; return
        }
        screenCrossing = false; boundaryPoint = nil
        boundaryMonitor?.cancel(); boundaryMonitor = nil
        if inputStackOwner == .armed { inputStackOwner = nil }
        do {
            if inputStackOwner == nil { inputStackOwner = .receive(session.id) }
            if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
            try session.setInputTargetAllowed(true)
            receiveOwner = session
        } catch {
            receiveOwner = nil
            inputStackOwner = nil
            recordInput(error)
        }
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
                           boundary: ScreenBoundary? = nil, crossing: ScreenLayoutCrossing? = nil) async {
        guard !startingInput, !stopping else { return }
        if let owner = controlSession {
            if owner !== session {
                await switchInputControl(to: session, entry: entry, crossing: crossing)
            }
            return
        }
        guard receiveOwner == nil else {
            inputError = "本机正在接收“\(receiveOwner?.peer.name ?? "设备")”的键鼠。请先关闭接收，再开始控制。"
            return
        }
        guard session.inputAvailable, !session.inputRemoteDisplays.isEmpty else {
            inputError = "这台设备的输入会话尚未就绪。"; return
        }
        let display = session.inputRemoteDisplays.first(where: { $0.id == session.inputRemoteDisplayID })
            ?? session.inputRemoteDisplays.first
        guard let display else { inputError = "对端尚未报告可用显示器。"; return }
        if session.inputRemoteDisplayID != display.id { session.inputRemoteDisplayID = display.id }
        startingInput = true; inputError = nil; switchingInput = false
        inputGeneration += 1; let operation = inputGeneration
        await inputCleanup?.value
        defer { startingInput = false }
        guard !stopping, operation == inputGeneration, !Task.isCancelled,
              receiveOwner == nil, session.mainActive, session.inputAvailable else { return }
        inputCleanup = nil
        do {
            guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else { throw MacCaptureError.permissionDenied }
            if inputStackOwner == .armed {
                if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
                inputStackOwner = .control(session.id)
            } else {
                try reserveInputStack(.control(session.id))
            }
            let source = try session.prepareControlSource()
            controlSession = session
            try await source.request(displayID: display.id, topologyGeneration: session.inputRemoteTopology, bounds: display.bounds)
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard operation == inputGeneration, controlSession === session,
                  session.inputSource === source, source.phase == .granted else {
                throw InputControllerError.expired
            }
            try source.begin(anchor: entry ?? display.bounds.center)
            activeBoundary = boundary; boundaryEnteredAt = NativePairingClock.milliseconds
            activeLayoutDisplay = crossing?.targetKey
            if let key = crossing?.source, let routed = routingLayout?.display(key) {
                layoutCaptureScale = InputAnchor(x: routed.scaleX, y: routed.scaleY)
            }
            try startCapture(source: source, session: session, operation: operation)
            inputStatus = "正在控制 \(session.peer.name) · 按 Control+Option+Command+Esc 返回本机"
        } catch {
            abortControlAttempt(session: session, error: error)
        }
    }

    func startCapture(source: NativeInputController, session: DevicesPeerSession, operation: Int) throws {
        guard let deadline = source.captureDeadline else { throw InputControllerError.expired }
        let capture = MacInputCapture(deadline: deadline) { [weak self] in
            Task { @MainActor in self?.drainInputCapture() }
        }
        inputCapture?.stop()
        inputCapture = capture
        Task { [weak self] in
            do {
                try await capture.start()
                guard let self, operation == self.inputGeneration, self.controlSession === session,
                      source.canCapture else { await capture.close(); return }
            } catch {
                guard let self, operation == self.inputGeneration else { return }
                self.inputCapture = nil
                self.abortControlAttempt(session: session, error: error)
            }
        }
    }

    func abortControlAttempt(session: DevicesPeerSession, error: any Error) {
        inputCapture?.stop(); inputCapture = nil
        if controlSession === session {
            controlSession = nil
            if session.inputSource?.phase == .idle {
                session.discardControlSource()
            } else {
                session.stopControlSource()
            }
        }
        if inputStackOwner == .control(session.id) { inputStackOwner = nil }
        inputPhase = .idle
        recordInput(error)
        Task { await releaseInputStackIfIdle() }
    }

    func switchInputControl(to target: DevicesPeerSession, entry: InputAnchor?,
                            crossing: ScreenLayoutCrossing? = nil) async {
        guard let old = controlSession, old !== target else { return }
        guard receiveOwner == nil else {
            inputError = "本机正在接收键鼠，无法切换控制。"; return
        }
        startingInput = true; switchingInput = true; inputError = nil
        inputGeneration += 1; let operation = inputGeneration
        defer { startingInput = false; switchingInput = false }
        mouseHardware.stopInputDiversion()
        let capture = inputCapture; inputCapture = nil; capture?.stop()
        let oldSource = old.inputSource
        if oldSource?.phase == .controlling || oldSource?.phase == .granted {
            oldSource?.release()
        } else if oldSource?.phase == .requesting {
            oldSource?.stop()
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
            oldSource?.stop()
            old.stopControlSource()
            controlSession = nil
            inputStackOwner = nil
            inputPhase = .idle
            inputCapture = nil
            inputError = "释放“\(old.peer.name)”的控制超时，已停在本机，未申请新的控制。"
            await capture?.close()
            Task { await releaseInputStackIfIdle() }
            return
        }
        await capture?.close()
        old.discardControlSource()
        guard inputStackOwner == .control(old.id) else {
            controlSession = nil
            inputError = "本机输入锁的归属已变化，已停在本机。"
            Task { await releaseInputStackIfIdle() }
            return
        }
        inputStackOwner = .control(target.id)
        controlSession = target
        let display = target.inputRemoteDisplays.first(where: { $0.id == target.inputRemoteDisplayID })
            ?? target.inputRemoteDisplays.first
        guard let display else {
            controlSession = nil; inputStackOwner = nil
            inputError = "对端尚未报告可用显示器，已停在本机。"
            Task { await releaseInputStackIfIdle() }
            return
        }
        if target.inputRemoteDisplayID != display.id { target.inputRemoteDisplayID = display.id }
        do {
            let source = try target.prepareControlSource()
            try await source.request(displayID: display.id, topologyGeneration: target.inputRemoteTopology, bounds: display.bounds)
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard operation == inputGeneration, controlSession === target,
                  target.inputSource === source, source.phase == .granted else {
                throw InputControllerError.expired
            }
            try source.begin(anchor: entry ?? display.bounds.center)
            activeBoundary = nil
            boundaryReturn = nil
            boundaryEnteredAt = NativePairingClock.milliseconds
            activeLayoutDisplay = crossing?.targetKey
            // Preserve the physical source display's scale across peer hops.
            try startCapture(source: source, session: target, operation: operation)
            inputStatus = "正在控制 \(target.peer.name) · 按 Control+Option+Command+Esc 返回本机"
        } catch {
            controlSession = nil
            inputStackOwner = nil
            if target.inputSource?.phase == .idle {
                target.discardControlSource()
            } else {
                target.stopControlSource()
            }
            inputPhase = .idle
            recordInput(error)
            Task { await releaseInputStackIfIdle() }
        }
    }

    func endInputControl() {
        mouseHardware.stopInputDiversion()
        inputGeneration += 1
        let operation = inputGeneration
        let capture = inputCapture; inputCapture = nil; capture?.stop()
        guard let session = controlSession else {
            inputStatus = "已返回本机"
            Task { await releaseInputStackIfIdle() }
            return
        }
        controlSession = nil
        let source = session.inputSource
        if source?.phase == .controlling || source?.phase == .granted { source?.release() }
        else if source?.phase == .requesting { source?.stop() }
        inputStatus = "已停止捕获，正在等待对端释放确认"
        if inputStackOwner == .control(session.id) { inputStackOwner = nil }
        let previous = inputCleanup
        let token = UUID()
        inputCleanupToken = token
        inputCleanup = Task { [weak self] in
            await previous?.value
            await capture?.close()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while let phase = session.inputSource?.phase,
                  phase == .releasing || phase == .requesting,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard let self else { return }
            if operation == self.inputGeneration, self.controlSession == nil {
                let phase = session.inputSource?.phase
                if phase == .controlling || phase == .granted { session.inputSource?.release() }
                else if phase == .releasing || phase == .requesting { session.inputSource?.stop() }
                session.discardControlSource()
                self.inputPhase = .idle
            }
            await self.releaseInputStackIfIdle()
            if self.inputCleanupToken == token {
                self.inputCleanup = nil
                self.inputCleanupToken = nil
            }
        }
    }

    func drainInputCapture() {
        guard let capture = inputCapture, let session = controlSession, let source = session.inputSource else {
            inputCapture?.stop(); inputCapture = nil
            return
        }
        let batch = capture.buffer.drain()
        if let reason = batch.stopped {
            if source.canCapture { source.release() }
            inputStatus = reason == .emergency ? "已返回本机" : "捕获已停止"
            if ![.localStop, .emergency].contains(reason) {
                inputError = "系统输入捕获已中断，已停止远端控制。检查输入监控、辅助功能或安全输入状态后重试。"
            }
            return
        }
        guard source.canCapture else { capture.stop(); return }
        do {
            for event in batch.events {
                switch event {
                case let .motion(totals):
                    let activeDisplay = activeLayoutDisplay.flatMap { routingLayout?.display($0) }
                    let dx = totals.dx * (activeDisplay.map { layoutCaptureScale.x / $0.scaleX } ?? 1)
                    let dy = totals.dy * (activeDisplay.map { layoutCaptureScale.y / $0.scaleY } ?? 1)
                    if let layout = routingLayout, let active = activeLayoutDisplay,
                       !source.hasHeldControls, NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       case let .cross(crossing) = layout.decision(
                        active: active, previous: source.currentAnchor,
                        current: InputAnchor(x: source.currentAnchor.x + dx, y: source.currentAnchor.y + dy),
                        pointerIsClamped: false, unavailable: unavailableLayoutDisplays(layout)
                       ) {
                        if crossing.intent == .returnLocal {
                            boundaryReturn = crossing.entry
                            endInputControl(); return
                        }
                        if crossing.intent == .switchRemote,
                           let target = sessionForFingerprint(crossing.target.deviceFingerprint) {
                            if target === session {
                                switchRemoteDisplay(crossing)
                            } else {
                                Task { await self.switchInputControl(to: target, entry: crossing.entry, crossing: crossing) }
                            }
                            return
                        }
                    }
                    if let boundary = activeBoundary, !source.hasHeldControls,
                       NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       boundary.shouldReturn(anchor: source.currentAnchor, dx: dx, dy: dy) {
                        boundaryReturn = boundary.localReturn(from: source.currentAnchor)
                        endInputControl(); return
                    }
                    try source.move(dx: dx, dy: dy, scrollX: totals.scrollX, scrollY: totals.scrollY)
                case let .semantic(event): try source.send(event)
                }
            }
        } catch {
            capture.stop(); source.stop(); recordInput(error)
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
            self.activeLayoutDisplay = crossing.target.key
            session.inputRemoteDisplayID = crossing.target.key.displayID
            await self.beginInputControl(session: session, entry: crossing.entry, crossing: crossing)
            if !self.inputControlling { self.activeLayoutDisplay = nil }
        }
    }

    func startBoundaryMonitor() {
        boundaryMonitor?.cancel()
        boundaryMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self else { return }
                guard self.screenCrossing, self.inputAvailable, self.receiveOwner == nil,
                      !self.inputControlling, !self.startingInput,
                      NativePairingClock.milliseconds >= self.boundaryCooldown else {
                    self.boundaryPoint = nil; continue
                }
                guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else {
                    self.screenCrossing = false
                    self.inputError = "输入权限已撤回，已关闭自动跨屏。"
                    continue
                }
                guard let location = CGEvent(source: nil)?.location,
                      let local = self.inputLocalDisplays.first(where: { $0.id == self.inputLocalDisplayID }) else { continue }
                let current = InputAnchor(x: location.x, y: location.y)
                let previous = self.boundaryPoint
                self.boundaryPoint = current
                if let layout = self.routingLayout {
                    guard let previous, let localDisplay = layout.localDisplay(containing: current),
                          case let .cross(crossing) = layout.decision(
                            active: localDisplay.key, previous: previous, current: current,
                            pointerIsClamped: true, unavailable: self.unavailableLayoutDisplays(layout)
                          ), crossing.intent == .enterRemote || crossing.intent == .switchRemote,
                          !MacHIDKeyMap.usageToVirtualKey.values.contains(where: {
                              $0 != MacHIDKeyMap.capsLockVirtualKey && CGEventSource.keyState(.hidSystemState, key: $0)
                          }),
                          !(0..<32).contains(where: {
                              CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: UInt32($0))!)
                          }) else { continue }
                    guard let target = self.sessionForFingerprint(crossing.target.deviceFingerprint) else { continue }
                    self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                    await self.beginInputControl(session: target, entry: crossing.entry, crossing: crossing)
                    if !self.inputControlling { self.activeLayoutDisplay = nil }
                    continue
                }
                guard let session = self.sessions.first(where: { $0.mainActive && !$0.inputRemoteDisplays.isEmpty }),
                      let remote = session.inputRemoteDisplays.first(where: { $0.id == session.inputRemoteDisplayID })
                        ?? session.inputRemoteDisplays.first else { continue }
                let boundary = ScreenBoundary(local: local.bounds, remote: remote.bounds, side: session.remoteScreenSide)
                let others = self.inputLocalDisplays.filter { $0.id != local.id }.map(\.bounds)
                guard let previous, boundary.shouldEnter(previous: previous, current: current, otherLocalDisplays: others) else { continue }
                guard !MacHIDKeyMap.usageToVirtualKey.values.contains(where: {
                    $0 != MacHIDKeyMap.capsLockVirtualKey && CGEventSource.keyState(.hidSystemState, key: $0)
                }), !(0..<32).contains(where: {
                    CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: UInt32($0))!)
                }) else { continue }
                self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                await self.beginInputControl(session: session, entry: boundary.remoteEntry(from: current), boundary: boundary)
            }
        }
    }

    func startInputEnvironmentMonitor() {
        guard inputEnvironmentMonitor == nil else { return }
        inputEnvironmentMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.stopping else { return }
                if let current = try? Self.localInputDisplays(), current != self.inputLocalDisplays {
                    await self.handleLocalDisplayChange(current)
                }
                if let owner = self.receiveOwner, owner.inputReceiving, !CGPreflightPostEventAccess() {
                    try? owner.setInputTargetAllowed(false)
                    self.receiveOwner = nil
                    if self.inputStackOwner == .receive(owner.id) { self.inputStackOwner = nil }
                    self.inputError = "本机辅助功能权限不可用，已停止接收键鼠。请在系统设置恢复权限后重新开启。"
                    await self.releaseInputStackIfIdle()
                }
            }
        }
    }

    func handleLocalDisplayChange(_ displays: [InputDisplayDescriptor]) async {
        inputLocalDisplays = displays
        if inputLocalDisplayID.isEmpty || !displays.contains(where: { $0.id == inputLocalDisplayID }) {
            inputLocalDisplayID = displays.first?.id ?? ""
        }
        inputTopology &+= 1
        if inputControlling || receiveOwner != nil {
            stopInput()
            await inputCleanup?.value
            inputError = "显示器布局发生变化，已停止键鼠控制与接收。请重新连接后再开启。"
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
        mouseHardware.stopInputDiversion()
        inputGeneration += 1
        boundaryMonitor?.cancel(); boundaryMonitor = nil
        screenCrossing = false; boundaryPoint = nil
        layoutLoad?.cancel(); layoutLoad = nil
        layoutController?.close(); layoutController = nil
        routingLayout = nil; activeLayoutDisplay = nil
        usesArbitraryScreenLayout = false
        activeBoundary = nil; boundaryReturn = nil
        let capture = inputCapture; inputCapture = nil; capture?.stop()
        let owner = controlSession; controlSession = nil
        owner?.stopControlSource()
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
            await self?.mouseHardware.stopAndWait()
            while self?.mouseHardware.helperRunning == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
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

    func recordInput(_ error: any Error) {
        diagnosticError = String(String(describing: error).prefix(1024))
        if let stack = error as? NativeInputStackError {
            switch stack {
            case .legacyRunning:
                inputError = "旧版 DeskFuse 仍在运行。请先退出旧版，再开启原生版键鼠；本次未捕获或注入输入。"
            case .unsafeLock, .io:
                inputError = "无法取得键鼠独占锁。请断开连接后重试；仍失败时复制诊断反馈。"
            }
        } else if let capture = error as? MacCaptureError {
            switch capture {
            case .permissionDenied:
                inputError = "请在系统设置允许 DeskFuse Native Dev 的辅助功能和输入监控权限，再开始控制。"
            case .keysHeld:
                inputError = "请先松开本机所有按键和鼠标按钮，再重新开始控制。"
            case .secureInput:
                inputError = "系统正在使用安全输入，暂时无法开始控制。结束安全输入后重试。"
            default:
                inputError = "系统输入捕获无法开启，已停止控制。检查权限后重试；仍失败时复制诊断并反馈。"
            }
        } else if let arbiter = error as? InputArbiterError, arbiter == .ownerConflict {
            inputError = "本机输入锁已由另一项操作持有。已停在本机，请重试。"
        } else {
            inputError = "键鼠操作未完成。检查对端允许控制、连接和显示器仍可用；仍失败时复制诊断并反馈。"
        }
    }
}
