import Foundation

public enum InputControllerPhase: String, Sendable { case idle, requesting, granted, controlling, releasing, closed }
public enum InputControllerError: String, Error, Sendable { case unavailable, invalidReply, expired, invalidState, capacity }

/// One explicitly chosen Target on one pinned main. It owns sender sequencing
/// and a conservative local lease deadline; a separate platform capture owner
/// must synchronously stop suppressing local input when onChanged closes gate.
@MainActor
public final class NativeInputController {
    public var onChanged: @MainActor () -> Void = {}
    public private(set) var phase: InputControllerPhase = .idle
    public private(set) var lease: InputLease?
    public private(set) var denial: InputLeaseDenial?
    /// Last target-side revocation. `.secureInput` is temporary and must not be
    /// presented as a permission loss or a closed device session.
    public private(set) var revocation: InputRevocation?
    public private(set) var failure: String?
    public private(set) var inputRoundTripMilliseconds: UInt64?
    public private(set) var inputRoundTripMaximumMilliseconds: UInt64 = 0
    public private(set) var inputReceiptSamples: UInt64 = 0
    public var currentAnchor: InputAnchor { anchor }
    public var hasHeldControls: Bool { !held.isEmpty || !mouseIntents.isEmpty }
    public var admitMouseIntent: @MainActor (MouseIntentEvent) throws -> Void = { _ in throw MouseProfileError.notAcknowledged }
    public var canCapture: Bool { phase == .controlling && lease != nil && main.isActive && clock() < deadline }
    public var captureDeadline: UInt64? { canCapture ? deadline : nil }
    public var isStopped: Bool { phase == .closed }
    private let main: NativeMainNode
    private let session: InputSession
    private let clock: @Sendable () -> UInt64
    private var requestID: UUID?
    private var displayID = ""
    private var topology: UInt64 = 0
    private var ttl: UInt64 = 0
    private var requestAt: UInt64 = 0
    private var deadline: UInt64 = 0
    private var renewAt: UInt64 = 0
    private var renewal: (sent: UInt64, ttl: UInt64)?
    private var releaseAt: UInt64 = 0
    private var timer: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var controlSequence: UInt64 = 0
    /// Coalesce only cumulative motion. A reliable button/key transition always carries the final totals.
    public var motionRateLimit = 0
    private var trailingMotion: Task<Void, Never>?
    private var lastMotionTime: UInt64 = 0
    private var motionSequence: UInt64 = 0
    private var totals = MotionTotals.zero
    private var anchor = InputAnchor(x: 0, y: 0)
    private var held: Set<InputControl> = []
    /// A press originating on the remote desktop has no file handoff.
    /// Observe only its first edge clamp, never ordinary motion or clicks.
    private var traceRemoteDragEdge = false
    private var mouseIntents = MouseIntentState()
    private var bounds: InputDisplayBounds?
    private var requests = 0
    private var lastSnapshotAt: UInt64 = 0
    private var lastSnapshotMotion: UInt64 = 0
    private var receiptTimes: [(sequence: UInt64, sent: UInt64)] = []
    private var appliedSequence: UInt64 = 0
    private var expiredRequests: Set<UUID> = []
    private var retiredLeases: Set<UUID> = []

    public convenience init(main: NativeMainNode) throws {
        try self.init(main: main, clock: { NativePairingClock.milliseconds })
    }

    init(main: NativeMainNode, clock: @escaping @Sendable () -> UInt64) throws {
        guard main.isActive, let binding = main.snapshot.binding else { throw InputControllerError.unavailable }
        self.main = main
        self.clock = clock
        session = InputSession(id: binding.sessionID, generation: binding.generation, controller: main.localDeviceID, target: main.snapshot.peer)
    }

    private var logTag: String { "peer#\(DFLog.tag(session.target.spkiSHA256)) controller" }

    private var leaseContext: String {
        let tag = lease.map { DFLog.tag($0.id.uuidString) } ?? "none"
        return "phase=\(phase.rawValue) lease=\(tag) ttlMs=\(ttl) renewalPending=\(renewal != nil) "
            + "held=\(hasHeldControls) mainActive=\(main.isActive)"
    }

