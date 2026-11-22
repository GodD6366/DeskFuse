import Foundation

public enum InputTargetError: String, Error, Sendable { case unavailable, protocolViolation, threadRejected, capacity }

/// One main binding, one local display/topology, one controller. This receiver
/// never treats a network Request or Grant as local permission. App-level UI and
/// platform permission preflight must explicitly enable it with a suitable sink.
public typealias InputSinkFactory = @Sendable () throws -> any InputBatchSink

@MainActor
public final class NativeInputTarget {
    public var onChanged: @MainActor () -> Void = {}
    public var onMouseIntent: @MainActor (MouseIntentEvent) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public private(set) var allowed = false
    public private(set) var lease: InputLease?
    public private(set) var isStopped = false
    public private(set) var failure: String?
    public var hasPendingRelease: Bool { retired.contains { !$0.isStopped } }

    /// Drains retired execution threads without destroying the target owner.
    /// Used by the app's cross-peer arbiter before transferring input ownership.
    public func waitForRelease() async throws {
        let pending = retired
        for executor in pending { await executor.waitUntilStopped() }
        if let error = pending.compactMap(\.terminalFailure).first {
            fail(InputTargetError.threadRejected, detail: error)
            throw InputTargetError.threadRejected
        }
        retired.removeAll { $0.isStopped }
    }
    private let main: NativeMainNode
    private let session: InputSession
    private let displaySinks: [String: InputSinkFactory]
    private let topologyGeneration: UInt64
    private var executor: InputExecutionThread?
    private var retired: [InputExecutionThread] = []
    private var processing: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var pending: [InputLeaseWireMessage] = []
    private var requestIDs: Set<UUID> = []
    private var generation = 0
    private var deadline: UInt64 = 0
    private var appliedSequence: UInt64 = 0
    private var acknowledgedSequence: UInt64 = 0
    private var receiptAt: UInt64 = 0
    private var receiptTask: Task<Void, Never>?
    private var locallyClosedGate = false

