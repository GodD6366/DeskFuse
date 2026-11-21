import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DeskFuseCore

private let historySource = try! DeviceID(spkiSHA256: Array(repeating: 6, count: 32))
private final class TestHistoryClock: Sendable {
    private let storage = Mutex(HistoryClock(wallMilliseconds: 1_000_000, uptimeMilliseconds: 100))
    func now() -> HistoryClock { storage.withLock { $0 } }
    func advance(_ milliseconds: UInt64) {
        storage.withLock { $0 = HistoryClock(wallMilliseconds: $0.wallMilliseconds + Int64(milliseconds), uptimeMilliseconds: $0.uptimeMilliseconds + milliseconds) }
    }
    func wallBackwards() { storage.withLock { $0 = HistoryClock(wallMilliseconds: 0, uptimeMilliseconds: $0.uptimeMilliseconds) } }
}
private struct HistoryFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-history-tests-\(UUID())")
    let clock = TestHistoryClock()
    func store(entries: Int = 5000, bytes: Int = 1_073_741_824) throws -> ClipboardHistoryStore {
        try ClipboardHistoryStore(directory: directory, limits: HistoryLimits(entries: entries, bytes: bytes), clock: { clock.now() })
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
private func snapshot(_ text: String, retention: UInt64 = 100) throws -> LocalClipboardSnapshot {
    try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data(text.utf8)], retentionMilliseconds: retention)
}
private func prepared(_ snapshot: LocalClipboardSnapshot) throws -> PreparedClipboard {
    try PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes)
}

