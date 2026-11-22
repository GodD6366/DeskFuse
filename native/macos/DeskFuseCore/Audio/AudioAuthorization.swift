import Foundation

/// The current main PeerSession. Audio is never authorized by discovery cache
/// alone: the peer, session and generation must match the bound main session.
public struct AudioPeerSession: Hashable, Sendable {
    public let peer: AudioPeerID
    public let mainSessionID: UInt64
    public let generation: UInt64
    /// Exact authenticated Control identity. Legacy pure-model callers may
    /// omit it, but network-created grants always carry the complete UUID.
    public let controlSessionID: UUID?

    public init(peer: AudioPeerID, mainSessionID: UInt64, generation: UInt64,
                controlSessionID: UUID? = nil) throws {
        guard mainSessionID != 0 else {
            throw AudioDomainError.invalidParameters("主 PeerSession ID 不能为 0")
        }
        self.peer = peer
        self.mainSessionID = mainSessionID
        self.generation = generation
        self.controlSessionID = controlSessionID
    }
}

public struct AudioAuthorizationPolicy: Equatable, Sendable {
    public static let maximumTrustedPeers = 64

    public private(set) var isEnabled: Bool
    public private(set) var trustedPeers: Set<AudioPeerID>
    public private(set) var allowsSystemOutput: Bool

    public init(
        isEnabled: Bool = false,
        trustedPeers: Set<AudioPeerID> = [],
        allowsSystemOutput: Bool = false
    ) throws {
        guard trustedPeers.count <= Self.maximumTrustedPeers else {
            throw AudioDomainError.invalidParameters("受信音频设备数量超过上限")
        }
        self.isEnabled = isEnabled
        self.trustedPeers = trustedPeers
        self.allowsSystemOutput = allowsSystemOutput
    }

    public static let disabled = AudioAuthorizationPolicy(
        isEnabled: false,
        trustedPeers: [],
        allowsSystemOutput: false,
        unchecked: ()
    )

    private init(isEnabled: Bool, trustedPeers: Set<AudioPeerID>, allowsSystemOutput: Bool, unchecked: Void) {
        self.isEnabled = isEnabled
        self.trustedPeers = trustedPeers
        self.allowsSystemOutput = allowsSystemOutput
    }

}

public struct AudioSessionGrant: Equatable, Sendable {
    public let direction: AudioDirection
    public let endpoint: AudioEndpoint
    public let peer: AudioPeerID
    public let mainSession: AudioPeerSession
    public let audioSessionID: AudioSessionID
    public let parameters: AudioSessionParameters
    public let transport: AudioTransportKind
    public let budget: AudioTransportBudget
    public let startedAtNanos: UInt64
}

public enum AudioAuthorizationDenial: Error, Equatable, Sendable {
    case featureDisabled
    case peerNotTrusted
    case noMainSession
    case mainSessionMismatch
    case directionBusy
    case endpointNotPermitted
    case systemOutputDisabled
    case tcpRequires20msFrame
    case invalidParameters(String)
    case sessionIDReused, sessionCapacity
}

public enum AudioClosureReason: Equatable, Sendable {
    case featureDisabled
    case mainSessionChanged
    case authorizationRevoked
    case peerRevoked
    case manualStop
    case replaced
    case transportLost
    case codecUnavailable
    case clockRegressed
    case protocolViolation
}

public struct AudioAuthorizationEffect: Equatable, Sendable {
    public let grant: AudioSessionGrant
    public let reason: AudioClosureReason
}

/// Pure authorization state machine. It owns no codec, socket or HAL.
///
/// Two directions are independent: a failed/closed playback direction never
/// invalidates capture, and each direction has capacity one. The only shared
/// gate is the main PeerSession binding and revocation, which invalidate both.
public struct AudioAuthorization {
    public private(set) var policy: AudioAuthorizationPolicy
    public private(set) var binding: AudioPeerSession?
    public private(set) var grants: [AudioDirection: AudioSessionGrant]
    private var identifierBinding: AudioPeerSession?
    private var usedSessionIDs: Set<AudioSessionID> = []

    public init(policy: AudioAuthorizationPolicy = .disabled) {
        self.policy = policy
        binding = nil
        grants = [:]
    }

    public var isEnabled: Bool { policy.isEnabled }
    public var allowsSystemOutput: Bool { policy.allowsSystemOutput }

    public func activeGrant(for direction: AudioDirection) -> AudioSessionGrant? {
        grants[direction]
    }

    public mutating func setFeatureEnabled(_ enabled: Bool) -> [AudioAuthorizationEffect] {
        policy = policy.withEnabled(enabled)
        guard !enabled else { return [] }
        return closeAll(reason: .featureDisabled)
    }

    public mutating func setPeerTrusted(_ peer: AudioPeerID, _ trusted: Bool) -> [AudioAuthorizationEffect] {
        if trusted {
            guard policy.trustedPeers.count < AudioAuthorizationPolicy.maximumTrustedPeers ||
                policy.trustedPeers.contains(peer)
            else {
                return []
            }
            policy = policy.withTrustedPeers(policy.trustedPeers.union([peer]))
            return []
        }
        return revoke(peer: peer)
    }

    public mutating func setSystemOutputAllowed(_ allowed: Bool) -> [AudioAuthorizationEffect] {
        policy = policy.withSystemOutput(allowed)
        guard !allowed else { return [] }
        let affected = grants.values.filter { $0.endpoint == .systemOutput }
        return affected.map { grant in
            grants.removeValue(forKey: grant.direction)
            return AudioAuthorizationEffect(grant: grant, reason: .authorizationRevoked)
        }
    }

