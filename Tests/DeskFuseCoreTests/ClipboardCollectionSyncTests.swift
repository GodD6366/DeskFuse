import CryptoKit
import DeskFuseCore
import Foundation
import Testing

private final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    var uptime: UInt64 = 10_000
    var wall: Int64 = 1_700_000_000_000

    func now() -> HistoryClock {
        lock.withLock { HistoryClock(wallMilliseconds: wall, uptimeMilliseconds: uptime) }
    }

    func advance(by ms: Int64) {
        lock.withLock {
            uptime += UInt64(max(0, ms))
            wall += ms
        }
    }
}

private struct SyncStoreFixture {
    let root: URL
    let clock = SyncClock()

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-collection-sync-\(UUID().uuidString)", isDirectory: true)
    }

    func openStore(name: String, deviceByte: UInt8) async throws -> (ClipboardHistoryStore, DeviceID) {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        let store = try ClipboardHistoryStore(directory: dir, clock: { [clock] in clock.now() })
        let id = try DeviceID(spkiSHA256: Array(repeating: deviceByte, count: 32))
        await store.setSyncDeviceID(id)
        return (store, id)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func prepared(_ snapshot: LocalClipboardSnapshot) throws -> PreparedClipboard {
    try PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes)
}

@Suite("Clipboard favorites and custom lists sync")
struct ClipboardCollectionSyncTests {
    @Test func wireRoundTripAndCrossStackCanonicalDigestVector() throws {
        let actorA = String(repeating: "aa", count: 32)
        let actorB = String(repeating: "bb", count: 32)
        let hash1 = String(repeating: "11", count: 32)
        let hash2 = String(repeating: "22", count: 32)

        // Intentionally supply lists and entries out of order to verify deterministic sorting.
        let listBeta = SyncedClipboardList(
            id: "list-beta",
            name: "已删除",
            position: 1,
            createdAtMs: 1_700_000_000_000,
            updatedAtMs: 1_700_000_002_000,
            updatedBy: actorB,
            deleted: true
        )
        let listAlpha = SyncedClipboardList(
            id: "list-alpha",
            name: "常用命令",
            position: 0,
            createdAtMs: 1_700_000_000_000,
            updatedAtMs: 1_700_000_001_000,
            updatedBy: actorA,
            deleted: false
        )
        let entry2 = SyncedClipboardEntry(
            contentHash: hash2,
            title: "",
            titleUpdatedAtMs: 0,
            titleUpdatedBy: "",
            favorite: false,
            favoriteUpdatedAtMs: 1_700_000_006_000,
            favoriteUpdatedBy: actorB,
            deletedAtMs: 1_700_000_007_000,
            deletedBy: actorB,
            lastUsedMs: 1_700_000_005_000,
            sourceAppID: "",
            memberships: [],
            formats: [],
            inlinePayloads: [:]
        )
        let entry1 = SyncedClipboardEntry(
            contentHash: hash1,
            title: "构建脚本",
            titleUpdatedAtMs: 1_700_000_004_000,
            titleUpdatedBy: actorB,
            favorite: true,
            favoriteUpdatedAtMs: 1_700_000_003_000,
            favoriteUpdatedBy: actorA,
            deletedAtMs: 0,
            deletedBy: "",
            lastUsedMs: 1_700_000_003_000,
            sourceAppID: "com.apple.Terminal",
            memberships: [
                SyncedClipboardMembership(
                    listID: "list-alpha",
                    present: true,
                    position: 0,
                    updatedAtMs: 1_700_000_005_000,
                    updatedBy: actorA
                ),
            ],
            formats: [
                SyncedClipboardFormat(
                    type: "public.utf8-plain-text",
                    byteCount: 5,
                    sha256: ClipboardCollectionSyncCodec.hex(Data(SHA256.hash(data: Data("hello".utf8))))
                ),
            ],
            inlinePayloads: ["public.utf8-plain-text": Data("hello".utf8).base64EncodedString()]
        )

        let digest = ClipboardCollectionSyncCodec.digest(lists: [listBeta, listAlpha], entries: [entry2, entry1])
        #expect(digest == "cd009f48dbc482596cb478f5e5afa2bae3864bc80c526730c8264483410f1126")

        let messages: [ClipboardCollectionSyncMessage] = [
            .summary(digest: digest),
            .ack(digest: digest),
            .request(round: "round-01", cursor: 0),
            .page(
                round: "round-01",
                cursor: 0,
                nextCursor: 2,
                digest: digest,
                more: false,
                lists: [listAlpha, listBeta],
                entries: [entry1, entry2]
            ),
            .unavailable(round: "round-01"),
            .blobRequest(contentHash: hash1, type: "public.png", offset: 65_536),
            .blobChunk(CollectionBlobChunkData(
                contentHash: hash1,
                type: "public.png",
                offset: 0,
                totalBytes: 4,
                sha256: ClipboardCollectionSyncCodec.hex(Data(SHA256.hash(data: Data([1, 2, 3, 4])))),
                data: Data([1, 2, 3, 4]),
                final: true
            )),
            .blobUnavailable(contentHash: hash1, type: "public.png"),
        ]
        for msg in messages {
            let encoded = try msg.encoded()
            let decoded = try ClipboardCollectionSyncMessage.decode(encoded)
            #expect(decoded == msg)

            // Also round-trip inside Control tag 17 frame.
            let binding = ControlBinding(sessionID: UUID(), generation: 7)
            let frame = try ControlMessage.clipboardCollections(binding, msg).framed()
            let parsedControl = try ControlMessage.decode(Data(frame.dropFirst(4)))
            guard case let .clipboardCollections(decodedBinding, decodedMessage) = parsedControl else {
                Issue.record("Expected ControlMessage.clipboardCollections")
                return
            }
            #expect(decodedBinding == binding)
            #expect(decodedMessage == msg)
        }
    }

