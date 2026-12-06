import Darwin
import Foundation

public struct WorkflowWorkspaceItem: Equatable, Sendable {
    public let name: String
    public let kind: TransferEntryKind
    public let byteCount: UInt64
}

/// One run's private, owner-only directory tree. User sources are copied here
/// before any step runs, every step only mutates these copies, and results stay
/// alive until the caller explicitly closes the returned lease.
public final class WorkflowWorkspace: @unchecked Sendable {
    public let runID: UUID
    public let runURL: URL

    let stage: TransferDirectory
    private let run: TransferDirectory
    private let root: TransferDirectory
    private let lock = NSLock()
    private var closed = false

    public init(rootDirectory: URL) throws {
        guard rootDirectory.isFileURL else { throw WorkflowError.unsafeWorkspace }
        try Self.prepareRoot(rootDirectory)
        let root = try TransferDirectory(localURL: rootDirectory)
        let runID = UUID()
        let name = runID.uuidString
        guard mkdirat(root.descriptor, name, 0o700) == 0 else {
            root.close()
            throw WorkflowError.unsafeWorkspace
        }
        do {
            let run = try root.child(name)
            let stage = try run.child("stage", create: true)
            try root.synchronize()
            self.root = root
            self.run = run
            self.runID = runID
            self.runURL = rootDirectory.appendingPathComponent(name, isDirectory: true)
            self.stage = stage
        } catch {
            var remaining = WorkflowFileRules.maximumEntries + 8
            try? root.removeTree(name, remaining: &remaining)
            root.close()
            throw error
        }
    }

