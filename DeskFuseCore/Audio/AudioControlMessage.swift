import Foundation

/// Phase 1 audio Control dialect carried inside the authenticated main
/// connection's Control stream. It is deliberately fixed-field and separate
/// from the Opus datagram format.
///
/// ```text
/// 0  [1B] version=1        1  [1B] kind              2  [1B] flags
/// 3  [1B] reserved=0       4  [4B] request_id        8  [8B] media_session_id
/// 16 [1B] direction       17  [1B] endpoint         18  [1B] transport
/// 19 [1B] frame_ms        20  [1B] channels         21  [1B] max_concealed
/// 22 [2B] reserved=0      24  [4B] bitrate          28  [2B] maximum_packet_bytes
/// 30 [2B] reason          32  [8B] minimum_jitter_ns
/// 40 [8B] initial_jitter_ns  48 [8B] maximum_jitter_ns  56 [4B] reserved=0
/// ```
public enum AudioControlKind: UInt8, CaseIterable, Sendable {
    case request = 1
    case state = 2
    case stop = 3
}

public enum AudioControlReason: UInt16, Equatable, Sendable {
    case none = 0
    case featureDisabled = 1
    case peerNotTrusted = 2
    case noMainSession = 3
    case bindingMismatch = 4
    case directionBusy = 5
    case endpointNotPermitted = 6
    case systemOutputDisabled = 7
    case parametersUnsupported = 8
    case transportUnavailable = 9
    case mainSessionChanged = 10
    case authorizationRevoked = 11
    case localStop = 12
    case remoteStop = 13
    case replaced = 14
    case timeout = 15
    case mediaStalled = 16
    case protocolViolation = 17
    case codecUnavailable = 18
    case transportLost = 19
    case sessionIDReused = 20
}

extension AudioControlReason {
    /// Stable mapping from local authorization failures to the wire reason.
    /// UI text is deliberately not part of this mapping.
    public init(_ denial: AudioAuthorizationDenial) {
        switch denial {
        case .featureDisabled: self = .featureDisabled
        case .peerNotTrusted: self = .peerNotTrusted
        case .noMainSession: self = .noMainSession
        case .mainSessionMismatch: self = .bindingMismatch
        case .directionBusy, .sessionCapacity: self = .directionBusy
        case .endpointNotPermitted: self = .endpointNotPermitted
        case .systemOutputDisabled: self = .systemOutputDisabled
        case .tcpRequires20msFrame, .invalidParameters: self = .parametersUnsupported
        case .sessionIDReused: self = .sessionIDReused
        }
    }
}

public enum AudioControlError: String, Error, Equatable, Sendable {
    case malformed
    case unsupportedVersion
    case unsupportedKind
    case invalidFlags
    case invalidDirection
    case invalidEndpoint
    case invalidTransport
    case invalidParameters
    case packetTooLarge
    case bindingMismatch
    case notNegotiated
    case requestNotFound
    case duplicateRequest
    case directionBusy
    case requestTimeout
    case malformedState
    case staleSession
    case duplicateSession
    case duplicateContent
    case expiredResponse
    case sessionCapacity
    case clockRegression
}

