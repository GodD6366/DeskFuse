import Foundation
import Network

/// Owns one trusted TCP main connection, one Control stream and bounded message
/// queues. No lease, clipboard, file or workflow capability is advertised yet.
/// MainActor matches the socket PoC; a future real input path is separate.
@MainActor
public final class NativeControlPeer {
    public var onActive: @MainActor () throws -> Void = {}
    public var onDeliveryProbe: @MainActor (Data) throws -> Void = { _ in }
    public var onClipboard: @MainActor (ClipboardWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    /// Exactly once for local revoke/close, remote EOF, timeout or parse/callback
    /// failure. Consumers must revoke any access they associated with this owner.
    public var onClosed: @MainActor (String) -> Void = { _ in }
    public var isActive: Bool { !isStopped && session?.isActive == true }
    public var binding: ControlBinding? { session?.binding }
    public private(set) var isStopped = false
    public private(set) var authenticatedPeer: DeviceID?
    public private(set) var peakReassemblyBytes = 0
    public private(set) var peakOutboundBytes = 0
    public private(set) var deliveredMessages = 0
    public private(set) var receivedPongs = 0
    public static let outboundLimit = 8 * 1024 * 1024 + 8
    private struct Pending { let bytes: Data; var offset = 0 }
    private let connection: NWConnection
    private let socket: NativeTCPPeer
    private let local: DeviceID
    private let trust: TrustedPeer
    private let initiator: Bool
    private let options: ControlSessionOptions
    private var session: ControlSession?
    private var decoder: ControlMessageDecoder
    private var controlID: UInt32?
    private var pending: [Pending] = []
    private var pendingBytes = 0
    private var timer: Task<Void, Never>?
    private var started = false

    /// Construct connection/listener with NativeTLS's .pinned(trust.deviceID)
    /// policy. The peer pin and main ALPN are checked again on this exact socket.
    public init(connection: NWConnection, role: TCPMuxRole, local: DeviceID, trust: TrustedPeer,
                options: ControlSessionOptions = .init()) throws {
        guard trust.status == .trusted, local != trust.deviceID else { throw PairingError.incomplete }
        self.connection = connection; self.local = local; self.trust = trust; self.options = options
        initiator = role == .client
        decoder = try ControlMessageDecoder(maximum: options.receiveMaximum)
        socket = NativeTCPPeer(connection: connection, role: role, localSessionInitiator: role == .client)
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

    public func close(reason: String = "local close") {
        guard !isStopped else { return }
        isStopped = true
        session?.close()
        decoder.close()
        pending.removeAll()
        pendingBytes = 0
        timer?.cancel()
        timer = nil
        socket.stop()
        onClosed(reason)
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    private func transportReady() throws {
        let peer = try NativeTLS.authenticatedTCPPeer(connection, expected: trust.deviceID)
        authenticatedPeer = peer
        var state = try ControlSession(local: local, authenticatedPeer: peer, trust: trust, initiator: initiator, options: options)
        let effects = try state.start(now: Self.now)
        session = state
        if initiator { controlID = try socket.open(.control) }
        try apply(effects)
    }
    private func event(_ event: TCPMuxEvent) throws {
        guard !isStopped else { return }
        switch event {
        case let .opened(id, channel, header):
            guard !initiator, controlID == nil, channel == .control, header.isEmpty else { throw ControlProtocolError.unexpectedStream }
            controlID = id
        case let .readable(id):
            guard id == controlID else { throw ControlProtocolError.unexpectedStream }
            let bytes = try socket.consume(id)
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
        while let first = pending.first {
            let end = min(first.offset + TCPFrame.maximumPayload, first.bytes.count)
            do { try socket.enqueue(first.bytes.subdata(in: first.offset..<end), on: controlID) }
            catch TCPMuxError.backpressure { return }
            if end == first.bytes.count { pendingBytes -= first.bytes.count; pending.removeFirst() }
            else { pending[0].offset = end }
        }
    }
}
