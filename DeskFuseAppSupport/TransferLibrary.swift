import Darwin
import DeskFuseCore
import Foundation

/// App-scoped stores survive main reconnects; connection owners never close a
/// shared store while another operation is still releasing a read token.
public actor TransferLibrary {
    public let source: TransferSourceStore
    public let clipboardSource: TransferSourceStore
    public let receiver: TransferReceiveStore
    private var lease: TransferLibraryLease?
    private init(directory: URL, quotaBytes: UInt64) throws {
        let lease = try TransferLibraryLease(directory: directory)
        source = try TransferSourceStore(directory: directory.appendingPathComponent("Source"), quotaBytes: quotaBytes)
        clipboardSource = try TransferSourceStore(directory: directory.appendingPathComponent("ClipboardSource"), quotaBytes: quotaBytes, discardPreviousSnapshots: true)
        receiver = try TransferReceiveStore(directory: directory.appendingPathComponent("Received"), quotaBytes: quotaBytes)
        self.lease = lease
    }
    @concurrent public static func open(directory: URL, quotaBytes: UInt64 = 1_073_741_824) async throws -> TransferLibrary { try TransferLibrary(directory: directory, quotaBytes: quotaBytes) }
    public static func setAsideUnavailableCache(directory: URL) throws {
        guard directory.isFileURL, directory.lastPathComponent == "Transfers" else { throw TransferError.unsafeFile }
        let lease = try TransferLibraryLease(directory: directory)
        defer { withExtendedLifetime(lease) {} }
        let backup = directory.deletingLastPathComponent().appendingPathComponent("Transfers-Recovery-\(UUID())", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: backup)
    }
    public func close() async { await source.close(); await clipboardSource.close(); await receiver.close(); lease = nil }
}

private final class TransferLibraryLease: Sendable {
    private let descriptor: Int32

    init(directory: URL) throws {
        guard directory.isFileURL else { throw TransferError.unsafeFile }
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let location = parent.appendingPathComponent(".\(directory.lastPathComponent).lock")
        let descriptor = Darwin.open(location.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw TransferError.unsafeFile }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            Darwin.close(descriptor); throw TransferError.unsafeFile
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            Darwin.close(descriptor)
            throw error == EWOULDBLOCK ? TransferError.alreadyOpen : TransferError.unsafeFile
        }
        self.descriptor = descriptor
    }

    deinit { Darwin.close(descriptor) }
}
