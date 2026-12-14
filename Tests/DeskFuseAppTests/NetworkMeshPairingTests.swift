import AppKit
import DeskFuseCore
import Foundation
import Network
import Testing
@testable import DeskFuseApp

@Suite("DevicesModel mesh network auto-pairing and auto-connect")
@MainActor
struct NetworkMeshPairingTests {
    private func makeTempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-mesh-app-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    private func waitUntil(
        _ stage: String,
        timeout: Duration = .seconds(12),
        models: [DevicesModel] = [],
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(condition(), "\(stage) timed out after \(timeout)\n\(Self.describe(models))")
    }

    /// Who each model trusts and which main sessions are up, so a timeout says where the mesh stalled.
    private static func describe(_ models: [DevicesModel]) -> String {
        let names = Dictionary(uniqueKeysWithValues: models.enumerated().compactMap { index, model in
            model.identity.map { ($0.deviceID, String(UnicodeScalar(UInt8(65 + index)))) }
        })
        return models.enumerated().map { index, model in
            let peers = model.peers.map { peer in
                let session = model.pool.session(for: peer.deviceID)
                let state = session.map {
                    "phase=\($0.mainSnapshot?.phase.rawValue ?? "-") port=\($0.port ?? 0) reason=\($0.mainSnapshot?.reason ?? "-") error=\($0.mainError ?? "-")"
                } ?? "none"
                return "\(names[peer.deviceID] ?? "?")=\(state)"
            }
            return "\(model.identity.flatMap { names[$0.deviceID] } ?? "\(index)"): peers[\(peers.joined(separator: " "))] pairing=\(String(describing: model.snapshot?.phase)) request=\(model.pairingRequest != nil) stop=\(model.node?.stopReason ?? "-") error=\(model.diagnosticError ?? "-")"
        }.joined(separator: "\n")
    }