    private func startTimer() {
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                guard let self, !self.isStopped else { return }
                self.tick()
            }
        }
    }
    public func request(displayID: String, topologyGeneration: UInt64, ttl: UInt64 = 1_000, bounds: InputDisplayBounds? = nil) async throws {
        guard phase == .idle, main.isActive else { throw InputControllerError.invalidState }
        guard requests < 1_024 else { throw InputControllerError.capacity }
        let id = try ControlBinding.fresh().sessionID
        let message = InputLeaseWireMessage.request(requestID: id, displayID: displayID, topologyGeneration: topologyGeneration, ttl: ttl)
        _ = try message.encoded()
        self.bounds = bounds
        requests += 1; requestID = id; self.displayID = displayID; topology = topologyGeneration; self.ttl = ttl
        requestAt = clock(); deadline = requestAt + ttl; denial = nil; failure = nil; revocation = nil
        phase = .requesting; onChanged()
        startTimer()
        do {
            try await main.sendInputLease(message) { self.phase == .requesting && self.requestID == id && self.clock() < self.deadline }
        } catch {
            if let protocolError = error as? ControlProtocolError, protocolError == .backpressure {
                if requestID == id { expire(reason: "request-backpressure") }
                throw InputControllerError.expired
            }
            if expiredRequests.contains(id) { throw InputControllerError.expired }
            if requestID == id, clock() >= deadline { expire(); throw InputControllerError.expired }
            if !isStopped { fail(error) }
            throw error
        }
    }
    public func receive(_ message: InputLeaseWireMessage) throws {
        guard !isStopped, main.isActive else { throw InputControllerError.unavailable }
        do {
            _ = try message.encoded()
            expireIfNeeded()
            switch message {
            case let .grant(request, leaseID, display, topology, ttl):
                if expiredRequests.remove(request) != nil { retiredLeases.insert(leaseID); releaseExpired(leaseID); return }
                guard phase == .requesting, requestID == request, displayID == display, self.topology == topology, self.ttl == ttl else { throw InputControllerError.invalidReply }
                lease = InputLease(id: leaseID, session: session, displayID: display, topologyGeneration: topology)
                requestID = nil; renewal = nil; renewAt = requestAt + max(1, ttl / 3)
                epoch = 0; controlSequence = 0; motionSequence = 0; totals = .zero; held.removeAll(); mouseIntents = MouseIntentState()
                receiptTimes.removeAll(); appliedSequence = 0
                inputRoundTripMilliseconds = nil; inputRoundTripMaximumMilliseconds = 0; inputReceiptSamples = 0
                phase = .granted
                DFLog.info("input", "\(logTag) granted lease=\(DFLog.tag(leaseID.uuidString)) ttlMs=\(ttl) topology=\(topology)")
            case let .denied(request, reason):
                if expiredRequests.remove(request) != nil { return }
                guard phase == .requesting, requestID == request else { throw InputControllerError.invalidReply }
                clearLease(); denial = reason
            case let .renewed(leaseID, ttl):
                if retiredLeases.contains(leaseID) { return }
                guard phase == .granted || phase == .controlling || phase == .releasing, let lease, lease.id == leaseID,
                      let renewal, renewal.ttl == ttl else { throw InputControllerError.invalidReply }
                if phase == .releasing { self.renewal = nil; return }
                deadline = renewal.sent + ttl; renewAt = renewal.sent + max(1, ttl / 3); self.renewal = nil
            case let .revoked(leaseID, reason):
                if retiredLeases.contains(leaseID) { return }
                guard let lease, lease.id == leaseID else { throw InputControllerError.invalidReply }
                revocation = reason
                if reason == .expired { failure = InputControllerError.expired.rawValue }
                clearLease()
            case let .applied(leaseID, sequence):
                guard main.inputReceiptsAvailable else { throw InputControllerError.invalidReply }
                // An already queued diagnostic may arrive after Revoked; it
                // cannot re-grant/renew a lease or affect the next lease.
                guard lease?.id == leaseID else { return }
                guard sequence <= controlSequence else { throw InputControllerError.invalidReply }
                guard sequence > appliedSequence else { return }
                appliedSequence = sequence
                if let sent = receiptTimes.first(where: { $0.sequence == sequence })?.sent {
                    let elapsed = clock() - sent
                    inputRoundTripMilliseconds = elapsed
                    inputRoundTripMaximumMilliseconds = max(inputRoundTripMaximumMilliseconds, elapsed)
                    inputReceiptSamples += 1
                }
                receiptTimes.removeAll { $0.sequence <= sequence }
                return
            default: throw InputControllerError.invalidReply
            }
            onChanged()
            if case let .revoked(leaseID, reason) = message {
                DFLog.info("input", "\(logTag) revoked reason=\(reason.rawValue) lease=\(DFLog.tag(leaseID.uuidString))")
            }
        } catch { fail(error); throw error }
    }
    public func begin(anchor: InputAnchor, held: Set<InputControl> = []) throws {
        expireIfNeeded()
        guard phase == .granted, main.inputChannelsReady, let lease else { throw InputControllerError.unavailable }
        guard anchor.isValid, held.count <= 256, held.allSatisfy(\.isValid) else { throw InputWireError.invalidPayload }
        let anchor = bounds?.clamped(anchor) ?? anchor
        do { try sendReliable(.enter(epoch: 1, anchor: anchor, held: held), sequence: 1, lease: lease) } catch { fail(error); throw error }
        self.anchor = anchor; self.held = held; mouseIntents = MouseIntentState(); epoch = 1; controlSequence = 1; motionSequence = 0; totals = .zero
        traceRemoteDragEdge = false
        trailingMotion?.cancel(); trailingMotion = nil; lastMotionTime = 0
        lastSnapshotAt = clock(); lastSnapshotMotion = 0
        phase = .controlling; onChanged()
    }
    public func move(dx: Double = 0, dy: Double = 0, scrollX: Double = 0, scrollY: Double = 0) throws {
        guard canCapture, let lease else { throw InputControllerError.unavailable }
        do {
            guard [dx, dy, scrollX, scrollY].allSatisfy(\.isFinite) else { throw InputWireError.invalidPayload }
            let rawPoint = InputAnchor(x: anchor.x + dx, y: anchor.y + dy)
            let point = bounds?.clamped(rawPoint) ?? rawPoint
            if traceRemoteDragEdge, point != rawPoint {
                traceRemoteDragEdge = false
                DFLog.fileDrag(.source, nil, "remote-edge-clamped",
                               "attempt=\(DFLog.tag(UUID().uuidString)) lease=\(DFLog.tag(lease.id.uuidString)) reason=remote-press")
            }
            let next = MotionTotals(dx: totals.dx + point.x - anchor.x, dy: totals.dy + point.y - anchor.y, scrollX: totals.scrollX + scrollX, scrollY: totals.scrollY + scrollY)
            guard next.isValid, point.isValid, motionSequence < UInt64.max - 1 else { throw InputWireError.invalidPayload }
            totals = next; anchor = point; motionSequence += 1
            let interval = [125, 250, 500].contains(motionRateLimit) ? UInt64(1000 / motionRateLimit) : 0
            let now = clock()
            if interval > 0, now < lastMotionTime + interval {
                guard trailingMotion == nil else { return }
                let delay = lastMotionTime + interval - now
                let currentEpoch = epoch
                trailingMotion = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(Int(delay))) } catch { return }
                    guard let self, !Task.isCancelled, self.canCapture, self.lease == lease, self.epoch == currentEpoch else { return }
                    self.trailingMotion = nil
                    do { try self.sendCurrentMotion(lease) } catch { self.fail(error) }
                }
            } else {
                trailingMotion?.cancel(); trailingMotion = nil
                try sendCurrentMotion(lease)
            }
        } catch { fail(error); throw error }
    }
    private func sendCurrentMotion(_ lease: InputLease) throws {
        let sample = MotionSample(epoch: epoch, sequence: motionSequence, totals: totals)
        try main.sendInput(.init(lease: lease, payload: .motion(sample)))
        lastMotionTime = clock()
    }

    public func sendCaptured(_ input: SemanticInput, profile: MouseProfile?) throws {
        let optionHeld = held.contains(.key(page: 7, usage: 226)) || held.contains(.key(page: 7, usage: 230))
        try send(mouseIntents.captured(input, profile: profile, bypassPrimary: optionHeld))
    }

    public func send(_ event: SemanticInput) throws {
        guard canCapture, let lease else { throw InputControllerError.unavailable }
        do {
            guard event.isValid, epoch < UInt64.max - 1, controlSequence < UInt64.max - 1 else { throw InputWireError.invalidPayload }
            var nextHeld = held
            var nextIntents = mouseIntents
            switch event {
            case let .press(control): guard nextHeld.insert(control).inserted else { throw InputControllerError.invalidState }
            case let .release(control): guard nextHeld.remove(control) != nil else { throw InputControllerError.invalidState }
            case let .keyRepeat(control): guard nextHeld.contains(control) else { throw InputControllerError.invalidState }
            case .discreteScroll: break
            case .trackpad:
                guard main.inputTrackpadAvailable else { throw ControlProtocolError.unsupportedCapability }
            case let .mouseIntent(event):
                guard main.mouseProfilesAvailable else { throw ControlProtocolError.unsupportedCapability }
                // Releases of a held old version remain valid after a profile
                // edit; only a new down requires the current exact Ack.
                if event.phase == .down { try admitMouseIntent(event) }
                try nextIntents.apply(event)
            }
            trailingMotion?.cancel(); trailingMotion = nil
            let final = MotionSample(epoch: epoch, sequence: motionSequence, totals: totals)
            try sendReliable(.transition(final: final, nextEpoch: epoch + 1, anchor: anchor, event: event), sequence: controlSequence + 1, lease: lease)
            held = nextHeld; mouseIntents = nextIntents; totals = .zero; epoch += 1; controlSequence += 1
            if case .press(.button(0)) = event { traceRemoteDragEdge = true }
            if case .release(.button(0)) = event { traceRemoteDragEdge = false }
            lastSnapshotAt = clock(); lastSnapshotMotion = motionSequence
        } catch { fail(error); throw error }
    }
    /// Stops local capture synchronously and waits for Revoked or the release timeout.
    public func release() {
        guard phase == .controlling || phase == .granted, let lease else { return }
        if let pending = trailingMotion {
            pending.cancel()
            trailingMotion = nil
            // Attempt the last accumulated displacement, but a congested motion
            // stream must never prevent the reliable lease release.
            if canCapture { try? sendCurrentMotion(lease) }
        }
        phase = .releasing; releaseAt = clock(); onChanged()
        sending?.cancel()
        sending = Task { [weak self] in
            guard let self, !self.isStopped else { return }
            do { try await self.main.sendInputLease(.release(leaseID: lease.id)) { self.phase == .releasing && self.lease == lease } }
            catch {
                if self.phase == .releasing && self.lease == lease { self.expire(reason: "release-send-failed") }
            }
        }
    }

    public func cancelLease() {
        if phase == .requesting {
            if let requestID { expiredRequests.insert(requestID) }
            clearLease(); onChanged()
        } else {
            release()
        }
    }
    /// A terminal local stop closes main so target sees EOF/TTL; a silent stop
    /// while leaving a remotely granted lease active is not an allowed API.
    public func stop() {
        guard !isStopped else { return }
        let context = phase != .idle || failure != nil ? leaseContext : nil
        phase = .closed; lease = nil; requestID = nil; renewal = nil; held.removeAll(); mouseIntents = MouseIntentState(); deadline = 0
        receiptTimes.removeAll()
        timer?.cancel(); timer = nil; sending?.cancel(); sending = nil
        onChanged(); main.close(reason: "input-controller-stopped")
        if let context { DFLog.info("input", "\(logTag) stopped failed=\(failure != nil) \(context)") }
    }
    private func clearLease() {
        if let lease { retiredLeases.insert(lease.id) }
        lease = nil; requestID = nil; renewal = nil; held.removeAll(); mouseIntents = MouseIntentState(); totals = .zero
        deadline = 0; phase = .idle; receiptTimes.removeAll()
        timer?.cancel(); timer = nil
        sending?.cancel(); sending = nil
    }

    private func expire(reason: String = "deadline") {
        let context = leaseContext
        if let requestID { expiredRequests.insert(requestID) }
        let leaseID = lease?.id
        let shouldRelease = phase != .releasing
        failure = InputControllerError.expired.rawValue
        clearLease()
        if shouldRelease, let leaseID { releaseExpired(leaseID) }
        onChanged()
        DFLog.warning("input", "\(logTag) expired reason=\(reason) \(context)")
    }

    private func releaseExpired(_ id: UUID) {
        Task { [weak main] in
            try? await main?.sendInputLease(.release(leaseID: id))
        }
    }

    private func expireIfNeeded() {
        let now = clock()
        switch phase {
        case .requesting, .granted, .controlling: if now >= deadline { expire() }
        case .releasing: if now - releaseAt >= 3_000 { expire() }
        case .idle, .closed: break
        }
    }

    private func tick() {
        guard main.isActive else { stop(); return }
        expireIfNeeded()
        guard phase == .granted || phase == .controlling else { return }
        if phase == .controlling, clock() - lastSnapshotAt >= 50, lastSnapshotMotion != motionSequence, let lease {
            do {
                guard controlSequence < UInt64.max - 1 else { throw InputWireError.invalidPayload }
                let sample = MotionSample(epoch: epoch, sequence: motionSequence, totals: totals)
                try sendReliable(.snapshot(sample), sequence: controlSequence + 1, lease: lease)
                controlSequence += 1; lastSnapshotAt = clock(); lastSnapshotMotion = motionSequence
            } catch { fail(error); return }
        }
        if renewal == nil, clock() >= renewAt, let lease {
            let sent = clock()
            renewal = (sent, ttl)
            sending = Task { [weak self] in
                guard let self, !self.isStopped else { return }
                do {
                    try await self.main.sendInputLease(.renew(leaseID: lease.id, ttl: self.ttl)) {
                        (self.phase == .granted || self.phase == .controlling) && self.lease == lease && self.renewal?.sent == sent && self.clock() < self.deadline
                    }
                } catch {
                    if self.lease == lease, self.phase == .granted || self.phase == .controlling {
                        self.expire(reason: "renewal-send-failed")
                    }
                }
            }
        }
    }
    private func sendReliable(_ input: ReliableInput, sequence: UInt64, lease: InputLease) throws {
        let sent = clock()
        try main.sendInput(.init(lease: lease, payload: .reliable(input, sequence: sequence)))
        if main.inputReceiptsAvailable {
            if receiptTimes.count == 128 { receiptTimes.removeFirst() }
            receiptTimes.append((sequence, sent))
        }
    }
    private func fail(_ error: any Error) { failure = String(String(describing: error).prefix(1_024)); stop() }
}
