import CryptoKit
import Foundation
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
    @Test func admissionEvictsExactlyOneOldestEntryWhenOneOverLimit() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let store = try fixture.store(entries: 16)
        var previous: [UUID] = []
        for index in 0..<16 {
            previous.append(try await store.store(prepared(snapshot("previous \(index)"))))
            fixture.clock.advance(101)
        }
        let added = try await store.store(prepared(snapshot("new entry")))
        #expect(try await store.search().map(\.id) == [added] + Array(previous.dropFirst().reversed()))
        try await store.close()
    }

    @Test func exhaustedPhysicalAdmissionPreservesEligibleHistoryAndBlobs() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let budget = try HistoryDiskBudget(payloadBytes: 8 * 1_048_576, metadataHeadroomBytes: 8 * 1_048_576)
        let limits = try HistoryLimits(entries: 32, bytes: budget.payloadBytes, disk: budget)
        let store = try ClipboardHistoryStore(directory: fixture.directory, limits: limits, clock: { fixture.clock.now() })
        let old = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 9, count: 128 * 1024)], retentionMilliseconds: 100)
        let eligible = try await store.store(prepared(old))
        fixture.clock.advance(101)
        let protected = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 5, count: 7 * 1_048_576)])
        let retained = try await store.store(prepared(protected))
        let tooExpensive = try snapshot(String(repeating: "界", count: 1_700_000))
        await #expect(throws: HistoryError.protectedCapacity) { try await store.store(prepared(tooExpensive)) }
        #expect(try await store.search().map(\.id) == [retained, eligible])
        #expect(try await store.prepare(eligible).cachedBytes == old.bytes)
        try await store.close()
    }

    @Test func recentCleanupCountsAndRemovesOnlyUnprotectedEntries() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let plain = try await store.store(prepared(snapshot("plain cleanup", retention: 1)))
        let plainAgain = try await store.store(prepared(snapshot("another plain cleanup", retention: 1)))
        let favorite = try await store.store(prepared(snapshot("favorite cleanup", retention: 1)))
        try await store.favorite(favorite, mode: .offline)
        let titled = try await store.store(prepared(snapshot("titled cleanup", retention: 1)))
        try await store.setTitle(titled, title: "保留标题")
        let listed = try await store.store(prepared(snapshot("listed cleanup", retention: 1)))
        let list = try await store.createList(name: "保留列表")
        try await store.addListMember(listed, to: list.id)
        let tombstoned = try await store.store(prepared(snapshot("tombstone cleanup", retention: 1)))
        try await store.favorite(tombstoned, mode: .offline)
        try await store.favorite(tombstoned, mode: .none)
        let live = try await store.store(prepared(snapshot("active offer cleanup", retention: 20)))
        let pinned = try await store.store(prepared(snapshot("pinned cleanup", retention: 1)))
        let pin = try await store.protectCurrent(pinned)
        let readable = try snapshot("active reader cleanup", retention: 1)
        let readerEntry = try await store.store(prepared(readable))
        let read = try await store.beginOfferRead(readable.offer.entryID)
        let writable = try snapshot("active writer cleanup", retention: 1)
        let writerEntry = try await store.store(PreparedClipboard(offer: writable.offer))
        let write = try await store.beginBlobWrite(offerID: writable.offer.entryID, type: "public.utf8-plain-text")

        let cutoff = fixture.clock.now().wallMilliseconds
        fixture.clock.advance(2)
        #expect(try await store.countRecentHistory(since: cutoff) == 2)
        #expect(try await store.clearRecentHistory(since: cutoff, batchSize: 1) == 2)
        let remaining = Set(try await store.search().map(\.id))
        #expect(remaining == Set([favorite, titled, listed, tombstoned, live, pinned, readerEntry, writerEntry]))
        #expect(!remaining.contains(plain))
        #expect(!remaining.contains(plainAgain))
        #expect(try await store.read(read, type: "public.utf8-plain-text") == readable.bytes["public.utf8-plain-text"])
        try await store.endRead(read)
        try await store.cancelBlobWrite(write)
        try await store.releaseProtection(pin)
        try await store.close()
    }

    @Test func recentCleanupPreviewUsesOneWindowAndRechecksProtectionsAtDeletion() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let older = try await store.store(prepared(snapshot("outside cleanup", retention: 1)))
        fixture.clock.advance(1)
        let cutoff = try await store.store(prepared(snapshot("cutoff cleanup", retention: 1)))
        fixture.clock.advance(1)
        let soonPinned = try await store.store(prepared(snapshot("will be pinned", retention: 1)))
        fixture.clock.advance(86_400_000 - 6)
        let activeAtPreview = try await store.store(prepared(snapshot("offer expires after preview", retention: 6)))
        fixture.clock.advance(5)

        let preview = try await store.previewRecentHistory(days: 1)
        #expect(preview.count == 2)
        let sameInstant = try await store.store(prepared(snapshot("copied while opening confirmation", retention: 1)))
        fixture.clock.advance(2)
        let later = try await store.store(prepared(snapshot("copied before confirmation", retention: 1)))
        _ = try await store.protectCurrent(soonPinned)
        #expect(try await store.clearRecentHistory(preview) == 1)
        #expect(Set(try await store.search().map(\.id)) == Set([older, soonPinned, activeAtPreview, sameInstant, later]))
        #expect(try await store.search().contains(where: { $0.id == cutoff }) == false)
        fixture.clock.wallBackwards()
        #expect(try await store.clearRecentHistory(preview) == nil)
        try await store.close()
    }

    @Test func recentCleanupRetainsExpiredOffersUntilTheNextPreview() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let eligible = try await store.store(prepared(snapshot("already eligible", retention: 1)))
        let active = try await store.store(prepared(snapshot("expires during confirmation", retention: 5)))
        fixture.clock.advance(2)

        let preview = try await store.previewRecentHistory(days: 1)
        #expect(preview.count == 1)
        fixture.clock.advance(3)
        #expect(try await store.clearRecentHistory(preview) == 1)
        #expect(try await store.search().map(\.id) == [active])
        #expect(try await store.search().contains(where: { $0.id == eligible }) == false)
        let refreshed = try await store.previewRecentHistory(days: 1)
        #expect(refreshed.count == 1)
        #expect(try await store.clearRecentHistory(refreshed) == 1)
        try await store.close()
    }

    @Test func twoCharacterSearchMatchesBodyBeyondPreview() async throws {
        let fixture = HistoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let id = try await store.store(prepared(snapshot(String(repeating: "甲", count: 16_385) + "关键字É")))
        #expect(try await store.search().first?.preview.contains("关键") == false)
        #expect(try await store.search("关键").map(\.id) == [id])
        #expect(try await store.search("关键字").map(\.id) == [id])
        #expect(try await store.search("é").map(\.id) == [id])
        try await store.close()
    }

    @Test func recognizedImageTextIsDerivedSearchableAndPersistent() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let image = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data([1, 2, 3]), "public.utf8-plain-text": Data("original sharedterm".utf8)])
        let id = try await store.store(prepared(image))
        let hash = try #require(image.offer.representations.first { $0.type == "public.png" }?.sha256)
        let result = HistoryRecognizedText(imageSHA256: hash, text: "图片文字 sharedterm derived-searchable %_", truncated: false)
        try await store.recordRecognizedText(result, for: id)
        #expect(try await store.search("图片").map(\.id) == [id])
        #expect(try await store.search("derived-searchable").map(\.id) == [id])
        #expect(try await store.search("sharedterm").map(\.id) == [id])
        #expect(try await store.search("%_").map(\.id) == [id])
        #expect(try await store.prepare(id).offer == image.offer)
        #expect(try await store.prepare(id).cachedBytes == image.bytes)
        try await store.close()
        let reopened = try f.store()
        #expect(try await reopened.recognizedText(id) == result)
        try await reopened.recordRecognizedText(HistoryRecognizedText(imageSHA256: hash, text: "replacement", truncated: true), for: id)
        #expect(try await reopened.search("derived-searchable").isEmpty)
        #expect(try await reopened.search("original").map(\.id) == [id])
        #expect(try await reopened.search("replacement").map(\.id) == [id])
        try await reopened.close()
    }

    @Test func OCRCannotAttachToWrongHashOrUnavailableImageAndIsCollectedWithHistory() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let image = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data([1, 2, 3])], retentionMilliseconds: 100)
        let id = try await store.store(prepared(image))
        let hash = try #require(image.offer.representations.first?.sha256)
        await #expect(throws: HistoryError.referenceOnly) {
            try await store.recordRecognizedText(HistoryRecognizedText(imageSHA256: Data(repeating: 0, count: 32), text: "wrong image", truncated: false), for: id)
        }
        await #expect(throws: HistoryError.invalidData) {
            try await store.recordRecognizedText(HistoryRecognizedText(imageSHA256: hash, text: String(repeating: "字", count: 30_000), truncated: false), for: id)
        }
        #expect(try await store.recognizedText(id) == nil)
        try await store.recordRecognizedText(HistoryRecognizedText(imageSHA256: hash, text: "collected-ocr-token", truncated: false), for: id)
        f.clock.advance(101)
        try await store.remove(id)
        #expect(try await store.search("collected-ocr-token").isEmpty)
        try await store.close()
    }

    @Test func schemaOneMigrationPreservesOriginalHistoryAndAddsEmptyOCRIndex() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let value = try snapshot("existing schema one history")
        let id = try await store.store(prepared(value))
        try await store.close()
        let legacy = try HistorySQLite(f.directory.appendingPathComponent("history.sqlite").path)
        try legacy.execute("DROP TABLE history_ocr")
        try legacy.execute("DROP TABLE history_ocr_fts")
        try legacy.execute("PRAGMA user_version=1")
        legacy.close()
        let reopened = try f.store()
        #expect(try await reopened.diagnostics().schemaVersion == 4)
        #expect(try await reopened.search("existing").map(\.id) == [id])
        #expect(try await reopened.prepare(id).cachedBytes == value.bytes)
        #expect(try await reopened.recognizedText(id) == nil)
        try await reopened.close()
    }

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

    @Test func sourceAppIDPersistsUpdatesOnDedupAndBackfillsMissingRows() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()

        let first = try snapshot("copied from safari")
        let firstID = try await store.store(prepared(first), sourceAppID: "com.apple.Safari")
        #expect(try await store.search("safari").first?.sourceAppID == "com.apple.Safari")

        // Re-copying identical content from another app updates sourceAppID.
        f.clock.advance(50)
        let recopied = try snapshot("copied from safari")
        let recopiedID = try await store.store(prepared(recopied), sourceAppID: "com.apple.Terminal")
        #expect(recopiedID == firstID)
        #expect(try await store.search("safari").first?.sourceAppID == "com.apple.Terminal")

        // Re-copying without a source app preserves the existing sourceAppID.
        f.clock.advance(50)
        let anonymous = try snapshot("copied from safari")
        _ = try await store.store(prepared(anonymous), sourceAppID: nil)
        #expect(try await store.search("safari").first?.sourceAppID == "com.apple.Terminal")

        // Missing rows are backfilled without overwriting rows that already have a sourceAppID.
        let missing = try snapshot("needs backfill")
        _ = try await store.store(prepared(missing), sourceAppID: nil)
        #expect(try await store.search("backfill").first?.sourceAppID == nil)

        let firstHex = first.offer.contentHash.map { String(format: "%02x", $0) }.joined()
        let missingHex = missing.offer.contentHash.map { String(format: "%02x", $0) }.joined()
        let updated = try await store.backfillSourceAppIDs([
            firstHex: "com.apple.finder",
            missingHex: "com.apple.Notes",
        ])
        #expect(updated == 1)
        #expect(try await store.search("safari").first?.sourceAppID == "com.apple.Terminal")
        #expect(try await store.search("backfill").first?.sourceAppID == "com.apple.Notes")

        // Second pass is a no-op.
        let secondPass = try await store.backfillSourceAppIDs([
            missingHex: "com.apple.Preview",
        ])
        #expect(secondPass == 0)
        #expect(try await store.search("backfill").first?.sourceAppID == "com.apple.Notes")
        try await store.close()
    }

    @Test func syncBufferLimitWithdrawsOlderOffersWithoutBlockingAdmission() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let limits = try HistoryLimits(entries: 16, bytes: 2 * 1_048_576, syncBufferBytes: 1_048_576)
        let store = try ClipboardHistoryStore(directory: f.directory, limits: limits, clock: { f.clock.now() })

        let first = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 1, count: 800_000)], retentionMilliseconds: 600_000
        )
        let second = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 2, count: 800_000)], retentionMilliseconds: 600_000
        )
        let third = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 3, count: 800_000)], retentionMilliseconds: 600_000
        )
        _ = try await store.store(prepared(first))
        f.clock.advance(10)
        _ = try await store.store(prepared(second))
        // Sync buffer is 1 MiB, so first's offer is withdrawn while local history still holds both (1.6 MiB <= 2 MiB).
        #expect(try await store.statistics().entries == 2)
        f.clock.advance(10)
        // Third pushes total to 2.4 MiB > 2 MiB; first is now unprotected and cleanly evicted instead of throwing protectedCapacity.
        let thirdID = try await store.store(prepared(third))
        #expect(try await store.statistics().entries == 2)
        #expect(try await store.search().first?.id == thirdID)
        try await store.close()
    }

    @Test func expiredOffersAreRetiredOnCloseAndDoNotRelockOnRestart() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store(entries: 1)
        let first = try snapshot("old")
        _ = try await store.store(prepared(first))
        f.clock.advance(200)
        try await store.close()

        let reopened = try f.store(entries: 1)
        let second = try snapshot("new")
        _ = try await reopened.store(prepared(second))
        #expect(try await reopened.search().first?.preview == "new")
        try await reopened.close()
    }

    @Test func unlimitedBytesSkipsPayloadEviction() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let limits = try HistoryLimits(entries: 16, bytes: 1_048_576, unlimitedBytes: true)
        let store = try ClipboardHistoryStore(directory: f.directory, limits: limits, clock: { f.clock.now() })
        let first = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 1, count: 900_000)])
        let second = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 2, count: 900_000)])
        _ = try await store.store(prepared(first))
        f.clock.advance(10)
        _ = try await store.store(prepared(second))
        #expect(try await store.statistics().entries == 2)
        #expect(try await store.statistics().localBytes == 1_800_000)
        try await store.close()
    }

    @Test func unlimitedEntriesSkipsEntryCountAndOfferCountCaps() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let limits = try HistoryLimits(entries: 4, unlimitedEntries: true, bytes: 1_048_576, unlimitedBytes: true)
        let store = try ClipboardHistoryStore(directory: f.directory, limits: limits, clock: { f.clock.now() })
        for idx in 1...20 {
            let item = try LocalClipboardSnapshot(
                source: historySource,
                bytes: ["public.utf8-plain-text": Data("entry-\(idx)".utf8)],
                retentionMilliseconds: 10
            )
            _ = try await store.store(prepared(item))
            f.clock.advance(20)
        }
        // Must exceed both entries (4) and entries * 4 offers (16) without eviction or protectedCapacity error.
        #expect(try await store.statistics().entries == 20)
        #expect(try await store.statistics().offers == 20)
        // Re-enabling a bounded entry limit trims back to the requested count.
        try await store.updateLimits(try HistoryLimits(entries: 4, unlimitedEntries: false, bytes: 1_048_576, unlimitedBytes: true))
        #expect(try await store.statistics().entries == 4)
        try await store.close()
    }

    @Test func unlimitedSyncBufferSkipsSyncOfferWithdrawal() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let limits = try HistoryLimits(
            entries: 16,
            bytes: 2 * 1_048_576,
            unlimitedBytes: false,
            syncBufferBytes: 1_048_576,
            unlimitedSyncBuffer: true
        )
        let store = try ClipboardHistoryStore(directory: f.directory, limits: limits, clock: { f.clock.now() })

        let first = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 1, count: 800_000)], retentionMilliseconds: 600_000
        )
        let second = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 2, count: 800_000)], retentionMilliseconds: 600_000
        )
        let third = try LocalClipboardSnapshot(
            source: historySource, bytes: ["public.png": Data(repeating: 3, count: 800_000)], retentionMilliseconds: 600_000
        )
        _ = try await store.store(prepared(first))
        f.clock.advance(10)
        _ = try await store.store(prepared(second))
        f.clock.advance(10)
        // With unlimitedSyncBuffer, first's unexpired offer stays protected even past 1 MiB, so exceeding the 2 MiB payload cap throws protectedCapacity.
        await #expect(throws: HistoryError.protectedCapacity) {
            _ = try await store.store(prepared(third))
        }
        // Switching to unlimitedBytes + unlimitedEntries via updateLimits must immediately lift limits and SQLite page caps.
        try await store.updateLimits(try HistoryLimits(
            entries: 16,
            unlimitedEntries: true,
            bytes: 2 * 1_048_576,
            unlimitedBytes: true,
            syncBufferBytes: 1_048_576,
            unlimitedSyncBuffer: true
        ))
        _ = try await store.store(prepared(third))
        #expect(try await store.statistics().entries == 3)
        try await store.close()
    }

    @Test func searchCountMatchesFullFilteredTotalIndependentOfPagination() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory, clock: { f.clock.now() })
        let list = try await store.createList(name: "工作")

        var ids: [UUID] = []
        for idx in 1...5 {
            let text = idx <= 3 ? "alpha item \(idx)" : "beta item \(idx)"
            let snap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data(text.utf8)])
            let id = try await store.store(prepared(snap))
            ids.append(id)
            f.clock.advance(10)
        }
        let img = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data([0x89, 0x50, 0x4E, 0x47])])
        let imgID = try await store.store(prepared(img))
        try await store.favorite(ids[0], mode: .offline)
        try await store.favorite(imgID, mode: .offline)
        try await store.addListMember(ids[1], to: list.id)
        try await store.addListMember(ids[2], to: list.id)

        // 分页仅取前 2 条时，searchCount 仍必须返回完整总数。
        let firstPage = try await store.search("", limit: 2, offset: 0)
        #expect(firstPage.count == 2)
        #expect(try await store.searchCount() == 6)
        #expect(try await store.searchCount("alpha") == 3)
        #expect(try await store.searchCount(favoritesOnly: true) == 2)
        #expect(try await store.searchCount(listID: list.id) == 2)
        #expect(try await store.searchCount(kind: .image) == 1)
        try await store.close()
    }

    @Test func markUsedMovesRepastedEntryToQueueHeadEvenWithoutClockAdvance() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try ClipboardHistoryStore(directory: f.directory, clock: { f.clock.now() })
        let list = try await store.createList(name: "置顶清单")

        let snapA = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("entry A".utf8)])
        let idA = try await store.store(prepared(snapA))
        f.clock.advance(10)
        let snapB = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("entry B".utf8)])
        let idB = try await store.store(prepared(snapB))
        f.clock.advance(10)
        let snapC = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("entry C".utf8)])
        let idC = try await store.store(prepared(snapC))

        try await store.addListMember(idA, to: list.id)
        try await store.addListMember(idB, to: list.id)

        #expect(try await store.search("").map(\.id) == [idC, idB, idA])

        // Re-paste oldest entry A without advancing wall clock: must still become index 0.
        try await store.markUsed(idA)
        #expect(try await store.search("").map(\.id) == [idA, idC, idB])

        // Re-paste middle entry B immediately afterwards: B moves to head, ahead of A.
        try await store.markUsed(idB)
        #expect(try await store.search("").map(\.id) == [idB, idA, idC])

        // Custom list preserves explicit member position order.
        #expect(try await store.search("", listID: list.id).map(\.id) == [idA, idB])
        try await store.close()
    }

    @Test func explicitUnprotectedRemovalDeletesWithinRetentionWindowAndCurrentPinWhileProtectingFavoritesAndLists() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let list = try await store.createList(name: "保留列表")

        // Default 10-minute retention window (600_000 ms); do not advance the clock.
        let plainSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("plain recent item".utf8)])
        let pinnedSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("pinned recent item".utf8)])
        let favSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("favorite item".utf8)])
        let listSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("listed item".utf8)])

        let plainID = try await store.store(prepared(plainSnap))
        let pinnedID = try await store.store(prepared(pinnedSnap))
        let favID = try await store.store(prepared(favSnap))
        let listEntryID = try await store.store(prepared(listSnap))
        let missingID = UUID()

        _ = try await store.protectCurrent(pinnedID)
        try await store.favorite(favID, mode: .reference)
        try await store.addListMember(listEntryID, to: list.id)

        // Default low-level remove still respects retention and pins.
        await #expect(throws: HistoryError.protectedEntry) { try await store.remove(plainID) }

        // Explicit unprotected batch removal deletes recent & current-pinned plain entries
        // while keeping favorites and custom-list members protected.
        let result = try await store.remove(
            [plainID, pinnedID, favID, listEntryID, plainID, missingID],
            options: .explicitUnprotected
        )
        #expect(result.removedIDs == [plainID, pinnedID])
        #expect(result.skippedProtectedIDs == [favID, listEntryID])
        #expect(result.missingIDs == [missingID])

        let remaining = try await store.search("")
        #expect(Set(remaining.map(\.id)) == [favID, listEntryID])
        #expect(try await store.search("plain recent").isEmpty)
        #expect(try await store.search("pinned recent").isEmpty)
        try await store.close()
    }

    @Test func explicitForceRemovalDeletesProtectedCollectionsAndCompactsListPositions() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()
        let list = try await store.createList(name: "常用")

        let idA = try await store.store(prepared(try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("alpha".utf8)])))
        let idB = try await store.store(prepared(try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("beta".utf8)])))
        let idC = try await store.store(prepared(try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("gamma".utf8)])))
        let idD = try await store.store(prepared(try LocalClipboardSnapshot(source: historySource, bytes: ["public.utf8-plain-text": Data("delta".utf8)])))

        try await store.favorite(idB, mode: .reference)
        try await store.addListMember(idA, to: list.id)
        try await store.addListMember(idB, to: list.id)
        try await store.addListMember(idC, to: list.id)

        let result = try await store.remove([idA, idB], options: .explicitForce)
        #expect(result.removedIDs == [idA, idB])
        #expect(result.skippedProtectedIDs.isEmpty)
        #expect(result.missingIDs.isEmpty)

        try await store.addListMember(idD, to: list.id)
        let contents = try await store.list(list.id)
        #expect(contents.members.map(\.historyID) == [idC, idD])
        #expect(contents.members.map(\.position) == [0, 1])
        try await store.close()
    }

    @Test func explicitRemovalCancelsInFlightOfferReaderAndBlobWriter() async throws {
        let f = HistoryFixture()
        defer { f.remove() }
        let store = try f.store()

        let readableSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 3, count: 70_000)])
        let readableID = try await store.store(prepared(readableSnap))
        let readToken = try await store.beginOfferRead(readableSnap.offer.entryID)

        let writableSnap = try LocalClipboardSnapshot(source: historySource, bytes: ["public.png": Data(repeating: 7, count: 70_000)])
        let writableID = try await store.store(PreparedClipboard(offer: writableSnap.offer))
        let writeToken = try await store.beginBlobWrite(offerID: writableSnap.offer.entryID, type: "public.png")
        try await store.appendBlobWrite(writeToken, offset: 0, bytes: Data(repeating: 7, count: 1024))

        let result = try await store.remove([readableID, writableID], options: .explicitUnprotected)
        #expect(result.removedIDs == [readableID, writableID])
        await #expect(throws: HistoryError.cancelled) { try await store.read(readToken, type: "public.png") }
        await #expect(throws: HistoryError.cancelled) { try await store.appendBlobWrite(writeToken, offset: 1024, bytes: Data([7])) }

        let partialStreams = try FileManager.default.contentsOfDirectory(
            atPath: f.directory.appendingPathComponent("blobs").path
        ).filter { $0.hasSuffix(".stream") }
        #expect(partialStreams.isEmpty)
        #expect(try await store.statistics().entries == 0)
        try await store.close()
    }
}
