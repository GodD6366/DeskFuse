import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Bounded clipboard messages and session capability")
struct ClipboardWireTests {
    private let source = try! DeviceID(spkiSHA256: Array(repeating: 51, count: 32))
    private let peer = try! DeviceID(spkiSHA256: Array(repeating: 52, count: 32))
    private let binding = ControlBinding(sessionID: UUID(), generation: 1)
    @Test func everyMessageAndOuterBindingRoundTripAtEverySplit() throws {
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data("原生剪贴板 network".utf8), "public.png": Data([1, 2, 3])])
        let request = UUID()
        let messages: [ClipboardWireMessage] = [.offer(snapshot.offer), .receipt(offerID: snapshot.offer.entryID, status: .accepted),
                                               .pull(offerID: snapshot.offer.entryID, blobID: snapshot.offer.representations[0].blobID, requestID: request, offset: 0),
                                               .chunk(requestID: request, offset: 10, bytes: Data([2, 3]), final: true), .unavailable(requestID: request, status: .permissionDenied)]
        for message in messages {
            #expect(try ClipboardWireMessage.decode(message.encoded()) == message)
            let framed = try ControlMessage.clipboard(binding, message).framed()
            for split in 0...framed.count {
                var decoder = try ControlMessageDecoder(maximum: ControlMessage.maximumBodyBytes)
                let bodies = try decoder.append(Data(framed.prefix(split)), now: 1) + decoder.append(Data(framed.dropFirst(split)), now: 2)
                #expect(try bodies.map(ControlMessage.decode) == [.clipboard(binding, message)])
            }
        }
    }
    @Test func untrustedOfferFieldsAlwaysReenterModelValidation() throws {
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data("immutable text".utf8)])
        let encoded = try ClipboardWireMessage.offer(snapshot.offer).encoded()
        let original = try #require(JSONSerialization.jsonObject(with: encoded.dropFirst(9)) as? [String: Any])
        for field in ["source", "contentHash", "retention", "hash", "size", "fileURL", "duplicates", "inline"] {
            var dto = original
            var representations = try #require(dto["representations"] as? [[String: Any]])
            switch field {
            case "source": dto["source"] = [1]
            case "contentHash": dto["contentHash"] = Data(repeating: 0, count: 32).base64EncodedString()
            case "retention": dto["retentionMilliseconds"] = 600_001
            case "hash": representations[0]["sha256"] = Data([1]).base64EncodedString()
            case "size": representations[0]["byteCount"] = -1
            case "fileURL": representations[0]["type"] = "public.file-url"
            case "duplicates": representations.append(representations[0])
            case "inline": representations[0]["inlineBytes"] = Data("changed".utf8).base64EncodedString()
            default: break
            }
            dto["representations"] = representations
            let changed = Data(encoded.prefix(9)) + (try JSONSerialization.data(withJSONObject: dto))
            #expect(throws: (any Error).self) { try ClipboardWireMessage.decode(changed) }
        }
    }
    @Test func chunkLimitsOffsetsStatusesAndUnknownTagsFailBeforeDelivery() throws {
        let request = UUID()
        #expect(throws: ClipboardWireError.tooLarge) { try ClipboardWireMessage.chunk(requestID: request, offset: 0, bytes: Data(repeating: 0, count: 16_385), final: true).encoded() }
        #expect(throws: ClipboardWireError.tooLarge) { try ClipboardWireMessage.chunk(requestID: request, offset: 1_048_576, bytes: Data([1]), final: true).encoded() }
        #expect(throws: ClipboardWireError.tooLarge) { try ClipboardWireMessage.chunk(requestID: request, offset: 0, bytes: Data(), final: false).encoded() }
        #expect(throws: ClipboardWireError.malformed) { try ClipboardWireMessage.unavailable(requestID: request, status: .accepted).encoded() }
        var chunk = try ClipboardWireMessage.chunk(requestID: request, offset: 0, bytes: Data([1]), final: true).encoded()
        chunk[29] = 2
        #expect(throws: ClipboardWireError.malformed) { try ClipboardWireMessage.decode(chunk) }
        var receipt = try ClipboardWireMessage.receipt(offerID: request, status: .accepted).encoded()
        receipt[8] = 99
        #expect(throws: ClipboardWireError.malformed) { try ClipboardWireMessage.decode(receipt) }
        #expect(throws: ClipboardWireError.malformed) { try ClipboardWireMessage.decode(Data(repeating: 0, count: 65_537)) }
    }
    @Test func capabilityMutualReadyBindingAndReceiveBudgetAreAllRequired() throws {
        let trustFirst = TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date())
        let trustSecond = TrustedPeer(deviceID: source, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date())
        var first = try ControlSession(local: source, authenticatedPeer: peer, trust: trustFirst, initiator: true, options: .init(capabilities: [.heartbeat, .clipboard]), initialBinding: binding)
        var second = try ControlSession(local: peer, authenticatedPeer: source, trust: trustSecond, initiator: false, options: .init(capabilities: [.heartbeat, .clipboard]))
        let message = ClipboardWireMessage.receipt(offerID: UUID(), status: .permissionDenied)
        #expect(throws: ControlProtocolError.notReady) { try first.clipboard(message) }
        let hello = try #require(first.start(now: 1).outbound.first); _ = try second.start(now: 1)
        let reply = try second.receive(hello, now: 2).outbound
        let ready = try #require(first.receive(reply[0], now: 3).outbound.first)
        _ = try first.receive(reply[1], now: 3); _ = try second.receive(ready, now: 4)
        #expect(try second.receive(first.clipboard(message), now: 5).clipboard == message)
        #expect(throws: ControlProtocolError.bindingMismatch) {
            try second.receive(.clipboard(.init(sessionID: UUID(), generation: 1), message), now: 6)
        }
        var noCapability = try ControlSession(local: source, authenticatedPeer: peer, trust: trustFirst, initiator: true, initialBinding: binding)
        _ = try noCapability.start(now: 1)
        let peerHello = ControlHello(device: peer, initiator: false, binding: binding, capabilities: [.heartbeat], required: [.heartbeat], receiveMaximum: 256)
        _ = try noCapability.receive(.hello(peerHello), now: 2); _ = try noCapability.receive(.ready(binding, trusted: true), now: 3)
        #expect(throws: ControlProtocolError.unsupportedCapability) { try noCapability.clipboard(message) }
        #expect(throws: ControlProtocolError.unsupportedCapability) { try noCapability.receive(.clipboard(binding, message), now: 4) }
        var limited = try ControlSession(local: source, authenticatedPeer: peer, trust: trustFirst, initiator: true,
                                         options: .init(capabilities: [.heartbeat, .clipboard], receiveMaximum: 256), initialBinding: binding)
        _ = try limited.start(now: 1)
        let smallHello = ControlHello(device: peer, initiator: false, binding: binding, capabilities: [.heartbeat, .clipboard], required: [.heartbeat], receiveMaximum: 256)
        _ = try limited.receive(.hello(smallHello), now: 2); _ = try limited.receive(.ready(binding, trusted: true), now: 3)
        let oversized = ClipboardWireMessage.chunk(requestID: UUID(), offset: 0, bytes: Data(repeating: 0, count: 300), final: true)
        #expect(throws: ControlProtocolError.tooLarge) { try limited.clipboard(oversized) }
        #expect(throws: ControlProtocolError.tooLarge) { try limited.receive(.clipboard(binding, oversized), now: 4) }
    }

    @Test func concealedOfferRoundTripsAndOmitsFieldWhenFalse() throws {
        let regular = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data("plain".utf8)])
        let regularEncoded = try ClipboardWireMessage.offer(regular.offer).encoded()
        let regularJSON = try #require(JSONSerialization.jsonObject(with: regularEncoded.dropFirst(9)) as? [String: Any])
        #expect(regularJSON["concealed"] == nil)
        guard case let .offer(decodedRegular) = try ClipboardWireMessage.decode(regularEncoded) else {
            Issue.record("expected regular offer")
            return
        }
        #expect(!decodedRegular.concealed)

        let secret = try LocalClipboardSnapshot(
            source: source,
            bytes: ["public.utf8-plain-text": Data("1password-token".utf8)],
            retentionMilliseconds: 60_000,
            concealed: true
        )
        let secretEncoded = try ClipboardWireMessage.offer(secret.offer).encoded()
        let secretJSON = try #require(JSONSerialization.jsonObject(with: secretEncoded.dropFirst(9)) as? [String: Any])
        #expect(secretJSON["concealed"] as? Bool == true)
        guard case let .offer(decodedSecret) = try ClipboardWireMessage.decode(secretEncoded) else {
            Issue.record("expected concealed offer")
            return
        }
        #expect(decodedSecret == secret.offer)
        #expect(decodedSecret.concealed)
    }
}
