import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Typed input envelopes and lease Control messages")
struct InputWireTests {
    private let local = try! DeviceID(spkiSHA256: Array(repeating: 91, count: 32))
    private let peer = try! DeviceID(spkiSHA256: Array(repeating: 92, count: 32))
    private let binding = ControlBinding(sessionID: UUID(), generation: 1)
    private func lease() -> InputLease {
        InputLease(id: UUID(), session: InputSession(id: binding.sessionID, generation: binding.generation, controller: peer, target: local), displayID: "display-1", topologyGeneration: 1)
    }
    @Test func everyInputPayloadHasAnExactRoundTripAndBoundedReassembly() throws {
        let lease = lease()
        let zero = MotionSample(epoch: 1, sequence: 0, totals: .zero)
        let sample = MotionSample(epoch: 1, sequence: 2, totals: .init(dx: 10, dy: -2, scrollX: 0.5, scrollY: -1))
        let events: [InputWirePayload] = [
            .reliable(.enter(epoch: 1, anchor: .init(x: 10, y: 20), held: [.key(page: 7, usage: 225), .key(page: 7, usage: 4), .button(1)]), sequence: 1),
            .reliable(.transition(final: sample, nextEpoch: 2, anchor: .init(x: 20, y: 30), event: .press(.button(0))), sequence: 2),
            .reliable(.transition(final: sample, nextEpoch: 2, anchor: .init(x: 20, y: 30), event: .press(.appleFn)), sequence: 2),
            .reliable(.transition(final: sample, nextEpoch: 2, anchor: .init(x: 20, y: 30), event: .release(.appleFn)), sequence: 2),
            .reliable(.transition(final: zero, nextEpoch: 2, anchor: .init(x: 0, y: 0), event: .release(.key(page: 7, usage: 4))), sequence: 2),
            .reliable(.transition(final: sample, nextEpoch: 2, anchor: .init(x: 0, y: 0), event: .keyRepeat(.key(page: 7, usage: 4))), sequence: 2),
            .reliable(.transition(final: sample, nextEpoch: 2, anchor: .init(x: 0, y: 0), event: .discreteScroll(x: 1, y: -1)), sequence: 2),
            .reliable(.snapshot(sample), sequence: 3), .reliable(.leave(final: zero, anchor: .init(x: 0, y: 0)), sequence: 4),
            .reliable(.reset, sequence: 5), .motion(sample)
        ]
        for event in events {
            let packet = InputWirePacket(lease: lease, payload: event), framed = try packet.framed()
            for split in 0...framed.count {
                var decoder = try ControlMessageDecoder(maximum: InputWireEnvelope.maximumBodyBytes)
                let bodies = try decoder.append(Data(framed.prefix(split)), now: 1) + decoder.append(Data(framed.dropFirst(split)), now: 2)
                let body = try #require(bodies.first)
                let envelope = try InputWireEnvelope(body: body, channel: event.channel, expectedBinding: binding)
                #expect(try envelope.decode(authorized: lease) == packet)
            }
        }
    }
    @Test func leaseMessagesRejectInvalidTargetsDurationsAndTrailingData() throws {
        let request = UUID(), lease = UUID()
        let messages: [InputLeaseWireMessage] = [.request(requestID: request, displayID: "主显示器", topologyGeneration: 2, ttl: 1),
                                                .grant(requestID: request, leaseID: lease, displayID: "display-1", topologyGeneration: 1, ttl: 2_000),
                                                .renew(leaseID: lease, ttl: 200), .renewed(leaseID: lease, ttl: 200), .release(leaseID: lease),
                                                .revoked(leaseID: lease, reason: .permissionRevoked),
                                                .revoked(leaseID: lease, reason: .secureInput),
                                                .denied(requestID: request, reason: .busy),
                                                .denied(requestID: request, reason: .secureInput)]
        for message in messages {
            let encoded = try message.encoded()
            #expect(try InputLeaseWireMessage.decode(encoded) == message)
            #expect(throws: (any Error).self) { try InputLeaseWireMessage.decode(encoded + Data([0])) }
            for count in 0..<encoded.count { #expect(throws: (any Error).self) { try InputLeaseWireMessage.decode(Data(encoded.prefix(count))) } }
            let outer = try ControlMessage.inputLease(binding, message).framed()
            #expect(try ControlMessage.decode(Data(outer.dropFirst(4))) == .inputLease(binding, message))
        }
        for ttl: UInt64 in [0, 2_001, .max] {
            #expect(throws: InputWireError.invalidPayload) { try InputLeaseWireMessage.renew(leaseID: lease, ttl: ttl).encoded() }
        }
        for display in ["", String(repeating: "x", count: 129), "display\n1"] {
            #expect(throws: InputWireError.invalidPayload) { try InputLeaseWireMessage.request(requestID: request, displayID: display, topologyGeneration: 1, ttl: 100).encoded() }
        }
        for generation: UInt64 in [0, .max] {
            #expect(throws: InputWireError.invalidPayload) { try InputLeaseWireMessage.request(requestID: request, displayID: "main", topologyGeneration: generation, ttl: 100).encoded() }
        }
    }
    @Test func envelopeRejectsBindingAndChannelBeforePayloadAndLeaseBeforeEventDecode() throws {
        let lease = lease(), packet = InputWirePacket(lease: lease, payload: .reliable(.reset, sequence: 1))
        let body = Data(try packet.framed().dropFirst(4))
        #expect(throws: InputWireError.bindingMismatch) { try InputWireEnvelope(body: body, channel: .inputControl, expectedBinding: .init(sessionID: UUID(), generation: 1)) }
        #expect(throws: InputWireError.wrongChannel) { try InputWireEnvelope(body: body, channel: .motion, expectedBinding: binding) }
        #expect(throws: InputWireError.wrongChannel) { try InputWireEnvelope(body: body, channel: .control, expectedBinding: binding) }
        var malformed = Data(body.prefix(49)); malformed[48] = 1 // Enter tag without any event fields.
        let envelope = try InputWireEnvelope(body: malformed, channel: .inputControl, expectedBinding: binding)
        let otherLease = InputLease(id: UUID(), session: lease.session, displayID: lease.displayID, topologyGeneration: 1)
        #expect(throws: InputWireError.leaseMismatch) { try envelope.decode(authorized: otherLease) }
        #expect(throws: InputWireError.malformed) { try envelope.decode(authorized: lease) }
        #expect(throws: InputWireError.tooLarge) { try InputWireEnvelope(body: Data(repeating: 0, count: 4097), channel: .inputControl, expectedBinding: binding) }
    }
    @Test func maliciousEventFieldsCannotBecomeNativeInput() throws {
        let lease = lease()
        let packet = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [.key(page: 7, usage: 4)]), sequence: 1))
        let body = Data(try packet.framed().dropFirst(4))
        for fault in ["duplicate", "nan", "usage", "count", "extra", "sequence"] {
            var changed = body
            switch fault {
            case "duplicate": changed[81] = 2; changed.append(body.subdata(in: 83..<88))
            case "nan": changed.replaceSubrange(65..<73, with: [0,0,0,0,0,0,248,127])
            case "usage": changed[86] = 0
            case "count": changed[81] = 1; changed[82] = 1
            case "extra": changed.append(0)
            case "sequence": changed.replaceSubrange(49..<57, with: Data(repeating: 0, count: 8))
            default: break
            }
            let envelope = try InputWireEnvelope(body: changed, channel: .inputControl, expectedBinding: binding)
            #expect(throws: (any Error).self) { try envelope.decode(authorized: lease) }
        }
        let invalid: [InputWirePayload] = [.motion(.init(epoch: 1, sequence: 0, totals: .zero)), .motion(.init(epoch: 1, sequence: 1, totals: .init(dx: .infinity))),
                                           .reliable(.enter(epoch: 1, anchor: .init(x: .nan, y: 0), held: []), sequence: 1),
                                           .reliable(.reset, sequence: .max)]
        for payload in invalid { #expect(throws: InputWireError.invalidPayload) { try InputWirePacket(lease: lease, payload: payload).framed() } }
    }
    @Test func capabilityAndBothReadyRemainIndependentOfValidLeaseBytes() throws {
        let trust = TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date())
        let message = InputLeaseWireMessage.request(requestID: UUID(), displayID: "main", topologyGeneration: 1, ttl: 500)
        for enabled in [false, true] {
            let capabilities: ControlCapabilities = enabled ? [.heartbeat, .input] : [.heartbeat]
            var session = try ControlSession(local: local, authenticatedPeer: peer, trust: trust, initiator: true, options: .init(capabilities: capabilities), initialBinding: binding)
            _ = try session.start(now: 1)
            #expect(throws: ControlProtocolError.notReady) { try session.inputLease(message) }
            _ = try session.receive(.hello(.init(device: peer, initiator: false, binding: binding, capabilities: capabilities, required: [.heartbeat], receiveMaximum: 256)), now: 2)
            #expect(throws: ControlProtocolError.notReady) { try session.validateInputBinding(binding) }
            _ = try session.receive(.ready(binding, trusted: true), now: 3)
            if enabled {
                #expect(try session.inputLease(message) == .inputLease(binding, message))
                #expect(try session.receive(.inputLease(binding, message), now: 4).inputLease == message)
                #expect(throws: ControlProtocolError.bindingMismatch) { try session.validateInputBinding(.init(sessionID: binding.sessionID, generation: 2)) }
            } else {
                #expect(throws: ControlProtocolError.unsupportedCapability) { try session.inputLease(message) }
                #expect(throws: ControlProtocolError.unsupportedCapability) { try session.receive(.inputLease(binding, message), now: 4) }
            }
        }
    }
    @Test func displayAdvertisementIsBoundedUniqueAndRejectsInvalidGeometry() throws {
        let display = try InputDisplayDescriptor(id: "screen-1", name: "主显示器", bounds: .init(x: -100, y: 20, width: 200, height: 100))
        let message = InputLeaseWireMessage.targets(topologyGeneration: 2, displays: [display])
        let bytes = try message.encoded()
        #expect(try InputLeaseWireMessage.decode(bytes) == message)
        #expect(throws: InputWireError.invalidPayload) { try InputLeaseWireMessage.targets(topologyGeneration: 1, displays: [display, display]).encoded() }
        #expect(throws: InputWireError.invalidPayload) { try InputLeaseWireMessage.targets(topologyGeneration: 1, displays: []).encoded() }
        #expect(throws: InputWireError.invalidPayload) { try InputDisplayBounds(x: 0, y: 0, width: .nan, height: 100) }
        #expect(throws: InputWireError.invalidPayload) { try InputDisplayBounds(x: 0, y: 0, width: 0, height: 100) }
        #expect(throws: InputWireError.invalidPayload) { try InputDisplayDescriptor(id: "screen\n1", name: "screen", bounds: display.bounds) }
        #expect(display.bounds.clamped(.init(x: 500, y: -1)) == .init(x: 99, y: 20))
        for count in 0..<bytes.count { #expect(throws: (any Error).self) { try InputLeaseWireMessage.decode(Data(bytes.prefix(count))) } }
        #expect(throws: InputWireError.malformed) { try InputLeaseWireMessage.decode(bytes + Data([0])) }
    }

    @Test func layoutSyncAndDisplayWallpaperRoundTripAndRetargetSymmetrically() throws {
        let localDisplay = try InputDisplayDescriptor(id: "local-1", name: "Mac mini", bounds: .init(x: 0, y: 0, width: 2048, height: 1152))
        let peerDisplay = try InputDisplayDescriptor(id: "peer-1", name: "MBP 14", bounds: .init(x: 0, y: 0, width: 1512, height: 982))
        let layout = try ScreenLayoutComposer.compose(
            localDevice: local,
            localDisplays: [localDisplay],
            peers: [try ScreenLayoutPeerDisplays(device: peer, displays: [peerDisplay])],
            preferredSide: .left
        )
        let payload = try ScreenLayoutStore.encode(layout)
        let syncMsg = InputLeaseWireMessage.layoutSync(revision: 1_700_000_000_000, payload: payload)
        let encodedSync = try syncMsg.encoded()
        #expect(try InputLeaseWireMessage.decode(encodedSync) == syncMsg)
        #expect(throws: InputWireError.malformed) { try InputLeaseWireMessage.decode(encodedSync + Data([1])) }

        let decoded = try ScreenLayoutStore.decode(payload)
        let retargeted = try decoded.retargeted(toLocalDevice: peer, revision: 1_700_000_000_000)
        #expect(retargeted.localDevice == peer.fingerprint)
        #expect(retargeted.localDisplays.map(\.key.displayID) == ["peer-1"])
        #expect(retargeted.remoteDisplays.map(\.key.displayID) == ["local-1"])
        // Exact 2D coordinates are preserved identically on both sides.
        let origPeerFrame = try #require(layout.displays(of: peer.fingerprint).first?.frame)
        let syncPeerFrame = try #require(retargeted.displays(of: peer.fingerprint).first?.frame)
        #expect(origPeerFrame == syncPeerFrame)

        let wallpaper = InputLeaseWireMessage.displayWallpaper(displayID: "peer-1", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let encodedWall = try wallpaper.encoded()
        #expect(try InputLeaseWireMessage.decode(encodedWall) == wallpaper)
        let clearWall = InputLeaseWireMessage.displayWallpaper(displayID: "peer-1", jpeg: Data())
        #expect(try InputLeaseWireMessage.decode(try clearWall.encoded()) == clearWall)
        let requestWall = InputLeaseWireMessage.requestWallpapers
        #expect(try InputLeaseWireMessage.decode(try requestWall.encoded()) == requestWall)
        #expect(throws: InputWireError.malformed) {
            try InputLeaseWireMessage.decode(try requestWall.encoded() + Data([0]))
        }
        #expect(throws: InputWireError.tooLarge) {
            try InputLeaseWireMessage.displayWallpaper(displayID: "peer-1", jpeg: Data(repeating: 0, count: InputLeaseWireMessage.maximumWallpaperBytes + 1)).encoded()
        }
    }

    @Test func composerPrunesRemovedLocalAndOnlinePeerDisplaysButKeepsOfflinePeers() throws {
        let offlinePeer = try DeviceID(fullFingerprint: String(repeating: "c", count: 64))
        let mainDisplay = try InputDisplayDescriptor(id: "local-main", name: "Kuycon G27-X", bounds: .init(x: 0, y: 0, width: 2048, height: 1152))
        let virtualDisplay = try InputDisplayDescriptor(id: "local-uu", name: "UU 远程 1", bounds: .init(x: 2048, y: 0, width: 1920, height: 1080))
        let peerMain = try InputDisplayDescriptor(id: "peer-main", name: "MBP 14", bounds: .init(x: 0, y: 0, width: 1512, height: 982))
        let peerVirtual = try InputDisplayDescriptor(id: "peer-uu", name: "UU 远程 2", bounds: .init(x: 1512, y: 0, width: 1920, height: 1080))
        let offlineDisplay = try InputDisplayDescriptor(id: "offline-1", name: "Offline Mac", bounds: .init(x: 0, y: 0, width: 1440, height: 900))

        let saved = try ScreenLayoutComposer.compose(
            localDevice: local,
            localDisplays: [mainDisplay, virtualDisplay],
            peers: [
                try ScreenLayoutPeerDisplays(device: peer, displays: [peerMain, peerVirtual]),
                try ScreenLayoutPeerDisplays(device: offlinePeer, displays: [offlineDisplay]),
            ],
            preferredSide: .left
        )
        #expect(saved.displays.count == 5)

        // Both virtual displays exit (local + online peer), while offlinePeer is not connected.
        let updated = try ScreenLayoutComposer.compose(
            localDevice: local,
            localDisplays: [mainDisplay],
            peers: [try ScreenLayoutPeerDisplays(device: peer, displays: [peerMain])],
            saved: saved,
            preferredSide: .left
        )
        let ids = Set(updated.displays.map(\.key.displayID))
        #expect(ids == Set(["local-main", "peer-main", "offline-1"]))
        #expect(!ids.contains("local-uu"))
        #expect(!ids.contains("peer-uu"))
    }

    @Test func composerPreservesNativeRigidArrangementAndRepairsSplitSavedLocalLayout() throws {
        // Real user scenario: Built-in display at bottom-left (0, 0, 1512x982),
        // external PHL 276B9 at top-right (1512, -980, 1920x1080).
        let builtIn = try InputDisplayDescriptor(id: "builtin", name: "Built-in", bounds: .init(x: 0, y: 0, width: 1512, height: 982))
        let external = try InputDisplayDescriptor(id: "phl", name: "PHL 276B9", bounds: .init(x: 1512, y: -980, width: 1920, height: 1080))
        let peerMain = try InputDisplayDescriptor(id: "peer-1", name: "godClaw MBP", bounds: .init(x: 0, y: 0, width: 2048, height: 1152))

        // Corrupted saved layout where local monitors were split with a peer in the middle.
        let corruptedSaved = try ScreenLayout(
            localDevice: local,
            displays: [
                try ScreenLayoutDisplay(
                    key: try ScreenLayoutDisplayKey(device: local, displayID: "phl"),
                    name: "PHL 276B9",
                    role: .local,
                    frame: try ScreenLayoutRect(x: -2048 - 1920, y: 0, width: 1920, height: 1080),
                    nativeBounds: external.bounds
                ),
                try ScreenLayoutDisplay(
                    key: try ScreenLayoutDisplayKey(device: peer, displayID: "peer-1"),
                    name: "godClaw MBP",
                    role: .remote,
                    frame: try ScreenLayoutRect(x: -2048, y: 0, width: 2048, height: 1152),
                    nativeBounds: peerMain.bounds
                ),
                try ScreenLayoutDisplay(
                    key: try ScreenLayoutDisplayKey(device: local, displayID: "builtin"),
                    name: "Built-in",
                    role: .local,
                    frame: try ScreenLayoutRect(x: 0, y: 0, width: 1512, height: 982),
                    nativeBounds: builtIn.bounds
                ),
            ],
            revision: 5
        )

        let repaired = try ScreenLayoutComposer.compose(
            localDevice: local,
            localDisplays: [builtIn, external],
            peers: [try ScreenLayoutPeerDisplays(device: peer, displays: [peerMain])],
            saved: corruptedSaved,
            preferredSide: .right
        )

        let repairedBuiltIn = try #require(repaired.localDisplays.first { $0.key.displayID == "builtin" })
        let repairedExternal = try #require(repaired.localDisplays.first { $0.key.displayID == "phl" })
        let repairedPeer = try #require(repaired.remoteDisplays.first { $0.key.displayID == "peer-1" })

        // Local monitors must match exact macOS relative position (top-right relative to built-in).
        #expect(repairedExternal.frame.x - repairedBuiltIn.frame.x == 1512)
        #expect(repairedExternal.frame.y - repairedBuiltIn.frame.y == -980)
        // Peer must not overlap either local monitor.
        #expect(!repairedPeer.frame.intersects(repairedBuiltIn.frame))
        #expect(!repairedPeer.frame.intersects(repairedExternal.frame))
    }

}
