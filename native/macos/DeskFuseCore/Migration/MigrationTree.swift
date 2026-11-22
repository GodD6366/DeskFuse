import CryptoKit
import Darwin
import Foundation

public enum MigrationArtifactKind: String, Codable, Sendable {
    case file
    case directory
    case sqliteDatabase

    var objectKind: MigrationObjectKind {
        switch self {
        case .directory: .directory
        case .file, .sqliteDatabase: .file
        }
    }
}

enum MigrationObjectKind: Sendable {
    case file
    case directory
}

/// Descriptor-relative tree operations.  No source path is ever written to, and
/// every entry is checked with `lstat`/`fstatat` and `O_NOFOLLOW` so a symlink or
/// device node cannot redirect a copy or hash.
enum MigrationTree {
    struct Limits: Sendable {
        var maximumEntries = 200_000
        var maximumDepth = 64
        var maximumPathBytes = 4096
        var bufferBytes = 1 << 20
    }

    struct Summary: Sendable {
        let kind: MigrationObjectKind
        var byteCount: UInt64
        var fileCount: UInt64
        var directoryCount: UInt64

        var digestPlaceholder: MigrationDigest {
            MigrationDigest(
                sha256: String(repeating: "0", count: 64),
                byteCount: byteCount,
                fileCount: fileCount,
                directoryCount: directoryCount
            )
        }
    }

    static func inspect(
        url: URL, kind: MigrationObjectKind, limits: Limits = Limits()
    ) throws -> Summary {
        switch kind {
        case .file:
            let opened = try MigrationFS.openSourceFile(url)
            defer { close(opened.fd) }
            return Summary(
                kind: .file,
                byteCount: UInt64(opened.signature.size),
                fileCount: 1,
                directoryCount: 0
            )
        case .directory:
            let opened = try MigrationFS.openSourceDirectory(url)
            defer { close(opened.fd) }
            var remaining = limits.maximumEntries
            var summary = Summary(kind: .directory, byteCount: 0, fileCount: 0, directoryCount: 0)
            try scanDirectoryContents(
                descriptor: opened.fd,
                depth: 1,
                remaining: &remaining,
                limits: limits,
                summary: &summary
            )
            return summary
        }
    }

    static func digest(
        url: URL, kind: MigrationObjectKind, privateOnly: Bool, limits: Limits = Limits()
    ) throws -> MigrationDigest {
        switch kind {
        case .file:
            let opened = privateOnly
                ? try MigrationFS.openPrivateFile(url)
                : try MigrationFS.openSourceFile(url)
            defer { close(opened.fd) }
            let hashed = try hashFile(descriptor: opened.fd, signature: opened.signature, limits: limits)
            return .file(sha256: hashed.sha256, byteCount: hashed.byteCount)
        case .directory:
            let opened = privateOnly
                ? try MigrationFS.openPrivateDirectory(url)
                : try MigrationFS.openSourceDirectory(url)
            defer { close(opened.fd) }
            var builder = MigrationDigestBuilder()
            var remaining = limits.maximumEntries
            try digestDirectoryContents(
                descriptor: opened.fd,
                prefix: "",
                depth: 1,
                remaining: &remaining,
                privateOnly: privateOnly,
                limits: limits,
                builder: &builder
            )
            return builder.finalize()
        }
    }

    /// Digest one entry below an already opened, verified directory.  Restore
    /// code uses this instead of a URL so no ancestor component can be swapped
    /// for a symlink between the manifest check and the read.
    static func digest(
        at parent: TransferDirectory,
        name: String,
        kind: MigrationObjectKind,
        privateOnly: Bool,
        limits: Limits = Limits()
    ) throws -> MigrationDigest {
        switch kind {
        case .file:
            let opened = try MigrationFS.openVerifiedFileAt(
                parent.descriptor, name: name, privateOnly: privateOnly
            )
            defer { close(opened.fd) }
            let hashed = try hashFile(descriptor: opened.fd, signature: opened.signature, limits: limits)
            return .file(sha256: hashed.sha256, byteCount: hashed.byteCount)
        case .directory:
            let opened = try MigrationFS.openVerifiedDirectoryAt(
                parent.descriptor, name: name, privateOnly: privateOnly
            )
            defer { close(opened.fd) }
            var builder = MigrationDigestBuilder()
            var remaining = limits.maximumEntries
            try digestDirectoryContents(
                descriptor: opened.fd,
                prefix: "",
                depth: 1,
                remaining: &remaining,
                privateOnly: privateOnly,
                limits: limits,
                builder: &builder
            )
            return builder.finalize()
        }
    }