public struct AudioControlMessage: Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let encodedBytes = 60
    /// A QUIC datagram flow carries the audio packet without an additional
    /// length prefix. 1100 bytes matches the existing main-connection limit.
    public static let quicMaximumDatagramBytes = 1100
    public static let tcpMaximumPacketBytes = 1_400

    public let kind: AudioControlKind
    public let requestID: UInt32
    public let direction: AudioDirection
    public let endpoint: AudioEndpoint
    public let transport: AudioTransportKind
    public let mediaSessionID: AudioSessionID
    /// Present on requests and on accepted states. Rejections and stops carry
    /// no parameters so a rejected request cannot silently renegotiate.
    public let parameters: AudioSessionParameters?
    public let accepted: Bool
    public let reason: AudioControlReason

    private init(
        kind: AudioControlKind,
        requestID: UInt32,
        direction: AudioDirection,
        endpoint: AudioEndpoint,
        transport: AudioTransportKind,
        mediaSessionID: AudioSessionID,
        parameters: AudioSessionParameters?,
        accepted: Bool,
        reason: AudioControlReason
    ) {
        self.kind = kind
        self.requestID = requestID
        self.direction = direction
        self.endpoint = endpoint
        self.transport = transport
        self.mediaSessionID = mediaSessionID
        self.parameters = parameters
        self.accepted = accepted
        self.reason = reason
    }

    public static func request(
        requestID: UInt32,
        direction: AudioDirection,
        endpoint: AudioEndpoint = .virtualMicrophone,
        transport: AudioTransportKind,
        mediaSessionID: AudioSessionID,
        parameters: AudioSessionParameters
    ) throws -> AudioControlMessage {
        guard requestID != 0 else { throw AudioControlError.malformed }
        try validate(direction: direction, endpoint: endpoint, transport: transport)
        try validate(parameters: parameters, transport: transport)
        return AudioControlMessage(
            kind: .request,
            requestID: requestID,
            direction: direction,
            endpoint: endpoint,
            transport: transport,
            mediaSessionID: mediaSessionID,
            parameters: parameters,
            accepted: false,
            reason: .none
        )
    }

    /// Echoes every negotiated field from the accepted request. The caller may
    /// only pass identical parameters; there is no silent renegotiation.
    public static func accepting(
        _ request: AudioControlMessage,
        parameters: AudioSessionParameters? = nil
    ) throws -> AudioControlMessage {
        guard request.kind == .request, let negotiated = request.parameters else { throw AudioControlError.malformedState }
        let echoed = parameters ?? negotiated
        guard echoed == negotiated else { throw AudioControlError.malformedState }
        return AudioControlMessage(
            kind: .state,
            requestID: request.requestID,
            direction: request.direction,
            endpoint: request.endpoint,
            transport: request.transport,
            mediaSessionID: request.mediaSessionID,
            parameters: echoed,
            accepted: true,
            reason: .none
        )
    }

    public static func rejecting(
        _ request: AudioControlMessage,
        reason: AudioControlReason
    ) throws -> AudioControlMessage {
        guard request.kind == .request, reason != .none else { throw AudioControlError.malformedState }
        return AudioControlMessage(
            kind: .state,
            requestID: request.requestID,
            direction: request.direction,
            endpoint: request.endpoint,
            transport: request.transport,
            mediaSessionID: request.mediaSessionID,
            parameters: nil,
            accepted: false,
            reason: reason
        )
    }

    public static func rejecting(
        _ request: AudioControlMessage,
        denial: AudioAuthorizationDenial
    ) throws -> AudioControlMessage {
        try rejecting(request, reason: AudioControlReason(denial))
    }

    public static func stop(
        requestID: UInt32,
        direction: AudioDirection,
        endpoint: AudioEndpoint = .virtualMicrophone,
        transport: AudioTransportKind,
        mediaSessionID: AudioSessionID,
        reason: AudioControlReason = .localStop
    ) throws -> AudioControlMessage {
        guard requestID != 0, reason != .none else { throw AudioControlError.malformed }
        try validate(direction: direction, endpoint: endpoint, transport: transport)
        return AudioControlMessage(
            kind: .stop,
            requestID: requestID,
            direction: direction,
            endpoint: endpoint,
            transport: transport,
            mediaSessionID: mediaSessionID,
            parameters: nil,
            accepted: false,
            reason: reason
        )
    }

    public func encoded() throws -> Data {
        var flags: UInt8 = 0
        if accepted { flags |= 0x01 }
        if parameters != nil { flags |= 0x02 }
        switch kind {
        case .request:
            guard parameters != nil, !accepted, reason == .none else { throw AudioControlError.invalidFlags }
        case .state:
            guard accepted ? parameters != nil && reason == .none : parameters == nil && reason != .none else {
                throw AudioControlError.invalidFlags
            }
        case .stop:
            guard parameters == nil, !accepted, reason != .none else { throw AudioControlError.invalidFlags }
        }
        let parameters = self.parameters ?? AudioSessionParameters.uncheckedWireDefaults
        var bytes = Data(capacity: Self.encodedBytes)
        bytes.append(Self.version)
        bytes.append(kind.rawValue)
        bytes.append(flags)
        bytes.append(0)
        bytes.append(contentsOf: Self.le32(requestID))
        bytes.append(contentsOf: Self.le64(mediaSessionID.rawValue))
        bytes.append(direction.rawValue)
        bytes.append(endpoint.rawValue)
        bytes.append(transport.rawValue)
        bytes.append(UInt8(parameters.frameDuration.rawValue))
        bytes.append(UInt8(parameters.channels))
        bytes.append(UInt8(parameters.maximumConcealedFrames))
        bytes.append(contentsOf: [0, 0])
        bytes.append(contentsOf: Self.le32(UInt32(parameters.bitrate)))
        bytes.append(contentsOf: Self.le16(UInt16(parameters.maximumPacketBytes)))
        bytes.append(contentsOf: Self.le16(reason.rawValue))
        bytes.append(contentsOf: Self.le64(parameters.minimumJitterDelayNanos))
        bytes.append(contentsOf: Self.le64(parameters.initialJitterDelayNanos))
        bytes.append(contentsOf: Self.le64(parameters.maximumJitterDelayNanos))
        bytes.append(contentsOf: [0, 0, 0, 0])
        guard bytes.count == Self.encodedBytes else { throw AudioControlError.malformed }
        return bytes
    }

    public static func decode(_ data: Data) throws -> AudioControlMessage {
        guard data.count == encodedBytes else { throw AudioControlError.malformed }
        guard data[data.startIndex] == version else { throw AudioControlError.unsupportedVersion }
        guard let kind = AudioControlKind(rawValue: data[data.startIndex + 1]) else { throw AudioControlError.unsupportedKind }
        let flags = data[data.startIndex + 2]
        guard flags & ~0x03 == 0, data[data.startIndex + 3] == 0 else { throw AudioControlError.invalidFlags }
        let accepted = flags & 0x01 != 0
        let hasParameters = flags & 0x02 != 0
        guard data[data.startIndex + 22] == 0, data[data.startIndex + 23] == 0,
              data[data.startIndex + 59] == 0, data[data.startIndex + 58] == 0,
              data[data.startIndex + 57] == 0, data[data.startIndex + 56] == 0 else {
            throw AudioControlError.malformed
        }
        let requestID = read32(data, at: 4)
        guard requestID != 0 else { throw AudioControlError.malformed }
        let mediaSessionID: AudioSessionID
        do { mediaSessionID = try AudioSessionID(rawValue: read64(data, at: 8)) } catch {
            throw AudioControlError.staleSession
        }
        guard let direction = AudioDirection(rawValue: data[data.startIndex + 16]) else { throw AudioControlError.invalidDirection }
        guard let endpoint = AudioEndpoint(rawValue: data[data.startIndex + 17]) else { throw AudioControlError.invalidEndpoint }
        guard let transport = AudioTransportKind(rawValue: data[data.startIndex + 18]) else { throw AudioControlError.invalidTransport }
        guard let frame = AudioFrameDuration(rawValue: Int(data[data.startIndex + 19])) else { throw AudioControlError.invalidParameters }
        let channels = Int(data[data.startIndex + 20])
        let concealed = Int(data[data.startIndex + 21])
        let bitrate = Int(read32(data, at: 24))
        let maximumPacketBytes = Int(read16(data, at: 28))
        guard let reason = AudioControlReason(rawValue: read16(data, at: 30)) else { throw AudioControlError.malformed }
        let minimumJitter = read64(data, at: 32)
        let initialJitter = read64(data, at: 40)
        let maximumJitter = read64(data, at: 48)

        try validate(direction: direction, endpoint: endpoint, transport: transport)
        let parameters: AudioSessionParameters?
        if hasParameters {
            let value: AudioSessionParameters
            do {
                value = try AudioSessionParameters(
                    channels: channels,
                    frameDuration: frame,
                    bitrate: bitrate,
                    maximumPacketBytes: maximumPacketBytes,
                    minimumJitterDelayNanos: minimumJitter,
                    initialJitterDelayNanos: initialJitter,
                    maximumJitterDelayNanos: maximumJitter,
                    maximumConcealedFrames: concealed
                )
            } catch {
                throw AudioControlError.invalidParameters
            }
            try validate(parameters: value, transport: transport)
            parameters = value
        } else {
            parameters = nil
        }

        switch kind {
        case .request:
            guard hasParameters, !accepted, reason == .none else { throw AudioControlError.invalidFlags }
        case .state:
            guard accepted ? hasParameters && reason == .none : !hasParameters && reason != .none else {
                throw AudioControlError.invalidFlags
            }
        case .stop:
            guard !hasParameters, !accepted, reason != .none else { throw AudioControlError.invalidFlags }
        }
        return AudioControlMessage(
            kind: kind,
            requestID: requestID,
            direction: direction,
            endpoint: endpoint,
            transport: transport,
            mediaSessionID: mediaSessionID,
            parameters: parameters,
            accepted: accepted,
            reason: reason
        )
    }

    static func validate(
        direction: AudioDirection,
        endpoint: AudioEndpoint,
        transport: AudioTransportKind
    ) throws {
        switch (direction, endpoint) {
        case (.capture, .virtualMicrophone), (.playback, .virtualMicrophone), (.playback, .systemOutput):
            break
        case (.capture, .systemOutput):
            throw AudioControlError.invalidEndpoint
        }
        _ = transport
    }

    static func validate(parameters: AudioSessionParameters, transport: AudioTransportKind) throws {
        if transport == .tcp, parameters.frameDuration != .ms20 { throw AudioControlError.invalidParameters }
        let maximum = transport == .quic ? quicMaximumDatagramBytes : tcpMaximumPacketBytes
        guard parameters.maximumPacketBytes <= maximum else { throw AudioControlError.invalidParameters }
        do {
            _ = try AudioJitterConfiguration(
                parameters: parameters,
                budget: AudioTransportBudget.standard(for: transport)
            )
        } catch {
            throw AudioControlError.invalidParameters
        }
    }

    private static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    private static func le64(_ value: UInt64) -> [UInt8] {
        (0 ..< 8).map { UInt8((value >> ($0 * 8)) & 0xFF) }
    }

    private static func read16(_ data: Data, at offset: Int) -> UInt16 {
        let start = data.startIndex + offset
        return UInt16(data[start]) | UInt16(data[start + 1]) << 8
    }

    private static func read32(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return UInt32(data[start]) | UInt32(data[start + 1]) << 8 | UInt32(data[start + 2]) << 16 | UInt32(data[start + 3]) << 24
    }

    private static func read64(_ data: Data, at offset: Int) -> UInt64 {
        let start = data.startIndex + offset
        var value: UInt64 = 0
        for index in (0 ..< 8).reversed() {
            value = value << 8 | UInt64(data[start + index])
        }
        return value
    }
}