@Suite("SQLite WAL clipboard history and Blob lifecycle")
struct ClipboardHistoryTests {
    @Test func persistenceFTSAndExternalBlobReopen() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("原生剪贴板历史 persistent searchable".utf8), "public.png": Data(repeating: 42, count: 100_000)], retentionMilliseconds: 100)
        let id = try await store.store(prepared(source))
        #expect(try await store.search("剪贴板历史").map(\.id) == [id])
        #expect(try await store.search("历史").map(\.id) == [id])
        #expect(try await store.search("persistent").map(\.id) == [id])
        #expect(try await store.search("%_").isEmpty)
        #expect(try await store.prepare(id).cachedBytes == source.bytes)
        #expect(try await store.statistics().blobs == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.directory.appendingPathComponent("blobs").path)
        #expect(files.count == 1)
        try await store.close()
        let reopened = try f.store()
        #expect(try await reopened.prepare(id).cachedBytes == source.bytes)
        #expect(try await reopened.search("searchable").count == 1)
        try await reopened.close()
    }

    @Test func duplicateContentUpdatesHistoryButPreservesOriginalOffers() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let first = try snapshot("same immutable content")
        let second = try snapshot("same immutable content")
        let id = try await store.store(prepared(first))
        f.clock.advance(10)
        #expect(try await store.store(prepared(second)) == id)
        #expect(try await store.statistics().entries == 1)
        #expect(try await store.statistics().offers == 2)
        #expect(try await store.statistics().blobs == 1)
        let token = try await store.beginOfferRead(first.offer.entryID)
        #expect(try await store.read(token, type: "public.utf8-plain-text") == first.bytes["public.utf8-plain-text"])
        try await store.endRead(token)
        try await store.close()
    }

    @Test func promisedObjectsAreNotEvictedAndFailedAdmissionRollsBack() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(entries: 1)
        let first = try snapshot("first")
        _ = try await store.store(prepared(first))
        let second = try snapshot("second")
        await #expect(throws: HistoryError.protectedCapacity) { try await store.store(prepared(second)) }
        #expect(try await store.statistics().entries == 1)
        #expect(try await store.statistics().offers == 1)
        #expect(try await store.search().first?.preview == "first")
        f.clock.advance(101)
        _ = try await store.store(prepared(second))
        #expect(try await store.search().first?.preview == "second")
        try await store.close()
    }

    @Test func activeReadersRemainProtectedAfterRetentionUntilEndRead() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(entries: 1)
        let first = try snapshot("active read")
        _ = try await store.store(prepared(first))
        let token = try await store.beginOfferRead(first.offer.entryID)
        f.clock.advance(101)
        let second = try snapshot("replacement")
        await #expect(throws: HistoryError.protectedCapacity) { try await store.store(prepared(second)) }
        #expect(try await store.read(token, type: "public.utf8-plain-text") == first.bytes["public.utf8-plain-text"])
        try await store.endRead(token)
        _ = try await store.store(prepared(second))
        try await store.close()
    }

    @Test func withdrawalCancelsReadersWithoutDeletingLocalHistory() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try snapshot("withdrawn locally retained")
        let id = try await store.store(prepared(source))
        let token = try await store.beginOfferRead(source.offer.entryID)
        try await store.withdraw(source.offer.entryID)
        await #expect(throws: HistoryError.cancelled) { try await store.read(token, type: "public.utf8-plain-text") }
        await #expect(throws: HistoryError.cancelled) { try await store.beginOfferRead(source.offer.entryID) }
        #expect(try await store.prepare(id).cachedBytes == source.bytes)
        try await store.close()
    }

    @Test func offlineFavoriteRequiresAllBytesAndReferenceFavoriteStaysHonest() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 1, count: 100_000)])
        let id = try await store.store(PreparedClipboard(offer: source.offer))
        #expect(try await store.search().first?.availability == .referenceOnly)
        try await store.favorite(id, mode: .reference)
        await #expect(throws: HistoryError.referenceOnly) { try await store.favorite(id, mode: .offline) }
        #expect(try await store.search().first?.offlineFavorite == false)
        _ = try await store.store(prepared(source))
        try await store.favorite(id, mode: .offline)
        #expect(try await store.search().first?.offlineFavorite == true)
        try await store.close()
    }

    @Test func currentClipboardProtectionSurvivesRestartAndRequiresRelease() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(entries: 1)
        let source = try snapshot("current")
        let id = try await store.store(prepared(source))
        let pin = try await store.protectCurrent(id)
        try await store.close()
        f.clock.advance(1000)
        let reopened = try f.store(entries: 1)
        f.clock.advance(101) // Recovered promises receive full conservative retention.
        await #expect(throws: HistoryError.protectedEntry) { try await reopened.remove(id) }
        try await reopened.releaseProtection(pin)
        try await reopened.remove(id)
        #expect(try await reopened.statistics().entries == 0)
        try await reopened.close()
    }

    @Test func byteQuotaRespectsFavoritesAndRollsBackExternalFiles() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(bytes: 150_000)
        let source = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 1, count: 100_000)], retentionMilliseconds: 100)
        let id = try await store.store(prepared(source))
        try await store.favorite(id, mode: .offline)
        f.clock.advance(101)
        let next = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 2, count: 100_000)])
        await #expect(throws: HistoryError.protectedCapacity) { try await store.store(prepared(next)) }
        #expect(try await store.statistics().localBytes == 100_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.directory.appendingPathComponent("blobs").path).count == 1)
        try await store.favorite(id, mode: .none)
        _ = try await store.store(prepared(next))
        #expect(try await store.statistics().entries == 1)
        try await store.close()
    }

    @Test func damagedBlobFailsIntegrityAndIsNoLongerAdvertisedLocal() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 3, count: 100_000)])
        let id = try await store.store(prepared(source))
        let directory = f.directory.appendingPathComponent("blobs")
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try Data(repeating: 4, count: 100_000).write(to: file)
        await #expect(throws: HistoryError.integrityFailure) { try await store.prepare(id) }
        #expect(try await store.search().first?.availability == .referenceOnly)
        _ = try await store.store(prepared(source))
        #expect(try await store.prepare(id).cachedBytes == source.bytes)
        try await store.close()
    }

    @Test func crashOrphansAndTemporaryFilesAreRecoveredWithoutTouchingLiveBlob() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 3, count: 100_000)])
        let id = try await store.store(prepared(source))
        try await store.close()
        let directory = f.directory.appendingPathComponent("blobs")
        try Data([1]).write(to: directory.appendingPathComponent("orphan-file"))
        try Data([1]).write(to: directory.appendingPathComponent(".half-write.tmp"))
        let reopened = try f.store()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)
        #expect(try await reopened.prepare(id).cachedBytes == source.bytes)
        try await reopened.close()
    }

    @Test func replayDoesNotExtendRetentionAndWallClockDoesNotExpireIt() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let source = try snapshot("clock")
        _ = try await store.store(prepared(source))
        f.clock.advance(90)
        f.clock.wallBackwards()
        _ = try await store.store(prepared(source))
        let token = try await store.beginOfferRead(source.offer.entryID)
        try await store.endRead(token)
        f.clock.advance(11)
        await #expect(throws: HistoryError.expired) { try await store.beginOfferRead(source.offer.entryID) }
        try await store.close()
    }

    @Test func liveDirectoryLockRejectsSecondOwnerAndCloseReleasesIt() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        #expect(throws: HistoryError.alreadyOpen) { try f.store() }
        try await store.close()
        let reopened = try f.store()
        try await reopened.close()
    }

    @Test func expiredDuplicateAliasesDoNotGrowWithoutBound() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(entries: 1)
        for _ in 0..<20 {
            let source = try snapshot("same content with repeated copies")
            _ = try await store.store(prepared(source))
            f.clock.advance(101)
        }
        #expect(try await store.statistics().entries == 1)
        #expect(try await store.statistics().offers <= 4)
        try await store.collect()
        #expect(try await store.statistics().offers == 1)
        try await store.close()
    }

    @Test func reusedOfferIdentityCannotChangeItsContentOrSource() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let original = try snapshot("immutable")
        let id = try await store.store(prepared(original))
        let other = try snapshot("replaced")
        let forged = try ClipboardOffer(entryID: original.offer.entryID, source: other.offer.source,
                                        representations: other.offer.representations, retentionMilliseconds: other.offer.retentionMilliseconds)
        await #expect(throws: HistoryError.immutableConflict) { try await store.store(PreparedClipboard(offer: forged)) }
        #expect(try await store.prepare(id).cachedBytes == original.bytes)
        try await store.close()
    }

    @Test func externalWriteFailureCannotCommitHalfAnOffer() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let original = try snapshot("existing entry")
        let id = try await store.store(prepared(original))
        let blobs = f.directory.appendingPathComponent("blobs")
        try FileManager.default.removeItem(at: blobs)
        let external = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 3, count: 100_000)])
        await #expect(throws: (any Error).self) { try await store.store(prepared(external)) }
        #expect(try await store.statistics().entries == 1)
        #expect(try await store.statistics().offers == 1)
        #expect(try await store.prepare(id).cachedBytes == original.bytes)
        try await store.close()
    }
}
