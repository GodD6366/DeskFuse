import Darwin
import Foundation

/// A held exclusive `flock` on the caller-supplied v1 instance lock.  The
/// descriptor stays open for the whole transaction so v1 cannot resume writing
/// while the protected backup is reading the source.
public final class MigrationQuiescenceLease {
    public let url: URL
    private var descriptor: Int32

    public init(url: URL) throws {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw MigrationError.invalidPath(url.path)
        }
        guard let info = try MigrationFS.lstat(url) else {
            throw MigrationError.sourceNotQuiescent("the supplied quiescence lock does not exist")
        }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(url.path)
        }
        try MigrationFS.requireRegularFile(info, path: url.path, privateOnly: false)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw MigrationError.io(operation: "open lock", code: errno) }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(),
                  signature.links == 1, signature.mode & 0o022 == 0 else {
                throw MigrationError.unsafePermissions("the quiescence lock is not a private regular file")
            }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno == EWOULDBLOCK {
                    throw MigrationError.sourceNotQuiescent("the v1 instance lock is held")
                }
                throw MigrationError.io(operation: "flock", code: errno)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.url = url.standardizedFileURL
        descriptor = fd
    }

    deinit { close() }

    public var isHeld: Bool { descriptor >= 0 }

    public func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

/// Serializes every mutating operation for one transaction.  The lease is a
/// dedicated file inside the transaction directory rather than an `flock` on
/// the directory itself, so re-opening that directory by the same process never
/// conflicts with its own lease.
final class MigrationTransactionLease {
    private let directory: TransferDirectory
    private var descriptor: Int32

    private static let lockName = "transaction.lock"

    init(transactionRoot: URL, create: Bool) throws {
        directory = create
            ? try MigrationPrivateDirectory.openOrCreate(transactionRoot)
            : try MigrationPrivateDirectory.openExisting(transactionRoot)
        let fd = openat(
            directory.descriptor, Self.lockName,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600
        )
        guard fd >= 0 else {
            directory.close()
            throw MigrationError.io(operation: "open transaction lease", code: errno)
        }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(),
                  signature.links == 1, signature.mode & 0o077 == 0 else {
                throw MigrationError.unsafePermissions("the transaction lease is not private")
            }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno == EWOULDBLOCK {
                    throw MigrationError.phaseConflict(
                        "another process is already operating on this transaction"
                    )
                }
                throw MigrationError.io(operation: "flock transaction", code: errno)
            }
        } catch {
            Darwin.close(fd)
            directory.close()
            throw error
        }
        descriptor = fd
    }

    deinit { close() }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
        directory.close()
    }
}
