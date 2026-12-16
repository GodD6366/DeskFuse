import AppKit
import DeskFuseCore
import Foundation

public enum NativeWorkflowError: Error, Equatable, Sendable {
    case closed
    case pasteUnavailable
    case clipboardChanged
    case emptyClipboard
    case noInput
    case invalidResult
    case publicationFailed
}

public struct NativeWorkflowSnapshot: Sendable {
    public let definitions: [WorkflowDefinition]
    public let bindings: [WorkflowShortcutBinding]
    public let conflicts: [WorkflowConflict]
    public let bindingError: String?
    public let digest: String
    public let localDeviceID: String

    public init(
        definitions: [WorkflowDefinition],
        bindings: [WorkflowShortcutBinding],
        conflicts: [WorkflowConflict],
        bindingError: String?,
        digest: String,
        localDeviceID: String
    ) {
        self.definitions = definitions
        self.bindings = bindings
        self.conflicts = conflicts
        self.bindingError = bindingError
        self.digest = digest
        self.localDeviceID = localDeviceID
    }
}

public struct NativeWorkflowRunRequest: Sendable {
    public let workflowID: String
    public let input: WorkflowInput
    public let outputMode: WorkflowOutputMode
    public let ownerID: UUID?

    public init(
        workflowID: String,
        input: WorkflowInput,
        outputMode: WorkflowOutputMode = .configured,
        ownerID: UUID? = nil
    ) {
        self.workflowID = workflowID
        self.input = input
        self.outputMode = outputMode
        self.ownerID = ownerID
    }
}

public struct NativeWorkflowPublication: Sendable {
    public let files: [URL]
    public let copied: Bool
    public let paste: NativeWorkflowPasteOutcome
    public let textFile: URL?

    public init(
        files: [URL],
        copied: Bool,
        paste: NativeWorkflowPasteOutcome = .notRequested,
        textFile: URL? = nil
    ) {
        self.files = files
        self.copied = copied
        self.paste = paste
        self.textFile = textFile
    }
}

