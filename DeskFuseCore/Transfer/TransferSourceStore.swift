import CryptoKit
import Darwin
import Foundation

/// Private immutable copies, never remote source paths or lazy reads from the
/// user's changing files. Snapshot completion precedes every network Offer.
/// A caller still needs per-main/peer authorization before exposing read tokens.
public actor TransferSourceStore {
    public static let maximumJobs = 8
    public static let maximumReaders = 4
    public static let defaultRootLimit = 16
    private let root: TransferDirectory
    private let quotaBytes: UInt64
    private var manifests: [UUID: TransferManifest]
    private var verifiedSignatures: [UUID: [Int: TransferFileSignature]] = [:]
    private var clipboardOrder: [UUID] = []
    private var readers: [UUID: SourceReader] = [:]
    private var closed = false
    public init(directory: URL, quotaBytes: UInt64 = 1_073_741_824, discardPreviousSnapshots: Bool = false) throws {
        guard quotaBytes > 0, quotaBytes <= TransferManifest.maximumTotalBytes else { throw TransferError.tooLarge }
        let root = try TransferDirectory(localURL: directory)
        try root.lease()
        var manifests: [UUID: TransferManifest] = [:], bytes: UInt64 = 0
        for name in try root.names(limit: Self.maximumJobs + 128) {
            if name.hasPrefix("."), name.hasSuffix(".preparing"), UUID(uuidString: String(name.dropFirst().dropLast(10))) != nil {
                try root.removeFlatDirectory(name); continue
            }
            guard let id = UUID(uuidString: name), name == id.uuidString, manifests.count < Self.maximumJobs else { throw TransferError.unsafeFile }
            if discardPreviousSnapshots { try root.removeFlatDirectory(name); continue }
            let job = try root.child(name)
            let manifest = try TransferManifest.decode(job.read("manifest.json", maximum: TransferManifest.maximumEncodedBytes))
            guard manifest.transferID == id, manifest.totalBytes <= quotaBytes - bytes else { throw TransferError.tooLarge }
            let expected = Set(manifest.entries.indices.filter { manifest.entries[$0].kind == .file }.map { "\($0).bin" } + ["manifest.json"])
            guard Set(try job.names(limit: TransferManifest.maximumEntries + 1)) == expected else { throw TransferError.unsafeFile }
            manifests[id] = manifest; bytes += manifest.totalBytes
        }
        self.root = root; self.quotaBytes = quotaBytes; self.manifests = manifests
    }
    public func list() throws -> [TransferManifest] { try live(); return manifests.values.sorted { $0.transferID.uuidString < $1.transferID.uuidString } }
    public func prepareClipboard(_ sources: [URL], chunkBytes: Int = TransferManifest.chunkBytes) throws -> TransferManifest {
        while true {
            do {
                let manifest = try prepare(sources, chunkBytes: chunkBytes)
                clipboardOrder.append(manifest.transferID)
                return manifest
            } catch TransferError.tooLarge {
                guard let index = clipboardOrder.firstIndex(where: { id in !readers.values.contains { $0.transferID == id } }) else {
                    throw TransferError.tooLarge
                }
                try remove(clipboardOrder[index])
                clipboardOrder.remove(at: index)
            }
        }
    }
    public func prepare(_ sources: [URL], chunkBytes: Int = TransferManifest.chunkBytes,
                        rootLimit: Int = TransferSourceStore.defaultRootLimit) throws -> TransferManifest {
        try live(); try Task.checkCancellation()
        guard !sources.isEmpty, sources.count <= min(rootLimit, TransferManifest.maximumEntries),
              manifests.count < Self.maximumJobs else { throw TransferError.tooLarge }
        var names: [String: URL] = [:]
        for source in sources {
            guard source.isFileURL else { throw TransferError.unsafeFile }
            let name = source.lastPathComponent.precomposedStringWithCanonicalMapping
            try TransferPath.validate(name)
            if let first = names.updateValue(source, forKey: TransferPath.collisionKey(name)) {
                throw TransferError.nameConflict(first: first.path, second: source.path)
            }
        }
        let used = manifests.values.reduce(UInt64(0)) { $0 + $1.totalBytes }
        let id = UUID(), staging = ".\(id).preparing"
        let job = try root.child(staging, create: true)
        var entries: [TransferEntry] = [], payloads: [String: String] = [:], total: UInt64 = 0
        var renamed = false
        do {
            for source in sources {
                let name = source.lastPathComponent.precomposedStringWithCanonicalMapping
                let fd = try Self.openSource(source.path)
                defer { Darwin.close(fd) }
                try copy(descriptor: fd, relative: name, job: job, entries: &entries, payloads: &payloads, total: &total, remainingQuota: quotaBytes - used)
            }
            let manifest = try TransferManifest(transferID: id, entries: entries, chunkBytes: chunkBytes)
            var preparedSignatures: [Int: TransferFileSignature] = [:]
            for (index, entry) in manifest.entries.enumerated() where entry.kind == .file {
                guard let name = payloads[entry.path] else { throw TransferError.invalidManifest }
                try job.move(name, to: job, name: "\(index).bin")
                if let fh = try? job.openFile("\(index).bin") {
                    if let sig = try? TransferFileSignature(fh.fileDescriptor) {
                        preparedSignatures[index] = sig
                    }
                    try? fh.close()
                }
            }
            try job.write("manifest.json", data: manifest.encoded()); try job.synchronize()
            try root.move(staging, to: root, name: id.uuidString); renamed = true
            try root.synchronize()
            manifests[id] = manifest
            if !preparedSignatures.isEmpty {
                verifiedSignatures[id] = preparedSignatures
            }
            return manifest
        } catch {
            // If directory sync failed after rename, leave a diagnostic/recoverable
            // complete snapshot on disk; no manifest was announced to the caller.
            if renamed { closed = true; root.close() }
            else {
                do { try root.removeFlatDirectory(staging) }
                catch { closed = true; root.close() }
            }
            throw error
        }
    }
    public func beginRead(transferID: UUID, manifestHash: Data, fileIndex: Int) throws -> UUID {
        try live(); try Task.checkCancellation()
        guard readers.count < Self.maximumReaders else { throw TransferError.readerLimit }
        guard let manifest = manifests[transferID] else { throw TransferError.missingTransfer }
        guard manifest.sha256 == manifestHash else { throw TransferError.bindingMismatch }
        guard manifest.entries.indices.contains(fileIndex), manifest.entries[fileIndex].kind == .file else { throw TransferError.missingFile }
        let metadata = manifest.entries[fileIndex]
        let directory = try root.child(transferID.uuidString), handle = try directory.openFile("\(fileIndex).bin")
        do {
            let signature = try TransferFileSignature(handle.fileDescriptor)
            guard signature.size == metadata.byteCount else { throw TransferError.sourceChanged }
            if verifiedSignatures[transferID]?[fileIndex] != signature {
                var hasher = SHA256(), size: UInt64 = 0
                while let bytes = try handle.read(upToCount: 256 * 1024), !bytes.isEmpty {
                    try Task.checkCancellation()
                    guard UInt64(bytes.count) <= metadata.byteCount - size else { throw TransferError.sourceChanged }
                    hasher.update(data: bytes); size += UInt64(bytes.count)
                }
                guard size == metadata.byteCount, Data(hasher.finalize()) == metadata.sha256,
                      try TransferFileSignature(handle.fileDescriptor) == signature else { throw TransferError.sourceChanged }
                try handle.seek(toOffset: 0)
                verifiedSignatures[transferID, default: [:]][fileIndex] = signature
            }
            let token = UUID()
            readers[token] = SourceReader(transferID: transferID, manifest: manifest, fileIndex: fileIndex, handle: handle, signature: signature)
            return token
        } catch { try? handle.close(); throw error }
    }
    /// Random aligned chunks support a later persisted receiver bitmap. The
    /// immutable manifest/hash and source file identity are checked separately.
    public func readChunk(_ token: UUID, chunkIndex: UInt64) throws -> Data {
        try live(); try Task.checkCancellation()
        guard let reader = readers[token] else { throw TransferError.missingFile }
        do {
            let count = try reader.manifest.chunkLength(fileIndex: reader.fileIndex, chunkIndex: chunkIndex)
            let targetOffset = chunkIndex * UInt64(reader.manifest.chunkBytes)
            if reader.nextOffset != targetOffset {
                try reader.handle.seek(toOffset: targetOffset)
            }
            let data = try reader.handle.read(upToCount: count) ?? Data()
            guard data.count == count, try TransferFileSignature(reader.handle.fileDescriptor) == reader.signature else { throw TransferError.sourceChanged }
            reader.nextOffset = targetOffset + UInt64(count)
            return data
        } catch { readers.removeValue(forKey: token)?.close(); throw error }
    }
    public func endRead(_ token: UUID) { readers.removeValue(forKey: token)?.close() }
    public func remove(_ transferID: UUID) throws {
        try live()
        guard manifests[transferID] != nil else { throw TransferError.missingTransfer }
        guard !readers.values.contains(where: { $0.transferID == transferID }) else { throw TransferError.inUse }
        try root.removeFlatDirectory(transferID.uuidString)
        manifests.removeValue(forKey: transferID)
        verifiedSignatures.removeValue(forKey: transferID)
        try root.synchronize()
    }
    public func close() {
        guard !closed else { return }; closed = true
        for reader in readers.values { reader.close() }; readers.removeAll()
        root.close()
    }
    /// Check only the selected roots before handing the pointer to the peer.
    /// macOS may ask the user for access here, while the original drag is local.
    package static func checkDragAccess(_ urls: [URL]) throws {
        for url in urls {
            try Task.checkCancellation()
            let descriptor = try openSource(url.path)
            Darwin.close(descriptor)
        }
    }

    private static func openSource(_ path: String, relativeTo parent: Int32? = nil) throws -> Int32 {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let descriptor = parent.map { openat($0, path, flags) } ?? open(path, flags)
        if descriptor >= 0 { return descriptor }
        switch errno {
        case EACCES: throw POSIXError(.EACCES)
        case EPERM: throw POSIXError(.EPERM)
        default: throw TransferError.unsafeFile
        }
    }

    private func live() throws { guard !closed else { throw TransferError.closed } }
    private func copy(descriptor: Int32, relative: String, job: TransferDirectory, entries: inout [TransferEntry], payloads: inout [String: String], total: inout UInt64, remainingQuota: UInt64) throws {
        try Task.checkCancellation(); try TransferPath.validate(relative)
        guard entries.count < TransferManifest.maximumEntries else { throw TransferError.tooLarge }
        let before = try TransferFileSignature(descriptor)
        switch before.kind {
        case S_IFDIR:
            let storage = try TransferFileSignature(root.descriptor)
            guard before.device != storage.device || before.inode != storage.inode else { throw TransferError.unsafeFile }
            entries.append(try TransferEntry(path: relative, kind: .directory))
            let directory = try TransferDirectory(taking: dup(descriptor), privateOnly: false)
            // Reserve a slot for Finder metadata. An explicitly chosen root
            // or a folder with this name is still transferred normally.
            for name in try directory.names(limit: TransferManifest.maximumEntries - entries.count + 1) {
                let child = try Self.openSource(name, relativeTo: descriptor)
                defer { Darwin.close(child) }
                if name == ".DS_Store", try TransferFileSignature(child).kind == S_IFREG { continue }
                try copy(descriptor: child, relative: relative + "/" + name.precomposedStringWithCanonicalMapping,
                         job: job, entries: &entries, payloads: &payloads, total: &total, remainingQuota: remainingQuota)
            }
        case S_IFREG:
            let size = UInt64(before.size)
            guard size <= remainingQuota - total else { throw TransferError.tooLarge }
            try root.requireAvailable(size + UInt64(TransferManifest.maximumEncodedBytes))
            let name = UUID().uuidString, output = try job.createFile(name)
            let inputFD = dup(descriptor)
            guard inputFD >= 0 else { try? output.close(); throw TransferError.unsafeFile }
            let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
            defer { try? input.close(); try? output.close() }
            var received: UInt64 = 0, hasher = SHA256()
            while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                guard UInt64(data.count) <= size - received else { throw TransferError.sourceChanged }
                try output.write(contentsOf: data); hasher.update(data: data); received += UInt64(data.count)
            }
            guard received == size else { throw TransferError.sourceChanged }
            try output.synchronize(); try output.close()
            entries.append(try TransferEntry(path: relative, kind: .file, byteCount: size, sha256: Data(hasher.finalize())))
            guard payloads.updateValue(name, forKey: relative) == nil else { throw TransferError.nameConflict(first: relative, second: relative) }
            total += size
        default: throw TransferError.unsafeFile // symlinks, devices, FIFOs and sockets never become payloads.
        }
        guard try TransferFileSignature(descriptor) == before else { throw TransferError.sourceChanged }
    }
}
private final class SourceReader {
    let transferID: UUID
    let manifest: TransferManifest
    let fileIndex: Int
    let handle: FileHandle
    let signature: TransferFileSignature
    var nextOffset: UInt64 = 0
    init(transferID: UUID, manifest: TransferManifest, fileIndex: Int, handle: FileHandle, signature: TransferFileSignature) {
        self.transferID = transferID; self.manifest = manifest; self.fileIndex = fileIndex; self.handle = handle; self.signature = signature
    }
    func close() { try? handle.close() }
    deinit { close() }
}
