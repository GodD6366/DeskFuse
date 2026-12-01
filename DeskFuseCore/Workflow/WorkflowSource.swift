import CryptoKit
import Darwin
import Foundation

/// Hard bounds for ordinary files and folders. These follow the transfer
/// capacity, not the 128 MiB image limit.
public enum WorkflowFileRules {
    public static let maximumEntries = TransferManifest.maximumEntries
    public static let maximumTotalBytes = TransferManifest.maximumTotalBytes
    public static let maximumDepth = 64
    public static let copyBufferBytes = 1024 * 1024
}

/// Identity of one source entry as observed without following symbolic links.
/// The manifest compares these signatures before and after the private copy;
/// a replaced file has a different inode even when its bytes look identical.
public struct WorkflowSourceSignature: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let size: UInt64
    public let kind: UInt16
    public let owner: UInt32
    public let links: UInt16
    public let modifiedSeconds: Int64
    public let modifiedNanoseconds: Int64
    public let changedSeconds: Int64
    public let changedNanoseconds: Int64

    init(_ info: stat) {
        device = UInt64(bitPattern: Int64(info.st_dev))
        inode = UInt64(info.st_ino)
        size = UInt64(info.st_size)
        kind = UInt16(info.st_mode & S_IFMT)
        owner = info.st_uid
        links = info.st_nlink
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }

    var isFile: Bool { kind == UInt16(S_IFREG) }
    var isDirectory: Bool { kind == UInt16(S_IFDIR) }

    func encode(into writer: inout WorkflowCanonical.Writer) {
        writer.u64(device)
        writer.u64(inode)
        writer.u64(size)
        writer.u64(UInt64(kind))
        writer.u64(UInt64(owner))
        writer.u64(UInt64(links))
        writer.u64(UInt64(bitPattern: modifiedSeconds))
        writer.u64(UInt64(bitPattern: modifiedNanoseconds))
        writer.u64(UInt64(bitPattern: changedSeconds))
        writer.u64(UInt64(bitPattern: changedNanoseconds))
    }
}

public struct WorkflowSourceNode: Equatable, Sendable {
    /// Display name after Unicode normalization; this is the name used by
    /// rename, ZIP and result metadata.
    public let name: String
    /// Exact on-disk name. macOS may store decomposed UTF-8, so traversal and
    /// copying must use the bytes returned by `readdir`.
    public let diskName: String
    public let kind: TransferEntryKind
    public let byteCount: UInt64
    public let signature: WorkflowSourceSignature
    public let children: [WorkflowSourceNode]

    public var isImageCandidate: Bool {
        kind == .file && WorkflowNames.isImageExtension(name)
    }
}

/// Read-only snapshot of the selected files and folders. Capture never opens a
/// source for writing, never follows a symbolic link and rejects FIFOs, sockets
/// and device nodes instead of blocking or copying them.
public struct WorkflowSourceSnapshot: Equatable, Sendable {
    public let items: [WorkflowSourceNode]
    public let totalBytes: UInt64
    public let entryCount: Int
    public let digest: String

