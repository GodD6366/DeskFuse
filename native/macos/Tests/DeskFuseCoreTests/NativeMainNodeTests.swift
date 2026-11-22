import Foundation
import Network
import Testing
@testable import DeskFuseCore

@MainActor
private struct MainNodeFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-main-owner-tests-\(UUID())")
    let first: NativeIdentity
    let second: NativeIdentity
    var firstDirectory: URL { directory.appendingPathComponent("first") }
    var secondDirectory: URL { directory.appendingPathComponent("second") }
    init() throws { first = try .ephemeral(); second = try .ephemeral() }
    func trust(firstSide: Bool = true, peer: DeviceID? = nil, context: UInt8 = 8) throws {
        var store = try PeerTrustStore(directory: firstSide ? firstDirectory : secondDirectory)
        try store.trust(TrustedPeer(deviceID: peer ?? (firstSide ? second.deviceID : first.deviceID), pairingContextID: Data(repeating: context, count: 32), trustedAt: Date()))
    }
    func pair(options: ControlSessionOptions = .init(capabilities: [.heartbeat])) async throws -> (NativeMainNode, NativeMainNode) {
        try trust(); try trust(firstSide: false)
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDirectory, options: options)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDirectory, options: options)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }
}

@Suite("Trusted main owner and revocation")
@MainActor
struct NativeMainNodeTests {
    @Test func savedTrustDoesNotMeanActiveAndDefaultOwnerDoesNotGrantBusinessProbe() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)
        let prepared = try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        #expect(prepared.snapshot.phase == .prepared && !prepared.isActive)
        await #expect(throws: ControlProtocolError.notReady) { try await prepared.sendDeliveryProbe(Data([1])) }
        prepared.close()
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        #expect(client.snapshot.binding != nil && client.snapshot.binding == server.snapshot.binding)
        await #expect(throws: ControlProtocolError.unsupportedCapability) { try await client.sendDeliveryProbe(Data([1])) }
        #expect(client.isActive && server.isActive)
    }
    @Test func oneSidedTrustAndStaleDeviceListCannotOpenOwner() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(firstSide: false)
        await #expect(throws: PairingError.incomplete) {
            try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        }
        try fixture.trust()
        let stale = try await PeerTrustAdministration.list(directory: fixture.firstDirectory)
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        #expect(stale.count == 1)
        await #expect(throws: PairingError.incomplete) {
            try await NativeMainNode.open(identity: fixture.first, peer: stale[0].deviceID, directory: fixture.firstDirectory)
        }
    }
    @Test func explicitCloseIsImmediateAndRemoteEOFClosesOnce() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init())
        defer { client.close(); server.close() }
        var clientClosures = 0, serverClosures = 0
        client.onClosed = { _ in clientClosures += 1 }
        server.onClosed = { _ in serverClosures += 1 }
        var received: Data?
        server.onDeliveryProbe = { received = $0 }
        let payload = Data("trusted-main-business-probe".utf8)
        try await client.sendDeliveryProbe(payload)
        try await fixture.wait { received != nil }
        #expect(received == payload)
        let oldBinding = client.snapshot.binding
        client.close(reason: "local-unpaired")
        #expect(!client.isActive && client.isStopped && clientClosures == 1)
        try await fixture.wait { server.isStopped }
        client.close(); server.close()
        #expect(clientClosures == 1 && serverClosures == 1)
        let (nextClient, nextServer) = try await fixture.pair()
        defer { nextClient.close(); nextServer.close() }
        #expect(nextClient.snapshot.binding != oldBinding)
    }
    @Test func persistentRemovalClosesActiveConnectionWithoutANewPacket() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(client.snapshot.reason == "trust-record-changed")
        #expect(!client.isActive && !server.isActive)
    }
    @Test func samePinWithDifferentPairingContextCannotKeepOldMainActive() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        try fixture.trust(context: 99)
        await client.refreshTrust()
        #expect(client.isStopped && client.snapshot.reason == "trust-record-changed")
        try await fixture.wait { server.isStopped }
    }
    @Test func wrongActualPinNeverReachesActiveOnEitherEndpoint() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let third = try NativeIdentity.ephemeral()
        try fixture.trust()
        try fixture.trust(firstSide: false, peer: third.deviceID)
        let client = try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        let server = try await NativeMainNode.open(identity: fixture.second, peer: third.deviceID, directory: fixture.secondDirectory)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(!client.isActive && !server.isActive && client.authenticatedSockets == 0 && server.authenticatedSockets == 0)
    }
    @Test func typedClipboardMessageTraversesOnlyExplicitlyNegotiatedMainCapability() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .clipboard]))
        defer { client.close(); server.close() }
        var received: [ClipboardWireMessage] = []
        server.onClipboard = { received.append($0) }
        let snapshot = try LocalClipboardSnapshot(source: fixture.first.deviceID, bytes: ["public.utf8-plain-text": Data("typed offer over actual main".utf8)])
        try await client.sendClipboard(.offer(snapshot.offer))
        try await fixture.wait { received.count == 1 }
        #expect(received == [.offer(snapshot.offer)])
        var receipts: [ClipboardWireMessage] = []
        client.onClipboard = { receipts.append($0) }
        try await server.sendClipboard(.receipt(offerID: snapshot.offer.entryID, status: .permissionDenied))
        try await fixture.wait { receipts.count == 1 }
        #expect(receipts == [.receipt(offerID: snapshot.offer.entryID, status: .permissionDenied)])
        client.close()
        await #expect(throws: ControlProtocolError.notReady) { try await client.sendClipboard(.offer(snapshot.offer)) }
    }
    @Test func inputLeaseControlAndDedicatedStreamsPreserveBindingAndPayloads() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        #expect(!client.inputChannelsReady && !server.inputChannelsReady)
        let binding = try #require(client.snapshot.binding)
        let lease = InputLease(id: UUID(), session: InputSession(id: binding.sessionID, generation: binding.generation, controller: fixture.first.deviceID, target: fixture.second.deviceID), displayID: "test-display", topologyGeneration: 1)
        let requestID = UUID()
        var requests: [InputLeaseWireMessage] = [], grants: [InputLeaseWireMessage] = [], packets: [InputWirePacket] = []
        server.onInputLease = { requests.append($0) }; client.onInputLease = { grants.append($0) }
        server.onInputEnvelope = { packets.append(try $0.decode(authorized: lease)) }
        let request = InputLeaseWireMessage.request(requestID: requestID, displayID: lease.displayID, topologyGeneration: 1, ttl: 500)
        try await client.sendInputLease(request)
        try await fixture.wait { requests.count == 1 }
        #expect(requests == [request])
        let grant = InputLeaseWireMessage.grant(requestID: requestID, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500)
        try await server.sendInputLease(grant)
        try await fixture.wait { client.inputChannelsReady && server.inputChannelsReady && grants.count == 1 }
        let reliable = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 2, y: 3), held: [.key(page: 7, usage: 4)]), sequence: 1))
        let motion = InputWirePacket(lease: lease, payload: .motion(.init(epoch: 1, sequence: 1, totals: .init(dx: 4, dy: 5))))
        try client.sendInput(reliable); try client.sendInput(motion)
        try await fixture.wait { packets.count == 2 }
        #expect(Set(packets.map { $0.payload.channel }) == [.inputControl, .motion])
        #expect(packets.contains(reliable) && packets.contains(motion))
        let stale = InputLease(id: lease.id, session: .init(id: UUID(), generation: 1, controller: fixture.first.deviceID, target: fixture.second.deviceID), displayID: lease.displayID, topologyGeneration: 1)
        #expect(throws: ControlProtocolError.bindingMismatch) { try client.sendInput(.init(lease: stale, payload: .reliable(.reset, sequence: 2))) }
        #expect(client.isActive && server.isActive)
        client.close()
        #expect(throws: ControlProtocolError.notReady) { try client.sendInput(reliable) }
    }
    @Test func inputCapabilityDoesNotProvideAReceiverOrLocallyGrantedLease() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "ungranted", topologyGeneration: 1, ttl: 500))
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(!client.isActive && !server.isActive)
    }

    @Test func mainAcceptorCanBeTheInputControllerWithoutOpeningForbiddenStreams() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        let binding = try #require(client.snapshot.binding)
        let lease = InputLease(id: UUID(), session: .init(id: binding.sessionID, generation: binding.generation, controller: fixture.second.deviceID, target: fixture.first.deviceID), displayID: "client-target", topologyGeneration: 1)
        var requests = 0, grants = 0, received: InputWirePacket?
        client.onInputLease = { _ in requests += 1 }; server.onInputLease = { _ in grants += 1 }
        client.onInputEnvelope = { received = try $0.decode(authorized: lease) }
        let requestID = UUID()
        try await server.sendInputLease(.request(requestID: requestID, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { requests == 1 && client.inputChannelsReady && server.inputChannelsReady }
        try await client.sendInputLease(.grant(requestID: requestID, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { grants == 1 }
        let packet = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: []), sequence: 1))
        try server.sendInput(packet)
        try await fixture.wait { received != nil }
        #expect(received == packet && client.isActive && server.isActive)
    }

}
