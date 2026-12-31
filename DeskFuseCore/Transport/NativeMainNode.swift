import Foundation
@preconcurrency import Network

public enum MainConnectionPhase: String, Sendable { case prepared, waiting, connecting, checkingTrust, active, closed }
public enum MainTransportMode: String, Codable, Sendable { case automatic, tcp, quic }
public struct MainConnectionSnapshot: Equatable, Sendable {
    public let transport: NativeTransport
    public let phase: MainConnectionPhase
    public let peer: DeviceID
    public let listeningPort: UInt16?
    public let binding: ControlBinding?
    public let reason: String?
}

private struct QUICListenFallbackError: Error, CustomStringConvertible {
    let description: String
}

private final class MainAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var stopped = false
    private var period: UInt64 = 0
    private var count = 0
    private var replacementReserved = false
    func reserve(allowPendingReplacement: Bool = false) -> Bool {
        lock.withLock {
            let now = NativePairingClock.milliseconds
            if now - period >= 60_000 { period = now; count = 0 }
            guard !stopped, (!active || allowPendingReplacement && !replacementReserved), count < 16 else { return false }
            if active { replacementReserved = true }
            count += 1; active = true; return true
        }
    }
    func close() { lock.withLock { stopped = true } }
    func release() { lock.withLock { active = false; replacementReserved = false } }
}

