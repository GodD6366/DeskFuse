import Foundation
import Network
import Testing
@testable import DeskFuseCore

@Suite("Input controller/controlled role and Wi-Fi scene memory")
struct InputEnvironmentTests {
    private static func makeDevice(_ byte: UInt8) -> DeviceID {
        try! DeviceID(spkiSHA256: Array(repeating: byte, count: 32))
    }

    @Test func onlyActiveControllerCanConfigureLayout() {
        let local = Self.makeDevice(0x11).fingerprint
        let peer = Self.makeDevice(0x22).fingerprint
        let trusted: Set<String> = [peer]
        let connected: Set<String> = [peer]

        // Fresh default: waiting for controller -> cannot configure layout.
        var engine = InputEnvironmentEngine(localDevice: local)
        engine.tick(nowMs: 1_000, trustedPeers: trusted, connectedPeers: connected, activeIncomingPeer: nil, isActivelyControlling: false)
        var snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .waitingForController)
        #expect(!snap.canConfigureLayout)

        // Enable local controller -> becomes active controller and can configure layout.
        _ = engine.enableLocalController(
            wallClockMs: 10_000,
            nowMs: 1_100,
            trustedPeers: trusted,
            connectedPeers: connected,
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .activeController)
        #expect(snap.canConfigureLayout)

        // Stop local controller -> back to waiting, cannot configure layout.
        _ = engine.stopLocalController(
            nowMs: 1_200,
            trustedPeers: trusted,
            connectedPeers: connected,
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .waitingForController)
        #expect(!snap.canConfigureLayout)

