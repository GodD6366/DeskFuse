import Foundation

public enum InputTargetError: String, Error, Sendable { case unavailable, protocolViolation, threadRejected, capacity }

/// One main binding, one local display/topology, one controller. This receiver
/// never treats a network Request or Grant as local permission. App-level UI and
/// platform permission preflight must explicitly enable it with a suitable sink.
public typealias InputSinkFactory = @Sendable () throws -> any InputBatchSink

@MainActor
public final class NativeInputTarget {
    /// A drag host may need a WindowServer turn before it can safely accept a press.
    public var onInputLeasePrepared: @MainActor (InputLease) async -> Bool = { _ in true }
    /// A held left button on Enter is reserved for file drags. A nil anchor means ordinary entry.
    public var admitInputEntry: @MainActor (InputLease, InputAnchor?) -> Bool = { _, dragAnchor in dragAnchor == nil }
    /// Give the drag host a chance to start a pending promise before the executor posts mouse-up.
    public var onDragWillRelease: @MainActor (UUID) -> Void = { _ in }
    public var onChanged: @MainActor () -> Void = {}
    /// Called after the executor has released held input and the revocation send was attempted.
    public var onLeaseReleased: @MainActor (UUID) -> Void = { _ in }
    public var onMouseIntent: @MainActor (MouseIntentEvent) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public private(set) var allowed = false
    /// Local input-stack arbiter, asked right before a Grant. False denies as busy.
    public var admitGrant: @MainActor () -> Bool = { true }
    public private(set) var lease: InputLease?
    public private(set) var isStopped = false
    public private(set) var failure: String?
    /// A physical gesture on this computer must not split a remote drag or chord.
    public var canYieldToLocalInput: Bool {
        guard lease != nil else { return !hasPendingRelease }
        return executor?.activeLeaseSnapshot?.hasHeldInput == false
    }
    public var hasPendingRelease: Bool { retired.contains { !$0.isStopped } }

    /// Drains retired execution threads without destroying the target owner.
    /// Used by the app's cross-peer arbiter before transferring input ownership.
    public func waitForRelease() async throws {
        let pending = retired
        for executor in pending { await executor.waitUntilStopped() }
        if let error = firstFatalFailure(in: pending) {
            fail(InputTargetError.threadRejected, detail: error)
            throw InputTargetError.threadRejected
        }
        retired.removeAll { $0.isStopped }
    }
    private let main: NativeMainNode
    private let session: InputSession
    private let clock: @Sendable () -> UInt64
    private let environment: @Sendable () -> MacInputEnvironment
    private var displaySinks: [String: InputSinkFactory]
    private var topologyGeneration: UInt64
    private var executor: InputExecutionThread?
    private var retired: [InputExecutionThread] = []
    private var processing: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var pending: [InputLeaseWireMessage] = []
    private var requestIDs: Set<UUID> = []
    private var retiredLeaseIDs: Set<UUID> = []
    private var announcedLeaseID: UUID?
    private var heldDragLeaseID: UUID?
    private var generation = 0
    private var appliedSequence: UInt64 = 0
    private var acknowledgedSequence: UInt64 = 0
    private var receiptAt: UInt64 = 0
    private var receiptTask: Task<Void, Never>?

    public convenience init(main: NativeMainNode, local: DeviceID, displayID: String, topologyGeneration: UInt64,
                            makeSink: @escaping InputSinkFactory) throws {
        try self.init(main: main, local: local, displaySinks: [displayID: makeSink], topologyGeneration: topologyGeneration)
    }
    public convenience init(main: NativeMainNode, local: DeviceID, displaySinks: [String: InputSinkFactory], topologyGeneration: UInt64) throws {
        try self.init(main: main, local: local, displaySinks: displaySinks, topologyGeneration: topologyGeneration,
                      clock: { NativePairingClock.milliseconds },
                      environment: { MacInputEnvironment.cached() })
    }

    init(main: NativeMainNode, local: DeviceID, displaySinks: [String: InputSinkFactory], topologyGeneration: UInt64,
         clock: @escaping @Sendable () -> UInt64,
         environment: @escaping @Sendable () -> MacInputEnvironment = { MacInputEnvironment.cached() }) throws {
        guard main.isActive, let binding = main.snapshot.binding, local == main.localDeviceID, local != main.snapshot.peer,
              (1...16).contains(displaySinks.count) else { throw InputTargetError.unavailable }
        for id in displaySinks.keys { _ = try InputLeaseWireMessage.request(requestID: UUID(), displayID: id, topologyGeneration: topologyGeneration, ttl: 1).encoded() }
        self.main = main; self.displaySinks = displaySinks; self.topologyGeneration = topologyGeneration
        self.clock = clock
        self.environment = environment
        session = InputSession(id: binding.sessionID, generation: binding.generation, controller: main.snapshot.peer, target: local)
    }

