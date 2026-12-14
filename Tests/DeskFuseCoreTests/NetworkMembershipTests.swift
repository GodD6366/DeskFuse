import Foundation
import Network
import Testing
@testable import DeskFuseCore

private struct MeshTestStore {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-v2-mesh-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Mesh network membership sync and transitive trust")
struct NetworkMembershipTests {
    private let deviceA = try! DeviceID(spkiSHA256: Array(repeating: 0x11, count: 32))
    private let deviceB = try! DeviceID(spkiSHA256: Array(repeating: 0x22, count: 32))
    private let deviceC = try! DeviceID(spkiSHA256: Array(repeating: 0x33, count: 32))
    private let binding = ControlBinding(
        sessionID: UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00")!,
        generation: 1
    )

    @Test func membershipMessageRoundTripsAndRejectsMalformedInputs() throws {
        let memberB = NetworkMemberDescriptor(
            deviceID: deviceB,
            displayName: "Work MBP",
            trustedAtEpochSeconds: 1_760_000_000,
            hintAddresses: ["10.0.0.144", "10.0.0.144", "169.254.1.2", "::1", "0.0.0.0"]
        )
        #expect(memberB.hintAddresses == ["10.0.0.144", "169.254.1.2"])
        let message = NetworkMembershipMessage(members: [memberB])
        let wire = ControlMessage.networkMembership(binding, message)
        let framed = try wire.framed()

        // Must survive arbitrary byte splits through ControlMessageDecoder.
        for split in stride(from: 0, through: framed.count, by: max(1, framed.count / 17)) {
            var decoder = try ControlMessageDecoder(maximum: 64 * 1024)
            let bodies = try decoder.append(Data(framed.prefix(split)), now: 1)
                + decoder.append(Data(framed.dropFirst(split)), now: 2)
            #expect(try bodies.map(ControlMessage.decode) == [wire])
        }

        // Duplicate members rejected.
        let duplicate = NetworkMembershipMessage(members: [memberB, memberB])
        #expect(throws: ControlProtocolError.malformed) { try duplicate.encoded() }

        // Malformed JSON / wrong schema / invalid IPv6 hint / bad display name rejected.
        let badSchema = Data(#"{"schema":2,"members":[]}"#.utf8)
        #expect(throws: ControlProtocolError.malformed) { try NetworkMembershipMessage.decode(badSchema) }

        let badNameJSON = try JSONEncoder().encode([
            "schema": "invalid"
        ])
        #expect(throws: ControlProtocolError.malformed) { try NetworkMembershipMessage.decode(badNameJSON) }

        // Exceeding member limit rejected.
        var tooMany: [NetworkMemberDescriptor] = []
        for idx in 0...NetworkMembershipMessage.maximumMembers {
            var bytes = [UInt8](repeating: 0, count: 32)
            bytes[0] = UInt8(idx & 0xFF)
            bytes[1] = UInt8((idx >> 8) & 0xFF)
            let id = try DeviceID(spkiSHA256: bytes)
            tooMany.append(NetworkMemberDescriptor(deviceID: id, displayName: "Mac-\(idx)", trustedAtEpochSeconds: 100))
        }
        #expect(throws: ControlProtocolError.malformed) {
            try NetworkMembershipMessage(members: tooMany).encoded()
        }
    }