    /// Runs the full real product pairing flow (`NativePairingNode` + approval +
    /// pinned reconnect + automatic main connection) between `initiator` and `acceptor`.
    private func pairAndConnect(initiator: DevicesModel, acceptor: DevicesModel, all: [DevicesModel]) async throws {
        await acceptor.beginAccepting(bindHost: .ipv4(.loopback))
        let pairingPort = try #require(acceptor.port)
        initiator.host = "127.0.0.1"
        initiator.remotePort = String(pairingPort)
        await initiator.beginConnecting()

        try await waitUntil("pairing request", models: all) { acceptor.pairingRequest != nil }
        let request = try #require(acceptor.pairingRequest)
        acceptor.approvePairing(request)

        let initiatorID = try #require(initiator.identity?.deviceID)
        let acceptorID = try #require(acceptor.identity?.deviceID)
        try await waitUntil("paired main session", models: all) {
            initiator.peers.contains(where: { $0.deviceID == acceptorID })
                && acceptor.peers.contains(where: { $0.deviceID == initiatorID })
                && initiator.pool.session(for: acceptorID)?.mainActive == true
                && acceptor.pool.session(for: initiatorID)?.mainActive == true
        }
        await initiator.stopPairing()
        await acceptor.stopPairing()
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func lockKeepsOnlyElectedInputUntilSessionChanges(mode: MainTransportMode) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let boards = [NSPasteboard.withUniqueName(), NSPasteboard.withUniqueName()]
        defer { boards.forEach { $0.releaseGlobally() } }
        let apps = boards.enumerated().map { index, board in
            AppRuntime(directory: root.appendingPathComponent(String(index)), board: board, ephemeral: true)
        }
        let models = apps.map { $0.devicesModel() }
        do {
            for app in apps { app.start() }
            try await waitUntil("history ready") { apps.allSatisfy { $0.isReady } }
            for model in models { model.mainTransport = mode; await model.start() }
            let a = models[0], b = models[1]
            try await pairAndConnect(initiator: a, acceptor: b, all: models)
            let peer = try #require(b.sessions.first)
            let source = try #require(a.sessions.first)
            let controller = try #require(a.identity?.deviceID.fingerprint)
            let binding = try #require(peer.mainSnapshot?.binding)
            source.sendInputEnvironment(.controllerPresence(isController: true, ssid: nil,
                preferredController: nil, claimedAtMs: 123, receiverPaused: false))
            try await waitUntil("elected receiver", models: models) {
                b.inputRoleState == .controlled(controller: controller) && peer.inputReceiving
            }
            b.connectionEnvironmentChanged([.lockedScreen])
            #expect(peer.isLockScreenConnection && peer.mainActive && peer.inputReceiving)
            #expect(peer.mainSnapshot?.binding == binding)
            #expect(!b.shouldAllowIncomingInput(from: peer, roleState: .waitingForController))
            #expect(!b.shouldAllowIncomingInput(from: peer, roleState: .controlled(controller: "other")))
            if mode == .tcp {
                b.connectionEnvironmentChanged([.lockedScreen, .inactiveSession])
                #expect(!peer.mainActive)
                b.connectionEnvironmentChanged([.lockedScreen])
                #expect(!peer.mainActive)
            }
            b.connectionEnvironmentChanged([])
            try await waitUntil("fresh connection after unlock", models: models) {
                peer.mainActive && !peer.isLockScreenConnection && peer.mainSnapshot?.binding != binding
            }
        } catch {
            for app in apps { try? await app.close() }
            throw error
        }
        for app in apps { try await app.close() }
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func networkReturnRestoresBothRolesWithoutManualConnect(mode: MainTransportMode) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let b = DevicesModel(directory: root.appendingPathComponent("B"), ephemeral: true)
        let models = [a, b]
        for model in models {
            model.mainTransport = mode
            await model.start()
        }
        do {
            try await pairAndConnect(initiator: a, acceptor: b, all: models)
            let dialer = try #require(a.sessions.first)
            let listener = try #require(b.sessions.first)
            #expect(dialer.manualAddress == nil)
            #expect(dialer.mainSnapshot?.transport == (mode == .tcp ? .tcp : .quic))
            for model in models { model.connectionEnvironmentChanged([.sleep]) }
            #expect(!dialer.mainActive && !listener.mainActive)
            let start = ContinuousClock.now
            for model in models { model.connectionEnvironmentChanged([]) }
            try await waitUntil("automatic network return", timeout: .seconds(3), models: models) {
                dialer.mainActive && listener.mainActive
            }
            print("Network return (\(mode)): \(start.duration(to: .now))")
            #expect(dialer.mainSnapshot?.transport == (mode == .tcp ? .tcp : .quic))
            // A second interface appearing must not tear down a live connection on speculation.
            let binding = try #require(dialer.mainSnapshot?.binding)
            dialer.networkInterfacesDidChange(a.networkInterfaces, networkRestored: true)
            #expect(dialer.mainSnapshot?.binding == binding && dialer.mainActive)
            let switchStart = ContinuousClock.now
            let switched = await dialer.reconnectOnSelectedRoute(manual: false)
            #expect(switched)
            try await waitUntil("listener rearmed after route change", timeout: .seconds(3), models: models) {
                dialer.mainActive && listener.mainActive && dialer.mainSnapshot?.binding != binding
            }
            print("Route redial (\(mode)): \(switchStart.duration(to: .now))")
            dialer.disconnect()
            dialer.networkInterfacesDidChange(a.networkInterfaces)
            dialer.wakeDialerIfIdle()
            #expect(!dialer.reconnecting && !dialer.hasMainAttempt)
        } catch {
            for model in models { await model.close() }
            throw error
        }
        for model in models { await model.close() }
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func pairingABAndACAutomaticallyPairsAndConnectsBAndC(mode: MainTransportMode) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let modelA = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let modelB = DevicesModel(directory: root.appendingPathComponent("B"), ephemeral: true)
        let modelC = DevicesModel(directory: root.appendingPathComponent("C"), ephemeral: true)
        modelA.mainTransport = mode
        modelB.mainTransport = mode
        modelC.mainTransport = mode

        await modelA.start()
        await modelB.start()
        await modelC.start()

        do {
            let idA = try #require(modelA.identity?.deviceID)
            let idB = try #require(modelB.identity?.deviceID)
            let idC = try #require(modelC.identity?.deviceID)

            // 1. Pair A <-> B
            try await pairAndConnect(initiator: modelA, acceptor: modelB, all: [modelA, modelB, modelC])
            #expect(modelA.peers.map(\.deviceID) == [idB])
            #expect(modelB.peers.map(\.deviceID) == [idA])

            // 2. Pair A <-> C (B and C are NEVER manually paired)
            try await pairAndConnect(initiator: modelA, acceptor: modelC, all: [modelA, modelB, modelC])

            // 3. B and C must automatically trust each other AND establish a direct mTLS session.
            try await waitUntil("B-C mesh link", timeout: .seconds(15), models: [modelA, modelB, modelC]) {
                modelB.peers.contains(where: { $0.deviceID == idC && $0.introducedBy == idA })
                    && modelC.peers.contains(where: { $0.deviceID == idB && $0.introducedBy == idA })
                    && modelB.pool.session(for: idC)?.mainActive == true
                    && modelC.pool.session(for: idB)?.mainActive == true
            }

            // Verify persistence on disk for all 3 devices.
            let diskA = try await PeerTrustAdministration.list(directory: modelA.directory).map(\.deviceID)
            let diskB = try await PeerTrustAdministration.list(directory: modelB.directory).map(\.deviceID)
            let diskC = try await PeerTrustAdministration.list(directory: modelC.directory).map(\.deviceID)
            #expect(Set(diskA) == Set([idB, idC]))
            #expect(Set(diskB) == Set([idA, idC]))
            #expect(Set(diskC) == Set([idA, idB]))

            // Verify local unpair on B does not let A resurrect C.
            let peerCOnB = try #require(modelB.peers.first(where: { $0.deviceID == idC }))
            await modelB.forget(peerCOnB)
            #expect(!modelB.peers.contains(where: { $0.deviceID == idC }))
            #expect(modelB.pool.session(for: idC) == nil)
            modelA.broadcastNetworkMembership()
            try await Task.sleep(for: .milliseconds(300))
            #expect(!modelB.peers.contains(where: { $0.deviceID == idC }))
            #expect(modelB.pool.session(for: idA)?.mainActive == true)
        } catch {
            await modelA.close()
            await modelB.close()
            await modelC.close()
            throw error
        }

        await modelA.close()
        await modelB.close()
        await modelC.close()
    }