extension AudioSessionParameters {
    /// Only used to encode messages that carry no parameters. Reserving the
    /// fields makes every message a fixed 60 bytes; the values are never sent
    /// because the parameter flag is clear.
    static let uncheckedWireDefaults = try! AudioSessionParameters()
}

public enum AudioMainSessionIdentity {
    /// Deterministic 64-bit derivation from the authenticated Control binding.
    /// The first eight UUID bytes are read little-endian; an all-zero value is
    /// mapped to 1 so `AudioPeerSession` keeps its non-zero invariant.
    public static func sessionID(for binding: ControlBinding) -> UInt64 {
        let uuid = binding.sessionID.uuid
        var value: UInt64 = 0
        withUnsafeBytes(of: uuid) { raw in
            for index in 0 ..< 8 {
                value |= UInt64(raw[index]) << (index * 8)
            }
        }
        return value == 0 ? 1 : value
    }
}

extension AudioPeerID {
    /// Audio identity is the authenticated TLS SPKI hash, never a discovery
    /// cache entry or a value advertised inside Hello.
    public init(deviceID: DeviceID) {
        self.publicKeyHash = deviceID.spkiSHA256
    }
}

extension AudioPeerSession {
    public init(peer: AudioPeerID, control: ControlBinding) throws {
        try self.init(
            peer: peer,
            mainSessionID: AudioMainSessionIdentity.sessionID(for: control),
            generation: control.generation,
            controlSessionID: control.sessionID
        )
    }
}