        // Peer announces controller -> local becomes controlled (not controller, cannot configure layout).
        engine.receivePresence(
            from: peer,
            isController: true,
            ssid: "HomeWiFi",
            preferred: peer,
            claimedAtMs: 12_000,
            receiverPaused: false,
            nowMs: 1_300,
            trustedPeers: trusted
        )
        engine.tick(nowMs: 1_300, trustedPeers: trusted, connectedPeers: connected, activeIncomingPeer: nil, isActivelyControlling: false)
        engine.tick(nowMs: 3_400, trustedPeers: trusted, connectedPeers: connected, activeIncomingPeer: nil, isActivelyControlling: false)
        snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .controlled(controller: peer))
        #expect(!snap.canConfigureLayout)
        #expect(snap.controlledByPeer == peer)

        // Receiver clicks "关闭控制" -> controlledPaused, still cannot configure layout.
        _ = engine.closeIncomingControl(currentController: peer)
        snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .controlledPaused(controller: peer))
        #expect(!snap.canConfigureLayout)
        #expect(snap.receiverPausedByUser)

        // Receiver clicks "恢复被控" -> controlled again.
        _ = engine.resumeIncomingControl()
        snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: connected)
        #expect(snap.roleState == .controlled(controller: peer))
        #expect(!snap.receiverPausedByUser)
    }

    @Test func wifiRulesRememberDifferentControllersPerNetworkAndRestoreAutomatically() {
        let macA = Self.makeDevice(0x11).fingerprint
        let macB = Self.makeDevice(0x22).fingerprint

        var engineA = InputEnvironmentEngine(localDevice: macA)
        var engineB = InputEnvironmentEngine(localDevice: macB)
        let trustedA: Set<String> = [macB]
        let trustedB: Set<String> = [macA]

        // 1. Both connect on HomeWiFi; user sets Mac A as controller.
        engineA.observeLocalSSID("HomeWiFi")
        engineB.observeLocalSSID("HomeWiFi")
        engineA.tick(nowMs: 1_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 1_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        let fromA = engineA.enableLocalController(
            wallClockMs: 100_000,
            nowMs: 1_100,
            trustedPeers: trustedA,
            connectedPeers: trustedA,
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        for msg in fromA {
            switch msg {
            case let .controllerSelection(controller, ssid, remember):
                engineB.receiveSelection(from: macA, controller: controller, ssid: ssid, remember: remember, trustedPeers: trustedB, wallClockMs: 100_000)
            case let .controllerPresence(isController, ssid, preferred, claimedAtMs, receiverPaused):
                engineB.receivePresence(from: macA, isController: isController, ssid: ssid, preferred: preferred, claimedAtMs: claimedAtMs, receiverPaused: receiverPaused, nowMs: 1_100, trustedPeers: trustedB)
            default: break
            }
        }
        engineB.tick(nowMs: 1_100, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        let snapAHome = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        let snapBHome = engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB)
        #expect(snapAHome.canConfigureLayout)
        #expect(snapAHome.wifiRules["HomeWiFi"] == macA)
        #expect(snapBHome.roleState == .controlled(controller: macA))
        #expect(snapBHome.wifiRules["HomeWiFi"] == macA)

        // 2. Both move to OfficeWiFi; user switches controller to Mac B.
        engineA.observeLocalSSID("OfficeWiFi")
        engineB.observeLocalSSID("OfficeWiFi")
        engineA.tick(nowMs: 5_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 5_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        let fromB = engineB.enableLocalController(
            wallClockMs: 200_000,
            nowMs: 5_100,
            trustedPeers: trustedB,
            connectedPeers: trustedB,
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        for msg in fromB {
            switch msg {
            case let .controllerSelection(controller, ssid, remember):
                engineA.receiveSelection(from: macB, controller: controller, ssid: ssid, remember: remember, trustedPeers: trustedA, wallClockMs: 200_000)
            case let .controllerPresence(isController, ssid, preferred, claimedAtMs, receiverPaused):
                engineA.receivePresence(from: macB, isController: isController, ssid: ssid, preferred: preferred, claimedAtMs: claimedAtMs, receiverPaused: receiverPaused, nowMs: 5_100, trustedPeers: trustedA)
            default: break
            }
        }
        engineA.tick(nowMs: 5_100, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)

        let snapAOffice = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        let snapBOffice = engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB)
        #expect(snapBOffice.canConfigureLayout)
        #expect(snapBOffice.wifiRules["OfficeWiFi"] == macB)
        #expect(snapBOffice.wifiRules["HomeWiFi"] == macA)
        #expect(snapAOffice.roleState == .controlled(controller: macB))
        #expect(snapAOffice.wifiRules["OfficeWiFi"] == macB)
        #expect(snapAOffice.wifiRules["HomeWiFi"] == macA)

        // 3. Both return to HomeWiFi -> Mac A automatically resumes controller, Mac B becomes controlled!
        engineA.observeLocalSSID("HomeWiFi")
        engineB.observeLocalSSID("HomeWiFi")
        engineA.tick(nowMs: 9_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 9_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)
        // Exchange refreshed presence on HomeWiFi.
        if case let .controllerPresence(cA, sA, pA, clA, rA) = engineA.presenceMessage() {
            engineB.receivePresence(from: macA, isController: cA, ssid: sA, preferred: pA, claimedAtMs: clA, receiverPaused: rA, nowMs: 9_100, trustedPeers: trustedB)
        }
        if case let .controllerPresence(cB, sB, pB, clB, rB) = engineB.presenceMessage() {
            engineA.receivePresence(from: macB, isController: cB, ssid: sB, preferred: pB, claimedAtMs: clB, receiverPaused: rB, nowMs: 9_100, trustedPeers: trustedA)
        }
        engineA.tick(nowMs: 9_100, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 9_100, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        #expect(engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA).roleState == .activeController)
        #expect(engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB).roleState == .controlled(controller: macA))
        let layoutPending = engineA.consumeLayoutPending(activeIncomingPeer: nil, connectedPeers: trustedA, isActivelyControlling: false)
        #expect(layoutPending)
    }

    @Test func wiredMacAdoptsUniquePeerSSIDAndDefersTransitionDuringActiveControl() {
        let local = Self.makeDevice(0x31).fingerprint
        let peer = Self.makeDevice(0x32).fingerprint
        let trusted: Set<String> = [peer]

        var engine = InputEnvironmentEngine(
            localDevice: local,
            localControllerEnabled: true,
            localClaimedAtMs: 5_000,
            rules: ["StudioWiFi": peer]
        )
        engine.observeLocalSSID(nil)
        engine.receivePresence(
            from: peer,
            isController: true,
            ssid: "StudioWiFi",
            preferred: peer,
            claimedAtMs: 4_000,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trusted
        )
        engine.tick(nowMs: 1_000, trustedPeers: trusted, connectedPeers: trusted, activeIncomingPeer: nil, isActivelyControlling: false)
        // Debounce period not elapsed yet.
        engine.tick(nowMs: 2_000, trustedPeers: trusted, connectedPeers: trusted, activeIncomingPeer: nil, isActivelyControlling: false)
        #expect(engine.effectiveSSID == nil)

        // Elapsed, but actively controlling -> must wait until control returns local.
        engine.tick(nowMs: 3_500, trustedPeers: trusted, connectedPeers: trusted, activeIncomingPeer: nil, isActivelyControlling: true)
        #expect(engine.effectiveSSID == nil)
        #expect(engine.snapshot(activeIncomingPeer: nil, connectedPeers: trusted).canConfigureLayout)

        // Control ends -> adopts peer SSID and applies remembered StudioWiFi rule!
        engine.tick(nowMs: 3_600, trustedPeers: trusted, connectedPeers: trusted, activeIncomingPeer: nil, isActivelyControlling: false)
        let snap = engine.snapshot(activeIncomingPeer: nil, connectedPeers: trusted)
        #expect(snap.observedSSID == nil)
        #expect(snap.effectiveSSID == "StudioWiFi")
        #expect(snap.adoptedFromPeer)
        #expect(snap.roleState == .controlled(controller: peer))
        #expect(!snap.canConfigureLayout)
    }

    @Test func forgettingPeerClearsItsWifiControllerRules() {
        let local = Self.makeDevice(0x41).fingerprint
        let peer = Self.makeDevice(0x42).fingerprint
        var engine = InputEnvironmentEngine(
            localDevice: local,
            localControllerEnabled: false,
            rules: ["Office": peer, "Home": local]
        )
        engine.forgetPeer(peer)
        #expect(engine.rules["Office"] == nil)
        #expect(engine.rules["Home"] == local)
        let dirty = engine.consumePreferencesDirty()
        #expect(dirty)
    }

    @Test func environmentWireMessagesRoundTripAndRequireCapability() throws {
        let local = Self.makeDevice(0x51)
        let peer = Self.makeDevice(0x52)
        let binding = ControlBinding(sessionID: UUID(), generation: 1)
        let trust = TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date())

        let messages: [InputLeaseWireMessage] = [
            .controllerPresence(isController: true, ssid: "Home Wi-Fi 5G", preferredController: local.fingerprint, claimedAtMs: 123_456_789, receiverPaused: false),
            .controllerPresence(isController: false, ssid: nil, preferredController: nil, claimedAtMs: nil, receiverPaused: true),
            .controllerSelection(controller: peer.fingerprint, ssid: "办公室", remember: true),
            .controllerSelection(controller: local.fingerprint, ssid: nil, remember: false),
            .forgetControllerEnvironment(ssid: "Home Wi-Fi 5G"),
        ]
        for msg in messages {
            let encoded = try msg.encoded()
            #expect(try InputLeaseWireMessage.decode(encoded) == msg)
            #expect(throws: (any Error).self) { try InputLeaseWireMessage.decode(encoded + Data([0])) }
            for count in 0..<encoded.count {
                #expect(throws: (any Error).self) { try InputLeaseWireMessage.decode(Data(encoded.prefix(count))) }
            }
        }

        // Invalid SSIDs (empty, >32 bytes, control char) must be rejected.
        for badSSID in ["", String(repeating: "a", count: 33), "wifi\nname"] {
            #expect(throws: InputWireError.invalidPayload) {
                try InputLeaseWireMessage.forgetControllerEnvironment(ssid: badSSID).encoded()
            }
        }

        // Capability gating: without .inputEnvironment, ControlSession must reject tags 13-15.
        for enabled in [false, true] {
            let caps: ControlCapabilities = enabled ? [.heartbeat, .input, .inputEnvironment] : [.heartbeat, .input]
            var session = try ControlSession(
                local: local,
                authenticatedPeer: peer,
                trust: trust,
                initiator: true,
                options: .init(capabilities: caps),
                initialBinding: binding
            )
            _ = try session.start(now: 1)
            _ = try session.receive(.hello(.init(device: peer, initiator: false, binding: binding, capabilities: caps, required: [.heartbeat], receiveMaximum: 256)), now: 2)
            _ = try session.receive(.ready(binding, trusted: true), now: 3)

            let sample = messages[0]
            if enabled {
                #expect(try session.inputLease(sample) == .inputLease(binding, sample))
                #expect(try session.receive(.inputLease(binding, sample), now: 4).inputLease == sample)
            } else {
                #expect(throws: ControlProtocolError.unsupportedCapability) { try session.inputLease(sample) }
                #expect(throws: ControlProtocolError.unsupportedCapability) { try session.receive(.inputLease(binding, sample), now: 4) }
            }
        }
    }

    @Test func screenLayoutStoreSeparatesLayoutsPerWifiSSID() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-wifi-layouts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let local = Self.makeDevice(0x61)
        let peer = Self.makeDevice(0x62)
        let localKey = try ScreenLayoutDisplayKey(device: local, displayID: "main")
        let peerKey = try ScreenLayoutDisplayKey(device: peer, displayID: "mbp")
        let localBounds = try InputDisplayBounds(x: 0, y: 0, width: 1920, height: 1080)
        let peerBounds = try InputDisplayBounds(x: 0, y: 0, width: 1440, height: 900)

        let homeLayout = try ScreenLayout(localDevice: local, displays: [
            try ScreenLayoutDisplay(key: localKey, name: "Local", role: .local,
                                    frame: try ScreenLayoutRect(x: 0, y: 0, width: 1920, height: 1080), nativeBounds: localBounds),
            try ScreenLayoutDisplay(key: peerKey, name: "Peer", role: .remote,
                                    frame: try ScreenLayoutRect(x: 1920, y: 180, width: 1440, height: 900), nativeBounds: peerBounds),
        ], revision: 1)

        let officeLayout = try ScreenLayout(localDevice: local, displays: [
            try ScreenLayoutDisplay(key: localKey, name: "Local", role: .local,
                                    frame: try ScreenLayoutRect(x: 0, y: 0, width: 1920, height: 1080), nativeBounds: localBounds),
            try ScreenLayoutDisplay(key: peerKey, name: "Peer", role: .remote,
                                    frame: try ScreenLayoutRect(x: -1440, y: 180, width: 1440, height: 900), nativeBounds: peerBounds),
        ], revision: 2)

        // Special characters like '/' and '..' in SSID must never escape the directory.
        let homeStore = ScreenLayoutStore(directory: tempDir, wifiSSID: "Home/5G/../WiFi")
        let officeStore = ScreenLayoutStore(directory: tempDir, wifiSSID: "Office-Corp")
        let defaultStore = ScreenLayoutStore(directory: tempDir, wifiSSID: nil)

        #expect(homeStore.fileURL.deletingLastPathComponent() == tempDir)
        #expect(homeStore.fileURL != officeStore.fileURL)
        #expect(homeStore.fileURL != defaultStore.fileURL)

        try await homeStore.save(homeLayout)
        try await officeStore.save(officeLayout)

        let loadedHome = try await homeStore.load()
        let loadedOffice = try await officeStore.load()
        let loadedDefault = try await defaultStore.load()

        #expect(loadedHome?.display(peerKey)?.frame.x == 1920)
        #expect(loadedOffice?.display(peerKey)?.frame.x == -1440)
        #expect(loadedDefault == nil)
    }

    @Test func nativePreferencesPersistWifiControllerRulesAndDecodeLegacyJSON() throws {
        let controllerID = Self.makeDevice(0x71).fingerprint

        var prefs = NativePreferences()
        prefs.inputControllerEnabled = true
        prefs.inputControllerClaimedAtMs = 999_000
        prefs.inputWifiControllerRules = ["HomeWiFi": controllerID]

        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: encoded)
        #expect(decoded.inputControllerEnabled)
        #expect(decoded.inputControllerClaimedAtMs == 999_000)
        #expect(decoded.inputWifiControllerRules == ["HomeWiFi": controllerID])

        // Legacy JSON without the new fields must still decode cleanly with defaults.
        var raw = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "inputControllerEnabled")
        raw.removeValue(forKey: "inputControllerClaimedAtMs")
        raw.removeValue(forKey: "inputWifiControllerRules")
        let legacyData = try JSONSerialization.data(withJSONObject: raw)
        let legacyDecoded = try JSONDecoder().decode(NativePreferences.self, from: legacyData)
        #expect(!legacyDecoded.inputControllerEnabled)
        #expect(legacyDecoded.inputControllerClaimedAtMs == nil)
        #expect(legacyDecoded.inputWifiControllerRules.isEmpty)

        // Invalid Wi-Fi rules must fail validation.
        var invalid = prefs
        invalid.inputWifiControllerRules = ["": controllerID]
        #expect(throws: HistoryError.invalidData) { _ = try invalid.validated() }
    }

    @Test func asymmetricWifiSwitchDoesNotCorruptSavedHomeRule() {
        let macA = Self.makeDevice(0x81).fingerprint
        let macB = Self.makeDevice(0x82).fingerprint
        let trustedA: Set<String> = [macB]

        // Mac A remembers HomeWiFi -> Mac A, OfficeWiFi -> Mac B.
        // Currently on OfficeWiFi with Mac B holding a newer claim (200_000 > 100_000).
        var engineA = InputEnvironmentEngine(
            localDevice: macA,
            localControllerEnabled: true,
            localClaimedAtMs: 100_000,
            rules: ["HomeWiFi": macA, "OfficeWiFi": macB]
        )
        engineA.observeLocalSSID("OfficeWiFi")
        engineA.receivePresence(
            from: macB,
            isController: true,
            ssid: "OfficeWiFi",
            preferred: macB,
            claimedAtMs: 200_000,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trustedA
        )
        engineA.tick(nowMs: 1_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        #expect(engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA).roleState == .controlled(controller: macB))

        // Mac A switches to HomeWiFi *before* Mac B sends its updated HomeWiFi presence.
        engineA.observeLocalSSID("HomeWiFi")
        engineA.tick(nowMs: 2_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        // Must NEVER overwrite HomeWiFi's saved rule with Mac B!
        #expect(engineA.rules["HomeWiFi"] == macA)
        #expect(engineA.rules["OfficeWiFi"] == macB)

        // Once Mac B reports HomeWiFi with the agreed rule, Mac A resumes activeController cleanly.
        engineA.receivePresence(
            from: macB,
            isController: true,
            ssid: "HomeWiFi",
            preferred: macA,
            claimedAtMs: 200_000,
            receiverPaused: false,
            nowMs: 2_500,
            trustedPeers: trustedA
        )
        engineA.tick(nowMs: 2_500, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        let snap = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        #expect(snap.roleState == .activeController)
        #expect(snap.canConfigureLayout)
        #expect(engineA.rules["HomeWiFi"] == macA)
    }

    @MainActor
    @Test(arguments: [NativeTransport.quic, NativeTransport.tcp])
    func environmentMessagesTravelOverBothQUICAndTCPMainConnections(transport: NativeTransport) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-env-transport-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try NativeIdentity.ephemeral()
        let second = try NativeIdentity.ephemeral()
        let firstDir = dir.appendingPathComponent("first")
        let secondDir = dir.appendingPathComponent("second")
        var firstTrust = try PeerTrustStore(directory: firstDir)
        var secondTrust = try PeerTrustStore(directory: secondDir)
        try firstTrust.trust(TrustedPeer(deviceID: second.deviceID, pairingContextID: Data(repeating: 4, count: 32), trustedAt: Date()))
        try secondTrust.trust(TrustedPeer(deviceID: first.deviceID, pairingContextID: Data(repeating: 4, count: 32), trustedAt: Date()))

        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .inputEnvironment])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDir, options: options, transport: transport, tcpFallback: false)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDir, options: options, transport: transport, tcpFallback: false)
        defer { client.close(); server.close() }

        var received: [InputLeaseWireMessage] = []
        server.onInputLease = { message in
            received.append(message)
        }

        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)

        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(client.isActive && server.isActive), ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(client.isActive && server.isActive)
        #expect(client.inputEnvironmentAvailable)
        #expect(server.inputEnvironmentAvailable)

        let expected: [InputLeaseWireMessage] = [
            .controllerPresence(isController: true, ssid: "Office-5G", preferredController: first.deviceID.fingerprint, claimedAtMs: 55_000, receiverPaused: false),
            .controllerSelection(controller: first.deviceID.fingerprint, ssid: "Office-5G", remember: true),
            .forgetControllerEnvironment(ssid: "Office-5G"),
        ]
        for msg in expected {
            try await client.sendInputLease(msg)
        }

        let recvDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while received.count < expected.count, ContinuousClock.now < recvDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(received == expected)
    }

    @Test func rolesConvergeCleanlyAfterProlongedDisconnectAndReconnect() {
        let macA = Self.makeDevice(0x91).fingerprint
        let macB = Self.makeDevice(0x92).fingerprint
        let trustedA: Set<String> = [macB]
        let trustedB: Set<String> = [macA]

        var engineA = InputEnvironmentEngine(
            localDevice: macA,
            localControllerEnabled: true,
            localClaimedAtMs: 50_000,
            rules: ["Studio": macA]
        )
        var engineB = InputEnvironmentEngine(
            localDevice: macB,
            localControllerEnabled: false,
            localClaimedAtMs: nil,
            rules: ["Studio": macA]
        )
        engineA.observeLocalSSID("Studio")
        engineB.observeLocalSSID("Studio")

        // Initial connected sync.
        engineB.receivePresence(
            from: macA, isController: true, ssid: "Studio",
            preferred: macA, claimedAtMs: 50_000, receiverPaused: false,
            nowMs: 1_000, trustedPeers: trustedB
        )
        engineA.receivePresence(
            from: macB, isController: false, ssid: "Studio",
            preferred: macA, claimedAtMs: nil, receiverPaused: false,
            nowMs: 1_000, trustedPeers: trustedA
        )
        engineA.tick(nowMs: 1_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 1_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)
        #expect(engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA).roleState == .activeController)
        #expect(engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB).roleState == .controlled(controller: macA))

        // Disconnect for longer than peerPresenceTimeoutMs (12 s).
        engineA.removeOfflinePeer(macB)
        engineB.removeOfflinePeer(macA)
        engineA.tick(nowMs: 25_000, trustedPeers: trustedA, connectedPeers: [], activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 25_000, trustedPeers: trustedB, connectedPeers: [], activeIncomingPeer: nil, isActivelyControlling: false)
        #expect(engineA.snapshot(activeIncomingPeer: nil, connectedPeers: []).roleState == .activeController)
        #expect(engineB.snapshot(activeIncomingPeer: nil, connectedPeers: []).roleState == .waitingForController)

        // Background reconnect exchanges presence again without opening any UI page.
        let fromA = engineA.presenceMessage()
        let fromB = engineB.presenceMessage()
        if case let .controllerPresence(isController, ssid, preferred, claimed, paused) = fromA {
            engineB.receivePresence(
                from: macA, isController: isController, ssid: ssid,
                preferred: preferred, claimedAtMs: claimed, receiverPaused: paused,
                nowMs: 26_000, trustedPeers: trustedB
            )
        }
        if case let .controllerPresence(isController, ssid, preferred, claimed, paused) = fromB {
            engineA.receivePresence(
                from: macB, isController: isController, ssid: ssid,
                preferred: preferred, claimedAtMs: claimed, receiverPaused: paused,
                nowMs: 26_000, trustedPeers: trustedA
            )
        }
        engineA.tick(nowMs: 26_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 26_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        let snapA = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        let snapB = engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB)
        #expect(snapA.roleState == .activeController)
        #expect(snapA.canConfigureLayout)
        #expect(snapB.roleState == .controlled(controller: macA))
    }

    /// Regression: a Mac that was explicitly enabled earlier (scene already settled,
    /// so its temporary pick survived) must hand over when a peer later takes over;
    /// otherwise both stay controller and every enter is denied with permissionDenied.
    @Test func explicitTakeoverHandsOverFromEarlierExplicitController() {
        let mbp = Self.makeDevice(0xA1).fingerprint
        let mini = Self.makeDevice(0xA2).fingerprint
        var engines = [mbp: InputEnvironmentEngine(localDevice: mbp), mini: InputEnvironmentEngine(localDevice: mini)]
        var now: UInt64 = 1_000
        func trusted(_ id: String) -> Set<String> { Set([mbp, mini]).subtracting([id]) }
        func exchange(_ messages: [String: [InputLeaseWireMessage]] = [:]) {
            for (from, to) in [(mbp, mini), (mini, mbp)] {
                for message in (messages[from] ?? []) + [engines[from]!.presenceMessage()] {
                    switch message {
                    case let .controllerPresence(isController, ssid, preferred, claimed, paused):
                        engines[to]!.receivePresence(from: from, isController: isController, ssid: ssid, preferred: preferred,
                                                     claimedAtMs: claimed, receiverPaused: paused, nowMs: now, trustedPeers: trusted(to))
                    case let .controllerSelection(controller, ssid, remember):
                        engines[to]!.receiveSelection(from: from, controller: controller, ssid: ssid, remember: remember,
                                                      trustedPeers: trusted(to), wallClockMs: now)
                    default: break
                    }
                }
            }
            for id in [mbp, mini] {
                engines[id]!.tick(nowMs: now, trustedPeers: trusted(id), connectedPeers: trusted(id), activeIncomingPeer: nil, isActivelyControlling: false)
            }
            now += 2_000
        }
        func enable(_ id: String) {
            let out = engines[id]!.enableLocalController(wallClockMs: now, nowMs: now, trustedPeers: trusted(id),
                                                         connectedPeers: trusted(id), activeIncomingPeer: nil, isActivelyControlling: false)
            for _ in 0..<3 { exchange([id: out]) }
        }
        func role(_ id: String) -> InputLocalRoleState { engines[id]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(id)).roleState }

        for id in [mbp, mini] { engines[id]!.observeLocalSSID("S.H.I.E.L.D.") }
        exchange()
        enable(mbp)
        #expect(role(mbp) == .activeController)
        #expect(role(mini) == .controlled(controller: mbp))

        enable(mini)
        #expect(role(mini) == .activeController)
        #expect(role(mbp) == .controlled(controller: mini))

        enable(mbp)
        #expect(role(mbp) == .activeController)
        #expect(role(mini) == .controlled(controller: mbp))
    }

    @Test func screenIncludedPeersAllowsTwoScreensAmongTenClipboardPeers() throws {
        let local = Self.makeDevice(0xA0)
        let peers = (1 ... 10).map { Self.makeDevice(UInt8(0xA0 + $0)) }
        let peer1 = peers[0]
        let peer2 = peers[1]
        let peer3 = peers[2]

        // Legacy config without screenIncludedPeers falls back to existing screenLayouts entries.
        var legacy = NativePreferences()
        legacy.screenLayouts[peer1.fingerprint] = PeerScreenLayout(
            localDisplayID: "1",
            remoteDisplayID: "2",
            side: .left
        )
        let legacyData = try JSONEncoder().encode(legacy)
        var raw = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        raw.removeValue(forKey: "screenIncludedPeers")
        let decodedLegacy = try JSONDecoder().decode(
            NativePreferences.self,
            from: JSONSerialization.data(withJSONObject: raw)
        )
        #expect(decodedLegacy.screenIncludedPeers == nil)
        #expect(decodedLegacy.isPeerIncludedInScreenLayout(peer1.fingerprint))
        #expect(!decodedLegacy.isPeerIncludedInScreenLayout(peer2.fingerprint))

        // 10 paired devices: add only 2 to screen sharing; all 10 keep clipboard sync enabled.
        var prefs = NativePreferences()
        prefs.setPeerIncludedInScreenLayout(true, fingerprint: peer1.fingerprint)
        prefs.setPeerIncludedInScreenLayout(true, fingerprint: peer2.fingerprint)
        let roundTripped = try JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(prefs))
        let included = peers.filter { roundTripped.isPeerIncludedInScreenLayout($0.fingerprint) }
        #expect(included.map(\.fingerprint) == [peer1.fingerprint, peer2.fingerprint])
        for peer in peers {
            #expect(roundTripped.allowsClipboardSync(for: peer))
        }

        // Removing a peer from screen sharing filters saved ScreenLayout cleanly without touching clipboard.
        let localDisplay = try ScreenLayoutDisplay(
            key: ScreenLayoutDisplayKey(device: local, displayID: "main"),
            name: "Local",
            role: .local,
            frame: ScreenLayoutRect(x: 0, y: 0, width: 1920, height: 1080),
            nativeBounds: InputDisplayBounds(x: 0, y: 0, width: 1920, height: 1080)
        )
        let peer1Display = try ScreenLayoutDisplay(
            key: ScreenLayoutDisplayKey(device: peer1, displayID: "p1"),
            name: "Peer1",
            role: .remote,
            frame: ScreenLayoutRect(x: -1512, y: 0, width: 1512, height: 982),
            nativeBounds: InputDisplayBounds(x: 0, y: 0, width: 1512, height: 982)
        )
        let peer2Display = try ScreenLayoutDisplay(
            key: ScreenLayoutDisplayKey(device: peer2, displayID: "p2"),
            name: "Peer2",
            role: .remote,
            frame: ScreenLayoutRect(x: 1920, y: 0, width: 1440, height: 900),
            nativeBounds: InputDisplayBounds(x: 0, y: 0, width: 1440, height: 900)
        )
        let layout = try ScreenLayout(localDevice: local, displays: [localDisplay, peer1Display, peer2Display])

        var updated = roundTripped
        updated.setPeerIncludedInScreenLayout(false, fingerprint: peer1.fingerprint)
        #expect(!updated.isPeerIncludedInScreenLayout(peer1.fingerprint))
        #expect(updated.isPeerIncludedInScreenLayout(peer2.fingerprint))
        #expect(updated.allowsClipboardSync(for: peer1))

        let filtered = try layout.filteringPeers(Set(updated.screenIncludedPeers ?? []))
        #expect(filtered.displays.map(\.deviceFingerprint).sorted() == [local.fingerprint, peer2.fingerprint].sorted())
        #expect(!filtered.displays.contains(where: { $0.deviceFingerprint == peer3.fingerprint }))

        // Validation rejects invalid fingerprints in screenIncludedPeers.
        var invalid = updated
        invalid.screenIncludedPeers = ["not-a-valid-fingerprint"]
        #expect(throws: IdentityError.invalidFingerprint) { _ = try invalid.validated() }
    }

    @Test func rovingLaptopHomeAndOfficePeersSimultaneouslyOnline() {
        let mbp14 = Self.makeDevice(0xB1).fingerprint
        let officeMBP = Self.makeDevice(0xB2).fingerprint
        let homeMini = Self.makeDevice(0xB3).fingerprint
        let allPeers = [mbp14, officeMBP, homeMini]

        var engines: [String: InputEnvironmentEngine] = [
            mbp14: InputEnvironmentEngine(
                localDevice: mbp14,
                localControllerEnabled: true,
                localClaimedAtMs: 100_000,
                rules: ["S.H.I.E.L.D._IoT_5G": homeMini]
            ),
            officeMBP: InputEnvironmentEngine(
                localDevice: officeMBP,
                localControllerEnabled: false
            ),
            homeMini: InputEnvironmentEngine(
                localDevice: homeMini,
                localControllerEnabled: true,
                localClaimedAtMs: 250_000,
                rules: ["S.H.I.E.L.D._IoT_5G": homeMini]
            ),
        ]

        func trusted(_ id: String) -> Set<String> { Set(allPeers).subtracting([id]) }

        func syncAll(
            nowMs: UInt64,
            locality: (String, String) -> PeerLinkLocality
        ) {
            for from in allPeers {
                let msg = engines[from]!.presenceMessage()
                for to in allPeers where to != from {
                    if case let .controllerPresence(isController, ssid, preferred, claimed, paused) = msg {
                        engines[to]!.receivePresence(
                            from: from,
                            isController: isController,
                            ssid: ssid,
                            preferred: preferred,
                            claimedAtMs: claimed,
                            receiverPaused: paused,
                            nowMs: nowMs,
                            trustedPeers: trusted(to),
                            locality: locality(to, from)
                        )
                    }
                }
            }
            for id in allPeers {
                engines[id]!.tick(
                    nowMs: nowMs,
                    trustedPeers: trusted(id),
                    connectedPeers: trusted(id),
                    activeIncomingPeer: nil,
                    isActivelyControlling: false
                )
            }
        }

        // Phase 1: mbp14 at office (Youzankeji-office), connected to officeMBP (.sameLan)
        // and homeMini (.remoteTunnel) simultaneously.
        engines[mbp14]!.observeLocalSSID("Youzankeji-office")
        engines[officeMBP]!.observeLocalSSID("Youzankeji-office")
        engines[homeMini]!.observeLocalSSID("S.H.I.E.L.D._IoT_5G")

        let officeLocality: (String, String) -> PeerLinkLocality = { a, b in
            let pair = Set([a, b])
            return pair == Set([mbp14, officeMBP]) ? .sameLan : .remoteTunnel
        }
        syncAll(nowMs: 1_000, locality: officeLocality)
        syncAll(nowMs: 2_000, locality: officeLocality)

        let mbpAtOffice = engines[mbp14]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(mbp14))
        let officeSnap = engines[officeMBP]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(officeMBP))
        let homeSnap = engines[homeMini]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(homeMini))

        #expect(!mbpAtOffice.conflict)
        #expect(mbpAtOffice.sceneKey == .wifi("Youzankeji-office"))
        #expect(mbpAtOffice.sameDeskPeers == [officeMBP])
        #expect(!mbpAtOffice.candidates.contains(homeMini))
        #expect(mbpAtOffice.roleState == .activeController)
        #expect(mbpAtOffice.canConfigureLayout)
        #expect(mbpAtOffice.wifiRules["Youzankeji-office"] == mbp14)
        #expect(mbpAtOffice.wifiRules["S.H.I.E.L.D._IoT_5G"] == homeMini)
        #expect(mbpAtOffice.peerStatuses.first(where: { $0.fingerprint == homeMini })?.scope == .otherLocation(ssid: "S.H.I.E.L.D._IoT_5G"))
        #expect(mbpAtOffice.peerStatuses.first(where: { $0.fingerprint == officeMBP })?.scope == .sameDesk(.sameSSID))

        #expect(!officeSnap.conflict)
        #expect(officeSnap.roleState == .controlled(controller: mbp14))
        #expect(officeSnap.wifiRules["Youzankeji-office"] == mbp14)

        // homeMini stays active controller at home with zero interference.
        #expect(!homeSnap.conflict)
        #expect(homeSnap.roleState == .activeController)
        #expect(homeSnap.sameDeskPeers.isEmpty)
        #expect(homeSnap.candidates == [homeMini])

        // Phase 2: mbp14 moves home (S.H.I.E.L.D._IoT_5G).
        // Even if mbp14 had a newer office enable claim, saved home rule + same-desk scoping restores homeMini cleanly.
        engines[mbp14]!.observeLocalSSID("S.H.I.E.L.D._IoT_5G")
        let homeLocality: (String, String) -> PeerLinkLocality = { a, b in
            let pair = Set([a, b])
            return pair == Set([mbp14, homeMini]) ? .sameLan : .remoteTunnel
        }
        // First tick settles mbp14's local SSID before presence broadcast, then exchange twice to converge.
        engines[mbp14]!.tick(
            nowMs: 5_000,
            trustedPeers: trusted(mbp14),
            connectedPeers: trusted(mbp14),
            activeIncomingPeer: nil,
            isActivelyControlling: false,
            peerContexts: [
                homeMini: PeerLinkContext(locality: .sameLan),
                officeMBP: PeerLinkContext(locality: .remoteTunnel),
            ]
        )
        syncAll(nowMs: 5_500, locality: homeLocality)
        syncAll(nowMs: 6_000, locality: homeLocality)

        let mbpAtHome = engines[mbp14]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(mbp14))
        let homeAtHome = engines[homeMini]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(homeMini))
        let officeRemote = engines[officeMBP]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(officeMBP))

        #expect(!mbpAtHome.conflict)
        #expect(mbpAtHome.sceneKey == .wifi("S.H.I.E.L.D._IoT_5G"))
        #expect(mbpAtHome.sameDeskPeers == [homeMini])
        #expect(!mbpAtHome.candidates.contains(officeMBP))
        #expect(mbpAtHome.roleState == .controlled(controller: homeMini))
        #expect(mbpAtHome.wifiRules["S.H.I.E.L.D._IoT_5G"] == homeMini)
        #expect(mbpAtHome.wifiRules["Youzankeji-office"] == mbp14)
        #expect(mbpAtHome.peerStatuses.first(where: { $0.fingerprint == officeMBP })?.scope == .otherLocation(ssid: "Youzankeji-office"))

        #expect(!homeAtHome.conflict)
        #expect(homeAtHome.roleState == .activeController)
        #expect(homeAtHome.sameDeskPeers == [mbp14])
        #expect(!officeRemote.conflict)

        // Phase 3: mbp14 moves back to office -> automatically resumes office controller with zero conflict.
        engines[mbp14]!.observeLocalSSID("Youzankeji-office")
        engines[mbp14]!.tick(
            nowMs: 9_000,
            trustedPeers: trusted(mbp14),
            connectedPeers: trusted(mbp14),
            activeIncomingPeer: nil,
            isActivelyControlling: false,
            peerContexts: [
                officeMBP: PeerLinkContext(locality: .sameLan),
                homeMini: PeerLinkContext(locality: .remoteTunnel),
            ]
        )
        syncAll(nowMs: 9_500, locality: officeLocality)
        syncAll(nowMs: 10_000, locality: officeLocality)

        let mbpBackAtOffice = engines[mbp14]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(mbp14))
        let officeBackSnap = engines[officeMBP]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(officeMBP))
        #expect(!mbpBackAtOffice.conflict)
        #expect(mbpBackAtOffice.roleState == .activeController)
        #expect(mbpBackAtOffice.canConfigureLayout)
        #expect(mbpBackAtOffice.wifiRules["Youzankeji-office"] == mbp14)
        #expect(mbpBackAtOffice.wifiRules["S.H.I.E.L.D._IoT_5G"] == homeMini)
        #expect(officeBackSnap.roleState == .controlled(controller: mbp14))
    }

    @Test func thunderboltDirectPeersShareDeskAcrossDifferentSSIDs() {
        let macA = Self.makeDevice(0xC1).fingerprint
        let macB = Self.makeDevice(0xC2).fingerprint
        let macC = Self.makeDevice(0xC3).fingerprint
        let all = [macA, macB, macC]

        var engines: [String: InputEnvironmentEngine] = [
            macA: InputEnvironmentEngine(localDevice: macA),
            macB: InputEnvironmentEngine(localDevice: macB),
            macC: InputEnvironmentEngine(localDevice: macC, localControllerEnabled: true, localClaimedAtMs: 50_000),
        ]
        engines[macA]!.observeLocalSSID("Youzankeji-office")
        engines[macB]!.observeLocalSSID("Corp-Guest")
        engines[macC]!.observeLocalSSID("S.H.I.E.L.D._IoT_5G")

        func trusted(_ id: String) -> Set<String> { Set(all).subtracting([id]) }
        func locality(_ a: String, _ b: String) -> PeerLinkLocality {
            Set([a, b]) == Set([macA, macB]) ? .thunderboltDirect : .remoteTunnel
        }

        func deliver(_ messages: [String: [InputLeaseWireMessage]] = [:], nowMs: UInt64, wallClockMs: UInt64) {
            for from in all {
                let batch = (messages[from] ?? []) + [engines[from]!.presenceMessage()]
                for to in all where to != from {
                    for msg in batch {
                        switch msg {
                        case let .controllerPresence(isController, ssid, preferred, claimed, paused):
                            engines[to]!.receivePresence(
                                from: from,
                                isController: isController,
                                ssid: ssid,
                                preferred: preferred,
                                claimedAtMs: claimed,
                                receiverPaused: paused,
                                nowMs: nowMs,
                                trustedPeers: trusted(to),
                                locality: locality(to, from)
                            )
                        case let .controllerSelection(controller, ssid, remember):
                            engines[to]!.receiveSelection(
                                from: from,
                                controller: controller,
                                ssid: ssid,
                                remember: remember,
                                trustedPeers: trusted(to),
                                wallClockMs: wallClockMs
                            )
                        case let .forgetControllerEnvironment(ssid):
                            engines[to]!.receiveForgetEnvironment(from: from, ssid: ssid, trustedPeers: trusted(to))
                        default:
                            break
                        }
                    }
                }
            }
            for id in all {
                engines[id]!.tick(
                    nowMs: nowMs,
                    trustedPeers: trusted(id),
                    connectedPeers: trusted(id),
                    activeIncomingPeer: nil,
                    isActivelyControlling: false
                )
            }
        }

        deliver(nowMs: 1_000, wallClockMs: 100_000)

        let initA = engines[macA]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macA))
        let initB = engines[macB]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macB))
        #expect(!initA.conflict)
        #expect(!initB.conflict)
        #expect(initA.peerStatuses.first(where: { $0.fingerprint == macB })?.scope == .sameDesk(.thunderboltDirect))
        #expect(initA.peerStatuses.first(where: { $0.fingerprint == macC })?.scope == .otherLocation(ssid: "S.H.I.E.L.D._IoT_5G"))
        #expect(initB.peerStatuses.first(where: { $0.fingerprint == macA })?.scope == .sameDesk(.thunderboltDirect))
        #expect(initB.peerStatuses.first(where: { $0.fingerprint == macC })?.scope == .otherLocation(ssid: "S.H.I.E.L.D._IoT_5G"))

        // Remote C's selection must be ignored on A and B.
        engines[macA]!.receiveSelection(from: macC, controller: macC, ssid: "S.H.I.E.L.D._IoT_5G", remember: true, trustedPeers: trusted(macA), wallClockMs: 105_000)
        #expect(engines[macA]!.temporaryController == nil)

        // Mac A enables controller -> B accepts selection across different Wi-Fi SSIDs and saves under its own Corp-Guest key.
        let outA = engines[macA]!.enableLocalController(
            wallClockMs: 110_000,
            nowMs: 2_000,
            trustedPeers: trusted(macA),
            connectedPeers: trusted(macA),
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        deliver([macA: outA], nowMs: 2_000, wallClockMs: 110_000)
        deliver(nowMs: 2_500, wallClockMs: 110_500)

        let snapA1 = engines[macA]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macA))
        let snapB1 = engines[macB]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macB))
        #expect(!snapA1.conflict)
        #expect(!snapB1.conflict)
        #expect(snapA1.roleState == .activeController)
        #expect(snapA1.wifiRules["Youzankeji-office"] == macA)
        #expect(snapB1.roleState == .controlled(controller: macA))
        #expect(snapB1.wifiRules["Corp-Guest"] == macA)
        #expect(snapB1.wifiRules["Youzankeji-office"] == nil)

        // Mac B takes over -> A hands over cleanly and updates its own Youzankeji-office rule to B.
        let outB = engines[macB]!.enableLocalController(
            wallClockMs: 200_000,
            nowMs: 4_000,
            trustedPeers: trusted(macB),
            connectedPeers: trusted(macB),
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        deliver([macB: outB], nowMs: 4_000, wallClockMs: 200_000)
        deliver(nowMs: 4_500, wallClockMs: 200_500)

        let snapA2 = engines[macA]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macA))
        let snapB2 = engines[macB]!.snapshot(activeIncomingPeer: nil, connectedPeers: trusted(macB))
        #expect(!snapA2.conflict)
        #expect(!snapB2.conflict)
        #expect(snapB2.roleState == .activeController)
        #expect(snapB2.wifiRules["Corp-Guest"] == macB)
        #expect(snapA2.roleState == .controlled(controller: macB))
        #expect(snapA2.wifiRules["Youzankeji-office"] == macB)
    }

    @Test func thunderboltDirectWithoutWifiUsesStableThunderboltSceneKey() async throws {
        let macADev = Self.makeDevice(0xD1)
        let macBDev = Self.makeDevice(0xD2)
        let macCDev = Self.makeDevice(0xD3)
        let macA = macADev.fingerprint
        let macB = macBDev.fingerprint
        let macC = macCDev.fingerprint
        let trustedA: Set<String> = [macB, macC]

        var engineA = InputEnvironmentEngine(localDevice: macA)
        var engineB = InputEnvironmentEngine(localDevice: macB)
        engineA.observeLocalSSID(nil)
        engineB.observeLocalSSID(nil)

        // Mac B is Thunderbolt direct with no Wi-Fi; Mac C is remoteTunnel reporting HomeWiFi.
        engineA.receivePresence(
            from: macB,
            isController: false,
            ssid: nil,
            preferred: nil,
            claimedAtMs: nil,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trustedA,
            locality: .thunderboltDirect
        )
        engineA.receivePresence(
            from: macC,
            isController: true,
            ssid: "HomeWiFi",
            preferred: macC,
            claimedAtMs: 50_000,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trustedA,
            locality: .remoteTunnel
        )

        // Tick well past ssidDebounceMs (2_000 ms): must NEVER adopt remoteTunnel peer's HomeWiFi!
        engineA.tick(nowMs: 1_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineA.tick(nowMs: 5_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)

        let snapA = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        #expect(snapA.effectiveSSID == nil)
        #expect(!snapA.adoptedFromPeer)
        #expect(!snapA.conflict)
        #expect(snapA.sceneKey == .thunderbolt([macB]))
        #expect(snapA.sceneKey.displayTitle == "雷电直连")
        let tbStorageKey = try #require(snapA.sceneKey.storageKey)
        #expect(tbStorageKey.hasPrefix("tb:"))
        #expect(tbStorageKey.count == 19)
        #expect(InputSharingEnvironmentRules.isThunderboltSceneStorageKey(tbStorageKey))
        #expect(InputSharingEnvironmentRules.isValidSceneStorageKey(tbStorageKey))
        #expect(snapA.sameDeskPeers == [macB])
        #expect(!snapA.candidates.contains(macC))

        // Enabling local controller remembers rule under tb:<hex> and propagates cleanly to B.
        engineB.receivePresence(
            from: macA,
            isController: false,
            ssid: nil,
            preferred: nil,
            claimedAtMs: nil,
            receiverPaused: false,
            nowMs: 5_000,
            trustedPeers: [macA],
            locality: .thunderboltDirect
        )
        engineB.tick(nowMs: 5_000, trustedPeers: [macA], connectedPeers: [macA], activeIncomingPeer: nil, isActivelyControlling: false)

        let outA = engineA.enableLocalController(
            wallClockMs: 120_000,
            nowMs: 5_500,
            trustedPeers: trustedA,
            connectedPeers: trustedA,
            activeIncomingPeer: nil,
            isActivelyControlling: false
        )
        #expect(engineA.rules[tbStorageKey] == macA)
        #expect(engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA).preferredControllerForCurrentScene == macA)

        for msg in outA {
            switch msg {
            case let .controllerSelection(controller, ssid, remember):
                engineB.receiveSelection(from: macA, controller: controller, ssid: ssid, remember: remember, trustedPeers: [macA], wallClockMs: 120_000)
            case let .controllerPresence(isController, ssid, preferred, claimed, paused):
                engineB.receivePresence(from: macA, isController: isController, ssid: ssid, preferred: preferred, claimedAtMs: claimed, receiverPaused: paused, nowMs: 5_500, trustedPeers: [macA], locality: .thunderboltDirect)
            default: break
            }
        }
        engineB.tick(nowMs: 5_500, trustedPeers: [macA], connectedPeers: [macA], activeIncomingPeer: nil, isActivelyControlling: false)
        let snapB = engineB.snapshot(activeIncomingPeer: nil, connectedPeers: [macA])
        let tbKeyOnB = try #require(snapB.sceneKey.storageKey)
        #expect(snapB.sceneKey == .thunderbolt([macA]))
        #expect(snapB.roleState == .controlled(controller: macA))
        #expect(snapB.wifiRules[tbKeyOnB] == macA)

        // ScreenLayoutStore(directory:sceneKey:) separates tb:<hex> layout from default and wifi layouts.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-tb-layouts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tbStore = ScreenLayoutStore(directory: tempDir, sceneKey: .thunderbolt([macB]))
        let wifiStore = ScreenLayoutStore(directory: tempDir, sceneKey: .wifi("HomeWiFi"))
        let defaultStore = ScreenLayoutStore(directory: tempDir, sceneKey: .defaultScene)
        #expect(tbStore.fileURL.lastPathComponent.hasPrefix("screen-layout-tb-"))
        #expect(tbStore.fileURL != wifiStore.fileURL)
        #expect(tbStore.fileURL != defaultStore.fileURL)

        let localKey = try ScreenLayoutDisplayKey(device: macADev, displayID: "main")
        let peerKey = try ScreenLayoutDisplayKey(device: macBDev, displayID: "tb-peer")
        let bounds = try InputDisplayBounds(x: 0, y: 0, width: 1920, height: 1080)
        let tbLayout = try ScreenLayout(localDevice: macADev, displays: [
            try ScreenLayoutDisplay(key: localKey, name: "A", role: .local, frame: try ScreenLayoutRect(x: 0, y: 0, width: 1920, height: 1080), nativeBounds: bounds),
            try ScreenLayoutDisplay(key: peerKey, name: "B", role: .remote, frame: try ScreenLayoutRect(x: 1920, y: 0, width: 1920, height: 1080), nativeBounds: bounds),
        ], revision: 1)

        try await tbStore.save(tbLayout)
        #expect(try await tbStore.load()?.display(peerKey)?.frame.x == 1920)
        #expect(try await wifiStore.load() == nil)
        #expect(try await defaultStore.load() == nil)
    }

    @Test func sameLanDifferentSSIDDoesNotConflictUntilExplicitlyIncluded() {
        let macA = Self.makeDevice(0xE1).fingerprint
        let macB = Self.makeDevice(0xE2).fingerprint
        let trustedA: Set<String> = [macB]
        let trustedB: Set<String> = [macA]

        var engineA = InputEnvironmentEngine(localDevice: macA, localControllerEnabled: true, localClaimedAtMs: 100_000)
        var engineB = InputEnvironmentEngine(localDevice: macB, localControllerEnabled: true, localClaimedAtMs: 200_000)
        engineA.observeLocalSSID("Home_5G")
        engineB.observeLocalSSID("Home_2.4G")

        // Initially on same LAN with different SSIDs and NOT explicitly included -> no conflict, no controller fight.
        engineA.receivePresence(
            from: macB,
            isController: true,
            ssid: "Home_2.4G",
            preferred: macB,
            claimedAtMs: 200_000,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trustedA,
            locality: .sameLan,
            includedInCurrentScene: false
        )
        engineB.receivePresence(
            from: macA,
            isController: true,
            ssid: "Home_5G",
            preferred: macA,
            claimedAtMs: 100_000,
            receiverPaused: false,
            nowMs: 1_000,
            trustedPeers: trustedB,
            locality: .sameLan,
            includedInCurrentScene: false
        )
        engineA.tick(nowMs: 1_000, trustedPeers: trustedA, connectedPeers: trustedA, activeIncomingPeer: nil, isActivelyControlling: false)
        engineB.tick(nowMs: 1_000, trustedPeers: trustedB, connectedPeers: trustedB, activeIncomingPeer: nil, isActivelyControlling: false)

        let snapA1 = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        let snapB1 = engineB.snapshot(activeIncomingPeer: nil, connectedPeers: trustedB)
        #expect(!snapA1.conflict)
        #expect(!snapB1.conflict)
        #expect(snapA1.roleState == .activeController)
        #expect(snapB1.roleState == .activeController)
        #expect(snapA1.sameDeskPeers.isEmpty)
        #expect(snapB1.sameDeskPeers.isEmpty)
        #expect(snapA1.peerStatuses.first(where: { $0.fingerprint == macB })?.scope == .sameLanDifferentSSID(ssid: "Home_2.4G"))
        #expect(snapB1.peerStatuses.first(where: { $0.fingerprint == macA })?.scope == .sameLanDifferentSSID(ssid: "Home_5G"))

        // Once explicitly included in the current scene via live peerContexts on tick,
        // promoted immediately to .sameDesk(.sameLanIncluded) and participates cleanly in election.
        engineA.tick(
            nowMs: 2_000,
            trustedPeers: trustedA,
            connectedPeers: trustedA,
            activeIncomingPeer: nil,
            isActivelyControlling: false,
            peerContexts: [macB: PeerLinkContext(locality: .sameLan, includedInCurrentScene: true)]
        )
        let snapA2 = engineA.snapshot(activeIncomingPeer: nil, connectedPeers: trustedA)
        #expect(!snapA2.conflict)
        #expect(snapA2.sameDeskPeers == [macB])
        #expect(snapA2.candidates == [macA, macB].sorted())
        #expect(snapA2.peerStatuses.first(where: { $0.fingerprint == macB })?.scope == .sameDesk(.sameLanIncluded))
        #expect(snapA2.roleState == .controlled(controller: macB))
        #expect(snapA2.wifiRules["Home_5G"] == macB)
    }

    @Test func screenIncludedPeersBySceneIsolatesHomeAndOfficeAndLegacyCompat() throws {
        let officeMBP = Self.makeDevice(0xF1).fingerprint
        let homeMini = Self.makeDevice(0xF2).fingerprint
        let tbPeer = Self.makeDevice(0xF3).fingerprint
        let tbKey = try #require(InputSceneKey.thunderbolt([tbPeer]).storageKey)

        // 1. Legacy upgrade compatibility: no per-scene entry yet falls back to legacy
        // screenIncludedPeers ONLY for same-desk peers, never leaking remote peers!
        var legacyPrefs = NativePreferences()
        legacyPrefs.setPeerIncludedInScreenLayout(true, fingerprint: officeMBP)
        legacyPrefs.setPeerIncludedInScreenLayout(true, fingerprint: homeMini)
        #expect(!legacyPrefs.hasExplicitScreenIncludedPeers(forSceneKey: "Youzankeji-office"))
        #expect(legacyPrefs.screenIncludedPeers(forSceneKey: "Youzankeji-office") == nil)
        #expect(legacyPrefs.isPeerIncludedInScreenLayout(officeMBP, sceneKey: "Youzankeji-office", peerIsSameDesk: true))
        #expect(!legacyPrefs.isPeerIncludedInScreenLayout(homeMini, sceneKey: "Youzankeji-office", peerIsSameDesk: false))

        // 2. Explicit per-scene isolation: office includes only officeMBP, home includes only homeMini, TB includes tbPeer.
        var prefs = NativePreferences()
        prefs.setPeerIncludedInScreenLayout(true, fingerprint: officeMBP, sceneKey: "Youzankeji-office")
        prefs.setPeerIncludedInScreenLayout(true, fingerprint: homeMini, sceneKey: "S.H.I.E.L.D._IoT_5G")
        prefs.setPeerIncludedInScreenLayout(true, fingerprint: tbPeer, sceneKey: tbKey)
        prefs.inputWifiControllerRules[tbKey] = tbPeer

        #expect(prefs.hasExplicitScreenIncludedPeers(forSceneKey: "Youzankeji-office"))
        #expect(prefs.isPeerIncludedInScreenLayout(officeMBP, sceneKey: "Youzankeji-office"))
        #expect(!prefs.isPeerIncludedInScreenLayout(homeMini, sceneKey: "Youzankeji-office"))
        #expect(prefs.isPeerIncludedInScreenLayout(homeMini, sceneKey: "S.H.I.E.L.D._IoT_5G"))
        #expect(!prefs.isPeerIncludedInScreenLayout(officeMBP, sceneKey: "S.H.I.E.L.D._IoT_5G"))
        #expect(prefs.isPeerIncludedInScreenLayout(tbPeer, sceneKey: tbKey))

        // Seed peers when mutating an uninitialized scene preserves existing seeds.
        prefs.setPeerIncludedInScreenLayout(false, fingerprint: officeMBP, sceneKey: "Studio", seedPeers: [officeMBP, homeMini])
        #expect(prefs.screenIncludedPeers(forSceneKey: "Studio") == [homeMini])

        // 3. Round-trip JSON encode/decode and legacy JSON decode without screenIncludedPeersByScene.
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: encoded)
        #expect(decoded.screenIncludedPeersByScene == prefs.screenIncludedPeersByScene)
        #expect(decoded.inputWifiControllerRules[tbKey] == tbPeer)

        var raw = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "screenIncludedPeersByScene")
        let legacyDecoded = try JSONDecoder().decode(
            NativePreferences.self,
            from: JSONSerialization.data(withJSONObject: raw)
        )
        #expect(legacyDecoded.screenIncludedPeersByScene.isEmpty)

        // 4. Validation rejects invalid scene keys, duplicate entries, and invalid fingerprints.
        var invalidEmptyKey = prefs
        invalidEmptyKey.screenIncludedPeersByScene[""] = [officeMBP]
        #expect(throws: HistoryError.invalidData) { _ = try invalidEmptyKey.validated() }

        var invalidControlKey = prefs
        invalidControlKey.screenIncludedPeersByScene["Bad\nKey"] = [officeMBP]
        #expect(throws: HistoryError.invalidData) { _ = try invalidControlKey.validated() }

        var invalidDuplicate = prefs
        invalidDuplicate.screenIncludedPeersByScene["Youzankeji-office"] = [officeMBP, officeMBP]
        #expect(throws: HistoryError.invalidData) { _ = try invalidDuplicate.validated() }

        var invalidFingerprint = prefs
        invalidFingerprint.screenIncludedPeersByScene["Youzankeji-office"] = ["not-a-fingerprint"]
        #expect(throws: IdentityError.invalidFingerprint) { _ = try invalidFingerprint.validated() }

        // 5. removePeerFromScreenLayoutPreferences prunes peer from every scene entry.
        var pruned = decoded
        pruned.removePeerFromScreenLayoutPreferences(homeMini)
        #expect(!pruned.isPeerIncludedInScreenLayout(homeMini, sceneKey: "S.H.I.E.L.D._IoT_5G"))
        #expect(!pruned.isPeerIncludedInScreenLayout(homeMini, sceneKey: "Studio"))
        #expect(pruned.isPeerIncludedInScreenLayout(officeMBP, sceneKey: "Youzankeji-office"))
    }
}
