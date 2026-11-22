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
                                                .revoked(leaseID: lease, reason: .permissionRevoked), .denied(requestID: request, reason: .busy)]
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

}