/// Media-side view of one authorized audio direction. It can only be built
/// from a local `AudioSessionGrant` whose main binding matches the exact
/// authenticated Control binding. Transport uses this to reject stale IDs,
/// reconnects and mismatched peers without interpreting UI state.
public struct AudioMediaBinding: Equatable, Sendable {
    public let direction: AudioDirection
    public let endpoint: AudioEndpoint
    public let peer: AudioPeerID
    public let mainSession: AudioPeerSession
    public let mediaSessionID: AudioSessionID
    public let parameters: AudioSessionParameters
    public let transport: AudioTransportKind
    public let budget: AudioTransportBudget
    /// The exact authenticated Control binding this grant was built from.
    /// `AudioPeerSession.mainSessionID` is only a 64-bit compatibility index;
    /// it is not collision resistant. Transport compares this full value
    /// before arming or sending, so two main sessions that share the first
    /// eight UUID bytes cannot share media.
    public let control: ControlBinding

    public init(grant: AudioSessionGrant, control: ControlBinding) throws {
        let main = try AudioPeerSession(peer: grant.peer, control: control)
        guard grant.mainSession == main else { throw AudioControlError.bindingMismatch }
        try AudioControlMessage.validate(direction: grant.direction, endpoint: grant.endpoint, transport: grant.transport)
        try AudioControlMessage.validate(parameters: grant.parameters, transport: grant.transport)
        guard grant.budget == AudioTransportBudget.standard(for: grant.transport) else {
            throw AudioControlError.invalidParameters
        }
        direction = grant.direction
        endpoint = grant.endpoint
        peer = grant.peer
        mainSession = main
        mediaSessionID = grant.audioSessionID
        parameters = grant.parameters
        transport = grant.transport
        budget = grant.budget
        self.control = control
    }