    public static func capture(_ urls: [URL]) throws -> WorkflowSourceSnapshot {
        guard !urls.isEmpty, urls.count <= WorkflowFileRules.maximumEntries else {
            throw WorkflowError.invalidSource
        }
        var total: UInt64 = 0
        var count = 0
        var items: [WorkflowSourceNode] = []
        for url in urls {
            guard url.isFileURL else { throw WorkflowError.invalidSource }
            let rawName = url.lastPathComponent
            guard WorkflowNames.isSafeComponent(rawName) else { throw WorkflowError.unsafeFileName }
            let descriptor = open(
                url.path,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
            guard descriptor >= 0 else { throw WorkflowError.invalidSource }
            defer { Darwin.close(descriptor) }
            items.append(
                try scan(
                    descriptor: descriptor,
                    diskName: rawName,
                    depth: 1,
                    total: &total,
                    count: &count
                )
            )
        }
        let digest = digest(of: items)
        return WorkflowSourceSnapshot(
            items: items,
            totalBytes: total,
            entryCount: count,
            digest: digest
        )
    }

    /// Re-captures the user selection. Any added, removed, replaced, renamed or
    /// touched entry changes the digest and fails the run.
    public func verify(_ urls: [URL]) throws {
        let current = try Self.capture(urls)
        guard current.digest == digest,
              current.entryCount == entryCount,
              current.totalBytes == totalBytes else {
            throw WorkflowError.sourceChanged
        }
    }

    static func digest(of items: [WorkflowSourceNode]) -> String {
        var writer = WorkflowCanonical.Writer()
        writer.string("deskfuse-workflow-source-v1")
        writer.u32(UInt32(items.count))
        for item in items { encode(item, into: &writer) }
        return WorkflowCanonical.sha256Hex(writer.data)
    }

    private static func encode(
        _ node: WorkflowSourceNode,
        into writer: inout WorkflowCanonical.Writer
    ) {
        writer.string(node.name)
        writer.string(node.diskName)
        writer.u8(node.kind.rawValue)
        writer.u64(node.byteCount)
        node.signature.encode(into: &writer)
        writer.u32(UInt32(node.children.count))
        for child in node.children { encode(child, into: &writer) }
    }

    private static func scan(
        descriptor: Int32,
        diskName: String,
        depth: Int,
        total: inout UInt64,
        count: inout Int
    ) throws -> WorkflowSourceNode {
        guard depth <= WorkflowFileRules.maximumDepth else { throw WorkflowError.invalidSource }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw WorkflowError.invalidSource }
        let signature = WorkflowSourceSignature(info)
        let name = WorkflowNames.normalized(diskName)
        guard WorkflowNames.isSafeComponent(name) else { throw WorkflowError.unsafeFileName }

        guard count < WorkflowFileRules.maximumEntries else { throw WorkflowError.capacityExceeded }
        count += 1

        if signature.isFile {
            let size = UInt64(info.st_size)
            guard size <= WorkflowFileRules.maximumTotalBytes - total else {
                throw WorkflowError.fileTooLarge
            }
            total += size
            return WorkflowSourceNode(
                name: name,
                diskName: diskName,
                kind: .file,
                byteCount: size,
                signature: signature,
                children: []
            )
        }

        guard signature.isDirectory else { throw WorkflowError.invalidSource }
        guard let children = try directoryChildren(
            descriptor: descriptor,
            depth: depth,
            total: &total,
            count: &count
        ) else {
            throw WorkflowError.invalidSource
        }
        return WorkflowSourceNode(
            name: name,
            diskName: diskName,
            kind: .directory,
            byteCount: 0,
            signature: signature,
            children: children
        )
    }

    private static func directoryChildren(
        descriptor: Int32,
        depth: Int,
        total: inout UInt64,
        count: inout Int
    ) throws -> [WorkflowSourceNode]? {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { return nil }
        guard let directory = fdopendir(duplicate) else {
            Darwin.close(duplicate)
            return nil
        }
        defer { closedir(directory) }
        rewinddir(directory)

        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { return nil }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { $0.prefix(length) }
            guard let name = String(bytes: bytes, encoding: .utf8) else { return nil }
            if name == "." || name == ".." { continue }
            guard names.count < WorkflowFileRules.maximumEntries else {
                throw WorkflowError.capacityExceeded
            }
            names.append(name)
        }
        names.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }

        var children: [WorkflowSourceNode] = []
        children.reserveCapacity(names.count)
        for name in names {
            let child = openat(
                descriptor,
                name,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
            guard child >= 0 else { throw WorkflowError.invalidSource }
            do {
                children.append(
                    try scan(
                        descriptor: child,
                        diskName: name,
                        depth: depth + 1,
                        total: &total,
                        count: &count
                    )
                )
            } catch {
                Darwin.close(child)
                throw error
            }
            Darwin.close(child)
        }
        return children
    }
}
