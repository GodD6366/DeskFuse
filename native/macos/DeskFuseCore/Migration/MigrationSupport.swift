import CryptoKit
import Darwin
import Foundation

/// Errors raised by the offline migration tooling.  Every failure is explicit:
/// the tool never silently skips an artifact or repairs user data in place.
public enum MigrationError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    case invalidArgument(String)
    case invalidPath(String)
    case symlinkRejected(String)
    case pathOverlap(String)
    case sourceMissing(String)
    case sourceNotRegularFile(String)
    case sourceTypeMismatch(String)
    case sourceChanged(String)
    case sourceNotQuiescent(String)
    case unsafePermissions(String)
    case unexpectedFileType(String)
    case hashMismatch(String)
    case sizeMismatch(String)
    case insufficientSpace(required: UInt64, available: UInt64)
    case targetNotEmpty(String)
    case outputExists(String)
    case journalCorrupt(String)
    case phaseConflict(String)
    case verificationFailed(String)
    case unsupportedConversion(String)
    case io(operation: String, code: Int32)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidArgument(let reason): "invalid migration argument: \(reason)"
        case .invalidPath(let path): "unsafe migration path: \(path)"
        case .symlinkRejected(let path): "symbolic links are not accepted: \(path)"
        case .pathOverlap(let reason): "migration roots overlap: \(reason)"
        case .sourceMissing(let path): "migration source does not exist: \(path)"
        case .sourceNotRegularFile(let path): "migration source is not a regular file: \(path)"
        case .sourceTypeMismatch(let reason): "migration source type mismatch: \(reason)"
        case .sourceChanged(let path): "migration source changed while it was read: \(path)"
        case .sourceNotQuiescent(let reason): "migration source is not quiescent: \(reason)"
        case .unsafePermissions(let path): "migration path has unsafe ownership or permissions: \(path)"
        case .unexpectedFileType(let path): "unsupported file type in migration tree: \(path)"
        case .hashMismatch(let path): "SHA-256 mismatch: \(path)"
        case .sizeMismatch(let path): "byte count mismatch: \(path)"
        case .insufficientSpace(let required, let available):
            "insufficient disk space: need \(required) bytes, \(available) available"
        case .targetNotEmpty(let path): "migration target is not empty: \(path)"
        case .outputExists(let path): "migration output already exists: \(path)"
        case .journalCorrupt(let reason): "migration journal is corrupt: \(reason)"
        case .phaseConflict(let reason): "migration transaction phase conflict: \(reason)"
        case .verificationFailed(let reason): "migration verification failed: \(reason)"
        case .unsupportedConversion(let reason): "unsupported v1 configuration: \(reason)"
        case .io(let operation, let code):
            "migration I/O failed during \(operation): \(String(cString: strerror(code)))"
        }
    }
}

