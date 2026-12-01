import Foundation
import Synchronization
import Testing
@testable import DeskFuseCore

private let pairFirst = try! DeviceID(spkiSHA256: Array(repeating: 31, count: 32))
private let pairSecond = try! DeviceID(spkiSHA256: Array(repeating: 32, count: 32))
private struct PairSessionFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-pair-session-\(UUID())")
    let firstConnection = UUID()
    let secondConnection = UUID()
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func open() async throws -> (PairingSession, PairingSession) {
        (try await PairingSession.open(local: pairFirst, role: .initiator, directory: directory.appendingPathComponent("first")),
         try await PairingSession.open(local: pairSecond, role: .acceptor, directory: directory.appendingPathComponent("second")))
    }
    func hello(_ first: PairingSession, _ second: PairingSession) async throws {
        let fromFirst = try #require(sent(await first.authenticatedInitial(peer: pairSecond, connection: firstConnection)).first)
        let fromSecond = try #require(sent(await second.authenticatedInitial(peer: pairFirst, connection: secondConnection)).first)
        #expect(await first.receive(fromSecond, peer: pairSecond, connection: firstConnection).snapshot.phase == .peerObserved)
        #expect(await second.receive(fromFirst, peer: pairFirst, connection: secondConnection).snapshot.phase == .peerObserved)
    }
    func confirm(_ first: PairingSession, _ second: PairingSession) async throws {
        let firstConfirm = try #require(sent(await first.verifyLocally(fullFingerprint: pairSecond.displayFingerprint)).first)
        let received = await second.receive(firstConfirm, peer: pairFirst, connection: secondConnection)
        #expect(!received.snapshot.localVerified && received.snapshot.peerConfirmed && received.snapshot.phase == .peerObserved)
        #expect(!received.effects.contains { if case .startPinnedListener = $0 { true } else { false } })
        let secondUpdate = await second.verifyLocally(fullFingerprint: pairFirst.displayFingerprint)
        #expect(secondUpdate.effects.contains { if case .startPinnedListener = $0 { true } else { false } })
        let secondConfirm = try #require(sent(secondUpdate).first)
        #expect(await first.receive(secondConfirm, peer: pairSecond, connection: firstConnection).snapshot.phase == .pendingPin)
        let endpoint = try #require(sent(await second.pinnedListenerReady(port: 14831)).first)
        let reconnect = await first.receive(endpoint, peer: pairSecond, connection: firstConnection)
        #expect(reconnect.effects.contains { if case .connectPinned = $0 { true } else { false } })
    }
}
private func sent(_ update: PairingUpdate) -> [PairingMessage] {
    update.effects.compactMap { if case let .send(_, message) = $0 { message } else { nil } }
}

