import Foundation
import Testing
@testable import DeskFuseCore

private struct PairingFixture {
    let first = try! DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
    let second = try! DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
    let connection = UUID()
    let pinned = UUID()
    var a: PairingCoordinator
    var b: PairingCoordinator
    let context: PairingContext

    init() throws {
        a = PairingCoordinator(localID: first, role: .initiator)
        b = PairingCoordinator(localID: second, role: .acceptor)
        try a.openWindow(now: 0)
        try b.openWindow(now: 0)
        context = try PairingContext(initiator: first, acceptor: second,
                                     initiatorNonce: #require(a.localNonce), acceptorNonce: #require(b.localNonce))
        try a.observe(context, authenticatedPeer: second, connectionID: connection, peerAlreadyKnown: false, now: 1)
        try b.observe(context, authenticatedPeer: first, connectionID: connection, peerAlreadyKnown: false, now: 1)
    }

    mutating func confirmBoth() throws {
        try a.verifyLocally(fullFingerprint: second.displayFingerprint, now: 2)
        try b.verifyLocally(fullFingerprint: first.displayFingerprint, now: 2)
        try a.receiveConfirm(contextID: context.id, authenticatedPeer: second, connectionID: connection, now: 3)
        try b.receiveConfirm(contextID: context.id, authenticatedPeer: first, connectionID: connection, now: 3)
    }

    mutating func completeBoth() throws {
        try confirmBoth()
        try a.bindPinnedReconnect(contextID: context.id, authenticatedPeer: second, connectionID: pinned, now: 4)
        try b.bindPinnedReconnect(contextID: context.id, authenticatedPeer: first, connectionID: pinned, now: 4)
        try a.didSendComplete(contextID: context.id, connectionID: pinned, now: 5)
        try b.didSendComplete(contextID: context.id, connectionID: pinned, now: 5)
        try a.receiveComplete(contextID: context.id, authenticatedPeer: second, connectionID: pinned, now: 6)
        try b.receiveComplete(contextID: context.id, authenticatedPeer: first, connectionID: pinned, now: 6)
    }
}

private struct TemporaryStore {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-trust-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    func remove() throws { try FileManager.default.removeItem(at: directory) }
}

@Suite("Pairing authorization and durable trust")
struct PairingTests {
    @Test func remoteConfirmNeverReplacesLocalFingerprintVerification() throws {
        var f = try PairingFixture()
        try f.a.receiveConfirm(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.connection, now: 2)
        #expect(f.a.peerConfirmed)
        #expect(!f.a.localVerified)
        #expect(f.a.phase == .peerObserved)
        #expect(f.a.pendingPeerPin == nil)
        #expect(throws: PairingError.invalidState) {
            try f.a.bindPinnedReconnect(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.pinned, now: 3)
        }
        try f.a.verifyLocally(fullFingerprint: f.second.fingerprint, now: 4)
        #expect(f.a.phase == .pendingPin)
    }

