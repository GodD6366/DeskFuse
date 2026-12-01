import Darwin
import Foundation

/// Descriptor-relative operations keep untrusted manifest names out of source
/// storage paths. Only internally generated UUID/index names reach these APIs.
final class TransferDirectory {
    private(set) var descriptor: Int32
    init(localURL: URL) throws {
        guard localURL.isFileURL else { throw TransferError.unsafeFile }
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        descriptor = open(localURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        do { try Self.check(descriptor) } catch { close(); throw error }
    }
    init(taking descriptor: Int32, privateOnly: Bool = true) throws {
        self.descriptor = descriptor
        do {
            if privateOnly { try Self.check(descriptor) }
            else { guard descriptor >= 0 else { throw TransferError.unsafeFile } }
        } catch { close(); throw error }
    }
    deinit { close() }
    func close() { if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 } }
    func lease() throws {
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw TransferError.alreadyOpen }
    }
    private static func check(_ descriptor: Int32) throws {
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw TransferError.unsafeFile }
    }
    func child(_ name: String, create: Bool = false) throws -> TransferDirectory {
        try flatName(name)
        if create { guard mkdirat(descriptor, name, 0o700) == 0 else { throw errno == ENOSPC ? TransferError.insufficientDiskSpace : TransferError.unsafeFile } }
        return try TransferDirectory(taking: openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
    }
    func names(limit: Int) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw TransferError.unsafeFile }
        guard let directory = fdopendir(duplicate) else { Darwin.close(duplicate); throw TransferError.unsafeFile }
        defer { closedir(directory) }
        // dup shares its directory offset: every enumeration begins at zero.
        rewinddir(directory)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw TransferError.unsafeFile }; break
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name else { throw TransferError.invalidPath }
            if name == "." || name == ".." { continue }
            guard names.count < limit else { throw TransferError.tooLarge }
            names.append(name)
        }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
    func createFile(_ name: String) throws -> FileHandle {
        try flatName(name)
        let fd = openat(descriptor, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw errno == ENOSPC ? TransferError.insufficientDiskSpace : TransferError.unsafeFile }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    func openFile(_ name: String) throws -> FileHandle {
        try flatName(name)
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw TransferError.unsafeFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let signature = try TransferFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(), signature.mode & 0o077 == 0, signature.links == 1 else { throw TransferError.unsafeFile }
            return handle
        } catch { try? handle.close(); throw error }
    }
    func openMutableFile(_ name: String) throws -> FileHandle {
        try flatName(name)
        let fd = openat(descriptor, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TransferError.unsafeFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let signature = try TransferFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(), signature.mode & 0o077 == 0, signature.links == 1 else { throw TransferError.unsafeFile }
            return handle
        } catch { try? handle.close(); throw error }
    }
    func atomicWrite(_ name: String, data: Data) throws {
        let temporary = ".\(UUID()).atomic"
        do {
            try write(temporary, data: data)
            try move(temporary, to: self, name: name); try synchronize()
        } catch { try? removeFile(temporary); throw error }
    }
    func removeFile(_ name: String) throws {
        try flatName(name)
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else { throw TransferError.unsafeFile }
    }
    func write(_ name: String, data: Data) throws {
        let handle = try createFile(name)
        do { try handle.write(contentsOf: data); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
    }
    func read(_ name: String, maximum: Int) throws -> Data {
        let handle = try openFile(name); defer { try? handle.close() }
        let before = try TransferFileSignature(handle.fileDescriptor)
        guard before.size <= maximum else { throw TransferError.tooLarge }
        let bytes = try handle.read(upToCount: maximum + 1) ?? Data()
        guard bytes.count == before.size, try TransferFileSignature(handle.fileDescriptor) == before else { throw TransferError.sourceChanged }
        return bytes
    }
    func move(_ name: String, to target: TransferDirectory, name destination: String) throws {
        try flatName(name); try flatName(destination)
        guard renameat(descriptor, name, target.descriptor, destination) == 0 else { throw TransferError.unsafeFile }
    }
    func moveExclusive(_ name: String, to target: TransferDirectory, name destination: String) throws {
        try flatName(name); try flatName(destination)
        guard renameatx_np(descriptor, name, target.descriptor, destination, UInt32(RENAME_EXCL)) == 0 else { throw TransferError.unsafeFile }
    }
    func moveWithoutReplacing(_ name: String, to target: TransferDirectory, name destination: String) throws -> Bool {
        try flatName(name); try flatName(destination)
        if renameatx_np(descriptor, name, target.descriptor, destination, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        if errno == ENOSPC { throw TransferError.insufficientDiskSpace }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    func synchronize() throws { guard fsync(descriptor) == 0 else { throw TransferError.unsafeFile } }
    /// A preflight, not an OS reservation: unrelated apps can still consume
    /// space afterwards. Use the opened volume, not a replaceable URL path.
    /// Preserve 64MiB for metadata/recovery rather than filling the filesystem.
    func requireAvailable(_ bytes: UInt64) throws {
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else { throw TransferError.unsafeFile }
        guard info.f_bavail > 0, info.f_bsize > 0 else { throw TransferError.insufficientDiskSpace }
        let (available, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        let reserve: UInt64 = 64 * 1024 * 1024
        guard !overflow, available >= reserve, bytes <= available - reserve else { throw TransferError.insufficientDiskSpace }
    }
    func exists(_ name: String) throws -> Bool {
        try flatName(name)
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw TransferError.unsafeFile }
        return false
    }
    /// Only for an internally owned staging tree. Does not follow links, and
    /// refuses a larger/deeper tree rather than deleting outside its budget.
    func removeTree(_ name: String, remaining: inout Int, depth: Int = 0) throws {
        try flatName(name)
        guard depth <= 65, remaining > 0 else { throw TransferError.tooLarge }
        remaining -= 1
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw TransferError.unsafeFile }
        if info.st_mode & S_IFMT == S_IFDIR {
            let directory = try child(name)
            for childName in try directory.names(limit: remaining) {
                try directory.removeTree(childName, remaining: &remaining, depth: depth + 1)
            }
            directory.close()
            guard unlinkat(descriptor, name, AT_REMOVEDIR) == 0 else { throw TransferError.unsafeFile }
        } else { try removeFile(name) }
    }
    /// Recheck the public path before returning URLs; descriptor-relative work
    /// must not silently publish a renamed/replaced root under another path.
    func matches(_ url: URL) throws -> Bool {
        let other = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard other >= 0 else { return false }
        defer { Darwin.close(other) }
        let first = try TransferFileSignature(descriptor), second = try TransferFileSignature(other)
        return first.device == second.device && first.inode == second.inode
    }
    func removeFlatDirectory(_ name: String, maximumFiles: Int = TransferManifest.maximumEntries + 1) throws {
        let directory = try child(name)
        for file in try directory.names(limit: maximumFiles) {
            // unlinkat never traverses a symlink; nested directories are refused.
            guard unlinkat(directory.descriptor, file, 0) == 0 else { throw TransferError.unsafeFile }
        }
        directory.close()
        guard unlinkat(descriptor, name, AT_REMOVEDIR) == 0 else { throw TransferError.unsafeFile }
    }
    private func flatName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else { throw TransferError.invalidPath }
    }
}
struct TransferFileSignature: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let kind: mode_t
    let mode: mode_t
    let owner: uid_t
    let links: nlink_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    init(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 0 else { throw TransferError.unsafeFile }
        device = info.st_dev; inode = info.st_ino; size = info.st_size; kind = info.st_mode & S_IFMT
        mode = info.st_mode; owner = info.st_uid; links = info.st_nlink
        modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec; changedNanos = info.st_ctimespec.tv_nsec
    }
}
