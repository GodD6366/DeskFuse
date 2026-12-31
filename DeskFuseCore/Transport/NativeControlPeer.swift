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
    /// Advisory business traffic: an unhandled remote-workflow message is
    /// dropped instead of closing the authenticated session. A dropped request
    /// surfaces as an explicit admission timeout on the requester.
    public var onWorkflowRemote: @MainActor (WorkflowRemoteMessage) throws -> Void = { _ in }
    public var onUpdate: @MainActor (UpdateWireMessage) -> Void = { _ in }
    public var onRouteEndpoints: @MainActor (PeerRouteAdvertisement) -> Void = { _ in }
    var onPeerRTT: @MainActor (UInt16) -> Void = { _ in }
    var rttAvailable: Bool { isActive && session?.rttNegotiated == true }
    var onSystemSound: @MainActor (Data) -> Void = { _ in }
    var soundAvailable: Bool { isActive && session?.soundNegotiated == true }
    var onGroupPause: @MainActor () -> Void = {}
    var groupPauseAvailable: Bool { isActive && session?.groupPauseNegotiated == true }
    var onScreenAction: @MainActor (PeerScreenAction) -> Void = { _ in }
    var screenActionsAvailable: Bool { isActive && session?.screenActionsNegotiated == true }
    public var onNetworkMembership: @MainActor (NetworkMembershipMessage) -> Void = { _ in }
    public var onClipboardCollections: @MainActor (ClipboardCollectionSyncMessage) -> Void = { _ in }
    /// Independent bounded main `.data` stream events. A stream failure is
    /// reported here and never closes Control, Input or the authenticated main.
    public var onDataStream: @MainActor (MainDataStreamEvent) throws -> Void = { _ in }
    var onViewReady: @MainActor () -> Void = {}
    var onViewReadable: @MainActor () throws -> Void = {}
    var onViewClosed: @MainActor () -> Void = {}
    private(set) var viewID: UInt32?
    var supportsRemoteView: Bool { isActive && socket.supportsDataStreams && session?.negotiated.contains(.remoteView) == true }
    var isViewOpen: Bool { isActive && viewID != nil }
    func openView() throws {
        guard initiator, supportsRemoteView, let binding, viewID == nil else { throw ControlProtocolError.notReady }
        viewID = try socket.openDataStream(header: RemoteViewPacket.header(binding))
        onViewReady()
    }
    func writeView(_ data: Data) throws {
        guard supportsRemoteView, let viewID else { throw ControlProtocolError.notReady }
        try socket.enqueueDataStream(data, on: viewID)
    }
    func readView() throws -> Data {
        guard let viewID else { throw ControlProtocolError.notReady }
        return try socket.consumeDataStream(viewID, maximum: TCPFrame.maximumPayload)
    }
    func closeView() {
        guard let id = viewID else { return }; viewID = nil
        retireDataStream(id); try? socket.closeDataStream(id); onViewClosed()
    }
    /// Audio negotiation is advisory to this owner. Errors are dropped rather
    /// than closing the authenticated main session, so a hostile media request
    /// cannot disturb input.
    public var onAudio: @MainActor (AudioControlMessage) -> Void = { _ in }
    public var onAudioPacket: @MainActor (Data, UInt64) -> Void = { _, _ in }
    public var onAudioMediaClosed: @MainActor (AudioClosureReason) -> Void = { _ in }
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
    public var roundTripSamples: UInt64 { session?.roundTripSamples ?? 0 }
    public func requestFastProbing(interval: UInt64, forMilliseconds duration: UInt64) {
        let now = Self.now
        session?.requestFastProbing(interval: interval, until: now + duration)
    }
    public var clipboardAvailable: Bool { isActive && session?.negotiated.contains(.clipboard) == true }
    public var clipboardConcealedAvailable: Bool { isActive && session?.negotiated.contains([.clipboard, .clipboardConcealed]) == true }
    public var fileTransferAvailable: Bool { isActive && session?.negotiated.contains([.transfer, .bulk]) == true }
    public var sharedShelfAvailable: Bool { isActive && session?.negotiated.contains([.transfer, .bulk, .sharedShelf]) == true }
    public var sharedShelfSyncAvailable: Bool { isActive && session?.negotiated.contains([.transfer, .bulk, .sharedShelf, .sharedShelfSync]) == true }
    public var clipboardFilesAvailable: Bool { isActive && session?.negotiated.contains([.clipboard, .clipboardFiles, .transfer, .bulk]) == true }
    public var inputReceiptsAvailable: Bool { isActive && session?.negotiated.contains(.inputReceipts) == true }
    public var inputAppleFnAvailable: Bool { isActive && session?.negotiated.contains([.input, .inputAppleFn]) == true }
    public var inputMacAuxAvailable: Bool { isActive && session?.negotiated.contains([.input, .inputMacAux]) == true }
    public var windowsRdpPort: UInt16? { isActive ? session?.windowsRdpPort : nil }
    public var inputTrackpadAvailable: Bool { isActive && session?.negotiated.contains([.input, .inputTrackpad]) == true }
    public var screenLayoutSyncAvailable: Bool { isActive && session?.negotiated.contains([.input, .screenLayoutSync]) == true }
    public var layoutPreviewAvailable: Bool { isActive && session?.layoutPreviewNegotiated == true }
    public var wallpaperPullAvailable: Bool { isActive && session?.negotiated.contains([.input, .screenLayoutSync, .wallpaperPull]) == true }
    public var inputEnvironmentAvailable: Bool { isActive && session?.negotiated.contains([.input, .inputEnvironment]) == true }
    public var mouseProfilesAvailable: Bool { isActive && session?.negotiated.contains([.input, .mouseProfiles]) == true }
    public var workflowsAvailable: Bool { isActive && session?.negotiated.contains(.workflows) == true }
    public var workflowRemoteAvailable: Bool { isActive && session?.negotiated.contains(.workflowRemote) == true }
    public var updatesAvailable: Bool { isActive && session?.negotiated.contains(.updates) == true }
    public var routeProbeAvailable: Bool { isActive && session?.negotiated.contains(.routeProbe) == true }
    public var networkMembershipAvailable: Bool { isActive && session?.negotiated.contains(.networkMembership) == true }
    public var clipboardCollectionsAvailable: Bool { isActive && session?.negotiated.contains(.clipboardCollections) == true }
    var updateVersionAvailable: Bool { isActive && session?.negotiated.contains([.updates, .updateVersion]) == true }
    var updatePullAvailable: Bool { isActive && session?.negotiated.contains([.updates, .updatePull]) == true }
    var updateSendChunkMaximum: Int { updateChunkMaximum(session?.sendMaximum) }
    var updateReceiveChunkMaximum: Int { updateChunkMaximum(session?.receiveMaximum) }

    private func updateChunkMaximum(_ frameMaximum: Int?) -> Int {
        guard let frameMaximum else { return 0 }
        return min(Int(UpdateLimits.maximumChunkBytes), frameMaximum - ControlMessage.updateEnvelopeBytes - UpdateWireMessage.chunkHeaderBytes)
    }
    public var dataStreamsAvailable: Bool {
        isActive && socket.supportsDataStreams && session?.negotiated.contains([.transfer, .dataStreams]) == true
    }
    public var transferLinkAvailable: Bool {
        isActive && session?.negotiated.contains([.transfer, .bulk, .transferLink]) == true
    }
    public var largeTransferChunksAvailable: Bool {
        dataStreamsAvailable && session?.negotiated.contains(.largeTransferChunks) == true
    }
    public var openFileAvailable: Bool { fileTransferAvailable && session?.openFileNegotiated == true }
    public var fileDragAvailable: Bool {
        isActive && session?.fileDragNegotiated == true
    }
    /// QUIC/TCP stream creation is pinned to the connection initiator. The
    /// file layer uses this to choose which role opens a per-file stream.
    public var isMainInitiator: Bool { initiator }
    public var audioAvailable: Bool { isActive && session?.negotiated.contains(.audio) == true }
    public var audioTransportKind: AudioTransportKind? {
        // Audio is always a length-framed reliable stream: QUIC allows one
        // datagram flow per connection and Motion owns it.
        audioAvailable ? .tcp : nil
    }
    public var audioMediaStatus: AudioMediaStatus { audioStatus }
    public private(set) var isStopped = false
    public private(set) var authenticatedPeer: DeviceID?
    public private(set) var peakReassemblyBytes = 0
    public private(set) var peakOutboundBytes = 0
    public private(set) var deliveredMessages = 0
    public private(set) var receivedPongs = 0
    public static let outboundLimit = 8 * 1024 * 1024 + 8
    private static let audioQueuePackets = 8
    private static let audioQueueBytes = 16 * 1024
    private static let audioChannelDeadlineNanos: UInt64 = 5_000_000_000
    private static let audioRequestTimeoutNanos: UInt64 = 3_000_000_000
    private static let audioAnsweredRetentionNanos: UInt64 = 10_000_000_000
    private static let maximumAudioMediaIDs = 1_024
    private static let maximumPendingAudioRequests = 16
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
    private var priorityPending: [Pending] = []
    private var priorityPendingBytes = 0
    private var audioID: UInt32?
    private var keepAudioOpen = false
    private var audioOpenedNanos: UInt64?
    private var audioArmedNanos: UInt64?
    private var audioSend: AudioMediaBinding?
    private var audioReceive: AudioMediaBinding?
    private var audioArmed: Bool { audioSend != nil || audioReceive != nil }
    /// Exact Control-level negotiation state. A media ID is never a capability
    /// on its own: it is bound to one request ID, direction, endpoint,
    /// transport, parameter set and main binding.
    private var audioBinding: ControlBinding?
    private var audioOutboundRequests: [UInt32: AudioOutboundRequest] = [:]
    private var audioInboundRequests: [UInt32: AudioInboundRequest] = [:]
    private var audioAnsweredOutbound: [UInt32: AudioAnsweredExchange] = [:]
    private var audioAnsweredInbound: [UInt32: AudioAnsweredExchange] = [:]
    /// Every media ID used under the current main binding, bounded to the same
    /// 1024 ceiling as `AudioAuthorization`. Active approvals are pinned;
    /// retired entries are evicted oldest-first only under pressure.
    private var audioMediaUsage: [AudioSessionID: AudioMediaUsage] = [:]
    private var audioMediaOrder: [AudioSessionID] = []
    private var approvedMedia: [AudioDirection: AudioApproval] = [:]
    private var audioQueue: [AudioQueuedPacket] = []
    private var audioQueueBytes = 0
    private var audioFramer = AudioStreamFramer()
    private var audioStatus = AudioMediaStatus()
    private var dataStreamIDs: Set<UInt32> = []
    private var retiredDataStreamIDs: Set<UInt32> = []
    private var retiredDataOrder: [UInt32] = []
    private static let maximumDataStreams = 8
    private var timer: Task<Void, Never>?
    private var started = false

    private struct AudioQueuedPacket {
        let bytes: Data
        let enqueuedNanos: UInt64
    }

    private struct AudioOutboundRequest {
        let message: AudioControlMessage
        let sentAtNanos: UInt64
    }

    private struct AudioInboundRequest {
        let message: AudioControlMessage
        let receivedAtNanos: UInt64
    }

    private struct AudioAnsweredExchange {
        let request: AudioControlMessage
        let response: AudioControlMessage
        let atNanos: UInt64
    }

    private struct AudioMediaUsage: Equatable {
        let requestID: UInt32
        let sessionDirection: AudioDirection
        let localDirection: AudioDirection
        let endpoint: AudioEndpoint
        let transport: AudioTransportKind
        let mediaSessionID: AudioSessionID
        let parameters: AudioSessionParameters
        var approved: Bool
        var everApproved: Bool
    }

    private struct AudioApproval: Equatable {
        let requestID: UInt32
        let sessionDirection: AudioDirection
        let localDirection: AudioDirection
        let endpoint: AudioEndpoint
        let transport: AudioTransportKind
        let mediaSessionID: AudioSessionID
        let parameters: AudioSessionParameters
    }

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
                    self.audioHousekeeping(nowNanos: Self.nowNanos)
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
        // Keep cancellation, retry and the following input lease in FIFO order
        // even when the regular transfer queue is backpressured.
        let packet = try session.transfer(message)
        switch message {
        case .dragBegin, .dragEnd: try enqueuePriority(packet)
        default: try enqueue(packet)
        }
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
    public func sendWorkflowRemote(_ message: WorkflowRemoteMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.workflowRemote(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendUpdate(_ message: UpdateWireMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.update(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendRouteEndpoints(_ ad: PeerRouteAdvertisement) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.routeEndpoints(ad))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    func sendRTT(_ value: UInt16) {
        guard !isStopped, let session, pending.isEmpty, priorityPending.isEmpty else { return }
        try? enqueue(session.rttSample(value))
    }

    func sendSystemSound(_ payload: Data) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        // Keep one lossy frame at most. Never displace keyboard, control or transfer traffic.
        if payload.count > 1 {
            guard pending.isEmpty, priorityPending.isEmpty, inputPendingBytes == 0 else { throw ControlProtocolError.backpressure }
            try enqueue(session.systemSound(payload))
        } else {
            try enqueuePriority(session.systemSound(payload))
        }
        try pump()
    }

    func sendGroupPause() throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueuePriority(session.groupPause())
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }

    func sendScreenAction(_ action: PeerScreenAction) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueuePriority(session.screenAction(action))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }

    public func sendNetworkMembership(_ message: NetworkMembershipMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.networkMembership(message))
        do { try pump() } catch { close(reason: String(describing: error)); throw error }
    }
    public func sendClipboardCollections(_ message: ClipboardCollectionSyncMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        try enqueue(session.clipboardCollections(message))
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
    /// The initiator opens one bounded stream per file. The header is checked
    /// against this exact authenticated binding before any socket work.
    public func openDataStream(_ header: MainDataStreamHeader) throws -> UInt32 {
        guard !isStopped, let session, isActive else { throw ControlProtocolError.notReady }
        guard initiator, session.negotiated.contains([.transfer, .dataStreams]), socket.supportsDataStreams else {
            throw ControlProtocolError.unsupportedCapability
        }
        guard dataStreamIDs.count < Self.maximumDataStreams else { throw TCPMuxError.resourceLimit }
        try session.validateDataStreamBinding(header.binding)
        let id = try socket.openDataStream(header: try header.encoded())
        dataStreamIDs.insert(id)
        return id
    }
    public func sendDataStream(_ bytes: Data, on id: UInt32) throws {
        guard !isStopped, isActive, dataStreamIDs.contains(id) else { throw ControlProtocolError.notReady }
        try socket.enqueueDataStream(bytes, on: id)
    }
    public func consumeDataStream(_ id: UInt32, maximum: Int = TCPFrame.maximumPayload) throws -> Data {
        guard !isStopped, isActive, dataStreamIDs.contains(id) else { throw ControlProtocolError.notReady }
        return try socket.consumeDataStream(id, maximum: maximum)
    }
    public func closeDataStream(_ id: UInt32) {
        guard dataStreamIDs.remove(id) != nil else { return }
        retireDataStream(id)
        try? socket.closeDataStream(id)
    }
    public func sendInputLease(_ message: InputLeaseWireMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        let packet = try session.inputLease(message)
        switch message {
        case let .layoutPreview(_, payload):
            // Don't queue a stream of obsolete positions behind bulk updates.
            // The clear travels in order with the last accepted preview.
            guard payload.isEmpty || pending.isEmpty else { throw ControlProtocolError.backpressure }
            try enqueue(packet)
        case .displayWallpaper, .layoutSync:
            try enqueue(packet)
        default:
            try enqueuePriority(packet)
        }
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

    // MARK: - Audio Control and media

    public func sendAudioControl(_ message: AudioControlMessage) throws {
        guard !isStopped, let session else { throw ControlProtocolError.notReady }
        guard session.negotiated.contains(.audio) else { throw ControlProtocolError.unsupportedCapability }
        synchronizeAudioBinding()
        let now = Self.nowNanos
        expireAudioNegotiation(nowNanos: now)
        switch message.kind {
        case .request:
            try validateOutboundAudioRequest(message, nowNanos: now)
        case .state:
            try validateOutboundAudioState(message, nowNanos: now)
        case .stop:
            try validateOutboundAudioStop(message)
        }
        try enqueue(session.audio(message))
        if message.kind == .stop {
            let closeReason = commitSentAudioStopBeforePump(message)
            do { try pump() } catch { close(reason: String(describing: error)); throw error }
            if let closeReason, !keepAudioOpen, !audioArmed {
                closeAudioChannel(reason: String(describing: closeReason), notify: false)
            }
        } else {
            commitSentAudioControl(message, nowNanos: now)
            do { try pump() } catch { close(reason: String(describing: error)); throw error }
        }
    }

    /// Pre-open only the authenticated transport. No endpoint, grant or media
    /// session exists until the normal Audio Control exchange completes.
    func setAudioStandby(_ enabled: Bool) {
        let standby = enabled && audioAvailable && !isStopped
        guard standby != keepAudioOpen else { return }
        keepAudioOpen = standby
        if standby, shouldOpenAudioChannel {
            // One attempt per enable. Older peers can retire idle streams;
            // never get into an open/reset loop with them. armAudio retries.
            try? openAudioChannel(nowNanos: Self.nowNanos)
        } else if !standby, audioID != nil, !audioArmed {
            closeAudioChannel(reason: "audio-standby-ended", notify: false)
        }
    }

    private var shouldOpenAudioChannel: Bool { audioID == nil && socket.isInitiator }

    private func openAudioChannel(nowNanos: UInt64) throws {
        audioID = try socket.open(.audio, header: Data())
        audioOpenedNanos = nowNanos
        audioFramer.reset()
        audioStatus.channelOpen = true
    }

    /// Arms exactly one direction. Both the local grant and the authenticated
    /// main binding must match; the peer identity comes from TLS, never Hello.
    public func armAudio(_ binding: AudioMediaBinding, nowNanos: UInt64 = AudioMonotonicClock.nowNanos()) throws {
        guard !isStopped, isActive, let session, let control = session.binding, let peer = authenticatedPeer else {
            throw AudioMediaError.notActive
        }
        guard session.negotiated.contains(.audio) else { throw AudioMediaError.notNegotiated }
        synchronizeAudioBinding()
        expireAudioNegotiation(nowNanos: nowNanos)
        guard binding.matches(control: control, peer: peer), binding.control == control else {
            throw AudioMediaError.bindingMismatch
        }
        guard binding.transport == actualAudioTransport else { throw AudioMediaError.transportMismatch }
        let cap = binding.transport == .quic
            ? AudioControlMessage.quicMaximumDatagramBytes
            : AudioControlMessage.tcpMaximumPacketBytes
        guard binding.parameters.maximumPacketBytes <= cap else { throw AudioMediaError.payloadTooLarge }
        guard let approval = approvedMedia[binding.direction],
              approval.localDirection == binding.direction,
              approval.mediaSessionID == binding.mediaSessionID,
              approval.endpoint == binding.endpoint,
              approval.transport == binding.transport,
              approval.parameters == binding.parameters,
              let usage = audioMediaUsage[binding.mediaSessionID],
              usage.approved,
              usage.requestID == approval.requestID,
              usage.localDirection == binding.direction,
              usage.sessionDirection == approval.sessionDirection,
              usage.endpoint == binding.endpoint,
              usage.transport == binding.transport,
              usage.parameters == binding.parameters
        else { throw AudioMediaError.notNegotiated }
        let opposite: AudioDirection = binding.direction == .capture ? .playback : .capture
        if let other = approvedMedia[opposite], other.mediaSessionID == binding.mediaSessionID {
            throw AudioMediaError.duplicateSession
        }
        switch binding.direction {
        case .capture:
            guard audioSend == nil else { throw AudioMediaError.directionBusy }
            guard audioReceive?.mediaSessionID != binding.mediaSessionID else { throw AudioMediaError.duplicateSession }
            audioSend = binding
        case .playback:
            guard audioReceive == nil else { throw AudioMediaError.directionBusy }
            guard audioSend?.mediaSessionID != binding.mediaSessionID else { throw AudioMediaError.duplicateSession }
            audioReceive = binding
        }
        audioArmedNanos = nowNanos
        if shouldOpenAudioChannel {
            do {
                try openAudioChannel(nowNanos: nowNanos)
            } catch TCPMuxError.invalidState {
                // A previous Audio stream may still be waiting for its RESET
                // fence. Keep the binding armed; housekeeping retries inside
                // the same 5 s deadline.
            } catch {
                audioSend = nil
                audioReceive = nil
                audioArmedNanos = nil
                throw AudioMediaError.channelUnavailable
            }
        }
        audioStatus.channelOpen = audioID != nil
        audioStatus.sendArmed = audioSend != nil
        audioStatus.receiveArmed = audioReceive != nil
        audioStatus.lastError = nil
    }

    /// A standby stream keeps its framing across grants. Late packets are
    /// discarded by media session ID, even after a rapid stop and restart.
    public func disarmAudio(direction: AudioDirection, reason: AudioClosureReason = .manualStop) {
        disarmAudio(direction: direction, reason: reason, closeChannelIfIdle: true)
    }

    private func disarmAudio(direction: AudioDirection, reason: AudioClosureReason, closeChannelIfIdle: Bool) {
        switch direction {
        case .capture:
            audioSend = nil
            audioQueue.removeAll()
            audioQueueBytes = 0
        case .playback:
            audioReceive = nil
        }
        audioStatus.sendArmed = audioSend != nil
        audioStatus.receiveArmed = audioReceive != nil
        audioStatus.queuedPackets = audioQueue.count
        audioStatus.queuedBytes = audioQueueBytes
        guard !audioArmed else { return }
        audioArmedNanos = nil
        if closeChannelIfIdle, !keepAudioOpen {
            closeAudioChannel(reason: String(describing: reason), notify: false)
        }
    }

    /// Enqueues one already encoded AudioPacket. The packet session ID must be
    /// the armed capture session; PCM or arbitrary bytes are rejected by the
    /// structural wire check before they reach the socket.
    public func sendAudio(_ bytes: Data, nowNanos: UInt64 = AudioMonotonicClock.nowNanos()) throws {
        guard !isStopped, isActive, let binding = audioSend, let id = audioID else {
            throw AudioMediaError.channelUnavailable
        }
        guard approvedMedia[binding.direction]?.mediaSessionID == binding.mediaSessionID else {
            throw AudioMediaError.notNegotiated
        }
        let cap = binding.transport == .quic
            ? AudioControlMessage.quicMaximumDatagramBytes
            : AudioControlMessage.tcpMaximumPacketBytes
        let maximum = min(binding.parameters.maximumPacketBytes, cap)
        guard let inspection = AudioMediaWire.inspect(bytes, maximum: maximum),
              inspection.byteCount == bytes.count else { throw AudioMediaError.payloadTooLarge }
        guard inspection.sessionID == binding.mediaSessionID else { throw AudioMediaError.wrongSession }
        let bytes = UInt32(bytes.count).littleEndianData + bytes
        do {
            try socket.enqueue(bytes, on: id)
            audioStatus.sentPackets += 1
        } catch TCPMuxError.backpressure {
            queueAudio(bytes, nowNanos: nowNanos)
        } catch TCPMuxError.invalidState {
            queueAudio(bytes, nowNanos: nowNanos)
        } catch {
            throw AudioMediaError.channelUnavailable
        }
    }

    public func close(reason: String = "local close") {
        guard !isStopped else { return }
        isStopped = true
        session?.close()
        decoder.close(); inputDecoder.close(); motionDecoder.close()
        inputPending.removeAll(); motionPending.removeAll(); inputPendingBytes = 0
        pending.removeAll()
        priorityPending.removeAll()
        dataStreamIDs.removeAll()
        retiredDataStreamIDs.removeAll()
        retiredDataOrder.removeAll()
        pendingBytes = 0
        priorityPendingBytes = 0
        audioID = nil
        audioOpenedNanos = nil
        audioArmedNanos = nil
        audioSend = nil
        audioReceive = nil
        resetAudioNegotiation()
        audioQueue.removeAll()
        audioQueueBytes = 0
        audioFramer.reset()
        audioStatus.channelOpen = false
        audioStatus.sendArmed = false
        audioStatus.receiveArmed = false
        audioStatus.queuedPackets = 0
        audioStatus.queuedBytes = 0
        timer?.cancel()
        timer = nil
        socket.stop()
        onClosed(reason)
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    private static var nowNanos: UInt64 { DispatchTime.now().uptimeNanoseconds }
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
            if channel == .data, header.starts(with: RemoteViewPacket.magic) {
                guard !initiator, session?.negotiated.contains(.remoteView) == true, let binding,
                      socket.supportsDataStreams, viewID == nil, header == RemoteViewPacket.header(binding) else {
                    retireDataStream(id); try? socket.closeDataStream(id); return
                }
                viewID = id
                onViewReady()
                return
            }
            if channel == .data {
                // Only the main initiator creates file streams. A peer-opened
                // data stream is isolated here; the main session and input
                // stay up even if the peer violates that rule.
                guard !initiator, let session, session.binding != nil,
                      session.negotiated.contains([.transfer, .dataStreams]),
                      socket.supportsDataStreams,
                      dataStreamIDs.count < Self.maximumDataStreams,
                      !dataStreamIDs.contains(id) else {
                    retireDataStream(id)
                    try? socket.closeDataStream(id)
                    return
                }
                let parsed: MainDataStreamHeader
                do { parsed = try MainDataStreamHeader.decode(header) }
                catch { retireDataStream(id); try? socket.closeDataStream(id); return }
                do {
                    try session.validateDataStreamHeader(parsed.binding)
                    dataStreamIDs.insert(id)
                    try onDataStream(.opened(id: id, header: parsed))
                } catch {
                    retireDataStream(id)
                    try? socket.closeDataStream(id)
                }
            } else if channel == .control {
                guard !initiator, header.isEmpty else { throw ControlProtocolError.unexpectedStream }
                guard controlID == nil else { throw ControlProtocolError.unexpectedStream }
                controlID = id
            } else if channel == .audio {
                guard !initiator, header.isEmpty else { throw ControlProtocolError.unexpectedStream }
                // Media is optional. A stray or premature OPEN closes only that
                // logical channel, never the authenticated main session.
                guard session?.negotiated.contains(.audio) == true, audioID == nil else {
                    try? socket.closeChannel(id)
                    return
                }
                audioID = id
                audioOpenedNanos = Self.nowNanos
                audioFramer.reset()
                audioStatus.channelOpen = true
            } else {
                guard !initiator, header.isEmpty else { throw ControlProtocolError.unexpectedStream }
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
            if id == viewID { do { try onViewReadable() } catch { closeView() }; return }
            if id == inputControlID || id == motionID { try receiveInput(on: id); return }
            if id == audioID { receiveAudio(); return }
            if dataStreamIDs.contains(id) {
                do { try onDataStream(.readable(id: id)) }
                catch {
                    retireDataStream(id)
                    try? socket.closeDataStream(id)
                }
                return
            }
            if retiredDataStreamIDs.contains(id) { return }
            // A transport callback can outlive a retired optional stream and
            // its bounded tombstone cache. Only known live Control/Input IDs
            // may affect the main session; an unknown readable is stale.
            guard id == controlID else { return }
            let bytes = try socket.consume(id, maximum: TCPFrame.maximumPayload)
            let bodies = try decoder.append(bytes, now: Self.now)
            peakReassemblyBytes = max(peakReassemblyBytes, decoder.bufferedBytes, bodies.map(\.count).max() ?? 0)
            for body in bodies {
                if isStopped { return }
                guard let effects = try session?.receiveWire(body, now: Self.now) else { throw ControlProtocolError.notReady }
                if effects.receivedPong { receivedPongs += 1 }
                if let ignoredTag = effects.ignoredBusinessTag {
                    DFLog.warning("control", "ignored unsupported or unknown business control tag=\(ignoredTag)")
                }
                try apply(effects)
            }
        case .accepted, .writable: try pump()
        case let .rejected(id, _), let .remoteFinished(id), let .reset(id, _), let .closed(id):
            if id == viewID { closeView(); return }
            if id == audioID {
                audioChannelFailed("audio-channel-remote-closed")
                return
            }
            if dataStreamIDs.remove(id) != nil {
                retireDataStream(id)
                let reason: MainDataStreamCloseReason = {
                    switch event {
                    case .reset: return .reset
                    default: return .remote
                    }
                }()
                try? onDataStream(.closed(id: id, reason: reason))
                try? socket.closeDataStream(id)
                return
            }
            if retiredDataStreamIDs.contains(id) { return }
            // A cancelled/closed audio stream can emit a delayed tombstone
            // after audioID was cleared. Unknown IDs are not Control/Input and
            // must not be able to tear down the authenticated session.
            if id != controlID, id != inputControlID, id != motionID { return }
            throw ControlProtocolError.unexpectedStream
        }
    }
    private func apply(_ effects: ControlEffects) throws {
        for message in effects.outbound { try enqueuePriority(message) }
        try pump()
        if effects.activated { try onActive() }
        if let bytes = effects.delivered { deliveredMessages += 1; try onDeliveryProbe(bytes) }
        if let message = effects.clipboard {
            do { try onClipboard(message) }
            catch { DFLog.warning("control", "isolated clipboard callback failure: \(error)") }
        }
        if let message = effects.transfer {
            do { try onTransfer(message) }
            catch { DFLog.warning("control", "isolated transfer callback failure: \(error)") }
        }
        if let message = effects.mouseProfile {
            do { try onMouseProfile(message) }
            catch { DFLog.warning("control", "isolated mouseProfile callback failure: \(error)") }
        }
        if let message = effects.workflow {
            do { try onWorkflow(message) }
            catch { DFLog.warning("control", "isolated workflow callback failure: \(error)") }
        }
        if let message = effects.workflowRemote {
            do { try onWorkflowRemote(message) }
            catch { DFLog.warning("control", "isolated workflowRemote callback failure: \(error)") }
        }
        if let message = effects.update { onUpdate(message) }
        if let ad = effects.routeEndpoints { onRouteEndpoints(ad) }
        if let value = effects.peerRTT { onPeerRTT(value) }
        if let sound = effects.systemSound { onSystemSound(sound) }
        if effects.groupPause { onGroupPause() }
        if let action = effects.screenAction { onScreenAction(action) }
        if let message = effects.networkMembership { onNetworkMembership(message) }
        if let message = effects.clipboardCollections { onClipboardCollections(message) }
        if let message = effects.audio {
            synchronizeAudioBinding()
            let now = Self.nowNanos
            expireAudioNegotiation(nowNanos: now)
            if admitInboundAudioControl(message, nowNanos: now) {
                onAudio(message)
            } else {
                audioStatus.droppedControlMessages += 1
            }
        }
        if let message = effects.bulk {
            do { try onBulk(message) }
            catch { DFLog.warning("control", "isolated bulk callback failure: \(error)") }
        }
        if let message = effects.inputLease {
            // A transient overlay neither opens input streams nor owns a lease.
            if case .layoutPreview = message {
                do { try onInputLease(message) }
                catch { DFLog.warning("control", "ignored unavailable layout preview") }
                return
            }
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
        peakOutboundBytes = max(peakOutboundBytes, pendingBytes + priorityPendingBytes)
    }

    private func enqueuePriority(_ message: ControlMessage) throws {
        let packet = try message.framed(maximum: session?.sendMaximum ?? ControlMessage.minimumReceiveMaximum)
        guard priorityPending.count < 32, priorityPendingBytes + packet.count <= Self.outboundLimit else { throw ControlProtocolError.backpressure }
        priorityPending.append(Pending(bytes: packet))
        priorityPendingBytes += packet.count
        peakOutboundBytes = max(peakOutboundBytes, pendingBytes + priorityPendingBytes)
    }
    private var actualAudioTransport: AudioTransportKind { .tcp }

    private func retireDataStream(_ id: UInt32) {
        dataStreamIDs.remove(id)
        guard retiredDataStreamIDs.insert(id).inserted else { return }
        retiredDataOrder.append(id)
        if retiredDataOrder.count > 128 {
            retiredDataStreamIDs.remove(retiredDataOrder.removeFirst())
        }
    }

    private func synchronizeAudioBinding() {
        guard let control = session?.binding else { return }
        guard audioBinding != control else { return }
        if audioBinding != nil {
            keepAudioOpen = false
            closeAudioChannel(reason: "audio-main-binding-changed", notify: true)
        }
        resetAudioNegotiation()
        audioBinding = control
    }

    private func resetAudioNegotiation() {
        audioBinding = nil
        audioOutboundRequests.removeAll()
        audioInboundRequests.removeAll()
        audioAnsweredOutbound.removeAll()
        audioAnsweredInbound.removeAll()
        audioMediaUsage.removeAll()
        audioMediaOrder.removeAll()
        approvedMedia.removeAll()
    }

    private func expireAudioNegotiation(nowNanos: UInt64) {
        audioOutboundRequests = audioOutboundRequests.filter {
            nowNanos >= $0.value.sentAtNanos &&
                nowNanos - $0.value.sentAtNanos < Self.audioRequestTimeoutNanos
        }
        audioInboundRequests = audioInboundRequests.filter {
            nowNanos >= $0.value.receivedAtNanos &&
                nowNanos - $0.value.receivedAtNanos < Self.audioRequestTimeoutNanos
        }
        audioAnsweredOutbound = audioAnsweredOutbound.filter {
            nowNanos >= $0.value.atNanos &&
                nowNanos - $0.value.atNanos < Self.audioAnsweredRetentionNanos
        }
        audioAnsweredInbound = audioAnsweredInbound.filter {
            nowNanos >= $0.value.atNanos &&
                nowNanos - $0.value.atNanos < Self.audioAnsweredRetentionNanos
        }
        audioMediaOrder.removeAll { audioMediaUsage[$0] == nil }
    }

    private func pruneAudioAnswered() {
        if audioAnsweredOutbound.count > Self.maximumPendingAudioRequests {
            let ordered = audioAnsweredOutbound.sorted { $0.value.atNanos < $1.value.atNanos }
            for (id, _) in ordered.prefix(audioAnsweredOutbound.count - Self.maximumPendingAudioRequests) {
                audioAnsweredOutbound.removeValue(forKey: id)
            }
        }
        if audioAnsweredInbound.count > Self.maximumPendingAudioRequests {
            let ordered = audioAnsweredInbound.sorted { $0.value.atNanos < $1.value.atNanos }
            for (id, _) in ordered.prefix(audioAnsweredInbound.count - Self.maximumPendingAudioRequests) {
                audioAnsweredInbound.removeValue(forKey: id)
            }
        }
    }

    private func opposite(_ direction: AudioDirection) -> AudioDirection {
        direction == .capture ? .playback : .capture
    }

    private func audioUsage(
        _ request: AudioControlMessage,
        localDirection: AudioDirection
    ) -> AudioMediaUsage? {
        guard request.kind == .request, let parameters = request.parameters else { return nil }
        return AudioMediaUsage(
            requestID: request.requestID,
            sessionDirection: request.direction,
            localDirection: localDirection,
            endpoint: request.endpoint,
            transport: request.transport,
            mediaSessionID: request.mediaSessionID,
            parameters: parameters,
            approved: false,
            everApproved: false
        )
    }

    private func sameMediaIdentity(_ lhs: AudioMediaUsage, _ rhs: AudioMediaUsage) -> Bool {
        lhs.requestID == rhs.requestID &&
            lhs.sessionDirection == rhs.sessionDirection &&
            lhs.localDirection == rhs.localDirection &&
            lhs.endpoint == rhs.endpoint &&
            lhs.transport == rhs.transport &&
            lhs.mediaSessionID == rhs.mediaSessionID &&
            lhs.parameters == rhs.parameters
    }

    private func isPendingAudioMedia(_ id: AudioSessionID) -> Bool {
        audioOutboundRequests.values.contains { $0.message.mediaSessionID == id } ||
            audioInboundRequests.values.contains { $0.message.mediaSessionID == id }
    }

    private func canReserveAudioMedia(_ id: AudioSessionID) -> Bool {
        audioMediaUsage[id] != nil || audioMediaUsage.count < Self.maximumAudioMediaIDs
    }

    /// Retired IDs remain spent for this entire main binding. At capacity a
    /// fresh main handshake is required; eviction must not reopen replay IDs.
    private func reserveAudioMedia(_ usage: AudioMediaUsage) {
        if let existing = audioMediaUsage[usage.mediaSessionID] {
            guard sameMediaIdentity(existing, usage) else { return }
            if usage.approved {
                var updated = existing
                updated.approved = true
                updated.everApproved = true
                audioMediaUsage[usage.mediaSessionID] = updated
            }
            return
        }
        guard audioMediaUsage.count < Self.maximumAudioMediaIDs else {
            audioStatus.lastError = "audio-media-capacity-reconnect-required"
            return
        }
        audioMediaUsage[usage.mediaSessionID] = usage
        audioMediaOrder.append(usage.mediaSessionID)
    }

    private func approveAudioMedia(_ usage: AudioMediaUsage) {
        var approved = usage
        approved.approved = true
        approved.everApproved = true
        reserveAudioMedia(approved)
    }

    private func approval(from usage: AudioMediaUsage) -> AudioApproval {
        AudioApproval(
            requestID: usage.requestID,
            sessionDirection: usage.sessionDirection,
            localDirection: usage.localDirection,
            endpoint: usage.endpoint,
            transport: usage.transport,
            mediaSessionID: usage.mediaSessionID,
            parameters: usage.parameters
        )
    }

    private func audioRequestMatches(_ message: AudioControlMessage, _ request: AudioControlMessage) -> Bool {
        message.requestID == request.requestID &&
            message.direction == request.direction &&
            message.endpoint == request.endpoint &&
            message.transport == request.transport &&
            message.mediaSessionID == request.mediaSessionID
    }

    private func validateOutboundAudioRequest(_ message: AudioControlMessage, nowNanos: UInt64) throws {
        guard let usage = audioUsage(message, localDirection: message.direction) else {
            throw AudioControlError.malformed
        }
        guard message.transport == actualAudioTransport else { throw AudioMediaError.transportMismatch }
        if let pending = audioOutboundRequests[message.requestID] {
            guard pending.message == message else { throw AudioControlError.duplicateContent }
            return
        }
        if audioAnsweredOutbound[message.requestID] != nil { throw AudioControlError.duplicateRequest }
        guard !audioOutboundRequests.values.contains(where: { $0.message.direction == message.direction }) else {
            throw AudioControlError.directionBusy
        }
        guard audioOutboundRequests.count < Self.maximumPendingAudioRequests else {
            throw AudioControlError.directionBusy
        }
        if let existing = approvedMedia[message.direction],
           existing.mediaSessionID != message.mediaSessionID {
            throw AudioControlError.directionBusy
        }
        if let existing = audioMediaUsage[message.mediaSessionID] {
            guard sameMediaIdentity(existing, usage) else { throw AudioControlError.duplicateSession }
            if existing.everApproved && !existing.approved {
                throw AudioControlError.duplicateSession
            }
        } else if !canReserveAudioMedia(message.mediaSessionID) {
            throw AudioControlError.sessionCapacity
        }
        if let other = approvedMedia[opposite(message.direction)],
           other.mediaSessionID == message.mediaSessionID {
            throw AudioControlError.duplicateSession
        }
        if audioInboundRequests.values.contains(where: { $0.message.mediaSessionID == message.mediaSessionID }) {
            throw AudioControlError.duplicateSession
        }
    }

    private func validateOutboundAudioState(_ message: AudioControlMessage, nowNanos: UInt64) throws {
        if let answered = audioAnsweredInbound[message.requestID] {
            guard answered.response == message else { throw AudioControlError.malformedState }
            return
        }
        guard let pending = audioInboundRequests[message.requestID] else {
            throw AudioControlError.requestNotFound
        }
        guard nowNanos >= pending.receivedAtNanos,
              nowNanos - pending.receivedAtNanos < Self.audioRequestTimeoutNanos else {
            audioInboundRequests.removeValue(forKey: message.requestID)
            throw AudioControlError.requestTimeout
        }
        let request = pending.message
        guard audioRequestMatches(message, request) else { throw AudioControlError.malformedState }
        if message.accepted {
            guard message.parameters == request.parameters else { throw AudioControlError.malformedState }
            guard message.transport == actualAudioTransport else {
                throw AudioMediaError.transportMismatch
            }
            guard let usage = audioUsage(request, localDirection: opposite(request.direction)) else {
                throw AudioControlError.malformed
            }
            if let existing = approvedMedia[usage.localDirection],
               existing.requestID != request.requestID {
                throw AudioControlError.directionBusy
            }
            if let other = approvedMedia[opposite(usage.localDirection)],
               other.mediaSessionID == request.mediaSessionID {
                throw AudioControlError.duplicateSession
            }
            if let existing = audioMediaUsage[request.mediaSessionID] {
                guard sameMediaIdentity(existing, usage) else { throw AudioControlError.duplicateSession }
                if existing.everApproved && !existing.approved {
                    throw AudioControlError.duplicateSession
                }
            } else if !canReserveAudioMedia(request.mediaSessionID) {
                throw AudioControlError.sessionCapacity
            }
        } else {
            guard message.parameters == nil, message.reason != .none else {
                throw AudioControlError.malformedState
            }
        }
    }

    private func validateOutboundAudioStop(_ message: AudioControlMessage) throws {
        guard let usage = audioMediaUsage[message.mediaSessionID] else { return }
        guard usage.requestID == message.requestID,
              usage.sessionDirection == message.direction,
              usage.endpoint == message.endpoint,
              usage.transport == message.transport else {
            throw AudioControlError.malformedState
        }
    }

    private func commitSentAudioStopBeforePump(_ message: AudioControlMessage) -> AudioClosureReason? {
        guard let usage = audioMediaUsage[message.mediaSessionID],
              usage.requestID == message.requestID,
              usage.sessionDirection == message.direction,
              usage.endpoint == message.endpoint,
              usage.transport == message.transport else { return nil }
        clearAudioApproval(mediaSessionID: message.mediaSessionID, sessionDirection: message.direction)
        audioOutboundRequests.removeValue(forKey: usage.requestID)
        audioInboundRequests.removeValue(forKey: usage.requestID)
        let reason = closureReason(for: message.reason)
        disarmAudio(direction: usage.localDirection, reason: reason, closeChannelIfIdle: false)
        return reason
    }

    private func commitSentAudioControl(_ message: AudioControlMessage, nowNanos: UInt64) {
        switch message.kind {
        case .request:
            guard let usage = audioUsage(message, localDirection: message.direction) else { return }
            reserveAudioMedia(usage)
            audioOutboundRequests[message.requestID] = AudioOutboundRequest(
                message: message,
                sentAtNanos: nowNanos
            )
            audioAnsweredOutbound.removeValue(forKey: message.requestID)
        case .state:
            guard let pending = audioInboundRequests.removeValue(forKey: message.requestID) else { return }
            audioAnsweredInbound[message.requestID] = AudioAnsweredExchange(
                request: pending.message,
                response: message,
                atNanos: nowNanos
            )
            if message.accepted {
                guard let usage = audioUsage(
                    pending.message,
                    localDirection: opposite(pending.message.direction)
                ) else { return }
                approveAudioMedia(usage)
                approvedMedia[usage.localDirection] = approval(from: usage)
            }
            pruneAudioAnswered()
        case .stop:
            guard let usage = audioMediaUsage[message.mediaSessionID],
                  usage.requestID == message.requestID,
                  usage.sessionDirection == message.direction,
                  usage.endpoint == message.endpoint,
                  usage.transport == message.transport else { return }
            clearAudioApproval(mediaSessionID: message.mediaSessionID, sessionDirection: message.direction)
            audioOutboundRequests.removeValue(forKey: usage.requestID)
            audioInboundRequests.removeValue(forKey: usage.requestID)
            disarmAudio(direction: usage.localDirection, reason: closureReason(for: message.reason))
        }
    }

    private func admitInboundAudioControl(_ message: AudioControlMessage, nowNanos: UInt64) -> Bool {
        switch message.kind {
        case .request:
            return admitInboundAudioRequest(message, nowNanos: nowNanos)
        case .state:
            return admitInboundAudioState(message, nowNanos: nowNanos)
        case .stop:
            return admitInboundAudioStop(message)
        }
    }

    private func admitInboundAudioRequest(_ message: AudioControlMessage, nowNanos: UInt64) -> Bool {
        guard let usage = audioUsage(message, localDirection: opposite(message.direction)) else {
            return false
        }
        if let pending = audioInboundRequests[message.requestID] {
            guard pending.message == message else {
                audioStatus.lastError = "audio-duplicate-request-content"
                return false
            }
            if nowNanos >= pending.receivedAtNanos,
               nowNanos - pending.receivedAtNanos < Self.audioRequestTimeoutNanos {
                return true
            }
            audioInboundRequests[message.requestID] = AudioInboundRequest(
                message: message,
                receivedAtNanos: nowNanos
            )
            return true
        }
        if let answered = audioAnsweredInbound[message.requestID] {
            return answered.request == message
        }
        if let existing = audioMediaUsage[message.mediaSessionID] {
            guard sameMediaIdentity(existing, usage) else {
                audioStatus.lastError = "audio-media-id-reused"
                return false
            }
            if existing.everApproved && !existing.approved {
                audioStatus.lastError = "audio-media-id-reused"
                return false
            }
        } else if !canReserveAudioMedia(message.mediaSessionID) {
            audioStatus.lastError = "audio-media-capacity"
            return false
        }
        if audioOutboundRequests.values.contains(where: { $0.message.mediaSessionID == message.mediaSessionID }) {
            audioStatus.lastError = "audio-media-id-collision"
            return false
        }
        if let other = approvedMedia[opposite(usage.localDirection)],
           other.mediaSessionID == message.mediaSessionID {
            audioStatus.lastError = "audio-media-id-reused"
            return false
        }
        if audioInboundRequests.count >= Self.maximumPendingAudioRequests {
            audioInboundRequests = audioInboundRequests.filter {
                nowNanos >= $0.value.receivedAtNanos &&
                    nowNanos - $0.value.receivedAtNanos < Self.audioRequestTimeoutNanos
            }
            if audioInboundRequests.count >= Self.maximumPendingAudioRequests,
               let oldest = audioInboundRequests.min(by: { $0.value.receivedAtNanos < $1.value.receivedAtNanos }) {
                audioInboundRequests.removeValue(forKey: oldest.key)
            }
        }
        audioInboundRequests[message.requestID] = AudioInboundRequest(
            message: message,
            receivedAtNanos: nowNanos
        )
        reserveAudioMedia(usage)
        return true
    }

    private func admitInboundAudioState(_ message: AudioControlMessage, nowNanos: UInt64) -> Bool {
        guard audioAnsweredOutbound[message.requestID] == nil else { return false }
        guard let pending = audioOutboundRequests[message.requestID] else {
            audioStatus.lastError = "audio-state-unrequested"
            return false
        }
        guard nowNanos >= pending.sentAtNanos,
              nowNanos - pending.sentAtNanos < Self.audioRequestTimeoutNanos else {
            audioOutboundRequests.removeValue(forKey: message.requestID)
            audioStatus.lastError = "audio-state-timeout"
            return false
        }
        let request = pending.message
        guard message.transport == actualAudioTransport,
              audioRequestMatches(message, request) else {
            audioOutboundRequests.removeValue(forKey: message.requestID)
            audioStatus.lastError = "audio-state-mismatch"
            return false
        }
        if message.accepted {
            guard message.parameters == request.parameters,
                  let usage = audioUsage(request, localDirection: request.direction) else {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-state-parameters"
                return false
            }
            if let existing = approvedMedia[request.direction],
               existing.mediaSessionID != request.mediaSessionID {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-direction-busy"
                return false
            }
            if let other = approvedMedia[opposite(request.direction)],
               other.mediaSessionID == request.mediaSessionID {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-session-reused"
                return false
            }
            guard let media = audioMediaUsage[request.mediaSessionID],
                  sameMediaIdentity(media, usage) else {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-media-unknown"
                return false
            }
            guard !(media.everApproved && !media.approved) else {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-media-id-reused"
                return false
            }
            approveAudioMedia(usage)
            approvedMedia[request.direction] = approval(from: usage)
        } else {
            guard message.parameters == nil, message.reason != .none else {
                audioOutboundRequests.removeValue(forKey: message.requestID)
                audioStatus.lastError = "audio-state-flags"
                return false
            }
        }
        audioOutboundRequests.removeValue(forKey: message.requestID)
        audioAnsweredOutbound[message.requestID] = AudioAnsweredExchange(
            request: request,
            response: message,
            atNanos: nowNanos
        )
        pruneAudioAnswered()
        return true
    }

    private func admitInboundAudioStop(_ message: AudioControlMessage) -> Bool {
        guard message.transport == actualAudioTransport,
              let usage = audioMediaUsage[message.mediaSessionID],
              usage.requestID == message.requestID,
              usage.sessionDirection == message.direction,
              usage.endpoint == message.endpoint,
              usage.transport == message.transport else {
            audioStatus.lastError = "audio-stop-mismatch"
            return false
        }
        clearAudioApproval(mediaSessionID: message.mediaSessionID, sessionDirection: message.direction)
        audioOutboundRequests.removeValue(forKey: usage.requestID)
        audioInboundRequests.removeValue(forKey: usage.requestID)
        disarmAudio(direction: usage.localDirection, reason: closureReason(for: message.reason))
        return true
    }

    private func clearAudioApproval(mediaSessionID: AudioSessionID, sessionDirection: AudioDirection) {
        for direction in AudioDirection.allCases {
            guard let approval = approvedMedia[direction],
                  approval.mediaSessionID == mediaSessionID,
                  approval.sessionDirection == sessionDirection else { continue }
            approvedMedia.removeValue(forKey: direction)
            if var usage = audioMediaUsage[mediaSessionID] {
                usage.approved = false
                audioMediaUsage[mediaSessionID] = usage
            }
        }
    }

    private func closureReason(for reason: AudioControlReason) -> AudioClosureReason {
        switch reason {
        case .timeout, .mediaStalled, .transportLost:
            return .transportLost
        case .replaced, .sessionIDReused:
            return .replaced
        case .authorizationRevoked, .featureDisabled, .peerNotTrusted:
            return .authorizationRevoked
        case .protocolViolation, .bindingMismatch, .parametersUnsupported:
            return .protocolViolation
        default:
            return .manualStop
        }
    }

    private func receiveAudio() {
        // Drain even while the owner is not active or the direction is not
        // armed. Leaving bytes in the flow makes the transport backpressure or
        // tear down the media channel for an early packet.
        guard !isStopped, let id = audioID else { return }
        do {
            // A DATA frame / stream read can carry several small framed
            // packets; consume the whole chunk so none is stranded.
            let bytes = try socket.consume(id, maximum: TCPFrame.maximumPayload)
            guard !bytes.isEmpty else { return }
            let frames: [Data]
            do {
                frames = try audioFramer.append(bytes)
            } catch {
                audioStatus.framingFailures += 1
                audioChannelFailed("audio-framer-\(error)")
                return
            }
            guard audioReceive != nil else {
                audioStatus.droppedPackets += frames.count
                return
            }
            for frame in frames { deliverAudio(frame) }
        } catch {
            // Reading a broken media channel never escalates to Control/Input.
            audioStatus.droppedPackets += 1
        }
    }
    private func deliverAudio(_ bytes: Data) {
        guard let receive = audioReceive else {
            audioStatus.droppedPackets += 1
            return
        }
        let cap = receive.transport == .quic
            ? AudioControlMessage.quicMaximumDatagramBytes
            : AudioControlMessage.tcpMaximumPacketBytes
        let maximum = min(receive.parameters.maximumPacketBytes, cap)
        guard let inspection = AudioMediaWire.inspect(bytes, maximum: maximum) else {
            audioStatus.malformedFrames += 1
            audioStatus.droppedPackets += 1
            return
        }
        guard inspection.sessionID == receive.mediaSessionID else {
            audioStatus.droppedPackets += 1
            return
        }
        audioStatus.receivedPackets += 1
        onAudioPacket(bytes, Self.nowNanos)
    }
    private func queueAudio(_ bytes: Data, nowNanos: UInt64) {
        while audioQueue.count >= Self.audioQueuePackets || audioQueueBytes + bytes.count > Self.audioQueueBytes {
            guard !audioQueue.isEmpty else { return }
            let dropped = audioQueue.removeFirst()
            audioQueueBytes -= dropped.bytes.count
            audioStatus.droppedPackets += 1
        }
        audioQueue.append(AudioQueuedPacket(bytes: bytes, enqueuedNanos: nowNanos))
        audioQueueBytes += bytes.count
        audioStatus.queuedPackets = audioQueue.count
        audioStatus.queuedBytes = audioQueueBytes
    }
    private func flushAudio(nowNanos: UInt64) {
        guard let id = audioID, let binding = audioSend else {
            if !audioQueue.isEmpty {
                audioQueue.removeAll()
                audioQueueBytes = 0
            }
            audioStatus.queuedPackets = 0
            audioStatus.queuedBytes = 0
            return
        }
        while let first = audioQueue.first {
            if nowNanos >= first.enqueuedNanos,
               nowNanos - first.enqueuedNanos > binding.budget.maximumDelayNanos {
                audioQueue.removeFirst()
                audioQueueBytes -= first.bytes.count
                audioStatus.droppedPackets += 1
                continue
            }
            do { try socket.enqueue(first.bytes, on: id) }
            catch TCPMuxError.backpressure { break }
            catch TCPMuxError.invalidState { break }
            catch {
                audioStatus.lastError = "audio-enqueue:\(error)"
                audioQueue.removeAll()
                audioQueueBytes = 0
                break
            }
            audioQueue.removeFirst()
            audioQueueBytes -= first.bytes.count
            audioStatus.sentPackets += 1
        }
        audioStatus.queuedPackets = audioQueue.count
        audioStatus.queuedBytes = audioQueueBytes
    }
    private func audioHousekeeping(nowNanos: UInt64) {
        expireAudioNegotiation(nowNanos: nowNanos)
        flushAudio(nowNanos: nowNanos)
        let armed = audioArmed
        if armed, shouldOpenAudioChannel {
            // Retry next tick until the deadline below expires.
            try? openAudioChannel(nowNanos: nowNanos)
        }
        if let id = audioID, !socket.containsChannel(id) {
            audioChannelFailed("audio-channel-lost")
            return
        }
        if audioID == nil, let armedAt = audioArmedNanos, armed,
           nowNanos >= armedAt, nowNanos - armedAt >= Self.audioChannelDeadlineNanos {
            audioSend = nil
            audioReceive = nil
            audioArmedNanos = nil
            audioStatus.sendArmed = false
            audioStatus.receiveArmed = false
            audioStatus.lastError = "audio-channel-timeout"
            onAudioMediaClosed(.transportLost)
            return
        }
        if audioID != nil, !armed, !keepAudioOpen,
           let opened = audioOpenedNanos, nowNanos >= opened,
           nowNanos - opened >= Self.audioChannelDeadlineNanos {
            closeAudioChannel(reason: "audio-channel-idle", notify: false)
        }
    }
    private func audioChannelFailed(_ reason: String) {
        closeAudioChannel(reason: reason, notify: true)
    }
    private func closeAudioChannel(reason: String, notify: Bool) {
        let hadBinding = audioArmed
        if let id = audioID { try? socket.closeChannel(id) }
        audioID = nil
        audioOpenedNanos = nil
        audioArmedNanos = nil
        audioSend = nil
        audioReceive = nil
        audioQueue.removeAll()
        audioQueueBytes = 0
        audioFramer.reset()
        audioStatus.channelOpen = false
        audioStatus.sendArmed = false
        audioStatus.receiveArmed = false
        audioStatus.queuedPackets = 0
        audioStatus.queuedBytes = 0
        audioStatus.lastError = reason
        if notify, hadBinding { onAudioMediaClosed(.transportLost) }
    }
    private func pump() throws {
        guard !isStopped, let controlID else { return }
        flushAudio(nowNanos: Self.nowNanos)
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
        if !pending.isEmpty, pending[0].offset > 0 {
            while !pending.isEmpty, pending[0].offset > 0 {
                let first = pending[0]
                let end = min(first.offset + TCPFrame.maximumPayload, first.bytes.count)
                do { try socket.enqueue(first.bytes.subdata(in: first.offset..<end), on: controlID) }
                catch TCPMuxError.backpressure { return }
                if end == first.bytes.count { pendingBytes -= first.bytes.count; pending.removeFirst() }
                else { pending[0].offset = end }
            }
        }
        while !priorityPending.isEmpty {
            let first = priorityPending[0]
            let end = min(first.offset + TCPFrame.maximumPayload, first.bytes.count)
            do { try socket.enqueue(first.bytes.subdata(in: first.offset..<end), on: controlID) }
            catch TCPMuxError.backpressure { return }
            if end == first.bytes.count { priorityPendingBytes -= first.bytes.count; priorityPending.removeFirst() }
            else { priorityPending[0].offset = end }
        }
        while !pending.isEmpty {
            let first = pending[0]
            let end = min(first.offset + TCPFrame.maximumPayload, first.bytes.count)
            do { try socket.enqueue(first.bytes.subdata(in: first.offset..<end), on: controlID) }
            catch TCPMuxError.backpressure { return }
            if end == first.bytes.count { pendingBytes -= first.bytes.count; pending.removeFirst() }
            else { pending[0].offset = end }
        }
    }
}
