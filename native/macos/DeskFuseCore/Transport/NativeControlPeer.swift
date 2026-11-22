import Foundation
@preconcurrency import Network

/// Owns one trusted TCP/QUIC main connection, one Control stream and bounded message
/// queues, with opt-in clipboard and input capabilities. Input events have their
/// own logical streams and fixed admission envelope; they cannot grant a lease.
/// MainActor matches the socket PoC; OS injection stays on its dedicated thread.
@MainActor
public final class NativeControlPeer {
    public var onActive: @MainActor () throws -> Void = {}
    public var onDeliveryProbe: @MainActor (Data) throws -> Void = { _ in }
    public var onClipboard: @MainActor (ClipboardWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onTransfer: @MainActor (TransferControlMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onBulk: @MainActor (BulkControlMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onInputLease: @MainActor (InputLeaseWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onMouseProfile: @MainActor (MouseProfileWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onWorkflow: @MainActor (WorkflowSyncMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onInputEnvelope: @MainActor (InputWireEnvelope) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var inputChannelsReady: Bool { isActive && inputControlID != nil && motionID != nil }
    /// Exactly once for local revoke/close, remote EOF, timeout or parse/callback
    /// failure. Consumers must revoke any access they associated with this owner.
    public var onClosed: @MainActor (String) -> Void = { _ in }
    public var isActive: Bool { !isStopped && session?.isActive == true }
    public var binding: ControlBinding? { session?.binding }
    public var remoteHost: NWEndpoint.Host? { socket.remoteHost }
    public var connectionRoute: NativeConnectionRoute? { socket.connectionRoute }
    public var roundTripMilliseconds: UInt64? { session?.lastRoundTripMilliseconds }
    public var inputReceiptsAvailable: Bool { isActive && session?.negotiated.contains(.inputReceipts) == true }
    public var mouseProfilesAvailable: Bool { isActive && session?.negotiated.contains([.input, .mouseProfiles]) == true }
    public var workflowsAvailable: Bool { isActive && session?.negotiated.contains(.workflows) == true }
    public private(set) var isStopped = false
    public private(set) var authenticatedPeer: DeviceID?
    public private(set) var peakReassemblyBytes = 0
    public private(set) var peakOutboundBytes = 0
    public private(set) var deliveredMessages = 0
    public private(set) var receivedPongs = 0
    public static let outboundLimit = 8 * 1024 * 1024 + 8
    private struct Pending { let bytes: Data; var offset = 0 }
    private let socket: any MainBusinessTransport
    private let local: DeviceID
    private let trust: TrustedPeer
    private let initiator: Bool
    private let options: ControlSessionOptions
    private var session: ControlSession?
    private var decoder: ControlMessageDecoder
    private var controlID: UInt32?
    private var inputControlID: UInt32?
    private var motionID: UInt32?
    private var inputDecoder: ControlMessageDecoder
    private var motionDecoder: ControlMessageDecoder
    private var inputPending: [Data] = []
    private var motionPending: [Data] = []
    private var inputPendingBytes = 0
    private var inputPeriod: UInt64 = 0
    private var inputReceivedCount = 0
    private var pending: [Pending] = []
    private var pendingBytes = 0
    private var timer: Task<Void, Never>?
    private var started = false

    /// Construct connection/listener with NativeTLS's .pinned(trust.deviceID)
    /// policy. The peer pin and main ALPN are checked again on this exact socket.
    public convenience init(connection: NWConnection, role: TCPMuxRole, local: DeviceID, trust: TrustedPeer,
                options: ControlSessionOptions = .init()) throws {
        try self.init(socket: NativeTCPPeer(connection: connection, role: role, localSessionInitiator: role == .client), role: role, local: local, trust: trust, options: options)
    }
    convenience init(group: nw_connection_group_t, role: TCPMuxRole, local: DeviceID, trust: TrustedPeer,
                     options: ControlSessionOptions) throws {
        try self.init(socket: NativeQUICPeer(group: group, initiator: role == .client, expected: trust.deviceID), role: role, local: local, trust: trust, options: options)
    }
    private init(socket: any MainBusinessTransport, role: TCPMuxRole, local: DeviceID, trust: TrustedPeer,
                 options: ControlSessionOptions) throws {
        guard trust.status == .trusted, local != trust.deviceID else { throw PairingError.incomplete }
        self.socket = socket; self.local = local; self.trust = trust; self.options = options
        initiator = role == .client
        decoder = try ControlMessageDecoder(maximum: options.receiveMaximum)
        inputDecoder = try ControlMessageDecoder(maximum: InputWireEnvelope.maximumBodyBytes)
        motionDecoder = try ControlMessageDecoder(maximum: InputWireEnvelope.maximumBodyBytes)
    }

    public func start() {
        guard !started, !isStopped else { return }
        started = true
        socket.onTransportReady = { [weak self] in try self?.transportReady() }
        socket.onEvent = { [weak self] event in try self?.event(event) }
        socket.onWriteProgress = { [weak self] in try self?.pump() }
        socket.onFailure = { [weak self] error in self?.close(reason: "transport: \(error)") }
        socket.start()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.isStopped else { return }
                do {
                    try self.decoder.tick(now: Self.now)
                    try self.inputDecoder.tick(now: Self.now)
                    try self.motionDecoder.tick(now: Self.now)
                    if let effects = try self.session?.tick(now: Self.now) { try self.apply(effects) }
                } catch { self.close(reason: String(describing: error)); return }
            }
        }
    }

    /// Retryable queue backpressure is surfaced before changing queued messages.
    public func sendDeliveryProbe(_ bytes: Data) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.deliveryProbe(bytes))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendClipboard(_ message: ClipboardWireMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.clipboard(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }

    public func sendTransfer(_ message: TransferControlMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.transfer(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendMouseProfile(_ message: MouseProfileWireMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.mouseProfile(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendWorkflow(_ message: WorkflowSyncMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.workflow(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendBulk(_ message: BulkControlMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.bulk(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func validateBulk(_ binding: ControlBinding) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try session.validateBulkBinding(binding)
    }
    public func sendInputLease(_ message: InputLeaseWireMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.inputLease(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendInput(_ packet: InputWirePacket) throws {
        guard !isStopped, let session, inputChannelsReady else { throw ControlProtocolError.notReady }
        try session.validateInputBinding(ControlBinding(sessionID: packet.lease.session.id, generation: packet.lease.session.generation))
        if case .reliable(.transition(_, _, _, .mouseIntent), _) = packet.payload,
           !session.negotiated.contains(.mouseProfiles) { throw ControlProtocolError.unsupportedCapability }
        let bytes = try packet.framed()
        guard inputPending.count + motionPending.count < 128, inputPendingBytes + bytes.count <= 256 * 1024 else { throw ControlProtocolError.backpressure }
        if packet.payload.channel == .motion { motionPending.append(bytes) } else { inputPending.append(bytes) }
        inputPendingBytes += bytes.count
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }

    public func close(reason: String = "local close") {
        guard !isStopped else { return }
        isStopped = true
        session?.close()
        decoder.close(); inputDecoder.close(); motionDecoder.close()
        inputPending.removeAll(); motionPending.removeAll(); inputPendingBytes = 0
        pending.removeAll()
        pendingBytes = 0
        timer?.cancel()
        timer = nil
        socket.stop()
        onClosed(reason)
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    private func transportReady() throws {
        let peer = try socket.authenticatedPeer(expected: trust.deviceID)
        authenticatedPeer = peer
        var state = try ControlSession(local: local, authenticatedPeer: peer, trust: trust, initiator: initiator, options: options)
        let effects = try state.start(now: Self.now)
        session = state
        if initiator { controlID = try socket.open(.control, header: Data()) }
        try apply(effects)
    }
    private func event(_ event: TCPMuxEvent) throws {
        guard !isStopped else { return }
        switch event {
        case let .opened(id, channel, header):
            guard !initiator, header.isEmpty else { throw ControlProtocolError.unexpectedStream }
            if channel == .control {
                guard controlID == nil else { throw ControlProtocolError.unexpectedStream }
                controlID = id
            } else {
                guard options.capabilities.contains(.input), channel == .inputControl || channel == .motion else { throw ControlProtocolError.unexpectedStream }
                guard let session, let binding = session.binding else { throw ControlProtocolError.notReady }
                try session.validateInputBinding(binding)
                switch channel {
                case .inputControl: guard inputControlID == nil else { throw ControlProtocolError.unexpectedStream }; inputControlID = id
                case .motion: guard motionID == nil else { throw ControlProtocolError.unexpectedStream }; motionID = id
                default: throw ControlProtocolError.unexpectedStream
                }
            }
        case let .readable(id):
            if id == inputControlID || id == motionID { try receiveInput(on: id); return }
            guard id == controlID else { throw ControlProtocolError.unexpectedStream }
            let bytes = try socket.consume(id, maximum: TCPFrame.maximumPayload)
            let bodies = try decoder.append(bytes, now: Self.now)
            peakReassemblyBytes = max(peakReassemblyBytes, decoder.bufferedBytes, bodies.map(\.count).max() ?? 0)
            for body in bodies {
                if isStopped { return }
                let message = try ControlMessage.decode(body)
                guard let effects = try session?.receive(message, now: Self.now) else { throw ControlProtocolError.notReady }
                if case .pong = message { receivedPongs += 1 }
                try apply(effects)
            }
        case .accepted, .writable: try pump()
        case .rejected, .remoteFinished, .reset, .closed: throw ControlProtocolError.unexpectedStream
        }
    }
    private func apply(_ effects: ControlEffects) throws {
        for message in effects.outbound { try enqueue(message) }
        try pump()
        if effects.activated { try onActive() }
        if let bytes = effects.delivered { deliveredMessages += 1; try onDeliveryProbe(bytes) }
        if let message = effects.clipboard { try onClipboard(message) }
        if let message = effects.transfer { try onTransfer(message) }
        if let message = effects.mouseProfile { try onMouseProfile(message) }
        if let message = effects.workflow { try onWorkflow(message) }
        if let message = effects.bulk { try onBulk(message) }
        if let message = effects.inputLease {
            // Receiving a lease Control record proves the peer has processed
            // this side's Ready (same ordered Control stream). Opening earlier
            // could let a mux OPEN overtake the still-queued Ready record.
            if initiator, inputControlID == nil {
                inputControlID = try socket.open(.inputControl, header: Data())
                motionID = try socket.open(.motion, header: Data())
            }
            try onInputLease(message)
        }
    }
    private func receiveInput(on id: UInt32) throws {
        guard let session, let binding = session.binding else { throw ControlProtocolError.notReady }
        try session.validateInputBinding(binding)
        let bytes = try socket.consume(id, maximum: TCPFrame.maximumPayload)
        let channel: TCPChannel = id == inputControlID ? .inputControl : .motion
        let bodies = try channel == .inputControl ? inputDecoder.append(bytes, now: Self.now) : motionDecoder.append(bytes, now: Self.now)
        if Self.now - inputPeriod >= 1_000 { inputPeriod = Self.now; inputReceivedCount = 0 }
        inputReceivedCount += bodies.count
        guard inputReceivedCount <= 2_048 else { throw ControlProtocolError.messageFlood }
        for body in bodies {
            guard !isStopped else { return }
            try onInputEnvelope(InputWireEnvelope(body: body, channel: channel, expectedBinding: binding))
        }
    }
    private func enqueue(_ message: ControlMessage) throws {
        let packet = try message.framed(maximum: session?.sendMaximum ?? ControlMessage.minimumReceiveMaximum)
        guard pending.count < 16, pendingBytes + packet.count <= Self.outboundLimit else { throw ControlProtocolError.backpressure }
        pending.append(Pending(bytes: packet))
        pendingBytes += packet.count
        peakOutboundBytes = max(peakOutboundBytes, pendingBytes)
    }
    private func pump() throws {
        guard !isStopped, let controlID else { return }
        if let id = inputControlID {
            while let first = inputPending.first {
                do { try socket.enqueue(first, on: id) } catch TCPMuxError.backpressure { break }
                inputPendingBytes -= first.count; inputPending.removeFirst()
            }
        }
        if let id = motionID {
            while let first = motionPending.first {
                do { try socket.enqueue(first, on: id) } catch TCPMuxError.backpressure { break }
                inputPendingBytes -= first.count; motionPending.removeFirst()
            }
        }
        while let first = pending.first {
            let end = min(first.offset + TCPFrame.maximumPayload, first.bytes.count)
            do { try socket.enqueue(first.bytes.subdata(in: first.offset..<end), on: controlID) }
            catch TCPMuxError.backpressure { return }
            if end == first.bytes.count { pendingBytes -= first.bytes.count; pending.removeFirst() }
            else { pending[0].offset = end }
        }
    }
}
