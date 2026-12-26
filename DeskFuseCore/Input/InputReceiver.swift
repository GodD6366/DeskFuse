import Foundation

/// Deterministic Phase 0A receiver. No sockets, OS injection, wall clocks or actor hops.
/// The owning input thread serializes ALL calls and applies every returned batch,
/// including releases returned by tick/grant/rejection paths. Call tick on a timer
/// even when no packets arrive. Motion never renews a lease.
public struct InputReceiver: Sendable {
    public static let maximumFutureEpochs: UInt64 = 64
    public static let futureMotionTTL: UInt64 = 100
    public static let maximumLeaseTTL: UInt64 = 2_000
    public static let maximumLeasesPerSession = 4_096

    public private(set) var session: InputSession?
    public private(set) var lease: InputLease?
    public private(set) var epoch: UInt64 = 0
    public private(set) var motionSequence: UInt64 = 0
    public private(set) var controlSequence: UInt64 = 0
    public private(set) var appliedTotals = MotionTotals.zero
    public private(set) var held: Set<InputControl> = []
    // Subset of the source's held controls already released on this desktop.
    private var releasedAtScreenLock: Set<InputControl> = []
    private var mouseIntents = MouseIntentState()
    private var inputOnly = false
    public private(set) var motionGateOpen = false
    public var bufferedEpochCount: Int { future.count }
    var leaseDeadline: UInt64 { expiresAt }

    private let localTarget: DeviceID
    private var permissionGranted = false
    private var expiresAt: UInt64 = 0
    private var lastNow: UInt64 = 0
    private var usedLeaseIDs: Set<UUID> = []
    private var future: [UInt64: PendingMotion] = [:]
    private var futureFaults = 0

    private struct PendingMotion: Sendable {
        let sample: MotionSample
        let firstReceivedAt: UInt64
    }

    public init(localTarget: DeviceID) { self.localTarget = localTarget }

    /// This is an authorization seam for the later mTLS/Ready layer, NOT a remote
    /// message handler. Only pass a mutually authenticated, locally trusted session.
    public mutating func bindAuthenticatedSession(_ newSession: InputSession, now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        guard newSession.target == localTarget, newSession.controller != localTarget,
              newSession.generation > 0 else { return rejecting(.invalidSession, after: timed) }
        if let lease, lease.session.controller != newSession.controller {
            return rejecting(.controllerBusy, after: timed)
        }
        if let session, session.id == newSession.id {
            guard session.controller == newSession.controller,
                  session.target == newSession.target,
                  newSession.generation > session.generation else {
                return rejecting(.invalidSession, after: timed)
            }
        }
        let released = revoke(.pathChanged)
        if session?.id != newSession.id { usedLeaseIDs.removeAll(keepingCapacity: true) }
        session = newSession
        return InputResult(.accepted, injections: timed.injections + released.injections)
    }

    public mutating func setPermission(_ granted: Bool, now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        permissionGranted = granted
        if !granted {
            let released = revoke(.permissionRevoked)
            return InputResult(released.disposition, injections: timed.injections + released.injections)
        }
        return timed
    }

    /// Locally authorized grant; input packets cannot grant themselves a lease.
    public mutating func grant(_ candidate: InputLease, ttl: UInt64, now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        guard permissionGranted else { return rejecting(.permissionDenied, after: timed) }
        guard candidate.session == session else { return rejecting(.bindingMismatch, after: timed) }
        guard lease == nil else { return rejecting(.controllerBusy, after: timed) }
        guard !candidate.displayID.isEmpty, candidate.displayID.utf8.count <= 128,
              candidate.topologyGeneration > 0 else { return rejecting(.invalidLease, after: timed) }
        guard !usedLeaseIDs.contains(candidate.id) else { return rejecting(.leaseReused, after: timed) }
        guard usedLeaseIDs.count < Self.maximumLeasesPerSession else { return rejecting(.sessionExhausted, after: timed) }
        guard validTTL(ttl, now: now) else { return rejecting(.invalidTTL, after: timed) }
        lease = candidate
        usedLeaseIDs.insert(candidate.id)
        expiresAt = now + ttl
        epoch = 0
        motionSequence = 0
        controlSequence = 0
        appliedTotals = .zero
        futureFaults = 0
        return InputResult(.accepted, injections: timed.injections)
    }

    public mutating func renew(_ binding: InputLease, ttl: UInt64, now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        guard let fault = bindingFault(binding) else {
            guard validTTL(ttl, now: now) else { return rejecting(.invalidTTL, after: timed) }
            expiresAt = now + ttl
            return InputResult(.accepted, injections: timed.injections, requestsSnapshot: timed.requestsSnapshot)
        }
        return rejecting(fault, after: timed)
    }

