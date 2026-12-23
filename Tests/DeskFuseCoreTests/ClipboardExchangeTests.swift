import Foundation
import Testing
@testable import DeskFuseCore

private final class ExchangeClock: Sendable {
    private let value = Mutex<UInt64>(100)
    func now() -> UInt64 { value.withLock { $0 } }
    func set(_ instant: UInt64) { value.withLock { $0 = instant } }
}
private struct ExchangeFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-exchange-\(UUID())")
    let first = try! DeviceID(spkiSHA256: Array(repeating: 71, count: 32))
    let second = try! DeviceID(spkiSHA256: Array(repeating: 72, count: 32))
    func store(_ name: String) throws -> ClipboardHistoryStore { try ClipboardHistoryStore(directory: directory.appendingPathComponent(name)) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
private func messages(_ effects: [ClipboardExchangeEffect]) -> [ClipboardWireMessage] {
    effects.compactMap { if case let .send(message) = $0 { message } else { nil } }
}
private func announced(_ effects: [ClipboardExchangeEffect]) throws -> ClipboardOffer {
    guard case let .offer(offer) = try #require(messages(effects).first) else { throw ClipboardWireError.malformed }
    return offer
}
private func insert(_ bytes: [String: Data], source: DeviceID, in store: ClipboardHistoryStore) async throws -> UUID {
    let snapshot = try LocalClipboardSnapshot(source: source, bytes: bytes)
    return try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
}

@Suite("Authorized per-peer clipboard exchange")
struct ClipboardExchangeTests {
    @Test func rollingOffersAllowMoreThan1024DownloadsWithoutReconnecting() async throws {
        let fixture = ExchangeFixture(); defer { fixture.remove() }
        let source = try fixture.store("source"), target = try fixture.store("target")
        let sender = ClipboardExchange(local: fixture.first, peer: fixture.second, history: source)
        let receiver = ClipboardExchange(local: fixture.second, peer: fixture.first, history: target, receiveAllowed: true)
        let transfers = ClipboardExchange.maximumRequestIDs + 2
        for index in 0..<transfers {
            let data = Data("payload \(index)".utf8)
            let id = try await insert(["public.png": data], source: fixture.first, in: source)
            let announcement = messages(try await sender.share(id))
            for message in announcement { _ = try await receiver.receive(message) }
            guard case let .offer(offer) = try #require(announcement.last) else { throw ClipboardWireError.malformed }
            let pull = try #require(messages(await receiver.prepareIncoming(offer.entryID)).first)
            let chunk = try #require(messages(await sender.receive(pull)).first)
            let effects = try await receiver.receive(chunk)
            #expect(effects.contains { if case let .received(_, offerID, true) = $0 { offerID == offer.entryID } else { false } })
        }
        #expect(await receiver.items().count == ClipboardExchange.maximumOffers)
        #expect(try await target.statistics().entries == transfers)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }

    @Test func outgoingOfferOmitsFormatsThatTheProtocolCannotSynchronize() async throws {
        let fixture = ExchangeFixture(); defer { fixture.remove() }
        let store = try fixture.store("source")
        let sender = ClipboardExchange(local: fixture.first, peer: fixture.second, history: store)
        let id = try await insert(["public.utf8-plain-text": Data("text".utf8), "public.unknown": Data([1])], source: fixture.first, in: store)
        let offer = try announced(await sender.share(id))
        #expect(offer.representations.map(\.type) == ["public.utf8-plain-text"])
        #expect(try await store.statistics().entries == 1)
        #expect(try await store.prepare(id).cachedBytes["public.unknown"] == Data([1]))
        await sender.close(); try await store.close()
    }

    @Test func defaultDenyAndSourceValidationDoNotWriteHistory() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("receiver")
        let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store)
        let offer = try LocalClipboardSnapshot(source: f.first, bytes: ["public.utf8-plain-text": Data("private text".utf8)]).offer
        #expect(messages(try await exchange.receive(.offer(offer))) == [.receipt(offerID: offer.entryID, status: .permissionDenied)])
        #expect(try await store.statistics().entries == 0)
        let spoof = try LocalClipboardSnapshot(source: f.second, bytes: ["public.utf8-plain-text": Data("spoof".utf8)]).offer
        await #expect(throws: ClipboardWireError.sourceMismatch) { try await exchange.receive(.offer(spoof)) }
        await #expect(throws: ClipboardWireError.notAllowed) { try await exchange.prepareIncoming(offer.entryID) }
        await exchange.close(); try await store.close()
    }
    @Test func inlineOfferIsLocalAndResharingBindsNewImmutableSource() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("receiver")
        let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true)
        let bytes = ["public.utf8-plain-text": Data("shared inline text".utf8)]
        let original = try LocalClipboardSnapshot(source: f.first, bytes: bytes).offer
        _ = try await exchange.receive(.offer(original))
        let item = try #require(await exchange.items().first)
        #expect(item.locallyAvailable)
        #expect(try await store.prepare(item.historyID).cachedBytes == bytes)
        let reshared = try announced(await exchange.share(item.historyID))
        #expect(reshared.source == f.second && reshared.entryID != original.entryID)
        #expect(reshared.contentHash == original.contentHash)
        #expect(try await store.prepare(item.historyID).cachedBytes == bytes)
        await exchange.close(); try await store.close()
    }
    @Test func explicitPullVerifiesAllChunksBeforePublishingAndReadsOnlyAnnouncedBlobs() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let source = try f.store("source"), target = try f.store("target")
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source)
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true)
        let bytes = ["public.png": Data((0..<70_000).map { UInt8($0 % 251) }), "public.utf8-plain-text": Data("caption".utf8)]
        let id = try await insert(bytes, source: f.first, in: source)
        let offer = try announced(await sender.share(id))
        _ = try await receiver.receive(.offer(offer))
        let item = try #require(await receiver.items().first)
        #expect(!item.locallyAvailable)
        let unknownRequest = UUID()
        #expect(messages(try await sender.receive(.pull(offerID: UUID(), blobID: UUID(), requestID: unknownRequest, offset: 0))) == [.unavailable(requestID: unknownRequest, status: .unavailable)])
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await sender.receive(.pull(offerID: offer.entryID, blobID: UUID(), requestID: UUID(), offset: 0))
        }
        var pulls = messages(try await receiver.prepareIncoming(offer.entryID))
        #expect(try await receiver.prepareIncoming(offer.entryID).isEmpty)
        var chunks = 0
        while let pull = pulls.first {
            let chunk = try #require(messages(await sender.receive(pull)).first)
            chunks += 1
            if chunks < 5 { #expect(await receiver.items().first?.locallyAvailable == false) }
            pulls = messages(try await receiver.receive(chunk))
        }
        #expect(chunks == 5)
        #expect(await receiver.items().first?.locallyAvailable == true)
        #expect(try await target.prepare(item.historyID).cachedBytes == bytes)
        #expect(try await source.statistics().protectedReferences == 0)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
    @Test func invalidChunksCannotPublishAndWithdrawalDiscardsLateReply() async throws {
        for fault in ["hash", "offset", "short", "extra", "withdraw", "timeout"] {
            let f = ExchangeFixture(); defer { f.remove() }
            let store = try f.store("receiver"), clock = ExchangeClock()
            let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true, now: { clock.now() })
            let snapshot = try LocalClipboardSnapshot(source: f.first, bytes: ["public.png": Data([1, 2, 3])])
            _ = try await exchange.receive(.offer(snapshot.offer))
            guard case let .pull(_, _, request, _) = try #require(messages(await exchange.prepareIncoming(snapshot.offer.entryID)).first) else { throw ClipboardWireError.malformed }
            switch fault {
            case "withdraw":
                try await exchange.setReceiveAllowed(false)
                #expect(try await exchange.receive(.chunk(requestID: request, offset: 0, bytes: Data([1, 2, 3]), final: true)).isEmpty)
            case "timeout":
                clock.set(5_101)
                #expect(try await exchange.tick().count == 1)
                #expect(try await exchange.receive(.chunk(requestID: request, offset: 0, bytes: Data([1, 2, 3]), final: true)).isEmpty)
            default:
                let offset: UInt32 = fault == "offset" ? 1 : 0
                let bytes = fault == "hash" ? Data([9, 9, 9]) : fault == "extra" ? Data([1, 2, 3, 4]) : Data([1, 2])
                await #expect(throws: (any Error).self) { try await exchange.receive(.chunk(requestID: request, offset: offset, bytes: bytes, final: true)) }
            }
            #expect(await exchange.items().first?.locallyAvailable == false)
            #expect(try await store.statistics().localBytes == 0)
            await exchange.close(); try await store.close()
        }
    }
    @Test func retentionCannotBeExtendedByReplayAndMainBoundaryIsExplicit() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("receiver"), clock = ExchangeClock()
        let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true, now: { clock.now() })
        let snapshot = try LocalClipboardSnapshot(source: f.first, bytes: ["public.png": Data([1])], retentionMilliseconds: 100)
        _ = try await exchange.receive(.offer(snapshot.offer))
        clock.set(190); _ = try await exchange.receive(.offer(snapshot.offer))
        clock.set(201)
        await #expect(throws: ClipboardWireError.expired) { try await exchange.prepareIncoming(snapshot.offer.entryID) }
        clock.set(0) // Clock rollback cannot resurrect an expired offer.
        await #expect(throws: ClipboardWireError.expired) { try await exchange.prepareIncoming(snapshot.offer.entryID) }
        let sameID = try ClipboardOffer(entryID: snapshot.offer.entryID, source: f.first, representations: snapshot.offer.representations, retentionMilliseconds: 200)
        await #expect(throws: ClipboardWireError.immutableConflict) { try await exchange.receive(.offer(sameID)) }
        for size in [1_048_576, 1_048_577] {
            let large = try LocalClipboardSnapshot(source: f.first, bytes: ["public.png": Data(repeating: 7, count: size)])
            _ = try await exchange.receive(.offer(large.offer))
            if size > 1_048_576 {
                await #expect(throws: ClipboardWireError.requiresBulk) { try await exchange.prepareIncoming(large.offer.entryID) }
            } else { #expect(messages(try await exchange.prepareIncoming(large.offer.entryID)).count == 1); try await exchange.setReceiveAllowed(false); try await exchange.setReceiveAllowed(true) }
        }
        #expect(await exchange.items().first?.requiresBulk == true)
        await exchange.close()
        await #expect(throws: ClipboardWireError.notAllowed) { try await exchange.receive(.offer(snapshot.offer)) }
        try await store.close()
    }
    @Test func sourcePullSlotsOffsetsReplayAndExpiryAreBounded() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("source"), clock = ExchangeClock()
        let exchange = ClipboardExchange(local: f.first, peer: f.second, history: store, now: { clock.now() })
        let id = try await insert(["public.png": Data(repeating: 8, count: 40_000)], source: f.first, in: store)
        let offer = try announced(await exchange.share(id))
        let blob = try #require(offer.representations.first?.blobID)
        let requests = (0..<ClipboardExchange.maximumServing).map { _ in UUID() }
        for request in requests {
            #expect(messages(try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 0))).count == 1)
        }
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: UUID(), offset: 0))
        }
        let request = try #require(requests.first)
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 0))
        }
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 16_385))
        }
        _ = try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 16_384))
        _ = try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 32_768))
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 0))
        }
        #expect(try await store.statistics().protectedReferences == 0)
        clock.set(10_101); _ = try await exchange.tick()
        _ = try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: UUID(), offset: 0))
        clock.set(600_101)
        let expiredRequest = UUID()
        #expect(messages(try await exchange.receive(.pull(offerID: offer.entryID, blobID: blob, requestID: expiredRequest, offset: 0))) == [.unavailable(requestID: expiredRequest, status: .expired)])
        await exchange.close(); try await store.close()
    }
    @Test func previouslyVerifiedLocalContentMergesWithoutNetworkPull() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("receiver")
        let bytes = ["public.png": Data(repeating: 42, count: 70_000)]
        let id = try await insert(bytes, source: f.second, in: store)
        let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true)
        let remote = try LocalClipboardSnapshot(source: f.first, bytes: bytes)
        _ = try await exchange.receive(.offer(remote.offer))
        #expect(await exchange.items().first?.locallyAvailable == true)
        #expect(await exchange.items().first?.historyID == id)
        #expect(messages(try await exchange.prepareIncoming(remote.offer.entryID)).isEmpty)
        #expect(try await store.statistics().entries == 1)
        await exchange.close(); try await store.close()
    }
    @Test func incomingCapacityIsBoundedAndOverflowDoesNotWriteHistory() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let store = try f.store("receiver")
        let exchange = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true)
        for index in 0...ClipboardExchange.maximumOffers {
            let offer = try LocalClipboardSnapshot(source: f.first, bytes: ["public.utf8-plain-text": Data("item \(index)".utf8)]).offer
            let effects = try await exchange.receive(.offer(offer))
            #expect(messages(effects).first == .receipt(offerID: offer.entryID, status: index == ClipboardExchange.maximumOffers ? .unavailable : .accepted))
        }
        #expect(await exchange.items().count == ClipboardExchange.maximumOffers)
        #expect(try await store.statistics().entries == ClipboardExchange.maximumOffers)
        await exchange.close(); try await store.close()
    }

    @Test func concealedClipboardSyncsWithoutPersistingHistory() async throws {
        let f = ExchangeFixture(); defer { f.remove() }
        let clock = ExchangeClock()
        let source = try f.store("source"), target = try f.store("target")
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source, now: clock.now)
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true, now: clock.now)

        // 1. Inline concealed password (<= 16 KiB) delivers immediately without history persistence.
        let secretBytes = Data("1p-secret-passphrase".utf8)
        let inlineSnapshot = try MaterializedClipboard(
            source: f.first,
            bytes: ["public.utf8-plain-text": secretBytes],
            concealed: true
        )
        let inlineOffer = try announced(await sender.shareConcealed(inlineSnapshot))
        #expect(inlineOffer.concealed)
        let inlineEffects = try await receiver.receive(.offer(inlineOffer))
        #expect(messages(inlineEffects) == [.receipt(offerID: inlineOffer.entryID, status: .accepted)])
        var receivedInline: MaterializedClipboard?
        for effect in inlineEffects {
            if case let .receivedConcealed(offerID, clipboard) = effect, offerID == inlineOffer.entryID {
                receivedInline = clipboard
            }
        }
        #expect(receivedInline?.offer.concealed == true)
        #expect(receivedInline?.bytes["public.utf8-plain-text"] == secretBytes)
        #expect(await receiver.items().isEmpty)
        #expect(try await source.statistics().entries == 0)
        #expect(try await target.statistics().entries == 0)

        // 2. Larger concealed payload (> 16 KiB, <= 1 MiB) transfers over main pull/chunk without history or bulk.
        let largeSecret = Data(String(repeating: "K", count: 24 * 1024).utf8)
        let largeSnapshot = try MaterializedClipboard(
            source: f.first,
            bytes: ["public.utf8-plain-text": largeSecret],
            concealed: true
        )
        let largeOffer = try announced(await sender.shareConcealed(largeSnapshot))
        let pendingEffects = try await receiver.receive(.offer(largeOffer))
        #expect(pendingEffects.contains {
            if case let .receivedConcealedPending(offerID, byteCount) = $0 {
                return offerID == largeOffer.entryID && byteCount == largeSecret.count
            }
            return false
        })
        await #expect(throws: ClipboardWireError.invalidRequest) {
            try await receiver.prepareIncomingBulk(largeOffer.entryID)
        }
        var nextMessages = messages(try await receiver.prepareIncoming(largeOffer.entryID))
        var receivedLarge: MaterializedClipboard?
        while let pull = nextMessages.first {
            let chunkEffects = try await sender.receive(pull)
            let chunk = try #require(messages(chunkEffects).first)
            let recvEffects = try await receiver.receive(chunk)
            for effect in recvEffects {
                if case let .receivedConcealed(offerID, clipboard) = effect, offerID == largeOffer.entryID {
                    receivedLarge = clipboard
                }
            }
            nextMessages = messages(recvEffects)
        }
        #expect(receivedLarge?.offer.concealed == true)
        #expect(receivedLarge?.bytes["public.utf8-plain-text"] == largeSecret)
        #expect(await receiver.items().isEmpty)
        #expect(try await source.statistics().entries == 0)
        #expect(try await target.statistics().entries == 0)

        // 3. Expired concealed offer drops memory bytes and rejects late pull.
        clock.set(100 + largeOffer.retentionMilliseconds + 1)
        let expiredRequest = UUID()
        let expiredEffects = try await sender.receive(.pull(
            offerID: largeOffer.entryID,
            blobID: largeOffer.representations[0].blobID,
            requestID: expiredRequest,
            offset: 0
        ))
        #expect(messages(expiredEffects) == [.unavailable(requestID: expiredRequest, status: .expired)])
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
}