    /// Binding a new main session invalidates both directions from the old
    /// session before the new generation can request audio.
    public mutating func bindMainSession(_ session: AudioPeerSession) -> [AudioAuthorizationEffect] {
        if binding == session { return [] }
        var effects = closeAll(reason: .mainSessionChanged)
        if identifierBinding != session {
            usedSessionIDs.removeAll(); identifierBinding = session
        }
        binding = session
        if !policy.trustedPeers.contains(session.peer) {
            effects.append(contentsOf: closeAll(reason: .peerRevoked))
        }
        return effects
    }

    public mutating func unbindMainSession() -> [AudioAuthorizationEffect] {
        let effects = closeAll(reason: .mainSessionChanged)
        binding = nil
        return effects
    }

    public mutating func request(
        direction: AudioDirection,
        endpoint: AudioEndpoint,
        peer: AudioPeerID,
        parameters: AudioSessionParameters,
        transport: AudioTransportKind,
        audioSessionID: AudioSessionID,
        nowNanos: UInt64
    ) -> Result<AudioSessionGrant, AudioAuthorizationDenial> {
        guard policy.isEnabled else { return .failure(.featureDisabled) }
        guard policy.trustedPeers.contains(peer) else { return .failure(.peerNotTrusted) }
        guard let binding else { return .failure(.noMainSession) }
        guard binding.peer == peer else { return .failure(.mainSessionMismatch) }
        guard grants[direction] == nil else { return .failure(.directionBusy) }
        guard !usedSessionIDs.contains(audioSessionID) else { return .failure(.sessionIDReused) }
        guard usedSessionIDs.count < 1024 else { return .failure(.sessionCapacity) }

        switch (direction, endpoint) {
        case (.capture, .virtualMicrophone), (.playback, .virtualMicrophone):
            break
        case (.playback, .systemOutput):
            guard policy.allowsSystemOutput else { return .failure(.systemOutputDisabled) }
        case (.capture, .systemOutput):
            return .failure(.endpointNotPermitted)
        }

        let budget = AudioTransportBudget.standard(for: transport)
        if transport == .tcp, parameters.frameDuration != .ms20 {
            return .failure(.tcpRequires20msFrame)
        }
        do {
            _ = try AudioJitterConfiguration(parameters: parameters, budget: budget)
        } catch {
            return .failure(.invalidParameters("音频参数与传输预算不相交"))
        }
        guard parameters.maximumPacketBytes <= 1_400 else {
            return .failure(.invalidParameters("音频包长上限超界"))
        }

        let grant = AudioSessionGrant(
            direction: direction,
            endpoint: endpoint,
            peer: peer,
            mainSession: binding,
            audioSessionID: audioSessionID,
            parameters: parameters,
            transport: transport,
            budget: budget,
            startedAtNanos: nowNanos
        )
        grants[direction] = grant
        usedSessionIDs.insert(audioSessionID)
        return .success(grant)
    }

    public mutating func release(direction: AudioDirection) -> [AudioAuthorizationEffect] {
        guard let grant = grants.removeValue(forKey: direction) else { return [] }
        return [AudioAuthorizationEffect(grant: grant, reason: .manualStop)]
    }

    public mutating func revoke(peer: AudioPeerID) -> [AudioAuthorizationEffect] {
        policy = policy.withTrustedPeers(policy.trustedPeers.subtracting([peer]))
        if binding?.peer == peer {
            binding = nil
        }
        let affected = grants.values.filter { $0.peer == peer }
        var effects: [AudioAuthorizationEffect] = []
        for grant in affected {
            grants.removeValue(forKey: grant.direction)
            effects.append(AudioAuthorizationEffect(grant: grant, reason: .peerRevoked))
        }
        return effects
    }

    /// Full revocation: clears trust, binding and both directions.
    public mutating func revokeAll() -> [AudioAuthorizationEffect] {
        policy = policy.withTrustedPeers([])
        binding = nil
        return closeAll(reason: .authorizationRevoked)
    }

    /// True when an incoming packet's media session still belongs to the bound
    /// main session and the direction grant. Reconnect with a new generation is
    /// rejected before playout.
    public func accepts(
        direction: AudioDirection,
        peer: AudioPeerID,
        audioSessionID: AudioSessionID,
        nowNanos: UInt64
    ) -> Bool {
        guard let grant = grants[direction],
              grant.peer == peer,
              grant.audioSessionID == audioSessionID,
              grant.mainSession == binding,
              policy.isEnabled,
              policy.trustedPeers.contains(peer)
        else {
            return false
        }
        _ = nowNanos
        return true
    }

    private mutating func closeAll(reason: AudioClosureReason) -> [AudioAuthorizationEffect] {
        let affected = Array(grants.values)
        grants.removeAll(keepingCapacity: true)
        return affected.map { AudioAuthorizationEffect(grant: $0, reason: reason) }
    }
}

private extension AudioAuthorizationPolicy {
    func withEnabled(_ enabled: Bool) -> AudioAuthorizationPolicy {
        AudioAuthorizationPolicy(
            isEnabled: enabled,
            trustedPeers: trustedPeers,
            allowsSystemOutput: allowsSystemOutput,
            unchecked: ()
        )
    }

    func withTrustedPeers(_ peers: Set<AudioPeerID>) -> AudioAuthorizationPolicy {
        AudioAuthorizationPolicy(
            isEnabled: isEnabled,
            trustedPeers: peers,
            allowsSystemOutput: allowsSystemOutput,
            unchecked: ()
        )
    }

    func withSystemOutput(_ allowed: Bool) -> AudioAuthorizationPolicy {
        AudioAuthorizationPolicy(
            isEnabled: isEnabled,
            trustedPeers: trustedPeers,
            allowsSystemOutput: allowed,
            unchecked: ()
        )
    }
}
