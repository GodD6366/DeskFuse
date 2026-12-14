import Darwin
import Foundation

public enum PairingEffect: Sendable {
    case send(connection: UUID, message: PairingMessage)
    case startPinnedListener(peer: DeviceID, contextID: Data)
    case connectPinned(peer: DeviceID, contextID: Data, port: UInt16)
    case completed(TrustedPeer)
    case connectMain(peer: DeviceID, port: UInt16)
    case stop(String)
}
public struct PairingSnapshot: Equatable, Sendable {
    public let phase: PairingPhase
    public let local: DeviceID
    public let peer: DeviceID?
    public let contextID: Data?
    public let peerName: String?
    public let localVerified: Bool
    public let peerConfirmed: Bool
    public let deadlineMilliseconds: UInt64
    public let failure: String?
    public let localTrustCommitted: Bool
}
public struct PairingUpdate: Sendable {
    public let snapshot: PairingSnapshot
    public let effects: [PairingEffect]
}

/// Single owner of local pairing decisions AND synchronous durable trust commit.
/// No suspension inside a mutation/commit: a queued Cancel cannot interleave an
/// fsync with memory publication. Network/UI must feed it through one FIFO owner.
public actor PairingSession {
    private var coordinator: PairingCoordinator
    private var store: PeerTrustStore
    private let local: DeviceID
    private let role: PairingRole
    private let approval: PairingApproval
    private let localName: String
    private var peerName: String?
    private var pendingMainPort: UInt16?
    private var mainEndpointUsed = false
    private let now: @Sendable () -> UInt64
    private let deadline: UInt64
    private var initialConnection: UUID?
    private var initialPeer: DeviceID?
    private var pinnedConnection: UUID?
    private var helloReceived = false
    private var requestedListener = false
    private var announcedEndpoint = false
    private var requestedReconnect = false
    private var failure: String?
    private var committed: TrustedPeer?
    private var pinnedPort: UInt16?
    private var usedPinnedConnections: Set<UUID> = []
    private let directoryLease: PairingDirectoryLease
    private var ended = false

    private init(local: DeviceID, role: PairingRole, directory: URL, duration: UInt64, approval: PairingApproval, localName: String, now: @escaping @Sendable () -> UInt64) throws {
        guard (1...PairingCoordinator.windowMilliseconds).contains(duration) else { throw PairingError.invalidContext }
        guard PairingMessage.validDeviceName(localName) else { throw PairingWireError.malformed }
        self.local = local; self.role = role; self.now = now; self.approval = approval; self.localName = localName
        directoryLease = try PairingDirectoryLease(directory: directory)
        store = try PeerTrustStore(directory: directory)
        var coordinator = PairingCoordinator(localID: local, role: role)
        let start = now()
        guard start <= UInt64.max - duration else { throw PairingError.clockRegression }
        try coordinator.openWindow(now: start)
        self.coordinator = coordinator
        deadline = start + duration
    }
    @concurrent public static func open(local: DeviceID, role: PairingRole, directory: URL,
                                        duration: UInt64 = PairingCoordinator.windowMilliseconds,
                                        approval: PairingApproval = .fullFingerprint, localName: String = "Mac",
                                        now: @escaping @Sendable () -> UInt64 = { NativePairingClock.milliseconds }) async throws -> PairingSession {
        try PairingSession(local: local, role: role, directory: directory, duration: duration, approval: approval, localName: localName, now: now)
    }
    public func snapshot() -> PairingSnapshot {
        PairingSnapshot(phase: coordinator.phase, local: local, peer: coordinator.context.map { role == .initiator ? $0.acceptor : $0.initiator } ?? initialPeer,
                        contextID: coordinator.context?.id, peerName: peerName, localVerified: coordinator.localVerified, peerConfirmed: coordinator.peerConfirmed,
                        deadlineMilliseconds: deadline, failure: failure, localTrustCommitted: committed != nil)
    }
    public func trustedPeers() -> [TrustedPeer] { store.peers.values.filter { $0.status == .trusted } }

    /// Admits network-introduced peers through the active pairing session's
    /// exclusive directory lease so live pairing windows never drop mesh sync
    /// or overwrite newly admitted peers with a stale trust-store snapshot.
    public func admitNetworkMembers(_ records: [TrustedPeer]) throws -> (all: [TrustedPeer], added: [TrustedPeer]) {
        guard !ended else { throw PairingError.windowClosed }
        // Authentication identifies the direct peer before Hello/approval. A
        // concurrent introduction must not claim its trust slot in that gap.
        let added = try store.trustNetworkMembers(records.filter { $0.deviceID != initialPeer })
        let all = store.peers.values
            .filter { $0.status == .trusted }
            .sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
        return (all, added)
    }

    public func close() -> PairingUpdate {
        guard !ended else { return update([]) }
        let result = cancelLocally()
        ended = true
        directoryLease.release()
        return result
    }

    public func authenticatedInitial(peer: DeviceID, connection: UUID) -> PairingUpdate {
        perform {
            try live()
            guard initialConnection == nil, peer != local else { throw PairingError.wrongConnection }
            guard store.peers[peer] == nil else { throw PairingError.alreadyKnown }
            guard let nonce = coordinator.localNonce else { throw PairingError.invalidState }
            initialConnection = connection; initialPeer = peer
            var effects: [PairingEffect] = [.send(connection: connection, message: .hello(device: local, role: role, nonce: nonce))]
            if approval == .receiverConfirmation { effects.append(.send(connection: connection, message: .deviceName(localName))) }
            return effects
        }
    }
    public func authenticatedPinned(peer: DeviceID, connection: UUID) -> PairingUpdate {
        perform {
            try live()
            guard let context = coordinator.context, peer == coordinator.pendingPeerPin, pinnedConnection == nil else { throw PairingError.incomplete }
            guard usedPinnedConnections.count < 3, !usedPinnedConnections.contains(connection) else { throw PairingWireError.messageLimit }
            try coordinator.bindPinnedReconnect(contextID: context.id, authenticatedPeer: peer, connectionID: connection, now: now())
            pinnedConnection = connection
            usedPinnedConnections.insert(connection)
            return [.send(connection: connection, message: .complete(context.id))]
        }
    }
    public func receive(_ message: PairingMessage, peer: DeviceID, connection: UUID) -> PairingUpdate {
        perform {
            try live()
            guard peer == initialPeer else { throw PairingError.identityChanged }
            switch message {
            case let .hello(device, remoteRole, nonce):
                guard connection == initialConnection, !helloReceived, device == peer, remoteRole != role,
                      let localNonce = coordinator.localNonce else { throw PairingWireError.unexpectedMessage }
                let context = try PairingContext(initiator: role == .initiator ? local : peer, acceptor: role == .acceptor ? local : peer,
                                                 initiatorNonce: role == .initiator ? localNonce : nonce, acceptorNonce: role == .acceptor ? localNonce : nonce)
                try coordinator.observe(context, authenticatedPeer: peer, connectionID: connection, peerAlreadyKnown: store.peers[peer] != nil, now: now())
                helloReceived = true
                if approval == .receiverConfirmation, role == .initiator {
                    try coordinator.approveLocally(contextID: context.id, now: now())
                    return [.send(connection: connection, message: .confirm(context.id))]
                }
                return []
            case let .deviceName(name):
                guard connection == initialConnection, helloReceived, peerName == nil, PairingMessage.validDeviceName(name) else { throw PairingWireError.unexpectedMessage }
                peerName = name
                return []
            case let .confirm(context):
                try coordinator.receiveConfirm(contextID: context, authenticatedPeer: peer, connectionID: connection, now: now())
                return requestListenerIfReady()
            case let .pinnedEndpoint(context, port):
                guard role == .initiator, connection == initialConnection, coordinator.phase == .pendingPin,
                      context == coordinator.context?.id, !requestedReconnect, port > 0 else { throw PairingWireError.unexpectedMessage }
                requestedReconnect = true
                pinnedPort = port
                return [.connectPinned(peer: peer, contextID: context, port: port)]
            case let .complete(context):
                guard connection == pinnedConnection else { throw PairingError.wrongConnection }
                try coordinator.receiveComplete(contextID: context, authenticatedPeer: peer, connectionID: connection, now: now())
                return try commitIfReady()
            case let .mainEndpoint(context, port):
                guard approval == .receiverConfirmation, role == .initiator, connection == pinnedConnection,
                      context == coordinator.context?.id, pendingMainPort == nil, !mainEndpointUsed, port > 0 else { throw PairingWireError.unexpectedMessage }
                pendingMainPort = port
                if committed != nil { mainEndpointUsed = true; return [.connectMain(peer: peer, port: port)] }
                return []
            case let .cancel(context):
                // Cancel is not a remote unpair command after durable commit.
                guard committed == nil else { return [] }
                try coordinator.receiveCancel(contextID: context, authenticatedPeer: peer, connectionID: connection, now: now())
                return [.stop("peer-cancelled")]
            }
        }
    }
    /// Only a local UI/OOB action may call this. Wire Confirm never calls it.
    public func verifyLocally(fullFingerprint: String) -> PairingUpdate {
        do {
            try live()
            if coordinator.localVerified { return update([]) }
            guard approval == .fullFingerprint else { throw PairingError.invalidState }
            guard fullFingerprint.utf8.count <= 256 else { throw IdentityError.invalidFingerprint }
            try coordinator.verifyLocally(fullFingerprint: fullFingerprint, now: now())
            failure = nil
            guard let connection = initialConnection, let context = coordinator.context else { throw PairingError.invalidState }
            return update([.send(connection: connection, message: .confirm(context.id))] + requestListenerIfReady())
        } catch PairingError.fingerprintMismatch {
            failure = PairingError.fingerprintMismatch.rawValue; return update([])
        } catch IdentityError.invalidFingerprint {
            failure = "invalidFingerprint"; return update([])
        } catch { return fail(error) }
    }
    /// Called only by the receiving Mac's local Allow action, bound to the
    /// dialog's original context so a stale click cannot approve a new request.
    public func approveLocally(contextID: Data) -> PairingUpdate {
        perform {
            try live()
            guard approval == .receiverConfirmation, role == .acceptor,
                  peerName != nil, coordinator.peerConfirmed,
                  let connection = initialConnection, contextID == coordinator.context?.id else { throw PairingError.invalidState }
            if coordinator.localVerified { return [] }
            try coordinator.approveLocally(contextID: contextID, now: now())
            return [.send(connection: connection, message: .confirm(contextID))] + requestListenerIfReady()
        }
    }
    public func mainListenerReady(port: UInt16) -> PairingUpdate {
        perform {
            try live()
            guard approval == .receiverConfirmation, role == .acceptor, committed != nil,
                  !mainEndpointUsed, let context = coordinator.context, let connection = pinnedConnection, port > 0 else { throw PairingError.invalidState }
            mainEndpointUsed = true
            return [.send(connection: connection, message: .mainEndpoint(contextID: context.id, port: port))]
        }
    }
    public func pinnedListenerReady(port: UInt16) -> PairingUpdate {
        perform {
            try live()
            guard role == .acceptor, coordinator.phase == .pendingPin, requestedListener, !announcedEndpoint,
                  let context = coordinator.context, let connection = initialConnection, port > 0 else { throw PairingError.invalidState }
            announcedEndpoint = true
            return [.send(connection: connection, message: .pinnedEndpoint(contextID: context.id, port: port))]
        }
    }
    /// Comes only from the actual transport's processed-write receipt.
    public func didWrite(_ message: PairingMessage, connection: UUID) -> PairingUpdate {
        guard case let .complete(context) = message else { return update([]) }
        if coordinator.phase == .locallyCommitted { return update([]) }
        return perform {
            try live()
            try coordinator.didSendComplete(contextID: context, connectionID: connection, now: now())
            return try commitIfReady()
        }
    }
    public func cancelLocally() -> PairingUpdate {
        // Unpair is a separate authorized local operation, not Cancel.
        if committed != nil || coordinator.phase == .closed { return update([]) }
        var effects: [PairingEffect] = []
        if let context = coordinator.context {
            for connection in [initialConnection, pinnedConnection].compactMap({ $0 }) { effects.append(.send(connection: connection, message: .cancel(context.id))) }
        }
        coordinator.close()
        failure = nil
        return update(effects + [.stop("local-cancelled")])
    }
    public func connectionClosed(_ connection: UUID, reason: String) -> PairingUpdate {
        if connection == pinnedConnection {
            return perform {
                try live()
                if coordinator.phase == .pinnedReconnect { try coordinator.abandonPinnedReconnect(connectionID: connection, now: now()) }
                pinnedConnection = nil
                if role == .initiator, usedPinnedConnections.count < 3, let port = pinnedPort,
                   let peer = coordinator.pendingPeerPin, let context = coordinator.context {
                    return [.connectPinned(peer: peer, contextID: context.id, port: port)]
                }
                if role == .acceptor, usedPinnedConnections.count < 3 { return [] }
                throw PairingError.incomplete
            }
        }
        if committed != nil { return update([]) }
        guard connection == initialConnection || connection == pinnedConnection else { return update([]) }
        // Once a new pinned connection exists, the original pairing stream can
        // close without interrupting Complete. This never grants business.
        if connection == initialConnection, pinnedConnection != nil { return update([]) }
        return fail(PairingError.incomplete, suffix: reason)
    }
    public func tick() -> PairingUpdate {
        if committed != nil || coordinator.phase == .closed { return update([]) }
        return perform { try live(); return [] }
    }
    private func live() throws {
        guard !ended else { throw PairingError.windowClosed }
        guard now() < deadline else { throw PairingError.expired }
        try coordinator.tick(now: now())
    }
    private func requestListenerIfReady() -> [PairingEffect] {
        guard role == .acceptor, coordinator.phase == .pendingPin, !requestedListener,
              let peer = coordinator.pendingPeerPin, let context = coordinator.context else { return [] }
        requestedListener = true
        return [.startPinnedListener(peer: peer, contextID: context.id)]
    }
    private func commitIfReady() throws -> [PairingEffect] {
        guard coordinator.mayCommitTrust else { return [] }
        try coordinator.commitTrust(to: &store, now: now(), displayName: peerName)
        guard let peer = coordinator.pendingPeerPin, let record = store.trusted(peer) else { throw PairingError.incomplete }
        committed = record
        var effects: [PairingEffect] = [.completed(record)]
        if let port = pendingMainPort, !mainEndpointUsed { mainEndpointUsed = true; effects.append(.connectMain(peer: peer, port: port)) }
        return effects
    }
    private func perform(_ action: () throws -> [PairingEffect]) -> PairingUpdate {
        do { return update(try action()) }
        catch { return fail(error) }
    }
    private func fail(_ error: any Error, suffix: String? = nil) -> PairingUpdate {
        failure = String(describing: error) + (suffix.map { ":" + String($0.prefix(256)) } ?? "")
        coordinator.close()
        return update([.stop(failure ?? "failed")])
    }
    private func update(_ effects: [PairingEffect]) -> PairingUpdate { PairingUpdate(snapshot: snapshot(), effects: effects) }
}

/// Do not let two process-local actors commit stale snapshots to one trust file.
/// Read-only PeerTrustStore inspection remains available for diagnostics/tests.
final class PairingDirectoryLease {
    private var descriptor: Int32
    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else { throw PairingError.insecureDirectory }
        let fd = open(directory.appendingPathComponent("pairing.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PairingError.insecureDirectory }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw PairingError.trustStoreBusy }
        descriptor = fd
    }
    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1
    }
    deinit { release() }
}