/// Stable identifier used for artifacts, outputs and directories.  It maps to a
/// single flat file name, so path separators are rejected up front.
public struct MigrationArtifactID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ raw: String) throws {
        guard (1...128).contains(raw.utf8.count), raw != ".", raw != "..", !raw.hasPrefix(".") else {
            throw MigrationError.invalidArgument("artifact id must be 1...128 characters and not start with a dot")
        }
        guard raw.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }) else {
            throw MigrationError.invalidArgument("artifact id may only contain A-Z, a-z, 0-9, '.', '_' and '-'")
        }
        rawValue = raw
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Transaction identifier.  It is also the journal and backup directory name.
public struct MigrationTransactionID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ raw: String) throws {
        guard (1...128).contains(raw.utf8.count), raw != ".", raw != "..", !raw.hasPrefix(".") else {
            throw MigrationError.invalidArgument("transaction id must be 1...128 characters and not start with a dot")
        }
        guard raw.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }) else {
            throw MigrationError.invalidArgument("transaction id may only contain A-Z, a-z, 0-9, '.', '_' and '-'")
        }
        rawValue = raw
    }

    public static func random() -> Self {
        // UUID text is fixed-length lowercase hex and hyphens, which always
        // satisfies the identifier rules above.
        Self(unchecked: UUID().uuidString.lowercased())
    }

    private init(unchecked raw: String) {
        rawValue = raw
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A relative output path below the explicit target root.  Absolute paths,
/// `..`, empty components and NUL bytes are rejected before any filesystem
/// operation.
public struct MigrationRelativePath: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public var components: [String] {
        rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    public init(_ raw: String) throws {
        guard !raw.isEmpty, raw.utf8.count <= 4096, !raw.hasPrefix("/"), !raw.contains("\0") else {
            throw MigrationError.invalidPath(raw)
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { throw MigrationError.invalidPath(raw) }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 255,
                  !part.contains("\\"),
                  !part.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw MigrationError.invalidPath(raw) }
        }
        rawValue = raw
    }

    public func isSameOrDescendant(of other: Self) -> Bool {
        let left = components, right = other.components
        guard left.count >= right.count else { return false }
        return zip(left, right).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct MigrationDigest: Codable, Hashable, Sendable {
    public let sha256: String
    public let byteCount: UInt64
    public let fileCount: UInt64
    public let directoryCount: UInt64

    public init(sha256: String, byteCount: UInt64, fileCount: UInt64, directoryCount: UInt64) {
        self.sha256 = sha256
        self.byteCount = byteCount
        self.fileCount = fileCount
        self.directoryCount = directoryCount
    }

    public static func file(sha256: String, byteCount: UInt64) -> Self {
        Self(sha256: sha256, byteCount: byteCount, fileCount: 1, directoryCount: 0)
    }

    private enum CodingKeys: String, CodingKey {
        case sha256
        case byteCount
        case fileCount
        case directoryCount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sha256 = try container.decode(String.self, forKey: .sha256)
        guard MigrationHash.isSHA256Hex(sha256) else {
            throw DecodingError.dataCorruptedError(
                forKey: .sha256, in: container,
                debugDescription: "digest is not 64 hexadecimal characters"
            )
        }
        self.sha256 = sha256.lowercased()
        byteCount = try container.decode(UInt64.self, forKey: .byteCount)
        fileCount = try container.decode(UInt64.self, forKey: .fileCount)
        directoryCount = try container.decode(UInt64.self, forKey: .directoryCount)
    }
}

public enum MigrationHash {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func isSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
        }
    }
}

struct MigrationDigestBuilder {
    private var hasher = SHA256()
    private(set) var byteCount: UInt64 = 0
    private(set) var fileCount: UInt64 = 0
    private(set) var directoryCount: UInt64 = 0

    init() {
        hasher.update(data: Data("deskfuse.migration.tree.v2".utf8))
    }

    /// Modes are deliberately excluded: staging and backup normalize them.
    /// Private ownership/mode is checked by the open helpers instead.
    mutating func addDirectory(relativePath: String) {
        hasher.update(data: Data([0x44]))
        addPath(relativePath)
        directoryCount += 1
    }

    mutating func addFile(relativePath: String, byteCount: UInt64, sha256: String) {
        hasher.update(data: Data([0x46]))
        addPath(relativePath)
        addInteger(byteCount)
        hasher.update(data: Data(sha256.utf8))
        self.byteCount += byteCount
        fileCount += 1
    }

    func finalize() -> MigrationDigest {
        MigrationDigest(
            sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            byteCount: byteCount,
            fileCount: fileCount,
            directoryCount: directoryCount
        )
    }

    private mutating func addPath(_ path: String) {
        let bytes = Data(path.utf8)
        addInteger(UInt32(bytes.count))
        hasher.update(data: bytes)
    }

    private mutating func addInteger<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.bigEndian) { hasher.update(data: Data($0)) }
    }
}

struct MigrationFileSignature: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let kind: mode_t
    let mode: mode_t
    let owner: uid_t
    let links: nlink_t
    let modifiedSeconds: Int64
    let modifiedNanos: Int64
    let changedSeconds: Int64
    let changedNanos: Int64

    init(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw MigrationError.io(operation: "fstat", code: errno)
        }
        guard info.st_size >= 0 else {
            throw MigrationError.verificationFailed("negative file size")
        }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        kind = info.st_mode & S_IFMT
        mode = info.st_mode
        owner = info.st_uid
        links = info.st_nlink
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanos = Int64(info.st_ctimespec.tv_nsec)
    }
}

