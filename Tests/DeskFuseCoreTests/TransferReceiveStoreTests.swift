import CryptoKit
import Foundation
import Testing
@testable import DeskFuseCore

@Suite
struct TransferReceiveStoreTests {
    @Test func finderHistoryRetainsVerifiedFilesAcrossRestartUntilBothHistoryAndPasteboardRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data([7, 8])
        let manifest = try TransferManifest(entries: [TransferEntry(path: "document.pdf", kind: .file, byteCount: 2, sha256: Data(SHA256.hash(data: data)))])
        let peer = try DeviceID(spkiSHA256: Array(repeating: 7, count: 32)), historyID = UUID()
        let store = try TransferReceiveStore(directory: root)
        _ = try await store.admit(manifest, source: peer)
        _ = try await store.appendChunk(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256, fileIndex: 0, chunkIndex: 0, bytes: data)
        try await store.retainForHistory(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256, historyID: historyID)
        await store.close()
        let reopened = try TransferReceiveStore(directory: root)
        #expect(await reopened.historyReferences() == [manifest.transferID: historyID])
        await #expect(throws: TransferError.inUse) { try await reopened.remove(manifest.transferID, allowMaterialized: true) }
        let result = try await reopened.materialize(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256)
        try await reopened.removeExpiredHistory(transferID: manifest.transferID, historyID: historyID)
        #expect(try Data(contentsOf: result.roots[0]) == data)
        try await reopened.releaseMaterialization(transferID: manifest.transferID, protection: result.protection)
        try await reopened.removeExpiredHistory(transferID: manifest.transferID, historyID: historyID)
        #expect(try await reopened.list().isEmpty)
        await reopened.close()
    }
    @Test func aFailedVerificationCannotPublishAFileForFinder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-receive-failed-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([1, 2, 3])
        let manifest = try TransferManifest(entries: [TransferEntry(path: "file.txt", kind: .file,
            byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))])
        let peer = try DeviceID(spkiSHA256: Array(repeating: 3, count: 32))
        let store = try TransferReceiveStore(directory: root)
        _ = try await store.admit(manifest, source: peer)
        await #expect(throws: TransferError.integrityFailure) {
            try await store.appendChunk(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256,
                                        fileIndex: 0, chunkIndex: 0, bytes: Data([5, 6, 7]))
        }
        await #expect(throws: TransferError.integrityFailure) {
            try await store.materialize(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256)
        }
        #expect(try await store.status(manifest.transferID).phase == .failed)
        let job = root.appendingPathComponent(manifest.transferID.uuidString)
        for path in ["files", ".publishing"] {
            #expect(!FileManager.default.fileExists(atPath: job.appendingPathComponent(path).path))
        }
        await store.close()
    }

    @Test func verifiedFilesUseOnePayloadWithinQuotaAndKeepProtectedURLsAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-receive-publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([1, 2, 3, 4, 5, 6])
        let manifest = try TransferManifest(entries: [
            TransferEntry(path: "folder", kind: .directory),
            TransferEntry(path: "folder/file.txt", kind: .file, byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))
        ])
        let peer = try DeviceID(spkiSHA256: Array(repeating: 5, count: 32))
        let store = try TransferReceiveStore(directory: root, quotaBytes: 10)
        _ = try await store.admit(manifest, source: peer)
        let ready = try await store.appendChunk(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256, fileIndex: 1, chunkIndex: 0, bytes: bytes)
        #expect(ready.phase == .verified)
        let published = try await store.materialize(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256)
        let file = try #require(published.roots.first).appendingPathComponent("file.txt")
        #expect(try Data(contentsOf: file) == bytes)
        let flatFile = root.appendingPathComponent(manifest.transferID.uuidString).appendingPathComponent("1.part")
        #expect(!FileManager.default.fileExists(atPath: flatFile.path))
        await store.close()

        let reopened = try TransferReceiveStore(directory: root, quotaBytes: 10)
        let restored = try await reopened.status(manifest.transferID)
        #expect(restored.phase == .verified && restored.receivedBytes == UInt64(bytes.count))
        #expect(try await reopened.reconcileMaterializations(transferID: manifest.transferID, protection: published.protection))
        await #expect(throws: TransferError.inUse) { try await reopened.remove(manifest.transferID, allowMaterialized: true) }
        try await reopened.releaseMaterialization(transferID: manifest.transferID, protection: published.protection)
        try await reopened.remove(manifest.transferID, allowMaterialized: true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await reopened.close()
    }

    @Test func interruptedPublicationRestoresTheDurableFlatFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-receive-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data([1, 2, 3])
        let manifest = try TransferManifest(entries: [
            TransferEntry(path: "file.txt", kind: .file, byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))
        ])
        let peer = try DeviceID(spkiSHA256: Array(repeating: 7, count: 32))
        let store = try TransferReceiveStore(directory: root, quotaBytes: 3)
        _ = try await store.admit(manifest, source: peer)
        _ = try await store.appendChunk(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256, fileIndex: 0, chunkIndex: 0, bytes: bytes)
        await store.close()
        let job = root.appendingPathComponent(manifest.transferID.uuidString)
        let staging = job.appendingPathComponent(".publishing")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.moveItem(at: job.appendingPathComponent("0.part"), to: staging.appendingPathComponent("file.txt"))

        let reopened = try TransferReceiveStore(directory: root, quotaBytes: 3)
        #expect(try await reopened.status(manifest.transferID).phase == .verified)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        let published = try await reopened.materialize(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256)
        #expect(try Data(contentsOf: #require(published.roots.first)) == bytes)
        await reopened.close()
    }
    @Test func fullCacheEvictsOldestFinishedJobAndReportsItsHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-receive-evict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data([1])
        func manifest() throws -> TransferManifest {
            try TransferManifest(entries: [TransferEntry(path: "a.txt", kind: .file, byteCount: 1, sha256: Data(SHA256.hash(data: data)))])
        }
        let peer = try DeviceID(spkiSHA256: Array(repeating: 3, count: 32))
        let store = try TransferReceiveStore(directory: root)
        var kept: [(TransferManifest, UUID)] = []
        for _ in 0..<TransferReceiveStore.maximumJobs {
            let m = try manifest(), historyID = UUID()
            _ = try await store.admit(m, source: peer)
            _ = try await store.appendChunk(transferID: m.transferID, source: peer, manifestHash: m.sha256, fileIndex: 0, chunkIndex: 0, bytes: data)
            try await store.retainForHistory(transferID: m.transferID, source: peer, manifestHash: m.sha256, historyID: historyID)
            kept.append((m, historyID))
        }
        // The oldest job is pinned by the pasteboard, so the next oldest goes.
        let pinned = try await store.materialize(transferID: kept[0].0.transferID, source: peer, manifestHash: kept[0].0.sha256)
        let next = try manifest()
        _ = try await store.admit(next, source: peer)
        #expect(await store.takeEvictedHistory() == [kept[1].1])
        #expect(await store.takeEvictedHistory().isEmpty)
        let ids = Set(try await store.list().map(\.transferID))
        #expect(ids.contains(kept[0].0.transferID) && !ids.contains(kept[1].0.transferID) && ids.contains(next.transferID))
        try await store.releaseMaterialization(transferID: kept[0].0.transferID, protection: pinned.protection)
        await store.close()

        // After a restart, a leftover partial job is evicted only after finished ones.
        let reopened = try TransferReceiveStore(directory: root)
        _ = try await reopened.admit(try manifest(), source: peer)
        #expect(await reopened.takeEvictedHistory().count == 1)
        #expect(try await reopened.list().contains { $0.transferID == next.transferID })
        await reopened.close()
    }
}
