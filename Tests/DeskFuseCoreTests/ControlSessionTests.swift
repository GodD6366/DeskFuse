import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Control framing and mutual readiness")
struct ControlSessionTests {
    private let first = try! DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
    private let second = try! DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
    private let binding = ControlBinding(sessionID: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!, generation: 1)

    private func record(_ peer: DeviceID) -> TrustedPeer { TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()) }
    private func pair(firstOptions: ControlSessionOptions = .init(), secondOptions: ControlSessionOptions = .init()) throws -> (ControlSession, ControlSession) {
        (try ControlSession(local: first, authenticatedPeer: second, trust: record(second), initiator: true, options: firstOptions, initialBinding: binding),
         try ControlSession(local: second, authenticatedPeer: first, trust: record(first), initiator: false, options: secondOptions))
    }
    private func handshake(_ first: inout ControlSession, _ second: inout ControlSession) throws {
        let hello = try #require(first.start(now: 100).outbound.first)
        _ = try second.start(now: 100)
        let reply = try second.receive(hello, now: 101).outbound
        let ready = try #require(first.receive(reply[0], now: 102).outbound.first)
        #expect(!first.isActive && !second.isActive)
        _ = try first.receive(reply[1], now: 103)
        #expect(first.isActive && !second.isActive)
        #expect(throws: ControlProtocolError.notReady) { try second.deliveryProbe(Data([1])) }
        _ = try second.receive(ready, now: 104)
        #expect(first.isActive && second.isActive)
    }

    @Test(arguments: [false, true])
    func clipboardFileWireMessagesUseNegotiatedCapability(supported: Bool) throws {
        let standard: ControlCapabilities = [.heartbeat, .clipboard, .bulk, .transfer]
        var (first, second) = try pair(firstOptions: .init(capabilities: standard.union(.clipboardFiles)),
                                       secondOptions: .init(capabilities: supported ? standard.union(.clipboardFiles) : standard))
        try handshake(&first, &second)
        let manifest = try TransferManifest(entries: [TransferEntry(path: "folder", kind: .directory)])
        let offer = TransferControlMessage.clipboardOffer(manifest)
        if supported {
            for message in [TransferControlMessage.clipboardAvailability(true), offer] {
                let onWire = try first.transfer(message)
                #expect(try second.receive(onWire, now: 105).transfer == message)
            }
        } else {
            #expect(throws: ControlProtocolError.unsupportedCapability) { try first.transfer(offer) }
            let standardOffer = try first.transfer(.offer(manifest))
            #expect(try second.receive(standardOffer, now: 105).transfer == .offer(manifest))
            #expect(throws: ControlProtocolError.unsupportedCapability) { try second.receive(.transfer(binding, offer), now: 106) }
        }
    }

    @Test(arguments: [false, true])
    func shelfControlRequiresNegotiationAndExactPayload(supported: Bool) throws {
        let standard: ControlCapabilities = [.heartbeat, .transfer, .bulk]
        var (first, second) = try pair(firstOptions: .init(capabilities: standard.union([.sharedShelf, .sharedShelfSync])),
                                       secondOptions: .init(capabilities: supported ? standard.union([.sharedShelf, .sharedShelfSync]) : standard))
        try handshake(&first, &second)
        let item = UUID(), manifest = try TransferManifest(entries: [TransferEntry(path: "folder", kind: .directory)])
        let messages: [TransferControlMessage] = [.shelfShow(nil), .shelfOffer(item, manifest), .shelfConsumed(item), .shelfWithdraw(item), .shelfParticipation(true)]
        for (index, message) in messages.enumerated() {
            let data = try message.encoded()
            #expect(data[8] == UInt8(index + 6))
            #expect(try TransferControlMessage.decode(data) == message)
            if supported {
                #expect(try second.receive(first.transfer(message), now: 105).transfer == message)
            } else {
                #expect(throws: ControlProtocolError.unsupportedCapability) { try first.transfer(message) }
            }
        }
        let anchored = TransferControlMessage.shelfShow(ShelfAnchor(x: 0.25, y: 0.75))
        let anchoredWire = try anchored.encoded()
        #expect(anchoredWire.count == 25 && anchoredWire[8] == 6)
        #expect(try TransferControlMessage.decode(anchoredWire) == anchored)
        let hideWire = try TransferControlMessage.shelfHide.encoded()
        #expect(hideWire.count == 9 && hideWire[8] == 11)
        #expect(try TransferControlMessage.decode(hideWire) == .shelfHide)
        if supported {
            #expect(try second.receive(first.transfer(anchored), now: 106).transfer == anchored)
            #expect(try second.receive(first.transfer(.shelfHide), now: 107).transfer == .shelfHide)
        } else {
            #expect(throws: ControlProtocolError.unsupportedCapability) { try first.transfer(anchored) }
            #expect(throws: ControlProtocolError.unsupportedCapability) { try first.transfer(.shelfHide) }
        }
        for tail in [[6, 0], [7], [8], [9], [10], [10, 2], [11, 0]] as [[UInt8]] {
            #expect(throws: TransferError.invalidManifest) { try TransferControlMessage.decode(Data("DF2XFER1".utf8) + Data(tail)) }
        }
        // Out-of-range anchor coordinates must be rejected.
        var badAnchor = anchoredWire
        var invalid = Double(1.5).bitPattern.littleEndian
        withUnsafeBytes(of: &invalid) { badAnchor.replaceSubrange(9..<17, with: $0) }
        #expect(throws: TransferError.invalidManifest) { try TransferControlMessage.decode(badAnchor) }
    }

    @Test func capabilityBitsReserveLegacyBit28AndNeverCollide() {
        #expect(ControlCapabilities.reservedLegacyBit28RawValue == (1 << 28))
        #expect(ControlCapabilities.sharedShelf.rawValue == (1 << 29))
        #expect(ControlCapabilities.sharedShelfSync.rawValue == (1 << 30))
        #expect(ControlCapabilities.clipboardConcealed.rawValue == (1 << 31))
        let allKnown: [ControlCapabilities] = [
            .heartbeat, .deliveryProbe, .clipboard, .input, .bulk, .transfer,
            .inputReceipts, .mouseProfiles, .workflows, .audio, .workflowRemote,
            .dataStreams, .updates, .updateVersion, .clipboardFiles, .screenLayoutSync,
            .updatePull, .wallpaperPull, .inputAppleFn, .inputEnvironment, .inputMacAux,
            .routeProbe, .remoteView, .networkMembership, .clipboardCollections,
            .inputTrackpad, .largeTransferChunks, .transferLink, .sharedShelf, .sharedShelfSync,
            .clipboardConcealed,
        ]
        var seen = Set<UInt32>()
        for cap in allKnown {
            #expect(cap.rawValue != ControlCapabilities.reservedLegacyBit28RawValue)
            #expect(cap.rawValue.nonzeroBitCount == 1)
            #expect(seen.insert(cap.rawValue).inserted)
        }
    }

    @Test func concealedClipboardOfferRequiresClipboardConcealedCapability() throws {
        let concealed = try LocalClipboardSnapshot(
            source: first,
            bytes: ["public.utf8-plain-text": Data("1password-secret".utf8)],
            retentionMilliseconds: 60_000,
            concealed: true
        )
        for supported in [true, false] {
            let base: ControlCapabilities = [.heartbeat, .clipboard]
            var (sender, receiver) = try pair(
                firstOptions: .init(capabilities: base.union(.clipboardConcealed)),
                secondOptions: .init(capabilities: supported ? base.union(.clipboardConcealed) : base)
            )
            try handshake(&sender, &receiver)
            #expect(sender.negotiated.contains(.clipboardConcealed) == supported)
            #expect(receiver.negotiated.contains(.clipboardConcealed) == supported)
            if supported {
                let wire = try sender.clipboard(.offer(concealed.offer))
                let received = try receiver.receive(wire, now: 105)
                #expect(received.clipboard == .offer(concealed.offer))
            } else {
                #expect(throws: ControlProtocolError.unsupportedCapability) {
                    try sender.clipboard(.offer(concealed.offer))
                }
                #expect(throws: ControlProtocolError.unsupportedCapability) {
                    try receiver.receive(.clipboard(binding, .offer(concealed.offer)), now: 105)
                }
            }
        }
    }

    @Test func helloTrailingTLVExtensionsAreForwardCompatible() throws {
        // Legacy empty extensions must encode to exact 82 bytes.
        let legacyHello = ControlHello(device: first, initiator: true, binding: binding,
                                       capabilities: [.heartbeat, .updates], required: [.heartbeat], receiveMaximum: 4096)
        let legacyFramed = try ControlMessage.hello(legacyHello).framed()
        #expect(legacyFramed.count == 4 + 82)
        #expect(try ControlMessage.decode(Data(legacyFramed.dropFirst(4))) == .hello(legacyHello))

        // Future peer appending unknown trailing TLV extensions still handshakes cleanly.
        let futureExt = [ControlHelloExtension(type: 0x0001, value: Data([1, 2, 3, 4, 5, 6, 7, 8])),
                         ControlHelloExtension(type: 0x5244, value: Data([0x3d, 0x0d])),
                         ControlHelloExtension(type: 0x9999, value: Data("future".utf8))]
        let futureHello = ControlHello(device: first, initiator: true, binding: binding,
                                       capabilities: [.heartbeat, .updates], required: [.heartbeat],
                                       receiveMaximum: 4096, extensions: futureExt)
        let futureFramed = try ControlMessage.hello(futureHello).framed()
        #expect(futureFramed.count > 4 + 82)
        let decoded = try ControlMessage.decode(Data(futureFramed.dropFirst(4)))
        #expect(decoded == .hello(futureHello))

        var (client, server) = try pair(firstOptions: .init(capabilities: [.heartbeat, .updates]),
                                        secondOptions: .init(capabilities: [.heartbeat, .updates]))
        _ = try client.start(now: 10)
        _ = try server.start(now: 10)
        let reply = try server.receiveWire(Data(futureFramed.dropFirst(4)), now: 11).outbound
        #expect(reply.count == 2)
        _ = try client.receiveWire(Data(try reply[0].framed().dropFirst(4)), now: 12)
        _ = try client.receiveWire(Data(try reply[1].framed().dropFirst(4)), now: 13)
        #expect(client.isActive && server.negotiated.contains(.updates))
        #expect(server.windowsRdpPort == 3389 && client.windowsRdpPort == nil)

        // Truncated TLV extension must still be rejected.
        var truncated = Data(futureFramed.dropFirst(4))
        truncated.removeLast()
        #expect(throws: ControlProtocolError.malformed) { try ControlMessage.decode(truncated) }
    }

    @Test func wireReceiveIgnoresUnknownOrUnsupportedBusinessFramesAndPreservesUpdates() throws {
        var (client, server) = try pair(
            firstOptions: .init(capabilities: [.heartbeat, .updates, .updatePull, .transfer, .bulk, .sharedShelf, .sharedShelfSync]),
            secondOptions: .init(capabilities: [.heartbeat, .updates, .updatePull])
        )
        try handshake(&client, &server)

        // 1. Unknown future top-level business control tag (e.g. tag 200) is ignored without closing main link.
        let futureTopLevel = try ControlMessage.unknown(tag: 200, binding: binding, payload: Data("future-feature".utf8)).framed()
        let e1 = try server.receiveWire(Data(futureTopLevel.dropFirst(4)), now: 105)
        #expect(e1.ignoredBusinessTag == 200 && server.isActive && !server.isClosed)

        // 2. Unrecognized sub-protocol payload inside an existing business tag (DF2XFER1 unknown kind 99) is ignored.
        var unknownTransferBody = Data([9]) + Data(try ControlMessage.ping(binding, 1).framed().dropFirst(5).prefix(24))
        unknownTransferBody.append(contentsOf: "DF2XFER1".utf8)
        unknownTransferBody.append(99)
        let e2 = try server.receiveWire(unknownTransferBody, now: 106)
        #expect(e2.ignoredBusinessTag == 9 && server.isActive && !server.isClosed)

        // 3. Unnegotiated known optional business message (e.g. legacy peer accidentally sent shelfShow) is dropped safely.
        let unnegotiatedShelf = try ControlMessage.transfer(binding, .shelfShow(nil)).framed()
        let e3 = try server.receiveWire(Data(unnegotiatedShelf.dropFirst(4)), now: 107)
        #expect(e3.ignoredBusinessTag == 9 && e3.transfer == nil && server.isActive && !server.isClosed)

        // 4. Heartbeat and LAN update push channel remain 100% functional!
        let ping = try #require(client.tick(now: 1200).outbound.first)
        let pong = try #require(server.receiveWire(Data(try ping.framed().dropFirst(4)), now: 1200).outbound.first)
        #expect(try client.receiveWire(Data(try pong.framed().dropFirst(4)), now: 1201).receivedPong)

        let updateReq = try client.update(.offerRequest)
        let updateEffects = try server.receiveWire(Data(try updateReq.framed().dropFirst(4)), now: 1202)
        #expect(updateEffects.update == .offerRequest && server.isActive)

        // 5. Security boundaries remain strict: mismatched binding on an unknown tag still closes the session.
        let wrongBinding = ControlBinding(sessionID: UUID(), generation: 1)
        let spoofed = try ControlMessage.unknown(tag: 200, binding: wrongBinding, payload: Data([1, 2, 3])).framed()
        #expect(throws: ControlProtocolError.bindingMismatch) {
            try server.receiveWire(Data(spoofed.dropFirst(4)), now: 1203)
        }
        #expect(server.isClosed && !server.isActive)
    }

    @Test func messagesSurviveEverySplitAndCoalescing() throws {
        let hello = ControlHello(device: first, initiator: true, binding: binding, capabilities: [.heartbeat, .deliveryProbe], required: [.heartbeat], receiveMaximum: 4096)
        let messages: [ControlMessage] = [.hello(hello), .ready(binding, trusted: true), .ping(binding, 7), .pong(binding, 7), .deliveryProbe(binding, Data([1, 2, 3]))]
        let bytes = try messages.reduce(into: Data()) { $0.append(try $1.framed()) }
        for split in 0...bytes.count {
            var decoder = try ControlMessageDecoder(maximum: 4096)
            let bodies = try decoder.append(Data(bytes.prefix(split)), now: 1) + decoder.append(Data(bytes.dropFirst(split)), now: 2)
            #expect(try bodies.map(ControlMessage.decode) == messages)
            #expect(decoder.bufferedBytes == 0)
            try decoder.endOfStream()
        }
    }
    @Test func maximumMessageReassemblesAcrossSmallSocketReads() throws {
        let bytes = Data(repeating: 0xA9, count: ControlMessage.maximumBodyBytes - 25)
        let message = ControlMessage.deliveryProbe(binding, bytes)
        let framed = try message.framed()
        var decoder = try ControlMessageDecoder(maximum: ControlMessage.maximumBodyBytes)
        var bodies: [Data] = []
        for offset in stride(from: 0, to: framed.count, by: 32768) {
            bodies += try decoder.append(framed.subdata(in: offset..<min(offset + 32768, framed.count)), now: 1)
            #expect(decoder.bufferedBytes <= ControlMessage.maximumBodyBytes + 4)
        }
        #expect(bodies.count == 1)
        #expect(try ControlMessage.decode(#require(bodies.first)) == message)
    }
    @Test(arguments: [Data([0, 0, 0, 0]), Data([1, 0, 64, 0]), Data([255, 255, 255, 255])])
    func invalidLengthPoisonsBeforeRetainingBody(_ header: Data) throws {
        var decoder = try ControlMessageDecoder(maximum: 4096)
        #expect(throws: ControlProtocolError.tooLarge) { try decoder.append(header + Data(repeating: 9, count: 1024), now: 1) }
        #expect(decoder.isClosed && decoder.bufferedBytes == 0)
    }
    @Test func partialProgressDoesNotExtendDeadlineAndEOFIsStrict() throws {
        var decoder = try ControlMessageDecoder(maximum: 4096)
        _ = try decoder.append(Data([2]), now: 100)
        _ = try decoder.append(Data([0]), now: 4999)
        #expect(throws: ControlProtocolError.assemblyTimeout) { try decoder.tick(now: 5100) }
        var truncated = try ControlMessageDecoder(maximum: 4096)
        _ = try truncated.append(Data([2, 0, 0, 0, 1]), now: 100)
        #expect(throws: ControlProtocolError.truncated) { try truncated.endOfStream() }
        var clock = try ControlMessageDecoder(maximum: 4096)
        try clock.tick(now: 100)
        #expect(throws: ControlProtocolError.clockRegression) { try clock.tick(now: 99) }
    }
    @Test func tinyMessageFloodAndMalformedBodiesAreRejected() throws {
        var decoder = try ControlMessageDecoder(maximum: 4096)
        let flood = Data((0..<257).flatMap { _ in [UInt8(1), 0, 0, 0, 99] })
        #expect(throws: ControlProtocolError.messageFlood) { try decoder.append(flood, now: 1) }
        for malformed in [Data(), Data([99]), Data(repeating: 0, count: 82)] {
            #expect(throws: ControlProtocolError.malformed) { try ControlMessage.decode(malformed) }
        }
        let ready = try ControlMessage.ready(binding, trusted: true).framed()
        let sliced = (Data([99]) + Data(ready.dropFirst(4))).dropFirst()
        #expect(try ControlMessage.decode(sliced) == .ready(binding, trusted: true))
        var invalidBoolean = Data(ready.dropFirst(4)); invalidBoolean[25] = 2
        #expect(throws: ControlProtocolError.malformed) { try ControlMessage.decode(invalidBoolean) }
        #expect(throws: ControlProtocolError.malformed) { try ControlMessage.decode(Data(ready.dropFirst(4)) + Data([0])) }
    }
    @Test func bothReadyRequiredAndReceiveLimitIsDirectional() throws {
        var (first, second) = try pair(firstOptions: .init(receiveMaximum: 256), secondOptions: .init(receiveMaximum: 4096))
        #expect(throws: ControlProtocolError.notReady) { try first.deliveryProbe(Data([1])) }
        try handshake(&first, &second)
        let payload = Data(repeating: 7, count: 1000)
        let effects = try second.receive(first.deliveryProbe(payload), now: 105)
        #expect(effects.delivered == payload)
        #expect(throws: ControlProtocolError.tooLarge) { try second.deliveryProbe(payload) }
        #expect(second.isActive) // Local size rejection is retryable, unlike bad wire input.
        first.close()
        #expect(!first.isActive)
    }
    @Test func unsupportedOptionalCapabilityDoesNotGrantBusiness() throws {
        var (first, second) = try pair(secondOptions: .init(capabilities: [.heartbeat]))
        try handshake(&first, &second)
        #expect(first.negotiated == [.heartbeat])
        #expect(throws: ControlProtocolError.unsupportedCapability) { try first.deliveryProbe(Data([1])) }
        #expect(throws: ControlProtocolError.unsupportedCapability) { try first.receive(.deliveryProbe(binding, Data([1])), now: 105) }
        #expect(first.isClosed)
    }
    @Test(arguments: ["identity", "version", "capability", "role", "binding", "limit"])
    func incompatibleHelloNeverActivates(_ fault: String) throws {
        var (first, second) = try pair()
        let valid = try #require(first.start(now: 1).outbound.first)
        _ = try second.start(now: 1)
        guard case let .hello(hello) = valid else { Issue.record("expected hello"); return }
        let altered = ControlHello(device: fault == "identity" ? self.second : hello.device,
                                   initiator: fault != "role", binding: fault == "binding" ? ControlBinding(sessionID: UUID(), generation: 0) : binding,
                                   version: fault == "version" ? 1 : 2,
                                   capabilities: fault == "capability" ? [.deliveryProbe] : hello.capabilities,
                                   required: hello.required, receiveMaximum: fault == "limit" ? 0 : 4096)
        #expect(throws: (any Error).self) { try second.receive(.hello(altered), now: 2) }
        #expect(second.isClosed && !second.isActive)
    }
    @Test(arguments: ["early", "old-session", "old-generation", "not-trusted", "duplicate"])
    func invalidReadyClosesSession(_ fault: String) throws {
        var (first, second) = try pair()
        if fault == "early" {
            _ = try first.start(now: 1)
        } else if fault == "duplicate" {
            try handshake(&first, &second)
        } else {
            let hello = try #require(first.start(now: 100).outbound.first)
            _ = try second.start(now: 100)
            let reply = try second.receive(hello, now: 101).outbound
            _ = try first.receive(reply[0], now: 102)
            #expect(!first.isActive)
        }
        let remote = ControlBinding(sessionID: fault == "old-session" ? UUID() : binding.sessionID,
                                    generation: fault == "old-generation" ? 2 : 1)
        #expect(throws: (any Error).self) { try first.receive(.ready(remote, trusted: fault != "not-trusted"), now: 105) }
        #expect(!first.isActive && first.isClosed)
    }
    @Test func missingReadyAndClockRegressionCloseWithoutTraffic() throws {
        var (first, second) = try pair()
        _ = try first.start(now: 100)
        #expect(throws: ControlProtocolError.handshakeTimeout) { try first.tick(now: 5100) }
        _ = try second.start(now: 100)
        #expect(throws: ControlProtocolError.clockRegression) { try second.tick(now: 99) }
        #expect(first.isClosed && second.isClosed)
    }
    @Test func fastProbingShortensPingCadenceOnlyUntilItExpires() throws {
        var (first, second) = try pair()
        try handshake(&first, &second)
        first.requestFastProbing(interval: 100, until: 104 + 1_000)
        var pings: [UInt64] = []
        for step in 1...40 { // 2 s at 50 ms ticks
            let now = 104 + UInt64(step) * 50
            for ping in try first.tick(now: now).outbound {
                pings.append(now)
                let pong = try #require(second.receive(ping, now: now).outbound.first)
                _ = try first.receive(pong, now: now)
            }
        }
        // 100 ms cadence inside the 1 s window, then back to the 1 s heartbeat.
        #expect(pings.filter { $0 <= 1_104 }.count == 9) // 204, 304 … 1004
        #expect(pings.filter { $0 > 1_104 }.count == 1)
        #expect(first.roundTripSamples == UInt64(pings.count))
    }
    @Test func heartbeatRequiresMatchingPongEvenWhilePeerSendsTraffic() throws {
        var (first, second) = try pair()
        try handshake(&first, &second)
        let ping = try #require(first.tick(now: 1103).outbound.first)
        let pong = try #require(second.receive(ping, now: 1103).outbound.first)
        _ = try first.receive(pong, now: 1104)
        #expect(first.isActive)
        _ = try first.tick(now: 2103)
        _ = try first.receive(.ping(binding, 99), now: 4000)
        #expect(throws: ControlProtocolError.heartbeatTimeout) { try first.tick(now: 5103) }
        #expect(!first.isActive)
    }
    @Test func unsolicitedPongAndDeliveryBeforeReadyAreFatal() throws {
        var (first, second) = try pair()
        _ = try first.start(now: 1)
        #expect(throws: ControlProtocolError.notReady) { try first.receive(.deliveryProbe(binding, Data()), now: 2) }
        var (active, other) = try pair()
        try handshake(&active, &other)
        #expect(throws: ControlProtocolError.unexpectedMessage) { try active.receive(.pong(binding, 99), now: 105) }
        _ = try second.start(now: 1)
    }

    @Test func activeMessagesCannotReuseAnotherBindingAndLatePongCannotRescueTimeout() throws {
        var (first, second) = try pair()
        try handshake(&first, &second)
        let stale = ControlBinding(sessionID: UUID(), generation: 1)
        #expect(throws: ControlProtocolError.bindingMismatch) { try first.receive(.deliveryProbe(stale, Data()), now: 105) }
        var (active, other) = try pair()
        try handshake(&active, &other)
        let ping = try #require(active.tick(now: 1103).outbound.first)
        let pong = try #require(other.receive(ping, now: 1103).outbound.first)
        #expect(throws: ControlProtocolError.heartbeatTimeout) { try active.receive(pong, now: 4103) }
        #expect(!active.isActive)
    }

    @Test func completeControlMessagesAlsoHaveARateLimit() throws {
        var (first, second) = try pair()
        try handshake(&first, &second)
        // Hello + Ready have already consumed two messages in this period.
        for nonce in 1...1022 { _ = try first.receive(.ping(binding, UInt64(nonce)), now: 105) }
        #expect(throws: ControlProtocolError.messageFlood) { try first.receive(.ping(binding, 1023), now: 105) }
        #expect(first.isClosed)
    }
}