    /// Copies one object into `destination` under `name`.  A file becomes one
    /// 0400 file and a directory becomes a 0500/0700 tree, depending on the
    /// caller's modes.
    static func copyObject(
        from url: URL,
        kind: MigrationObjectKind,
        into destination: TransferDirectory,
        name: String,
        fileMode: mode_t,
        directoryMode: mode_t,
        limits: Limits = Limits()
    ) throws -> MigrationDigest {
        switch kind {
        case .file:
            let opened = try MigrationFS.openSourceFile(url)
            defer { close(opened.fd) }
            return try copyFile(
                sourceDescriptor: opened.fd,
                signature: opened.signature,
                sourcePath: url.path,
                into: destination,
                name: name,
                fileMode: fileMode,
                limits: limits
            )
        case .directory:
            let opened = try MigrationFS.openSourceDirectory(url)
            defer { close(opened.fd) }
            let child = try destination.child(name, create: true)
            defer { child.close() }
            var builder = MigrationDigestBuilder()
            var remaining = limits.maximumEntries
            try copyDirectoryContents(
                sourceDescriptor: opened.fd,
                destination: child,
                prefix: "",
                depth: 1,
                remaining: &remaining,
                fileMode: fileMode,
                directoryMode: directoryMode,
                sourcePrivateOnly: false,
                limits: limits,
                builder: &builder
            )
            guard fchmod(child.descriptor, directoryMode) == 0 else {
                throw MigrationError.io(operation: "fchmod directory", code: errno)
            }
            guard fsync(child.descriptor) == 0 else {
                throw MigrationError.io(operation: "fsync directory", code: errno)
            }
            return builder.finalize()
        }
    }

    /// Hashes an already opened and verified file in bounded chunks.
    static func digestVerifiedFile(
        descriptor: Int32,
        signature: MigrationFileSignature,
        limits: Limits = Limits()
    ) throws -> MigrationDigest {
        let hashed = try hashFile(
            descriptor: descriptor, signature: signature, limits: limits
        )
        return .file(sha256: hashed.sha256, byteCount: hashed.byteCount)
    }

    /// Streams an already opened and verified file into a private destination.
    /// The size and metadata are checked again after the copy, so a file that
    /// changes mid-read is rejected rather than published.
    static func copyVerifiedFile(
        descriptor: Int32,
        signature: MigrationFileSignature,
        sourcePath: String,
        into destination: TransferDirectory,
        name: String,
        fileMode: mode_t,
        limits: Limits = Limits()
    ) throws -> MigrationDigest {
        try copyFile(
            sourceDescriptor: descriptor,
            signature: signature,
            sourcePath: sourcePath,
            into: destination,
            name: name,
            fileMode: fileMode,
            limits: limits
        )
    }

