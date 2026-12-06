import Foundation
import Network

private enum PairingNodeEvent: Sendable {
    case authenticated(UUID, DeviceID, pinned: Bool)
    case message(UUID, PairingMessage, DeviceID)
    case written(UUID, PairingMessage)
    case closed(UUID, String)
    case pinnedListening(UInt16)
    case mainListening(UInt16)
    case verify(String)
    case approve(Data)
    case cancel
    case tick
}

/// Reserve BEFORE the MainActor hop, so a connection flood cannot create an
/// unbounded queue of Tasks outside the bounded protocol event stream.
private final class PairingAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var active = false
    private var attempts = 0
    private var closed = false
    init(limit: Int) { self.limit = limit }
    func reserve() -> Bool {
        lock.withLock {
            guard !closed, !active, attempts < limit else { return false }
            attempts += 1; active = true; return true
        }
    }
    func release() { lock.withLock { active = false } }
    func close() { lock.withLock { closed = true } }
    var exhausted: Bool { lock.withLock { !closed && !active && attempts >= limit } }
}

/// One locally opened pairing attempt. All network callbacks AND local UI
/// actions enter the same bounded FIFO before reaching the state/trust actor.
/// This node does not activate business: callers still need a NEW trusted main
/// connection and mutual Ready, including after local trust was committed.
@MainActor
public final class NativePairingNode {
    public var onSnapshot: @MainActor (PairingSnapshot) -> Void = { _ in }
    public var onLocalTrustCommitted: @MainActor (TrustedPeer) -> Void = { _ in }
    public var onMainEndpoint: @MainActor (NWEndpoint.Host, UInt16) -> Void = { _, _ in }
    public var onChannelClosed: @MainActor (String) -> Void = { _ in }
    public private(set) var snapshot: PairingSnapshot
    public private(set) var isStopped = false
    public private(set) var stopReason: String?
    public private(set) var initialAuthentications = 0
    public private(set) var pinnedAuthentications = 0
    public private(set) var completeWriteReceipts = 0
    public private(set) var receivedMessages = 0
    public private(set) var peakReassemblyBytes = 0
    public private(set) var initialPort: UInt16?
    private let identity: NativeIdentity
    private let role: PairingRole
    private let localName: String
    private let session: PairingSession
    private let bindHost: NWEndpoint.Host?
    private let interfaceBinding: NativeInterfaceBinding?
    private let events: AsyncStream<PairingNodeEvent>
    private let continuation: AsyncStream<PairingNodeEvent>.Continuation
    private var processor: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var initialListener: NWListener?
    private var pinnedListener: NWListener?
    private var channels: [UUID: NativePairingChannel] = [:]
    private var initialChannel: UUID?
    private var pinnedChannel: UUID?
    private var remoteHost: NWEndpoint.Host?
    private var listening: CheckedContinuation<UInt16, any Error>?
    private var tickQueued = false
    private var initialAttempts = 0
    private var started = false
    private var cleanup: Task<Void, Never>?
    private let initialAdmission = PairingAdmissionGate(limit: 3)
    private let pinnedAdmission = PairingAdmissionGate(limit: 6)

