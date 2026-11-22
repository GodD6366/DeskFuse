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
    public private(set) var failure: String?
    public private(set) var inputRoundTripMilliseconds: UInt64?
    public private(set) var inputRoundTripMaximumMilliseconds: UInt64 = 0
    public private(set) var inputReceiptSamples: UInt64 = 0
    public var currentAnchor: InputAnchor { anchor }
    public var hasHeldControls: Bool { !held.isEmpty || !mouseIntents.isEmpty }
    public var admitMouseIntent: @MainActor (MouseIntentEvent) throws -> Void = { _ in throw MouseProfileError.notAcknowledged }
    public var canCapture: Bool { phase == .controlling && lease != nil && main.isActive && Self.now < deadline }
    public var captureDeadline: UInt64? { canCapture ? deadline : nil }
    public var isStopped: Bool { phase == .closed }
    private let main: NativeMainNode
    private let session: InputSession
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
    private var motionSequence: UInt64 = 0
    private var totals = MotionTotals.zero
    private var anchor = InputAnchor(x: 0, y: 0)
    private var held: Set<InputControl> = []
    private var mouseIntents = MouseIntentState()
    private var bounds: InputDisplayBounds?
    private var requests = 0
    private var lastSnapshotAt: UInt64 = 0
    private var lastSnapshotMotion: UInt64 = 0
    private var receiptTimes: [(sequence: UInt64, sent: UInt64)] = []
    private var appliedSequence: UInt64 = 0

    public init(main: NativeMainNode) throws {
        guard main.isActive, let binding = main.snapshot.binding else { throw InputControllerError.unavailable }
        self.main = main
        session = InputSession(id: binding.sessionID, generation: binding.generation, controller: main.localDeviceID, target: main.snapshot.peer)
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
        requestAt = Self.now; deadline = requestAt + ttl; denial = nil; phase = .requesting; onChanged()
        do {
            try await main.sendInputLease(message) { self.phase == .requesting && self.requestID == id }
        } catch { if !isStopped { fail(error) }; throw error }
    }
    public func receive(_ message: InputLeaseWireMessage) throws {
        guard !isStopped, main.isActive else { throw InputControllerError.unavailable }
        do {
            _ = try message.encoded()
            switch message {
            case let .grant(request, leaseID, display, topology, ttl):
                guard phase == .requesting, requestID == request, displayID == display, self.topology == topology, self.ttl == ttl,
                      Self.now < deadline else { throw InputControllerError.invalidReply }
                lease = InputLease(id: leaseID, session: session, displayID: display, topologyGeneration: topology)
                requestID = nil; renewal = nil; renewAt = requestAt + max(1, ttl / 3)
                epoch = 0; controlSequence = 0; motionSequence = 0; totals = .zero; held.removeAll(); mouseIntents = MouseIntentState()
                receiptTimes.removeAll(); appliedSequence = 0
                inputRoundTripMilliseconds = nil; inputRoundTripMaximumMilliseconds = 0; inputReceiptSamples = 0
                phase = .granted
            case let .denied(request, reason):
                guard phase == .requesting, requestID == request else { throw InputControllerError.invalidReply }
                requestID = nil; denial = reason; phase = .idle; deadline = 0
            case let .renewed(leaseID, ttl):
                guard phase == .granted || phase == .controlling || phase == .releasing, let lease, lease.id == leaseID,
                      let renewal, renewal.ttl == ttl else { throw InputControllerError.invalidReply }
                // A locally expired gate is terminal for this lease even if a
                // delayed renewal acknowledgement arrives on the same stream.
                guard Self.now < deadline else { throw InputControllerError.expired }
                deadline = renewal.sent + ttl; renewAt = renewal.sent + max(1, ttl / 3); self.renewal = nil
            case let .revoked(leaseID, _):
                guard let lease, lease.id == leaseID else { throw InputControllerError.invalidReply }
                self.lease = nil; renewal = nil; held.removeAll(); mouseIntents = MouseIntentState(); totals = .zero; deadline = 0; phase = .idle
                receiptTimes.removeAll()
            case let .applied(leaseID, sequence):
                guard main.inputReceiptsAvailable else { throw InputControllerError.invalidReply }
                // An already queued diagnostic may arrive after Revoked; it
                // cannot re-grant/renew a lease or affect the next lease.
                guard lease?.id == leaseID else { return }
                guard sequence <= controlSequence else { throw InputControllerError.invalidReply }
                guard sequence > appliedSequence else { return }
                appliedSequence = sequence
                if let sent = receiptTimes.first(where: { $0.sequence == sequence })?.sent {
                    let elapsed = Self.now - sent
                    inputRoundTripMilliseconds = elapsed
                    inputRoundTripMaximumMilliseconds = max(inputRoundTripMaximumMilliseconds, elapsed)
                    inputReceiptSamples += 1
                }
                receiptTimes.removeAll { $0.sequence <= sequence }
                return
            default: throw InputControllerError.invalidReply
            }
            onChanged()
        } catch { fail(error); throw error }
    }
    public func begin(anchor: InputAnchor, held: Set<InputControl> = []) throws {
        guard phase == .granted, main.inputChannelsReady, let lease, Self.now < deadline else { throw InputControllerError.unavailable }
        guard anchor.isValid, held.count <= 256, held.allSatisfy(\.isValid) else { throw InputWireError.invalidPayload }
        let anchor = bounds?.clamped(anchor) ?? anchor
        do { try sendReliable(.enter(epoch: 1, anchor: anchor, held: held), sequence: 1, lease: lease) } catch { fail(error); throw error }
        self.anchor = anchor; self.held = held; mouseIntents = MouseIntentState(); epoch = 1; controlSequence = 1; motionSequence = 0; totals = .zero
        lastSnapshotAt = Self.now; lastSnapshotMotion = 0
        phase = .controlling; onChanged()
    }
    public func move(dx: Double = 0, dy: Double = 0, scrollX: Double = 0, scrollY: Double = 0) throws {
        guard canCapture, let lease else { throw InputControllerError.unavailable }
        do {
            guard [dx, dy, scrollX, scrollY].allSatisfy(\.isFinite) else { throw InputWireError.invalidPayload }
            let rawPoint = InputAnchor(x: anchor.x + dx, y: anchor.y + dy)
            let point = bounds?.clamped(rawPoint) ?? rawPoint
            let next = MotionTotals(dx: totals.dx + point.x - anchor.x, dy: totals.dy + point.y - anchor.y, scrollX: totals.scrollX + scrollX, scrollY: totals.scrollY + scrollY)
            guard next.isValid, point.isValid, motionSequence < UInt64.max - 1 else { throw InputWireError.invalidPayload }
            let sample = MotionSample(epoch: epoch, sequence: motionSequence + 1, totals: next)
            try main.sendInput(.init(lease: lease, payload: .motion(sample)))
            totals = next; anchor = point; motionSequence += 1
        } catch { fail(error); throw error }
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
            case let .mouseIntent(event):
                guard main.mouseProfilesAvailable else { throw ControlProtocolError.unsupportedCapability }
                // Releases of a held old version remain valid after a profile
                // edit; only a new down requires the current exact Ack.
                if event.phase == .down { try admitMouseIntent(event) }
                try nextIntents.apply(event)
            }
            let final = MotionSample(epoch: epoch, sequence: motionSequence, totals: totals)
            try sendReliable(.transition(final: final, nextEpoch: epoch + 1, anchor: anchor, event: event), sequence: controlSequence + 1, lease: lease)
            held = nextHeld; mouseIntents = nextIntents; totals = .zero; epoch += 1; controlSequence += 1
            lastSnapshotAt = Self.now; lastSnapshotMotion = motionSequence
        } catch { fail(error); throw error }
    }
    /// Stops local capture synchronously. Only Revoked (after target thread
    /// release) returns idle. A missing acknowledgement closes main, not re-entry.
    public func release() {
        guard phase == .controlling || phase == .granted, let lease else { return }
        phase = .releasing; releaseAt = Self.now; onChanged()
        sending?.cancel()
        sending = Task { [weak self] in
            guard let self, !self.isStopped else { return }
            do { try await self.main.sendInputLease(.release(leaseID: lease.id)) { self.phase == .releasing && self.lease == lease } }
            catch { if !self.isStopped { self.fail(error) } }
        }
    }
    /// A terminal local stop closes main so target sees EOF/TTL; a silent stop
    /// while leaving a remotely granted lease active is not an allowed API.
    public func stop() {
        guard !isStopped else { return }
        phase = .closed; lease = nil; requestID = nil; renewal = nil; held.removeAll(); mouseIntents = MouseIntentState(); deadline = 0
        receiptTimes.removeAll()
        timer?.cancel(); timer = nil; sending?.cancel(); sending = nil
        onChanged(); main.close(reason: "input-controller-stopped")
    }
    private static var now: UInt64 { NativePairingClock.milliseconds }
    private func tick() {
        guard main.isActive else { stop(); return }
        if phase == .requesting, Self.now >= deadline { fail(InputControllerError.expired); return }
        if phase == .releasing {
            if Self.now - releaseAt >= 3_000 { fail(InputControllerError.expired) }
            return
        }
        guard phase == .granted || phase == .controlling else { return }
        guard Self.now < deadline else { fail(InputControllerError.expired); return }
        if phase == .controlling, Self.now - lastSnapshotAt >= 50, lastSnapshotMotion != motionSequence, let lease {
            do {
                guard controlSequence < UInt64.max - 1 else { throw InputWireError.invalidPayload }
                let sample = MotionSample(epoch: epoch, sequence: motionSequence, totals: totals)
                try sendReliable(.snapshot(sample), sequence: controlSequence + 1, lease: lease)
                controlSequence += 1; lastSnapshotAt = Self.now; lastSnapshotMotion = motionSequence
            } catch { fail(error); return }
        }
        if renewal == nil, Self.now >= renewAt, let lease {
            let sent = Self.now
            renewal = (sent, ttl)
            sending = Task { [weak self] in
                guard let self, !self.isStopped else { return }
                do {
                    try await self.main.sendInputLease(.renew(leaseID: lease.id, ttl: self.ttl)) {
                        (self.phase == .granted || self.phase == .controlling) && self.lease == lease && self.renewal?.sent == sent && Self.now < self.deadline
                    }
                } catch {
                    if !self.isStopped, self.lease == lease, self.phase == .granted || self.phase == .controlling { self.fail(error) }
                }
            }
        }
    }
    private func sendReliable(_ input: ReliableInput, sequence: UInt64, lease: InputLease) throws {
        let sent = Self.now
        try main.sendInput(.init(lease: lease, payload: .reliable(input, sequence: sequence)))
        if main.inputReceiptsAvailable {
            if receiptTimes.count == 128 { receiptTimes.removeFirst() }
            receiptTimes.append((sequence, sent))
        }
    }
    private func fail(_ error: any Error) { failure = String(String(describing: error).prefix(1_024)); stop() }
}