    public mutating func receiveMotion(_ sample: MotionSample, binding: InputLease, now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        if let fault = bindingFault(binding) { return rejecting(fault, after: timed) }
        guard sample.isValid else { return rejecting(.invalidPayload, after: timed) }
        guard sample.epoch >= epoch, sample.sequence > motionSequence else { return timed }
        if motionGateOpen && sample.epoch == epoch {
            return InputResult(.accepted, injections: timed.injections + apply(sample), requestsSnapshot: timed.requestsSnapshot)
        }
        // A grant can buffer pre-Enter samples; only Enter opens the gate.
        guard sample.epoch > epoch else { return timed }
        guard sample.epoch - epoch <= Self.maximumFutureEpochs else {
            return futureFault(.futureMotionLimit, after: timed)
        }
        if let existing = future[sample.epoch] {
            guard sample.sequence > existing.sample.sequence else { return timed }
            // New samples must not extend the TTL of a missing reliable barrier.
            future[sample.epoch] = PendingMotion(sample: sample, firstReceivedAt: existing.firstReceivedAt)
        } else {
            guard future.count < Int(Self.maximumFutureEpochs) else {
                return futureFault(.futureMotionLimit, after: timed)
            }
            future[sample.epoch] = PendingMotion(sample: sample, firstReceivedAt: now)
        }
        return InputResult(.buffered, injections: timed.injections, requestsSnapshot: timed.requestsSnapshot)
    }

    public mutating func receiveReliable(
        _ input: ReliableInput, sequence: UInt64, binding: InputLease, now: UInt64
    ) -> InputResult {
        let timed = tick(now: now)
        guard timed.disposition != .revoked(.clockRegression) else { return timed }
        if let fault = bindingFault(binding) { return rejecting(fault, after: timed) }
        guard sequence > controlSequence, sequence < UInt64.max else { return protocolFailure(after: timed) }
        // Validate the whole message BEFORE settling motion or changing held keys.
        if let fault = validate(input) {
            let released = revoke(.protocolViolation)
            return InputResult(.rejected(fault), injections: timed.injections + released.injections)
        }
        controlSequence = sequence
        var injections = timed.injections
        switch input {
        case let .enter(newEpoch, anchor, initialHeld):
            epoch = newEpoch
            motionGateOpen = true
            injections.append(.anchor(anchor))
            for control in initialHeld.sorted(by: {
                if $0.isModifier != $1.isModifier { return $0.isModifier }
                return $0.sortKey < $1.sortKey
            }) {
                injections.append(.semantic(.press(control)))
            }
            held = initialHeld
            injections += flushFuture()
        case let .transition(final, nextEpoch, anchor, event):
            injections += apply(final)
            injections.append(.anchor(anchor))
            switch event {
            case let .keyRepeat(control) where releasedAtScreenLock.contains(control),
                 let .release(control) where releasedAtScreenLock.contains(control): break
            case .mouseIntent where inputOnly: break
            default: injections.append(.semantic(event))
            }
            updateHeld(event)
            epoch = nextEpoch
            appliedTotals = .zero
            // motionSequence is global to the lease, not reset for the new epoch.
            injections += flushFuture()
        case let .snapshot(sample):
            if sample.sequence > motionSequence { injections += apply(sample) }
        case let .leave(final, anchor):
            injections += apply(final)
            injections.append(.anchor(anchor))
            injections += revoke(.leave).injections
            return InputResult(.revoked(.leave), injections: injections)
        case .reset:
            injections += revoke(.reset).injections
            return InputResult(.revoked(.reset), injections: injections)
        }
        if motionSequence == UInt64.max || epoch == UInt64.max {
            injections += revoke(.protocolViolation).injections
            return InputResult(.revoked(.protocolViolation), injections: injections)
        }
        return InputResult(.accepted, injections: injections, requestsSnapshot: timed.requestsSnapshot)
    }

    /// Receiver-local monotonic milliseconds, supplied by one clock owner.
    public mutating func tick(now: UInt64) -> InputResult {
        guard now >= lastNow else { return revoke(.clockRegression) }
        lastNow = now
        if lease != nil && now >= expiresAt { return revoke(.expired) }
        guard !future.isEmpty else { return InputResult(.ignored) }
        let stale = future.filter { now - $0.value.firstReceivedAt >= Self.futureMotionTTL }.map(\.key)
        for key in stale { future.removeValue(forKey: key) }
        if !stale.isEmpty { return futureFault(.futureMotionExpired, after: InputResult(.ignored)) }
        return InputResult(.ignored)
    }

    private var pendingReleases: [InputInjection] {
        let releases = held.subtracting(releasedAtScreenLock).sorted { $0.sortKey < $1.sortKey }
            .map { InputInjection.semantic(.release($0)) }
        guard !inputOnly else { return releases }
        // Cancel the mapped actions once. Keep validating the source's original
        // press sequence even while the restricted binding ignores these actions.
        var intents = mouseIntents
        return releases + intents.cancelAll().map { .semantic(.mouseIntent($0)) }
    }

    /// Keep the pointer, sequence and deadline across lock/unlock. Release
    /// shortcuts and drags locally while still validating the source's ups.
    mutating func screenLockChanged(now: UInt64) -> InputResult {
        let timed = tick(now: now)
        guard lease != nil else { return timed }
        let releases = pendingReleases
        releasedAtScreenLock = held
        inputOnly = true
        return InputResult(.accepted, injections: releases, requestsSnapshot: timed.requestsSnapshot)
    }