    public convenience init(main: NativeMainNode, local: DeviceID, displayID: String, topologyGeneration: UInt64,
                            makeSink: @escaping InputSinkFactory) throws {
        try self.init(main: main, local: local, displaySinks: [displayID: makeSink], topologyGeneration: topologyGeneration)
    }
    public init(main: NativeMainNode, local: DeviceID, displaySinks: [String: InputSinkFactory], topologyGeneration: UInt64) throws {
        guard main.isActive, let binding = main.snapshot.binding, local == main.localDeviceID, local != main.snapshot.peer,
              (1...16).contains(displaySinks.count) else { throw InputTargetError.unavailable }
        for id in displaySinks.keys { _ = try InputLeaseWireMessage.request(requestID: UUID(), displayID: id, topologyGeneration: topologyGeneration, ttl: 1).encoded() }
        self.main = main; self.displaySinks = displaySinks; self.topologyGeneration = topologyGeneration
        session = InputSession(id: binding.sessionID, generation: binding.generation, controller: main.snapshot.peer, target: local)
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
    public func setAllowed(_ value: Bool) throws {
        guard !isStopped, main.isActive else { throw InputTargetError.unavailable }
        guard value != allowed else { return }
        allowed = value; generation += 1
        if !value { revokeLocally(.permissionRevoked) }
        onChanged()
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
    /// Local active lease and permission checked before payload decode. The
    /// bounded thread queue performs model validation and every release batch.
    public func receive(_ envelope: InputWireEnvelope) throws {
        if locallyClosedGate { return }
        guard !isStopped, allowed, main.isActive else {
            fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        guard let lease, let executor else {
            // A local permission/secure-input/leave revocation already closed
            // the gate. Packets that were in flight before the controller saw
            // Revoked must not turn into a second main-close fault.
            if locallyClosedGate { return }
            fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        guard Self.now < deadline else {
            fail(InputTargetError.protocolViolation); throw InputTargetError.protocolViolation
        }
        guard MacInputEnvironment.current().canPost else {
            // Accessibility withdrawal and Secure Event Input both close the
            // injection gate immediately. Do not enqueue a payload that the
            // sink would only reject after the thread had already taken it.
            revokeLocally(.permissionRevoked)
            return
        }
        do {
            let packet = try envelope.decode(authorized: lease)
            if case let .reliable(.transition(_, _, _, .mouseIntent(event)), _) = packet.payload {
                guard main.mouseProfilesAvailable else { throw ControlProtocolError.unsupportedCapability }
                try onMouseIntent(event)
            }
            let accepted: Bool
            switch packet.payload {
            case let .motion(sample): accepted = executor.submit(.motion(sample, lease))
            case let .reliable(input, sequence): accepted = executor.submit(.reliable(input, sequence: sequence, lease))
            }
            guard accepted else { throw InputTargetError.threadRejected }
        } catch { fail(error); throw error }
    }
    public func stop() {
        guard !isStopped else { return }
        isStopped = true; allowed = false; generation += 1; lease = nil; deadline = 0; locallyClosedGate = true
        timer?.cancel(); timer = nil; processing?.cancel(); pending.removeAll()
        receiptTask?.cancel()
        retireExecutor(); onChanged()
    }
    /// Await before closing main-associated resources. Does not claim CGEvent
    /// delivery: thread/sink completion and physical release remain separate.
    public func close() async {
        stop()
        await processing?.value; processing = nil
        await receiptTask?.value; receiptTask = nil
        for executor in retired { await executor.waitUntilStopped() }
        if let error = retired.compactMap(\.terminalFailure).first {
            failure = failure ?? String(error.prefix(1_024))
            main.close(reason: "input-target-release-failed")
        }
        retired.removeAll()
    }
    private static var now: UInt64 { NativePairingClock.milliseconds }
    private func run() async {
        defer { processing = nil }
        while !isStopped, !pending.isEmpty {
            let message = pending.removeFirst(), operation = generation
            do {
                switch message {
                case let .request(request, display, topology, ttl):
                    guard requestIDs.count < 1_024, requestIDs.insert(request).inserted else { throw InputTargetError.protocolViolation }
                    if !allowed { try await main.sendInputLease(.denied(requestID: request, reason: .permissionDenied)); continue }
                    if lease != nil { try await main.sendInputLease(.denied(requestID: request, reason: .busy)); continue }
                    if !MacInputEnvironment.current().canPost {
                        try await main.sendInputLease(.denied(requestID: request, reason: .permissionDenied)); continue
                    }
                    guard let makeSink = displaySinks[display], topology == topologyGeneration else {
                        try await main.sendInputLease(.denied(requestID: request, reason: .wrongTarget)); continue
                    }
                    if executor == nil {
                        for thread in retired { await thread.waitUntilStopped() }
                        if retired.contains(where: { $0.terminalFailure != nil }) { throw InputTargetError.threadRejected }
                        retired.removeAll()
                        try check(operation)
                        let thread = InputExecutionThread(localTarget: session.target, makeSink: makeSink)
                        executor = thread
                        guard let bound = await thread.execute(.bind(session)), bound.failure == nil, bound.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                        try check(operation)
                        guard let permission = await thread.execute(.permission(true)), permission.failure == nil else { throw InputTargetError.threadRejected }
                    }
                    try check(operation)
                    guard let executor else { throw InputTargetError.threadRejected }
                    let fresh = InputLease(id: try ControlBinding.fresh().sessionID, session: session, displayID: display, topologyGeneration: topologyGeneration)
                    guard let granted = await executor.execute(.grant(fresh, ttl: ttl)), granted.failure == nil, granted.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                    try check(operation)
                    lease = fresh; deadline = granted.uptimeMilliseconds + ttl
                    locallyClosedGate = false
                    appliedSequence = 0; acknowledgedSequence = 0
                    guard Self.now < deadline else { revokeLocally(.expired); continue }
                    // Recheck local authorization AFTER main trust IO and before
                    // enqueue, so withdrawal cannot send a stale Grant.
                    try await main.sendInputLease(.grant(requestID: request, leaseID: fresh.id, displayID: display, topologyGeneration: topologyGeneration, ttl: ttl)) {
                        !self.isStopped && self.allowed && operation == self.generation && self.lease == fresh && Self.now < self.deadline
                    }
                    if operation == generation, !isStopped { onChanged() }
                case let .renew(id, ttl):
                    guard allowed, let lease, lease.id == id, Self.now < deadline, let executor else { throw InputTargetError.protocolViolation }
                    guard MacInputEnvironment.current().canPost else { revokeLocally(.permissionRevoked); continue }
                    guard let renewed = await executor.execute(.renew(lease, ttl: ttl)), renewed.failure == nil, renewed.result.disposition == .accepted else { throw InputTargetError.threadRejected }
                    try check(operation)
                    guard self.lease == lease else { throw InputTargetError.protocolViolation }
                    deadline = renewed.uptimeMilliseconds + ttl
                    try await main.sendInputLease(.renewed(leaseID: id, ttl: ttl)) {
                        !self.isStopped && self.allowed && operation == self.generation && self.lease == lease && Self.now < self.deadline
                    }
                case let .release(id):
                    guard let lease, lease.id == id else { throw InputTargetError.protocolViolation }
                    revokeLocally(.leave)
                default: throw InputTargetError.protocolViolation
                }
            } catch {
                // Local withdrawal may cancel a pending thread admission. Its
                // stop already revoked the gate; this is not a remote fault.
                if operation != generation || isStopped { continue }
                fail(error)
            }
        }
    }
    private func check(_ operation: Int) throws {
        guard !isStopped, allowed, main.isActive, operation == generation else { throw InputTargetError.unavailable }
    }
    private func monitor() {
        if let error = retired.filter({ $0.isStopped }).compactMap(\.terminalFailure).first {
            fail(InputTargetError.threadRejected, detail: error); return
        }
        retired.removeAll { $0.isStopped }
        guard main.isActive else { stop(); return }
        if lease != nil, !MacInputEnvironment.current().canPost {
            revokeLocally(.permissionRevoked)
            return
        }
        guard let executor else { return }
        let observations = executor.drainObservations()
        if let error = executor.terminalFailure { fail(InputTargetError.threadRejected, detail: error); return }
        for observation in observations {
            if observation.failure != nil { fail(InputTargetError.threadRejected, detail: observation.failure); return }
            switch observation.result.disposition {
            case .rejected: fail(InputTargetError.protocolViolation); return
            case let .revoked(reason): if lease != nil { revokeLocally(reason); return }
            default: break
            }
            if observation.leaseID == lease?.id, let sequence = observation.reliableSequence {
                appliedSequence = max(appliedSequence, sequence)
            }
        }
        if lease != nil, Self.now >= deadline { revokeLocally(.expired) }
        sendReceiptIfNeeded()
    }
    private func sendReceiptIfNeeded() {
        guard main.inputReceiptsAvailable, allowed, let lease, appliedSequence > acknowledgedSequence,
              Self.now < deadline, Self.now - receiptAt >= 50, receiptTask == nil else { return }
        let sequence = appliedSequence, operation = generation
        receiptAt = Self.now
        receiptTask = Task { [weak self] in
            guard let self else { return }
            defer { self.receiptTask = nil }
            do {
                try await self.main.sendInputLease(.applied(leaseID: lease.id, sequence: sequence)) {
                    !self.isStopped && self.allowed && operation == self.generation && self.lease == lease && Self.now < self.deadline
                }
                if operation == self.generation, self.lease == lease { self.acknowledgedSequence = sequence }
            } catch {
                // Diagnostics must not revoke a healthy input lease merely
                // because the Control queue is full. A later tick coalesces it.
            }
        }
    }
    private func revokeLocally(_ reason: InputRevocation) {
        let previous = lease
        lease = nil; deadline = 0; generation += 1
        locallyClosedGate = true
        receiptTask?.cancel(); appliedSequence = 0; acknowledgedSequence = 0
        retireExecutor()
        onChanged()
        if let previous {
            // Reporting revocation waits for actual thread stop/release. The
            // event gate has already closed synchronously, before this task.
            let threads = retired
            Task { [weak self] in
                for thread in threads { await thread.waitUntilStopped() }
                guard let self, !self.isStopped, self.main.isActive else { return }
                if let error = threads.compactMap(\.terminalFailure).first { self.fail(InputTargetError.threadRejected, detail: error); return }
                do { try await self.main.sendInputLease(.revoked(leaseID: previous.id, reason: reason)) }
                catch { self.fail(error) }
            }
        }
    }
    private func retireExecutor() {
        if let executor { executor.stop(); retired.append(executor); self.executor = nil }
    }
    private func fail(_ error: any Error, detail: String? = nil) {
        guard !isStopped else { return }
        failure = String((detail ?? String(describing: error)).prefix(1_024))
        stop(); main.close(reason: "input-target:\(error)")
    }
}