    public func matches(control: ControlBinding, peer device: DeviceID) -> Bool {
        let expectedPeer = AudioPeerID(deviceID: device)
        guard self.control == control,
              peer == expectedPeer,
              let expectedMain = try? AudioPeerSession(peer: expectedPeer, control: control) else { return false }
        return mainSession == expectedMain
    }

    /// Capture is the direction that publishes this Mac's microphone to the
    /// peer; playback is the direction that receives the peer's media.
    public var isSending: Bool { direction == .capture }
}

/// Bounded outbound request tracker. It owns request IDs, per-direction
/// capacity, a 3 s response deadline and duplicate-request detection; it does
/// not make authorization decisions and never touches media.
public struct AudioControlTracker: Sendable {
    public static let requestTimeoutNanos: UInt64 = 3_000_000_000
    public static let maximumPending = AudioDirection.allCases.count
    private static let inboundRetentionNanos: UInt64 = 10_000_000_000
    private static let maximumInboundIDs = 16

    public struct Pending: Equatable, Sendable {
        public let request: AudioControlMessage
        public let sentAtNanos: UInt64
        public var direction: AudioDirection { request.direction }
    }

    public struct Timeout: Equatable, Sendable {
        public let requestID: UInt32
        public let direction: AudioDirection
        public let mediaSessionID: AudioSessionID
    }

    public enum Inbound: Equatable, Sendable {
        case request(AudioControlMessage)
        /// Same request_id inside the retention window. Re-send the previous
        /// State; never arm a second media session.
        case duplicateRequest(AudioControlMessage)
        case response(AudioControlMessage)
        /// The request deadline elapsed before this State arrived. A late
        /// response must never activate media or be surfaced as accepted.
        case expiredResponse(requestID: UInt32)
        case stop(AudioControlMessage)
        case duplicateState(requestID: UInt32)
    }

    private struct InboundRequest: Equatable, Sendable {
        let request: AudioControlMessage
        let seenAtNanos: UInt64
    }

    public private(set) var binding: ControlBinding?
    public private(set) var pending: [Pending] = []
    private var nextRequestID: UInt32 = 1
    private var lastNow: UInt64 = 0
    private var inboundRequests: [UInt32: InboundRequest] = [:]

    public init() {}

    public mutating func bind(_ binding: ControlBinding) {
        guard self.binding != binding else { return }
        self.binding = binding
        pending.removeAll()
        inboundRequests.removeAll()
    }

    public mutating func reset() {
        binding = nil
        pending.removeAll()
        inboundRequests.removeAll()
        lastNow = 0
    }

    public func hasPending(direction: AudioDirection) -> Bool {
        pending.contains { $0.direction == direction }
    }

    public func pendingRequest(id: UInt32) -> AudioControlMessage? {
        pending.first { $0.request.requestID == id }?.request
    }

    public mutating func makeRequest(
        direction: AudioDirection,
        endpoint: AudioEndpoint = .virtualMicrophone,
        transport: AudioTransportKind,
        mediaSessionID: AudioSessionID,
        parameters: AudioSessionParameters,
        nowNanos: UInt64
    ) throws -> AudioControlMessage {
        try observeClock(nowNanos)
        guard binding != nil else { throw AudioControlError.bindingMismatch }
        guard !pending.contains(where: { $0.direction == direction }) else { throw AudioControlError.directionBusy }
        guard pending.count < Self.maximumPending else { throw AudioControlError.directionBusy }
        let requestID = try allocateRequestID()
        let request = try AudioControlMessage.request(
            requestID: requestID,
            direction: direction,
            endpoint: endpoint,
            transport: transport,
            mediaSessionID: mediaSessionID,
            parameters: parameters
        )
        pending.append(Pending(request: request, sentAtNanos: nowNanos))
        return request
    }