    @Test func offlineBAutoPairsAndConnectsWithCWhenBReconnectsToA() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let modelA = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let modelB = DevicesModel(directory: root.appendingPathComponent("B"), ephemeral: true)
        let modelC = DevicesModel(directory: root.appendingPathComponent("C"), ephemeral: true)
        modelA.mainTransport = .automatic
        modelB.mainTransport = .automatic
        modelC.mainTransport = .automatic

        await modelA.start()
        await modelB.start()
        await modelC.start()

        do {
            let idA = try #require(modelA.identity?.deviceID)
            let idB = try #require(modelB.identity?.deviceID)
            let idC = try #require(modelC.identity?.deviceID)

            // Pair A <-> B, then disconnect A <-> B to simulate B going offline.
            try await pairAndConnect(initiator: modelA, acceptor: modelB, all: [modelA, modelB, modelC])
            modelA.pool.session(for: idB)?.disconnect()
            modelB.pool.session(for: idA)?.disconnect()
            try await waitUntil("A-B disconnected", models: [modelA, modelB]) {
                modelA.pool.session(for: idB)?.mainActive == false
                    && modelB.pool.session(for: idA)?.mainActive == false
            }

            // While B is offline, A pairs with C -> C immediately learns B.
            try await pairAndConnect(initiator: modelA, acceptor: modelC, all: [modelA, modelB, modelC])
            try await waitUntil("C learns B", models: [modelA, modelB, modelC]) {
                modelC.peers.contains(where: { $0.deviceID == idB && $0.introducedBy == idA })
            }
            #expect(!modelB.peers.contains(where: { $0.deviceID == idC }))

            // B comes back online and reconnects to A -> B learns C and directly connects to C.
            let peerAOnB = try #require(modelB.peers.first(where: { $0.deviceID == idA }))
            let peerBOnA = try #require(modelA.peers.first(where: { $0.deviceID == idB }))
            await modelB.openSession(peerAOnB, accepting: true, bindHost: .ipv4(.loopback), endpoint: nil, mode: .automatic)
            let listenPort = try #require(modelB.pool.session(for: idA)?.port)
            let endpointPort = try #require(NWEndpoint.Port(rawValue: listenPort))
            await modelA.openSession(
                peerBOnA,
                accepting: false,
                bindHost: nil,
                endpoint: .hostPort(host: .ipv4(.loopback), port: endpointPort),
                mode: .automatic
            )

            try await waitUntil("B reconnects and links C", timeout: .seconds(15), models: [modelA, modelB, modelC]) {
                modelB.peers.contains(where: { $0.deviceID == idC && $0.introducedBy == idA })
                    && modelB.pool.session(for: idC)?.mainActive == true
                    && modelC.pool.session(for: idB)?.mainActive == true
            }
        } catch {
            await modelA.close()
            await modelB.close()
            await modelC.close()
            throw error
        }

