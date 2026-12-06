import CryptoKit
import Foundation
import Testing
@testable import DeskFuseCore

private final class BlobExchangeClock: Sendable {
    private let instant = Mutex<UInt64>(100)
    func now() -> UInt64 { instant.withLock { $0 } }
    func advance() { instant.withLock { $0 += 5_001 } }
}
private struct BlobExchangeFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-exchange-\(UUID())")
    let first = try! DeviceID(spkiSHA256: Array(repeating: 91, count: 32))
    let second = try! DeviceID(spkiSHA256: Array(repeating: 92, count: 32))
    func store(_ name: String) throws -> ClipboardHistoryStore { try ClipboardHistoryStore(directory: directory.appendingPathComponent(name)) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
private func bulkMessages(_ effects: [ClipboardExchangeEffect]) -> [ClipboardBulkMessage] {
    effects.compactMap { if case let .sendBulk(message) = $0 { message } else { nil } }
}
private func bulkOffer(_ sender: ClipboardExchange, store: ClipboardHistoryStore, source: DeviceID, bytes: [String: Data]) async throws -> ClipboardOffer {
    let snapshot = try LocalClipboardSnapshot(source: source, bytes: bytes)
    let id = try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: bytes))
    let effects = try await sender.share(id)
    guard case let .send(.offer(offer)) = effects.first else { throw ClipboardWireError.malformed }
    return offer
}