enum MigrationFS {
    static func lstat(_ url: URL) throws -> stat? {
        var info = stat()
        if Darwin.lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw MigrationError.io(operation: "lstat", code: errno)
    }

    static func requireDirectory(_ info: stat, path: String, privateOnly: Bool) throws {
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("not a directory: \(path)")
        }
        guard info.st_uid == getuid() else {
            throw MigrationError.unsafePermissions("\(path) is not owned by the current user")
        }
        let forbidden: mode_t = privateOnly ? 0o077 : 0o022
        guard info.st_mode & forbidden == 0 else {
            throw MigrationError.unsafePermissions("\(path) has group/other access")
        }
    }

    static func requireRegularFile(_ info: stat, path: String, privateOnly: Bool) throws {
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw MigrationError.sourceNotRegularFile(path)
        }
        guard info.st_uid == getuid() else {
            throw MigrationError.unsafePermissions("\(path) is not owned by the current user")
        }
        guard info.st_nlink == 1 else {
            throw MigrationError.unsafePermissions("\(path) is hard-linked")
        }
        let forbidden: mode_t = privateOnly ? 0o077 : 0o022
        guard info.st_mode & forbidden == 0 else {
            throw MigrationError.unsafePermissions("\(path) has group/other access")
        }
    }

    static func openSourceDirectory(_ url: URL) throws -> (fd: Int32, signature: MigrationFileSignature) {
        try openVerifiedDirectory(url, privateOnly: false)
    }

    static func openPrivateDirectory(_ url: URL) throws -> (fd: Int32, signature: MigrationFileSignature) {
        try openVerifiedDirectory(url, privateOnly: true)
    }

    static func openSourceFile(_ url: URL) throws -> (fd: Int32, signature: MigrationFileSignature) {
        try openVerifiedFile(url, privateOnly: false)
    }

    static func openPrivateFile(_ url: URL) throws -> (fd: Int32, signature: MigrationFileSignature) {
        try openVerifiedFile(url, privateOnly: true)
    }

    static func openVerifiedDirectory(
        _ url: URL, privateOnly: Bool
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "open directory", code: errno) }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFDIR else { throw MigrationError.invalidPath("not a directory: \(url.path)") }
            guard signature.owner == getuid() else {
                throw MigrationError.unsafePermissions("\(url.path) is not owned by the current user")
            }
            let forbidden: mode_t = privateOnly ? 0o077 : 0o022
            guard signature.mode & forbidden == 0 else {
                throw MigrationError.unsafePermissions("\(url.path) has group/other access")
            }
            return (fd, signature)
        } catch {
            close(fd)
            throw error
        }
    }

    static func openVerifiedFile(
        _ url: URL, privateOnly: Bool
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "open source file", code: errno) }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFREG else {
                throw MigrationError.sourceNotRegularFile(url.path)
            }
            guard signature.owner == getuid() else {
                throw MigrationError.unsafePermissions("\(url.path) is not owned by the current user")
            }
            guard signature.links == 1 else {
                throw MigrationError.unsafePermissions("\(url.path) is hard-linked")
            }
            let forbidden: mode_t = privateOnly ? 0o077 : 0o022
            guard signature.mode & forbidden == 0 else {
                throw MigrationError.unsafePermissions("\(url.path) has group/other access")
            }
            return (fd, signature)
        } catch {
            close(fd)
            throw error
        }
    }

    static func openVerifiedDirectoryAt(
        _ parent: Int32, name: String, privateOnly: Bool
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "openat directory", code: errno) }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFDIR, signature.owner == getuid() else {
                throw MigrationError.unsafePermissions("unsafe directory: \(name)")
            }
            let forbidden: mode_t = privateOnly ? 0o077 : 0o022
            guard signature.mode & forbidden == 0 else {
                throw MigrationError.unsafePermissions("unsafe directory: \(name)")
            }
            return (fd, signature)
        } catch {
            close(fd)
            throw error
        }
    }

    static func openVerifiedFileAt(
        _ parent: Int32, name: String, privateOnly: Bool
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "openat file", code: errno) }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(), signature.links == 1 else {
                throw MigrationError.unsafePermissions("unsafe file: \(name)")
            }
            let forbidden: mode_t = privateOnly ? 0o077 : 0o022
            guard signature.mode & forbidden == 0 else {
                throw MigrationError.unsafePermissions("unsafe file: \(name)")
            }
            return (fd, signature)
        } catch {
            close(fd)
            throw error
        }
    }

    static func readFile(_ url: URL, maximum: Int) throws -> Data {
        let opened = try openSourceFile(url)
        defer { close(opened.fd) }
        guard opened.signature.size <= Int64(maximum) else {
            throw MigrationError.invalidArgument("file exceeds the \(maximum)-byte limit: \(url.path)")
        }
        let data = try readAll(fd: opened.fd, maximum: maximum)
        guard data.count == opened.signature.size, try MigrationFileSignature(opened.fd) == opened.signature else {
            throw MigrationError.sourceChanged(url.path)
        }
        return data
    }

    static func readAll(fd: Int32, maximum: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw MigrationError.io(operation: "read", code: errno)
            }
            guard data.count + count <= maximum else {
                throw MigrationError.invalidArgument("file exceeds the \(maximum)-byte limit")
            }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw MigrationError.io(operation: "write", code: errno)
                }
                guard count > 0 else {
                    throw MigrationError.io(operation: "write", code: EIO)
                }
                offset += count
            }
        }
    }

    static func names(fd: Int32, limit: Int) throws -> [String] {
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw MigrationError.io(operation: "dup", code: errno) }
        guard let directory = fdopendir(duplicate) else {
            close(duplicate)
            throw MigrationError.io(operation: "fdopendir", code: errno)
        }
        defer { closedir(directory) }
        rewinddir(directory)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw MigrationError.io(operation: "readdir", code: errno) }
                break
            }
            let count = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }) else {
                throw MigrationError.invalidPath("non-UTF-8 directory entry")
            }
            if name == "." || name == ".." { continue }
            guard names.count < limit else {
                throw MigrationError.invalidArgument("directory contains more than \(limit) entries")
            }
            names.append(name)
        }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func requireEmptyDirectory(_ directory: TransferDirectory, path: String) throws {
        let names: [String]
        do {
            names = try directory.names(limit: 2)
        } catch TransferError.tooLarge {
            throw MigrationError.targetNotEmpty(path)
        }
        guard names.isEmpty else { throw MigrationError.targetNotEmpty(path) }
    }

    static func availableBytes(at url: URL) throws -> UInt64 {
        let existing = try MigrationPaths.nearestExistingAncestor(url)
        var info = statfs()
        guard statfs(existing.path, &info) == 0 else {
            throw MigrationError.io(operation: "statfs", code: errno)
        }
        guard info.f_bavail > 0, info.f_bsize > 0 else {
            throw MigrationError.insufficientSpace(required: 1, available: 0)
        }
        let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        guard !overflow else { throw MigrationError.insufficientSpace(required: UInt64.max, available: UInt64.max) }
        return bytes
    }

    static func deviceID(at url: URL) throws -> dev_t {
        let existing = try MigrationPaths.nearestExistingAncestor(url)
        var info = stat()
        guard stat(existing.path, &info) == 0 else {
            throw MigrationError.io(operation: "stat", code: errno)
        }
        return info.st_dev
    }
}

