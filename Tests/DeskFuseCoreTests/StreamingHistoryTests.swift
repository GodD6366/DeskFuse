import CryptoKit
import Foundation
import Testing
@testable import DeskFuseCore

private struct StreamingFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-streaming-history-\(UUID())")
    let source = try! DeviceID(spkiSHA256: Array(repeating: 101, count: 32))
    // Tests on the real clock must not race the Offer deadline: retireExpiredOffers withdraws an
    // Offer once it passes, so a short default fails whenever a slow machine takes longer than it.
    func offer(bytes: Data, type: String = "public.png", retention: UInt64 = 600_000) throws -> ClipboardOffer {
        try ClipboardOffer(entryID: UUID(), source: source, representations: [.init(type: type, blobID: UUID(), byteCount: bytes.count, sha256: Data(SHA256.hash(data: bytes)))], retentionMilliseconds: retention)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func partialFiles() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("blobs").path).filter { $0.hasSuffix(".stream") } }
}

@Suite("Bounded disk-backed Blob receive")
struct StreamingHistoryTests {
    @Test func largerThanPreparedCacheStreamsToVerifiedExternalBlobWithoutFullDataBuffer() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory)
        let chunk = Data((0..<65_536).map { UInt8($0 % 251) }), count = 160 // 10MiB, bigger than prepared cache.
        var hash = SHA256()
        for _ in 0..<count { hash.update(data: chunk) }
        let digest = Data(hash.finalize())
        let offer = try ClipboardOffer(entryID: UUID(), source: f.source, representations: [.init(type: "public.png", blobID: UUID(), byteCount: chunk.count * count, sha256: digest)], retentionMilliseconds: 600_000)
        let historyID = try await store.store(PreparedClipboard(offer: offer))
        let token = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        for index in 0..<count { try await store.appendBlobWrite(token, offset: index * chunk.count, bytes: chunk) }
        #expect(try await store.search().first?.availability == .referenceOnly)
        #expect(try await store.statistics().localBytes == 0)
        try await store.finishBlobWrite(token)
        #expect(try await store.search().first?.availability == .local)
        #expect(try await store.statistics().localBytes == chunk.count * count)
        #expect(try await store.statistics().protectedReferences == 0)
        #expect(try f.partialFiles().isEmpty)
        await #expect(throws: ClipboardError.cacheLimit) { try await store.prepare(historyID) }
        // Verify with a bounded reader, not by materializing the 10MiB file.
        let path = f.directory.appendingPathComponent("blobs").appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
        let reader = try FileHandle(forReadingFrom: path)
        var actual = SHA256(), readCount = 0
        while let block = try reader.read(upToCount: 65_536), !block.isEmpty { actual.update(data: block); readCount += block.count }
        try reader.close()
        #expect(Data(actual.finalize()) == digest && readCount == chunk.count * count)
        try await store.close()
        let reopened = try ClipboardHistoryStore(directory: f.directory)
        #expect(try await reopened.search().first?.availability == .local)
        try await reopened.close()
    }
    @Test func hashLengthOffsetAndChunkFailuresNeverPublishPartialContent() async throws {
        for fault in ["hash", "short", "offset", "oversize", "overflow"] {
            let f = StreamingFixture(); defer { f.remove() }
            let store = try ClipboardHistoryStore(directory: f.directory)
            let bytes = Data(repeating: 42, count: 70_000), offer = try f.offer(bytes: bytes)
            _ = try await store.store(PreparedClipboard(offer: offer))
            let token = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
            switch fault {
            case "hash":
                try await store.appendBlobWrite(token, offset: 0, bytes: Data(repeating: 1, count: 65_536))
                try await store.appendBlobWrite(token, offset: 65_536, bytes: Data(repeating: 1, count: 4_464))
                await #expect(throws: HistoryError.integrityFailure) { try await store.finishBlobWrite(token) }
            case "short":
                try await store.appendBlobWrite(token, offset: 0, bytes: Data(bytes.prefix(100)))
                await #expect(throws: HistoryError.integrityFailure) { try await store.finishBlobWrite(token) }
            case "offset": await #expect(throws: HistoryError.invalidOffset) { try await store.appendBlobWrite(token, offset: 1, bytes: Data([1])) }
            case "oversize": await #expect(throws: HistoryError.invalidData) { try await store.appendBlobWrite(token, offset: 0, bytes: bytes) }
            default:
                try await store.appendBlobWrite(token, offset: 0, bytes: Data(bytes.prefix(65_536)))
                await #expect(throws: HistoryError.invalidData) { try await store.appendBlobWrite(token, offset: 65_536, bytes: Data(repeating: 1, count: 4_465)) }
            }
            let stats = try await store.statistics()
            #expect(stats.localBytes == 0 && stats.protectedReferences == 0)
            #expect(try f.partialFiles().isEmpty)
            await #expect(throws: HistoryError.cancelled) { try await store.finishBlobWrite(token) }
            try await store.close()
        }
    }
    @Test func writerProtectionAndRuntimeGCDoNotDeleteAnotherPartialFile() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let clock = Mutex<UInt64>(100)
        let store = try ClipboardHistoryStore(directory: f.directory, limits: .init(entries: 1, bytes: 1_000), clock: { .init(wallMilliseconds: 1_000, uptimeMilliseconds: clock.withLock { $0 }) })
        let bytes = Data(repeating: 7, count: 400), offer = try f.offer(bytes: bytes, retention: 100)
        let id = try await store.store(PreparedClipboard(offer: offer))
        let token = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        try await store.appendBlobWrite(token, offset: 0, bytes: Data(bytes.prefix(200)))
        let other = try f.offer(bytes: Data([9]))
        await #expect(throws: HistoryError.protectedCapacity) { try await store.store(PreparedClipboard(offer: other)) }
        #expect(try f.partialFiles().count == 1)
        clock.withLock { $0 = 201 }
        await #expect(throws: HistoryError.protectedEntry) { try await store.remove(id) }
        try await store.appendBlobWrite(token, offset: 200, bytes: Data(bytes.suffix(200)))
        try await store.finishBlobWrite(token)
        #expect(try await store.prepare(id).cachedBytes["public.png"] == bytes)
        try await store.close()
    }
    @Test func quotaRollbackPreservesExistingBlobAndWithdrawCancelsWriters() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory, limits: .init(entries: 20, bytes: 100))
        let existing = try LocalClipboardSnapshot(source: f.source, bytes: ["public.png": Data(repeating: 1, count: 90)])
        let existingID = try await store.store(PreparedClipboard(offer: existing.offer, downloaded: existing.bytes))
        let offer = try f.offer(bytes: Data(repeating: 2, count: 90))
        _ = try await store.store(PreparedClipboard(offer: offer))
        let token = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        try await store.appendBlobWrite(token, offset: 0, bytes: Data(repeating: 2, count: 90))
        await #expect(throws: HistoryError.protectedCapacity) { try await store.finishBlobWrite(token) }
        #expect(try await store.prepare(existingID).cachedBytes == existing.bytes)
        let stats = try await store.statistics()
        #expect(stats.localBytes == 90 && stats.protectedReferences == 0)
        let later = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        try await store.withdraw(offer.entryID)
        await #expect(throws: HistoryError.cancelled) { try await store.appendBlobWrite(later, offset: 0, bytes: Data([1])) }
        #expect(try f.partialFiles().isEmpty)
        try await store.close()
    }
    @Test func concurrencyReservationCloseRecoveryAndSmallTextIndexAreBounded() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory, limits: .init(entries: 20, bytes: 1_000))
        var offers: [ClipboardOffer] = []
        for _ in 0...ClipboardHistoryStore.maximumStreamWriters {
            let offer = try f.offer(bytes: Data(repeating: 2, count: 200)); offers.append(offer)
            _ = try await store.store(PreparedClipboard(offer: offer))
        }
        for offer in offers.prefix(ClipboardHistoryStore.maximumStreamWriters) { _ = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png") }
        let last = try #require(offers.last)
        await #expect(throws: HistoryError.writerLimit) { try await store.beginBlobWrite(offerID: last.entryID, type: "public.png") }
        try await store.close()
        #expect(try f.partialFiles().isEmpty)
        let reopened = try ClipboardHistoryStore(directory: f.directory)
        #expect(try await reopened.statistics().protectedReferences == 0)
        let text = Data("流式文本 indexed-stream-token".utf8), offer = try f.offer(bytes: text, type: "public.utf8-plain-text")
        let id = try await reopened.store(PreparedClipboard(offer: offer))
        let token = try await reopened.beginBlobWrite(offerID: offer.entryID, type: "public.utf8-plain-text")
        try await reopened.appendBlobWrite(token, offset: 0, bytes: text); try await reopened.finishBlobWrite(token)
        #expect(try await reopened.search("indexed-stream-token").map(\.id) == [id])
        #expect(try await reopened.prepare(id).cachedBytes["public.utf8-plain-text"] == text)
        try await reopened.close()
    }
    @Test func stalledWriterTimesOutAndRestartSweepsUnownedPartialFiles() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let clock = Mutex<UInt64>(100)
        let store = try ClipboardHistoryStore(directory: f.directory, clock: { .init(wallMilliseconds: 1_000, uptimeMilliseconds: clock.withLock { $0 }) })
        let offer = try f.offer(bytes: Data(repeating: 1, count: 100))
        _ = try await store.store(PreparedClipboard(offer: offer))
        let token = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        try await store.appendBlobWrite(token, offset: 0, bytes: Data([1]))
        clock.withLock { $0 = 10_101 }
        try await store.expireBlobWrites()
        await #expect(throws: HistoryError.cancelled) { try await store.finishBlobWrite(token) }
        #expect(try await store.statistics().protectedReferences == 0)
        try await store.close()
        let orphan = f.directory.appendingPathComponent("blobs/.crashed.stream")
        try Data(repeating: 4, count: 70_000).write(to: orphan)
        let reopened = try ClipboardHistoryStore(directory: f.directory)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try await reopened.search().first?.availability == .referenceOnly)
        try await reopened.close()
    }

    @Test func boundedReadHandlesVerifyFirstStreamSequentiallyAndReleaseProtection() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory)
        for size in [0, 10, 65_536, 100_000] {
            let bytes = Data((0..<size).map { UInt8($0 % 251) }), offer = try f.offer(bytes: bytes)
            _ = try await store.store(PreparedClipboard(offer: offer, downloaded: ["public.png": bytes]))
            let read = try await store.beginBlobRead(offerID: offer.entryID, type: "public.png")
            #expect(read.byteCount == bytes.count && read.sha256 == Data(SHA256.hash(data: bytes)))
            var offset = 0, actual = SHA256()
            while offset < bytes.count {
                let chunk = try await store.readBlobChunk(read.token, offset: offset, maximum: 7_000)
                #expect(chunk.count <= 7_000)
                actual.update(data: chunk); offset += chunk.count
            }
            #expect(try await store.readBlobChunk(read.token, offset: offset).isEmpty)
            #expect(Data(actual.finalize()) == read.sha256)
            try await store.endRead(read.token)
            #expect(try await store.statistics().protectedReferences == 0)
        }
        try await store.close()
    }
    @Test func largeStreamCanBeReadWithoutPreparedCacheOrExpiredNewAdmission() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let clock = Mutex<UInt64>(100)
        let store = try ClipboardHistoryStore(directory: f.directory, clock: { .init(wallMilliseconds: 1_000, uptimeMilliseconds: clock.withLock { $0 }) })
        let chunk = Data(repeating: 19, count: 65_536), count = 160
        var expected = SHA256(); for _ in 0..<count { expected.update(data: chunk) }
        let offer = try ClipboardOffer(entryID: UUID(), source: f.source, representations: [.init(type: "public.png", blobID: UUID(), byteCount: chunk.count * count, sha256: Data(expected.finalize()))], retentionMilliseconds: 100)
        _ = try await store.store(PreparedClipboard(offer: offer))
        let writer = try await store.beginBlobWrite(offerID: offer.entryID, type: "public.png")
        for index in 0..<count { try await store.appendBlobWrite(writer, offset: index * chunk.count, bytes: chunk) }
        try await store.finishBlobWrite(writer)
        let read = try await store.beginBlobRead(offerID: offer.entryID, type: "public.png")
        clock.withLock { $0 = 201 }
        await #expect(throws: HistoryError.expired) { try await store.beginBlobRead(offerID: offer.entryID, type: "public.png") }
        var actual = SHA256()
        for index in 0..<count { actual.update(data: try await store.readBlobChunk(read.token, offset: index * chunk.count)) }
        #expect(Data(actual.finalize()) == read.sha256)
        try await store.endRead(read.token)
        try await store.close()
    }
    @Test func corruptionSymlinkAndInPlaceMutationNeverContinueServingAsVerified() async throws {
        for fault in ["before", "during", "symlink"] {
            let f = StreamingFixture(); defer { f.remove() }
            let store = try ClipboardHistoryStore(directory: f.directory)
            let bytes = Data(repeating: 7, count: 100_000), offer = try f.offer(bytes: bytes)
            _ = try await store.store(PreparedClipboard(offer: offer, downloaded: ["public.png": bytes]))
            let path = f.directory.appendingPathComponent("blobs").appendingPathComponent(offer.representations[0].sha256.map { String(format: "%02x", $0) }.joined())
            if fault == "during" {
                let read = try await store.beginBlobRead(offerID: offer.entryID, type: "public.png")
                let writer = try FileHandle(forWritingTo: path)
                try writer.write(contentsOf: Data([8])); try writer.synchronize(); try writer.close()
                await #expect(throws: HistoryError.integrityFailure) { try await store.readBlobChunk(read.token, offset: 0) }
            } else if fault == "before" {
                try Data(repeating: 8, count: bytes.count).write(to: path)
                await #expect(throws: HistoryError.integrityFailure) { try await store.beginBlobRead(offerID: offer.entryID, type: "public.png") }
            } else {
                let other = f.directory.appendingPathComponent("untrusted-file")
                try bytes.write(to: other); try FileManager.default.removeItem(at: path)
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: other)
                await #expect(throws: HistoryError.missingBlob) { try await store.beginBlobRead(offerID: offer.entryID, type: "public.png") }
            }
            #expect(try await store.statistics().protectedReferences == 0)
            try await store.close()
        }
    }
    @Test func readTokenCapsBadOffsetsWithdrawCloseAndIdleTimeoutDoNotLeakHandles() async throws {
        let f = StreamingFixture(); defer { f.remove() }
        let clock = Mutex<UInt64>(100)
        let store = try ClipboardHistoryStore(directory: f.directory, clock: { .init(wallMilliseconds: 1_000, uptimeMilliseconds: clock.withLock { $0 }) })
        let bytes = Data(repeating: 9, count: 100_000), offer = try f.offer(bytes: bytes, retention: 600_000)
        _ = try await store.store(PreparedClipboard(offer: offer, downloaded: ["public.png": bytes]))
        var tokens: [UUID] = []
        for _ in 0..<ClipboardHistoryStore.maximumStreamReaders { tokens.append(try await store.beginBlobRead(offerID: offer.entryID, type: "public.png").token) }
        await #expect(throws: HistoryError.readerLimit) { try await store.beginBlobRead(offerID: offer.entryID, type: "public.png") }
        let first = try #require(tokens.first)
        await #expect(throws: HistoryError.invalidOffset) { try await store.readBlobChunk(first, offset: 1) }
        #expect(try await store.statistics().protectedReferences == 3)
        clock.withLock { $0 = 10_101 }; try await store.expireBlobReads()
        #expect(try await store.statistics().protectedReferences == 0)
        let withdrawn = try await store.beginBlobRead(offerID: offer.entryID, type: "public.png")
        try await store.withdraw(offer.entryID)
        await #expect(throws: HistoryError.cancelled) { try await store.readBlobChunk(withdrawn.token, offset: 0) }
        try await store.close()
        let reopened = try ClipboardHistoryStore(directory: f.directory)
        #expect(try await reopened.statistics().protectedReferences == 0)
        try await reopened.close()
    }

}
