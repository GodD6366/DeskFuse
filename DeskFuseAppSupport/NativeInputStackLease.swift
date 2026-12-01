import Darwin
import Foundation

public enum NativeInputStackError: Error, Equatable, Sendable {
    case legacyRunning
    case unsafeLock
    case io(Int32)
}

/// Reserves the same flock used by v1 DeskFuse's process singleton. This is
/// acquired only after an explicit input action, never by opening a window.
/// v1 cannot start while v2 owns input, and a running v1 prevents activation.
@MainActor
public final class NativeInputStackLease {
    private var descriptor: Int32

    public static var legacyDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DeskFuse", isDirectory: true)
    }

    public init(directory: URL = NativeInputStackLease.legacyDirectory) throws {
        guard directory.isFileURL else { throw NativeInputStackError.unsafeLock }
        var information = stat()
        if lstat(directory.path, &information) != 0 {
            guard errno == ENOENT else { throw NativeInputStackError.io(errno) }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw NativeInputStackError.unsafeLock }
        }
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw NativeInputStackError.unsafeLock }
        defer { Darwin.close(parent) }
        guard fstat(parent, &information) == 0, information.st_uid == getuid(),
              information.st_mode & 0o022 == 0 else { throw NativeInputStackError.unsafeLock }
        descriptor = try NativeLegacyInstanceLock.acquire(in: parent, create: true)
    }

    public func close() {
        if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }
}

enum NativeLegacyInstanceLock {
    static let name = "instance.lock"

    static func acquire(in parent: Int32, create: Bool) throws -> Int32 {
        let flags = (create ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = openat(parent, name, flags, 0o600)
        if fd < 0, !create, errno == ENOENT { return -1 }
        guard fd >= 0 else { throw NativeInputStackError.io(errno) }
        do {
            var information = stat()
            guard fstat(fd, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
                  information.st_uid == getuid(), information.st_nlink == 1,
                  information.st_mode & 0o022 == 0 else { throw NativeInputStackError.unsafeLock }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw NativeInputStackError.legacyRunning }
                throw NativeInputStackError.io(errno)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        return fd
    }
}
