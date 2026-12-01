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
}
