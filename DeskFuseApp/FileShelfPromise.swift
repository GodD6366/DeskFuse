import AppKit
import Darwin
import os
import UniformTypeIdentifiers

/// Pasteboard provider that advertises both `NSFilePromiseProvider` (for promise-aware
/// destinations) and a promised `public.file-url` (for chat inputs, browsers, terminals,
/// editors, and Finder). For remote shelf-staged files under `ShelfSessions/`, materializes
/// a short-lived copy-on-write clone on demand so asynchronous uploaders can finish reading
/// even after the private shelf cache entry is consumed and removed.
final class FileShelfPasteboardProvider: NSFilePromiseProvider, @unchecked Sendable {
    static let shelfItem = NSPasteboard.PasteboardType("com.deskfuse.shelf-item")
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var sourceURL: URL?
        var providedFileURL = false
        var dropCloneDirectory: URL?
        var dropExportURL: URL?
    }

    override init() {
        super.init()
    }

    convenience init(fileType: String, delegate: any NSFilePromiseProviderDelegate, sourceURL: URL) {
        self.init(fileType: fileType, delegate: delegate)
        state.withLock { $0.sourceURL = sourceURL }
    }

    var didProvideFileURL: Bool {
        state.withLock { $0.providedFileURL }
    }

    func discardDropCloneIfUnused() {
        let dir = state.withLock { state -> URL? in
            let d = state.dropCloneDirectory
            state.dropCloneDirectory = nil
            state.dropExportURL = nil
            return d
        }
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    func scheduleDropCloneCleanup(after seconds: TimeInterval = 120) {
        let dir = state.withLock { $0.dropCloneDirectory }
        guard let dir else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if !types.contains(.fileURL) {
            types.append(.fileURL)
        }
        types.append(Self.shelfItem)
        return types
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type == .fileURL || type == Self.shelfItem { return [] }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == Self.shelfItem { return Data() }
        if type == .fileURL {
            guard let url = resolveFileURLForDrop() else { return nil }
            return (url as NSURL).pasteboardPropertyList(forType: .fileURL)
        }
        return super.pasteboardPropertyList(forType: type)
    }

    private func resolveFileURLForDrop() -> URL? {
        state.withLock { state in
            guard let sourceURL = state.sourceURL else { return nil }
            state.providedFileURL = true
            if let existing = state.dropExportURL { return existing }
            guard sourceURL.path.contains("/ShelfSessions/") else {
                state.dropExportURL = sourceURL
                return sourceURL
            }
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("DeskFuseShelfDrops", isDirectory: true)
            let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let dest = dir.appendingPathComponent(sourceURL.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.copyItem(at: sourceURL, to: dest)
                state.dropCloneDirectory = dir
                state.dropExportURL = dest
                return dest
            } catch {
                try? FileManager.default.removeItem(at: dir)
                state.dropExportURL = sourceURL
                return sourceURL
            }
        }
    }
}

final class FileShelfPromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private static let writes: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "DeskFuse.FileShelf.Promise"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    let source: URL
    private let cancellation = Progress(totalUnitCount: 1)
    private let onSuccess: @MainActor @Sendable ([URL]) -> Void
    private let onFailure: @MainActor @Sendable (String) -> Void
    private let promiseFlag = OSAllocatedUnfairLock(initialState: false)
    @MainActor private var activeProvider: FileShelfPasteboardProvider?
    @MainActor private var accepted: Bool?
    @MainActor private var write: Result<Void, Error>?
    @MainActor private var settled = false

    init(source: URL, onSuccess: @escaping @MainActor @Sendable ([URL]) -> Void,
         onFailure: @escaping @MainActor @Sendable (String) -> Void) {
        self.source = source
        self.onSuccess = onSuccess
        self.onFailure = onFailure
    }

    @MainActor func provider() -> NSFilePromiseProvider {
        let content = try? source.resourceValues(forKeys: [.contentTypeKey]).contentType
        let type = content.flatMap { $0.conforms(to: .directory) || $0.conforms(to: .data) ? $0 : nil }
        let provider = FileShelfPasteboardProvider(fileType: (type ?? .data).identifier, delegate: self, sourceURL: source)
        provider.userInfo = self
        activeProvider = provider
        return provider
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        promiseFlag.withLock { $0 = true }
        return source.lastPathComponent
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.writes }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping ((any Error)?) -> Void) {
        promiseFlag.withLock { $0 = true }
        let result = Result { try copy(to: url) }
        switch result {
        case .success: completionHandler(nil)
        case let .failure(error): completionHandler(error)
        }
        Task { @MainActor in
            write = result
            settle()
        }
    }

    @MainActor func ended(_ operation: NSDragOperation) {
        guard accepted == nil else { return }
        let delivered = !operation.intersection([.copy, .generic, .link]).isEmpty
        accepted = delivered
        if !delivered {
            cancellation.cancel()
            activeProvider?.discardDropCloneIfUnused()
            return
        }
        let usedPromise = promiseFlag.withLock { $0 }
        let usedFileURL = activeProvider?.didProvideFileURL == true
        if !usedPromise, usedFileURL {
            // Destination consumed the promised `public.file-url` directly (e.g. chat input,
            // browser upload box, terminal, editor, or Finder URL copy) rather than calling
            // `writePromiseTo`. Mark settled and keep any remote drop-clone alive briefly for
            // asynchronous readers/uploaders.
            settled = true
            activeProvider?.scheduleDropCloneCleanup()
            onSuccess([source])
            return
        }
        settle()
    }

    @MainActor private func settle() {
        guard !settled, accepted == true, let write else { return }
        settled = true
        switch write {
        case .success: onSuccess([source])
        case let .failure(error):
            let name = source.lastPathComponent
            if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSFileWriteFileExistsError {
                onFailure("“\(name)”未移出：目标已有同名项目，请选择其他位置。")
            } else {
                onFailure("“\(name)”未移出：\(error.localizedDescription)")
            }
        }
    }

    private func copy(to destination: URL) throws {
        guard !cancellation.isCancelled else { throw CocoaError(.userCancelled) }
        let manager = FileManager.default
        guard destination.isFileURL, source.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        if manager.fileExists(atPath: destination.path) { throw CocoaError(.fileWriteFileExists) }
        if try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            var relation: FileManager.URLRelationship = .other
            try manager.getRelationship(&relation, ofDirectoryAt: source.resolvingSymlinksInPath(), toItemAt: parent)
            guard relation == .other else { throw CocoaError(.fileWriteInvalidFileName) }
        }
        let staging = parent.appendingPathComponent(".deskfuse-\(UUID())", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? manager.removeItem(at: staging) }
        let payload = staging.appendingPathComponent("payload")
        try manager.copyItem(at: source, to: payload)
        guard !cancellation.isCancelled else { throw CocoaError(.userCancelled) }
        if renameatx_np(AT_FDCWD, payload.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw CocoaError(.fileWriteFileExists) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