    /// Called by disconnect, permission loss, queue overflow, topology change,
    /// agent death or emergency reclaim. A new grant AND Enter are required after it.
    public mutating func revoke(_ reason: InputRevocation) -> InputResult {
        if reason == .permissionRevoked { permissionGranted = false }
        let releases = pendingReleases
        mouseIntents = MouseIntentState()
        inputOnly = false
        held.removeAll(keepingCapacity: true)
        releasedAtScreenLock.removeAll(keepingCapacity: true)
        future.removeAll(keepingCapacity: true)
        lease = nil
        motionGateOpen = false
        return InputResult(.revoked(reason), injections: releases)
    }

    private func bindingFault(_ binding: InputLease) -> InputFault? {
        guard permissionGranted else { return .permissionDenied }
        guard let lease else { return .inactiveLease }
        return lease == binding && binding.session == session ? nil : .bindingMismatch
    }

    private func validTTL(_ ttl: UInt64, now: UInt64) -> Bool {
        ttl > 0 && ttl <= Self.maximumLeaseTTL && now <= UInt64.max - ttl
    }

    private func validate(_ input: ReliableInput) -> InputFault? {
        switch input {
        case let .enter(newEpoch, anchor, initialHeld):
            guard !motionGateOpen, epoch == 0, newEpoch == 1 else { return .invalidState }
            guard anchor.isValid, initialHeld.count <= 256, initialHeld.allSatisfy(\.isValid) else { return .invalidPayload }
        case let .transition(final, nextEpoch, anchor, event):
            guard motionGateOpen, nextEpoch < UInt64.max, nextEpoch == epoch + 1 else { return .invalidState }
            guard anchor.isValid, event.isValid else { return .invalidPayload }
            if let fault = validateFinal(final) { return fault }
            switch event {
            case let .press(control): if held.contains(control) { return .invalidState }
            case let .release(control), let .keyRepeat(control): if !held.contains(control) { return .invalidState }
            case .discreteScroll, .trackpad: break
            case let .mouseIntent(event):
                var next = mouseIntents
                do { try next.apply(event) } catch { return .invalidState }
            }
        case let .snapshot(sample):
            guard motionGateOpen, sample.epoch == epoch else { return .invalidState }
            guard sample.sequence < UInt64.max, sample.totals.isValid,
                  sample.sequence != 0 || sample.totals == .zero else { return .invalidPayload }
            if sample.sequence == motionSequence && sample.totals != appliedTotals { return .inconsistentFinalSample }
        case let .leave(final, anchor):
            guard motionGateOpen, anchor.isValid else { return .invalidState }
            return validateFinal(final)
        case .reset: break
        }
        return nil
    }

    private func validateFinal(_ sample: MotionSample) -> InputFault? {
        // Sequence zero is the legitimate all-zero baseline of an epoch with no motion.
        guard sample.epoch == epoch, sample.totals.isValid, sample.sequence < UInt64.max,
              sample.sequence >= motionSequence else { return .inconsistentFinalSample }
        if sample.sequence == motionSequence && sample.totals != appliedTotals { return .inconsistentFinalSample }
        return nil
    }

    private mutating func apply(_ sample: MotionSample) -> [InputInjection] {
        let delta = sample.totals.subtracting(appliedTotals)
        appliedTotals = sample.totals
        motionSequence = sample.sequence
        return delta == .zero ? [] : [.motion(delta)]
    }

    private mutating func flushFuture() -> [InputInjection] {
        future = future.filter { $0.key >= epoch }
        guard let pending = future.removeValue(forKey: epoch), pending.sample.sequence > motionSequence else { return [] }
        return apply(pending.sample)
    }

    private mutating func updateHeld(_ event: SemanticInput) {
        switch event {
        case let .press(control): held.insert(control)
        case let .release(control):
            held.remove(control)
            releasedAtScreenLock.remove(control)
        case .keyRepeat, .discreteScroll, .trackpad: break
        case let .mouseIntent(event): try? mouseIntents.apply(event) // Entire transition was validated before mutation.
        }
    }

    private func rejecting(_ fault: InputFault, after result: InputResult) -> InputResult {
        InputResult(.rejected(fault), injections: result.injections, requestsSnapshot: result.requestsSnapshot)
    }

    private mutating func protocolFailure(after result: InputResult) -> InputResult {
        let released = revoke(.protocolViolation)
        return InputResult(.rejected(.invalidSequence), injections: result.injections + released.injections)
    }

    private mutating func futureFault(_ fault: InputFault, after result: InputResult) -> InputResult {
        futureFaults += 1
        if futureFaults >= 3 {
            let released = revoke(.protocolViolation)
            return InputResult(.revoked(.protocolViolation), injections: result.injections + released.injections)
        }
        return InputResult(.rejected(fault), injections: result.injections, requestsSnapshot: true)
    }
}