/// Owns the app's workflow catalog, local shortcut bindings and one serial run
/// slot. Catalog access is actor-isolated; a run is handed to a detached task so
/// file, image and shortcut work never blocks the main actor.
public actor NativeWorkflowSession {
    private struct ActiveRun {
        let generation: UInt64
        let ownerID: UUID?
        let cancellation: WorkflowCancellationToken
        let task: Task<WorkflowExecutionResult, any Error>
    }

    public nonisolated let directory: URL
    private let catalogStore: WorkflowCatalogStore
    private let bindingStore: WorkflowShortcutBindingStore
    private let executor: WorkflowExecutor
    private let clipboardClient: ClipboardCaptureWorkerClient
    private var catalog: WorkflowCatalog
    private var activeRun: ActiveRun?
    private var runTail: Task<Void, Never>?
    private var catalogTail: Task<Void, any Error>?
    private var pendingCatalogMutations = 0
    private var generation: UInt64 = 0
    private var closed = false

    private init(
        directory: URL,
        catalogStore: WorkflowCatalogStore,
        bindingStore: WorkflowShortcutBindingStore,
        executor: WorkflowExecutor,
        clipboardClient: ClipboardCaptureWorkerClient,
        catalog: WorkflowCatalog
    ) {
        self.directory = directory
        self.catalogStore = catalogStore
        self.bindingStore = bindingStore
        self.executor = executor
        self.clipboardClient = clipboardClient
        self.catalog = catalog
    }

    @concurrent
    public static func open(
        directory: URL,
        localDeviceID: String,
        clipboardWorkerExecutable: URL = ClipboardCaptureWorkerClient.resolveExecutable(
            near: OCRWorkerClient.bundledExecutable
        )
    ) async throws -> NativeWorkflowSession {
        let catalogStore = try WorkflowCatalogStore(
            directory: directory.appendingPathComponent("Catalog", isDirectory: true),
            localDeviceID: localDeviceID
        )
        let catalog = try await catalogStore.load()
        let bindingStore = WorkflowShortcutBindingStore(
            directory: directory.appendingPathComponent("Shortcuts", isDirectory: true)
        )
        let executor = WorkflowExecutor(
            workspaceRoot: directory.appendingPathComponent("Runs", isDirectory: true),
            shortcutBindings: bindingStore
        )
        return NativeWorkflowSession(
            directory: directory,
            catalogStore: catalogStore,
            bindingStore: bindingStore,
            executor: executor,
            clipboardClient: ClipboardCaptureWorkerClient(executable: clipboardWorkerExecutable),
            catalog: catalog
        )
    }

    public func snapshot() throws -> NativeWorkflowSnapshot {
        try ensureOpen()
        let conflicts = catalog.document.conflicts.values.sorted { left, right in
            if left.record.key != right.record.key { return left.record.key < right.record.key }
            return left.id < right.id
        }
        let bindings: [WorkflowShortcutBinding]
        let bindingError: String?
        do {
            bindings = try bindingStore.bindings()
            bindingError = nil
        } catch {
            bindings = []
            bindingError = "本机快捷指令绑定文件损坏；工作流定义仍可编辑，但快捷指令步骤不能运行。"
        }
        return NativeWorkflowSnapshot(
            definitions: catalog.workflows,
            bindings: bindings,
            conflicts: conflicts,
            bindingError: bindingError,
            digest: catalog.digest(),
            localDeviceID: catalog.localDeviceID
        )
    }

    public func save(_ definition: WorkflowDefinition) async throws {
        try await mutateCatalog { try $0.save(definition) }
    }

    public func delete(workflowID: String) async throws {
        try await mutateCatalog { try $0.delete(workflowID: workflowID) }
    }

    public func restoreConflict(id: String) async throws {
        try await mutateCatalog { try $0.restoreConflict(id) }
    }

    public func syncCatalog() async throws -> WorkflowCatalog {
        if let catalogTail { _ = await catalogTail.result }
        try ensureOpen(); return catalog
    }
    public func mergeRemoteRecords(_ records: [WorkflowRecord]) async throws {
        try await mutateCatalog { _ = try $0.merge(records) }
    }
    private func mutateCatalog(_ mutation: @escaping @Sendable (inout WorkflowCatalog) throws -> Void) async throws {
        try ensureOpen(); try Task.checkCancellation()
        guard pendingCatalogMutations < 16 else { throw WorkflowError.capacityExceeded }
        pendingCatalogMutations += 1
        defer { pendingCatalogMutations -= 1 }
        let previous = catalogTail
        let task = Task {
            if let previous { _ = await previous.result }
            try self.ensureOpen()
            var next = self.catalog
            try mutation(&next)
            try await self.catalogStore.save(next)
            // The disk transaction has committed. Publish its exact value
            // before any subsequent queued mutation takes its snapshot.
            self.catalog = next
        }
        catalogTail = task
        try await task.value
        try ensureOpen()
    }

    public func bindShortcut(
        logicalID: String,
        identifier: String,
        name: String
    ) throws -> WorkflowShortcutBinding {
        try ensureOpen()
        let binding = try WorkflowShortcutBinding(
            logicalID: logicalID,
            identifier: identifier,
            name: name
        )
        try bindingStore.bind(binding)
        return binding
    }

    public func removeShortcutBinding(logicalID: String) throws {
        try ensureOpen()
        try bindingStore.remove(logicalID: logicalID)
    }

    public func listShortcuts() async throws -> [WorkflowShortcutDescriptor] {
        try ensureOpen()
        let runner = executor.shortcutRunner
        return try await Task.detached(priority: .userInitiated) {
            try runner.list()
        }.value
    }

    public nonisolated static func resultsDirectory(under directory: URL) -> URL {
        NativeWorkflowResultRetention.directory(under: directory)
    }

    /// Explicit inventory for detached workflow results. Nothing expires
    /// automatically: a file URL may outlive our clipboard in another process.
    public func retainedResults(
        protecting urls: [URL] = []
    ) async throws -> [NativeWorkflowRetainedResult] {
        try ensureOpen()
        let boardURLs = try await NativeWorkflowResultRetention.pasteboardFileURLs(
            pasteboardName: NSPasteboard.general.name.rawValue,
            client: clipboardClient
        )
        try ensureOpen()
        return try await NativeWorkflowResultRetention.inventory(
            baseDirectory: Self.resultsDirectory(under: directory),
            protectedURLs: urls + boardURLs
        )
    }

    /// Removes only the result IDs the caller names. Current clipboard URLs,
    /// explicit protected URLs and still-open staged runs are never removed.
    public func removeRetainedResults(
        _ ids: [UUID],
        protecting urls: [URL] = []
    ) async throws -> NativeWorkflowRetentionReport {
        try ensureOpen()
        let boardURLs = try await NativeWorkflowResultRetention.pasteboardFileURLs(
            pasteboardName: NSPasteboard.general.name.rawValue,
            client: clipboardClient
        )
        try ensureOpen()
        return try await NativeWorkflowResultRetention.remove(
            ids: ids,
            baseDirectory: Self.resultsDirectory(under: directory),
            protectedURLs: urls + boardURLs
        )
    }

    /// Runs the catalog snapshot taken at call time. A later edit cannot alter
    /// the plan. A new call cancels and waits for the previous run before it
    /// starts, matching the app's single-run clipboard boundary.
    public func run(_ request: NativeWorkflowRunRequest) async throws -> WorkflowExecutionResult {
        try ensureOpen()
        try Task.checkCancellation()
        let plan = try WorkflowExecutionPlan(
            catalog: catalog,
            workflowID: request.workflowID,
            outputMode: request.outputMode
        )

        generation &+= 1
        let runGeneration = generation
        let previous = activeRun
        DFLog.info("workflows", "run=\(runGeneration) started replacingPrevious=\(previous != nil)")
        previous?.cancellation.cancel()
        let cancellation = WorkflowCancellationToken()
        let executor = self.executor
        let prior = runTail
        let task = Task.detached(priority: .userInitiated) {
            if let prior { await prior.value }
            try cancellation.check()
            return try executor.execute(plan, input: request.input, cancellation: cancellation)
        }
        runTail = Task.detached { _ = await task.result }
        activeRun = ActiveRun(
            generation: runGeneration,
            ownerID: request.ownerID,
            cancellation: cancellation,
            task: task
        )

        do {
            let result = try await withTaskCancellationHandler {
                try await task.result.get()
            } onCancel: { cancellation.cancel() }
            try Task.checkCancellation()
            if runGeneration == generation, activeRun?.generation == runGeneration {
                activeRun = nil
            }
            guard runGeneration == generation else {
                result.lease?.close()
                throw WorkflowError.cancelled
            }
            DFLog.info("workflows", "run=\(runGeneration) completed")
            return result
        } catch {
            DFLog.warning("workflows", "run=\(runGeneration) stopped superseded=\(generation != runGeneration) errorType=\(type(of: error))")
            if runGeneration == generation, activeRun?.generation == runGeneration {
                activeRun = nil
            }
            throw error
        }
    }

    public func cancelActive(ownerID: UUID? = nil) async {
        if let ownerID, activeRun?.ownerID != ownerID { return }
        generation &+= 1
        let current = activeRun
        activeRun = nil
        current?.cancellation.cancel()
        if let current {
            _ = await current.task.result
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        generation &+= 1
        let current = activeRun
        activeRun = nil
        current?.cancellation.cancel()
        if let current {
            _ = await current.task.result
        }
        if let catalogTail { _ = await catalogTail.result }
        await catalogStore.close()
        bindingStore.close()
        await clipboardClient.close()
    }

    private func ensureOpen() throws {
        if closed { throw NativeWorkflowError.closed }
    }
}

public struct NativeWorkflowTemporaryInput: Sendable {
    public let url: URL
    public let directory: URL

    public init(url: URL, directory: URL) {
        self.url = url
        self.directory = directory
    }

    public func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

public enum NativeWorkflowClipboardInput {
    @concurrent
    public static func materializeImage(
        _ data: Data,
        type: String,
        baseDirectory: URL
    ) async throws -> NativeWorkflowTemporaryInput {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= WorkflowLimits.maximumImageBytes else {
            throw NativeWorkflowError.invalidResult
        }
        let directory = baseDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDirectory.path)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let url = directory.appendingPathComponent("clipboard.\(fileExtension(for: type))")
            try data.write(to: url, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return NativeWorkflowTemporaryInput(url: url, directory: directory)
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
    }

    private static func fileExtension(for type: String) -> String {
        switch type {
        case NSPasteboard.PasteboardType.png.rawValue: "png"
        case NSPasteboard.PasteboardType.tiff.rawValue: "tiff"
        case "public.jpeg": "jpg"
        case "public.heic": "heic"
        default: "img"
        }
    }
}

public struct NativeWorkflowStagedFile: Sendable {
    public let url: URL
    public let kind: TransferEntryKind
    public let byteCount: UInt64
    public let imageType: String?
    public let imageData: Data?

    public init(
        url: URL,
        kind: TransferEntryKind,
        byteCount: UInt64,
        imageType: String?,
        imageData: Data?
    ) {
        self.url = url
        self.kind = kind
        self.byteCount = byteCount
        self.imageType = imageType
        self.imageData = imageData
    }
}

public struct NativeWorkflowStagedResult: Sendable {
    public let directory: URL?
    public let files: [NativeWorkflowStagedFile]
    public let text: String
    public let presentation: WorkflowResultPresentation
    public let textFile: URL?

    public init(
        directory: URL?,
        files: [NativeWorkflowStagedFile],
        text: String,
        presentation: WorkflowResultPresentation,
        textFile: URL?
    ) {
        self.directory = directory
        self.files = files
        self.text = text
        self.presentation = presentation
        self.textFile = textFile
    }

    public init(directory: URL?, files: [NativeWorkflowStagedFile], text: String) {
        self.init(
            directory: directory,
            files: files,
            text: text,
            presentation: .text,
            textFile: nil
        )
    }

    public func remove() {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

public enum NativeWorkflowResultMaterializer {
    /// Copies every lease-owned result into a durable app directory before the
    /// pasteboard sees it. File URLs stay valid after the run lease is closed.
    @concurrent
    public static func stage(
        _ result: WorkflowExecutionResult,
        baseDirectory: URL,
        materializeText: Bool = false
    ) async throws -> NativeWorkflowStagedResult {
        try Task.checkCancellation()
        guard !result.files.isEmpty else {
            if materializeText {
                return try await stageText(result.text, baseDirectory: baseDirectory)
            }
            return NativeWorkflowStagedResult(
                directory: nil,
                files: [],
                text: result.text,
                presentation: .text,
                textFile: nil
            )
        }
        guard let lease = result.lease, !lease.isClosed else {
            throw WorkflowError.resultLeaseClosed
        }
        try lease.ensureOpen()
        let fileManager = FileManager.default
        var detachedDirectory: URL?
        let workspace = try WorkflowWorkspace(rootDirectory: baseDirectory)
        defer { workspace.close() }
        do {
            let urls = try result.files.map { file -> URL in
                guard isSingleComponent(file.relativePath),
                      file.url.standardizedFileURL == lease.rootURL.appendingPathComponent(file.relativePath).standardizedFileURL else { throw NativeWorkflowError.invalidResult }
                return file.url
            }
            let snapshot = try WorkflowSourceSnapshot.capture(urls)
            let imported = try workspace.importSources(snapshot, urls: urls, cancellation: WorkflowCancellationToken())
            try Task.checkCancellation(); try lease.ensureOpen()
            let directory = try workspace.detachResults()
            detachedDirectory = directory
            var staged: [NativeWorkflowStagedFile] = []
            var inlineTypes: [String: String] = [:]
            for image in result.presentation.images {
                inlineTypes[image.relativePath] = image.uniformTypeIdentifier
            }
            guard imported.count == result.files.count else {
                throw NativeWorkflowError.invalidResult
            }
            var inlineImageBytes: UInt64 = 0
            for (index, file) in imported.enumerated() {
                try Task.checkCancellation()
                let target = directory.appendingPathComponent(file.name, isDirectory: file.kind == .directory)

                var imageType: String?
                var imageData: Data?
                if let type = inlineTypes[result.files[index].relativePath] {
                    guard file.byteCount <= UInt64(WorkflowLimits.maximumImageBytes) - inlineImageBytes else {
                        throw WorkflowError.imageTooLarge
                    }
                    inlineImageBytes += file.byteCount
                    guard file.kind == .file,
                          file.byteCount <= UInt64(WorkflowLimits.maximumImageBytes),
                          let data = try? Data(contentsOf: target, options: .mappedIfSafe),
                          data.count <= WorkflowLimits.maximumImageBytes else {
                        throw NativeWorkflowError.invalidResult
                    }
                    imageType = type
                    imageData = data
                }
                staged.append(
                    NativeWorkflowStagedFile(
                        url: target,
                        kind: file.kind,
                        byteCount: file.byteCount,
                        imageType: imageType,
                        imageData: imageData
                    )
                )
            }
            return NativeWorkflowStagedResult(
                directory: directory,
                files: staged,
                text: result.text,
                presentation: result.presentation,
                textFile: nil
            )
        } catch {
            if let detachedDirectory { try? fileManager.removeItem(at: detachedDirectory) }
            throw error
        }
    }

    /// Materializes text under `result.txt` without requiring an execution
    /// lease. The returned directory is durable and can be handed to another
    /// process as an ordinary file URL.
    @concurrent
    public static func stageText(
        _ text: String,
        baseDirectory: URL
    ) async throws -> NativeWorkflowStagedResult {
        try Task.checkCancellation()
        let workspace = try WorkflowWorkspace(rootDirectory: baseDirectory)
        defer { workspace.close() }
        var detached: URL?
        do {
            let materialized = try WorkflowTextResultWriter.write(text, to: workspace)
            let directory = try workspace.detachResults()
            detached = directory
            let url = directory.appendingPathComponent(materialized.fileName)
            return NativeWorkflowStagedResult(
                directory: directory,
                files: [
                    NativeWorkflowStagedFile(
                        url: url,
                        kind: .file,
                        byteCount: materialized.byteCount,
                        imageType: nil,
                        imageData: nil
                    )
                ],
                text: text,
                presentation: .text,
                textFile: url
            )
        } catch {
            if let detached { try? FileManager.default.removeItem(at: detached) }
            throw error
        }
    }

    private static func isSingleComponent(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\\")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
