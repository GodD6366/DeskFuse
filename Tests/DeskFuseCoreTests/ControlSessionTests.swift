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
        var (first, second) = try pair(firstOptions: .init(capabilities: standard.union(.sharedShelf)),
                                       secondOptions: .init(capabilities: supported ? standard.union(.sharedShelf) : standard))
        try handshake(&first, &second)
        let item = UUID(), manifest = try TransferManifest(entries: [TransferEntry(path: "folder", kind: .directory)])
        let messages: [TransferControlMessage] = [.shelfShow, .shelfOffer(item, manifest), .shelfConsumed(item), .shelfWithdraw(item), .shelfParticipation(true)]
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
        for tail in [[6, 0], [7], [8], [9], [10], [10, 2]] as [[UInt8]] {
            #expect(throws: TransferError.invalidManifest) { try TransferControlMessage.decode(Data("DF2XFER1".utf8) + Data(tail)) }
        }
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
