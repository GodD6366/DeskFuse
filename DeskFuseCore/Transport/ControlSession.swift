import Foundation

public struct ControlSessionOptions: Sendable {
    public let capabilities: ControlCapabilities
    public let required: ControlCapabilities
    public let receiveMaximum: Int
    public init(capabilities: ControlCapabilities = [.heartbeat, .deliveryProbe], required: ControlCapabilities = [.heartbeat],
                receiveMaximum: Int = 256 * 1024) {
        self.capabilities = capabilities; self.required = required; self.receiveMaximum = receiveMaximum
    }
}

public struct ControlEffects: Sendable {
    public var outbound: [ControlMessage] = []
    public var activated = false
    public var delivered: Data?
    public var clipboard: ClipboardWireMessage?
    public var inputLease: InputLeaseWireMessage?
    public var bulk: BulkControlMessage?
    public var transfer: TransferControlMessage?
    public var mouseProfile: MouseProfileWireMessage?
    public var workflow: WorkflowSyncMessage?
    public var workflowRemote: WorkflowRemoteMessage?
    public var audio: AudioControlMessage?
    public var update: UpdateWireMessage?
    public var routeEndpoints: PeerRouteAdvertisement?
    public var networkMembership: NetworkMembershipMessage?
    public var clipboardCollections: ClipboardCollectionSyncMessage?
    public var peerRTT: UInt16?
    public var systemSound: Data?
    public var groupPause = false
    public var screenAction: PeerScreenAction?
    public var receivedPong = false
    /// Non-nil when an optional business frame was safely ignored for forward compatibility
    /// (unknown top-level tag, unrecognized sub-protocol payload, or unnegotiated optional capability).
    public var ignoredBusinessTag: UInt8?
}

/// Single-owner exploratory main-connection state. The adapter must obtain the
/// authenticated pin from THIS connection's TLS metadata, never from Hello.
/// Revocation, EOF, permission loss and callback failures must call close().
public struct ControlSession: Sendable {
    public static let handshakeMilliseconds: UInt64 = 5_000
    public static let heartbeatMilliseconds: UInt64 = 1_000
    public static let pongMilliseconds: UInt64 = 3_000
    public private(set) var binding: ControlBinding?
    public private(set) var windowsRdpPort: UInt16?
    static let layoutPreviewHello = ControlHelloExtension(type: 0x4C50, value: Data([1]))
    private static let layoutPreviewRequirements: ControlCapabilities = [.input, .screenLayoutSync]
    private(set) var layoutPreviewNegotiated = false
    static let downloadRevealHello = ControlHelloExtension(type: 0x5246, value: Data([1]))
    private(set) var downloadRevealNegotiated = false
    static let fileDragHello = ControlHelloExtension(type: 0x4644, value: Data([2]))
    static let concealedHello = ControlHelloExtension(type: 0x4343, value: Data([1]))
    private(set) var fileDragNegotiated = false

    /// Only these exact pre-merge beta Hellos used bit 31 for the same drag payload.
    private static func legacyDragHello(_ extensions: [ControlHelloExtension]) -> Bool {
        if extensions == [PeerScreenAction.hello, soundHello, rttHello, groupPauseHello] { return true }
        let windows = [rttHello, PeerScreenAction.hello, groupPauseHello]
        let base = extensions.last.map { $0.type == 0x5244 && $0.value.count == 2 } == true
            ? extensions.dropLast() : extensions[...]
        return base.elementsEqual(windows) || base.elementsEqual(windows + [soundHello])
    }