/// Creates directories one component at a time from a canonical ancestor.  This
/// never follows a symlink in a component supplied by the caller.
enum MigrationPrivateDirectory {
    static func openOrCreate(_ url: URL) throws -> TransferDirectory {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw MigrationError.invalidPath(url.path)
        }
        if let info = try MigrationFS.lstat(url), info.st_mode & S_IFMT == S_IFLNK {
            throw MigrationError.symlinkRejected(url.path)
        }
        let missing = try MigrationPaths.missingComponents(of: url)
        var fd = try openCanonicalAncestor(of: url)
        do {
            for component in missing {
                try MigrationPaths.validateComponent(component)
                if mkdirat(fd, component, 0o700) != 0 {
                    if errno != EEXIST {
                        throw MigrationError.io(operation: "mkdirat \(component)", code: errno)
                    }
                } else if fsync(fd) != 0 {
                    // Persist the new directory entry in its parent before the
                    // next component is created below it.
                    throw MigrationError.io(operation: "fsync parent \(component)", code: errno)
                }
                let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else {
                    throw MigrationError.io(operation: "openat \(component)", code: errno)
                }
                let nextSignature: MigrationFileSignature
                do {
                    nextSignature = try MigrationFileSignature(next)
                } catch {
                    close(next)
                    throw error
                }
                guard nextSignature.kind == S_IFDIR,
                      nextSignature.owner == getuid(),
                      nextSignature.mode & 0o077 == 0 else {
                    close(next)
                    throw MigrationError.unsafePermissions(
                        "\(component) is not a private directory"
                    )
                }
                close(fd)
                fd = next
            }
            // `TransferDirectory(taking:)` closes the descriptor itself if its
            // private-directory check fails, so ownership must move exactly once.
            let directory: TransferDirectory
            do {
                directory = try TransferDirectory(taking: fd)
            } catch {
                fd = -1
                throw error
            }
            fd = -1
            return directory
        } catch {
            if fd >= 0 { close(fd) }
            throw error
        }
    }

    static func openExisting(_ url: URL) throws -> TransferDirectory {
        let canonical = try MigrationPaths.canonicalExisting(url)
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "open directory", code: errno) }
        return try TransferDirectory(taking: fd)
    }

    private static func openCanonicalAncestor(of url: URL) throws -> Int32 {
        let ancestor = try MigrationPaths.nearestExistingAncestor(url)
        let canonical = try MigrationPaths.canonicalExisting(ancestor)
        guard let info = try MigrationFS.lstat(canonical) else {
            throw MigrationError.invalidPath("private directory ancestor disappeared: \(canonical.path)")
        }
        // A new 0700 child below a world-writable parent can still be renamed
        // or replaced by another local user.  Migration roots therefore need a
        // private ancestry as well as a private final directory.
        try MigrationFS.requireDirectory(info, path: canonical.path, privateOnly: false)
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "open ancestor", code: errno) }
        return fd
    }
}