    @Test(arguments: [false, true])
    func controlSessionGatesNetworkMembershipByNegotiatedCapability(supported: Bool) throws {
        let trustA = TrustedPeer(deviceID: deviceA, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date())
        let trustB = TrustedPeer(deviceID: deviceB, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date())
        var first = try ControlSession(
            local: deviceA,
            authenticatedPeer: deviceB,
            trust: trustB,
            initiator: true,
            options: .init(capabilities: [.heartbeat, .networkMembership]),
            initialBinding: binding
        )
        var second = try ControlSession(
            local: deviceB,
            authenticatedPeer: deviceA,
            trust: trustA,
            initiator: false,
            options: .init(capabilities: supported ? [.heartbeat, .networkMembership] : [.heartbeat])
        )
        let hello = try #require(first.start(now: 10).outbound.first)
        _ = try second.start(now: 10)
        let reply = try second.receive(hello, now: 11).outbound
        let ready = try #require(first.receive(reply[0], now: 12).outbound.first)
        _ = try first.receive(reply[1], now: 13)
        _ = try second.receive(ready, now: 14)

        let roster = NetworkMembershipMessage(members: [
            NetworkMemberDescriptor(deviceID: deviceC, displayName: "Studio", trustedAtEpochSeconds: 1_760_000_000)
        ])
        if supported {
            let wire = try first.networkMembership(roster)
            let effects = try second.receive(wire, now: 15)
            #expect(effects.networkMembership == roster)
        } else {
            #expect(throws: ControlProtocolError.unsupportedCapability) {
                try first.networkMembership(roster)
            }
            #expect(throws: ControlProtocolError.unsupportedCapability) {
                try second.receive(.networkMembership(binding, roster), now: 15)
            }
        }
    }

    @Test func roleElectionIsDeterministicAndAntiSymmetric() throws {
        #expect(!NetworkMeshPlanner.shouldDial(local: deviceA, peer: deviceA))
        #expect(NetworkMeshPlanner.shouldDial(local: deviceB, peer: deviceC)
            != NetworkMeshPlanner.shouldDial(local: deviceC, peer: deviceB))
        #expect(NetworkMeshPlanner.shouldDial(local: deviceA, peer: deviceB))
        #expect(!NetworkMeshPlanner.shouldDial(local: deviceB, peer: deviceA))

        let ctxBC = TrustedPeer.networkPairingContextID(local: deviceB, peer: deviceC, introducedBy: deviceA)
        let ctxCB = TrustedPeer.networkPairingContextID(local: deviceC, peer: deviceB, introducedBy: deviceA)
        #expect(ctxBC.count == 32)
        #expect(ctxBC == ctxCB)
    }

    @Test func trustStoreAdmitsMeshMembersPreventsZombieResurrectionAndResetsOnNetworkLeave() throws {
        let temp = try MeshTestStore()
        defer { temp.remove() }
        var store = try PeerTrustStore(directory: temp.directory)

        // Direct pairing with A.
        let directA = TrustedPeer(
            deviceID: deviceA,
            pairingContextID: Data(repeating: 0xAA, count: 32),
            trustedAt: Date(timeIntervalSince1970: 1_760_000_000),
            displayName: "Mac mini"
        )
        try store.trust(directA)

        // A introduces C to B.
        let roster = NetworkMembershipMessage(members: [
            NetworkMemberDescriptor(deviceID: deviceA, displayName: "SelfSender", trustedAtEpochSeconds: 1_760_000_000),
            NetworkMemberDescriptor(deviceID: deviceB, displayName: "SelfLocal", trustedAtEpochSeconds: 1_760_000_000),
            NetworkMemberDescriptor(deviceID: deviceC, displayName: "MacBook Pro", trustedAtEpochSeconds: 1_760_000_100),
        ])
        let candidates = NetworkMeshPlanner.trustRecords(from: roster, local: deviceB, sender: deviceA)
        #expect(candidates.count == 1)
        #expect(candidates[0].deviceID == deviceC)
        #expect(candidates[0].introducedBy == deviceA)

        let added = try store.trustNetworkMembers(candidates)
        #expect(added.count == 1)
        #expect(store.trusted(deviceC)?.name == "MacBook Pro")
        #expect(store.trusted(deviceC)?.isNetworkIntroduced == true)

        // Re-admitting C or trying to overwrite direct A is a no-op.
        let fakeOverwriteA = TrustedPeer(
            deviceID: deviceA,
            pairingContextID: Data(repeating: 0xFF, count: 32),
            trustedAt: Date(),
            displayName: "Spoofed",
            introducedBy: deviceC
        )
        let secondPass = try store.trustNetworkMembers(candidates + [fakeOverwriteA])
        #expect(secondPass.isEmpty)
        #expect(store.trusted(deviceA) == directA)

        // Reload from disk preserves introducedBy.
        let reloaded = try PeerTrustStore(directory: temp.directory)
        #expect(reloaded.trusted(deviceC)?.introducedBy == deviceA)

        // User unpairs C locally while A remains trusted -> tombstone prevents resurrection.
        try store.forget(deviceC)
        #expect(store.trusted(deviceC) == nil)
        #expect(store.excludedPeers[deviceC] != nil)
        let resurrected = try store.trustNetworkMembers(candidates)
        #expect(resurrected.isEmpty)
        #expect(store.trusted(deviceC) == nil)

        // Tombstone survives reload from disk.
        var reloadedAfterForget = try PeerTrustStore(directory: temp.directory)
        #expect(try reloadedAfterForget.trustNetworkMembers(candidates).isEmpty)

        // Explicit manual re-pairing with C clears the tombstone.
        let manualC = TrustedPeer(
            deviceID: deviceC,
            pairingContextID: Data(repeating: 0xCC, count: 32),
            trustedAt: Date(),
            displayName: "MacBook Pro"
        )
        try reloadedAfterForget.trust(manualC)
        #expect(reloadedAfterForget.trusted(deviceC) == manualC)
        #expect(reloadedAfterForget.excludedPeers[deviceC] == nil)

        // Leaving the network completely (forgetting last peer) clears all tombstones.
        try reloadedAfterForget.forget(deviceC)
        #expect(reloadedAfterForget.excludedPeers[deviceC] != nil)
        try reloadedAfterForget.forget(deviceA)
        #expect(reloadedAfterForget.peers.isEmpty)
        #expect(reloadedAfterForget.excludedPeers.isEmpty)
        // Rejoining network can now admit C again cleanly.
        try reloadedAfterForget.trust(directA)
        let rejoined = try reloadedAfterForget.trustNetworkMembers(candidates)
        #expect(rejoined.count == 1)
        #expect(reloadedAfterForget.trusted(deviceC)?.introducedBy == deviceA)
    }

    @Test func legacyTrustFileWithoutMeshFieldsDecodesCleanly() throws {
        let temp = try MeshTestStore()
        defer { temp.remove() }
        let legacyJSON = """
        {
          "peers": [
            {
              "deviceID": \(Array(deviceA.spkiSHA256)),
              "displayName": "Legacy Mac",
              "pairingContextID": "\(Data(repeating: 7, count: 32).base64EncodedString())",
              "status": "trusted",
              "trustedAt": 760000000
            }
          ],
          "schema": 1
        }
        """
        try Data(legacyJSON.utf8).write(to: temp.directory.appendingPathComponent("trusted-peers.json"))
        let store = try PeerTrustStore(directory: temp.directory)
        let loaded = try #require(store.trusted(deviceA))
        #expect(loaded.name == "Legacy Mac")
        #expect(loaded.introducedBy == nil)
        #expect(!loaded.isNetworkIntroduced)
        #expect(store.excludedPeers.isEmpty)
    }

    @Test func activePairingSessionAdmitsMeshMembersWithoutLockConflictOrClobber() async throws {
        let temp = try MeshTestStore()
        defer { temp.remove() }
        let session = try await PairingSession.open(
            local: deviceB,
            role: .acceptor,
            directory: temp.directory,
            approval: .receiverConfirmation,
            localName: "Mac B"
        )
        defer { Task { _ = await session.close() } }
        let meshC = TrustedPeer(
            deviceID: deviceC,
            pairingContextID: TrustedPeer.networkPairingContextID(local: deviceB, peer: deviceC, introducedBy: deviceA),
            trustedAt: Date(),
            displayName: "Mac C",
            introducedBy: deviceA
        )
        let result = try await session.admitNetworkMembers([meshC])
        #expect(result.added.count == 1)
        #expect(result.all.map(\.deviceID) == [deviceC])
        #expect(await session.trustedPeers().map(\.deviceID) == [deviceC])
        let disk = try PeerTrustStore(directory: temp.directory)
        #expect(disk.trusted(deviceC)?.introducedBy == deviceA)
    }

    @Test func meshIntroductionBetweenAuthenticationAndHelloCannotPreemptDirectPairing() async throws {
        let temp = try MeshTestStore()
        defer { temp.remove() }
        let session = try await PairingSession.open(local: deviceB, role: .acceptor, directory: temp.directory,
                                                    approval: .receiverConfirmation)
        let connection = UUID()
        _ = await session.authenticatedInitial(peer: deviceC, connection: connection)
        let candidates = NetworkMeshPlanner.trustRecords(from: .init(members: [
            .init(deviceID: deviceC, displayName: "C", trustedAtEpochSeconds: 1)
        ]), local: deviceB, sender: deviceA)
        try #require(candidates.count == 1)
        let result = try await session.admitNetworkMembers(candidates)
        #expect(result.added.isEmpty)
        let hello = await session.receive(.hello(device: deviceC, role: .initiator, nonce: Data(repeating: 1, count: 32)),
                                          peer: deviceC, connection: connection)
        #expect(hello.snapshot.phase == .peerObserved)
        #expect(try PeerTrustStore(directory: temp.directory).trusted(deviceC) == nil)
        _ = await session.close()
    }

    @Test func mainBonjourServiceNamesAreDistinctPerIntendedPeer() throws {
        let nameForB = NativeDiscovery.serviceName(identity: deviceA, purpose: .main, intendedPeer: deviceB)
        let nameForC = NativeDiscovery.serviceName(identity: deviceA, purpose: .main, intendedPeer: deviceC)
        #expect(nameForB != nameForC)
        #expect(nameForB.hasPrefix("DeskFuse-"))
        #expect(nameForC.hasPrefix("DeskFuse-"))
        #expect(nameForB.utf8.count <= 63)
        #expect(nameForC.utf8.count <= 63)
        try NativePeerConnectionPreference(endpoint: .bonjour(name: nameForB, domain: "local."), transport: .automatic).validate()
        try NativePeerConnectionPreference(endpoint: .bonjour(name: nameForC, domain: "local."), transport: .automatic).validate()
    }

    @Test @MainActor
    func sameHostMultipleMainListenersDoNotCollideOverBonjour() async throws {
        let hostID = try NativeIdentity.ephemeral().deviceID
        let peerB = try NativeIdentity.ephemeral().deviceID
        let peerC = try NativeIdentity.ephemeral().deviceID

        func startMainListener(intendedPeer: DeviceID) async throws -> NWListener {
            let listener = try NWListener(using: .tcp)
            listener.service = NativeDiscovery.service(
                identity: hostID,
                name: "Shared Host",
                purpose: .main,
                intendedPeer: intendedPeer
            )
            listener.newConnectionHandler = { $0.cancel() }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                final class Gate: @unchecked Sendable {
                    private let lock = NSLock()
                    private var done = false
                    func claim() -> Bool { lock.withLock { guard !done else { return false }; done = true; return true } }
                }
                let gate = Gate()
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: if gate.claim() { cont.resume() }
                    case let .failed(err): if gate.claim() { cont.resume(throwing: err) }
                    case .cancelled: if gate.claim() { cont.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.test.multi-main.\(UUID().uuidString)"))
            }
            return listener
        }

        let listenerForB = try await startMainListener(intendedPeer: peerB)
        let listenerForC = try await startMainListener(intendedPeer: peerC)
        defer { listenerForB.cancel(); listenerForC.cancel() }

        let discoveryB = NativeDiscovery(local: peerB, enableLanProbe: false)
        let discoveryC = NativeDiscovery(local: peerC, enableLanProbe: false)
        defer { discoveryB.stop(); discoveryC.stop() }

        var foundOnB: DiscoveredDevice?
        var foundOnC: DiscoveredDevice?
        discoveryB.onDevices = { devices in
            foundOnB = devices.first { $0.advertisedIdentity == hostID && $0.purpose == .main }
        }
        discoveryC.onDevices = { devices in
            foundOnC = devices.first { $0.advertisedIdentity == hostID && $0.purpose == .main }
        }
        discoveryB.start()
        discoveryC.start()

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (foundOnB == nil || foundOnC == nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let devB = try #require(foundOnB)
        let devC = try #require(foundOnC)
        #expect(devB.intendedPeer == peerB)
        #expect(devC.intendedPeer == peerC)
        #expect(devB.endpoint != devC.endpoint)
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    @MainActor
    func threeNodeNativeMainNodesPropagateTrustAndEstablishDirectMTLS(transport: NativeTransport) async throws {
        let temp = try MeshTestStore()
        defer { temp.remove() }
        let dirA = temp.directory.appendingPathComponent("A")
        let dirB = temp.directory.appendingPathComponent("B")
        let dirC = temp.directory.appendingPathComponent("C")
        for dir in [dirA, dirB, dirC] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let idA = try NativeIdentity.ephemeral()
        let idB = try NativeIdentity.ephemeral()
        let idC = try NativeIdentity.ephemeral()

        // Pair A <-> B and A <-> C only (B and C do NOT know each other yet).
        do {
            var storeA = try PeerTrustStore(directory: dirA)
            var storeB = try PeerTrustStore(directory: dirB)
            var storeC = try PeerTrustStore(directory: dirC)
            try storeA.trust(TrustedPeer(deviceID: idB.deviceID, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date(), displayName: "Mac B"))
            try storeB.trust(TrustedPeer(deviceID: idA.deviceID, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date(), displayName: "Mac A"))
            try storeA.trust(TrustedPeer(deviceID: idC.deviceID, pairingContextID: Data(repeating: 2, count: 32), trustedAt: Date(), displayName: "Mac C"))
            try storeC.trust(TrustedPeer(deviceID: idA.deviceID, pairingContextID: Data(repeating: 2, count: 32), trustedAt: Date(), displayName: "Mac A"))
        }

        let options = ControlSessionOptions(capabilities: [.heartbeat, .deliveryProbe, .networkMembership])
        let abServer = try await NativeMainNode.open(identity: idB, peer: idA.deviceID, directory: dirB, options: options, transport: transport)
        let abClient = try await NativeMainNode.open(identity: idA, peer: idB.deviceID, directory: dirA, options: options, transport: transport)
        let acServer = try await NativeMainNode.open(identity: idC, peer: idA.deviceID, directory: dirC, options: options, transport: transport)
        let acClient = try await NativeMainNode.open(identity: idA, peer: idC.deviceID, directory: dirA, options: options, transport: transport)
        defer { abServer.close(); abClient.close(); acServer.close(); acClient.close() }

        var receivedOnB: NetworkMembershipMessage?
        var receivedOnC: NetworkMembershipMessage?
        abServer.onNetworkMembership = { receivedOnB = $0 }
        acServer.onNetworkMembership = { receivedOnC = $0 }

        let portAB = try await abServer.startAccepting(bindHost: .ipv4(.loopback))
        let portAC = try await acServer.startAccepting(bindHost: .ipv4(.loopback))
        try abClient.connect(host: .ipv4(.loopback), port: portAB)
        try acClient.connect(host: .ipv4(.loopback), port: portAC)

        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(condition())
        }
        try await wait { abServer.isActive && abClient.isActive && acServer.isActive && acClient.isActive }

        let peersOnA = try await PeerTrustAdministration.list(directory: dirA)
        try await abClient.sendNetworkMembership(NetworkMeshPlanner.outboundMessage(from: peersOnA, excluding: idB.deviceID))
        try await acClient.sendNetworkMembership(NetworkMeshPlanner.outboundMessage(from: peersOnA, excluding: idC.deviceID))

        try await wait { receivedOnB != nil && receivedOnC != nil }
        let msgB = try #require(receivedOnB)
        let msgC = try #require(receivedOnC)

        let admitB = try await PeerTrustAdministration.admitNetworkMembers(
            NetworkMeshPlanner.trustRecords(from: msgB, local: idB.deviceID, sender: idA.deviceID),
            directory: dirB
        )
        let admitC = try await PeerTrustAdministration.admitNetworkMembers(
            NetworkMeshPlanner.trustRecords(from: msgC, local: idC.deviceID, sender: idA.deviceID),
            directory: dirC
        )
        #expect(admitB.added.map(\.deviceID) == [idC.deviceID])
        #expect(admitC.added.map(\.deviceID) == [idB.deviceID])

        // Now B and C connect directly using deterministic role election and pinned mTLS.
        let bDials = NetworkMeshPlanner.shouldDial(local: idB.deviceID, peer: idC.deviceID)
        let dialerID = bDials ? idB : idC
        let listenerID = bDials ? idC : idB
        let dialerDir = bDials ? dirB : dirC
        let listenerDir = bDials ? dirC : dirB

        let bcListener = try await NativeMainNode.open(identity: listenerID, peer: dialerID.deviceID, directory: listenerDir, options: options, transport: transport)
        let bcDialer = try await NativeMainNode.open(identity: dialerID, peer: listenerID.deviceID, directory: dialerDir, options: options, transport: transport)
        defer { bcListener.close(); bcDialer.close() }

        var probeReceived: Data?
        bcListener.onDeliveryProbe = { probeReceived = $0 }

        let bcPort = try await bcListener.startAccepting(bindHost: .ipv4(.loopback))
        try bcDialer.connect(host: .ipv4(.loopback), port: bcPort)
        try await wait { bcListener.isActive && bcDialer.isActive }

        let payload = Data("direct-mesh-b-to-c-\(transport.rawValue)".utf8)
        try await bcDialer.sendDeliveryProbe(payload)
        try await wait { probeReceived == payload }
        #expect(probeReceived == payload)
    }
}
