import Darwin
import Foundation

public enum NativeInputStackError: Error, Equatable, Sendable {
    case alreadyInUse
    case unsafeLock
    case io(Int32)
}

/// All installed copies share a single input lock. Opening the settings
/// window alone never acquires it.
@MainActor
public final class NativeInputStackLease {
    private var descriptor: Int32

    public static var lockDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DeskFuse", isDirectory: true)
    }

    public init(directory: URL = NativeInputStackLease.lockDirectory) throws {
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
        descriptor = try Self.acquire(in: parent)
    }

    public func close() {
        if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 }
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }

    private static func acquire(in parent: Int32) throws -> Int32 {
        let flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = openat(parent, "instance.lock", flags, 0o600)
        guard fd >= 0 else { throw NativeInputStackError.io(errno) }
        do {
            var information = stat()
            guard fstat(fd, &information) == 0, information.st_mode & S_IFMT == S_IFREG,
                  information.st_uid == getuid(), information.st_nlink == 1,
                  information.st_mode & 0o022 == 0 else { throw NativeInputStackError.unsafeLock }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw NativeInputStackError.alreadyInUse }
                throw NativeInputStackError.io(errno)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        return fd
    }
}