    @Test func offlineReconnectMergesFavoritesAndListsWithoutLeakingPlainHistory() async throws {
        let fixture = SyncStoreFixture()
        defer { fixture.cleanup() }
        let (storeA, devA) = try await fixture.openStore(name: "A", deviceByte: 0x11)
        let (storeB, devB) = try await fixture.openStore(name: "B", deviceByte: 0x22)
        defer {
            Task {
                try? await storeA.close()
                try? await storeB.close()
            }
        }

        // Device A offline mutations: 1 unprotected regular entry, 1 favorite, 1 custom list with entry.
        let regularA = try LocalClipboardSnapshot(source: devA, bytes: ["public.utf8-plain-text": Data("ordinary-unprotected".utf8)])
        _ = try await storeA.store(try prepared(regularA))

        let favSnapA = try LocalClipboardSnapshot(source: devA, bytes: ["public.utf8-plain-text": Data("shared-favorite".utf8)])
        let favIDA = try await storeA.store(try prepared(favSnapA))
        try await storeA.favorite(favIDA, mode: .offline)
        try await storeA.setTitle(favIDA, title: "重要口令")

        fixture.clock.advance(by: 1000)
        let listA = try await storeA.createList(name: "常用命令")
        let cmdSnap = try LocalClipboardSnapshot(source: devA, bytes: ["public.utf8-plain-text": Data("swift test --no-parallel".utf8)])
        let cmdIDA = try await storeA.store(try prepared(cmdSnap))
        try await storeA.addListMember(cmdIDA, to: listA.id)

        // Device B offline mutations: its own list and favorite.
        fixture.clock.advance(by: 1000)
        let listB = try await storeB.createList(name: "工作资料")
        let workSnap = try LocalClipboardSnapshot(source: devB, bytes: ["public.utf8-plain-text": Data("quarterly-plan".utf8)])
        let workIDB = try await storeB.store(try prepared(workSnap))
        try await storeB.addListMember(workIDB, to: listB.id)
        try await storeB.favorite(workIDB, mode: .offline)

        // Bidirectional exchange on reconnect.
        let snapA = try await storeA.collectionSyncSnapshot(includePayloads: true)
        let snapB = try await storeB.collectionSyncSnapshot(includePayloads: true)
        #expect(snapA.entries.count == 2) // regularA excluded!
        #expect(snapB.entries.count == 1)

        let resB = try await storeB.mergeCollectionSync(lists: snapA.lists, entries: snapA.entries, peerDeviceID: devA)
        let resA = try await storeA.mergeCollectionSync(lists: snapB.lists, entries: snapB.entries, peerDeviceID: devB)
        #expect(resB.changed && resB.missingBlobs.isEmpty)
        #expect(resA.changed && resA.missingBlobs.isEmpty)

        // Digests converge identically.
        let digestA = try await storeA.collectionSyncDigest()
        let digestB = try await storeB.collectionSyncDigest()
        #expect(digestA == digestB)

        // Verify Device B received A's favorite, title, list, and inline payloads — NOT regularA.
        let allB = try await storeB.search("", limit: 50)
        #expect(allB.count == 3)
        #expect(!allB.contains { $0.preview.contains("ordinary-unprotected") })
        let syncedFavB = try #require(allB.first { $0.title == "重要口令" })
        #expect(syncedFavB.favorite)
        let favBytesB = try await storeB.prepare(syncedFavB.id).cachedBytes["public.utf8-plain-text"]
        #expect(favBytesB == Data("shared-favorite".utf8))

        let listsB = try await storeB.lists()
        #expect(Set(listsB.map(\.name)) == ["常用命令", "工作资料"])
        let cmdListB = try #require(listsB.first { $0.name == "常用命令" })
        let cmdMembersB = try await storeB.list(cmdListB.id).members
        #expect(cmdMembersB.count == 1)
        #expect(try await storeB.prepare(cmdMembersB[0].historyID).cachedBytes["public.utf8-plain-text"] == Data("swift test --no-parallel".utf8))
    }