    static let groupPauseHello = ControlHelloExtension(type: 0x4750, value: Data([1]))
    static let groupPauseTag: UInt8 = 0x24
    private(set) var groupPauseNegotiated = false
    static let rttHello = ControlHelloExtension(type: 0x4451, value: Data([1]))
    static let rttTag: UInt8 = 0x23
    private(set) var rttNegotiated = false
    static let soundHello = ControlHelloExtension(type: 0x5341, value: Data([1]))
    static let soundTag: UInt8 = 0x22
    private(set) var soundNegotiated = false
    public private(set) var screenActionsNegotiated = false
    public private(set) var negotiated: ControlCapabilities = []
    public private(set) var sendMaximum = ControlMessage.minimumReceiveMaximum
    var receiveMaximum: Int { options.receiveMaximum }
    public private(set) var isClosed = false
    public private(set) var lastRoundTripMilliseconds: UInt64?
    /// Completed ping count, so consumers can tell a fresh RTT from a re-read.
    public private(set) var roundTripSamples: UInt64 = 0
    /// Shorter ping cadence until this time (adaptive Bulk pacing needs fresh RTT).
    private var fastProbeUntil: UInt64 = 0
    private var fastProbeMilliseconds: UInt64 = heartbeatMilliseconds
    public var isActive: Bool { !isClosed && readiness?.isActive == true }
    private let local: DeviceID
    private let peer: DeviceID
    private let trust: TrustedPeer
    private let initiator: Bool
    private let options: ControlSessionOptions
    private var readiness: SessionReadiness?
    private var startTime: UInt64?
    private var helloReceived = false
    private var readyReceived = false
    private var lastNow: UInt64 = 0
    private var lastHeartbeat: UInt64 = 0
    private var pendingPing: (nonce: UInt64, sent: UInt64)?
    private var nextNonce: UInt64 = 1
    private var receivePeriod: UInt64 = 0
    private var receiveCount = 0

    public init(local: DeviceID, authenticatedPeer: DeviceID, trust: TrustedPeer, initiator: Bool,
                options: ControlSessionOptions = .init(), initialBinding: ControlBinding? = nil) throws {
        guard local != authenticatedPeer, authenticatedPeer == trust.deviceID, trust.status == .trusted else { throw PairingError.incomplete }
        guard (ControlMessage.minimumReceiveMaximum...ControlMessage.maximumBodyBytes).contains(options.receiveMaximum),
              options.required.isSubset(of: options.capabilities), options.required.contains(.heartbeat) else { throw ControlProtocolError.incompatible }
        guard initiator || initialBinding == nil else { throw ControlProtocolError.bindingMismatch }
        self.local = local; peer = authenticatedPeer; self.trust = trust; self.initiator = initiator; self.options = options
        binding = initiator ? try initialBinding ?? .fresh() : nil
        if let binding, binding.generation == 0 || binding.generation == .max { throw ControlProtocolError.bindingMismatch }
    }

    public mutating func start(now: UInt64) throws -> ControlEffects {
        guard !isClosed, startTime == nil else { throw ControlProtocolError.unexpectedMessage }
        startTime = now
        lastNow = now
        lastHeartbeat = now
        receivePeriod = now
        return ControlEffects(outbound: initiator ? [.hello(try hello())] : [])
    }

