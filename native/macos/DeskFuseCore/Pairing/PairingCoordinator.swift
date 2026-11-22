import CryptoKit
import Foundation

public enum PairingError: String, Error, Sendable {
    case invalidContext, windowClosed, expired, clockRegression, identityChanged
    case contextMismatch, wrongConnection, fingerprintMismatch, invalidState, alreadyKnown
    case incomplete, invalidTrustStore, trustConflict, peerLimit, insecureDirectory
    case trustStoreBusy
}

/// Product pairing uses a local request plus approval on the receiving Mac.
/// Full-fingerprint mode remains only for historical low-level PoC fixtures.
public enum PairingApproval: Sendable { case fullFingerprint, receiverConfirmation }

public enum PairingRole: Equatable, Sendable { case initiator, acceptor }

public struct PairingContext: Equatable, Sendable {
    public let initiator: DeviceID
    public let acceptor: DeviceID
    public let initiatorNonce: Data
    public let acceptorNonce: Data
    public let version: UInt16

    public init(initiator: DeviceID, acceptor: DeviceID, initiatorNonce: Data, acceptorNonce: Data, version: UInt16 = 2) throws {
        guard initiator != acceptor, initiatorNonce.count == 32, acceptorNonce.count == 32,
              initiatorNonce != acceptorNonce, version == 2 else { throw PairingError.invalidContext }
        self.initiator = initiator
        self.acceptor = acceptor
        self.initiatorNonce = initiatorNonce
        self.acceptorNonce = acceptorNonce
        self.version = version
    }

    /// Provisional domain-separated encoding. Phase 0B must freeze it with C++ vectors.
    public var canonicalBytes: Data {
        Data("DeskFuse/v2/pair-context\0".utf8) + Data([UInt8(version & 255), UInt8(version >> 8)]) +
        Data(initiator.spkiSHA256) + Data(acceptor.spkiSHA256) + initiatorNonce + acceptorNonce
    }
    public var id: Data { Data(SHA256.hash(data: canonicalBytes)) }
}

public enum PairingPhase: String, Sendable {
    case closed, pairingWindow, peerObserved, localVerified, pendingPin, pinnedReconnect, locallyCommitted
}

/// Pure local coordinator. Only UI code calls verifyLocally; network Confirm must
/// never call it. Connection IDs are assigned by the local authenticated transport.
public struct PairingCoordinator: Sendable {
    public static let windowMilliseconds: UInt64 = 120_000
    public private(set) var phase = PairingPhase.closed
    public private(set) var context: PairingContext?
    public private(set) var localNonce: Data?
    public private(set) var localVerified = false
    public private(set) var peerConfirmed = false
    public private(set) var localCompleteSent = false
    public private(set) var peerComplete = false
    public var mayCommitTrust: Bool { phase == .pinnedReconnect && localCompleteSent && peerComplete }
    public var pendingPeerPin: DeviceID? {
        [.pendingPin, .pinnedReconnect, .locallyCommitted].contains(phase) ? peerID : nil
    }

    private let localID: DeviceID
    private let role: PairingRole
    private var deadline: UInt64 = 0
    private var lastNow: UInt64 = 0
    private var originalConnection: UUID?
    private var pinnedConnection: UUID?
    private var trustWasCommitted = false

    public init(localID: DeviceID, role: PairingRole) {
        self.localID = localID
        self.role = role
    }

    public mutating func openWindow(now: UInt64) throws {
        guard now >= lastNow, now <= UInt64.max - Self.windowMilliseconds else { throw PairingError.clockRegression }
        close()
        lastNow = now
        deadline = now + Self.windowMilliseconds
        localNonce = try SecureRandom.bytes(count: 32)
        phase = .pairingWindow
    }

    public mutating func observe(
        _ candidate: PairingContext, authenticatedPeer: DeviceID, connectionID: UUID,
        peerAlreadyKnown: Bool, now: UInt64
    ) throws {
        try checkWindow(now)
        guard !peerAlreadyKnown else { throw PairingError.alreadyKnown }
        let ownID = role == .initiator ? candidate.initiator : candidate.acceptor
        let ownNonce = role == .initiator ? candidate.initiatorNonce : candidate.acceptorNonce
        let peer = role == .initiator ? candidate.acceptor : candidate.initiator
        guard ownID == localID, ownNonce == localNonce, peer == authenticatedPeer else {
            close()
            throw PairingError.identityChanged
        }
        if let context {
            guard candidate == context, connectionID == originalConnection else {
                close()
                throw PairingError.contextMismatch
            }
            return
        }
        guard phase == .pairingWindow else { throw PairingError.invalidState }
        context = candidate
        originalConnection = connectionID
        phase = .peerObserved
    }

    /// LOCAL user action after checking all 256 bits on the peer's trusted screen.
    public mutating func verifyLocally(fullFingerprint: String, now: UInt64) throws {
        try checkWindow(now)
        guard phase == .peerObserved || phase == .localVerified, let peer = peerID else { throw PairingError.invalidState }
        guard try DeviceID(fullFingerprint: fullFingerprint) == peer else { throw PairingError.fingerprintMismatch }
        localVerified = true
        phase = peerConfirmed ? .pendingPin : .localVerified
    }

    /// Local consent to THIS observed connection/context. The initiator's
    /// explicit Connect action supplies its consent; the acceptor requires a
    /// local dialog action. A network Confirm cannot call this method.
    public mutating func approveLocally(contextID: Data, now: UInt64) throws {
        try checkWindow(now)
        guard phase == .peerObserved || phase == .localVerified,
              contextID == context?.id, peerID != nil else { throw PairingError.invalidState }
        localVerified = true
        phase = peerConfirmed ? .pendingPin : .localVerified
    }

