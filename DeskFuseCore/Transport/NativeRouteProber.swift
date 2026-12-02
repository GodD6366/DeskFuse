import Foundation
@preconcurrency import Network

/// Ephemeral UDP echo responder bound to the active main session's `sessionID`
/// so peers can measure true round-trip latency across every IPv4 interface
/// (`雷电` / `有线` / `Wi-Fi`) without touching the authenticated Control socket.
@MainActor
public final class NativeRouteProbeServer {
    private nonisolated static let requestMagic = Data("DFRP".utf8)
    private nonisolated static let responseMagic = Data("DFRA".utf8)
    private nonisolated static let packetLength = 28

    private let sessionBytes: Data
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.route-probe-server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    public private(set) var port: UInt16?

    public init(sessionID: UUID) {
        var raw = sessionID.uuid
        self.sessionBytes = withUnsafeBytes(of: &raw) { Data($0) }
    }

    public func start() async throws -> UInt16 {
        if let port, listener != nil { return port }
        let parameters = NWParameters.udp
        NativeTLS.enforceIPv4(parameters)
        let opened = try NWListener(using: parameters)
        listener = opened
        let expectedSession = sessionBytes
        let openedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    guard !done else { return false }
                    done = true
                    return true
                }
            }
            let gate = Gate()
            opened.stateUpdateHandler = { [weak self, weak opened] state in
                switch state {
                case .ready:
                    let boundPort = opened?.port?.rawValue ?? 0
                    Task { @MainActor in self?.port = boundPort > 0 ? boundPort : nil }
                    if gate.claim() {
                        if boundPort > 0 { continuation.resume(returning: boundPort) }
                        else { continuation.resume(throwing: ControlProtocolError.notReady) }
                    }
                case let .failed(error):
                    if gate.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if gate.claim() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            opened.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    self?.accept(connection, expectedSession: expectedSession)
                }
            }
            opened.start(queue: queue)
        }
        return openedPort
    }

    private func accept(_ connection: NWConnection, expectedSession: Data) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in
                    guard let self, let connection else { return }
                    self.connections.removeValue(forKey: ObjectIdentifier(connection))
                }
            default:
                break
            }
        }
        receiveLoop(on: connection, expectedSession: expectedSession)
        connection.start(queue: queue)
    }

    private func receiveLoop(on connection: NWConnection, expectedSession: Data) {
        connection.receiveMessage { [weak self, weak connection] content, _, _, error in
            guard let connection else { return }
            if let content,
               content.count == Self.packetLength,
               content.prefix(4) == Self.requestMagic,
               content.subdata(in: 4..<20) == expectedSession {
                var reply = Self.responseMagic
                reply.append(expectedSession)
                reply.append(content.subdata(in: 20..<28))
                connection.send(content: reply, completion: .contentProcessed { _ in })
            }
            if error == nil {
                Task { @MainActor [weak self] in
                    guard let self, self.listener != nil else { return }
                    self.receiveLoop(on: connection, expectedSession: expectedSession)
                }
            }
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        port = nil
        for conn in connections.values { conn.cancel() }
        connections.removeAll()
    }
}

public enum NativeRouteProber {
    private static let requestMagic = Data("DFRP".utf8)
    private static let responseMagic = Data("DFRA".utf8)

    @MainActor
    public static func probe(
        sessionID: UUID,
        remoteAddress: String,
        remotePort: UInt16,
        binding: NativeInterfaceBinding?,
        attempts: Int = 2,
        timeoutMilliseconds: Int = 600
    ) async -> UInt64? {
        guard remotePort > 0, let port = NWEndpoint.Port(rawValue: remotePort) else { return nil }
        let parameters = NWParameters.udp
        NativeTLS.enforceIPv4(parameters)
        if let binding {
            do { try binding.apply(to: parameters) } catch { return nil }
        }

        var raw = sessionID.uuid
        let sessionBytes = withUnsafeBytes(of: &raw) { Data($0) }
        let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.route-probe-client.\(UUID().uuidString)")
        let connection = NWConnection(host: NWEndpoint.Host(remoteAddress), port: port, using: parameters)
        defer { connection.cancel() }

        let ready = await waitReady(connection: connection, queue: queue, timeoutMilliseconds: timeoutMilliseconds)
        guard ready else { return nil }

        var bestMillis: UInt64?
        for _ in 0..<max(1, attempts) {
            if Task.isCancelled { break }
            var nonce = UInt64.random(in: 1...UInt64.max).littleEndian
            let nonceBytes = withUnsafeBytes(of: &nonce) { Data($0) }
            var packet = requestMagic
            packet.append(sessionBytes)
            packet.append(nonceBytes)

            let clock = ContinuousClock()
            let started = clock.now
            let matched = await sendAndWaitEcho(
                connection: connection,
                packet: packet,
                expectedSession: sessionBytes,
                expectedNonce: nonceBytes,
                timeoutMilliseconds: timeoutMilliseconds
            )
            if matched {
                let elapsed = started.duration(to: clock.now)
                let msDouble = Double(elapsed.components.seconds) * 1000.0
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
                let ms = max(1, UInt64(msDouble.rounded()))
                bestMillis = bestMillis.map { min($0, ms) } ?? ms
            }
        }
        return bestMillis
    }

    private static func waitReady(connection: NWConnection, queue: DispatchQueue, timeoutMilliseconds: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    guard !done else { return false }
                    done = true
                    return true
                }
            }
            let gate = Gate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume(returning: true) }
                case .failed, .cancelled:
                    if gate.claim() { continuation.resume(returning: false) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMilliseconds)) {
                if gate.claim() {
                    connection.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private static func sendAndWaitEcho(
        connection: NWConnection,
        packet: Data,
        expectedSession: Data,
        expectedNonce: Data,
        timeoutMilliseconds: Int
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    guard !done else { return false }
                    done = true
                    return true
                }
            }
            let gate = Gate()
            connection.receiveMessage { content, _, _, error in
                guard error == nil,
                      let content,
                      content.count == 28,
                      content.prefix(4) == responseMagic,
                      content.subdata(in: 4..<20) == expectedSession,
                      content.subdata(in: 20..<28) == expectedNonce else {
                    if gate.claim() { continuation.resume(returning: false) }
                    return
                }
                if gate.claim() { continuation.resume(returning: true) }
            }
            connection.send(content: packet, completion: .contentProcessed { error in
                if error != nil, gate.claim() {
                    continuation.resume(returning: false)
                }
            })
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(timeoutMilliseconds)) {
                if gate.claim() { continuation.resume(returning: false) }
            }
        }
    }
}
