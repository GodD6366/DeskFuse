import Foundation
@preconcurrency import Network

public enum BulkConnectionPhase: String, Sendable { case prepared, waiting, connecting, binding, active, closed }
private final class BulkAdmission: Sendable {
    private let used = Mutex(false)
    func reserve() -> Bool { used.withLock { if $0 { return false }; $0 = true; return true } }
}

/// One on-demand independent TCP/QUIC Bulk connection, pinned to the same peer and confirmed through
/// the CURRENT main. Authentication alone does not authorize any Blob/file.
/// Payload delivery stays disabled until both paths confirm the same ticket.
@MainActor
public final class NativeBulkNode {
    public var onActive: @MainActor () throws -> Void = {}
    public var onPayload: @MainActor (Data) throws -> Void = { _ in throw BulkProtocolError.unexpected }
    public var onClosed: @MainActor (String) -> Void = { _ in }
    public private(set) var phase: BulkConnectionPhase = .prepared
    public private(set) var reason: String?
    public private(set) var listeningPort: UInt16?
    public private(set) var authenticatedPeer: DeviceID?
    public private(set) var peakQueuedBytes = 0
    public var isActive: Bool { phase == .active && main.isActive }
    public var isStopped: Bool { phase == .closed }
    public let ticket: UUID
    public let binding: ControlBinding
    private let main: NativeMainNode
    private let accepting: Bool
    private let admission = BulkAdmission()
    private var listener: NWListener?
    private var socket: NWConnection?
    private var quicListener: nw_listener_t?
    private var quicGroup: nw_connection_group_t?
    private var quicSocket: nw_connection_t?
    private var quicPendingStreams: [UUID: nw_connection_t] = [:]
    private var quicIgnoredFlows: [nw_connection_t] = []
    private let quicStreamContext = nw_content_context_create("deskfuse-bulk-stream")
    private let ioQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.bulk")
    private var decoder: ControlMessageDecoder
    private var timer: Task<Void, Never>?
    private var confirming: Task<Void, Never>?
    private var pending: [(Data, Bool, CheckedContinuation<Void, any Error>?)] = []
    private var pendingBytes = 0
    private var writing = false
    private var budget = BulkSendBudget()
    private var pacing: Task<Void, Never>?
    private var writeCompletion: CheckedContinuation<Void, any Error>?
    /// 一个 1 MiB 文件分块按 256 KiB 读要回主线程四跳；一次读够，减少逐块往返。
    private static let readBytes = 4 * 1024 * 1024
    private var closeToken: UUID?
    private var waiting: CheckedContinuation<UInt16, any Error>?
    private var started = false
    private var helloSeen = false
    private var mainConfirmed = false
    private var readySent = false
    private var began: UInt64 = 0
    private var lastActivity: UInt64 = 0
    private var receivePeriod: UInt64 = 0
    private var receivedCount = 0