    public mutating func receiveConfirm(contextID: Data, authenticatedPeer: DeviceID, connectionID: UUID, now: UInt64) throws {
        try checkWindow(now)
        try checkBinding(contextID, peer: authenticatedPeer)
        guard connectionID == originalConnection else { throw PairingError.wrongConnection }
        guard phase == .peerObserved || phase == .localVerified || phase == .pendingPin else { throw PairingError.invalidState }
        peerConfirmed = true
        if localVerified { phase = .pendingPin }
    }

    /// Must be a NEW mTLS connection verified against the pending full pin. No
    /// business capability is granted even when this method succeeds.
    public mutating func bindPinnedReconnect(
        contextID: Data, authenticatedPeer: DeviceID, connectionID: UUID, now: UInt64
    ) throws {
        try checkWindow(now)
        try checkBinding(contextID, peer: authenticatedPeer)
        guard phase == .pendingPin || phase == .locallyCommitted else { throw PairingError.invalidState }
        guard connectionID != originalConnection else { throw PairingError.wrongConnection }
        pinnedConnection = connectionID
        localCompleteSent = false
        peerComplete = false
        phase = .pinnedReconnect
    }

    /// Local transport failure, never a wire command. A new pinned connection
    /// can retry inside the SAME still-live window; old connection receipts no
    /// longer apply. Durable trust remains durable on the committed endpoint.
    public mutating func abandonPinnedReconnect(connectionID: UUID, now: UInt64) throws {
        try checkWindow(now)
        guard phase == .pinnedReconnect, connectionID == pinnedConnection else { throw PairingError.wrongConnection }
        pinnedConnection = nil
        localCompleteSent = false
        peerComplete = false
        phase = trustWasCommitted ? .locallyCommitted : .pendingPin
    }

    /// Call only after the transport reports the Complete write was processed.
    public mutating func didSendComplete(contextID: Data, connectionID: UUID, now: UInt64) throws {
        try checkWindow(now)
        guard contextID == context?.id else { throw PairingError.contextMismatch }
        guard phase == .pinnedReconnect, connectionID == pinnedConnection else { throw PairingError.wrongConnection }
        localCompleteSent = true
    }

    public mutating func receiveComplete(contextID: Data, authenticatedPeer: DeviceID, connectionID: UUID, now: UInt64) throws {
        try checkWindow(now)
        try checkBinding(contextID, peer: authenticatedPeer)
        guard phase == .pinnedReconnect, connectionID == pinnedConnection else { throw PairingError.wrongConnection }
        peerComplete = true
    }

    public mutating func commitTrust(to store: inout PeerTrustStore, now: UInt64, date: Date = Date(), displayName: String? = nil) throws {
        try checkWindow(now)
        guard mayCommitTrust, let context, let peerID else { throw PairingError.incomplete }
        try store.trust(TrustedPeer(deviceID: peerID, pairingContextID: context.id, trustedAt: date, displayName: displayName))
        trustWasCommitted = true
        phase = .locallyCommitted
    }

    public mutating func cancelLocally(now: UInt64) throws {
        try checkWindow(now)
        close()
    }

    public mutating func receiveCancel(contextID: Data, authenticatedPeer: DeviceID, connectionID: UUID, now: UInt64) throws {
        try checkWindow(now)
        try checkBinding(contextID, peer: authenticatedPeer)
        guard connectionID == originalConnection || connectionID == pinnedConnection else { throw PairingError.wrongConnection }
        close()
    }

    public mutating func tick(now: UInt64) throws { try checkWindow(now) }

    public mutating func close() {
        phase = .closed
        context = nil
        localNonce = nil
        originalConnection = nil
        pinnedConnection = nil
        localVerified = false
        peerConfirmed = false
        localCompleteSent = false
        peerComplete = false
        trustWasCommitted = false
        deadline = 0
    }

    private var peerID: DeviceID? {
        guard let context else { return nil }
        return role == .initiator ? context.acceptor : context.initiator
    }

    private mutating func checkWindow(_ now: UInt64) throws {
        guard now >= lastNow else { close(); throw PairingError.clockRegression }
        lastNow = now
        guard phase != .closed else { throw PairingError.windowClosed }
        guard now < deadline else { close(); throw PairingError.expired }
    }

    private mutating func checkBinding(_ id: Data, peer: DeviceID) throws {
        guard id == context?.id else { close(); throw PairingError.contextMismatch }
        guard peer == peerID else { close(); throw PairingError.identityChanged }
    }
}

/// A durable local commit alone does not authorize business. Each NEW authenticated
/// session needs both Ready messages and matching random session/generation.
public struct SessionReadiness: Sendable {
    public private(set) var isActive = false
    private let sessionID: UUID
    private let generation: UInt64
    private let peer: DeviceID
    private var localReady = false
    private var remoteReady = false
    private var closed = false

    public init(peer: DeviceID, localTrust: TrustedPeer, sessionID: UUID, generation: UInt64) throws {
        guard peer == localTrust.deviceID, localTrust.status == .trusted, generation > 0 else { throw PairingError.incomplete }
        self.peer = peer
        self.sessionID = sessionID
        self.generation = generation
    }

    public mutating func markLocalReady() throws {
        guard !closed else { throw PairingError.invalidState }
        localReady = true
        isActive = remoteReady
    }

    public mutating func receiveReady(authenticatedPeer: DeviceID, sessionID: UUID, generation: UInt64, trusted: Bool) throws {
        guard !closed, peer == authenticatedPeer, self.sessionID == sessionID, self.generation == generation,
              trusted else { close(); throw PairingError.incomplete }
        remoteReady = true
        isActive = localReady
    }

    public mutating func close() { closed = true; isActive = false; localReady = false; remoteReady = false }
}
