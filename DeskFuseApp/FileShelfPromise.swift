import AppKit
import Darwin
import UniformTypeIdentifiers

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
        let provider = NSFilePromiseProvider(fileType: (type ?? .data).identifier, delegate: self)
        provider.userInfo = self
        return provider
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        source.lastPathComponent
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.writes }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping ((any Error)?) -> Void) {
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
        accepted = operation == .copy
        if accepted == false { cancellation.cancel() }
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