@Suite("Authorized disk-backed clipboard Bulk objects")
struct ClipboardBulkTests {
    @Test func multipleRepresentationsStayBoundedAndOnlyDurableCommitReleasesSource() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let source = try f.store("source"), target = try f.store("target")
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source)
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true)
        let bytes = ["public.png": Data(repeating: 19, count: 2_097_153), "public.rtf": Data(repeating: 33, count: 40_000), "public.utf8-plain-text": Data("caption".utf8)]
        let offer = try await bulkOffer(sender, store: source, source: f.first, bytes: bytes)
        _ = try await receiver.receive(.offer(offer))
        let item = try #require(await receiver.items().first)
        #expect(item.requiresBulk && !item.locallyAvailable)
        await #expect(throws: ClipboardWireError.requiresBulk) { try await receiver.prepareIncoming(offer.entryID) }
        var outgoing = bulkMessages(try await receiver.prepareIncomingBulk(offer.entryID))
        #expect(try await receiver.prepareIncomingBulk(offer.entryID).isEmpty)
        var chunks = 0, commits = 0, observedIntermediateProgress = false
        while !outgoing.isEmpty {
            var next: [ClipboardBulkMessage] = []
            for message in outgoing {
                if case .committed = message {
                    commits += 1
                    #expect(try await source.statistics().protectedReferences == 1)
                    #expect(try await target.statistics().blobs >= commits)
                }
                let replies = bulkMessages(try await sender.receiveBulk(message))
                for reply in replies {
                    if case let .chunk(_, _, data, _) = reply {
                        chunks += 1; #expect(data.count <= ClipboardBulkMessage.maximumChunkBytes)
                    }
                    next += bulkMessages(try await receiver.receiveBulk(reply))
                    if let progress = await receiver.items().first, !progress.locallyAvailable,
                       progress.receivedBytes > 0, progress.receivedBytes < progress.byteCount {
                        observedIntermediateProgress = true
                    }
                }
            }
            outgoing = next
        }
        #expect(chunks == 132 && commits == 2 && observedIntermediateProgress)
        let finalItem = try #require(await receiver.items().first)
        #expect(finalItem.locallyAvailable && finalItem.receivedBytes == finalItem.byteCount)
        #expect(try await target.prepare(item.historyID).cachedBytes == bytes)
        #expect(try await source.statistics().protectedReferences == 0)
        #expect(try await target.statistics().protectedReferences == 0)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
    @Test func diskBackedObjectAboveProviderCacheLimitCanBeResharedAndDownloaded() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let source = try f.store("source"), target = try f.store("target")
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source)
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true)
        let chunk = Data(repeating: 67, count: 64 * 1024), size = 10 * 1024 * 1024
        var hasher = SHA256()
        for _ in 0..<(size / chunk.count) { hasher.update(data: chunk) }
        let hash = Data(hasher.finalize())
        let representation = try ClipboardRepresentation(type: "public.png", blobID: UUID(), byteCount: size, sha256: hash)
        let original = try ClipboardOffer(entryID: UUID(), source: f.first, representations: [representation], retentionMilliseconds: 600_000)
        let id = try await source.store(PreparedClipboard(offer: original))
        let write = try await source.beginBlobWrite(offerID: original.entryID, type: representation.type)
        for offset in stride(from: 0, to: size, by: chunk.count) { try await source.appendBlobWrite(write, offset: offset, bytes: chunk) }
        try await source.finishBlobWrite(write)
        guard case let .send(.offer(offer)) = try await sender.share(id).first else { throw ClipboardWireError.malformed }
        #expect(offer.entryID != original.entryID && offer.representations.first?.blobID != representation.blobID)
        _ = try await receiver.receive(.offer(offer))
        var pending = bulkMessages(try await receiver.prepareIncomingBulk(offer.entryID))
        while !pending.isEmpty {
            var next: [ClipboardBulkMessage] = []
            for message in pending {
                for reply in bulkMessages(try await sender.receiveBulk(message)) { next += bulkMessages(try await receiver.receiveBulk(reply)) }
            }
            pending = next
        }
        #expect(await receiver.items().first?.locallyAvailable == true)
        let read = try await target.beginBlobRead(offerID: offer.entryID, type: representation.type)
        #expect(read.byteCount == size && read.sha256 == hash)
        var downloadedHash = SHA256(), offset = 0
        while offset < size {
            let bytes = try await target.readBlobChunk(read.token, offset: offset)
            downloadedHash.update(data: bytes); offset += bytes.count
        }
        #expect(Data(downloadedHash.finalize()) == hash)
        try await target.endRead(read.token)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
    @Test func unknownObjectsExpiredOffersAndReplayedRequestsCannotOpenReaders() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let store = try f.store("source"), clock = BlobExchangeClock()
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: store, now: { clock.now() })
        let offer = try await bulkOffer(sender, store: store, source: f.first, bytes: ["public.png": Data([4,5,6])])
        let blob = try #require(offer.representations.first).blobID, request = UUID()
        #expect(bulkMessages(try await sender.receiveBulk(.pull(offerID: UUID(), blobID: blob, requestID: request, offset: 0))) == [.unavailable(requestID: request, status: .unavailable)])
        await #expect(throws: ClipboardWireError.invalidRequest) { try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: UUID(), requestID: UUID(), offset: 0)) }
        _ = try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 0))
        await #expect(throws: ClipboardWireError.invalidRequest) { try await sender.receiveBulk(.committed(requestID: UUID())) }
        #expect(try await store.statistics().protectedReferences == 0)
        await #expect(throws: ClipboardWireError.invalidRequest) { try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: request, offset: 0)) }
        // Use the normal share retention, then advance beyond its full deadline.
        for _ in 0..<121 { clock.advance() }
        let expiredRequest = UUID()
        #expect(bulkMessages(try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: expiredRequest, offset: 0))) == [.unavailable(requestID: expiredRequest, status: .expired)])
        #expect(try await store.statistics().protectedReferences == 0)
        await sender.close(); try await store.close()
    }
    @Test func readerBudgetIsFourAndCancellationIsIdempotentWithoutObjectAccess() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let store = try f.store("source")
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: store)
        let offer = try await bulkOffer(sender, store: store, source: f.first, bytes: ["public.png": Data(repeating: 7, count: 40_000)])
        let blob = try #require(offer.representations.first).blobID
        var requests: [UUID] = []
        for _ in 0..<4 {
            let id = UUID(); requests.append(id)
            _ = try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: id, offset: 0))
        }
        #expect(try await store.statistics().protectedReferences == 4)
        let cancelled = requests.removeLast()
        _ = try await sender.receiveBulk(.cancel(requestID: cancelled))
        _ = try await sender.receiveBulk(.cancel(requestID: cancelled))
        _ = try await sender.receiveBulk(.cancel(requestID: UUID()))
        #expect(try await store.statistics().protectedReferences == 3)
        _ = try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: UUID(), offset: 0))
        #expect(try await store.statistics().protectedReferences == 4)
        await #expect(throws: ClipboardWireError.invalidRequest) { try await sender.receiveBulk(.pull(offerID: offer.entryID, blobID: blob, requestID: UUID(), offset: 0)) }
        #expect(try await store.statistics().protectedReferences == 0)
        await sender.close(); try await store.close()
    }
    @Test func corruptShortExtraAndOutOfOrderChunksCannotCommit() async throws {
        for fault in ["hash", "short", "extra", "offset", "empty"] {
            let f = BlobExchangeFixture(); defer { f.remove() }
            let store = try f.store("target")
            let receiver = ClipboardExchange(local: f.second, peer: f.first, history: store, receiveAllowed: true)
            let offer = try LocalClipboardSnapshot(source: f.first, bytes: ["public.png": Data([1,2,3])]).offer
            _ = try await receiver.receive(.offer(offer))
            guard case let .pull(_, _, request, _) = bulkMessages(try await receiver.prepareIncomingBulk(offer.entryID)).first else { throw ClipboardWireError.malformed }
            let data: Data = switch fault { case "hash": Data([9,9,9]); case "short": Data([1,2]); case "extra": Data([1,2,3,4]); case "empty": Data(); default: Data([1,2,3]) }
            await #expect(throws: (any Error).self) {
                try await receiver.receiveBulk(.chunk(requestID: request, offset: fault == "offset" ? 1 : 0, bytes: data, final: fault != "empty"))
            }
            #expect(await receiver.items().first?.locallyAvailable == false)
            #expect(try await store.statistics().localBytes == 0)
            #expect(try await store.statistics().protectedReferences == 0)
            await receiver.close(); try await store.close()
        }
    }
    @Test func permissionTimeoutSocketCloseAndOwnerCloseDiscardPartialFiles() async throws {
        for fault in ["permission", "timeout", "socket", "owner"] {
            let f = BlobExchangeFixture(); defer { f.remove() }
            let source = try f.store("source"), target = try f.store("target"), clock = BlobExchangeClock()
            let sender = ClipboardExchange(local: f.first, peer: f.second, history: source, now: { clock.now() })
            let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true, now: { clock.now() })
            let offer = try await bulkOffer(sender, store: source, source: f.first, bytes: ["public.png": Data(repeating: 41, count: 100_000)])
            _ = try await receiver.receive(.offer(offer))
            let pull = try #require(bulkMessages(await receiver.prepareIncomingBulk(offer.entryID)).first)
            let chunk = try #require(bulkMessages(await sender.receiveBulk(pull)).first)
            _ = try await receiver.receiveBulk(chunk)
            #expect(try await target.statistics().protectedReferences == 1)
            switch fault {
            case "permission": try await receiver.setReceiveAllowed(false)
            case "timeout": clock.advance(); #expect(try await receiver.tick().count == 2)
            case "socket": #expect(try await receiver.bulkClosed().count == 1)
            default: await receiver.close()
            }
            #expect(try await target.statistics().protectedReferences == 0)
            #expect(try await target.statistics().localBytes == 0)
            if fault != "owner" { #expect(try await receiver.receiveBulk(chunk).isEmpty) }
            _ = try await sender.bulkClosed()
            #expect(try await source.statistics().protectedReferences == 0)
            await sender.close(); await receiver.close(); try await source.close(); try await target.close()
            let all = FileManager.default.enumerator(atPath: f.directory.path)?.allObjects as? [String] ?? []
            #expect(!all.contains { $0.hasSuffix(".stream") })
        }
    }
    @Test func emptyBlobCommitsAndSourceRequiresFinalAcknowledgement() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let source = try f.store("source"), target = try f.store("target"), clock = BlobExchangeClock()
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source, now: { clock.now() })
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true)
        let offer = try await bulkOffer(sender, store: source, source: f.first, bytes: ["public.png": Data()])
        _ = try await receiver.receive(.offer(offer))
        let pull = try #require(bulkMessages(await receiver.prepareIncomingBulk(offer.entryID)).first)
        let chunk = try #require(bulkMessages(await sender.receiveBulk(pull)).first)
        let complete = bulkMessages(try await receiver.receiveBulk(chunk))
        #expect(complete.count == 1)
        #expect(await receiver.items().first?.locallyAvailable == true)
        #expect(try await source.statistics().protectedReferences == 1)
        clock.advance()
        #expect(try await sender.tick().count == 1)
        #expect(try await source.statistics().protectedReferences == 0)
        #expect(try await sender.receiveBulk(complete[0]).isEmpty)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
    @Test func wireRejectsTruncationTrailingBytesAndOversizedOffsets() throws {
        let request = UUID()
        let messages: [ClipboardBulkMessage] = [.pull(offerID: UUID(), blobID: UUID(), requestID: request, offset: 9), .chunk(requestID: request, offset: 9, bytes: Data(repeating: 5, count: 16_384), final: false), .committed(requestID: request), .cancel(requestID: request), .unavailable(requestID: request, status: .expired)]
        for message in messages {
            let encoded = try message.encoded()
            #expect(try ClipboardBulkMessage.decode(encoded) == message)
            let cuts: [Int] = if case .chunk = message { [0,8,24,33] } else { [0,8,24,encoded.count - 1] }
            for length in cuts { #expect(throws: (any Error).self) { try ClipboardBulkMessage.decode(Data(encoded.prefix(length))) } }
            if case .chunk = message {} else { #expect(throws: (any Error).self) { try ClipboardBulkMessage.decode(encoded + Data([0])) } }
        }
        #expect(throws: ClipboardWireError.tooLarge) { try ClipboardBulkMessage.chunk(requestID: request, offset: .max, bytes: Data([1]), final: true).encoded() }
        #expect(throws: ClipboardWireError.tooLarge) { try ClipboardBulkMessage.chunk(requestID: request, offset: 0, bytes: Data(repeating: 1, count: 16_385), final: true).encoded() }
        #expect(throws: ClipboardWireError.malformed) { try ClipboardBulkMessage.unavailable(requestID: request, status: .accepted).encoded() }
    }
    @Test func bulkOfferExpiringMidDownloadFailsCleanlyWithoutProtocolError() async throws {
        let f = BlobExchangeFixture(); defer { f.remove() }
        let source = try f.store("source"), target = try f.store("target"), clock = BlobExchangeClock()
        let sender = ClipboardExchange(local: f.first, peer: f.second, history: source)
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true, now: { clock.now() })
        let bytes = Data(repeating: 42, count: 32 * 1024)
        let offer = try await bulkOffer(sender, store: source, source: f.first, bytes: ["public.png": bytes])
        _ = try await receiver.receive(.offer(offer))
        let pull = try #require(bulkMessages(await receiver.prepareIncomingBulk(offer.entryID)).first)
        let firstChunk = try #require(bulkMessages(await sender.receiveBulk(pull)).first)
        for _ in 0..<125 { clock.advance() } // Advance past 600_000 ms retention deadline.
        let effects = try await receiver.receiveBulk(firstChunk)
        let hasCancel = effects.contains { if case .sendBulk(.cancel) = $0 { true } else { false } }
        let hasExpired = effects.contains { if case let .failed(id, .expired) = $0 { id == offer.entryID } else { false } }
        #expect(hasCancel && hasExpired)
        #expect(try await target.statistics().stagingBytes == 0)
        await sender.close(); await receiver.close(); try await source.close(); try await target.close()
    }
    @Test func unified160MiBCeilingAdmits5KAnd8KOffersViaBulkAndRejectsOversized() async throws {
        #expect(MaterializedClipboard.maximumBytes == 160 * 1024 * 1024)
        let f = BlobExchangeFixture(); defer { f.remove() }
        let target = try f.store("target")
        let receiver = ClipboardExchange(local: f.second, peer: f.first, history: target, receiveAllowed: true)
        let digest = Data(repeating: 0x33, count: 32)

        // 5K high-detail PNG (50,425,259 B) and 8K worst-case (160 MiB) offers must be accepted and routed via Bulk.
        for byteCount in [50_425_259, MaterializedClipboard.maximumBytes] {
            let rep = try ClipboardRepresentation(type: "public.png", blobID: UUID(), byteCount: byteCount, sha256: digest)
            let offer = try ClipboardOffer(entryID: UUID(), source: f.first, representations: [rep], retentionMilliseconds: 600_000)
            let effects = try await receiver.receive(.offer(offer))
            let accepted = effects.contains {
                if case let .send(.receipt(id, .accepted)) = $0 { id == offer.entryID } else { false }
            }
            #expect(accepted)
            let item = try #require(await receiver.items().first { $0.offerID == offer.entryID })
            #expect(item.requiresBulk)
            #expect(item.byteCount == byteCount)
        }

        // Above 160 MiB must be cleanly rejected with .unavailable without invalidating the session.
        let oversizedRep = try ClipboardRepresentation(
            type: "public.png", blobID: UUID(), byteCount: MaterializedClipboard.maximumBytes + 1, sha256: digest
        )
        let oversizedOffer = try ClipboardOffer(
            entryID: UUID(), source: f.first, representations: [oversizedRep], retentionMilliseconds: 600_000
        )
        let rejectEffects = try await receiver.receive(.offer(oversizedOffer))
        let unavailable = rejectEffects.contains {
            if case let .send(.receipt(id, .unavailable)) = $0 { id == oversizedOffer.entryID } else { false }
        }
        #expect(unavailable)

        // Verify a real 50,425,259 B (48.1 MiB) MaterializedClipboard persists and materializes locally.
        let highDetail5K = Data(repeating: 0x5A, count: 50_425_259)
        let snapshot = try MaterializedClipboard(source: f.first, bytes: ["public.png": highDetail5K])
        let storedID = try await target.storeMaterialized(snapshot)
        let reloaded = try await target.materialize(storedID)
        #expect(reloaded.bytes["public.png"]?.count == 50_425_259)

        await receiver.close(); try await target.close()
    }
}