    @Test func meshTransitiveSyncAndDeletionTombstonesConvergeAcrossThreeDevices() async throws {
        let fixture = SyncStoreFixture()
        defer { fixture.cleanup() }
        let (storeA, devA) = try await fixture.openStore(name: "A", deviceByte: 0x01)
        let (storeB, devB) = try await fixture.openStore(name: "B", deviceByte: 0x02)
        let (storeC, devC) = try await fixture.openStore(name: "C", deviceByte: 0x03)
        defer {
            Task {
                try? await storeA.close()
                try? await storeB.close()
                try? await storeC.close()
            }
        }

        // A creates a list + favorite item.
        let listA = try await storeA.createList(name: "项目模板")
        let snap = try LocalClipboardSnapshot(source: devA, bytes: ["public.utf8-plain-text": Data("template-body".utf8)])
        let idA = try await storeA.store(try prepared(snap))
        try await storeA.favorite(idA, mode: .offline)
        try await storeA.addListMember(idA, to: listA.id)

        // A -> B -> C transitive propagation (A never talks directly to C).
        let aToB = try await storeA.collectionSyncSnapshot()
        _ = try await storeB.mergeCollectionSync(lists: aToB.lists, entries: aToB.entries, peerDeviceID: devA)
        let bToC = try await storeB.collectionSyncSnapshot()
        _ = try await storeC.mergeCollectionSync(lists: bToC.lists, entries: bToC.entries, peerDeviceID: devB)

        #expect(try await storeA.collectionSyncDigest() == storeC.collectionSyncDigest())
        let entriesC = try await storeC.search("", limit: 10)
        #expect(entriesC.count == 1)
        let idC = entriesC[0].id

        // Later, C deletes the entry (with explicitForce) and deletes the list.
        fixture.clock.advance(by: 5000)
        _ = try await storeC.remove([idC], options: .explicitForce)
        try await storeC.deleteList(listA.id)

        // Propagate C -> B -> A.
        let cToB = try await storeC.collectionSyncSnapshot()
        let mergeB = try await storeB.mergeCollectionSync(lists: cToB.lists, entries: cToB.entries, peerDeviceID: devC)
        #expect(mergeB.changed)
        let bToA = try await storeB.collectionSyncSnapshot()
        let mergeA = try await storeA.mergeCollectionSync(lists: bToA.lists, entries: bToA.entries, peerDeviceID: devB)
        #expect(mergeA.changed)

        #expect(try await storeA.lists().isEmpty)
        #expect(try await storeB.lists().isEmpty)
        #expect(try await storeC.lists().isEmpty)
        #expect(try await storeA.search("", limit: 10).isEmpty)
        #expect(try await storeB.search("", limit: 10).isEmpty)
        #expect(try await storeA.collectionSyncDigest() == storeB.collectionSyncDigest())
        #expect(try await storeB.collectionSyncDigest() == storeC.collectionSyncDigest())
    }

