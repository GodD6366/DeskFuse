import CryptoKit
import Darwin
import Foundation

public struct TransferDeliveryTarget: Sendable {
    fileprivate let url: URL
    fileprivate let device: dev_t
    fileprivate let inode: ino_t

    public init(_ url: URL, for manifest: TransferManifest) throws {
        let target = try TransferDelivery.directory(at: url)
        let identity = try TransferFileSignature(target.descriptor)
        try target.requireAvailable(manifest.totalBytes + UInt64(manifest.entries.count) * 8192)
        self.url = url; device = identity.device; inode = identity.inode
    }
}

/// A receipt for a single newly published file, including any local collision suffix.
/// It is valid only while the exact non-executable file is still at that path.
public struct DeliveredTransferFile: Sendable {
    fileprivate let url: URL
    fileprivate let device: dev_t
    fileprivate let inode: ino_t

    public var currentURL: URL? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_ino == inode,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0,
              info.st_nlink == 1, info.st_uid == geteuid() else { return nil }
        return url
    }
}

enum TransferDelivery {
    static func write(_ manifest: TransferManifest, to destination: TransferDeliveryTarget,
                      open: (Int, [String]) throws -> FileHandle) throws -> DeliveredTransferFile? {
        try Task.checkCancellation()
        let target = try directory(at: destination.url)
        let current = try TransferFileSignature(target.descriptor)
        guard current.device == destination.device, current.inode == destination.inode else { throw TransferError.unsafeFile }
        try target.requireAvailable(manifest.totalBytes + UInt64(manifest.entries.count) * 8192)
        let stagingName = ".deskfuse-paste-\(UUID())"
        let staging = try target.child(stagingName, create: true)
        let stagingInode = try TransferFileSignature(staging.descriptor).inode
        var committed: [(original: String, destination: String, inode: ino_t)] = []
        defer {
            if (try? identity(stagingName, in: target)) == stagingInode {
                var remaining = TransferManifest.maximumEntries + 1
                try? target.removeTree(stagingName, remaining: &remaining)
            }
        }
        for (index, entry) in manifest.entries.enumerated() {
            try Task.checkCancellation()
            let parts = entry.path.split(separator: "/").map(String.init)
            guard let name = parts.last else { throw TransferError.invalidPath }
            let parent = try parts.dropLast().reduce(staging) { try $0.child($1) }
            if entry.kind == .directory { _ = try parent.child(name, create: true) }
            else {
                let input = try open(index, parts)
                defer { try? input.close() }
                let output = try parent.createFile(name)
                defer { try? output.close() }
                try copy(input, to: output, verifying: entry)
            }
        }
        try Task.checkCancellation()
        guard try target.matches(destination.url) else { throw TransferError.unsafeFile }
        do {
            for entry in manifest.entries where !entry.path.contains("/") {
                try Task.checkCancellation()
                let inode = try Self.identity(entry.path, in: staging)
                let name = try publish(entry, from: staging, to: target)
                committed.append((entry.path, name, inode))
            }
        } catch {
            for entry in committed.reversed() where (try? Self.identity(entry.destination, in: target)) == entry.inode {
                _ = try? target.moveWithoutReplacing(entry.destination, to: staging, name: entry.original)
            }
            throw error
        }
        guard manifest.entries.count == 1, manifest.entries[0].kind == .file,
              let file = committed.first else { return nil }
        return DeliveredTransferFile(url: destination.url.appendingPathComponent(file.destination, isDirectory: false),
                                     device: destination.device, inode: file.inode)
    }

    fileprivate static func directory(at url: URL) throws -> TransferDirectory {
        guard url.isFileURL else { throw TransferError.unsafeFile }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try TransferDirectory(taking: descriptor, privateOnly: false)
    }

    private static func copy(_ input: FileHandle, to output: FileHandle, verifying entry: TransferEntry) throws {
        let before = try TransferFileSignature(input.fileDescriptor)
        guard before.kind == S_IFREG, before.size == entry.byteCount else { throw TransferError.integrityFailure }
        var hash = SHA256(), copied: UInt64 = 0
        while let bytes = try input.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            guard UInt64(bytes.count) <= entry.byteCount - copied else { throw TransferError.integrityFailure }
            try output.write(contentsOf: bytes)
            hash.update(data: bytes); copied += UInt64(bytes.count)
        }
        guard copied == entry.byteCount, Data(hash.finalize()) == entry.sha256,
              try TransferFileSignature(input.fileDescriptor) == before else { throw TransferError.integrityFailure }
        try output.synchronize()
    }

    private static func identity(_ name: String, in directory: TransferDirectory) throws -> ino_t {
        var info = stat()
        guard fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw TransferError.unsafeFile }
        return info.st_ino
    }

    private static func publish(_ entry: TransferEntry, from staging: TransferDirectory, to target: TransferDirectory) throws -> String {
        if try staging.moveWithoutReplacing(entry.path, to: target, name: entry.path) { return entry.path }
        let fileExtension = entry.kind == .file ? (entry.path as NSString).pathExtension : ""
        let stem = fileExtension.isEmpty ? entry.path : (entry.path as NSString).deletingPathExtension
        for number in 1...10_000 {
            let suffix = number == 1 ? " 副本" : " 副本 \(number)"
            let ext = fileExtension.isEmpty ? "" : "." + fileExtension
            var prefix = stem
            var postfix = suffix + ext
            if postfix.utf8.count >= 255 { postfix = suffix }
            while prefix.utf8.count + postfix.utf8.count > 255, !prefix.isEmpty { prefix.removeLast() }
            let name = prefix + postfix
            if try staging.moveWithoutReplacing(entry.path, to: target, name: name) { return name }
        }
        throw TransferError.nameConflict(first: entry.path, second: entry.path)
    }
}