    private var logTag: String { "peer#\(DFLog.tag(session.controller.spkiSHA256)) target" }

    private func leaseContext(_ lease: InputLease) -> String {
        "lease=\(DFLog.tag(lease.id.uuidString)) announced=\(announcedLeaseID == lease.id) allowed=\(allowed) "
            + "applied=\(appliedSequence) acknowledged=\(acknowledgedSequence) mainActive=\(main.isActive)"
    }

    private func startMonitor() {
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                guard let self, !self.isStopped else { return }
                self.monitor()
            }
        }
    }
    /// Call only from a local UI/platform permission decision. Off synchronously
    /// closes the event gate and stops the thread; no new Grant can escape an
    /// earlier await. A later on creates a fresh thread, never revives old keys.
    public func setAllowed(_ value: Bool, revocation: InputRevocation = .permissionRevoked) throws {
        guard !isStopped, main.isActive else { throw InputTargetError.unavailable }
        guard value != allowed else { return }
        allowed = value; generation += 1
        if !value { revokeLocally(revocation) }
        onChanged()
    }

    /// Serialize local releases with the live lease's input. Never renew or
    /// revive a pending, expired or withdrawn grant on a screen transition.
    public func prepareForScreenLockChange() -> Bool {
        guard !isStopped, allowed, main.isActive, let lease, announcedLeaseID == lease.id,
              let executor, executor.activeLeaseSnapshot?.lease == lease, environment().canPost else { return false }
        return executor.submit(.screenLockChanged)
    }

    public func updateDisplays(_ sinks: [String: InputSinkFactory], topologyGeneration: UInt64) throws {
        guard !isStopped, main.isActive, topologyGeneration > self.topologyGeneration,
              sinks.count <= 16 else { throw InputTargetError.unavailable }
        for id in sinks.keys { _ = try InputLeaseWireMessage.request(requestID: UUID(), displayID: id, topologyGeneration: topologyGeneration, ttl: 1).encoded() }
        if executor != nil { revokeLocally(.topologyChanged) }
        self.displaySinks = sinks
        self.topologyGeneration = topologyGeneration
    }
    public func receiveLease(_ message: InputLeaseWireMessage) throws {
        guard !isStopped, main.isActive else { throw InputTargetError.unavailable }
        _ = try message.encoded()
        guard pending.count < 32 else { fail(InputTargetError.capacity); throw InputTargetError.capacity }
        switch message {
        case .request, .renew, .release: break
        default: fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        pending.append(message)
        if processing == nil { processing = Task { await self.run() } }
    }
    /// A cancelled native drag must not continue moving the pointer with the button held.
    public func cancelUnreleasedDrag(leaseID: UUID) {
        guard heldDragLeaseID == leaseID, lease?.id == leaseID else { return }
        revokeLocally(.reset)
    }
    /// Local active lease and permission checked before payload decode. The
    /// bounded thread queue performs model validation and every release batch.
    public func receive(_ envelope: InputWireEnvelope) throws {
        if retiredLeaseIDs.contains(envelope.leaseID) { return }
        guard !isStopped, allowed, main.isActive else {
            fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        guard let lease, let executor else {
            fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        guard executor.activeLeaseSnapshot?.lease == lease else {
            monitor()
            return
        }
        let environment = self.environment()
        guard environment.canPost else {
            revokeLocally(.permissionRevoked)
            return
        }
        do {
            let packet = try envelope.decode(authorized: lease)
            var dragTransition: String?
            if case let .reliable(.enter(epoch, anchor, held), sequence) = packet.payload {
                let left = InputControl.button(UInt8(FileDragGate.leftButton))
                let dragging = held.contains(left)
                // Check before the executor can post a button-down or flush buffered motion.
                guard !dragging || (sequence == 1 && epoch == 1 && anchor.isValid && held == [left] && announcedLeaseID == lease.id),
                      admitInputEntry(lease, dragging ? anchor : nil) else {
                    DFLog.fileDrag(.target, nil, "input-rejected",
                                   "lease=\(DFLog.tag(lease.id.uuidString)) held=\(dragging) announced=\(announcedLeaseID == lease.id)", warning: true)
                    revokeLocally(.leave)
                    return
                }
                if dragging {
                    heldDragLeaseID = lease.id
                    dragTransition = "enter"
                }
            } else if case .reliable(.transition(_, _, _, .release(.button(0))), _) = packet.payload {
                if heldDragLeaseID == lease.id { dragTransition = "release" }
                heldDragLeaseID = nil
                if dragTransition != nil { onDragWillRelease(lease.id) }
            }
            if case let .reliable(.transition(_, _, _, .mouseIntent(event)), _) = packet.payload {
                guard main.mouseProfilesNegotiated else { throw ControlProtocolError.unsupportedCapability }
                if !main.isInputOnly { try onMouseIntent(event) }
            }
            let accepted: Bool
            switch packet.payload {
            case let .motion(sample): accepted = executor.submit(.motion(sample, lease))
            case let .reliable(input, sequence): accepted = executor.submit(.reliable(input, sequence: sequence, lease))
            }
            if let dragTransition {
                DFLog.fileDrag(.target, nil, "input-submitted",
                               "lease=\(DFLog.tag(lease.id.uuidString)) transition=\(dragTransition) queued=\(accepted)", warning: !accepted)
            }
            guard accepted else { throw InputTargetError.threadRejected }
        } catch {
            if executor.terminalFailure.map({ isSecureInputFailure($0) }) == true {
                revokeLocally(.secureInput)
                return
            }
            fail(error); throw error
        }
    }
    public func stop() {
        guard !isStopped else { return }
        let context = lease.map { leaseContext($0) }
        isStopped = true; allowed = false; generation += 1; lease = nil
        timer?.cancel(); timer = nil; processing?.cancel(); pending.removeAll()
        receiptTask?.cancel()
        retireExecutor(); onChanged()
        if let context { DFLog.info("input", "\(logTag) stopped failed=\(failure != nil) \(context)") }
    }
    /// Await before closing main-associated resources. Does not claim CGEvent
    /// delivery: thread/sink completion and physical release remain separate.
    public func close() async {
        stop()
        await processing?.value; processing = nil
        await receiptTask?.value; receiptTask = nil
        for executor in retired { await executor.waitUntilStopped() }
        if let error = firstFatalFailure(in: retired) {
            failure = failure ?? String(error.prefix(1_024))
            main.close(reason: "input-target-release-failed")
        }
        retired.removeAll()
    }
    private func run() async {
        defer { processing = nil }
        while !isStopped, !pending.isEmpty {
            let message = pending.removeFirst()
            if case .request = message, lease != nil, executor?.activeLeaseSnapshot == nil { monitor() }
            guard !isStopped else { return }
            let operation = generation
            do {
                switch message {
                case let .request(request, display, topology, ttl):
                    let receivedAt = clock()
                    var executorReadyAt = receivedAt
                    guard requestIDs.count < 1_024, requestIDs.insert(request).inserted else { throw InputTargetError.protocolViolation }
                    if !allowed { try await main.sendInputLease(.denied(requestID: request, reason: .permissionDenied)); continue }
                    if lease != nil { try await main.sendInputLease(.denied(requestID: request, reason: .busy)); continue }
                    let environment = self.environment()
                    if !environment.canPost {
                        try await main.sendInputLease(.denied(requestID: request,
                            reason: .permissionDenied)); continue
                    }
                    guard let makeSink = displaySinks[display], topology == topologyGeneration else {
                        try await main.sendInputLease(.denied(requestID: request, reason: .wrongTarget)); continue
                    }
                    if !admitGrant() { try await main.sendInputLease(.denied(requestID: request, reason: .busy)); continue }
                    if executor == nil {
                        for thread in retired { await thread.waitUntilStopped() }
                        if firstFatalFailure(in: retired) != nil { throw InputTargetError.threadRejected }
                        retired.removeAll()
                        try check(operation)
                        let thread = InputExecutionThread(localTarget: session.target, clock: clock, makeSink: makeSink)
                        executor = thread
                        guard let bound = await thread.execute(.bind(session)), bound.failure == nil, bound.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                        try check(operation)
                        guard let permission = await thread.execute(.permission(true)), permission.failure == nil else { throw InputTargetError.threadRejected }
                        executorReadyAt = clock()
                    }
                    try check(operation)
                    guard let executor else { throw InputTargetError.threadRejected }
                    let fresh = InputLease(id: try ControlBinding.fresh().sessionID, session: session, displayID: display, topologyGeneration: topologyGeneration)
                    guard let granted = await executor.execute(.grant(fresh, ttl: ttl)), granted.failure == nil, granted.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                    try check(operation)
                    lease = fresh
                    appliedSequence = 0; acknowledgedSequence = 0
                    guard executor.activeLeaseSnapshot?.lease == fresh else { revokeLocally(.expired); continue }
                    // A controller can also enter after the screen was locked.
                    if main.isInputOnly, !executor.submit(.screenLockChanged) { throw InputTargetError.threadRejected }
                    startMonitor()
                    let ready = await onInputLeasePrepared(fresh)
                    try check(operation)
                    guard lease == fresh, executor.activeLeaseSnapshot?.lease == fresh else { revokeLocally(.expired); continue }
                    guard ready else {
                        // The lease has not been announced. Deny this request without
                        // exposing a held press or sending an unknown lease revocation.
                        revokeLocally(.reset)
                        try await main.sendInputLease(.denied(requestID: request, reason: .busy))
                        continue
                    }
                    // Recheck local authorization AFTER main trust IO and before
                    // enqueue, so withdrawal cannot send a stale Grant.
                    try await main.sendInputLease(.grant(requestID: request, leaseID: fresh.id, displayID: display, topologyGeneration: topologyGeneration, ttl: ttl)) {
                        guard !self.isStopped, self.allowed, operation == self.generation, executor.activeLeaseSnapshot?.lease == fresh else { return false }
                        self.announcedLeaseID = fresh.id
                        return true
                    }
                    DFLog.info("input", "\(logTag) grant total=\(clock() - receivedAt)ms executorSetup=\(executorReadyAt - receivedAt)ms "
                        + "lease=\(DFLog.tag(fresh.id.uuidString)) ttlMs=\(ttl) topology=\(topology)")
                    if operation == generation, !isStopped { onChanged() }
                case let .renew(id, ttl):
                    if retiredLeaseIDs.contains(id) { continue }
                    guard allowed, let lease, lease.id == id, let executor else { throw InputTargetError.protocolViolation }
                    guard executor.activeLeaseSnapshot?.lease == lease else { monitor(); continue }
                    let renewEnvironment = self.environment()
                    guard renewEnvironment.canPost else {
                        revokeLocally(.permissionRevoked); continue
                    }
                    let renewed = await executor.execute(.renew(lease, ttl: ttl))
                    try check(operation)
                    guard let renewed, renewed.failure == nil else { throw InputTargetError.threadRejected }
                    if renewed.result.disposition == .rejected(.inactiveLease) { revokeLocally(.expired); continue }
                    guard renewed.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                    guard executor.activeLeaseSnapshot?.lease == lease else { monitor(); continue }
                    try await main.sendInputLease(.renewed(leaseID: id, ttl: ttl)) {
                        !self.isStopped && self.allowed && operation == self.generation && executor.activeLeaseSnapshot?.lease == lease
                    }
                case let .release(id):
                    if retiredLeaseIDs.contains(id) { continue }
                    guard let lease, lease.id == id else { throw InputTargetError.protocolViolation }
                    revokeLocally(.leave)
                default: throw InputTargetError.protocolViolation
                }
            } catch {
                // Local withdrawal may cancel a pending thread admission. Its
                // stop already revoked the gate; this is not a remote fault.
                if operation != generation || isStopped { continue }
                if lease != nil, executor?.activeLeaseSnapshot == nil { monitor(); continue }
                fail(error)
            }
        }
    }
    private func check(_ operation: Int) throws {
        guard !isStopped, allowed, main.isActive, operation == generation else { throw InputTargetError.unavailable }
    }
    private func monitor() {
        if let error = firstFatalFailure(in: retired.filter(\.isStopped)) {
            fail(InputTargetError.threadRejected, detail: error); return
        }
        retired.removeAll { $0.isStopped }
        guard main.isActive else { stop(); return }
        if lease != nil {
            let environment = self.environment()
            if !environment.canPost {
                revokeLocally(.permissionRevoked)
                return
            }
        }
        guard let executor else { return }
        let observations = executor.drainObservations()
        if let error = executor.terminalFailure {
            if isSecureInputFailure(error) { revokeLocally(.secureInput) }
            else { fail(InputTargetError.threadRejected, detail: error) }
            return
        }
        for observation in observations {
            if let failure = observation.failure {
                if isSecureInputFailure(failure) { revokeLocally(.secureInput) }
                else { fail(InputTargetError.threadRejected, detail: failure) }
                return
            }
            switch observation.result.disposition {
            case .rejected(.inactiveLease): revokeLocally(.expired); return
            case .rejected: fail(InputTargetError.protocolViolation); return
            case let .revoked(reason): if lease != nil { revokeLocally(reason); return }
            default: break
            }
            if observation.leaseID == lease?.id, let sequence = observation.reliableSequence {
                appliedSequence = max(appliedSequence, sequence)
            }
        }
        if let lease, executor.activeLeaseSnapshot?.lease != lease { revokeLocally(.expired) }
        sendReceiptIfNeeded()
    }
    private func sendReceiptIfNeeded() {
        guard main.inputReceiptsAvailable, allowed, let lease, appliedSequence > acknowledgedSequence,
              executor?.activeLeaseSnapshot?.lease == lease, clock() - receiptAt >= 50, receiptTask == nil else { return }
        let sequence = appliedSequence, operation = generation
        receiptAt = clock()
        receiptTask = Task { [weak self] in
            guard let self else { return }
            defer { self.receiptTask = nil }
            do {
                try await self.main.sendInputLease(.applied(leaseID: lease.id, sequence: sequence)) {
                    !self.isStopped && self.allowed && operation == self.generation && self.executor?.activeLeaseSnapshot?.lease == lease
                }
                if operation == self.generation, self.lease == lease { self.acknowledgedSequence = sequence }
            } catch {
                // Diagnostics must not revoke a healthy input lease merely
                // because the Control queue is full. A later tick coalesces it.
            }
        }
    }
    private func revokeLocally(_ reason: InputRevocation) {
        if let heldDragLeaseID {
            DFLog.fileDrag(.target, nil, "revoked-before-release",
                           "lease=\(DFLog.tag(heldDragLeaseID.uuidString)) reason=\(reason)", warning: true)
        }
        let previous = lease
        let context = previous.map { leaseContext($0) }
        let announced = announcedLeaseID
        announcedLeaseID = nil
        if let previous { retiredLeaseIDs.insert(previous.id) }
        lease = nil; generation += 1
        timer?.cancel(); timer = nil
        receiptTask?.cancel(); appliedSequence = 0; acknowledgedSequence = 0
        retireExecutor()
        onChanged()
        if let context { DFLog.info("input", "\(logTag) revoked reason=\(reason.rawValue) \(context)") }
        if !retired.isEmpty {
            // Reporting revocation waits for actual thread stop/release. The
            // event gate has already closed synchronously, before this task.
            let threads = retired
            Task { [weak self] in
                for thread in threads { await thread.waitUntilStopped() }
                guard let self, !self.isStopped, self.main.isActive else { return }
                if let error = self.firstFatalFailure(in: threads) {
                    self.fail(InputTargetError.threadRejected, detail: error); return
                }
                self.retired.removeAll { stopped in threads.contains { $0 === stopped } }
                guard let previous, previous.id == announced else { return }
                do {
                    try await self.main.sendInputLease(.revoked(leaseID: previous.id, reason: reason))
                } catch {
                    DFLog.warning("input", "\(self.logTag) revocation send failed lease=\(DFLog.tag(previous.id.uuidString)) "
                        + "reason=\(reason.rawValue) errorType=\(type(of: error))")
                }
                self.onLeaseReleased(previous.id)
            }
        }
    }
    private func retireExecutor() {
        heldDragLeaseID = nil
        if let executor { executor.stop(); retired.append(executor); self.executor = nil }
    }
    private func isSecureInputFailure(_ detail: String) -> Bool {
        detail.localizedCaseInsensitiveContains("secureinput")
    }
    private func firstFatalFailure(in threads: [InputExecutionThread]) -> String? {
        threads.lazy.compactMap(\.terminalFailure).first { !self.isSecureInputFailure($0) }
    }
    private func fail(_ error: any Error, detail: String? = nil) {
        guard !isStopped else { return }
        failure = String((detail ?? String(describing: error)).prefix(1_024))
        stop(); main.close(reason: "input-target:\(error)")
    }
}
