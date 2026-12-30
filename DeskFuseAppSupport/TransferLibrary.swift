import Darwin
import DeskFuseCore
import Foundation

/// App-scoped stores survive main reconnects; connection owners never close a
/// shared store while another operation is still releasing a read token.
public actor TransferLibrary {
    public let source: TransferSourceStore
    public let clipboardSource: TransferSourceStore
    // A carried drag must never evict a clipboard offer or a normal send.
    let dragSource: TransferSourceStore
    public let receiver: TransferReceiveStore
    private let shelfDirectory: URL
    let quotaBytes: UInt64
    func openShelfCache() throws -> PeerShelfCache { try PeerShelfCache(parent: shelfDirectory, quotaBytes: quotaBytes) }
    private var lease: TransferLibraryLease?
    private var claims: [ObjectIdentifier: (version: UInt64, ids: Set<UUID>)] = [:]
    /// 启动时已存在的发送快照：重启后不再挂在任何连接上，只剩「重新发送」记录。
    private var startupSources: Set<UUID> = []
    func setClaims(_ ids: Set<UUID>, owner: ObjectIdentifier, version: UInt64) {
        if let current = claims[owner], current.version >= version { return }
        claims[owner] = (version, ids)
    }
    /// 只返回重启前留下且当前没有连接重新发送的快照，刚准备好、尚未登记的新快照不会被误删。
    func unclaimedSources() async throws -> [UUID] {
        let claimed = claims.values.reduce(into: Set<UUID>()) { $0.formUnion($1.ids) }
        return try await source.list().map(\.transferID).filter { startupSources.contains($0) && !claimed.contains($0) }
    }
    private init(directory: URL, quotaBytes: UInt64) throws {
        let lease = try TransferLibraryLease(directory: directory)
        self.quotaBytes = quotaBytes
        shelfDirectory = directory.appendingPathComponent("ShelfSessions", isDirectory: true)
        if FileManager.default.fileExists(atPath: shelfDirectory.path) { try FileManager.default.removeItem(at: shelfDirectory) }
        source = try TransferSourceStore(directory: directory.appendingPathComponent("Source"), quotaBytes: quotaBytes)
        clipboardSource = try TransferSourceStore(directory: directory.appendingPathComponent("ClipboardSource"), quotaBytes: quotaBytes, discardPreviousSnapshots: true)
        dragSource = try TransferSourceStore(directory: directory.appendingPathComponent("DragSource"), quotaBytes: quotaBytes, discardPreviousSnapshots: true)
        receiver = try TransferReceiveStore(directory: directory.appendingPathComponent("Received"), quotaBytes: quotaBytes)
        self.lease = lease
    }
    @concurrent public static func open(directory: URL, quotaBytes: UInt64 = 1_073_741_824) async throws -> TransferLibrary {
        let library = try TransferLibrary(directory: directory, quotaBytes: quotaBytes)
        try await library.recordStartupSources()
        return library
    }
    private func recordStartupSources() async throws { startupSources = Set(try await source.list().map(\.transferID)) }
    public static func setAsideUnavailableCache(directory: URL) throws {
        guard directory.isFileURL, directory.lastPathComponent == "Transfers" else { throw TransferError.unsafeFile }
        let lease = try TransferLibraryLease(directory: directory)
        defer { withExtendedLifetime(lease) {} }
        let backup = directory.deletingLastPathComponent().appendingPathComponent("Transfers-Recovery-\(UUID())", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: backup)
    }
    public func close() async { await source.close(); await clipboardSource.close(); await dragSource.close(); await receiver.close(); lease = nil }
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