    public mutating func receive(_ message: ControlMessage, now: UInt64) throws -> ControlEffects {
        do {
            try checkTime(now)
            if now - receivePeriod >= 1_000 { receivePeriod = now; receiveCount = 0 }
            receiveCount += 1
            guard receiveCount <= 1_024 else { throw ControlProtocolError.messageFlood }
            switch message {
            case let .hello(remote):
                guard !helloReceived, remote.initiator != initiator else { throw ControlProtocolError.unexpectedMessage }
                guard remote.device == peer else { throw ControlProtocolError.identityChanged }
                guard remote.version == 2, remote.required.isSubset(of: remote.capabilities),
                      options.required.isSubset(of: remote.capabilities), remote.required.isSubset(of: options.capabilities),
                      (ControlMessage.minimumReceiveMaximum...ControlMessage.maximumBodyBytes).contains(remote.receiveMaximum) else {
                    throw ControlProtocolError.incompatible
                }
                guard remote.binding.generation > 0, remote.binding.generation < .max,
                      binding == nil || remote.binding == binding else { throw ControlProtocolError.bindingMismatch }
                windowsRdpPort = remote.windowsRdpPort
                rttNegotiated = options.capabilities.contains(.input) && remote.capabilities.contains(.input)
                    && remote.extensions.contains(Self.rttHello)
                soundNegotiated = options.capabilities.contains(.input) && remote.capabilities.contains(.input)
                    && min(remote.receiveMaximum, options.receiveMaximum) >= 1946 && remote.extensions.contains(Self.soundHello)
                groupPauseNegotiated = options.capabilities.contains([.input, .inputEnvironment])
                    && remote.capabilities.contains([.input, .inputEnvironment]) && remote.extensions.contains(Self.groupPauseHello)
                screenActionsNegotiated = options.capabilities.contains(.input) &&
                    remote.capabilities.contains(.input) && remote.extensions.contains(PeerScreenAction.hello)
                binding = remote.binding
                negotiated = options.capabilities.intersection(remote.capabilities)
                downloadRevealNegotiated = negotiated.contains([.transfer, .bulk]) &&
                    remote.extensions.contains(Self.downloadRevealHello)
                layoutPreviewNegotiated = negotiated.contains(Self.layoutPreviewRequirements) &&
                    remote.extensions.contains(Self.layoutPreviewHello)
                fileDragNegotiated = negotiated.contains(.fileDragRequirements) &&
                    (remote.extensions.contains(Self.fileDragHello) ||
                     (negotiated.contains(.clipboardConcealed) && Self.legacyDragHello(remote.extensions)))
                // The first beta used bit 31 for drag. The released clipboard protocol
                // predates these extensions and advertises at most the Windows RDP port.
                if negotiated.contains(.clipboardConcealed), !remote.extensions.contains(Self.concealedHello),
                   !remote.extensions.allSatisfy({ $0.type == 0x5244 && $0.value.count == 2 }) {
                    negotiated.remove(.clipboardConcealed)
                    guard !options.required.union(remote.required).contains(.clipboardConcealed) else {
                        throw ControlProtocolError.incompatible
                    }
                }
                sendMaximum = remote.receiveMaximum
                helloReceived = true
                readiness = try SessionReadiness(peer: peer, localTrust: trust, sessionID: remote.binding.sessionID, generation: remote.binding.generation)
                var outbound: [ControlMessage] = initiator ? [] : [.hello(try hello())]
                outbound.append(.ready(remote.binding, trusted: true))
                try readiness?.markLocalReady()
                return ControlEffects(outbound: outbound)
            case let .ready(remote, trusted):
                guard helloReceived, !readyReceived, let binding, remote == binding else { throw ControlProtocolError.bindingMismatch }
                let authenticated = peer
                try readiness?.receiveReady(authenticatedPeer: authenticated, sessionID: remote.sessionID, generation: remote.generation, trusted: trusted)
                readyReceived = true
                lastHeartbeat = now
                return ControlEffects(activated: isActive)
            case let .ping(remote, nonce):
                try requireActive(remote)
                guard nonce > 0 else { throw ControlProtocolError.malformed }
                return ControlEffects(outbound: [.pong(remote, nonce)])
            case let .pong(remote, nonce):
                try requireActive(remote)
                guard let ping = pendingPing, ping.nonce == nonce else { throw ControlProtocolError.unexpectedMessage }
                lastRoundTripMilliseconds = now - ping.sent
                roundTripSamples += 1
                pendingPing = nil
                return ControlEffects(receivedPong: true)
            case let .deliveryProbe(remote, bytes):
                try requireActive(remote)
                guard negotiated.contains(.deliveryProbe) else { throw ControlProtocolError.unsupportedCapability }
                guard bytes.count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(delivered: bytes)
            case let .clipboard(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.clipboard) else { throw ControlProtocolError.unsupportedCapability }
                if case let .offer(offer) = message, offer.concealed, !negotiated.contains(.clipboardConcealed) {
                    throw ControlProtocolError.unsupportedCapability
                }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(clipboard: message)
            case let .inputLease(remote, message):
                try validateInputBinding(remote)
                try validateInputReceipt(message)
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(inputLease: message)
            case let .transfer(remote, message):
                try requireActive(remote)
                guard negotiated.contains([.transfer, .bulk]), try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.unsupportedCapability }
                if message.requiresSharedShelf, !negotiated.contains(.sharedShelf) { throw ControlProtocolError.unsupportedCapability }
                if message.requiresSharedShelfSync, !negotiated.contains(.sharedShelfSync) { throw ControlProtocolError.unsupportedCapability }
                if message.requiresClipboardFiles, !negotiated.contains([.clipboard, .clipboardFiles]) { throw ControlProtocolError.unsupportedCapability }
                if message.requiresFileDrag, !fileDragNegotiated { throw ControlProtocolError.unsupportedCapability }
                if case .revealOffer = message, !downloadRevealNegotiated { throw ControlProtocolError.unsupportedCapability }
                return ControlEffects(transfer: message)
            case let .mouseProfile(remote, message):
                try validateInputBinding(remote)
                guard negotiated.contains(.mouseProfiles) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(mouseProfile: message)
            case let .workflow(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.workflows) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(workflow: message)
            case let .workflowRemote(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.workflowRemote) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(workflowRemote: message)
            case let .audio(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.audio) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(audio: message)
            case let .update(remote, message):
                try requireActive(remote)
                try requireUpdateCapability(for: message)
                guard try message.encoded().count <= options.receiveMaximum - ControlMessage.updateEnvelopeBytes else { throw ControlProtocolError.tooLarge }
                return ControlEffects(update: message)
            case let .routeEndpoints(remote, ad):
                try requireActive(remote)
                guard negotiated.contains(.routeProbe) else { throw ControlProtocolError.unsupportedCapability }
                guard try ad.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(routeEndpoints: ad)
            case let .networkMembership(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.networkMembership) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(networkMembership: message)
            case let .clipboardCollections(remote, message):
                try requireActive(remote)
                guard negotiated.contains(.clipboardCollections) else { throw ControlProtocolError.unsupportedCapability }
                guard try message.encoded().count <= options.receiveMaximum - 25 else { throw ControlProtocolError.tooLarge }
                return ControlEffects(clipboardCollections: message)
            case let .bulk(remote, message):
                try validateBulkBinding(remote)
                return ControlEffects(bulk: message)
            case let .unknown(tag, remote, _):
                try requireActive(remote)
                return ControlEffects(ignoredBusinessTag: tag)
            }
        } catch { close(); throw error }
    }

    /// Forward-compatible wire receive for live connections:
    /// Core frames (Hello/Ready/Ping/Pong) and security boundaries (binding match, active state,
    /// clock monotonicity, rate limit, frame size limit) remain strictly enforced and close the
    /// session on violation. Unknown business tags, unrecognized sub-protocol payloads, and
    /// unnegotiated optional business messages are dropped without tearing down the main link so
    /// heartbeats and LAN update push always stay alive.
    public mutating func receiveWire(_ body: Data, now: UInt64) throws -> ControlEffects {
        guard let tag = body.first, body.count <= options.receiveMaximum else {
            close()
            throw ControlProtocolError.malformed
        }
        if tag <= 4 {
            let message: ControlMessage
            do { message = try ControlMessage.decode(body) }
            catch { close(); throw error }
            return try receive(message, now: now)
        }
        let message: ControlMessage
        do {
            message = try ControlMessage.decodeForwardCompatible(body)
        } catch {
            close()
            throw error
        }
        if case let .unknown(unknownTag, remote, payload) = message {
            // Optional extension tags still go through the common active/binding/rate checks.
            var effects = try receive(.unknown(tag: unknownTag, binding: remote, payload: Data()), now: now)
            if unknownTag == Self.rttTag, rttNegotiated, payload.count == 2 {
                effects.ignoredBusinessTag = nil
                effects.peerRTT = payload.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self)) }
            }
            if unknownTag == Self.soundTag, soundNegotiated, Self.soundValid(payload) {
                effects.ignoredBusinessTag = nil
                effects.systemSound = payload
            }
            if unknownTag == Self.groupPauseTag, groupPauseNegotiated, payload == Data([1]) {
                effects.ignoredBusinessTag = nil
                effects.groupPause = true
            }
            if unknownTag == PeerScreenAction.tag, screenActionsNegotiated, let action = PeerScreenAction(payload: payload) {
                effects.ignoredBusinessTag = nil
                effects.screenAction = action
            }
            return effects
        }
        // Snapshot before validating optional business capability so an unnegotiated optional
        // business message never kills the live ControlSession (and LAN update channel).
        let backup = self
        do {
            return try receive(message, now: now)
        } catch ControlProtocolError.unsupportedCapability {
            self = backup
            // Still enforce time, rate limit, active state, and exact binding match via `.unknown`.
            guard let remote = message.businessBinding else {
                close()
                throw ControlProtocolError.malformed
            }
            return try receive(.unknown(tag: tag, binding: remote, payload: Data()), now: now)
        }
    }

    func rttSample(_ value: UInt16) throws -> ControlMessage {
        guard isActive, let binding, rttNegotiated else { throw ControlProtocolError.notReady }
        return .unknown(tag: Self.rttTag, binding: binding, payload: Data([UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]))
    }

    private static func soundValid(_ payload: Data) -> Bool {
        // Receiver subscription state or 20 ms of 48 kHz mono signed PCM16LE.
        (payload.count == 1 && (payload.first == 0 || payload.first == 1))
            || (payload.count == 1921 && payload.first == 2)
    }

    func systemSound(_ payload: Data) throws -> ControlMessage {
        guard isActive, let binding, soundNegotiated, Self.soundValid(payload) else { throw ControlProtocolError.notReady }
        return .unknown(tag: Self.soundTag, binding: binding, payload: payload)
    }

    func groupPause() throws -> ControlMessage {
        guard isActive, let binding, groupPauseNegotiated else { throw ControlProtocolError.notReady }
        return .unknown(tag: Self.groupPauseTag, binding: binding, payload: Data([1]))
    }

    func screenAction(_ action: PeerScreenAction) throws -> ControlMessage {
        guard isActive, let binding, screenActionsNegotiated else { throw ControlProtocolError.notReady }
        return .unknown(tag: PeerScreenAction.tag, binding: binding, payload: action.payload)
    }

    public func deliveryProbe(_ bytes: Data) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.deliveryProbe) else { throw ControlProtocolError.unsupportedCapability }
        guard bytes.count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .deliveryProbe(binding, bytes)
    }
    public func clipboard(_ message: ClipboardWireMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.clipboard) else { throw ControlProtocolError.unsupportedCapability }
        if case let .offer(offer) = message, offer.concealed, !negotiated.contains(.clipboardConcealed) {
            throw ControlProtocolError.unsupportedCapability
        }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .clipboard(binding, message)
    }

    public func inputLease(_ message: InputLeaseWireMessage) throws -> ControlMessage {
        guard let binding else { throw ControlProtocolError.notReady }
        try validateInputBinding(binding)
        try validateInputReceipt(message)
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .inputLease(binding, message)
    }
    public func validateInputBinding(_ remote: ControlBinding) throws {
        try requireActive(remote)
        guard negotiated.contains(.input) else { throw ControlProtocolError.unsupportedCapability }
    }
    private func validateInputReceipt(_ message: InputLeaseWireMessage) throws {
        if case .applied = message, !negotiated.contains(.inputReceipts) { throw ControlProtocolError.unsupportedCapability }
        if case .requestWallpapers = message, !negotiated.contains([.screenLayoutSync, .wallpaperPull]) {
            throw ControlProtocolError.unsupportedCapability
        }
        switch message {
        case .layoutPreview:
            guard layoutPreviewNegotiated else { throw ControlProtocolError.unsupportedCapability }
        case .controllerPresence, .controllerSelection, .forgetControllerEnvironment:
            guard negotiated.contains([.input, .inputEnvironment]) else {
                throw ControlProtocolError.unsupportedCapability
            }
        default:
            break
        }
    }

    public func transfer(_ message: TransferControlMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains([.transfer, .bulk]) else { throw ControlProtocolError.unsupportedCapability }
        if message.requiresSharedShelf, !negotiated.contains(.sharedShelf) { throw ControlProtocolError.unsupportedCapability }
        if message.requiresSharedShelfSync, !negotiated.contains(.sharedShelfSync) { throw ControlProtocolError.unsupportedCapability }
        if message.requiresClipboardFiles, !negotiated.contains([.clipboard, .clipboardFiles]) { throw ControlProtocolError.unsupportedCapability }
        if message.requiresFileDrag, !fileDragNegotiated { throw ControlProtocolError.unsupportedCapability }
        if case .revealOffer = message, !downloadRevealNegotiated { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .transfer(binding, message)
    }
    public func mouseProfile(_ message: MouseProfileWireMessage) throws -> ControlMessage {
        guard let binding else { throw ControlProtocolError.notReady }
        try validateInputBinding(binding)
        guard negotiated.contains(.mouseProfiles) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .mouseProfile(binding, message)
    }
    public func workflow(_ message: WorkflowSyncMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.workflows) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .workflow(binding, message)
    }
    public func workflowRemote(_ message: WorkflowRemoteMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.workflowRemote) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .workflowRemote(binding, message)
    }
    public func update(_ message: UpdateWireMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        try requireUpdateCapability(for: message)
        guard try message.encoded().count <= sendMaximum - ControlMessage.updateEnvelopeBytes else { throw ControlProtocolError.tooLarge }
        return .update(binding, message)
    }
    public func routeEndpoints(_ ad: PeerRouteAdvertisement) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.routeProbe) else { throw ControlProtocolError.unsupportedCapability }
        guard try ad.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .routeEndpoints(binding, ad)
    }
    public func networkMembership(_ message: NetworkMembershipMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.networkMembership) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .networkMembership(binding, message)
    }
    public func clipboardCollections(_ message: ClipboardCollectionSyncMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.clipboardCollections) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .clipboardCollections(binding, message)
    }
    private func requireUpdateCapability(for message: UpdateWireMessage) throws {
        guard negotiated.contains(.updates) else { throw ControlProtocolError.unsupportedCapability }
        if case .version = message, !negotiated.contains(.updateVersion) {
            throw ControlProtocolError.unsupportedCapability
        }
        if case .offerRequest = message, !negotiated.contains(.updatePull) {
            throw ControlProtocolError.unsupportedCapability
        }
    }
    public func bulk(_ message: BulkControlMessage) throws -> ControlMessage {
        guard let binding else { throw ControlProtocolError.notReady }
        try validateBulkBinding(binding)
        _ = try message.encoded()
        return .bulk(binding, message)
    }
    public func audio(_ message: AudioControlMessage) throws -> ControlMessage {
        guard isActive, let binding else { throw ControlProtocolError.notReady }
        guard negotiated.contains(.audio) else { throw ControlProtocolError.unsupportedCapability }
        guard try message.encoded().count <= sendMaximum - 25 else { throw ControlProtocolError.tooLarge }
        return .audio(binding, message)
    }
    public func validateBulkBinding(_ remote: ControlBinding) throws {
        try requireActive(remote)
        guard negotiated.contains(.bulk) else { throw ControlProtocolError.unsupportedCapability }
    }
    /// A main `.data` stream is only usable after Ready and only for a peer
    /// that negotiated bounded file data streams. The header binding must be
    /// this exact session; the request/manifest checks stay in the file layer.
    public func validateDataStreamBinding(_ remote: ControlBinding) throws {
        try requireActive(remote)
        guard negotiated.contains([.transfer, .dataStreams]) else {
            throw ControlProtocolError.unsupportedCapability
        }
    }
    /// A peer may open its first `.data` stream immediately after Ready. The
    /// local ControlSession can still be finishing its own Ready bookkeeping
    /// for a few turns, so validate the negotiated binding without requiring
    /// `isActive`; the owner queues the event until the main publishes active.
    public func validateDataStreamHeader(_ remote: ControlBinding) throws {
        guard let binding, remote == binding else { throw ControlProtocolError.bindingMismatch }
        guard negotiated.contains([.transfer, .dataStreams]) else {
            throw ControlProtocolError.unsupportedCapability
        }
    }

    /// Called without traffic as well. A peer sending data/pings but withholding
    /// Pong cannot keep an unresponsive session alive indefinitely.
    public mutating func tick(now: UInt64) throws -> ControlEffects {
        do {
            try checkTime(now)
            let interval = now < fastProbeUntil ? fastProbeMilliseconds : Self.heartbeatMilliseconds
            if isActive, pendingPing == nil, now - lastHeartbeat >= interval, let binding {
                guard nextNonce < .max else { throw ControlProtocolError.unexpectedMessage }
                let nonce = nextNonce
                nextNonce += 1
                pendingPing = (nonce, now)
                lastHeartbeat = now
                return ControlEffects(outbound: [.ping(binding, nonce)])
            }
            return ControlEffects()
        } catch { close(); throw error }
    }

    /// Self-expiring: callers keep renewing it only while they need fresh RTT.
    public mutating func requestFastProbing(interval: UInt64, until: UInt64) {
        fastProbeMilliseconds = min(Self.heartbeatMilliseconds, max(50, interval))
        fastProbeUntil = max(fastProbeUntil, until)
    }

    public mutating func close() { isClosed = true; readiness?.close(); pendingPing = nil }

    private func hello() throws -> ControlHello {
        guard let binding else { throw ControlProtocolError.bindingMismatch }
        var extensions = options.capabilities.contains(.input)
            ? [PeerScreenAction.hello, Self.soundHello, Self.rttHello, Self.groupPauseHello] : []
        if options.capabilities.contains(.fileDragRequirements) { extensions.append(Self.fileDragHello) }
        if options.capabilities.contains(.clipboardConcealed) { extensions.append(Self.concealedHello) }
        if options.capabilities.contains(Self.layoutPreviewRequirements) { extensions.append(Self.layoutPreviewHello) }
        if options.capabilities.contains([.transfer, .bulk]) { extensions.append(Self.downloadRevealHello) }
        return ControlHello(device: local, initiator: initiator, binding: binding, capabilities: options.capabilities,
                            required: options.required, receiveMaximum: options.receiveMaximum, extensions: extensions)
    }
    private func requireActive(_ remote: ControlBinding) throws {
        guard isActive else { throw ControlProtocolError.notReady }
        guard remote == binding else { throw ControlProtocolError.bindingMismatch }
    }
    private mutating func checkTime(_ now: UInt64) throws {
        guard !isClosed else { throw ControlProtocolError.closed }
        guard let startTime else { throw ControlProtocolError.notReady }
        guard now >= lastNow else { throw ControlProtocolError.clockRegression }
        lastNow = now
        if let pendingPing, now - pendingPing.sent >= Self.pongMilliseconds { throw ControlProtocolError.heartbeatTimeout }
        if !isActive && now - startTime >= Self.handshakeMilliseconds { throw ControlProtocolError.handshakeTimeout }
    }
}