    public mutating func receive(
        _ message: AudioControlMessage,
        nowNanos: UInt64
    ) throws -> Inbound {
        try observeClock(nowNanos)
        switch message.kind {
        case .request:
            return try observeInboundRequest(message, nowNanos: nowNanos)
                ? .request(message)
                : .duplicateRequest(message)
        case .stop:
            pending.removeAll { $0.request.requestID == message.requestID }
            return .stop(message)
        case .state:
            guard let index = pending.firstIndex(where: { $0.request.requestID == message.requestID }) else {
                return .duplicateState(requestID: message.requestID)
            }
            let entry = pending[index]
            let request = entry.request
            guard nowNanos >= entry.sentAtNanos,
                  nowNanos - entry.sentAtNanos < Self.requestTimeoutNanos else {
                pending.remove(at: index)
                return .expiredResponse(requestID: message.requestID)
            }
            guard message.direction == request.direction,
                  message.endpoint == request.endpoint,
                  message.transport == request.transport,
                  message.mediaSessionID == request.mediaSessionID else {
                pending.remove(at: index)
                throw AudioControlError.malformedState
            }
            if message.accepted {
                guard message.parameters == request.parameters else {
                    pending.remove(at: index)
                    throw AudioControlError.malformedState
                }
            } else {
                guard message.parameters == nil, message.reason != .none else {
                    pending.remove(at: index)
                    throw AudioControlError.malformedState
                }
            }
            pending.remove(at: index)
            return .response(message)
        }
    }

    /// Returns true when this exact request must be answered. Repeated copies
    /// with the same ID and the same content return false so callers resend the
    /// previous State. Reusing an ID with different content is a protocol
    /// violation and never replaces the original request.
    public mutating func observeInboundRequest(
        _ request: AudioControlMessage,
        nowNanos: UInt64
    ) throws -> Bool {
        guard request.kind == .request, request.parameters != nil else {
            throw AudioControlError.malformed
        }
        guard nowNanos >= lastNow else {
            lastNow = nowNanos
            inboundRequests.removeAll()
            throw AudioControlError.clockRegression
        }
        lastNow = nowNanos
        if let existing = inboundRequests[request.requestID] {
            guard existing.request == request else { throw AudioControlError.duplicateContent }
            guard nowNanos >= existing.seenAtNanos,
                  nowNanos - existing.seenAtNanos < Self.inboundRetentionNanos else {
                inboundRequests[request.requestID] = InboundRequest(request: request, seenAtNanos: nowNanos)
                return true
            }
            return false
        }
        if inboundRequests.count >= Self.maximumInboundIDs {
            inboundRequests = inboundRequests.filter {
                nowNanos >= $0.value.seenAtNanos &&
                    nowNanos - $0.value.seenAtNanos < Self.inboundRetentionNanos
            }
            if inboundRequests.count >= Self.maximumInboundIDs,
               let oldest = inboundRequests.min(by: { $0.value.seenAtNanos < $1.value.seenAtNanos }) {
                inboundRequests.removeValue(forKey: oldest.key)
            }
        }
        inboundRequests[request.requestID] = InboundRequest(request: request, seenAtNanos: nowNanos)
        return true
    }

    public mutating func tick(nowNanos: UInt64) -> [Timeout] {
        guard nowNanos >= lastNow else {
            lastNow = nowNanos
            pending.removeAll()
            inboundRequests.removeAll()
            return []
        }
        lastNow = nowNanos
        inboundRequests = inboundRequests.filter {
            nowNanos >= $0.value.seenAtNanos &&
                nowNanos - $0.value.seenAtNanos < Self.inboundRetentionNanos
        }
        var timeouts: [Timeout] = []
        pending.removeAll { entry in
            guard nowNanos - entry.sentAtNanos >= Self.requestTimeoutNanos else { return false }
            timeouts.append(Timeout(
                requestID: entry.request.requestID,
                direction: entry.direction,
                mediaSessionID: entry.request.mediaSessionID
            ))
            return true
        }
        return timeouts
    }

    public mutating func cancel(direction: AudioDirection) {
        pending.removeAll { $0.direction == direction }
    }

    private mutating func allocateRequestID() throws -> UInt32 {
        for _ in 0 ..< 64 {
            let id = nextRequestID
            nextRequestID = id == .max ? 1 : id + 1
            guard id != 0, !pending.contains(where: { $0.request.requestID == id }) else { continue }
            return id
        }
        throw AudioControlError.duplicateRequest
    }

    private mutating func observeClock(_ nowNanos: UInt64) throws {
        guard nowNanos >= lastNow else {
            pending.removeAll()
            inboundRequests.removeAll()
            lastNow = nowNanos
            throw AudioControlError.clockRegression
        }
        lastNow = nowNanos
    }
}