extension TransferDirectory {
    /// Opens or creates one directory entry below an already verified parent.
    /// `TransferDirectory.child(create:)` stops on `EEXIST`, which makes a
    /// resumed publish fail when an earlier attempt already created the parent.
    func migrationChild(_ name: String, create: Bool) throws -> TransferDirectory {
        try MigrationPaths.validateComponent(name)
        if create {
            if mkdirat(descriptor, name, 0o700) != 0 {
                guard errno == EEXIST else {
                    throw MigrationError.io(operation: "mkdirat \(name)", code: errno)
                }
            } else if fsync(descriptor) != 0 {
                throw MigrationError.io(operation: "fsync parent \(name)", code: errno)
            }
        }
        let fd = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw MigrationError.io(operation: "openat directory \(name)", code: errno)
        }
        return try TransferDirectory(taking: fd)
    }
}

enum MigrationSourceDirectory {
    static func open(_ url: URL) throws -> TransferDirectory {
        let opened = try MigrationFS.openSourceDirectory(url)
        return try TransferDirectory(taking: opened.fd, privateOnly: false)
    }

    static func child(_ parent: TransferDirectory, name: String) throws -> TransferDirectory {
        try MigrationPaths.validateComponent(name)
        let opened = try MigrationFS.openVerifiedDirectoryAt(
            parent.descriptor, name: name, privateOnly: false
        )
        return try TransferDirectory(taking: opened.fd, privateOnly: false)
    }
}