/// One locally selected trusted peer and one main connection. It never treats
/// pairing completion, TLS.ready or one Ready as business readiness. The UI
/// owns this object independently of its window and must stop it before unpair.
@MainActor
public final class NativeMainNode {
    private static var serviceName: String {
        #if os(iOS)
        "DeskFuse iOS"
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    public var onSnapshot: @MainActor (MainConnectionSnapshot) -> Void = { _ in }
    public var onDeliveryProbe: @MainActor (Data) throws -> Void = { _ in }
    public var onClipboard: @MainActor (ClipboardWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onTransfer: @MainActor (TransferControlMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onBulk: @MainActor (BulkControlMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onInputLease: @MainActor (InputLeaseWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onMouseProfile: @MainActor (MouseProfileWireMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onWorkflow: @MainActor (WorkflowSyncMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    /// Advisory business traffic: dropping an early message cannot damage the
    /// authenticated session, and the requester then reports a timeout.
    public var onWorkflowRemote: @MainActor (WorkflowRemoteMessage) throws -> Void = { _ in }
    public var onUpdate: @MainActor (UpdateWireMessage) -> Void = { _ in }
    public var onRouteEndpoints: @MainActor (PeerRouteAdvertisement) -> Void = { _ in }
    private var checkingGroupPause = false
    public var onGroupPause: @MainActor () -> Void = {}
    public var groupPauseAvailable: Bool { businessActive && socket?.groupPauseAvailable == true }
    private var checkingScreenAction = false
    public var onLocalRTT: @MainActor (UInt16) -> Void = { _ in }
    public var onPeerRTT: @MainActor (UInt16) -> Void = { _ in }
    public var shareRTT = false
    public var rttAvailable: Bool { businessActive && socket?.rttAvailable == true }
    private var observedSample: UInt64 = 0
    public var onSystemSound: @MainActor (Data) -> Void = { _ in }
    public var soundAvailable: Bool { businessActive && socket?.soundAvailable == true }
    public var onScreenAction: @MainActor (PeerScreenAction) -> Void = { _ in }
    public var screenActionsAvailable: Bool { isActive && socket?.screenActionsAvailable == true }
    public var onNetworkMembership: @MainActor (NetworkMembershipMessage) -> Void = { _ in }
    public var onClipboardCollections: @MainActor (ClipboardCollectionSyncMessage) -> Void = { _ in }
    /// Independent bounded file streams on the authenticated main. A stream
    /// failure is delivered here and never closes Control/Input by itself.
    public var onDataStream: @MainActor (MainDataStreamEvent) throws -> Void = { _ in }
    public var onViewReady: @MainActor () -> Void = {}
    public var onViewReadable: @MainActor () throws -> Void = {}
    public var onViewClosed: @MainActor () -> Void = {}
    public var supportsRemoteView: Bool { businessActive && socket?.supportsRemoteView == true }
    public var isViewOpen: Bool { isActive && socket?.isViewOpen == true }
    public func prepareView() throws {
        guard supportsRemoteView, let socket else { throw ControlProtocolError.unsupportedCapability }
        if socket.isMainInitiator {
            if !socket.isViewOpen { try socket.openView() }
            else { onViewReady() }
        } else if socket.viewID != nil {
            onViewReady()
            try onViewReadable()
        }
    }
    public func readView() throws -> Data {
        guard businessActive, let socket else { throw ControlProtocolError.notReady }; return try socket.readView()
    }
    public func writeView(_ bytes: Data) throws {
        guard businessActive, let socket else { throw ControlProtocolError.notReady }; try socket.writeView(bytes)
    }
    public func closeView() { socket?.closeView() }
    public var onAudioControl: @MainActor (AudioControlMessage) -> Void = { _ in }
    public var onAudioPacket: @MainActor (Data, UInt64) -> Void = { _, _ in }
    public var onAudioMediaClosed: @MainActor (AudioClosureReason) -> Void = { _ in }
    public var onInputEnvelope: @MainActor (InputWireEnvelope) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var inputChannelsReady: Bool { isActive && socket?.inputChannelsReady == true }
    public var onClosed: @MainActor (String) -> Void = { _ in }
    public private(set) var snapshot: MainConnectionSnapshot
    public var localDeviceID: DeviceID { identity.deviceID }
    public var boundInterfaceName: String? { interfaceBinding?.name }
    public var hasInvalidInterfaceBinding: Bool {
        guard let interfaceBinding else { return false }
        do { try interfaceBinding.validate(); return false }
        catch { return true }
    }
    public var connectionRoute: NativeConnectionRoute? { socket?.connectionRoute }
    var activeRouteSingleInterfaceName: String? {
        guard let names = connectionRoute?.interfaceNames, names.count == 1 else { return nil }
        return names[0]
    }
    public private(set) var transport: NativeTransport
    public var isActive: Bool { snapshot.phase == .active && socket?.isActive == true }
    /// One-way restriction for the current authenticated binding. Unlocking
    /// requires a new connection before any non-input owner can resume.
    public private(set) var isInputOnly = false
    private var businessActive: Bool { isActive && !isInputOnly }
    public func restrictToIncomingInput(wakeOnly: Bool = false) {
        guard isActive, !isInputOnly || wakeOnly, let socket else { return }
        isInputOnly = true
        socket.setAudioStandby(false)
        closeView()
        socket.onDeliveryProbe = { _ in }
        socket.onClipboard = { _ in }
        socket.onTransfer = { _ in }
        socket.onBulk = { _ in }
        socket.onMouseProfile = { _ in }
        socket.onWorkflow = { _ in }
        socket.onWorkflowRemote = { _ in }
        socket.onUpdate = { _ in }
        socket.onRouteEndpoints = { _ in }
        socket.onNetworkMembership = { _ in }
        socket.onClipboardCollections = { _ in }
        socket.onAudio = { _ in }
        socket.onAudioPacket = { _, _ in }
        socket.onDataStream = { [weak self] event in self?.closeDataStream(event.streamID) }
        if wakeOnly {
            // A wake grant cannot grant input. Release the controller promptly
            // instead of making it wait for the lease timeout.
            socket.onInputLease = { [weak socket] message in
                if case let .request(id, _, _, _) = message {
                    try? socket?.sendInputLease(.denied(requestID: id, reason: .permissionDenied))
                }
            }
            socket.onInputEnvelope = { _ in }
            return
        }
        socket.onInputLease = { [weak self] message in
            switch message {
            case .request, .renew, .release, .controllerPresence: try self?.onInputLease(message)
            default: break
            }
        }
    }
    public var isStopped: Bool { snapshot.phase == .closed }
    public var receivedPongs: Int { socket?.receivedPongs ?? finalPongs }
    /// Authenticated Control ping/pong, including local scheduling/queue delay.
    /// This is not a physical input delivery or one-way latency measurement.
    public var controlRoundTripMilliseconds: UInt64? { socket?.roundTripMilliseconds }
    public var clipboardAvailable: Bool { businessActive && socket?.clipboardAvailable == true }
    public var clipboardConcealedAvailable: Bool { businessActive && socket?.clipboardConcealedAvailable == true }
    public var fileTransferAvailable: Bool { businessActive && socket?.fileTransferAvailable == true }
    public var downloadRevealAvailable: Bool { businessActive && socket?.downloadRevealAvailable == true }
    public var sharedShelfAvailable: Bool { businessActive && socket?.sharedShelfAvailable == true }
    public var sharedShelfSyncAvailable: Bool { businessActive && socket?.sharedShelfSyncAvailable == true }
    public var clipboardFilesAvailable: Bool { businessActive && socket?.clipboardFilesAvailable == true }
    public var inputReceiptsAvailable: Bool { isActive && socket?.inputReceiptsAvailable == true }
    public var inputAppleFnAvailable: Bool { isActive && socket?.inputAppleFnAvailable == true }
    public var inputMacAuxAvailable: Bool { isActive && socket?.inputMacAuxAvailable == true }
    public var windowsRdpPort: UInt16? { businessActive ? socket?.windowsRdpPort : nil }
    public var inputTrackpadAvailable: Bool { isActive && socket?.inputTrackpadAvailable == true }
    public var screenLayoutSyncAvailable: Bool { businessActive && socket?.screenLayoutSyncAvailable == true }
    public var layoutPreviewAvailable: Bool { businessActive && socket?.layoutPreviewAvailable == true }
    public var wallpaperPullAvailable: Bool { businessActive && socket?.wallpaperPullAvailable == true }
    public var inputEnvironmentAvailable: Bool { isActive && socket?.inputEnvironmentAvailable == true }
    var mouseProfilesNegotiated: Bool { socket?.mouseProfilesAvailable == true }
    public var mouseProfilesAvailable: Bool { businessActive && mouseProfilesNegotiated }
    public var workflowsAvailable: Bool { businessActive && socket?.workflowsAvailable == true }
    public var workflowRemoteAvailable: Bool { businessActive && socket?.workflowRemoteAvailable == true }
    public var updatesAvailable: Bool { businessActive && socket?.updatesAvailable == true }
    public var routeProbeAvailable: Bool { businessActive && socket?.routeProbeAvailable == true }
    public var networkMembershipAvailable: Bool { businessActive && socket?.networkMembershipAvailable == true }
    public var clipboardCollectionsAvailable: Bool { businessActive && socket?.clipboardCollectionsAvailable == true }
    public var updateVersionAvailable: Bool { businessActive && socket?.updateVersionAvailable == true }
    public var updatePullAvailable: Bool { businessActive && socket?.updatePullAvailable == true }
    public var updateSendChunkMaximum: Int { socket?.updateSendChunkMaximum ?? 0 }
    public var updateReceiveChunkMaximum: Int { socket?.updateReceiveChunkMaximum ?? 0 }
    public var dataStreamsAvailable: Bool { businessActive && socket?.dataStreamsAvailable == true }
    public var largeTransferChunksAvailable: Bool { businessActive && socket?.largeTransferChunksAvailable == true }
    public var fileDragAvailable: Bool { businessActive && socket?.fileDragAvailable == true }
    public var transferLinkAvailable: Bool { businessActive && socket?.transferLinkAvailable == true }
    public var isMainInitiator: Bool { socket?.isMainInitiator == true }
    public var audioAvailable: Bool { businessActive && socket?.audioAvailable == true }
    public var audioTransportKind: AudioTransportKind? { socket?.audioTransportKind }
    public var audioMediaStatus: AudioMediaStatus { socket?.audioMediaStatus ?? AudioMediaStatus() }
    private var lastSoundActivity: UInt64?
    private var lastInputActivity: UInt64?
    public var inputRecentlyActive: Bool {
        guard let lastInputActivity else { return false }
        return NativePairingClock.milliseconds - lastInputActivity < 500
    }
    private var bulkRate = BulkRateController()
    private var realtimeActive: Bool {
        let audio = audioMediaStatus
        let sound = lastSoundActivity.map { NativePairingClock.milliseconds < $0 + 500 } ?? false
        return inputRecentlyActive || audio.sendArmed || audio.receiveArmed || sound
    }
    /// Bulk 发送限速：空闲时不设限；键鼠/音频活跃时按主连接 RTT 抬升自适应——
    /// 雷电等有余量的链路 RTT 不涨，约 1 秒内回到不设限；Wi-Fi 排队时乘性减让路给实时流。
    public func bulkSendRate() -> UInt64 {
        let realtime = realtimeActive
        if realtime, transferLinkAvailable {
            socket?.requestFastProbing(interval: BulkRateController.probeMilliseconds, forMilliseconds: 1_000)
        }
        observeRoundTrip(realtime: realtime)
        return bulkRate.rate(rtt: controlRoundTripMilliseconds, realtime: realtime)
    }
    public var bulkRealtimeRate: UInt64 { bulkRate.realtimeRate }
    private func observeRoundTrip(realtime: Bool) {
        guard let socket else { return }
        bulkRate.observe(rtt: socket.roundTripMilliseconds, sample: socket.roundTripSamples, realtime: realtime)
    }
    /// Bulk connects only to the already authenticated main endpoint's host.
    /// The peer supplies a port, never a redirect hostname or URL.
    public var bulkConnectHost: NWEndpoint.Host? { isActive ? connectedHost : nil }
    public private(set) var authenticatedSockets = 0
    private var connectedHost: NWEndpoint.Host?
    private let tcpFallback: Bool
    private let interfaceBinding: NativeInterfaceBinding?
    private var acceptingPort: UInt16?
    private var fallbackEndpoint: NWEndpoint?
    private var attemptedTCPFallback = false
    private var sessionCommitted = false
    private let identity: NativeIdentity
    private let trust: TrustedPeer
    private let directory: URL
    private let options: ControlSessionOptions
    private let admission = MainAdmission()
    private var listener: NWListener?
    private var quicListener: nw_listener_t?
    private let quicQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.quic-main-listener")
    private var socket: NativeControlPeer?
    private var timer: Task<Void, Never>?
    private var checking: Task<Void, Never>?
    private var listening: CheckedContinuation<UInt16, any Error>?
    private var finalPongs = 0
    private var started = false
    private var closeObservers: [UUID: @MainActor (String) -> Void] = [:]
    private enum PendingDelivery { case probe(Data), clipboard(ClipboardWireMessage), inputLease(InputLeaseWireMessage), bulk(BulkControlMessage), transfer(TransferControlMessage), mouseProfile(MouseProfileWireMessage), workflow(WorkflowSyncMessage), workflowRemote(WorkflowRemoteMessage), audio(AudioControlMessage), update(UpdateWireMessage), routeEndpoints(PeerRouteAdvertisement), networkMembership(NetworkMembershipMessage), clipboardCollections(ClipboardCollectionSyncMessage) }
    private var pendingDeliveries: [PendingDelivery] = []
    private var pendingDeliveryBytes = 0
    /// A peer can open its first file stream immediately after Ready while
    /// this owner is still committing trust. Keep those events ordered until
    /// the main publishes active; a failed OPEN closes only that stream.
    private var pendingDataStreamEvents: [MainDataStreamEvent] = []

    private init(identity: NativeIdentity, trust: TrustedPeer, directory: URL, options: ControlSessionOptions, transport: NativeTransport, tcpFallback: Bool, interfaceBinding: NativeInterfaceBinding?) {
        self.identity = identity; self.trust = trust; self.directory = directory; self.options = options
        self.transport = transport; self.tcpFallback = tcpFallback && transport == .quic
        self.interfaceBinding = interfaceBinding
        snapshot = MainConnectionSnapshot(transport: transport, phase: .prepared, peer: trust.deviceID, listeningPort: nil, binding: nil, reason: nil)
    }
    /// A stale device list cannot authorize opening a socket. Read the current
    /// committed record, including context, before constructing the owner.
    public static func open(identity: NativeIdentity, peer: DeviceID, directory: URL,
                            options: ControlSessionOptions = .init(capabilities: [.heartbeat]), transport: NativeTransport = .tcp, tcpFallback: Bool = false, interfaceBinding: NativeInterfaceBinding? = nil) async throws -> NativeMainNode {
        guard identity.deviceID != peer,
              let record = try await PeerTrustAdministration.list(directory: directory).first(where: { $0.deviceID == peer }) else { throw PairingError.incomplete }
        try interfaceBinding?.validate()
        // File transfer already requires .transfer/.bulk. Bounded main data
        // streams are advertised automatically for that peer so older callers
        // do not need a separate option while a peer that never negotiated the
        // bit still falls back to the Bulk socket.
        var normalized = options
        if normalized.capabilities.contains([.transfer, .bulk]) {
            let capabilities = normalized.capabilities.union([.dataStreams, .largeTransferChunks, .transferLink])
            normalized = ControlSessionOptions(capabilities: capabilities,
                                               required: normalized.required,
                                               receiveMaximum: normalized.receiveMaximum)
        }
        return NativeMainNode(identity: identity, trust: record, directory: directory, options: normalized, transport: transport, tcpFallback: tcpFallback, interfaceBinding: interfaceBinding)
    }
    public func startAccepting(bindHost: NWEndpoint.Host? = nil, port: UInt16? = nil) async throws -> UInt16 {
        guard !started, !isStopped else { throw ControlProtocolError.unexpectedMessage }
        if port == 0 { throw ControlProtocolError.unexpectedMessage }
        started = true
        publish(.waiting)
        startTimer()
        if transport == .quic, !tcpFallback { return try await acceptQUIC(bindHost: bindHost, port: port ?? 0) }
        let port = try await acceptTCP(bindHost: bindHost, port: port)
        guard !isStopped else { throw ControlProtocolError.closed }
        acceptingPort = port
        if tcpFallback, !isStopped, snapshot.phase != .active {
            do { _ = try await acceptQUIC(bindHost: bindHost, port: port, optional: true) }
            catch {
                guard !isStopped else { throw error }
                if socket == nil { transport = .tcp; publish(.waiting, port: port, reason: "quic-listen-fallback:\(error)") }
            }
        }
        guard !isStopped else { throw ControlProtocolError.closed }
        return port
    }
    private func acceptTCP(bindHost: NWEndpoint.Host?, port: UInt16?) async throws -> UInt16 {
        return try await withCheckedThrowingContinuation { waiter in
            listening = waiter
            do {
                let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: identity, peer: .pinned(trust.deviceID))
                try interfaceBinding?.apply(to: parameters)
                let localPort = port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
                if let bindHost {
                    guard !NativeConnectionRoute.isIPv6Host(bindHost) else { throw ControlProtocolError.incompatible }
                    parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: localPort)
                }
                // A fixed port must be specified only once. Repeating the port in both
                // requiredLocalEndpoint and NWListener(on:) fails with EINVAL on resume.
                let listener = try NWListener(using: parameters, on: bindHost == nil ? localPort : .any)
                if bindHost == nil { listener.service = NativeDiscovery.service(identity: identity.deviceID, name: Self.serviceName, purpose: .main, intendedPeer: trust.deviceID) }
                self.listener = listener
                let admission = admission
                let tcpFallback = tcpFallback
                listener.newConnectionHandler = { [weak self, admission] connection in
                    guard admission.reserve(allowPendingReplacement: tcpFallback) else { connection.cancel(); return }
                    Task { @MainActor in
                        guard let self, !self.isStopped else { connection.cancel(); return }
                        if let old = self.socket {
                            // A TCP fallback must not be refused just because
                            // the failed UDP handshake has not timed out yet.
                            // Only an uncommitted QUIC attempt may be replaced;
                            // no business permission or lease exists here.
                            guard self.tcpFallback, self.transport == .quic, !self.sessionCommitted, !old.isActive else { connection.cancel(); return }
                            self.socket = nil; old.close(reason: "tcp-fallback")
                            self.pendingDeliveries.removeAll(); self.pendingDeliveryBytes = 0
                            self.pendingDataStreamEvents.removeAll()
                        }
                        self.attach(connection, role: .server)
                    }
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    let port = listener?.port?.rawValue
                    Task { @MainActor in
                        guard let self, !self.isStopped else { return }
                        if case .ready = state, let port {
                            self.acceptingPort = port
                            if self.socket == nil { self.publish(.waiting, port: port) }
                            let waiter = self.listening; self.listening = nil; waiter?.resume(returning: port)
                        } else if case let .failed(error) = state { self.close(reason: "listen:\(error)") }
                    }
                }
                listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.trusted-main-listener"))
            } catch { close(reason: "listen:\(error)") }
        }
    }
    public func connect(host: NWEndpoint.Host, port: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: port), port.rawValue > 0 else { throw ControlProtocolError.unexpectedMessage }
        try connect(endpoint: .hostPort(host: host, port: port))
    }
    public func connect(endpoint: NWEndpoint) throws {
        guard !started, !isStopped else { throw ControlProtocolError.unexpectedMessage }
        if case let .hostPort(host, _) = endpoint, NativeConnectionRoute.isIPv6Host(host) {
            throw ControlProtocolError.incompatible
        }
        if transport == .quic {
            let remote: nw_endpoint_t
            switch endpoint {
            case let .hostPort(host, port):
                remote = nw_endpoint_create_host(NativeConnectionRoute.nwEndpointHostString(host), String(port.rawValue))
            case let .service(name, type, domain, _):
                remote = nw_endpoint_create_bonjour_service(name, type, domain)
            default:
                throw ControlProtocolError.incompatible
            }
            let parameters = try NativeTLS.quicParameters(purpose: .main, identity: identity, peer: .pinned(trust.deviceID))
            try interfaceBinding?.apply(to: parameters)
            let group = nw_connection_group_create(nw_group_descriptor_create_multiplex(remote), parameters)
            if tcpFallback { fallbackEndpoint = endpoint }
            started = true; publish(.connecting)
            attach(group, role: .client); startTimer(); return
        }
        started = true; publish(.connecting)
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: identity, peer: .pinned(trust.deviceID))
        try interfaceBinding?.apply(to: parameters)
        attach(NWConnection(to: endpoint, using: parameters), role: .client); startTimer()
    }
    /// Probe capability is opt-in for tests; the default product owner advertises
    /// heartbeat only. Each explicit send rechecks trust after suspension.
    public func sendDeliveryProbe(_ bytes: Data) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket else { throw ControlProtocolError.notReady }
        try socket.sendDeliveryProbe(bytes)
    }
    public func sendClipboard(_ message: ClipboardWireMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard admitted() else { return }
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard admitted() else { return }
        guard businessActive, let socket else { throw ControlProtocolError.notReady }
        try socket.sendClipboard(message)
    }
    /// Child resources stop synchronously with this main before persistent
    /// unpair. Observers are separate from the application's onClosed callback.
    public func observeClose(_ handler: @escaping @MainActor (String) -> Void) throws -> UUID {
        guard businessActive else { throw ControlProtocolError.notReady }
        let token = UUID(); closeObservers[token] = handler; return token
    }
    public func removeCloseObserver(_ token: UUID) { closeObservers.removeValue(forKey: token) }
    /// 独立传输链路固定走 TLS over TCP：内核分段卸载让雷电/有线跑满带宽，用户态 QUIC 按 1500 字节逐包加解密会卡在 ~150 MB/s。
    /// 双方都协商了 `.transferLink` 才切换，因此两端对 Bulk 传输方式的判断一致。
    public var bulkTransport: NativeTransport { transferLinkAvailable ? .tcp : transport }
    public func bulkParameters() throws -> NWParameters {
        guard businessActive, let binding = snapshot.binding, let socket else { throw ControlProtocolError.notReady }
        try socket.validateBulk(binding)
        let parameters = try NativeTLS.parameters(transport: bulkTransport, purpose: .bulk, identity: identity, peer: .pinned(trust.deviceID))
        try interfaceBinding?.apply(to: parameters)
        return parameters
    }
    func bulkQUICParameters() throws -> nw_parameters_t {
        guard businessActive, let binding = snapshot.binding, let socket else { throw ControlProtocolError.notReady }
        try socket.validateBulk(binding)
        let parameters = try NativeTLS.quicParameters(purpose: .bulk, identity: identity, peer: .pinned(trust.deviceID))
        try interfaceBinding?.apply(to: parameters)
        return parameters
    }
    public func sendTransfer(_ message: TransferControlMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted() else { throw ControlProtocolError.notReady }
        try socket.sendTransfer(message)
    }
    public func sendMouseProfile(_ message: MouseProfileWireMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted() else { throw ControlProtocolError.notReady }
        try socket.sendMouseProfile(message)
    }
    public func sendWorkflow(_ message: WorkflowSyncMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted() else { throw ControlProtocolError.notReady }
        try socket.sendWorkflow(message)
    }
    public func sendWorkflowRemote(_ message: WorkflowRemoteMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted() else { throw ControlProtocolError.notReady }
        try socket.sendWorkflowRemote(message)
    }
    public func sendUpdate(_ message: UpdateWireMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted(), socket.updatesAvailable else { throw ControlProtocolError.notReady }
        try socket.sendUpdate(message)
    }
    public func sendRouteEndpoints(_ ad: PeerRouteAdvertisement, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted(), socket.routeProbeAvailable else { throw ControlProtocolError.notReady }
        try socket.sendRouteEndpoints(ad)
    }
    public func sendSystemSound(_ payload: Data) throws {
        guard soundAvailable, let socket else { throw ControlProtocolError.notReady }
        if payload.count > 1 { lastSoundActivity = NativePairingClock.milliseconds }
        try socket.sendSystemSound(payload)
    }

    // The lock notification retires ordinary channels synchronously. Submit on
    // the current authenticated binding before the owner restricts the socket.
    public func sendGroupPause() throws {
        guard groupPauseAvailable, let socket else { throw ControlProtocolError.notReady }
        try socket.sendGroupPause()
    }

    public func sendScreenAction(_ action: PeerScreenAction) throws {
        guard screenActionsAvailable, let socket else { throw ControlProtocolError.notReady }
        try socket.sendScreenAction(action)
    }

    public func sendNetworkMembership(_ message: NetworkMembershipMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted(), socket.networkMembershipAvailable else { throw ControlProtocolError.notReady }
        try socket.sendNetworkMembership(message)
    }
    public func sendClipboardCollections(_ message: ClipboardCollectionSyncMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted(), socket.clipboardCollectionsAvailable else { throw ControlProtocolError.notReady }
        try socket.sendClipboardCollections(message)
    }
    /// Keep the optional media stream available while this main session permits audio.
    public func setAudioStandby(_ enabled: Bool) {
        socket?.setAudioStandby(enabled && businessActive)
    }

    /// Audio Control is carried on the same authenticated Control stream. The
    /// caller still owns the local `AudioAuthorization` grant; sending a
    /// request does not enable media by itself.
    public func sendAudioControl(_ message: AudioControlMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket, admitted(), socket.audioAvailable else { throw ControlProtocolError.notReady }
        try socket.sendAudioControl(message)
    }
    /// Arms one direction after both the local grant and the authenticated main
    /// binding agree. The initiator opens the single `.audio` channel; the
    /// responder waits for it within a bounded deadline.
    public func armAudio(_ binding: AudioMediaBinding) throws {
        guard businessActive, let socket else { throw AudioMediaError.notActive }
        try socket.armAudio(binding)
    }
    public func disarmAudio(direction: AudioDirection, reason: AudioClosureReason = .manualStop) {
        socket?.disarmAudio(direction: direction, reason: reason)
    }
    public func sendAudioPacket(_ bytes: Data) throws {
        guard businessActive, let socket else { throw AudioMediaError.channelUnavailable }
        try socket.sendAudio(bytes)
    }
    public func sendBulk(_ message: BulkControlMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard businessActive else { throw ControlProtocolError.notReady }
        try await validateTrust()
        guard businessActive, let socket else { throw ControlProtocolError.notReady }
        guard admitted() else { throw ControlProtocolError.notReady }
        try socket.sendBulk(message)
    }
    /// Header construction is pinned to this main's current Ready binding.
    public func dataStreamHeader(transferID: UUID, manifestHash: Data, requestID: UUID,
                                 fileIndex: UInt32, role: MainDataStreamRole) throws -> MainDataStreamHeader {
        guard businessActive, let binding = snapshot.binding else { throw ControlProtocolError.notReady }
        return MainDataStreamHeader(binding: binding, transferID: transferID, manifestHash: manifestHash,
                                    requestID: requestID, fileIndex: fileIndex, role: role)
    }
    public func openDataStream(_ header: MainDataStreamHeader) throws -> UInt32 {
        guard businessActive, let socket, socket.dataStreamsAvailable else { throw ControlProtocolError.notReady }
        return try socket.openDataStream(header)
    }
    public func sendDataStream(_ bytes: Data, on id: UInt32) throws {
        guard businessActive, let socket else { throw ControlProtocolError.notReady }
        try socket.sendDataStream(bytes, on: id)
    }
    public func consumeDataStream(_ id: UInt32, maximum: Int = TCPFrame.maximumPayload) throws -> Data {
        guard businessActive, let socket else { throw ControlProtocolError.notReady }
        return try socket.consumeDataStream(id, maximum: maximum)
    }
    public func closeDataStream(_ id: UInt32) {
        socket?.closeDataStream(id)
    }
    public func sendInputLease(_ message: InputLeaseWireMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        // No per-message trust-file read: grants/renewals run every ~ttl/3 and a slow disk read let leases
        // expire mid-control (stutter at screen crossings). Local unpair closes this node synchronously first;
        // external trust changes are caught by the 1 s refreshTrust timer, which closes the node.
        guard isActive, let socket else { throw ControlProtocolError.notReady }
        guard admitted() else { throw ControlProtocolError.notReady }
        if isInputOnly {
            switch message {
            case .grant, .denied, .renewed, .revoked, .applied, .controllerPresence, .targets: break
            default: return
            }
        }
        try socket.sendInputLease(message)
    }
    /// High-rate input never waits on trust-file IO. The application must bind
    /// a locally granted lease and stop it synchronously with this main owner.
    public func sendInput(_ packet: InputWirePacket) throws {
        guard isActive, let socket else { throw ControlProtocolError.notReady }
        guard !isInputOnly else { throw ControlProtocolError.notReady }
        try socket.sendInput(packet)
        lastInputActivity = NativePairingClock.milliseconds
    }
    public func refreshTrust() async {
        guard !isStopped else { return }
        do { try await validateTrust() }
        catch { close(reason: "trust-invalidated:\(error)") }
    }
    /// Revocation happens synchronously BEFORE callback/persistence. Pending
    /// sockets cannot resume after a subsequent actor/file read finishes.
    public func close(reason: String = "local-disconnected") {
        guard !isStopped else { return }
        admission.close()
        timer?.cancel(); timer = nil
        checking?.cancel(); checking = nil
        listener?.cancel(); listener = nil
        if let quicListener { nw_listener_cancel(quicListener); self.quicListener = nil }
        let peer = socket
        pendingDeliveries.removeAll(); pendingDeliveryBytes = 0
        pendingDataStreamEvents.removeAll()
        finalPongs = peer?.receivedPongs ?? finalPongs
        publish(.closed, reason: reason)
        peer?.close(reason: reason)
        let children = Array(closeObservers.values); closeObservers.removeAll()
        for stop in children { stop(reason) }
        let waiter = listening; listening = nil; waiter?.resume(throwing: ControlProtocolError.closed)
        onClosed(reason)
    }
    private func attach(_ connection: NWConnection, role: TCPMuxRole) {
        do {
            let peer = try NativeControlPeer(connection: connection, role: role, local: identity.deviceID, trust: trust, options: options)
            transport = .tcp
            attach(peer)
        } catch { connection.cancel(); close(reason: "attach:\(error)") }
    }
    private func attach(_ group: nw_connection_group_t, role: TCPMuxRole) {
        do {
            let peer = try NativeControlPeer(group: group, role: role, local: identity.deviceID, trust: trust, options: options)
            transport = .quic; attach(peer)
        }
        catch { nw_connection_group_cancel(group); close(reason: "quic-attach:\(error)") }
    }
    private func attach(_ peer: NativeControlPeer) {
        socket = peer
        peer.onViewReady = { [weak self, weak peer] in
            guard let self, self.socket === peer, self.businessActive else { return }
            self.onViewReady()
        }
        peer.onViewReadable = { [weak self, weak peer] in
            guard let self, self.socket === peer, self.businessActive else { return }; try self.onViewReadable()
        }
        peer.onViewClosed = { [weak self, weak peer] in
            guard let self, self.socket === peer else { return }; self.onViewClosed()
        }
        pendingDataStreamEvents.removeAll()
        peer.onActive = { [weak self, weak peer] in
            guard let self, !self.isStopped, self.socket === peer else { return }
            self.sessionCommitted = true
            self.authenticatedSockets += 1
            self.publish(.checkingTrust)
            self.checking = Task { [weak self, weak peer] in
                guard let self else { return }
                do {
                    try await self.validateTrust()
                    guard !Task.isCancelled, !self.isStopped, self.socket === peer, peer?.isActive == true else { return }
                    self.listener?.cancel(); self.listener = nil
                    if let listener = self.quicListener { nw_listener_cancel(listener); self.quicListener = nil }
                    self.admission.close()
                    if let port = self.acceptingPort {
                        let waiter = self.listening; self.listening = nil; waiter?.resume(returning: port)
                    }
                    self.connectedHost = peer?.remoteHost
                    self.publish(.active, binding: peer?.binding)
                    let queued = self.pendingDeliveries
                    self.pendingDeliveries.removeAll(); self.pendingDeliveryBytes = 0
                    for delivery in queued {
                        guard self.isActive else { return }
                        switch delivery {
                        case let .probe(bytes): try self.onDeliveryProbe(bytes)
                        case let .clipboard(message): do { try self.onClipboard(message) } catch { }
                        case let .inputLease(message): try self.onInputLease(message)
                        case let .transfer(message): do { try self.onTransfer(message) } catch { }
                        case let .bulk(message): try self.onBulk(message)
                        case let .mouseProfile(message): try self.onMouseProfile(message)
                        case let .workflow(message): try self.onWorkflow(message)
                        case let .workflowRemote(message): try self.onWorkflowRemote(message)
                        case let .audio(message): self.onAudioControl(message)
                        case let .update(message): self.onUpdate(message)
                        case let .routeEndpoints(ad): self.onRouteEndpoints(ad)
                        case let .networkMembership(message): self.onNetworkMembership(message)
                        case let .clipboardCollections(message): self.onClipboardCollections(message)
                        }
                    }
                    let streamEvents = self.pendingDataStreamEvents
                    self.pendingDataStreamEvents.removeAll()
                    for event in streamEvents {
                        guard self.isActive else { return }
                        do { try self.onDataStream(event) }
                        catch {
                            // A file-stream bind failure is isolated; it must
                            // not invalidate the authenticated main/trust.
                            self.socket?.closeDataStream(event.streamID)
                        }
                    }
                } catch {
                    guard !Task.isCancelled, !self.isStopped, self.socket === peer else { return }
                    self.close(reason: "trust-invalidated:\(error)")
                }
            }
        }
        peer.onDeliveryProbe = { [weak self] bytes in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust {
                try self.queue(.probe(bytes), bytes: bytes.count)
                return
            }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onDeliveryProbe(bytes)
        }
        peer.onClipboard = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust {
                try self.queue(.clipboard(message), bytes: message.encoded().count)
                return
            }
            guard self.isActive else { throw ControlProtocolError.notReady }
            do { try self.onClipboard(message) } catch { }
        }
        peer.onTransfer = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust { try self.queue(.transfer(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            do { try self.onTransfer(message) } catch { }
        }
        peer.onMouseProfile = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust { try self.queue(.mouseProfile(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onMouseProfile(message)
        }
        peer.onWorkflow = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust { try self.queue(.workflow(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onWorkflow(message)
        }
        peer.onWorkflowRemote = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust { try self.queue(.workflowRemote(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onWorkflowRemote(message)
        }
        peer.onUpdate = { [weak self] message in
            guard let self, !self.isStopped else { return }
            if self.snapshot.phase == .checkingTrust {
                let bytes = (try? message.encoded().count) ?? 0
                try? self.queue(.update(message), bytes: bytes)
                return
            }
            guard self.isActive else { return }
            self.onUpdate(message)
        }
        peer.onRouteEndpoints = { [weak self] ad in
            guard let self, !self.isStopped else { return }
            if self.snapshot.phase == .checkingTrust {
                let bytes = (try? ad.encoded().count) ?? 0
                try? self.queue(.routeEndpoints(ad), bytes: bytes)
                return
            }
            guard self.isActive else { return }
            self.onRouteEndpoints(ad)
        }
        peer.onPeerRTT = { [weak self] value in
            guard let self, self.rttAvailable else { return }
            self.onPeerRTT(value)
        }
        peer.onSystemSound = { [weak self] payload in
            guard let self, self.soundAvailable else { return }
            if payload.count > 1 { self.lastSoundActivity = NativePairingClock.milliseconds }
            self.onSystemSound(payload)
        }
        peer.onGroupPause = { [weak self] in
            guard let self, self.groupPauseAvailable, !self.checkingGroupPause else { return }
            self.checkingGroupPause = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.checkingGroupPause = false }
                await self.refreshTrust()
                guard self.groupPauseAvailable else { return }
                self.onGroupPause()
            }
        }
        peer.onScreenAction = { [weak self] action in
            guard let self, self.screenActionsAvailable, !self.checkingScreenAction else { return }
            self.checkingScreenAction = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.checkingScreenAction = false }
                await self.refreshTrust()
                guard self.screenActionsAvailable else { return }
                self.onScreenAction(action)
            }
        }
        peer.onNetworkMembership = { [weak self] message in
            guard let self, !self.isStopped else { return }
            if self.snapshot.phase == .checkingTrust {
                let bytes = (try? message.encoded().count) ?? 0
                try? self.queue(.networkMembership(message), bytes: bytes)
                return
            }
            guard self.isActive else { return }
            self.onNetworkMembership(message)
        }
        peer.onClipboardCollections = { [weak self] message in
            guard let self, !self.isStopped else { return }
            if self.snapshot.phase == .checkingTrust {
                let bytes = (try? message.encoded().count) ?? 0
                try? self.queue(.clipboardCollections(message), bytes: bytes)
                return
            }
            guard self.isActive else { return }
            self.onClipboardCollections(message)
        }
        peer.onDataStream = { [weak self] event in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.isActive {
                try self.onDataStream(event)
                return
            }
            guard self.pendingDataStreamEvents.count < 64 else { throw ControlProtocolError.backpressure }
            self.pendingDataStreamEvents.append(event)
        }
        peer.onAudio = { [weak self] message in
            guard let self, !self.isStopped else { return }
            if self.snapshot.phase == .checkingTrust {
                try? self.queue(.audio(message), bytes: AudioControlMessage.encodedBytes)
                return
            }
            guard self.isActive else { return }
            self.onAudioControl(message)
        }
        peer.onAudioPacket = { [weak self] bytes, arrivalNanos in
            guard let self, !self.isStopped, self.isActive else { return }
            self.onAudioPacket(bytes, arrivalNanos)
        }
        peer.onAudioMediaClosed = { [weak self] reason in
            guard let self, !self.isStopped else { return }
            self.onAudioMediaClosed(reason)
        }
        peer.onBulk = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            if self.snapshot.phase == .checkingTrust { try self.queue(.bulk(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onBulk(message)
        }
        peer.onInputLease = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            // Never replay stale edit frames from the pre-activation trust queue.
            if case .layoutPreview = message, !self.layoutPreviewAvailable { return }
            if self.snapshot.phase == .checkingTrust { try self.queue(.inputLease(message), bytes: message.encoded().count); return }
            guard self.isActive else { throw ControlProtocolError.notReady }
            try self.onInputLease(message)
        }
        peer.onInputEnvelope = { [weak self] envelope in
            // No valid locally granted lease exists before this owner is
            // active. Do not retain/decode early event payloads as probes.
            guard let self, self.isActive else { throw ControlProtocolError.notReady }
            try self.onInputEnvelope(envelope)
            self.lastInputActivity = NativePairingClock.milliseconds
        }
        peer.onClosed = { [weak self, weak peer] reason in
            guard let self, !self.isStopped, self.socket === peer else { return }
            self.peerClosed(reason)
        }
        peer.start()
    }
    private func peerClosed(_ reason: String) {
        // Once business is active, every failure closes the owner and revokes
        // all leases. Only an unauthorised handshake may try another transport.
        guard tcpFallback, !sessionCommitted else { close(reason: "transport:\(reason)"); return }
        checking?.cancel(); checking = nil
        pendingDeliveries.removeAll(); pendingDeliveryBytes = 0
        pendingDataStreamEvents.removeAll(); socket = nil
        if let port = acceptingPort, listener != nil {
            admission.release(); publish(.waiting, port: port)
        } else if let endpoint = fallbackEndpoint, !attemptedTCPFallback, transport == .quic {
            attemptedTCPFallback = true; transport = .tcp; publish(.connecting, reason: "quic-fallback:\(reason)")
            do {
                let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: identity, peer: .pinned(trust.deviceID))
                try interfaceBinding?.apply(to: parameters)
                // A new ControlSession creates a new random binding. No Ready,
                // pending deliveries, input lease or Bulk crosses this boundary.
                attach(NWConnection(to: endpoint, using: parameters), role: .client)
            } catch { close(reason: "fallback:\(error)") }
        } else { close(reason: "transport:\(reason)") }
    }
    private func acceptQUIC(bindHost: NWEndpoint.Host?, port: UInt16 = 0, optional: Bool = false) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { waiter in
            listening = waiter
            do {
                let parameters = try NativeTLS.quicParameters(purpose: .main, identity: identity, peer: .pinned(trust.deviceID))
                try interfaceBinding?.apply(to: parameters)
                if let bindHost {
                    guard !NativeConnectionRoute.isIPv6Host(bindHost) else { throw ControlProtocolError.incompatible }
                    nw_parameters_set_local_endpoint(parameters, nw_endpoint_create_host(NativeConnectionRoute.nwEndpointHostString(bindHost), String(port)))
                }
                let opened = (bindHost == nil && port > 0) ? nw_listener_create_with_port(String(port), parameters) : nw_listener_create(parameters)
                guard let listener = opened else { throw IdentityError.invalidSessionParameters }
                if bindHost == nil && !optional,
                   let descriptor = NativeDiscovery.rawAdvertiseDescriptor(
                       identity: identity.deviceID,
                       name: Self.serviceName,
                       purpose: .main,
                       intendedPeer: trust.deviceID
                   ) {
                    nw_listener_set_advertise_descriptor(listener, descriptor)
                }
                quicListener = listener; nw_listener_set_queue(listener, quicQueue)
                let admission = admission
                nw_listener_set_new_connection_group_handler(listener) { @Sendable [weak self, admission] group in
                    guard admission.reserve() else { nw_connection_group_cancel(group); return }
                    Task { @MainActor in
                        guard let self, !self.isStopped, self.socket == nil else { nw_connection_group_cancel(group); return }
                        self.attach(group, role: .server)
                    }
                }
                nw_listener_set_state_changed_handler(listener) { @Sendable [weak self] state, error in
                    let failure = error.map { String(describing: $0) }
                    Task { @MainActor in
                        guard let self, !self.isStopped else { return }
                        if state == nw_listener_state_ready, let listener = self.quicListener {
                            let port = nw_listener_get_port(listener)
                            guard port > 0 else { self.close(reason: "quic-listen-no-port"); return }
                            if self.socket == nil { self.publish(.waiting, port: port) }
                            let waiter = self.listening; self.listening = nil; waiter?.resume(returning: port)
                        } else if state == nw_listener_state_failed {
                            if optional {
                                if let listener = self.quicListener { nw_listener_cancel(listener); self.quicListener = nil }
                                let waiter = self.listening; self.listening = nil
                                waiter?.resume(throwing: QUICListenFallbackError(description: failure ?? "unknown"))
                            } else { self.close(reason: "quic-listen:\(failure ?? "unknown")") }
                        }
                    }
                }
                nw_listener_start(listener)
            } catch {
                if optional { let waiter = listening; listening = nil; waiter?.resume(throwing: error) }
                else { close(reason: "quic-listen:\(error)") }
            }
        }
    }
    private func validateTrust() async throws {
        let current = try await PeerTrustAdministration.list(directory: directory).first { $0.deviceID == trust.deviceID }
        guard current == trust else { close(reason: "trust-record-changed"); throw PairingError.incomplete }
        guard !isStopped else { throw ControlProtocolError.closed }
    }
    private func startTimer() {
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.isStopped else { return }
                if self.businessActive, let socket = self.socket, socket.roundTripSamples != self.observedSample,
                   let rtt = socket.roundTripMilliseconds {
                    self.observedSample = socket.roundTripSamples
                    let value = UInt16(clamping: rtt)
                    self.onLocalRTT(value)
                    if self.shareRTT && self.rttAvailable { socket.sendRTT(value) }
                }
                self.observeRoundTrip(realtime: self.realtimeActive) // keep the RTT baseline fresh between sends
                await self.refreshTrust()
            }
        }
    }
    private func publish(_ phase: MainConnectionPhase, port: UInt16? = nil, binding: ControlBinding? = nil, reason: String? = nil) {
        let next = MainConnectionSnapshot(transport: transport, phase: phase, peer: trust.deviceID, listeningPort: port, binding: binding, reason: reason)
        if next != snapshot { snapshot = next; onSnapshot(next) }
    }
    private func queue(_ delivery: PendingDelivery, bytes: Int) throws {
        guard pendingDeliveries.count < 4, pendingDeliveryBytes + bytes <= 2 * 1024 * 1024 else { throw ControlProtocolError.backpressure }
        pendingDeliveries.append(delivery); pendingDeliveryBytes += bytes
    }
}
