import Foundation
import Network

/// Restricted pairing ALPN + one Control stream. No application Ready, data
/// stream, lease or clipboard capability. The actor's local decisions are fed
/// by its FIFO owner; callbacks never call verifyLocally on receipt of Confirm.
@MainActor
public final class NativePairingChannel {
    public let id = UUID()
    public var onAuthenticated: @MainActor (DeviceID) throws -> Void = { _ in }
    public var onMessage: @MainActor (PairingMessage, DeviceID) throws -> Void = { _, _ in }
    public var onMessageWritten: @MainActor (PairingMessage) throws -> Void = { _ in }
    public var onClosed: @MainActor (String) -> Void = { _ in }
    public private(set) var isStopped = false
    public private(set) var authenticatedPeer: DeviceID?
    public private(set) var receivedMessages = 0
    public private(set) var sentMessages = 0
    public private(set) var processedDataBytes: UInt64 = 0
    public private(set) var peakReassemblyBytes = 0
    private let connection: NWConnection
    private let socket: NativeTCPPeer
    private let client: Bool
    private let expectedPin: DeviceID?
    private let deadline: UInt64
    private var decoder = try! ControlMessageDecoder(maximum: PairingMessage.maximumBodyBytes)
    private var controlID: UInt32?
    private var authenticatedNotified = false
    private var authenticatedAt: UInt64?
    private var scheduledBytes: UInt64 = 0
    private var receipts: [(end: UInt64, message: PairingMessage)] = []
    private var timer: Task<Void, Never>?
    private var started = false

    /// Construct the underlying connection with .pairing purpose and either an
    /// explicit local pairing window, or .pinned(expectedPin) for NEW reconnect.
    public init(connection: NWConnection, role: TCPMuxRole, expectedPin: DeviceID?, deadlineMilliseconds: UInt64) {
        self.connection = connection; client = role == .client; self.expectedPin = expectedPin; deadline = deadlineMilliseconds
        socket = NativeTCPPeer(connection: connection, role: role, localSessionInitiator: role == .client, purpose: .pairing)
    }
    public func start() {
        guard !started, !isStopped else { return }
        started = true
        socket.onTransportReady = { [weak self] in try self?.transportReady() }
        socket.onEvent = { [weak self] event in try self?.event(event) }
        socket.onFrameWritten = { [weak self] frame in try self?.written(frame) }
        socket.onFailure = { [weak self] reason in self?.close(reason: "transport:\(reason)") }
        socket.start()
        let began = NativePairingClock.milliseconds
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.isStopped else { return }
                do {
                    try self.live()
                    if !self.authenticatedNotified, NativePairingClock.milliseconds - began >= 5_000 { throw ControlProtocolError.handshakeTimeout }
                    if self.receivedMessages == 0, let authenticatedAt = self.authenticatedAt,
                       NativePairingClock.milliseconds - authenticatedAt >= 5_000 { throw ControlProtocolError.handshakeTimeout }
                    try self.decoder.tick(now: NativePairingClock.milliseconds)
                } catch { self.close(reason: String(describing: error)) }
            }
        }
    }
    public func send(_ message: PairingMessage) throws {
        try live()
        guard authenticatedNotified, let controlID else { throw PairingWireError.closed }
        guard sentMessages < 32, receipts.count < 8 else { throw PairingWireError.messageLimit }
        let packet = try message.framed()
        try socket.enqueue(packet, on: controlID)
        guard !isStopped else { throw PairingWireError.closed }
        scheduledBytes += UInt64(packet.count)
        receipts.append((scheduledBytes, message))
        sentMessages += 1
    }
    public func close(reason: String = "local-close") {
        guard !isStopped else { return }
        isStopped = true
        timer?.cancel(); timer = nil
        decoder.close(); receipts.removeAll()
        socket.stop()
        onClosed(reason)
    }
    private func live() throws {
        guard !isStopped else { throw PairingWireError.closed }
        guard NativePairingClock.milliseconds < deadline else { throw PairingError.expired }
    }
    private func transportReady() throws {
        try live()
        authenticatedPeer = try NativeTLS.authenticatedTCPPeer(connection, expected: expectedPin, purpose: .pairing)
        if client { controlID = try socket.open(.control) }
        try notifyAuthenticated()
    }
    private func notifyAuthenticated() throws {
        guard !authenticatedNotified, let authenticatedPeer, controlID != nil else { return }
        authenticatedNotified = true
        authenticatedAt = NativePairingClock.milliseconds
        try onAuthenticated(authenticatedPeer)
    }
    private func event(_ event: TCPMuxEvent) throws {
        try live()
        switch event {
        case let .opened(id, channel, header):
            guard !client, controlID == nil, channel == .control, header.isEmpty else { throw PairingWireError.unexpectedStream }
            controlID = id
            try notifyAuthenticated()
        case let .readable(id):
            guard id == controlID, let authenticatedPeer else { throw PairingWireError.unexpectedStream }
            let bodies = try decoder.append(socket.consume(id), now: NativePairingClock.milliseconds)
            peakReassemblyBytes = max(peakReassemblyBytes, decoder.bufferedBytes, bodies.map(\.count).max() ?? 0)
            for body in bodies {
                guard !isStopped, receivedMessages < 32 else { throw PairingWireError.messageLimit }
                receivedMessages += 1
                try onMessage(PairingMessage.decode(body), authenticatedPeer)
            }
        case .accepted, .writable: break
        case .rejected, .remoteFinished, .reset, .closed: throw PairingWireError.unexpectedStream
        }
    }
    private func written(_ frame: TCPFrame) throws {
        guard !isStopped, frame.channel == .control, frame.operation == .data else { return }
        processedDataBytes += UInt64(frame.payload.count)
        guard processedDataBytes <= scheduledBytes else { throw PairingWireError.unexpectedMessage }
        while let receipt = receipts.first, processedDataBytes >= receipt.end {
            receipts.removeFirst()
            try onMessageWritten(receipt.message)
            if isStopped { return }
        }
    }
}