    @Test func completeRequiresNewPinnedConnectionAndBothDirections() throws {
        var f = try PairingFixture()
        try f.confirmBoth()
        #expect(!f.a.mayCommitTrust)
        #expect(throws: PairingError.wrongConnection) {
            try f.a.bindPinnedReconnect(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.connection, now: 4)
        }
        try f.a.bindPinnedReconnect(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.pinned, now: 5)
        try f.a.receiveComplete(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.pinned, now: 6)
        #expect(!f.a.mayCommitTrust)
        try f.a.didSendComplete(contextID: f.context.id, connectionID: f.pinned, now: 7)
        #expect(f.a.mayCommitTrust)
    }

    @Test func durableCommitStillNeedsMutualReadyOnMatchingNewSession() throws {
        let temp = try TemporaryStore()
        defer { try? temp.remove() }
        var store = try PeerTrustStore(directory: temp.directory)
        var f = try PairingFixture()
        try f.completeBoth()
        try f.a.commitTrust(to: &store, now: 7)
        #expect(f.a.phase == .locallyCommitted)
        let reloaded = try PeerTrustStore(directory: temp.directory)
        let record = try #require(reloaded.trusted(f.second))
        #expect(record.pairingContextID == f.context.id)
        let session = UUID()
        var readiness = try SessionReadiness(peer: f.second, localTrust: record, sessionID: session, generation: 1)
        #expect(!readiness.isActive)
        try readiness.markLocalReady()
        #expect(!readiness.isActive)
        try readiness.receiveReady(authenticatedPeer: f.second, sessionID: session, generation: 1, trusted: true)
        #expect(readiness.isActive)
        readiness.close()
        #expect(!readiness.isActive)
        #expect(throws: PairingError.invalidState) { try readiness.markLocalReady() }
        let attrs = try FileManager.default.attributesOfItem(atPath: temp.directory.appendingPathComponent("trusted-peers.json").path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func oneSidedCommitAndPeerRestartDoNotAuthorizeBusiness() throws {
        let temp = try TemporaryStore()
        defer { try? temp.remove() }
        var store = try PeerTrustStore(directory: temp.directory)
        var f = try PairingFixture()
        try f.completeBoth()
        try f.a.commitTrust(to: &store, now: 7)
        // B lost all pending state before its durable transaction.
        f.b = PairingCoordinator(localID: f.second, role: .acceptor)
        #expect(f.b.pendingPeerPin == nil)
        #expect(throws: PairingError.windowClosed) {
            try f.b.receiveComplete(contextID: f.context.id, authenticatedPeer: f.first, connectionID: f.pinned, now: 8)
        }
        let record = try #require(store.trusted(f.second))
        let session = UUID()
        var readiness = try SessionReadiness(peer: f.second, localTrust: record, sessionID: session, generation: 1)
        try readiness.markLocalReady()
        #expect(throws: PairingError.incomplete) {
            try readiness.receiveReady(authenticatedPeer: f.second, sessionID: session, generation: 1, trusted: false)
        }
        #expect(!readiness.isActive)
    }

    @Test func commitCanRetryWithinWindowWithoutOverwritingTrust() throws {
        let temp = try TemporaryStore()
        defer { try? temp.remove() }
        var store = try PeerTrustStore(directory: temp.directory)
        var f = try PairingFixture()
        try f.completeBoth()
        try f.a.commitTrust(to: &store, now: 7)
        let original = store.trusted(f.second)
        let retry = UUID()
        try f.a.bindPinnedReconnect(contextID: f.context.id, authenticatedPeer: f.second, connectionID: retry, now: 8)
        try f.a.didSendComplete(contextID: f.context.id, connectionID: retry, now: 9)
        try f.a.receiveComplete(contextID: f.context.id, authenticatedPeer: f.second, connectionID: retry, now: 10)
        try f.a.commitTrust(to: &store, now: 11)
        #expect(store.trusted(f.second) == original)
        #expect(store.peers.count == 1)
    }

    @Test func cancelTimeoutAndClockRegressionErasePendingPin() throws {
        for reason in 0..<3 {
            var f = try PairingFixture()
            try f.confirmBoth()
            switch reason {
            case 0: try f.a.cancelLocally(now: 4)
            case 1: #expect(throws: PairingError.expired) { try f.a.tick(now: 120_000) }
            default: #expect(throws: PairingError.clockRegression) { try f.a.tick(now: 2) }
            }
            #expect(f.a.phase == .closed)
            #expect(f.a.context == nil)
            #expect(f.a.localNonce == nil)
            #expect(f.a.pendingPeerPin == nil)
        }
    }

    @Test(arguments: 0..<3) func contextAndIdentityReplacementClosePairing(field: Int) throws {
        var f = try PairingFixture()
        let wrong = try DeviceID(spkiSHA256: Array(repeating: 3, count: 32))
        let changed = try PairingContext(initiator: f.first, acceptor: field == 0 ? wrong : f.second,
                                         initiatorNonce: field == 1 ? Data(repeating: 4, count: 32) : f.context.initiatorNonce,
                                         acceptorNonce: field == 2 ? Data(repeating: 5, count: 32) : f.context.acceptorNonce)
        #expect(throws: (any Error).self) {
            try f.a.observe(changed, authenticatedPeer: changed.acceptor, connectionID: f.connection, peerAlreadyKnown: false, now: 2)
        }
        #expect(f.a.phase == .closed)
    }

    @Test func confirmationForAnotherContextCannotBeReplayed() throws {
        var f = try PairingFixture()
        #expect(throws: PairingError.contextMismatch) {
            try f.a.receiveConfirm(contextID: Data(repeating: 99, count: 32), authenticatedPeer: f.second,
                                   connectionID: f.connection, now: 2)
        }
        #expect(f.a.phase == .closed)
    }

    @Test func fullContextDigestBindsRolesVersionIdentitiesAndNonces() throws {
        let f = try PairingFixture()
        let reversed = try PairingContext(initiator: f.second, acceptor: f.first,
                                          initiatorNonce: f.context.acceptorNonce, acceptorNonce: f.context.initiatorNonce)
        #expect(f.context.id.count == 32)
        #expect(f.context.id != reversed.id)
        #expect(throws: PairingError.invalidContext) {
            try PairingContext(initiator: f.first, acceptor: f.second, initiatorNonce: Data(), acceptorNonce: Data())
        }
    }

    @Test func revokedPinsStayRevokedAndRequireExplicitLocalForget() throws {
        let temp = try TemporaryStore()
        defer { try? temp.remove() }
        var store = try PeerTrustStore(directory: temp.directory)
        let f = try PairingFixture()
        let record = TrustedPeer(deviceID: f.second, pairingContextID: f.context.id, trustedAt: Date())
        try store.trust(record)
        try store.revoke(f.second)
        #expect(store.trusted(f.second) == nil)
        #expect(try PeerTrustStore(directory: temp.directory).peers[f.second]?.status == .revoked)
        #expect(throws: PairingError.trustConflict) { try store.trust(record) }
        try store.forget(f.second)
        try store.trust(record)
        #expect(store.trusted(f.second) != nil)
    }

    @Test func failedPersistenceDoesNotPublishInMemoryTrust() throws {
        let temp = try TemporaryStore()
        defer { try? temp.remove() }
        let blocker = temp.directory.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocker)
        var store = try PeerTrustStore(directory: blocker.appendingPathComponent("child"))
        var f = try PairingFixture()
        try f.completeBoth()
        #expect(throws: (any Error).self) { try f.a.commitTrust(to: &store, now: 7) }
        #expect(store.peers.isEmpty)
        #expect(f.a.phase == .pinnedReconnect)
    }

    @Test func readyCannotCrossSessionGenerationOrIdentity() throws {
        let f = try PairingFixture()
        let record = TrustedPeer(deviceID: f.second, pairingContextID: f.context.id, trustedAt: Date())
        let session = UUID()
        for field in 0..<3 {
            var readiness = try SessionReadiness(peer: f.second, localTrust: record, sessionID: session, generation: 1)
            try readiness.markLocalReady()
            #expect(throws: PairingError.incomplete) {
                try readiness.receiveReady(authenticatedPeer: field == 0 ? f.first : f.second,
                                            sessionID: field == 1 ? UUID() : session, generation: field == 2 ? 2 : 1, trusted: true)
            }
            #expect(!readiness.isActive)
        }
    }

    @Test func remoteCancellationRequiresContextIdentityAndOwningConnection() throws {
        var f = try PairingFixture()
        #expect(throws: PairingError.wrongConnection) {
            try f.a.receiveCancel(contextID: f.context.id, authenticatedPeer: f.second, connectionID: UUID(), now: 2)
        }
        #expect(f.a.phase == .peerObserved)
        try f.a.receiveCancel(contextID: f.context.id, authenticatedPeer: f.second, connectionID: f.connection, now: 3)
        #expect(f.a.phase == .closed)
    }
}
