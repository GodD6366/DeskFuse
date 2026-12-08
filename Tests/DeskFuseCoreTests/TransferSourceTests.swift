import CryptoKit
import Darwin
import Foundation
import Testing
@testable import DeskFuseCore

private struct TransferFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-source-\(UUID())")
    var storeURL: URL { directory.appendingPathComponent("store") }
    func write(_ path: String, _ bytes: Data) throws -> URL {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url); return url
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
private func transferFile(_ path: String, _ bytes: Data = Data([1])) throws -> TransferEntry {
    try TransferEntry(path: path, kind: .file, byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))
}

@Suite("Portable immutable file manifests and private source snapshots")
struct TransferSourceTests {
    @Test func canonicalManifestBindsTreeJobLengthsHashesAndChunkSize() throws {
        let id = UUID(), a = try transferFile("Folder/a.txt"), b = try transferFile("Folder/b.txt", Data([2,3]))
        let root = try TransferEntry(path: "Folder", kind: .directory), empty = try TransferEntry(path: "Folder/empty", kind: .directory)
        let first = try TransferManifest(transferID: id, entries: [b,empty,a,root])
        let second = try TransferManifest(transferID: id, entries: [root,a,b,empty])
        #expect(first == second && first.totalBytes == 3)
        #expect(first.entries.map(\.path) == ["Folder","Folder/a.txt","Folder/b.txt","Folder/empty"])
        #expect(try TransferManifest.decode(first.encoded()) == first)
        #expect(try TransferManifest(entries: first.entries).sha256 != first.sha256)
        #expect(try TransferManifest(transferID: id, entries: [root,a,try transferFile("Folder/b.txt", Data([4,5])),empty]).sha256 != first.sha256)
        let encoded = try first.encoded()
        var dto = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["sha256","chunkBytes","version"] {
            var wrong = dto
            wrong[key] = key == "sha256" ? Data(repeating: 0, count: 32).base64EncodedString() : 2
            #expect(throws: TransferError.invalidManifest) { try TransferManifest.decode(JSONSerialization.data(withJSONObject: wrong)) }
        }
        dto["entries"] = []
        #expect(throws: TransferError.tooLarge) { try TransferManifest.decode(JSONSerialization.data(withJSONObject: dto)) }
        #expect(throws: TransferError.tooLarge) { try TransferManifest.decode(Data(repeating: 0, count: TransferManifest.maximumEncodedBytes + 1)) }
        // v2 大分块：分块大小进哈希，v1 解码器（Windows/旧版）因 version 不认而拒收。
        let large = try TransferManifest(transferID: id, entries: first.entries, chunkBytes: TransferManifest.largeChunkBytes)
        #expect(large.sha256 != first.sha256)
        #expect(try TransferManifest.decode(large.encoded()) == large)
        var largeDTO = try #require(JSONSerialization.jsonObject(with: large.encoded()) as? [String: Any])
        #expect(largeDTO["version"] as? Int == 2)
        largeDTO["chunkBytes"] = TransferManifest.chunkBytes
        #expect(throws: TransferError.invalidManifest) { try TransferManifest.decode(JSONSerialization.data(withJSONObject: largeDTO)) }
        #expect(throws: TransferError.invalidManifest) { try TransferManifest(entries: first.entries, chunkBytes: 64 * 1024) }
        let big = try transferFile("big.bin", Data(count: TransferManifest.largeChunkBytes + 1))
        let bigManifest = try TransferManifest(entries: [big], chunkBytes: TransferManifest.largeChunkBytes)
        #expect(bigManifest.chunkCount(fileIndex: 0) == 2)
        #expect(try bigManifest.chunkLength(fileIndex: 0, chunkIndex: 1) == 1)
    }
    @Test func traversalAliasesDeviceNamesAndTreeConflictsAreRejected() throws {
        for path in ["", "/absolute", "../escape", "a/../escape", "a/./b", "a//b", "a/", "a\\b", "C:/file", "file:stream", "a\n.txt", "a\0b", "trailing.", "trailing ", "NUL", "con.txt", "COM1.log", "Lpt9", "COM¹", "aux .txt", "a?b", "a*b", "a|b", "a<b", "a>b", "a\"b", "e\u{301}", String(repeating: "a", count: 256), Array(repeating: "a", count: 65).joined(separator: "/")] {
            #expect(throws: TransferError.invalidPath) { try transferFile(path) }
        }
        for path in ["中文文件.txt", "é.txt", ".hidden", "COM10", "normal file.txt", "a/b"] { _ = try transferFile(path) }
        #expect(throws: TransferError.nameConflict(first: "Foo", second: "foo")) { try TransferManifest(entries: [transferFile("Foo"),transferFile("foo")]) }
        #expect(throws: TransferError.nameConflict(first: "file", second: "file")) { try TransferManifest(entries: [transferFile("file"),transferFile("file")]) }
        #expect(throws: TransferError.missingParent) { try TransferManifest(entries: [transferFile("a/b")]) }
        #expect(throws: TransferError.missingParent) { try TransferManifest(entries: [transferFile("a"),transferFile("a/b")]) }
        #expect(throws: TransferError.missingParent) { try TransferManifest(entries: [TransferEntry(path: "Folder", kind: .directory),transferFile("folder/a")]) }
        #expect(throws: TransferError.invalidManifest) { try TransferEntry(path: "directory", kind: .directory, byteCount: 1) }
        #expect(throws: TransferError.invalidManifest) { try TransferEntry(path: "file", kind: .file, byteCount: 1, sha256: Data()) }
    }
    @Test func chunkBoundariesAreFixedAndCannotOverflow() throws {
        let bytes = Data(repeating: 3, count: TransferManifest.chunkBytes + 7)
        let manifest = try TransferManifest(entries: [transferFile("a", bytes),transferFile("empty", Data())])
        #expect(try manifest.chunkLength(fileIndex: 0, chunkIndex: 0) == 16_384)
        #expect(try manifest.chunkLength(fileIndex: 0, chunkIndex: 1) == 7)
        #expect(try manifest.chunkLength(fileIndex: 1, chunkIndex: 0) == 0)
        #expect(throws: TransferError.invalidChunk) { try manifest.chunkLength(fileIndex: 0, chunkIndex: .max) }
        #expect(throws: TransferError.invalidChunk) { try manifest.chunkLength(fileIndex: 1, chunkIndex: 1) }
        #expect(throws: TransferError.missingFile) { try manifest.chunkLength(fileIndex: -1, chunkIndex: 0) }
    }
    @Test func nestedSnapshotKeepsOriginalBytesAfterSourceChangesAndStoreReopens() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let bytes = Data((0..<70_003).map { UInt8($0 % 251) })
        let original = try f.write("input/Folder/nested/data.bin", bytes)
        _ = try f.write("input/Folder/中文.txt", Data("content".utf8))
        try FileManager.default.createDirectory(at: f.directory.appendingPathComponent("input/Folder/empty"), withIntermediateDirectories: true)
        let empty = try f.write("input/zero", Data())
        let source = try TransferSourceStore(directory: f.storeURL)
        let manifest = try await source.prepare([f.directory.appendingPathComponent("input/Folder"),empty])
        #expect(manifest.entries.map(\.path) == ["Folder","Folder/empty","Folder/nested","Folder/nested/data.bin","Folder/中文.txt","zero"])
        #expect(manifest.totalBytes == UInt64(bytes.count + 7))
        #expect(!String(decoding: try manifest.encoded(), as: UTF8.self).contains(f.directory.path))
        try Data([9]).write(to: original)
        await source.close()
        let reopened = try TransferSourceStore(directory: f.storeURL)
        #expect(try await reopened.list() == [manifest])
        let token = try await reopened.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 3)
        // Aligned chunks may be requested out of order for receiver resume.
        #expect(try await reopened.readChunk(token, chunkIndex: 4) == bytes.subdata(in: 65_536..<bytes.count))
        var restored = Data()
        for i in 0..<5 { restored.append(try await reopened.readChunk(token, chunkIndex: UInt64(i))) }
        #expect(restored == bytes)
        await #expect(throws: TransferError.inUse) { try await reopened.remove(manifest.transferID) }
        await reopened.endRead(token)
        let emptyToken = try await reopened.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 5)
        #expect(try await reopened.readChunk(emptyToken, chunkIndex: 0).isEmpty)
        await reopened.endRead(emptyToken)
        try await reopened.remove(manifest.transferID)
        #expect(try await reopened.list().isEmpty)
        await reopened.close()
    }
    @Test func largeFileSnapshotAndReadsUseFixedChunksAfterOriginalIsDeleted() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let file = try f.write("large.bin", Data())
        let writer = try FileHandle(forWritingTo: file), chunk = Data(repeating: 73, count: 64 * 1024)
        var expectedHash = SHA256()
        for _ in 0..<192 { try writer.write(contentsOf: chunk); expectedHash.update(data: chunk) }
        try writer.close()
        let store = try TransferSourceStore(directory: f.storeURL)
        let manifest = try await store.prepare([file])
        try FileManager.default.removeItem(at: file)
        #expect(manifest.totalBytes == 12 * 1024 * 1024)
        #expect(manifest.entries.first?.sha256 == Data(expectedHash.finalize()))
        let token = try await store.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 0)
        var hash = SHA256(), size = 0
        for index in 0..<768 {
            let bytes = try await store.readChunk(token, chunkIndex: UInt64(index))
            #expect(bytes.count == TransferManifest.chunkBytes)
            hash.update(data: bytes); size += bytes.count
        }
        #expect(size == 12 * 1024 * 1024 && Data(hash.finalize()) == manifest.entries.first?.sha256)
        await store.endRead(token); await store.close()
    }
    @Test func ownStorageCannotBeRecursivelyCapturedAndJobCountIsBounded() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let file = try f.write("file", Data([1]))
        let store = try TransferSourceStore(directory: f.storeURL)
        await #expect(throws: TransferError.unsafeFile) { try await store.prepare([f.directory]) }
        #expect(try await store.list().isEmpty)
        for _ in 0..<TransferSourceStore.maximumJobs { _ = try await store.prepare([file]) }
        await #expect(throws: TransferError.tooLarge) { try await store.prepare([file]) }
        #expect(try await store.list().count == TransferSourceStore.maximumJobs)
        await store.close()
    }
    @Test func sourceSymlinksFIFOsAndPortableConflictsNeverPublishPartialJobs() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let original = try f.write("input/Folder/file", Data([1,2,3]))
        let source = try TransferSourceStore(directory: f.storeURL)
        let link = f.directory.appendingPathComponent("input/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        await #expect(throws: TransferError.unsafeFile) { try await source.prepare([link]) }
        let nestedLink = original.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: nestedLink, withDestinationURL: original)
        await #expect(throws: TransferError.unsafeFile) { try await source.prepare([original.deletingLastPathComponent()]) }
        try FileManager.default.removeItem(at: nestedLink)
        let fifo = original.deletingLastPathComponent().appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        await #expect(throws: TransferError.unsafeFile) { try await source.prepare([original.deletingLastPathComponent()]) }
        try FileManager.default.removeItem(at: fifo)
        let upper = try f.write("input/Foo", Data([1])), lower = try f.write("other/foo", Data([2]))
        await #expect(throws: TransferError.nameConflict(first: upper.path, second: lower.path)) { try await source.prepare([upper,lower]) }
        #expect(try await source.list().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.storeURL.path).isEmpty)
        #expect(try Data(contentsOf: original) == Data([1,2,3]))
        await source.close()
    }
    @Test func quotasExclusiveLeaseAndFourReaderLimitAreEnforced() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let file = try f.write("file", Data(repeating: 1, count: 10))
        let store = try TransferSourceStore(directory: f.storeURL, quotaBytes: 21)
        #expect(throws: TransferError.alreadyOpen) { try TransferSourceStore(directory: f.storeURL) }
        let first = try await store.prepare([file]), second = try await store.prepare([file])
        await #expect(throws: TransferError.tooLarge) { try await store.prepare([file]) }
        #expect(try await store.list().count == 2)
        var tokens: [UUID] = []
        for _ in 0..<4 { tokens.append(try await store.beginRead(transferID: first.transferID, manifestHash: first.sha256, fileIndex: 0)) }
        await #expect(throws: TransferError.readerLimit) { try await store.beginRead(transferID: first.transferID, manifestHash: first.sha256, fileIndex: 0) }
        for token in tokens { await store.endRead(token) }
        await #expect(throws: TransferError.bindingMismatch) { try await store.beginRead(transferID: first.transferID, manifestHash: second.sha256, fileIndex: 0) }
        try await store.remove(second.transferID)
        _ = try await store.prepare([file])
        await store.close()
        await #expect(throws: TransferError.closed) { try await store.list() }
        let reopened = try TransferSourceStore(directory: f.storeURL, quotaBytes: 21); await reopened.close()
    }
    @Test func tamperedOrReplacedSnapshotCannotBeReadOrEscaped() async throws {
        for fault in ["bytes", "symlink", "hardlink", "live-change"] {
            let f = TransferFixture(); defer { f.remove() }
            let bytes = Data(repeating: 19, count: 50_000), original = try f.write("file", bytes)
            let source = try TransferSourceStore(directory: f.storeURL)
            let manifest = try await source.prepare([original])
            let payload = f.storeURL.appendingPathComponent(manifest.transferID.uuidString).appendingPathComponent("0.bin")
            var read: UUID?
            if fault == "live-change" { read = try await source.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 0) }
            if fault == "symlink" || fault == "hardlink" {
                try FileManager.default.removeItem(at: payload)
                if fault == "symlink" { try FileManager.default.createSymbolicLink(at: payload, withDestinationURL: original) }
                else { #expect(link(original.path, payload.path) == 0) }
            } else {
                let handle = try FileHandle(forWritingTo: payload)
                try handle.write(contentsOf: Data([88])); try handle.close()
            }
            if let read { await #expect(throws: TransferError.sourceChanged) { try await source.readChunk(read, chunkIndex: 0) } }
            else { await #expect(throws: (any Error).self) { try await source.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 0) } }
            #expect(try Data(contentsOf: original) == bytes)
            await source.close()
        }
    }
    @Test func startupClearsOnlyOwnedIncompleteFlatJobsAndRejectsSymlinkRoots() async throws {
        let f = TransferFixture(); defer { f.remove() }
        let original = try f.write("outside", Data([1,2,3]))
        let staging = f.storeURL.appendingPathComponent(".\(UUID()).preparing")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: staging.appendingPathComponent("payload"), withDestinationURL: original)
        let source = try TransferSourceStore(directory: f.storeURL)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(try Data(contentsOf: original) == Data([1,2,3]))
        await source.close()
        let alias = f.directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.storeURL)
        #expect(throws: TransferError.unsafeFile) { try TransferSourceStore(directory: alias) }
    }
}