    /// Copies the captured tree into `stage` and returns the top-level display
    /// names. Two sources with the same name are imported as `name`, `name 2`.
    public func importSources(
        _ snapshot: WorkflowSourceSnapshot,
        urls: [URL],
        cancellation: WorkflowCancellationToken
    ) throws -> [WorkflowWorkspaceItem] {
        try ensureOpen()
        guard snapshot.items.count == urls.count else { throw WorkflowError.invalidSource }
        try stage.requireAvailable(snapshot.totalBytes)
        var taken = Set(
            try stage.names(limit: WorkflowFileRules.maximumEntries)
                .map(WorkflowNames.collisionKey)
        )
        var items: [WorkflowWorkspaceItem] = []
        for (index, node) in snapshot.items.enumerated() {
            try cancellation.check()
            let parts = node.kind == .file
                ? WorkflowNames.split(node.name)
                : (base: node.name, extension: "")
            let name = try WorkflowNames.unique(
                base: parts.base,
                extension: parts.extension,
                taken: &taken
            )
            let descriptor = open(
                urls[index].path,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
            guard descriptor >= 0 else { throw WorkflowError.invalidSource }
            do {
                try copy(
                    node: node,
                    source: descriptor,
                    name: name,
                    target: stage,
                    cancellation: cancellation
                )
            } catch {
                Darwin.close(descriptor)
                throw error
            }
            Darwin.close(descriptor)
            items.append(
                WorkflowWorkspaceItem(name: name, kind: node.kind, byteCount: node.byteCount)
            )
        }
        try stage.synchronize()
        try snapshot.verify(urls)
        return items
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        var remaining = WorkflowFileRules.maximumEntries * 2 + 16
        if let names = try? run.names(limit: remaining) {
            for name in names {
                try? run.removeTree(name, remaining: &remaining)
            }
        }
        run.close()
        stage.close()
        try? root.removeTree(runID.uuidString, remaining: &remaining)
        try? root.synchronize()
        root.close()
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var stageURL: URL {
        runURL.appendingPathComponent("stage", isDirectory: true)
    }

    /// Transfers the verified result tree into a durable sibling. Closing this
    /// workspace then removes only the now-empty run, never the detached tree.
    public func detachResults() throws -> URL {
        try ensureOpen()
        let name = "result-\(runID.uuidString)"
        try stage.synchronize()
        try run.moveExclusive("stage", to: root, name: name)
        try run.synchronize(); try root.synchronize()
        return runURL.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
    }

    func ensureOpen() throws {
        if isClosed { throw WorkflowError.workspaceClosed }
    }

    /// Private directory for a system shortcut's output. It is created lazily
    /// and never reuses a previous step's output path.
    func shortcutDirectory(index: Int) throws -> URL {
        try ensureOpen()
        let shortcuts: TransferDirectory
        if try run.exists("shortcuts") {
            shortcuts = try run.child("shortcuts")
        } else {
            shortcuts = try run.child("shortcuts", create: true)
        }
        let name = "step-\(index)"
        if try shortcuts.exists(name) { throw WorkflowError.unsafeWorkspace }
        let directory = try shortcuts.child(name, create: true)
        directory.close()
        shortcuts.close()
        return runURL
            .appendingPathComponent("shortcuts", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    private func copy(
        node: WorkflowSourceNode,
        source: Int32,
        name: String,
        target: TransferDirectory,
        cancellation: WorkflowCancellationToken
    ) throws {
        try cancellation.check()
        var info = stat()
        guard fstat(source, &info) == 0 else { throw WorkflowError.invalidSource }
        let signature = WorkflowSourceSignature(info)
        guard signature == node.signature else { throw WorkflowError.sourceChanged }

        if signature.isFile {
            try copyFile(
                source: source,
                node: node,
                name: name,
                target: target,
                cancellation: cancellation
            )
            return
        }
        guard signature.isDirectory else { throw WorkflowError.invalidSource }

        let directory = try target.child(name, create: true)
        do {
            for child in node.children {
                try cancellation.check()
                let descriptor = openat(
                    source,
                    child.diskName,
                    O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                )
                guard descriptor >= 0 else { throw WorkflowError.invalidSource }
                do {
                    try copy(
                        node: child,
                        source: descriptor,
                        name: child.name,
                        target: directory,
                        cancellation: cancellation
                    )
                } catch {
                    Darwin.close(descriptor)
                    directory.close()
                    throw error
                }
                Darwin.close(descriptor)
            }
        } catch {
            directory.close()
            throw error
        }
        directory.close()
    }

    private func copyFile(
        source: Int32,
        node: WorkflowSourceNode,
        name: String,
        target: TransferDirectory,
        cancellation: WorkflowCancellationToken
    ) throws {
        guard node.byteCount == node.signature.size else { throw WorkflowError.sourceChanged }
        let handle = try target.createFile(name)
        var written: UInt64 = 0
        let bufferSize = max(WorkflowFileRules.copyBufferBytes, 256 * 1024)
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        do {
            while true {
                try cancellation.check()
                let readCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(source, bytes.baseAddress, bufferSize)
                }
                guard readCount >= 0 else { throw WorkflowError.invalidSource }
                if readCount == 0 { break }
                guard UInt64(readCount) <= node.byteCount - written else {
                    throw WorkflowError.sourceChanged
                }
                let outFD = handle.fileDescriptor
                try buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var pos = 0
                    while pos < readCount {
                        let n = Darwin.write(outFD, base.advanced(by: pos), readCount - pos)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        guard n > 0 else { throw POSIXError(.EIO) }
                        pos += n
                    }
                }
                written += UInt64(readCount)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard written == node.byteCount else { throw WorkflowError.sourceChanged }
        var after = stat()
        guard fstat(source, &after) == 0,
              WorkflowSourceSignature(after) == node.signature else {
            throw WorkflowError.sourceChanged
        }
    }

    private func readChunk(_ descriptor: Int32, maximum: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maximum)
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.read(descriptor, bytes.baseAddress, maximum)
        }
        guard count >= 0 else { throw WorkflowError.invalidSource }
        if count == 0 { return Data() }
        return Data(buffer[0..<count])
    }

    private static func prepareRoot(_ directory: URL) throws {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard errno == ENOENT else { throw WorkflowError.unsafeWorkspace }
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
                throw WorkflowError.unsafeWorkspace
            }
            guard lstat(directory.path, &info) == 0 else { throw WorkflowError.unsafeWorkspace }
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else {
            throw WorkflowError.unsafeWorkspace
        }
    }
}

/// Result lifetime is owned by this lease. Closing removes the whole private
/// run directory; it never touches a user source.
public final class WorkflowResultLease: @unchecked Sendable, Equatable {
    public let id: UUID
    public let rootURL: URL

    private let workspace: WorkflowWorkspace
    private let lock = NSLock()
    private var closed = false

    init(workspace: WorkflowWorkspace) {
        self.id = workspace.runID
        self.rootURL = workspace.stageURL
        self.workspace = workspace
    }

    deinit {
        close()
    }

    public var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    public func ensureOpen() throws {
        if isClosed { throw WorkflowError.resultLeaseClosed }
    }

    public func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        workspace.close()
    }

    public static func == (lhs: WorkflowResultLease, rhs: WorkflowResultLease) -> Bool {
        lhs.id == rhs.id
    }
}