    /// Copies an object out of the protected backup.  Every source lookup is
    /// descriptor-relative, so a manifest object name can only select a direct
    /// child of the already verified backup entry.
    static func copyObject(
        from sourceParent: TransferDirectory,
        name sourceName: String,
        kind: MigrationObjectKind,
        into destination: TransferDirectory,
        name destinationName: String,
        fileMode: mode_t,
        directoryMode: mode_t,
        sourcePrivateOnly: Bool = true,
        limits: Limits = Limits()
    ) throws -> MigrationDigest {
        switch kind {
        case .file:
            let opened = try MigrationFS.openVerifiedFileAt(
                sourceParent.descriptor, name: sourceName, privateOnly: sourcePrivateOnly
            )
            defer { close(opened.fd) }
            return try copyFile(
                sourceDescriptor: opened.fd,
                signature: opened.signature,
                sourcePath: sourceName,
                into: destination,
                name: destinationName,
                fileMode: fileMode,
                limits: limits
            )
        case .directory:
            let opened = try MigrationFS.openVerifiedDirectoryAt(
                sourceParent.descriptor, name: sourceName, privateOnly: sourcePrivateOnly
            )
            defer { close(opened.fd) }
            let child = try destination.child(destinationName, create: true)
            defer { child.close() }
            var builder = MigrationDigestBuilder()
            var remaining = limits.maximumEntries
            try copyDirectoryContents(
                sourceDescriptor: opened.fd,
                destination: child,
                prefix: "",
                depth: 1,
                remaining: &remaining,
                fileMode: fileMode,
                directoryMode: directoryMode,
                sourcePrivateOnly: sourcePrivateOnly,
                limits: limits,
                builder: &builder
            )
            guard fchmod(child.descriptor, directoryMode) == 0 else {
                throw MigrationError.io(operation: "fchmod directory", code: errno)
            }
            guard fsync(child.descriptor) == 0 else {
                throw MigrationError.io(operation: "fsync directory", code: errno)
            }
            return builder.finalize()
        }
    }

    /// Reopens a tool-owned tree with owner write permission so a failed backup
    /// or staging attempt can be removed.  It never follows a symlink.
    static func makeOwnerWritable(url: URL, privateOnly: Bool = true) throws {
        if let info = try MigrationFS.lstat(url) {
            if info.st_mode & S_IFMT == S_IFREG {
                let opened = privateOnly
                    ? try MigrationFS.openPrivateFile(url)
                    : try MigrationFS.openSourceFile(url)
                defer { close(opened.fd) }
                guard fchmod(opened.fd, 0o600) == 0 else {
                    throw MigrationError.io(operation: "fchmod file", code: errno)
                }
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw MigrationError.unexpectedFileType(url.path)
            }
            let opened = privateOnly
                ? try MigrationFS.openPrivateDirectory(url)
                : try MigrationFS.openSourceDirectory(url)
            defer { close(opened.fd) }
            for name in try MigrationFS.names(fd: opened.fd, limit: 200_000) {
                let childURL = url.appendingPathComponent(name)
                try makeOwnerWritable(url: childURL, privateOnly: privateOnly)
            }
            guard fchmod(opened.fd, 0o700) == 0 else {
                throw MigrationError.io(operation: "fchmod directory", code: errno)
            }
            return
        }
        throw MigrationError.invalidPath("tool-owned tree is missing: \(url.path)")
    }