        await modelA.close()
        await modelB.close()
        await modelC.close()
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func directPairingTakesOverStaleMeshAttempts(mode: MainTransportMode) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let c = DevicesModel(directory: root.appendingPathComponent("C"), ephemeral: true)
        let models = [a, c]
        for model in models { model.mainTransport = mode; await model.start() }
        do {
            try await pairAndConnect(initiator: a, acceptor: c, all: models)
            let oldA = try #require(c.peers.first)
            let oldC = try #require(a.peers.first)
            await c.forgetAll()
            await a.forgetAll()
            await c.beginAccepting(bindHost: .ipv4(.loopback))
            a.remotePort = String(try #require(c.port))
            await a.beginConnecting()
            try await waitUntil("re-pair request", models: models) { c.pairingRequest != nil }

            // Reproduce a late Mesh dial still discovering A when C must start listening.
            let staleDialer = try #require(c.createSession(oldA))
            let dial = Task {
                await staleDialer.begin(accepting: false, bindHost: nil, endpoint: nil,
                                        mode: mode, discoverOnly: true)
            }
            defer { dial.cancel() }
            try await waitUntil("mesh discovery started", models: models) { staleDialer.busy }

            // Hold the real endpoint until a competing listener has claimed A's slot.
            let pairing = try #require(a.node)
            let deliver = pairing.onMainEndpoint
            var announced: (NWEndpoint.Host, UInt16)?
            pairing.onMainEndpoint = { announced = ($0, $1) }
            c.approvePairing(try #require(c.pairingRequest))
            try await waitUntil("listener announced", models: models) { announced != nil }
            let (host, port) = try #require(announced)
            let peer = try #require(a.peers.first)
            let listener = try #require(a.createSession(peer))
            await listener.begin(accepting: true, bindHost: .ipv4(.loopback), endpoint: nil, mode: mode)
            try #require(listener.mainSnapshot?.phase == .waiting)
            deliver(host, port)
            try await waitUntil("direct main ready", models: models) {
                a.pool.session(for: oldC.deviceID)?.mainActive == true &&
                c.pool.session(for: oldA.deviceID)?.mainActive == true
            }
            #expect(!listener.hasMainAttempt)
            #expect(!staleDialer.hasMainAttempt)
            dial.cancel()
            await dial.value
            await c.stopPairing()

            // A queued task from before leave must not replace the live peer's new context.
            let active = try #require(c.pool.session(for: oldA.deviceID))
            let newContext = active.peer.pairingContextID
            try #require(newContext != oldA.pairingContextID)
            await c.ensureMeshSession(for: oldA)
            #expect(active.peer.pairingContextID == newContext)
            #expect(active.mainActive)
        } catch {
            for model in models { await model.close() }
            throw error
        }
        for model in models { await model.close() }
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func leavingNetworkCompletelyAndRejoiningReAdmitsOtherMeshPeers(mode: MainTransportMode) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let modelA = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let modelB = DevicesModel(directory: root.appendingPathComponent("B"), ephemeral: true)
        let modelC = DevicesModel(directory: root.appendingPathComponent("C"), ephemeral: true)
        modelA.mainTransport = mode
        modelB.mainTransport = mode
        modelC.mainTransport = mode

        await modelA.start()
        await modelB.start()
        await modelC.start()

        do {
            let idA = try #require(modelA.identity?.deviceID)
            let idB = try #require(modelB.identity?.deviceID)
            let idC = try #require(modelC.identity?.deviceID)

            try await pairAndConnect(initiator: modelA, acceptor: modelB, all: [modelA, modelB, modelC])
            try await pairAndConnect(initiator: modelA, acceptor: modelC, all: [modelA, modelB, modelC])
            try await waitUntil("B-C mesh link", timeout: .seconds(15), models: [modelA, modelB, modelC]) {
                modelB.pool.session(for: idC)?.mainActive == true
                    && modelC.pool.session(for: idB)?.mainActive == true
            }

            // C leaves the entire network; A clears its stale C entry so C can rejoin A.
            await modelC.forgetAll()
            #expect(modelC.peers.isEmpty)
            let staleC = try #require(modelA.peers.first(where: { $0.deviceID == idC }))
            await modelA.forget(staleC)

            // Re-pair A <-> C; C's tombstones were cleared on leave, so C automatically re-pairs with B.
            try await pairAndConnect(initiator: modelA, acceptor: modelC, all: [modelA, modelB, modelC])
            try await waitUntil("C rejoins and links B", timeout: .seconds(15), models: [modelA, modelB, modelC]) {
                modelC.peers.contains(where: { $0.deviceID == idB && $0.introducedBy == idA })
                    && modelB.pool.session(for: idC)?.mainActive == true
                    && modelC.pool.session(for: idB)?.mainActive == true
            }
        } catch {
            await modelA.close()
            await modelB.close()
            await modelC.close()
            throw error
        }

        await modelA.close()
        await modelB.close()
        await modelC.close()
    }

    @Test func mergingTwoTwoNodeNetworksConvergesIntoFullFourNodeMesh() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let modelA = DevicesModel(directory: root.appendingPathComponent("A"), ephemeral: true)
        let modelB = DevicesModel(directory: root.appendingPathComponent("B"), ephemeral: true)
        let modelC = DevicesModel(directory: root.appendingPathComponent("C"), ephemeral: true)
        let modelD = DevicesModel(directory: root.appendingPathComponent("D"), ephemeral: true)
        for model in [modelA, modelB, modelC, modelD] {
            model.mainTransport = .automatic
            await model.start()
        }

        do {
            let idA = try #require(modelA.identity?.deviceID)
            let idB = try #require(modelB.identity?.deviceID)
            let idC = try #require(modelC.identity?.deviceID)
            let idD = try #require(modelD.identity?.deviceID)

            // Network 1: A <-> B; Network 2: C <-> D
            try await pairAndConnect(initiator: modelA, acceptor: modelB, all: [modelA, modelB, modelC, modelD])
            try await pairAndConnect(initiator: modelC, acceptor: modelD, all: [modelA, modelB, modelC, modelD])

            // Bridge the two networks by pairing A <-> C only.
            try await pairAndConnect(initiator: modelA, acceptor: modelC, all: [modelA, modelB, modelC, modelD])

            // All 4 nodes must automatically learn and connect to every other node (6 links total).
            try await waitUntil("four-node mesh", timeout: .seconds(20), models: [modelA, modelB, modelC, modelD]) {
                Set(modelA.peers.map(\.deviceID)) == Set([idB, idC, idD])
                    && Set(modelB.peers.map(\.deviceID)) == Set([idA, idC, idD])
                    && Set(modelC.peers.map(\.deviceID)) == Set([idA, idB, idD])
                    && Set(modelD.peers.map(\.deviceID)) == Set([idA, idB, idC])
                    && modelA.pool.session(for: idD)?.mainActive == true
                    && modelB.pool.session(for: idC)?.mainActive == true
                    && modelB.pool.session(for: idD)?.mainActive == true
                    && modelD.pool.session(for: idA)?.mainActive == true
                    && modelD.pool.session(for: idB)?.mainActive == true
                    && modelC.pool.session(for: idB)?.mainActive == true
            }
        } catch {
            for model in [modelA, modelB, modelC, modelD] { await model.close() }
            throw error
        }

        for model in [modelA, modelB, modelC, modelD] { await model.close() }
    }
}