    public init(main: NativeMainNode, accepting: Bool, ticket: UUID? = nil) throws {
        guard main.isActive, let binding = main.snapshot.binding else { throw BulkProtocolError.notReady }
        _ = try main.bulkParameters() // Capability must be negotiated before any listener/socket.
        self.main = main; self.binding = binding; self.accepting = accepting
        self.ticket = try ticket ?? ControlBinding.fresh().sessionID
        decoder = try ControlMessageDecoder(maximum: BulkMessage.maximumBodyBytes)
        closeToken = try main.observeClose { [weak self] reason in self?.close(reason: "main:\(reason)") }
    }
    public func startAccepting(bindHost: NWEndpoint.Host? = nil) async throws -> UInt16 {
        guard accepting, !started, !isStopped else { throw BulkProtocolError.unexpected }
        if let bindHost, NativeConnectionRoute.isIPv6Host(bindHost) { throw BulkProtocolError.unexpected }
        started = true; phase = .waiting; startTimer()
        if main.bulkTransport == .quic {
            return try await startAcceptingQUIC(bindHost: bindHost)
        }
        return try await withCheckedThrowingContinuation { waiter in
            waiting = waiter
            do {
                let parameters = try main.bulkParameters()
                if let bindHost { parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: .any) }
                let listener = try NWListener(using: parameters); self.listener = listener
                let admission = admission
                listener.newConnectionHandler = { [weak self, admission] socket in
                    guard admission.reserve() else { socket.cancel(); return }
                    Task { @MainActor in
                        guard let self, !self.isStopped, self.socket == nil else { socket.cancel(); return }
                        self.listener?.cancel(); self.listener = nil; self.attach(socket)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    let port = listener?.port?.rawValue
                    Task { @MainActor in
                        guard let self, !self.isStopped else { return }
                        if case .ready = state, let port {
                            self.listeningPort = port
                            let waiter = self.waiting; self.waiting = nil; waiter?.resume(returning: port)
                        } else if case let .failed(error) = state { self.close(reason: "listen:\(error)") }
                    }
                }
                listener.start(queue: ioQueue)
            } catch { close(reason: "listen:\(error)") }
        }
    }
    private func startAcceptingQUIC(bindHost: NWEndpoint.Host?) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { waiter in
            waiting = waiter
            do {
                let parameters = try main.bulkQUICParameters()
                if let bindHost {
                    nw_parameters_set_local_endpoint(parameters, nw_endpoint_create_host(NativeConnectionRoute.nwEndpointHostString(bindHost), "0"))
                }
                guard let listener = nw_listener_create(parameters) else { throw IdentityError.invalidSessionParameters }
                quicListener = listener
                nw_listener_set_queue(listener, ioQueue)
                let admission = admission
                nw_listener_set_new_connection_group_handler(listener) { @Sendable [weak self, admission] group in
                    guard admission.reserve() else { nw_connection_group_cancel(group); return }
                    Task { @MainActor in
                        guard let self, !self.isStopped, self.quicGroup == nil else {
                            nw_connection_group_cancel(group); return
                        }
                        self.attachQUICGroup(group, extractStream: false)
                    }
                }
                nw_listener_set_state_changed_handler(listener) { @Sendable [weak self] state, error in
                    let failure = error.map { String(describing: $0) }
                    Task { @MainActor in
                        guard let self, !self.isStopped else { return }
                        if state == nw_listener_state_ready, let listener = self.quicListener {
                            let port = nw_listener_get_port(listener)
                            guard port > 0 else { self.close(reason: "quic-listen-no-port"); return }
                            self.listeningPort = port
                            let waiter = self.waiting; self.waiting = nil; waiter?.resume(returning: port)
                        } else if state == nw_listener_state_failed {
                            self.close(reason: "quic-listen:\(failure ?? "unknown")")
                        }
                    }
                }
                nw_listener_start(listener)
            } catch { close(reason: "quic-listen:\(error)") }
        }
    }
    public func connect(host: NWEndpoint.Host, port: UInt16) throws {
        guard !accepting, !started, !isStopped, port > 0, let port = NWEndpoint.Port(rawValue: port),
              !NativeConnectionRoute.isIPv6Host(host) else { throw BulkProtocolError.unexpected }
        started = true; phase = .connecting; startTimer()
        if main.bulkTransport == .quic {
            let parameters = try main.bulkQUICParameters()
            let hostText = NativeConnectionRoute.nwEndpointHostString(host)
            let remote = nw_endpoint_create_host(hostText, String(port.rawValue))
            let group = nw_connection_group_create(nw_group_descriptor_create_multiplex(remote), parameters)
            attachQUICGroup(group, extractStream: true)
        } else {
            attach(NWConnection(host: host, port: port, using: try main.bulkParameters()))
        }
    }
    /// Route only a confirmed record received from this main's onBulk callback.
    /// A TLS hello on the Bulk socket can never call this on its own.
    public func confirmFromMain(_ message: BulkControlMessage) throws {
        guard !isStopped, !accepting, phase == .binding, authenticatedPeer != nil, main.isActive, main.snapshot.binding == binding, !mainConfirmed,
              case let .confirmed(ticket) = message, ticket == self.ticket else { throw BulkProtocolError.bindingMismatch }
        mainConfirmed = true
        if authenticatedPeer != nil { try sendReady() }
    }
    /// One outstanding application send per sequential caller; bounded queue
    /// handles other producers. Return means socket contentProcessed, not peer
    /// durable receipt, integrity success or Blob authorization.
    public func send(_ bytes: Data) async throws {
        guard isActive else { throw BulkProtocolError.notReady }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { completion in
            do { try enqueue(.payload(bytes), completion: completion) }
            catch { completion.resume(throwing: error) }
        }
    }
    public func close(reason: String = "local-close") {
        guard !isStopped else { return }
        phase = .closed; self.reason = String(reason.prefix(1_024))
        timer?.cancel(); timer = nil; confirming?.cancel(); confirming = nil
        pacing?.cancel(); pacing = nil
        listener?.cancel(); listener = nil; listeningPort = nil
        socket?.stateUpdateHandler = nil; socket?.cancel(); socket = nil
        for stream in quicPendingStreams.values { nw_connection_cancel(stream) }
        quicPendingStreams.removeAll()
        for flow in quicIgnoredFlows { nw_connection_cancel(flow) }
        quicIgnoredFlows.removeAll()
        if let quicSocket { nw_connection_cancel(quicSocket); self.quicSocket = nil }
        if let quicGroup { nw_connection_group_cancel(quicGroup); self.quicGroup = nil }
        if let quicListener { nw_listener_cancel(quicListener); self.quicListener = nil }
        decoder.close()
        let waiter = waiting; waiting = nil; waiter?.resume(throwing: BulkProtocolError.closed)
        let completion = writeCompletion; writeCompletion = nil; completion?.resume(throwing: BulkProtocolError.closed)
        for (_, _, completion) in pending { completion?.resume(throwing: BulkProtocolError.closed) }
        pending.removeAll(); pendingBytes = 0; writing = false
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
        onClosed(reason)
    }
    private static var now: UInt64 { NativePairingClock.milliseconds }
    private func startTimer() {
        began = Self.now; lastActivity = began
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.isStopped else { return }
                do {
                    guard self.main.isActive, self.main.snapshot.binding == self.binding else { throw BulkProtocolError.bindingMismatch }
                    try self.decoder.tick(now: Self.now)
                    if self.phase != .active && Self.now - self.began >= 5_000 { throw BulkProtocolError.timeout }
                    if self.phase == .active && Self.now - self.lastActivity >= 30_000 { self.close(reason: "idle"); return }
                } catch { self.close(reason: String(describing: error)); return }
            }
        }
    }
    private func attachQUICGroup(_ group: nw_connection_group_t, extractStream: Bool) {
        quicGroup = group
        nw_connection_group_set_queue(group, ioQueue)
        nw_connection_group_set_new_connection_handler(group) { @Sendable [weak self] connection in
            Task { @MainActor in
                guard let self, !self.isStopped else { nw_connection_cancel(connection); return }
                guard !extractStream, self.quicPendingStreams.count < 4 else {
                    nw_connection_cancel(connection); return
                }
                self.inspectIncomingQUICStream(connection)
            }
        }
        nw_connection_group_set_state_changed_handler(group) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                if state == nw_connection_group_state_ready, extractStream, self.quicSocket == nil {
                    let options = nw_quic_create_options()
                    nw_quic_set_stream_is_unidirectional(options, false)
                    guard let stream = nw_connection_group_extract_connection(group, nil, options) else {
                        self.close(reason: "quic-extract-failed"); return
                    }
                    self.attachQUICStream(stream)
                } else if state == nw_connection_group_state_failed {
                    self.close(reason: "quic-group:\(failure ?? "unknown")")
                } else if state == nw_connection_group_state_cancelled {
                    self.close(reason: "cancelled")
                }
            }
        }
        nw_connection_group_start(group)
    }
    /// Incoming QUIC connection groups may deliver an implicit datagram flow
    /// alongside the peer's bidirectional Bulk stream. Inspect `nw_quic_get_stream_type`
    /// once ready so only the authenticated bidirectional stream binds to Bulk.
    private func inspectIncomingQUICStream(_ connection: nw_connection_t) {
        let key = UUID()
        quicPendingStreams[key] = connection
        nw_connection_set_queue(connection, ioQueue)
        nw_connection_set_state_changed_handler(connection) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped else { nw_connection_cancel(connection); return }
                if let active = self.quicSocket, active === connection {
                    if state == nw_connection_state_failed {
                        self.close(reason: "quic-stream:\(failure ?? "unknown")")
                    } else if state == nw_connection_state_cancelled {
                        self.close(reason: "cancelled")
                    }
                    return
                }
                guard self.quicPendingStreams[key] != nil else { return }
                if state == nw_connection_state_ready {
                    self.quicPendingStreams.removeValue(forKey: key)
                    guard let metadata = nw_connection_copy_protocol_metadata(connection, nw_protocol_copy_quic_definition()) else {
                        nw_connection_cancel(connection); return
                    }
                    let kind = nw_quic_get_stream_type(metadata)
                    if kind == UInt8(nw_quic_stream_type_datagram.rawValue) {
                        if self.quicIgnoredFlows.count < 2 {
                            self.quicIgnoredFlows.append(connection)
                        } else {
                            nw_connection_cancel(connection)
                        }
                        return
                    }
                    guard kind == UInt8(nw_quic_stream_type_bidirectional.rawValue), self.quicSocket == nil else {
                        nw_connection_cancel(connection); return
                    }
                    do {
                        self.authenticatedPeer = try NativeTLS.authenticatedQUICPeer(connection, expected: self.main.snapshot.peer, purpose: .bulk)
                        guard self.main.isActive, self.main.snapshot.binding == self.binding else { throw BulkProtocolError.bindingMismatch }
                        self.quicSocket = connection
                        self.phase = .binding
                        self.readQUIC(connection)
                    } catch {
                        self.close(reason: "quic-auth:\(error)")
                    }
                } else if state == nw_connection_state_failed || state == nw_connection_state_cancelled {
                    self.quicPendingStreams.removeValue(forKey: key)
                    nw_connection_cancel(connection)
                }
            }
        }
        nw_connection_start(connection)
    }
    private func attachQUICStream(_ connection: nw_connection_t) {
        quicSocket = connection; phase = .binding
        nw_connection_set_queue(connection, ioQueue)
        nw_connection_set_state_changed_handler(connection) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, self.quicSocket === connection else { return }
                do {
                    if state == nw_connection_state_ready {
                        self.authenticatedPeer = try NativeTLS.authenticatedQUICPeer(connection, expected: self.main.snapshot.peer, purpose: .bulk)
                        guard self.main.isActive, self.main.snapshot.binding == self.binding else { throw BulkProtocolError.bindingMismatch }
                        if !self.accepting { try self.enqueue(.hello(self.binding, ticket: self.ticket)); if self.mainConfirmed { try self.sendReady() } }
                        self.readQUIC(connection)
                    } else if state == nw_connection_state_failed {
                        self.close(reason: "quic-stream:\(failure ?? "unknown")")
                    } else if state == nw_connection_state_cancelled {
                        self.close(reason: "cancelled")
                    }
                } catch { self.close(reason: "quic-auth:\(error)") }
            }
        }
        nw_connection_start(connection)
    }
    private func feedDecodedBytes(_ bytes: Data) throws {
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = min(bytes.endIndex, offset + 64 * 1024)
            let slice = bytes[offset..<end]
            let bodies = try decoder.append(slice, now: Self.now)
            for body in bodies {
                guard !isStopped else { return }
                try receive(BulkMessage.decode(body))
            }
            offset = end
        }
    }

    private func readQUIC(_ connection: nw_connection_t) {
        guard !isStopped else { return }
        nw_connection_receive(connection, 1, UInt32(Self.readBytes)) { @Sendable [weak self] data, context, complete, error in
            let bytes = data.map { Data($0 as DispatchData) }
            let failure = error.map { String(describing: $0) }
            let final = context.map { nw_content_context_get_is_final($0) } ?? false
            Task { @MainActor in
                guard let self, !self.isStopped, self.quicSocket === connection else { return }
                do {
                    if let failure { self.close(reason: "quic-read:\(failure)"); return }
                    if let bytes, !bytes.isEmpty {
                        try self.feedDecodedBytes(bytes)
                    }
                    if complete && final { throw BulkProtocolError.closed }
                    self.readQUIC(connection)
                } catch { self.close(reason: "quic-read:\(error)") }
            }
        }
    }
    private func attach(_ socket: NWConnection) {
        self.socket = socket; phase = .binding
        socket.stateUpdateHandler = { [weak self, weak socket] state in
            Task { @MainActor in
                guard let self, !self.isStopped, self.socket === socket, let socket else { return }
                do {
                    switch state {
                    case .ready:
                        self.authenticatedPeer = try NativeTLS.authenticatedPeer(socket, transport: self.main.bulkTransport, expected: self.main.snapshot.peer, purpose: .bulk)
                        guard self.main.isActive, self.main.snapshot.binding == self.binding else { throw BulkProtocolError.bindingMismatch }
                        if !self.accepting { try self.enqueue(.hello(self.binding, ticket: self.ticket)); if self.mainConfirmed { try self.sendReady() } }
                        self.read(socket)
                    case let .failed(error): throw error
                    case .cancelled: self.close(reason: "cancelled")
                    default: break
                    }
                } catch { self.close(reason: String(describing: error)) }
            }
        }
        socket.start(queue: ioQueue)
    }
    private func read(_ socket: NWConnection) {
        guard !isStopped else { return }
        socket.receive(minimumIncompleteLength: 1, maximumLength: Self.readBytes) { [weak self, weak socket] data, context, complete, error in
            Task { @MainActor in
                guard let self, !self.isStopped, let socket, self.socket === socket else { return }
                do {
                    if let error { throw error }
                    if let data {
                        try self.feedDecodedBytes(data)
                    }
                    if complete, context?.isFinal == true { throw BulkProtocolError.closed }
                    self.read(socket)
                } catch { self.close(reason: String(describing: error)) }
            }
        }
    }
    private func receive(_ message: BulkMessage) throws {
        guard main.isActive, main.snapshot.binding == binding else { throw BulkProtocolError.bindingMismatch }
        if Self.now - receivePeriod >= 1_000 { receivePeriod = Self.now; receivedCount = 0 }
        receivedCount += 1
        guard receivedCount <= 65_536 else { throw BulkProtocolError.tooLarge }
        switch message {
        case let .hello(binding, ticket):
            guard accepting, !helloSeen, phase == .binding, binding == self.binding, ticket == self.ticket else { throw BulkProtocolError.bindingMismatch }
            helloSeen = true
            confirming = Task { [weak self] in
                guard let self, !self.isStopped else { return }
                do {
                    try await self.main.sendBulk(.confirmed(ticket: self.ticket)) {
                        guard !self.isStopped, self.phase == .binding else { return false }
                        self.mainConfirmed = true; return true
                    }
                }
                catch { self.close(reason: String(describing: error)) }
            }
        case let .ready(binding, ticket):
            guard phase == .binding, binding == self.binding, ticket == self.ticket, mainConfirmed else { throw BulkProtocolError.bindingMismatch }
            if accepting { guard helloSeen, !readySent else { throw BulkProtocolError.unexpected }; try sendReady() }
            else { guard readySent else { throw BulkProtocolError.unexpected } }
            phase = .active; lastActivity = Self.now; try onActive()
        case let .payload(bytes):
            guard isActive else { throw BulkProtocolError.notReady }
            lastActivity = Self.now; try onPayload(bytes)
        }
    }
    private func sendReady() throws {
        guard !readySent, phase == .binding, mainConfirmed else { throw BulkProtocolError.unexpected }
        try enqueue(.ready(binding, ticket: ticket)); readySent = true
    }
    private func enqueue(_ message: BulkMessage, completion: CheckedContinuation<Void, any Error>? = nil) throws {
        guard !isStopped, socket != nil || quicSocket != nil else { throw BulkProtocolError.closed }
        let bytes = try message.framed()
        guard pending.count < 64, pendingBytes + bytes.count <= 2 * 1024 * 1024 else { throw BulkProtocolError.backpressure }
        let payload: Bool
        if case .payload = message { payload = true } else { payload = false }
        pending.append((bytes, payload, completion)); pendingBytes += bytes.count; peakQueuedBytes = max(peakQueuedBytes, pendingBytes)
        pump()
    }
    private func pump() {
        guard !isStopped, !writing, pacing == nil, let first = pending.first else { return }
        guard socket != nil || quicSocket != nil else { return }
        if first.1 {
            do {
                let delay = try budget.admit(bytes: first.0.count, now: Self.now, rate: main.bulkBytesPerSecond)
                if delay > 0 {
                    pacing = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                        guard let self, !self.isStopped else { return }
                        self.pacing = nil
                        guard self.main.isActive, self.main.snapshot.binding == self.binding else { self.close(reason: "pacing-main-closed"); return }
                        self.pump()
                    }
                    return
                }
            } catch { close(reason: "pacing:\(error)"); return }
        }
        let (bytes, _, completion) = pending.removeFirst(); pendingBytes -= bytes.count
        writing = true; writeCompletion = completion
        if let socket {
            socket.send(content: bytes, contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self, !self.isStopped else { return }
                    self.writing = false
                    let completion = self.writeCompletion; self.writeCompletion = nil
                    if let error { completion?.resume(throwing: error); self.close(reason: String(describing: error)) }
                    else { self.lastActivity = Self.now; completion?.resume(); self.pump() }
                }
            })
        } else if let quicSocket {
            let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
            nw_connection_send(quicSocket, data as dispatch_data_t, quicStreamContext, false) { @Sendable [weak self] error in
                let failure = error.map { String(describing: $0) }
                Task { @MainActor in
                    guard let self, !self.isStopped else { return }
                    self.writing = false
                    let completion = self.writeCompletion; self.writeCompletion = nil
                    if let failure {
                        completion?.resume(throwing: BulkProtocolError.closed)
                        self.close(reason: "quic-send:\(failure)")
                    } else {
                        self.lastActivity = Self.now; completion?.resume(); self.pump()
                    }
                }
            }
        }
    }
}
