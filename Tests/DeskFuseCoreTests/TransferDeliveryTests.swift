import CryptoKit
import Foundation
import Testing
@testable import DeskFuseCore

@Suite
struct TransferDeliveryTests {
    @Test func clipboardSnapshotContainsRelativePathsAndImmutableHashes() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("private-source", isDirectory: true)
        let document = source.appendingPathComponent("note.txt")
        let original = Data("before".utf8)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try original.write(to: document)
        let store = try TransferSourceStore(directory: root.appendingPathComponent("cache"))
        let manifest = try await store.prepareClipboard([source])
        try Data("after".utf8).write(to: document)
        let wire = try TransferControlMessage.clipboardOffer(manifest).encoded()
        #expect(try TransferControlMessage.decode(wire) == .clipboardOffer(manifest))
        #expect(!String(decoding: wire, as: UTF8.self).contains(root.lastPathComponent))
        #expect(manifest.entries.map(\.path) == ["private-source", "private-source/note.txt"])
        #expect(manifest.entries[1].sha256 == Data(SHA256.hash(data: original)))
        let reader = try await store.beginRead(transferID: manifest.transferID, manifestHash: manifest.sha256, fileIndex: 1)
        #expect(try await store.readChunk(reader, chunkIndex: 0) == original)
        await store.close()
    }

    @Test func deliveryDoesNotOverwriteAndUsesNumberedCopies() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let original = Data("existing file".utf8)
        let bytes = Data("transferred file".utf8)
        for name in ["note.txt", "note 副本.txt"] { try original.write(to: destination.appendingPathComponent(name)) }
        let peer = try DeviceID(spkiSHA256: Array(repeating: 42, count: 32))
        let manifest = try TransferManifest(entries: [file("note.txt", bytes: bytes)])
        let receiver = try TransferReceiveStore(directory: root.appendingPathComponent("cache"))
        _ = try await receiver.admit(manifest, source: peer)
        _ = try await receiver.appendChunk(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256,
                                           fileIndex: 0, chunkIndex: 0, bytes: bytes)
        let target = try TransferDeliveryTarget(destination, for: manifest)
        try await receiver.deliver(transferID: manifest.transferID, source: peer, manifestHash: manifest.sha256, to: target)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: destination.path)) == ["note.txt", "note 副本.txt", "note 副本 2.txt"])
        #expect(try Data(contentsOf: destination.appendingPathComponent("note.txt")) == original)
        #expect(try Data(contentsOf: destination.appendingPathComponent("note 副本.txt")) == original)
        #expect(try Data(contentsOf: destination.appendingPathComponent("note 副本 2.txt")) == bytes)
        await receiver.close()
    }

    @Test(arguments: [false, true])
    func deliveryFailureOrCancellationLeavesNoPartialFiles(cancel: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let payload = root.appendingPathComponent("payload")
        try Data("data".utf8).write(to: payload)
        let manifest = try TransferManifest(entries: [file("first", bytes: Data("data".utf8)), file("second", bytes: Data("bad!".utf8))])
        let target = try TransferDeliveryTarget(destination, for: manifest)
        let task = Task.detached {
            try TransferDelivery.write(manifest, to: target) { index, _ in
                if index == 1, cancel { withUnsafeCurrentTask { $0?.cancel() } }
                return try FileHandle(forReadingFrom: payload)
            }
        }
        if cancel { await #expect(throws: CancellationError.self) { try await task.value } }
        else { await #expect(throws: TransferError.integrityFailure) { try await task.value } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func replacingTheFinderFolderDuringDownloadCannotRedirectDelivery() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let previous = root.appendingPathComponent("previous", isDirectory: true)
        let manifest = try TransferManifest(entries: [TransferEntry(path: "folder", kind: .directory)])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let target = try TransferDeliveryTarget(destination, for: manifest)
        try FileManager.default.moveItem(at: destination, to: previous)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(throws: TransferError.unsafeFile) { try TransferDelivery.write(manifest, to: target) { _, _ in throw TransferError.unsafeFile } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: previous.path).isEmpty)
    }

    private func file(_ name: String, bytes: Data) throws -> TransferEntry {
        try TransferEntry(path: name, kind: .file, byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-finder-paste-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}
