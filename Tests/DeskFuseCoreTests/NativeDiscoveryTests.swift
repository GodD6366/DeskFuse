import Foundation
import Network
import Testing
@testable import DeskFuseCore

@Suite("Bonjour LAN discovery")
struct NativeDiscoveryTests {
    private static func randomDeviceID() throws -> DeviceID {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0 ... 255)
        }
        return try DeviceID(spkiSHA256: bytes)
    }

    private static func startListener(
        identity: DeviceID,
        name: String,
        purpose: DiscoveryPurpose,
        intendedPeer: DeviceID? = nil
    ) async throws -> NWListener {
        let listener = try NWListener(using: .tcp)
        listener.service = await MainActor.run {
            NativeDiscovery.service(identity: identity, name: name, purpose: purpose, intendedPeer: intendedPeer)
        }
        listener.newConnectionHandler = { connection in
            connection.cancel()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !done else { return false }
                    done = true
                    return true
                }
            }
            let gate = Gate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume() }
                case let .failed(error):
                    if gate.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if gate.claim() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.test.discovery-listener.\(UUID().uuidString)"))
        }
        return listener
    }

    @Test @MainActor
    func discoversBonjourTXTRecordsAndFiltersSelfAndMainTarget() async throws {
        let local = try Self.randomDeviceID()
        let pairingPeer = try Self.randomDeviceID()
        let mainPeerForLocal = try Self.randomDeviceID()
        let mainPeerForOther = try Self.randomDeviceID()
        let thirdParty = try Self.randomDeviceID()
        let pairingName = "God Dai的MacBook Pro (2)"
        let mainName = "godd的Mac Mini (M4)"

        let selfListener = try await Self.startListener(
            identity: local,
            name: "Local Self Mac",
            purpose: .pairing
        )
        let pairingListener = try await Self.startListener(
            identity: pairingPeer,
            name: pairingName,
            purpose: .pairing
        )
        let mainForLocalListener = try await Self.startListener(
            identity: mainPeerForLocal,
            name: mainName,
            purpose: .main,
            intendedPeer: local
        )
        let mainForOtherListener = try await Self.startListener(
            identity: mainPeerForOther,
            name: "Other Peer Mac",
            purpose: .main,
            intendedPeer: thirdParty
        )
        defer {
            selfListener.cancel()
            pairingListener.cancel()
            mainForLocalListener.cancel()
            mainForOtherListener.cancel()
        }

        let discovery = NativeDiscovery(local: local)
        defer { discovery.stop() }

        var becameReady = false
        var latestDevices: [DiscoveredDevice] = []
        var failureMessage: String?

        discovery.onReady = { becameReady = true }
        discovery.onDevices = { latestDevices = $0 }
        discovery.onFailure = { failureMessage = $0 }
        discovery.start()

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let hasPairing = latestDevices.contains {
                $0.advertisedIdentity == pairingPeer && $0.purpose == .pairing
            }
            let hasMainForLocal = latestDevices.contains {
                $0.advertisedIdentity == mainPeerForLocal && $0.purpose == .main
            }
            if becameReady && hasPairing && hasMainForLocal {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(failureMessage == nil)
        #expect(becameReady)

        let discoveredPairing = latestDevices.first {
            $0.advertisedIdentity == pairingPeer && $0.purpose == .pairing
        }
        #expect(discoveredPairing != nil)
        #expect(discoveredPairing?.name == pairingName)
        #expect(discoveredPairing?.intendedPeer == nil)

        let discoveredMain = latestDevices.first {
            $0.advertisedIdentity == mainPeerForLocal && $0.purpose == .main
        }
        #expect(discoveredMain != nil)
        #expect(discoveredMain?.name == mainName)
        #expect(discoveredMain?.intendedPeer == local)

        #expect(!latestDevices.contains { $0.advertisedIdentity == local })
        #expect(!latestDevices.contains { $0.advertisedIdentity == mainPeerForOther })
    }

    @Test @MainActor
    func pairingNodeCompletesMutualTrustOverBonjourEndpoint() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-v2-bonjour-pair-\(UUID().uuidString)")
        let acceptorDir = root.appendingPathComponent("acceptor")
        let initiatorDir = root.appendingPathComponent("initiator")
        try FileManager.default.createDirectory(at: acceptorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: initiatorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let acceptorIdentity = try NativeIdentity.ephemeral()
        let initiatorIdentity = try NativeIdentity.ephemeral()
        let acceptorName = "godd的Mac Mini (M4)"
        let initiatorName = "God Dai的MacBook Pro (2)"

        let acceptor = try await NativePairingNode.open(
            identity: acceptorIdentity,
            role: .acceptor,
            directory: acceptorDir,
            bindHost: nil,
            duration: 30_000,
            approval: .receiverConfirmation,
            localName: acceptorName
        )
        let initiator = try await NativePairingNode.open(
            identity: initiatorIdentity,
            role: .initiator,
            directory: initiatorDir,
            bindHost: nil,
            duration: 30_000,
            approval: .receiverConfirmation,
            localName: initiatorName
        )

        var acceptorCommitted: TrustedPeer?
        var initiatorCommitted: TrustedPeer?
        var approvedContext: Data?
        acceptor.onLocalTrustCommitted = { acceptorCommitted = $0 }
        initiator.onLocalTrustCommitted = { initiatorCommitted = $0 }
        acceptor.onSnapshot = { [weak acceptor] snapshot in
            if snapshot.phase == .peerObserved, snapshot.peerConfirmed,
               let contextID = snapshot.contextID, approvedContext != contextID {
                approvedContext = contextID
                acceptor?.approveLocally(contextID: contextID)
            }
        }

        _ = try await acceptor.startAccepting()

        let discovery = NativeDiscovery(local: initiatorIdentity.deviceID)
        var discovered: DiscoveredDevice?
        discovery.onDevices = { devices in
            if let match = devices.first(where: { $0.advertisedIdentity == acceptorIdentity.deviceID && $0.purpose == .pairing }) {
                discovered = match
            }
        }
        discovery.start()

        let discoverDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while discovered == nil && ContinuousClock.now < discoverDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        discovery.stop()

        let target = try #require(discovered)
        #expect(target.name == acceptorName)

        try initiator.connect(endpoint: target.endpoint)

        let pairDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (acceptorCommitted == nil || initiatorCommitted == nil) && ContinuousClock.now < pairDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        await initiator.close()
        await acceptor.close()

        #expect(acceptorCommitted?.deviceID == initiatorIdentity.deviceID)
        #expect(acceptorCommitted?.name == initiatorName)
        #expect(initiatorCommitted?.deviceID == acceptorIdentity.deviceID)
        #expect(initiatorCommitted?.name == acceptorName)
    }

    @Test @MainActor
    func roamingNotifiesOnceEvenWhenTheInterfaceKeepsItsNameAndIndex() {
        let inventory = NativeNetworkInterfaces()
        let wifi = NativeNetworkInterface(name: "en0", index: 4, kind: "Wi-Fi", rank: 2)
        let office = NativeNetworkInterfaces.SupplementalCandidate(
            name: "en0", index: 4, localAddress: "10.1.0.8", probeHost: "10.1.0.1")
        let home = NativeNetworkInterfaces.SupplementalCandidate(
            name: "en0", index: 4, localAddress: "192.168.1.8", probeHost: "192.168.1.1")
        var notifications = 0
        inventory.onInterfaces = { _ in notifications += 1 }
        inventory.publishIfChanged([wifi], candidates: [office])
        inventory.publishIfChanged([wifi], candidates: [home])
        inventory.publishIfChanged([wifi], candidates: [home])
        #expect(notifications == 2)
        let bridge = NativeNetworkInterfaces.SupplementalCandidate(
            name: "bridge0", index: 12, localAddress: "169.254.5.6", probeHost: "169.254.0.1")
        inventory.publishIfChanged([wifi], candidates: [home, bridge])
        inventory.publishIfChanged([wifi], candidates: [home])
        #expect(notifications == 4)
    }

    @Test @MainActor
    func discoversActiveThunderboltBridgeAndFiltersAnri() async throws {
        #expect(NativeNetworkInterfaces.isSystemVirtualInterface("anri1"))
        #expect(NativeNetworkInterfaces.isSystemVirtualInterface("awdl0"))
        #expect(!NativeNetworkInterfaces.isSystemVirtualInterface("bridge0"))

        let activeBridges = Set(
            NativeNetworkInterface.ipv4Addresses()
                .map(\.interface)
                .filter { $0.hasPrefix("bridge") }
        )
        guard let bridgeName = activeBridges.sorted().first else { return }

        let inventory = NativeNetworkInterfaces()
        inventory.start()
        defer { inventory.stop() }

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !inventory.interfaces.contains(where: { $0.name == bridgeName }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let bridge = try #require(inventory.interfaces.first(where: { $0.name == bridgeName }))
        #expect(bridge.kind == "雷电")
        #expect(bridge.rank == 0)
        let binding = try inventory.binding(named: bridgeName)
        #expect(binding?.name == bridgeName)
    }

    @Test @MainActor
    func nearbyAddableExcludesPairedDevicesAndMainAdvertisements() throws {
        let local = try Self.randomDeviceID()
        let pairedPeer = try Self.randomDeviceID()
        let unpairedPairingPeer = try Self.randomDeviceID()
        let unpairedMainPeer = try Self.randomDeviceID()
        let dummyEndpoint = NWEndpoint.service(name: "test", type: NativeDiscovery.serviceType, domain: "local.", interface: nil)

        let discovered = [
            DiscoveredDevice(id: "paired-main", name: "godd的MBP 14", purpose: .main, advertisedIdentity: pairedPeer, intendedPeer: local, endpoint: dummyEndpoint),
            DiscoveredDevice(id: "paired-pairing", name: "godd的MBP 14", purpose: .pairing, advertisedIdentity: pairedPeer, intendedPeer: nil, endpoint: dummyEndpoint),
            DiscoveredDevice(id: "unpaired-main", name: "旧设备", purpose: .main, advertisedIdentity: unpairedMainPeer, intendedPeer: local, endpoint: dummyEndpoint),
            DiscoveredDevice(id: "unpaired-pairing", name: "新 Mac", purpose: .pairing, advertisedIdentity: unpairedPairingPeer, intendedPeer: nil, endpoint: dummyEndpoint),
        ]

        let addable = discovered.nearbyAddable(excluding: [pairedPeer])
        #expect(addable.map(\.id) == ["unpaired-pairing"])
    }

    @Test
    func routeUpgradePolicyUpgradesWifiToThunderboltAndPreventsLoops() {
        let bridge = NativeNetworkInterface(name: "bridge0", index: 17, kind: "雷电", rank: 0)
        let wired = NativeNetworkInterface(name: "en0", index: 6, kind: "有线", rank: 1)
        let wifi = NativeNetworkInterface(name: "en1", index: 7, kind: "Wi-Fi", rank: 2)

        // Wi-Fi active + Thunderbolt appears -> upgrades to bridge0
        let upgradeToBridge = MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, wired, bridge],
            attemptedTokens: []
        )
        #expect(upgradeToBridge?.name == "bridge0")

        // Wi-Fi active + wired appears -> upgrades to en0
        let upgradeToWired = MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, wired],
            attemptedTokens: []
        )
        #expect(upgradeToWired?.name == "en0")

        // Already on Thunderbolt -> nil
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "bridge0",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, wired, bridge],
            attemptedTokens: []
        ) == nil)

        // Locked to en1, accepting side, manual address, or active stream -> nil
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "en1",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: []
        ) == nil)
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: false,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: []
        ) == nil)
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: true,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: []
        ) == nil)
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: true,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: []
        ) == nil)

        // Attempted token prevents reconnect loop
        let attempted: Set<String> = [MainRouteUpgradePolicy.attemptToken(for: bridge)]
        #expect(MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: attempted
        ) == nil)

        // Unplugging bridge0 prunes its token; replugging re-enables automatic upgrade
        let pruned = MainRouteUpgradePolicy.pruneAttemptedTokens(attempted, availableInterfaces: [wifi])
        #expect(pruned.isEmpty)
        let replugged = MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: "en1",
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            availableInterfaces: [wifi, bridge],
            attemptedTokens: pruned
        )
        #expect(replugged?.name == "bridge0")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    @MainActor
    func routeSwitchReconnectWorksOverBothQUICAndTCP(useQUICAutomatic: Bool) async throws {
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-route-switch-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-route-switch-b-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let idA = try NativeIdentity.ephemeral()
        let idB = try NativeIdentity.ephemeral()
        var storeA = try PeerTrustStore(directory: dirA)
        var storeB = try PeerTrustStore(directory: dirB)
        try storeA.trust(TrustedPeer(deviceID: idB.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try storeB.trust(TrustedPeer(deviceID: idA.deviceID, pairingContextID: Data(repeating: 4, count: 32), trustedAt: Date()))

        let transport: NativeTransport = useQUICAutomatic ? .quic : .tcp
        let tcpFallback = useQUICAutomatic
        let options = ControlSessionOptions(capabilities: [.heartbeat], receiveMaximum: 256 * 1024)

        func waitActive(_ node: NativeMainNode) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !node.isActive && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(node.isActive)
        }

        // First connection
        let acceptor1 = try await NativeMainNode.open(
            identity: idB, peer: idA.deviceID, directory: dirB,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        let port1 = try await acceptor1.startAccepting(bindHost: .ipv4(.loopback), port: nil)
        let dialer1 = try await NativeMainNode.open(
            identity: idA, peer: idB.deviceID, directory: dirA,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        try dialer1.connect(host: .ipv4(.loopback), port: port1)
        try await waitActive(acceptor1)
        try await waitActive(dialer1)
        #expect(dialer1.snapshot.transport == transport)

        // Route switch: close dialer with route-changed, re-accept, and reconnect
        dialer1.close(reason: "route-changed")
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !acceptor1.isStopped && ContinuousClock.now < closeDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        acceptor1.close(reason: "route-changed")

        let acceptor2 = try await NativeMainNode.open(
            identity: idB, peer: idA.deviceID, directory: dirB,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        let port2 = try await acceptor2.startAccepting(bindHost: .ipv4(.loopback), port: nil)
        let dialer2 = try await NativeMainNode.open(
            identity: idA, peer: idB.deviceID, directory: dirA,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        try dialer2.connect(host: .ipv4(.loopback), port: port2)
        try await waitActive(acceptor2)
        try await waitActive(dialer2)
        #expect(dialer2.snapshot.transport == transport)

        dialer2.close(reason: "test-done")
        acceptor2.close(reason: "test-done")
    }

    @Test
    func peerRouteAdvertisementRoundTripsAndRejectsIPv6() throws {
        let ad = PeerRouteAdvertisement(probePort: 54321, addresses: ["10.10.10.1", "10.0.0.144"])
        let encoded = try ad.encoded()
        let decoded = try PeerRouteAdvertisement.decode(encoded)
        #expect(decoded == ad)

        let invalid = PeerRouteAdvertisement(probePort: 54321, addresses: ["fe80::1"])
        #expect(throws: ControlProtocolError.self) {
            _ = try invalid.encoded()
        }
    }

    @Test
    func autoRoutePolicyPrefersMediumThenLatencyWithHysteresis() {
        let bridge = NativeNetworkInterface(name: "bridge0", index: 17, kind: "雷电", rank: 0)
        let wired = NativeNetworkInterface(name: "en0", index: 7, kind: "有线", rank: 1)
        let wifi = NativeNetworkInterface(name: "en1", index: 16, kind: "Wi-Fi", rank: 2)
        let interfaces = [bridge, wired, wifi]

        // 1. en0 at 73 ms, bridge0 at 1 ms, en1 at 12 ms -> chooses bridge0 (1 ms)
        let probedAll = [
            PeerRouteProbeResult(interfaceName: "bridge0", interfaceIndex: 17, kind: "雷电", rank: 0, localAddress: "10.10.10.4", remoteAddress: "10.10.10.1", rttMilliseconds: 1, reachable: true),
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 73, reachable: true),
            PeerRouteProbeResult(interfaceName: "en1", interfaceIndex: 16, kind: "Wi-Fi", rank: 2, localAddress: "10.0.0.244", remoteAddress: "10.0.0.144", rttMilliseconds: 12, reachable: true),
        ]
        let pickBridge = MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "en0",
            activeRTTMilliseconds: 73,
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            probedRoutes: probedAll,
            availableInterfaces: interfaces,
            attemptedTokens: []
        )
        #expect(pickBridge?.interfaceName == "bridge0")

        // 2. bridge0 unreachable, en0 at 73 ms, en1 at 4 ms -> stays on wired en0 (medium first)
        let bridgeUnreachable = [
            PeerRouteProbeResult(interfaceName: "bridge0", interfaceIndex: 17, kind: "雷电", rank: 0, localAddress: "10.10.10.4", remoteAddress: "10.10.10.1", rttMilliseconds: nil, reachable: false),
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 73, reachable: true),
            PeerRouteProbeResult(interfaceName: "en1", interfaceIndex: 16, kind: "Wi-Fi", rank: 2, localAddress: "10.0.0.244", remoteAddress: "10.0.0.144", rttMilliseconds: 4, reachable: true),
        ]
        let pickWifi = MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "en0",
            activeRTTMilliseconds: 73,
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            probedRoutes: bridgeUnreachable,
            availableInterfaces: interfaces,
            attemptedTokens: []
        )
        #expect(pickWifi == nil)

        // 2b. On Thunderbolt 30 ms while wired 3 ms / Wi-Fi 2 ms -> stays on bridge0:
        // a faster lower medium never pulls a reachable Thunderbolt session down.
        let onBridge = [
            PeerRouteProbeResult(interfaceName: "bridge0", interfaceIndex: 17, kind: "雷电", rank: 0, localAddress: "10.10.10.4", remoteAddress: "10.10.10.1", rttMilliseconds: 30, reachable: true),
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 3, reachable: true),
            PeerRouteProbeResult(interfaceName: "en1", interfaceIndex: 16, kind: "Wi-Fi", rank: 2, localAddress: "10.0.0.244", remoteAddress: "10.0.0.144", rttMilliseconds: 2, reachable: true),
        ]
        #expect(MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "bridge0", activeRTTMilliseconds: 30, selectedInterfaceName: "",
            canSwitchRoute: true, isManualEndpoint: false, isBusyOrStreaming: false,
            probedRoutes: onBridge, availableInterfaces: interfaces, attemptedTokens: []
        ) == nil)

        // 2c. Wi-Fi active but slower Thunderbolt reachable -> upgrades to bridge0 anyway.
        #expect(MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "en1", activeRTTMilliseconds: 2, selectedInterfaceName: "",
            canSwitchRoute: true, isManualEndpoint: false, isBusyOrStreaming: false,
            probedRoutes: onBridge, availableInterfaces: interfaces, attemptedTokens: []
        )?.interfaceName == "bridge0")

        // 2d. Same medium: a clearly faster sibling still wins on latency.
        let wiredA = NativeNetworkInterface(name: "en0", index: 7, kind: "有线", rank: 1)
        let wiredB = NativeNetworkInterface(name: "en5", index: 9, kind: "有线", rank: 1)
        let sameMedium = [
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 40, reachable: true),
            PeerRouteProbeResult(interfaceName: "en5", interfaceIndex: 9, kind: "有线", rank: 1, localAddress: "10.0.1.44", remoteAddress: "10.0.1.144", rttMilliseconds: 3, reachable: true),
        ]
        #expect(MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "en0", activeRTTMilliseconds: 40, selectedInterfaceName: "",
            canSwitchRoute: true, isManualEndpoint: false, isBusyOrStreaming: false,
            probedRoutes: sameMedium, availableInterfaces: [wiredA, wiredB], attemptedTokens: []
        )?.interfaceName == "en5")

        // 3. Hysteresis: en0 at 3 ms vs en1 at 2 ms (1ms jitter, worse rank) -> stays on en0
        let jitterOnly = [
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 3, reachable: true),
            PeerRouteProbeResult(interfaceName: "en1", interfaceIndex: 16, kind: "Wi-Fi", rank: 2, localAddress: "10.0.0.244", remoteAddress: "10.0.0.144", rttMilliseconds: 2, reachable: true),
        ]
        #expect(MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
            activeInterfaceName: "en0",
            activeRTTMilliseconds: 3,
            selectedInterfaceName: "",
            canSwitchRoute: true,
            isManualEndpoint: false,
            isBusyOrStreaming: false,
            probedRoutes: jitterOnly,
            availableInterfaces: [wired, wifi],
            attemptedTokens: []
        ) == nil)
    }

    @Test
    func lowestLatencyPolicySkipsSuppressedBestRouteAndFallsThroughToNextBest() {
        let bridge = NativeNetworkInterface(name: "bridge0", index: 17, kind: "雷电", rank: 0)
        let wired = NativeNetworkInterface(name: "en0", index: 7, kind: "有线", rank: 1)
        let wifi = NativeNetworkInterface(name: "en1", index: 16, kind: "Wi-Fi", rank: 2)
        let probed = [
            PeerRouteProbeResult(interfaceName: "bridge0", interfaceIndex: 17, kind: "雷电", rank: 0, localAddress: "10.10.10.4", remoteAddress: "10.10.10.1", rttMilliseconds: 1, reachable: true),
            PeerRouteProbeResult(interfaceName: "en0", interfaceIndex: 7, kind: "有线", rank: 1, localAddress: "10.0.0.44", remoteAddress: "10.0.0.144", rttMilliseconds: 5, reachable: true),
            PeerRouteProbeResult(interfaceName: "en1", interfaceIndex: 16, kind: "Wi-Fi", rank: 2, localAddress: "10.0.0.244", remoteAddress: "10.0.0.144", rttMilliseconds: 6, reachable: true),
        ]
        func pick(_ suppressed: Set<String>) -> String? {
            MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
                activeInterfaceName: "en1", activeRTTMilliseconds: 6, selectedInterfaceName: "",
                canSwitchRoute: true, isManualEndpoint: false, isBusyOrStreaming: false,
                probedRoutes: probed, availableInterfaces: [bridge, wired, wifi], attemptedTokens: suppressed
            )?.interfaceName
        }
        // Real-world screenshot: Wi-Fi 6 ms active, Thunderbolt 1 ms -> upgrade to bridge0.
        #expect(pick([]) == "bridge0")
        // bridge0 recently attempted -> must still upgrade to faster/better wired en0.
        #expect(pick(["bridge0:17"]) == "en0")
        #expect(pick(["bridge0:17", "en0:7"]) == nil)
    }

    @Test
    func busySessionKeepsRecheckingSoItUpgradesOnceIdle() {
        let busy = MainRouteUpgradePolicy.busyRecheckMilliseconds
        // Busy with no cooldown used to schedule nothing, stranding the link on wired.
        #expect(MainRouteUpgradePolicy.reevaluationDelay([:], now: 5_000, isBusy: true) == busy)
        #expect(MainRouteUpgradePolicy.reevaluationDelay([:], now: 5_000, isBusy: false) == nil)
        // A cooldown expiring sooner than the busy re-check still wins.
        let attempts: [String: UInt64] = ["bridge0:17": 0]
        let soon = MainRouteUpgradePolicy.attemptCooldownMilliseconds - 2_000
        #expect(MainRouteUpgradePolicy.reevaluationDelay(attempts, now: soon, isBusy: true) == 2_000)
        #expect(MainRouteUpgradePolicy.reevaluationDelay(attempts, now: soon, isBusy: false) == 2_000)
        #expect(MainRouteUpgradePolicy.reevaluationDelay(attempts, now: 0, isBusy: true) == busy)
    }

    @Test
    func routeUpgradeAttemptsExpireAfterCooldownInsteadOfBlacklistingForever() {
        let cooldown = MainRouteUpgradePolicy.attemptCooldownMilliseconds
        let attempts: [String: UInt64] = ["bridge0:17": 1_000, "en0:7": 20_000]
        #expect(MainRouteUpgradePolicy.suppressedTokens(attempts, now: 20_500) == ["bridge0:17", "en0:7"])
        #expect(MainRouteUpgradePolicy.suppressedTokens(attempts, now: 1_000 + cooldown) == ["en0:7"])
        #expect(MainRouteUpgradePolicy.suppressedTokens(attempts, now: 20_000 + cooldown).isEmpty)
        #expect(MainRouteUpgradePolicy.nextCooldownExpiry(attempts, now: 20_500) == cooldown - 19_500)
        #expect(MainRouteUpgradePolicy.nextCooldownExpiry(attempts, now: 20_000 + cooldown) == nil)

        let pruned = MainRouteUpgradePolicy.pruneAttemptedTokens(
            attempts,
            availableInterfaces: [NativeNetworkInterface(name: "en0", index: 7, kind: "有线", rank: 1)]
        )
        #expect(pruned == ["en0:7": 20_000])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    @MainActor
    func routeProbeExchangeAndUDPEchoWorksOverBothQUICAndTCP(useQUICAutomatic: Bool) async throws {
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-route-probe-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-route-probe-b-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let idA = try NativeIdentity.ephemeral()
        let idB = try NativeIdentity.ephemeral()
        var storeA = try PeerTrustStore(directory: dirA)
        var storeB = try PeerTrustStore(directory: dirB)
        try storeA.trust(TrustedPeer(deviceID: idB.deviceID, pairingContextID: Data(repeating: 5, count: 32), trustedAt: Date()))
        try storeB.trust(TrustedPeer(deviceID: idA.deviceID, pairingContextID: Data(repeating: 6, count: 32), trustedAt: Date()))

        let transport: NativeTransport = useQUICAutomatic ? .quic : .tcp
        let tcpFallback = useQUICAutomatic
        let options = ControlSessionOptions(capabilities: [.heartbeat, .routeProbe], receiveMaximum: 256 * 1024)

        let acceptor = try await NativeMainNode.open(
            identity: idB, peer: idA.deviceID, directory: dirB,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        let port = try await acceptor.startAccepting(bindHost: .ipv4(.loopback), port: nil)
        let dialer = try await NativeMainNode.open(
            identity: idA, peer: idB.deviceID, directory: dirA,
            options: options, transport: transport, tcpFallback: tcpFallback
        )
        var receivedAd: PeerRouteAdvertisement?
        dialer.onRouteEndpoints = { ad in
            receivedAd = ad
        }
        try dialer.connect(host: .ipv4(.loopback), port: port)

        let activeDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while (!acceptor.isActive || !dialer.isActive) && ContinuousClock.now < activeDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(acceptor.isActive && dialer.isActive)
        #expect(acceptor.routeProbeAvailable && dialer.routeProbeAvailable)

        let sessionID = try #require(acceptor.snapshot.binding?.sessionID)
        let probeServer = NativeRouteProbeServer(sessionID: sessionID)
        defer { probeServer.stop() }
        let probePort = try await probeServer.start()

        try await acceptor.sendRouteEndpoints(PeerRouteAdvertisement(probePort: probePort, addresses: ["127.0.0.1"]))

        let adDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while receivedAd == nil && ContinuousClock.now < adDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let ad = try #require(receivedAd)
        #expect(ad.probePort == probePort)
        #expect(ad.addresses == ["127.0.0.1"])

        let rtt = await NativeRouteProber.probe(
            sessionID: sessionID,
            remoteAddress: "127.0.0.1",
            remotePort: ad.probePort,
            binding: nil
        )
        #expect(rtt != nil)

        dialer.close(reason: "test-done")
        acceptor.close(reason: "test-done")
    }

    @Test
    func lanDiscoveryPacketRoundTripsAndRejectsMalformedPayloads() throws {
        let sender = try Self.randomDeviceID()
        let peer = try Self.randomDeviceID()

        let query = LanDiscoveryPacket.query(sender: sender, nonce: 0x0123_4567_89AB_CDEF)
        #expect(try LanDiscoveryPacket.decode(query.encoded()) == query)

        let presence = LanDiscoveryPacket.announce(sender: sender, purpose: .presence, tcpPort: 0, intendedPeer: nil, name: "moninla的MacBook Air (2)")
        #expect(try LanDiscoveryPacket.decode(presence.encoded()) == presence)

        let pairing = LanDiscoveryPacket.announce(sender: sender, purpose: .pairing, tcpPort: 51234, intendedPeer: nil, name: "moninla的Mac mini (2)")
        #expect(try LanDiscoveryPacket.decode(pairing.encoded()) == pairing)

        let main = LanDiscoveryPacket.announce(sender: sender, purpose: .main, tcpPort: 54321, intendedPeer: peer, name: "Mac Studio")
        #expect(try LanDiscoveryPacket.decode(main.encoded()) == main)

        let wake = LanDiscoveryPacket.pairRequest(sender: sender, nonce: 42)
        #expect(try LanDiscoveryPacket.decode(wake.encoded()) == wake)

        #expect(throws: PairingWireError.self) {
            _ = try LanDiscoveryPacket.announce(sender: sender, purpose: .pairing, tcpPort: 0, intendedPeer: nil, name: "Bad").encoded()
        }
        #expect(throws: PairingWireError.self) {
            _ = try LanDiscoveryPacket.announce(sender: sender, purpose: .main, tcpPort: 1234, intendedPeer: nil, name: "Bad").encoded()
        }
        #expect(throws: PairingWireError.self) {
            _ = try LanDiscoveryPacket.decode(Data("INVALID!".utf8))
        }
    }

    @Test
    func subnetScanTargetsCoverEnterpriseSlash22AndBoundLargeSubnets() {
        #expect(!LanDiscoveryNetworking.isLikelyVMBridge("bridge0"))
        #expect(!LanDiscoveryNetworking.isLikelyVMBridge("en0"))
        #expect(LanDiscoveryNetworking.isLikelyVMBridge("bridge100"))
        #expect(LanDiscoveryNetworking.isLikelyVMBridge("bridge102"))

        let targets22 = LanDiscoveryNetworking.subnetScanTargets(
            ip: "172.18.237.149",
            netmask: "255.255.252.0",
            excluding: ["172.18.237.149", "172.18.238.215"],
            maxHosts: 1024
        )
        #expect(targets22.count == 1020)
        #expect(targets22.contains("172.18.236.18"))
        #expect(!targets22.contains("172.18.237.149"))
        #expect(!targets22.contains("172.18.238.215"))
        #expect(!targets22.contains("172.18.236.0"))
        #expect(!targets22.contains("172.18.239.255"))

        let targets16 = LanDiscoveryNetworking.subnetScanTargets(
            ip: "10.20.30.40",
            netmask: "255.255.0.0",
            excluding: ["10.20.30.40"],
            maxHosts: 1024
        )
        #expect(targets16.count <= 1024)
        #expect(targets16.contains("10.20.30.41"))
        #expect(!targets16.contains("10.20.30.40"))
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func lanBeaconDiscoversPresenceAndWakesPairingWindowOverUnicastUDP() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-v2-lan-wake-\(UUID().uuidString)")
        let acceptorDir = root.appendingPathComponent("acceptor")
        let initiatorDir = root.appendingPathComponent("initiator")
        try FileManager.default.createDirectory(at: acceptorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: initiatorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let acceptorIdentity = try NativeIdentity.ephemeral()
        let initiatorIdentity = try NativeIdentity.ephemeral()
        let acceptorName = "moninla的MacBook Air (2)"
        let initiatorName = "moninla的Mac mini (2)"

        // Peer B opens the app in presence mode only (no open pairing listener yet).
        let beacon = NativeLanBeacon(local: acceptorIdentity.deviceID, port: 0, bindAddress: "127.0.0.1")
        #expect(beacon.start())
        defer { beacon.stop() }
        beacon.updateAdvertisements([
            LanDiscoveryAdvertisement(purpose: .presence, tcpPort: 0, name: acceptorName),
        ], broadcastUpdate: false)

        var acceptorNode: NativePairingNode?
        var acceptorCommitted: TrustedPeer?
        var approvedContext: Data?
        beacon.onPairRequest = { sender, host, port, _ in
            guard sender == initiatorIdentity.deviceID, acceptorNode == nil else { return }
            Task { @MainActor in
                do {
                    let opened = try await NativePairingNode.open(
                        identity: acceptorIdentity,
                        role: .acceptor,
                        directory: acceptorDir,
                        bindHost: .ipv4(.loopback),
                        duration: 30_000,
                        approval: .receiverConfirmation,
                        localName: acceptorName
                    )
                    acceptorNode = opened
                    opened.onLocalTrustCommitted = { acceptorCommitted = $0 }
                    opened.onSnapshot = { [weak opened] snapshot in
                        if snapshot.phase == .peerObserved, snapshot.peerConfirmed,
                           let contextID = snapshot.contextID, approvedContext != contextID {
                            approvedContext = contextID
                            opened?.approveLocally(contextID: contextID)
                        }
                    }
                    let tcpPort = try await opened.startAccepting()
                    beacon.sendAnnounce(
                        LanDiscoveryAdvertisement(purpose: .pairing, tcpPort: tcpPort, name: acceptorName),
                        toHost: host,
                        port: port
                    )
                } catch {
                    Issue.record(error)
                }
            }
        }

        // Peer A discovers Peer B via unicast LAN scanner even without mDNS.
        let discovery = NativeDiscovery(
            local: initiatorIdentity.deviceID,
            enableLanProbe: true,
            lanBeaconPort: beacon.listeningPort,
            lanEnableSubnetSweep: false,
            lanExtraTargets: [("127.0.0.1", beacon.listeningPort)]
        )
        defer { discovery.stop() }
        var discovered: [DiscoveredDevice] = []
        discovery.onDevices = { discovered = $0 }
        discovery.start()

        let discoverDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !discovered.contains(where: { $0.advertisedIdentity == acceptorIdentity.deviceID && $0.purpose == .presence })
            && ContinuousClock.now < discoverDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }

        let addable = discovered.nearbyAddable(excluding: [])
        let target = try #require(addable.first { $0.advertisedIdentity == acceptorIdentity.deviceID })
        #expect(target.purpose == .presence)
        #expect(target.name == acceptorName)
        #expect(target.discoveryHost == "127.0.0.1")

        // Peer A clicks "添加", waking Peer B's pairing window over UDP and completing mTLS pairing.
        let targetHost = try #require(target.discoveryHost)
        let wokenPortValue = await NativeLanScanner.requestPairingWindow(
            local: initiatorIdentity.deviceID,
            host: targetHost,
            peer: target.advertisedIdentity,
            beaconPort: target.beaconPort
        )
        let wokenPort = try #require(wokenPortValue)

        let initiator = try await NativePairingNode.open(
            identity: initiatorIdentity,
            role: .initiator,
            directory: initiatorDir,
            bindHost: nil,
            duration: 30_000,
            approval: .receiverConfirmation,
            localName: initiatorName
        )
        var initiatorCommitted: TrustedPeer?
        initiator.onLocalTrustCommitted = { initiatorCommitted = $0 }
        try initiator.connect(host: .ipv4(.loopback), port: wokenPort)

        let pairDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (acceptorCommitted == nil || initiatorCommitted == nil) && ContinuousClock.now < pairDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }

        await initiator.close()
        await acceptorNode?.close()

        #expect(acceptorCommitted?.deviceID == initiatorIdentity.deviceID)
        #expect(initiatorCommitted?.deviceID == acceptorIdentity.deviceID)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func lanBeaconFiltersMainAdvertisementByIntendedPeer() async throws {
        let hostID = try Self.randomDeviceID()
        let allowedPeer = try Self.randomDeviceID()
        let otherPeer = try Self.randomDeviceID()

        let beacon = NativeLanBeacon(local: hostID, port: 0, bindAddress: "127.0.0.1")
        #expect(beacon.start())
        defer { beacon.stop() }
        beacon.updateAdvertisements([
            LanDiscoveryAdvertisement(purpose: .main, tcpPort: 54321, intendedPeer: allowedPeer, name: "Host Mac"),
        ], broadcastUpdate: false)

        let allowedScanner = NativeLanScanner(
            local: allowedPeer,
            beaconPort: beacon.listeningPort,
            enableSubnetSweep: false,
            extraTargets: [("127.0.0.1", beacon.listeningPort)]
        )
        let otherScanner = NativeLanScanner(
            local: otherPeer,
            beaconPort: beacon.listeningPort,
            enableSubnetSweep: false,
            extraTargets: [("127.0.0.1", beacon.listeningPort)]
        )
        defer { allowedScanner.stop(); otherScanner.stop() }

        var allowedFound: [DiscoveredDevice] = []
        var otherFound: [DiscoveredDevice] = []
        allowedScanner.onDevices = { allowedFound = $0 }
        otherScanner.onDevices = { otherFound = $0 }
        allowedScanner.start()
        otherScanner.start()

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while allowedFound.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(150))

        #expect(allowedFound.count == 1)
        #expect(allowedFound.first?.purpose == .main)
        #expect(allowedFound.first?.intendedPeer == allowedPeer)
        #expect(otherFound.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func bonjourPresenceRegistersCallbackAndIsDiscoveredWithoutIsolationCrash() async throws {
        let local = try Self.randomDeviceID()
        let peer = try Self.randomDeviceID()
        let peerName = "Bonjour Presence Mac"

        let presence = NativeBonjourPresence(identity: peer, name: peerName, port: 47652)
        var registrationCode: Int32?
        presence.onRegistrationResult = { registrationCode = $0 }
        presence.start()
        defer { presence.stop() }

        let discovery = NativeDiscovery(local: local, enableLanProbe: false)
        var latestDevices: [DiscoveredDevice] = []
        discovery.onDevices = { latestDevices = $0 }
        discovery.start()
        defer { discovery.stop() }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (registrationCode == nil || !latestDevices.contains(where: { $0.advertisedIdentity == peer && $0.purpose == .presence }))
            && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(registrationCode == 0)
        let discovered = try #require(latestDevices.first { $0.advertisedIdentity == peer && $0.purpose == .presence })
        #expect(discovered.name == peerName)
    }
}