    @Test func largeImageBlobPullsInChunksAndRejectsTamperedPayload() async throws {
        let fixture = SyncStoreFixture()
        defer { fixture.cleanup() }
        let (storeA, devA) = try await fixture.openStore(name: "A", deviceByte: 0x31)
        let (storeB, _) = try await fixture.openStore(name: "B", deviceByte: 0x32)
        defer {
            Task {
                try? await storeA.close()
                try? await storeB.close()
            }
        }

        // 150 KiB synthetic PNG payload (> 64 KiB inline threshold).
        var imageBytes = Data(count: 150 * 1024)
        for i in 0..<imageBytes.count {
            imageBytes[i] = UInt8((i * 31 + 7) & 0xFF)
        }
        let imgSnap = try LocalClipboardSnapshot(source: devA, bytes: ["public.png": imageBytes])
        let idA = try await storeA.store(try prepared(imgSnap))
        try await storeA.favorite(idA, mode: .offline)

        let snapA = try await storeA.collectionSyncSnapshot(includePayloads: true)
        #expect(snapA.entries.count == 1)
        #expect(snapA.entries[0].inlinePayloads.isEmpty) // too large to inline

        let outcomeB = try await storeB.mergeCollectionSync(lists: snapA.lists, entries: snapA.entries, peerDeviceID: devA)
        #expect(outcomeB.changed)
        #expect(outcomeB.missingBlobs.count == 1)
        let target = outcomeB.missingBlobs[0]
        #expect(target.type == "public.png")
        #expect(target.byteCount == imageBytes.count)

        // Pull chunks sequentially from storeA.
        var assembled = Data()
        var offset: UInt32 = 0
        var chunkCount = 0
        while true {
            let chunk = try #require(await storeA.readCollectionBlobChunk(
                contentHash: target.contentHash,
                type: target.type,
                offset: offset,
                maxLength: ClipboardCollectionSyncMessage.maximumChunkBytes
            ))
            assembled.append(chunk.data)
            chunkCount += 1
            if chunk.final { break }
            offset = UInt32(assembled.count)
        }
        #expect(chunkCount == 3) // 64K + 64K + 22K
        #expect(assembled == imageBytes)

        // Tampered bytes must be rejected.
        var tampered = assembled
        tampered[0] ^= 0xFF
        await #expect(throws: ClipboardCollectionSyncError.hashMismatch) {
            try await storeB.commitCollectionBlob(
                contentHash: target.contentHash,
                type: target.type,
                expectedSHA256: target.sha256,
                bytes: tampered
            )
        }

        // Authentic bytes commit cleanly.
        #expect(try await storeB.commitCollectionBlob(
            contentHash: target.contentHash,
            type: target.type,
            expectedSHA256: target.sha256,
            bytes: assembled
        ) == true)
        #expect(try await storeB.missingCollectionBlobs().isEmpty)

        let rowsB = try await storeB.search("", limit: 10)
        #expect(rowsB.count == 1)
        let savedBytes = try await storeB.prepare(rowsB[0].id).cachedBytes["public.png"]
        #expect(savedBytes == imageBytes)
    }
}