@Suite("Restricted pairing messages and durable session owner")
struct PairingSessionTests {
    @Test func everyMessageSurvivesSplitsAndRejectsExtraBytes() throws {
        let context = Data(repeating: 5, count: 32)
        let messages: [PairingMessage] = [.hello(device: pairFirst, role: .initiator, nonce: Data(repeating: 3, count: 32)),
                                          .confirm(context), .cancel(context), .pinnedEndpoint(contextID: context, port: 65535), .complete(context)]
        let bytes = try messages.reduce(into: Data()) { $0.append(try $1.framed()) }
        for split in 0...bytes.count {
            var decoder = try ControlMessageDecoder(maximum: PairingMessage.maximumBodyBytes)
            let bodies = try decoder.append(Data(bytes.prefix(split)), now: 1) + decoder.append(Data(bytes.dropFirst(split)), now: 2)
            #expect(try bodies.map(PairingMessage.decode) == messages)
        }
        for message in messages {
            let body = try Data(message.framed().dropFirst(4))
            #expect(throws: PairingWireError.malformed) { try PairingMessage.decode(body + Data([0])) }
            #expect(throws: PairingWireError.malformed) { try PairingMessage.decode(Data(body.dropLast())) }
        }
    }
    @Test func malformedRoleVersionDomainAndEndpointAreRejected() throws {
        let valid = try Data(PairingMessage.hello(device: pairFirst, role: .acceptor, nonce: Data(repeating: 3, count: 32)).framed().dropFirst(4))
        for offset in [0, 8, 11] {
            var bad = valid; bad[offset] = 255
            #expect(throws: PairingWireError.malformed) { try PairingMessage.decode(bad) }
        }
        var version = valid; version[9] = 1
        #expect(throws: PairingWireError.unsupportedVersion) { try PairingMessage.decode(version) }
        #expect(throws: PairingWireError.malformed) { try PairingMessage.confirm(Data([1])).framed() }
        #expect(throws: PairingWireError.malformed) { try PairingMessage.pinnedEndpoint(contextID: Data(repeating: 0, count: 32), port: 0).framed() }
        #expect(throws: PairingWireError.malformed) { try PairingMessage.hello(device: pairFirst, role: .initiator, nonce: Data()).framed() }
    }
    @Test func trustWaitsForLocalVerificationNewConnectionAndProcessedCompleteWrite() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        #expect(await first.trustedPeers().isEmpty)
        #expect(await second.trustedPeers().isEmpty)
        try await fixture.confirm(first, second)
        let firstPinned = UUID(), secondPinned = UUID()
        let firstComplete = try #require(sent(await first.authenticatedPinned(peer: pairSecond, connection: firstPinned)).first)
        let secondComplete = try #require(sent(await second.authenticatedPinned(peer: pairFirst, connection: secondPinned)).first)
        _ = await first.receive(secondComplete, peer: pairSecond, connection: firstPinned)
        _ = await second.receive(firstComplete, peer: pairFirst, connection: secondPinned)
        #expect(await first.trustedPeers().isEmpty)
        #expect(await second.trustedPeers().isEmpty)
        #expect(await first.didWrite(firstComplete, connection: firstPinned).snapshot.localTrustCommitted)
        #expect(await second.didWrite(secondComplete, connection: secondPinned).snapshot.localTrustCommitted)
        let storedFirst = try PeerTrustStore(directory: fixture.directory.appendingPathComponent("first"))
        let storedSecond = try PeerTrustStore(directory: fixture.directory.appendingPathComponent("second"))
        #expect(storedFirst.trusted(pairSecond)?.pairingContextID == storedSecond.trusted(pairFirst)?.pairingContextID)
        #expect(storedFirst.trusted(pairSecond) != nil && storedSecond.trusted(pairFirst) != nil)
        _ = await first.cancelLocally()
        #expect(await first.trustedPeers().count == 1) // Cancel is not unpair.
    }
    @Test func wrongFingerprintCanBeCorrectedButRemoteConfirmNeverVerifiesLocally() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        let bad = await first.verifyLocally(fullFingerprint: pairFirst.fingerprint)
        #expect(bad.snapshot.failure == "fingerprintMismatch" && !bad.snapshot.localVerified && bad.snapshot.phase == .peerObserved)
        #expect(await first.tick().snapshot.failure == "fingerprintMismatch")
        let corrected = await first.verifyLocally(fullFingerprint: pairSecond.fingerprint)
        #expect(corrected.snapshot.localVerified && corrected.snapshot.failure == nil)
        let confirm = try #require(sent(corrected).first)
        let remote = await second.receive(confirm, peer: pairFirst, connection: fixture.secondConnection)
        #expect(remote.snapshot.peerConfirmed && !remote.snapshot.localVerified && !remote.snapshot.localTrustCommitted)
        #expect(await second.trustedPeers().isEmpty)
    }
    @Test func completeOnOriginalConnectionAndWrongAuthenticatedIdentityNeverCommit() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        try await fixture.confirm(first, second)
        let context = try #require(await first.snapshot().contextID)
        let rejected = await first.receive(.complete(context), peer: pairSecond, connection: fixture.firstConnection)
        #expect(rejected.snapshot.phase == .closed && !rejected.snapshot.localTrustCommitted)
        let invalid = await second.authenticatedPinned(peer: pairSecond, connection: UUID())
        #expect(invalid.snapshot.phase == .closed && !invalid.snapshot.localTrustCommitted)
        #expect(await first.trustedPeers().isEmpty)
        #expect(await second.trustedPeers().isEmpty)
    }
    @Test func oneSidedCommitCanRecoverInsideSameWindowWithoutRewritingTrust() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        try await fixture.confirm(first, second)
        let oldFirst = UUID(), oldSecond = UUID()
        let firstComplete = try #require(sent(await first.authenticatedPinned(peer: pairSecond, connection: oldFirst)).first)
        let secondComplete = try #require(sent(await second.authenticatedPinned(peer: pairFirst, connection: oldSecond)).first)
        _ = await first.receive(secondComplete, peer: pairSecond, connection: oldFirst)
        _ = await second.receive(firstComplete, peer: pairFirst, connection: oldSecond)
        _ = await first.didWrite(firstComplete, connection: oldFirst)
        let originalRecord = try #require(await first.trustedPeers().first)
        #expect(await second.trustedPeers().isEmpty)
        let retry = await first.connectionClosed(oldFirst, reason: "test-drop")
        #expect(retry.effects.contains { if case .connectPinned = $0 { true } else { false } })
        #expect(await second.connectionClosed(oldSecond, reason: "test-drop").snapshot.phase == .pendingPin)
        let newFirst = UUID(), newSecond = UUID()
        let retriedFirst = try #require(sent(await first.authenticatedPinned(peer: pairSecond, connection: newFirst)).first)
        let retriedSecond = try #require(sent(await second.authenticatedPinned(peer: pairFirst, connection: newSecond)).first)
        _ = await first.receive(retriedSecond, peer: pairSecond, connection: newFirst)
        _ = await second.receive(retriedFirst, peer: pairFirst, connection: newSecond)
        _ = await first.didWrite(retriedFirst, connection: newFirst)
        _ = await second.didWrite(retriedSecond, connection: newSecond)
        #expect(await first.trustedPeers().first == originalRecord)
        #expect(await second.trustedPeers().count == 1)
    }
    @Test func shortWindowExpiresWithoutTrafficAndKnownPinsAreNotOverwritten() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let clock = Mutex<UInt64>(0)
        let session = try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory, duration: 100, now: { clock.withLock { $0 } })
        clock.withLock { $0 = 100 }
        let expired = await session.tick()
        #expect(expired.snapshot.phase == .closed && expired.snapshot.failure == "expired")
        _ = await session.close()
        var known = try PeerTrustStore(directory: fixture.directory)
        let record = TrustedPeer(deviceID: pairSecond, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date())
        try known.trust(record)
        let retry = try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory)
        let rejected = await retry.authenticatedInitial(peer: pairSecond, connection: UUID())
        #expect(rejected.snapshot.failure == "alreadyKnown" && rejected.snapshot.phase == .closed)
        #expect(await retry.cancelLocally().snapshot.failure == "alreadyKnown")
        #expect(await retry.trustedPeers().first == record)
    }
    @Test func oldConnectionCompleteReceiptCannotCommitAfterReconnect() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        try await fixture.confirm(first, second)
        let old = UUID()
        let complete = try #require(sent(await first.authenticatedPinned(peer: pairSecond, connection: old)).first)
        _ = await first.connectionClosed(old, reason: "lost")
        _ = await first.authenticatedPinned(peer: pairSecond, connection: UUID())
        let rejected = await first.didWrite(complete, connection: old)
        #expect(rejected.snapshot.phase == .closed && rejected.snapshot.failure == "wrongConnection")
        #expect(await first.trustedPeers().isEmpty)
    }
    @Test func pendingPinDoesNotSurviveNewProcessSessionAndCancelledWindowCannotCommit() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        try await fixture.confirm(first, second)
        let pending = try #require(await first.snapshot().contextID)
        _ = await first.close()
        let restarted = try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory.appendingPathComponent("first"))
        let rejected = await restarted.authenticatedPinned(peer: pairSecond, connection: UUID())
        #expect(rejected.snapshot.phase == .closed && !rejected.snapshot.localTrustCommitted)
        _ = await first.cancelLocally()
        let late = await first.receive(.complete(pending), peer: pairSecond, connection: UUID())
        #expect(late.snapshot.phase == .closed && !late.snapshot.localTrustCommitted)
        #expect(await first.trustedPeers().isEmpty)
    }
    @Test func trustDirectoryHasOneLiveMutationOwnerAndCloseReleasesItsLease() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let first = try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory)
        await #expect(throws: PairingError.trustStoreBusy) {
            try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory)
        }
        await #expect(throws: PairingError.trustStoreBusy) { try await PeerTrustAdministration.forgetLocally(pairSecond, directory: fixture.directory) }
        _ = await first.close()
        let next = try await PairingSession.open(local: pairFirst, role: .initiator, directory: fixture.directory)
        #expect(await next.snapshot().phase == .pairingWindow)
        _ = await next.close()
    }
    @Test func explicitLocalForgetKeepsOtherPeersAndDoesNotChangeRemoteStore() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        var store = try PeerTrustStore(directory: fixture.directory)
        let other = try DeviceID(spkiSHA256: Array(repeating: 99, count: 32))
        try store.trust(TrustedPeer(deviceID: pairSecond, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date()))
        try store.trust(TrustedPeer(deviceID: other, pairingContextID: Data(repeating: 2, count: 32), trustedAt: Date()))
        let left = try await PeerTrustAdministration.forgetLocally(pairSecond, directory: fixture.directory)
        #expect(left.map(\.deviceID) == [other])
        #expect(try await PeerTrustAdministration.list(directory: fixture.directory).map(\.deviceID) == [other])
        #expect(try await PeerTrustAdministration.forgetLocally(pairSecond, directory: fixture.directory).map(\.deviceID) == [other])
    }
    @Test func persistenceFailureDoesNotPublishTrustOrCompleteSuccess() async throws {
        let fixture = PairSessionFixture()
        defer { fixture.remove() }
        let (first, second) = try await fixture.open()
        try await fixture.hello(first, second)
        try await fixture.confirm(first, second)
        let firstID = UUID(), secondID = UUID()
        let firstComplete = try #require(sent(await first.authenticatedPinned(peer: pairSecond, connection: firstID)).first)
        let secondComplete = try #require(sent(await second.authenticatedPinned(peer: pairFirst, connection: secondID)).first)
        _ = await first.receive(secondComplete, peer: pairSecond, connection: firstID)
        let trustDirectory = fixture.directory.appendingPathComponent("first")
        try FileManager.default.createDirectory(at: trustDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trustDirectory.path)
        let failed = await first.didWrite(firstComplete, connection: firstID)
        #expect(failed.snapshot.phase == .closed && failed.snapshot.failure == "insecureDirectory" && !failed.snapshot.localTrustCommitted)
        #expect(await first.trustedPeers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: trustDirectory.appendingPathComponent("trusted-peers.json").path))
    }
}