    private static func scanDirectoryContents(
        descriptor: Int32,
        depth: Int,
        remaining: inout Int,
        limits: Limits,
        summary: inout Summary
    ) throws {
        guard depth <= limits.maximumDepth else {
            throw MigrationError.invalidArgument("directory tree is deeper than \(limits.maximumDepth)")
        }
        for name in try MigrationFS.names(fd: descriptor, limit: remaining) {
            try validateName(name)
            guard remaining > 0 else {
                throw MigrationError.invalidArgument("directory tree exceeds \(limits.maximumEntries) entries")
            }
            remaining -= 1
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw MigrationError.io(operation: "fstatat", code: errno)
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                throw MigrationError.symlinkRejected(name)
            case S_IFDIR:
                guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                    throw MigrationError.unsafePermissions("unsafe directory: \(name)")
                }
                summary.directoryCount += 1
                let child = try MigrationFS.openVerifiedDirectoryAt(descriptor, name: name, privateOnly: false)
                defer { close(child.fd) }
                try scanDirectoryContents(
                    descriptor: child.fd,
                    depth: depth + 1,
                    remaining: &remaining,
                    limits: limits,
                    summary: &summary
                )
            case S_IFREG:
                guard info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0 else {
                    throw MigrationError.unsafePermissions("unsafe file: \(name)")
                }
                guard info.st_size >= 0 else { throw MigrationError.sourceChanged(name) }
                summary.fileCount += 1
                let (next, overflow) = summary.byteCount.addingReportingOverflow(UInt64(info.st_size))
                guard !overflow else {
                    throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
                }
                summary.byteCount = next
            default:
                throw MigrationError.unexpectedFileType(name)
            }
        }
    }

    private static func digestDirectoryContents(
        descriptor: Int32,
        prefix: String,
        depth: Int,
        remaining: inout Int,
        privateOnly: Bool,
        limits: Limits,
        builder: inout MigrationDigestBuilder
    ) throws {
        guard depth <= limits.maximumDepth else {
            throw MigrationError.invalidArgument("directory tree is deeper than \(limits.maximumDepth)")
        }
        for name in try MigrationFS.names(fd: descriptor, limit: remaining) {
            try validateName(name)
            guard remaining > 0 else {
                throw MigrationError.invalidArgument("directory tree exceeds \(limits.maximumEntries) entries")
            }
            remaining -= 1
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            guard relative.utf8.count <= limits.maximumPathBytes else {
                throw MigrationError.invalidPath(relative)
            }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw MigrationError.io(operation: "fstatat", code: errno)
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                throw MigrationError.symlinkRejected(relative)
            case S_IFDIR:
                guard info.st_uid == getuid() else {
                    throw MigrationError.unsafePermissions("unsafe directory: \(relative)")
                }
                let forbidden: mode_t = privateOnly ? 0o077 : 0o022
                guard info.st_mode & forbidden == 0 else {
                    throw MigrationError.unsafePermissions("unsafe directory: \(relative)")
                }
                builder.addDirectory(relativePath: relative)
                let child = try MigrationFS.openVerifiedDirectoryAt(
                    descriptor, name: name, privateOnly: privateOnly
                )
                defer { close(child.fd) }
                try digestDirectoryContents(
                    descriptor: child.fd,
                    prefix: relative,
                    depth: depth + 1,
                    remaining: &remaining,
                    privateOnly: privateOnly,
                    limits: limits,
                    builder: &builder
                )
            case S_IFREG:
                let opened = try MigrationFS.openVerifiedFileAt(
                    descriptor, name: name, privateOnly: privateOnly
                )
                defer { close(opened.fd) }
                let hashed = try hashFile(
                    descriptor: opened.fd, signature: opened.signature, limits: limits
                )
                builder.addFile(
                    relativePath: relative,
                    byteCount: hashed.byteCount,
                    sha256: hashed.sha256
                )
            default:
                throw MigrationError.unexpectedFileType(relative)
            }
        }
    }

    private static func copyDirectoryContents(
        sourceDescriptor: Int32,
        destination: TransferDirectory,
        prefix: String,
        depth: Int,
        remaining: inout Int,
        fileMode: mode_t,
        directoryMode: mode_t,
        sourcePrivateOnly: Bool,
        limits: Limits,
        builder: inout MigrationDigestBuilder
    ) throws {
        guard depth <= limits.maximumDepth else {
            throw MigrationError.invalidArgument("directory tree is deeper than \(limits.maximumDepth)")
        }
        for name in try MigrationFS.names(fd: sourceDescriptor, limit: remaining) {
            try validateName(name)
            guard remaining > 0 else {
                throw MigrationError.invalidArgument("directory tree exceeds \(limits.maximumEntries) entries")
            }
            remaining -= 1
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            guard relative.utf8.count <= limits.maximumPathBytes else {
                throw MigrationError.invalidPath(relative)
            }
            var info = stat()
            guard fstatat(sourceDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw MigrationError.io(operation: "fstatat", code: errno)
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                throw MigrationError.symlinkRejected(relative)
            case S_IFDIR:
                let forbidden: mode_t = sourcePrivateOnly ? 0o077 : 0o022
                guard info.st_uid == getuid(), info.st_mode & forbidden == 0 else {
                    throw MigrationError.unsafePermissions("unsafe directory: \(relative)")
                }
                builder.addDirectory(relativePath: relative)
                let source = try MigrationFS.openVerifiedDirectoryAt(
                    sourceDescriptor, name: name, privateOnly: sourcePrivateOnly
                )
                defer { close(source.fd) }
                let child = try destination.child(name, create: true)
                defer { child.close() }
                try copyDirectoryContents(
                    sourceDescriptor: source.fd,
                    destination: child,
                    prefix: relative,
                    depth: depth + 1,
                    remaining: &remaining,
                    fileMode: fileMode,
                    directoryMode: directoryMode,
                    sourcePrivateOnly: sourcePrivateOnly,
                    limits: limits,
                    builder: &builder
                )
                guard fchmod(child.descriptor, directoryMode) == 0 else {
                    throw MigrationError.io(operation: "fchmod directory", code: errno)
                }
                guard fsync(child.descriptor) == 0 else {
                    throw MigrationError.io(operation: "fsync directory", code: errno)
                }
            case S_IFREG:
                let opened = try MigrationFS.openVerifiedFileAt(
                    sourceDescriptor, name: name, privateOnly: sourcePrivateOnly
                )
                defer { close(opened.fd) }
                let digest = try copyFile(
                    sourceDescriptor: opened.fd,
                    signature: opened.signature,
                    sourcePath: relative,
                    into: destination,
                    name: name,
                    fileMode: fileMode,
                    limits: limits
                )
                builder.addFile(
                    relativePath: relative,
                    byteCount: digest.byteCount,
                    sha256: digest.sha256
                )
            default:
                throw MigrationError.unexpectedFileType(relative)
            }
        }
    }

    private static func hashFile(
        descriptor: Int32,
        signature: MigrationFileSignature,
        limits: Limits
    ) throws -> (sha256: String, byteCount: UInt64) {
        var hasher = SHA256()
        var total: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: limits.bufferBytes)
        let expected = UInt64(signature.size)
        while true {
            let remaining = expected - min(total, expected)
            let request = remaining >= UInt64(buffer.count)
                ? buffer.count
                : max(1, Int(remaining) + 1)
            let count = read(descriptor, &buffer, request)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw MigrationError.io(operation: "read", code: errno)
            }
            hasher.update(data: Data(buffer[0..<count]))
            total += UInt64(count)
        }
        guard total == expected else {
            throw MigrationError.sizeMismatch("file changed during hashing")
        }
        guard try MigrationFileSignature(descriptor) == signature else {
            throw MigrationError.sourceChanged("file metadata changed during hashing")
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }

    private static func copyFile(
        sourceDescriptor: Int32,
        signature: MigrationFileSignature,
        sourcePath: String,
        into destination: TransferDirectory,
        name: String,
        fileMode: mode_t,
        limits: Limits
    ) throws -> MigrationDigest {
        let handle = try destination.createFile(name)
        var hasher = SHA256()
        var total: UInt64 = 0
        let expected = UInt64(signature.size)
        do {
            var buffer = [UInt8](repeating: 0, count: limits.bufferBytes)
            while true {
                let remaining = expected - min(total, expected)
                let request = remaining >= UInt64(buffer.count)
                    ? buffer.count
                    : max(1, Int(remaining) + 1)
                let count = read(sourceDescriptor, &buffer, request)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw MigrationError.io(operation: "read", code: errno)
                }
                let chunk = Data(buffer[0..<count])
                hasher.update(data: chunk)
                try handle.write(contentsOf: chunk)
                total += UInt64(count)
            }
            guard try MigrationFileSignature(sourceDescriptor) == signature else {
                throw MigrationError.sourceChanged(sourcePath)
            }
            guard total == expected else {
                throw MigrationError.sizeMismatch(sourcePath)
            }
            guard fchmod(handle.fileDescriptor, fileMode) == 0 else {
                throw MigrationError.io(operation: "fchmod", code: errno)
            }
            try handle.synchronize()
            try handle.close()
            try destination.synchronize()
            return .file(
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                byteCount: total
            )
        } catch {
            try? handle.close()
            try? destination.removeFile(name)
            throw error
        }
    }

    private static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.contains("\0"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw MigrationError.invalidPath(name) }
    }
}