    private init(identity: NativeIdentity, role: PairingRole, session: PairingSession, snapshot: PairingSnapshot, bindHost: NWEndpoint.Host?, localName: String, interfaceBinding: NativeInterfaceBinding?) {
        self.identity = identity; self.role = role; self.session = session; self.snapshot = snapshot; self.bindHost = bindHost; self.localName = localName
        self.interfaceBinding = interfaceBinding
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(64))
        processor = Task { [weak self, events] in
            for await event in events {
                guard let self, !self.isStopped, !Task.isCancelled else { return }
                let update: PairingUpdate
                switch event {
                case let .authenticated(id, peer, pinned):
                    update = pinned ? await self.session.authenticatedPinned(peer: peer, connection: id) : await self.session.authenticatedInitial(peer: peer, connection: id)
                case let .message(id, message, peer): update = await self.session.receive(message, peer: peer, connection: id)
                case let .written(id, message): update = await self.session.didWrite(message, connection: id)
                case let .closed(id, reason):
                    self.channels.removeValue(forKey: id)
                    if self.initialChannel == id { self.initialChannel = nil }
                    if self.pinnedChannel == id { self.pinnedChannel = nil }
                    update = await self.session.connectionClosed(id, reason: reason)
                    if self.role == .initiator, self.initialAuthentications == 0 { self.stop(reason: reason); return }
                case let .mainListening(port): update = await self.session.mainListenerReady(port: port)
                case let .pinnedListening(port): update = await self.session.pinnedListenerReady(port: port)
                case let .verify(fingerprint): update = await self.session.verifyLocally(fullFingerprint: fingerprint)
                case let .approve(context): update = await self.session.approveLocally(contextID: context)
                case .cancel: update = await self.session.cancelLocally()
                case .tick: self.tickQueued = false; update = await self.session.tick()
                }
                guard !self.isStopped, !Task.isCancelled else { return }
                self.apply(update)
            }
        }
    }
    public static func open(identity: NativeIdentity, role: PairingRole, directory: URL, bindHost: NWEndpoint.Host? = nil,
                            duration: UInt64 = PairingCoordinator.windowMilliseconds, approval: PairingApproval = .receiverConfirmation,
                            localName: String = "Mac", interfaceBinding: NativeInterfaceBinding? = nil) async throws -> NativePairingNode {
        try interfaceBinding?.validate()
        if let bindHost, NativeConnectionRoute.isIPv6Host(bindHost) { throw PairingError.invalidState }
        let session = try await PairingSession.open(local: identity.deviceID, role: role, directory: directory, duration: duration, approval: approval, localName: localName)
        return NativePairingNode(identity: identity, role: role, session: session, snapshot: await session.snapshot(), bindHost: bindHost, localName: localName, interfaceBinding: interfaceBinding)
    }

    public func startAccepting() async throws -> UInt16 {
        guard role == .acceptor, !started, !isStopped else { throw PairingError.invalidState }
        guard NativePairingClock.milliseconds < snapshot.deadlineMilliseconds else { throw PairingError.expired }
        started = true
        startTimer()
        return try await withCheckedThrowingContinuation { waiter in
            listening = waiter
            do {
                let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .pairing, identity: identity,
                                                          peer: .pairingWindow(deadline: continuousDeadline()))
                try interfaceBinding?.apply(to: parameters)
                if let bindHost { parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: .any) }
                let listener = try NWListener(using: parameters)
                if bindHost == nil { listener.service = NativeDiscovery.service(identity: identity.deviceID, name: localName, purpose: .pairing) }
                initialListener = listener
                let admission = initialAdmission
                listener.newConnectionHandler = { [weak self, admission] connection in
                    guard admission.reserve() else { connection.cancel(); return }
                    Task { @MainActor in
                        guard let self else { admission.release(); connection.cancel(); return }
                        self.acceptInitial(connection)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    let boundPort = listener?.port?.rawValue
                    Task { @MainActor in
                        guard let self, !self.isStopped else { return }
                        if case .ready = state, let boundPort {
                            self.initialPort = boundPort
                            let waiter = self.listening; self.listening = nil; waiter?.resume(returning: boundPort)
                        } else if case let .failed(error) = state { self.stop(reason: "listen:\(error)") }
                    }
                }
                listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.pair-listener"))
            } catch { stop(reason: "listen:\(error)") }
        }
    }
    public func connect(host: NWEndpoint.Host, port: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: port), port.rawValue > 0 else { throw PairingError.invalidState }
        try connect(endpoint: .hostPort(host: host, port: port))
    }
    public func connect(endpoint: NWEndpoint) throws {
        guard role == .initiator, !started, !isStopped else { throw PairingError.invalidState }
        guard NativePairingClock.milliseconds < snapshot.deadlineMilliseconds else { throw PairingError.expired }
        if case let .hostPort(host, _) = endpoint, NativeConnectionRoute.isIPv6Host(host) {
            throw PairingError.invalidState
        }
        started = true
        if case let .hostPort(host, _) = endpoint { remoteHost = host }
        startTimer()
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .pairing, identity: identity,
                                                  peer: .pairingWindow(deadline: continuousDeadline()))
        try interfaceBinding?.apply(to: parameters)
        attach(NWConnection(to: endpoint, using: parameters), pinned: nil, role: .client)
    }
    /// LOCAL UI/OOB action. There is no corresponding wire command.
    public func verifyLocally(fullFingerprint: String) {
        guard fullFingerprint.utf8.count <= 256 else { submit(.verify("")); return }
        submit(.verify(fullFingerprint))
    }
    public func announceMainListener(port: UInt16) { submit(.mainListening(port)) }
    public func approveLocally(contextID: Data) { submit(.approve(contextID)) }
    public func cancelLocally() { submit(.cancel) }
    public func trustedPeers() async -> [TrustedPeer] { await session.trustedPeers() }
    public func admitNetworkMembers(_ records: [TrustedPeer]) async throws -> (all: [TrustedPeer], added: [TrustedPeer]) {
        try await session.admitNetworkMembers(records)
    }

    /// Resource stop is not unpair. The actor's final authoritative snapshot is
    /// published after any in-progress durable commit, avoiding a false UI claim
    /// that a just-saved trust record was cancelled/removed.
    public func stop(reason: String = "local-stop") {
        guard !isStopped else { return }
        isStopped = true; stopReason = reason
        timer?.cancel(); timer = nil
        processor?.cancel(); processor = nil
        continuation.finish()
        initialAdmission.close(); pinnedAdmission.close()
        initialListener?.cancel(); initialListener = nil
        pinnedListener?.cancel(); pinnedListener = nil
        let active = Array(channels.values); channels.removeAll()
        for channel in active { channel.close(reason: reason) }
        let waiter = listening; listening = nil
        waiter?.resume(throwing: PairingWireError.closed)
        cleanup = Task { [weak self, session] in
            let final = await session.close()
            guard let self else { return }
            self.publish(final.snapshot)
        }
    }
    public func close() async { stop(); await cleanup?.value }
    private func continuousDeadline() -> ContinuousClock.Instant {
        let now = NativePairingClock.milliseconds
        let remaining = snapshot.deadlineMilliseconds > now ? snapshot.deadlineMilliseconds - now : 0
        return ContinuousClock.now.advanced(by: .milliseconds(Int64(remaining)))
    }
    private func startTimer() {
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.isStopped else { return }
                // Network resources expire even after local commit. Persistent
                // trust survives; an expired pending pin never grants business.
                if NativePairingClock.milliseconds >= self.snapshot.deadlineMilliseconds { self.stop(reason: "expired"); return }
                if self.initialAdmission.exhausted || self.pinnedAdmission.exhausted { self.stop(reason: "pairing-admission-limit"); return }
                if !self.tickQueued { self.tickQueued = true; self.submit(.tick) }
            }
        }
    }
    private func submit(_ event: PairingNodeEvent) {
        guard !isStopped else { return }
        switch continuation.yield(event) {
        case .enqueued: break
        case .dropped: stop(reason: "pairing-event-queue-full")
        case .terminated: stop(reason: "pairing-event-queue-closed")
        @unknown default: stop(reason: "pairing-event-queue-state")
        }
    }
    private func acceptInitial(_ connection: NWConnection) {
        guard !isStopped, initialChannel == nil, initialAuthentications == 0, initialAttempts < 3 else { initialAdmission.release(); connection.cancel(); return }
        initialAttempts += 1
        attach(connection, pinned: nil, role: .server)
    }
    private func attach(_ connection: NWConnection, pinned: DeviceID?, role: TCPMuxRole) {
        guard !isStopped else { connection.cancel(); return }
        let channel = NativePairingChannel(connection: connection, role: role, expectedPin: pinned, deadlineMilliseconds: snapshot.deadlineMilliseconds)
        channels[channel.id] = channel
        if pinned == nil { initialChannel = channel.id } else { pinnedChannel = channel.id }
        let id = channel.id
        channel.onAuthenticated = { [weak self] peer in
            guard let self else { return }
            if pinned == nil {
                if self.role == .initiator, case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint ?? connection.endpoint,
                   !NativeConnectionRoute.isIPv6Host(host) {
                    if case let .ipv4(address) = host, let unscoped = IPv4Address(address.rawValue) {
                        self.remoteHost = .ipv4(unscoped)
                    } else {
                        self.remoteHost = host
                    }
                }
                self.initialAuthentications += 1
                self.initialAdmission.close()
                self.initialListener?.cancel(); self.initialListener = nil
            } else { self.pinnedAuthentications += 1 }
            self.submit(.authenticated(id, peer, pinned: pinned != nil))
        }
        channel.onMessage = { [weak self] message, peer in self?.receivedMessages += 1; self?.submit(.message(id, message, peer)) }
        channel.onMessageWritten = { [weak self] message in
            if case .complete = message { self?.completeWriteReceipts += 1 }
            self?.submit(.written(id, message))
        }
        channel.onClosed = { [weak self, weak channel] reason in
            guard let self else { return }
            if pinned == nil { self.initialAdmission.release() } else { self.pinnedAdmission.release() }
            self.peakReassemblyBytes = max(self.peakReassemblyBytes, channel?.peakReassemblyBytes ?? 0)
            self.onChannelClosed(reason)
            self.submit(.closed(id, reason))
        }
        channel.start()
    }
    private func apply(_ update: PairingUpdate) {
        publish(update.snapshot)
        guard NativePairingClock.milliseconds < snapshot.deadlineMilliseconds else { stop(reason: "expired"); return }
        do {
            for effect in update.effects {
                if isStopped { return }
                switch effect {
                case let .send(connection, message):
                    guard let channel = channels[connection] else { throw PairingError.wrongConnection }
                    try channel.send(message)
                case let .startPinnedListener(peer, _): try startPinnedListener(peer)
                case let .connectPinned(peer, _, port):
                    guard let remoteHost, let endpointPort = NWEndpoint.Port(rawValue: port) else { throw PairingError.invalidState }
                    let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .pairing, identity: identity, peer: .pinned(peer))
                    try interfaceBinding?.apply(to: parameters)
                    attach(NWConnection(host: remoteHost, port: endpointPort, using: parameters), pinned: peer, role: .client)
                case let .connectMain(_, port):
                    guard let remoteHost else { throw PairingError.invalidState }
                    onMainEndpoint(remoteHost, port)
                case let .completed(record):
                    // Do not cancel the peer's still-processing Complete write.
                    // Keep pairing resources until the owner establishes mutual
                    // main Ready (or the original deadline/resource stop).
                    onLocalTrustCommitted(record)
                case let .stop(reason): stop(reason: reason)
                }
            }
        } catch { stop(reason: "pairing-effect:\(error)") }
    }
    private func startPinnedListener(_ peer: DeviceID) throws {
        guard pinnedListener == nil else { throw PairingError.invalidState }
        guard NativePairingClock.milliseconds < snapshot.deadlineMilliseconds else { throw PairingError.expired }
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .pairing, identity: identity, peer: .pinned(peer))
        try interfaceBinding?.apply(to: parameters)
        if let bindHost { parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: .any) }
        let listener = try NWListener(using: parameters)
        pinnedListener = listener
        let admission = pinnedAdmission
        listener.newConnectionHandler = { [weak self, admission] connection in
            guard admission.reserve() else { connection.cancel(); return }
            Task { @MainActor in
                guard let self, !self.isStopped, self.pinnedChannel == nil else { admission.release(); connection.cancel(); return }
                self.attach(connection, pinned: peer, role: .server)
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            let boundPort = listener?.port?.rawValue
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                if case .ready = state, let boundPort { self.submit(.pinnedListening(boundPort)) }
                else if case let .failed(error) = state { self.stop(reason: "pinned-listen:\(error)") }
            }
        }
        listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.pinned-pair-listener"))
    }
    private func publish(_ value: PairingSnapshot) {
        if value != snapshot { snapshot = value; onSnapshot(value) }
    }
}
