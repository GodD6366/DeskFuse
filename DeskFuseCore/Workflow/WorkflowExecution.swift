import Darwin
import Foundation

public enum WorkflowInput: Equatable, Sendable {
    case text(String)
    /// User-selected files and folders. Their kind, manifest and private copies
    /// are established by the executor; nothing is written back to these URLs.
    case files([URL])

    public var contentType: WorkflowContentType {
        switch self {
        case .text: .text
        case .files: .files
        }
    }

    /// Legacy text accessor. It returns an empty string for a file run; use
    /// `urls` or the result's `files` for file inputs.
    public var text: String {
        switch self {
        case .text(let value): value
        case .files: ""
        }
    }

    public var urls: [URL] {
        switch self {
        case .text: []
        case .files(let values): values
        }
    }
}

public enum WorkflowOutputMode: String, Codable, Sendable {
    case configured
    case returnResult
}

/// The requested final disposition. The execution core never writes the
/// pasteboard or injects a paste; it returns this value to the host.
public enum WorkflowOutputDisposition: String, Codable, Sendable {
    case copy
    case paste
    case returnResult
}

/// A fixed snapshot of a definition. Later catalog edits cannot change a plan
/// that is already executing, and the digest ties the result to the exact steps
/// that ran.
public struct WorkflowExecutionPlan: Equatable, Sendable {
    public let definition: WorkflowDefinition
    public let definitionRevision: WorkflowRevision?
    public let definitionDigest: String
    public private(set) var catalogDigest: String?
    public let output: WorkflowOutputDisposition
    public let maximumTextBytes: Int

    public init(
        definition: WorkflowDefinition,
        revision: WorkflowRevision? = nil,
        outputMode: WorkflowOutputMode = .configured,
        maximumTextBytes: Int = WorkflowLimits.defaultTextBytes
    ) throws {
        try definition.validate()
        guard definition.enabled else { throw WorkflowError.workflowDisabled }
        guard maximumTextBytes >= 1, maximumTextBytes <= WorkflowLimits.maximumTextBytes else {
            throw WorkflowError.invalidExecutionLimit
        }
        let output: WorkflowOutputDisposition
        switch outputMode {
        case .configured:
            switch definition.steps.last?.kind {
            case .copy: output = .copy
            case .paste: output = .paste
            default: throw WorkflowError.invalidOutput
            }
        case .returnResult:
            output = .returnResult
        }
        self.definition = definition
        self.definitionRevision = revision
        self.definitionDigest = WorkflowCanonical.sha256Hex(WorkflowCanonical.definitionBytes(definition))
        self.catalogDigest = nil
        self.output = output
        self.maximumTextBytes = maximumTextBytes
    }

    public init(
        catalog: WorkflowCatalog,
        workflowID: String,
        outputMode: WorkflowOutputMode = .configured,
        maximumTextBytes: Int = WorkflowLimits.defaultTextBytes
    ) throws {
        guard let record = catalog.record(forWorkflowID: workflowID),
              let definition = record.definition else {
            throw WorkflowError.workflowNotFound
        }
        try self.init(
            definition: definition,
            revision: record.revision,
            outputMode: outputMode,
            maximumTextBytes: maximumTextBytes
        )
        catalogDigest = catalog.digest()
    }
}

public struct WorkflowResultFile: Equatable, Sendable {
    /// Top-level name inside the lease root. Directories keep their contents
    /// under this name.
    public let relativePath: String
    public let kind: TransferEntryKind
    public let byteCount: UInt64
    public let isImage: Bool
    public let url: URL
}

public struct WorkflowExecutionResult: Equatable, Sendable {
    public let text: String
    public let files: [WorkflowResultFile]
    /// How the host should publish the result. Image steps can force image
    /// bytes or a file reference; text runs carry the text kind.
    public let presentation: WorkflowResultPresentation
    public let output: WorkflowOutputDisposition
    public let executedStepCount: Int
    public let definitionID: String
    public let definitionRevision: WorkflowRevision?
    public let definitionDigest: String
    public let catalogDigest: String?
    /// Owns the private result directory. The host must keep it alive until it
    /// has materialized or transferred the result, then call `close()`.
    public let lease: WorkflowResultLease?
}

/// Cooperative cancellation for a synchronous run. It is checked before and
/// after each step, during text scans, copies, ZIP reads/writes, image fitting
/// and while a system shortcut child process is running.
public final class WorkflowCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func check() throws {
        if isCancelled { throw WorkflowError.cancelled }
    }
}

/// Prevents a workflow from recursively triggering itself on one thread and
/// bounds nested execution. Parallel runs on different threads remain allowed;
/// this is a loop guard, not a global mutual-exclusion lock.
public final class WorkflowLoopGuard: @unchecked Sendable {
    private struct State {
        var active: Set<String> = []
        var depth = 0
    }

    private let lock = NSLock()
    private var threads: [ObjectIdentifier: State] = [:]

    public init() {}

    public func withExecution<T>(of definitionID: String, _ body: () throws -> T) throws -> T {
        guard WorkflowIdentifierRules.isValid(definitionID) else {
            throw WorkflowError.invalidIdentifier
        }
        let threadID = ObjectIdentifier(Thread.current)
        lock.lock()
        var state = threads[threadID] ?? State()
        guard !state.active.contains(definitionID),
              state.depth < WorkflowLimits.maximumExecutionDepth else {
            lock.unlock()
            throw WorkflowError.recursiveExecution
        }
        state.active.insert(definitionID)
        state.depth += 1
        threads[threadID] = state
        lock.unlock()

        defer {
            lock.lock()
            var state = threads[threadID] ?? State()
            state.active.remove(definitionID)
            state.depth -= 1
            if state.depth <= 0 {
                threads.removeValue(forKey: threadID)
            } else {
                threads[threadID] = state
            }
            lock.unlock()
        }
        return try body()
    }
}

public struct WorkflowExecutor: Sendable {
    public let loopGuard: WorkflowLoopGuard
    public let workspaceRoot: URL
    public let shortcutBindings: WorkflowShortcutBindingStore?
    public let shortcutRunner: WorkflowShortcutRunner

    public init(
        loopGuard: WorkflowLoopGuard = WorkflowLoopGuard(),
        workspaceRoot: URL? = nil,
        shortcutBindings: WorkflowShortcutBindingStore? = nil,
        shortcutRunner: WorkflowShortcutRunner = WorkflowShortcutRunner()
    ) {
        self.loopGuard = loopGuard
        self.workspaceRoot = workspaceRoot
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("DeskFuseWorkflow", isDirectory: true)
        self.shortcutBindings = shortcutBindings
        self.shortcutRunner = shortcutRunner
    }

    public func execute(
        _ plan: WorkflowExecutionPlan,
        input: WorkflowInput,
        cancellation: WorkflowCancellationToken = WorkflowCancellationToken()
    ) throws -> WorkflowExecutionResult {
        try cancellation.check()
        return try loopGuard.withExecution(of: plan.definition.id) {
            try run(plan, input: input, cancellation: cancellation)
        }
    }

    private func run(
        _ plan: WorkflowExecutionPlan,
        input: WorkflowInput,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowExecutionResult {
        switch input {
        case .text(let text):
            guard plan.definition.inputType == .any || plan.definition.inputType == .text else {
                throw WorkflowError.unsupportedInputType
            }
            return try runText(plan, text: text, cancellation: cancellation)
        case .files(let urls):
            guard plan.definition.inputType == .any
                    || plan.definition.inputType == .files
                    || plan.definition.inputType == .image else {
                throw WorkflowError.unsupportedInputType
            }
            return try runFiles(plan, urls: urls, cancellation: cancellation)
        }
    }

    // MARK: - Text

    private func runText(
        _ plan: WorkflowExecutionPlan,
        text: String,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowExecutionResult {
        guard text.utf8.count <= plan.maximumTextBytes else {
            throw WorkflowError.textTooLarge
        }
        let textOnly = plan.definition.steps.allSatisfy { step in
            switch step.kind {
            case .textTrim, .textReplace, .copy, .paste: true
            default: false
            }
        }
        if !textOnly {
            let workspace: WorkflowWorkspace
            do {
                workspace = try WorkflowWorkspace(rootDirectory: workspaceRoot)
            } catch let error as WorkflowError {
                throw error
            } catch {
                throw WorkflowError.unsafeWorkspace
            }
            return try runPipeline(
                plan,
                content: .text(text),
                source: nil,
                urls: [],
                workspace: workspace,
                cancellation: cancellation
            )
        }

        var text = text
        var executed = 0
        for (index, step) in plan.definition.steps.enumerated() {
            try cancellation.check()
            switch step.kind {
            case .textTrim:
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .textReplace:
                text = try Self.applyTextReplace(
                    step,
                    to: text,
                    limit: plan.maximumTextBytes,
                    cancellation: cancellation
                )
            case .copy, .paste:
                break
            default:
                throw WorkflowError.unsupportedStep(index: index, kind: step.kind)
            }
            try cancellation.check()
            executed += 1
        }
        return try Self.finish(
            plan,
            text: text,
            files: [],
            presentation: .text,
            lease: nil,
            executed: executed
        )
    }

    private static func applyTextReplace(
        _ step: WorkflowStep,
        to text: String,
        limit: Int,
        cancellation: WorkflowCancellationToken
    ) throws -> String {
        guard !step.find.isEmpty else { throw WorkflowError.emptyFind }
        let projected = try projectedReplacementBytes(
            in: text,
            find: step.find,
            replacement: step.replacement,
            limit: limit,
            cancellation: cancellation
        )
        guard projected <= UInt64(limit) else { throw WorkflowError.textTooLarge }
        let result = text.replacingOccurrences(
            of: step.find,
            with: step.replacement,
            options: [.literal]
        )
        guard result.utf8.count <= limit else { throw WorkflowError.textTooLarge }
        return result
    }

    // MARK: - Files

    private struct RunItem {
        var name: String
        var kind: TransferEntryKind
        var byteCount: UInt64
        var imageFormat: WorkflowImageFormat?
        var imageType: String?
        var outputShape: WorkflowImageOutputShape = .followSource
        var imageTargetBytes: UInt64?
        var imageQuality: Int = 85

        var isImage: Bool {
            kind == .file && (imageFormat != nil || WorkflowNames.isImageExtension(name))
        }
    }

    private enum RunContent {
        case text(String)
        case files([RunItem])
    }

    private func runFiles(
        _ plan: WorkflowExecutionPlan,
        urls: [URL],
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowExecutionResult {
        guard !urls.isEmpty else { throw WorkflowError.invalidSource }
        let snapshot = try WorkflowSourceSnapshot.capture(urls)
        if plan.definition.inputType == .image {
            guard urls.count == 1, snapshot.items.count == 1,
                  snapshot.items[0].kind == .file,
                  snapshot.items[0].byteCount <= UInt64(WorkflowImageLimits.maximumEncodedBytes) else {
                throw WorkflowError.unsupportedInputType
            }
        }
        try Self.requireOutsideSources(workspaceRoot, urls: urls)

        let workspace: WorkflowWorkspace
        do {
            workspace = try WorkflowWorkspace(rootDirectory: workspaceRoot)
        } catch let error as WorkflowError {
            throw error
        } catch {
            throw WorkflowError.unsafeWorkspace
        }
        do {
            let imported = try workspace.importSources(
                snapshot,
                urls: urls,
                cancellation: cancellation
            )
            if plan.definition.inputType == .image {
                guard let item = imported.first,
                      WorkflowImageProcessor.detectFormat(try Self.readStageData(item.name, in: workspace.stage, maximum: WorkflowImageLimits.maximumEncodedBytes)) != nil else {
                    throw WorkflowError.unsupportedInputType
                }
            }
            let content = RunContent.files(
                imported.map {
                    RunItem(
                        name: $0.name,
                        kind: $0.kind,
                        byteCount: $0.byteCount,
                        imageFormat: nil
                    )
                }
            )
            return try runPipeline(
                plan,
                content: content,
                source: snapshot,
                urls: urls,
                workspace: workspace,
                cancellation: cancellation
            )
        } catch {
            workspace.close()
            throw error
        }
    }

    private func runPipeline(
        _ plan: WorkflowExecutionPlan,
        content initial: RunContent,
        source: WorkflowSourceSnapshot?,
        urls: [URL],
        workspace: WorkflowWorkspace,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowExecutionResult {
        do {
            var content = initial
            var executed = 0
            for (index, step) in plan.definition.steps.enumerated() {
                try cancellation.check()
                switch step.kind {
                case .textTrim, .textReplace:
                    guard case .text(let current) = content else {
                        throw WorkflowError.textStepTypeMismatch(index: index)
                    }
                    let next = step.kind == .textTrim
                        ? current.trimmingCharacters(in: .whitespacesAndNewlines)
                        : try Self.applyTextReplace(
                            step,
                            to: current,
                            limit: plan.maximumTextBytes,
                            cancellation: cancellation
                        )
                    content = .text(next)
                case .rename:
                    guard case .files(var items) = content else {
                        throw WorkflowError.fileStepTypeMismatch(index: index)
                    }
                    let rename = try WorkflowRenamer.plan(
                        items: items.map {
                            WorkflowWorkspaceItem(
                                name: $0.name,
                                kind: $0.kind,
                                byteCount: $0.byteCount
                            )
                        },
                        step: step
                    )
                    try WorkflowRenamer.apply(
                        rename,
                        in: workspace.stage,
                        cancellation: cancellation
                    )
                    let targets = Dictionary(
                        uniqueKeysWithValues: rename.moves.map { ($0.from, $0.to) }
                    )
                    for itemIndex in items.indices {
                        if let next = targets[items[itemIndex].name] {
                            items[itemIndex].name = next
                        }
                    }
                    content = .files(items)
                case .zip:
                    guard case .files(let items) = content else {
                        throw WorkflowError.fileStepTypeMismatch(index: index)
                    }
                    let archive = try archive(
                        items: items,
                        definitionName: plan.definition.name,
                        in: workspace,
                        cancellation: cancellation
                    )
                    content = .files([archive])
                case .compress, .resize, .convert:
                    guard case .files(let items) = content else {
                        throw WorkflowError.imageStepTypeMismatch(index: index)
                    }
                    content = .files(
                        try applyImage(
                            step,
                            index: index,
                            items: items,
                            in: workspace,
                            cancellation: cancellation
                        )
                    )
                case .systemShortcut:
                    content = try runShortcut(
                        step,
                        index: index,
                        content: content,
                        textLimit: plan.maximumTextBytes,
                        in: workspace,
                        cancellation: cancellation
                    )
                case .copy, .paste:
                    break
                }
                try cancellation.check()
                executed += 1
            }

            if let source { try source.verify(urls) }
            switch content {
            case .text(let text):
                workspace.close()
                return try Self.finish(
                    plan,
                    text: text,
                    files: [],
                    presentation: .text,
                    lease: nil,
                    executed: executed
                )
            case .files(var items):
                guard !items.isEmpty else { throw WorkflowError.invalidOutput }
                try enforceFinalTargets(&items, in: workspace, cancellation: cancellation)
                if let source { try source.verify(urls) }
                let files = try items.map {
                    WorkflowResultFile(
                        relativePath: $0.name,
                        kind: $0.kind,
                        byteCount: $0.kind == .directory
                            ? try Self.totalBytes(of: $0.name, in: workspace.stage)
                            : $0.byteCount,
                        isImage: $0.isImage,
                        url: workspace.stageURL.appendingPathComponent($0.name)
                    )
                }
                let presentation = try Self.resultPresentation(for: items)
                let lease = WorkflowResultLease(workspace: workspace)
                return try Self.finish(
                    plan,
                    text: "",
                    files: files,
                    presentation: presentation,
                    lease: lease,
                    executed: executed
                )
            }
        } catch let error as WorkflowError {
            workspace.close()
            throw error
        } catch let error as TransferError {
            workspace.close()
            switch error {
            case .tooLarge, .insufficientDiskSpace:
                throw WorkflowError.capacityExceeded
            case .sourceChanged:
                throw WorkflowError.sourceChanged
            case .unsafeFile, .invalidPath, .nameConflict, .missingParent:
                throw WorkflowError.unsafeFileName
            default:
                throw WorkflowError.fileOperationFailed
            }
        } catch {
            workspace.close()
            throw WorkflowError.fileOperationFailed
        }
    }

    private static func requireOutsideSources(_ root: URL, urls: [URL]) throws {
        let rootPath = root.standardizedFileURL.path
        for url in urls {
            let source = url.standardizedFileURL.path
            if rootPath == source || rootPath.hasPrefix(source + "/") {
                throw WorkflowError.unsafeWorkspace
            }
        }
    }

    private static func finish(
        _ plan: WorkflowExecutionPlan,
        text: String,
        files: [WorkflowResultFile],
        presentation: WorkflowResultPresentation,
        lease: WorkflowResultLease?,
        executed: Int
    ) throws -> WorkflowExecutionResult {
        guard executed == plan.definition.steps.count,
              let last = plan.definition.steps.last,
              last.kind == .copy || last.kind == .paste else {
            throw WorkflowError.invalidOutput
        }
        return WorkflowExecutionResult(
            text: text,
            files: files,
            presentation: presentation,
            output: plan.output,
            executedStepCount: executed,
            definitionID: plan.definition.id,
            definitionRevision: plan.definitionRevision,
            definitionDigest: plan.definitionDigest,
            catalogDigest: plan.catalogDigest,
            lease: lease
        )
    }

    private static func resultPresentation(
        for items: [RunItem]
    ) throws -> WorkflowResultPresentation {
        var images: [WorkflowResultPresentation.Image] = []
        for item in items {
            let isImage = item.kind == .file && item.isImage
            switch item.outputShape {
            case .file:
                continue
            case .image:
                guard isImage else { throw WorkflowError.unsupportedInputType }
                guard item.byteCount <= UInt64(WorkflowLimits.maximumImageBytes) else {
                    throw WorkflowError.imageTooLarge
                }
                guard let type = WorkflowResultImageTypes.uniformTypeIdentifier(
                    forFileName: item.name,
                    format: item.imageFormat
                ) else { throw WorkflowError.unsupportedInputType }
                images.append(
                    .init(relativePath: item.name, uniformTypeIdentifier: type)
                )
            case .followSource:
                guard items.count == 1, isImage,
                      item.byteCount <= UInt64(WorkflowLimits.maximumImageBytes),
                      let type = WorkflowResultImageTypes.uniformTypeIdentifier(
                          forFileName: item.name,
                          format: item.imageFormat
                      ) else {
                    continue
                }
                images.append(
                    .init(relativePath: item.name, uniformTypeIdentifier: type)
                )
            }
        }
        return WorkflowResultPresentation(kind: .files, images: images)
    }

    // MARK: - Rename / ZIP

    private func archive(
        items: [RunItem],
        definitionName: String,
        in workspace: WorkflowWorkspace,
        cancellation: WorkflowCancellationToken
    ) throws -> RunItem {
        guard !items.isEmpty else { throw WorkflowError.invalidOutput }
        let base: String
        if items.count == 1 {
            base = WorkflowNames.split(items[0].name).base
        } else {
            base = Self.sanitizedArchiveName(definitionName)
        }
        var taken = Set(
            try workspace.stage.names(limit: WorkflowFileRules.maximumEntries)
                .map(WorkflowNames.collisionKey)
        )
        let name = try WorkflowNames.unique(base: base, extension: "zip", taken: &taken)
        var required: UInt64 = 0
        for item in items {
            let bytes = item.kind == .file
                ? item.byteCount
                : try Self.totalBytes(of: item.name, in: workspace.stage)
            let (sum, overflow) = required.addingReportingOverflow(bytes)
            guard !overflow else { throw WorkflowError.capacityExceeded }
            required = sum
        }
        try workspace.stage.requireAvailable(required)
        let count = try WorkflowZipWriter.create(
            in: workspace.stage,
            archiveName: name,
            items: items.map { .init(name: $0.name, kind: $0.kind) },
            cancellation: cancellation
        )
        for item in items {
            try cancellation.check()
            try Self.removeStageItem(item, in: workspace.stage)
        }
        try workspace.stage.synchronize()
        return RunItem(
            name: name,
            kind: .file,
            byteCount: count,
            imageFormat: nil,
            outputShape: .file
        )
    }

    private static func sanitizedArchiveName(_ value: String) -> String {
        let filtered = value.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || $0 == "/" || $0 == "\\"
                ? "-"
                : $0
        }
        let name = String(String.UnicodeScalarView(filtered))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "archive" : String(name.prefix(80))
    }

    // MARK: - Images

    private func applyImage(
        _ step: WorkflowStep,
        index: Int,
        items: [RunItem],
        in workspace: WorkflowWorkspace,
        cancellation: WorkflowCancellationToken
    ) throws -> [RunItem] {
        guard !items.isEmpty else { throw WorkflowError.invalidOutput }
        var updated = items
        var taken = Set(items.map { WorkflowNames.collisionKey($0.name) })
        for itemIndex in updated.indices {
            try cancellation.check()
            let item = updated[itemIndex]
            guard item.kind == .file else {
                throw WorkflowError.imageStepTypeMismatch(index: index)
            }
            guard item.byteCount <= UInt64(WorkflowImageLimits.maximumEncodedBytes) else {
                throw WorkflowError.imageTooLarge
            }
            let data = try Self.readStageData(
                item.name,
                in: workspace.stage,
                maximum: WorkflowImageLimits.maximumEncodedBytes
            )
            guard WorkflowImageProcessor.detectFormat(data) != nil else {
                throw WorkflowError.imageStepTypeMismatch(index: index)
            }
            let output = try WorkflowImageProcessor.apply(
                step: step,
                data: data,
                cancellation: cancellation
            )
            taken.remove(WorkflowNames.collisionKey(item.name))
            let parts = WorkflowNames.split(item.name)
            let name = try WorkflowNames.unique(
                base: parts.base,
                extension: output.format.fileExtension,
                taken: &taken
            )
            try Self.writeStageData(name, data: output.data, in: workspace.stage)
            if name != item.name {
                try Self.removeStageItem(item, in: workspace.stage)
            }
            let target: UInt64?
            if step.kind == .compress, let requested = step.targetBytes {
                target = min(item.imageTargetBytes ?? requested, requested)
            } else {
                target = item.imageTargetBytes
            }
            let quality = step.kind == .resize ? item.imageQuality : Int(step.quality)
            updated[itemIndex] = RunItem(
                name: name,
                kind: .file,
                byteCount: UInt64(output.data.count),
                imageFormat: output.format,
                imageType: WorkflowResultImageTypes.uniformTypeIdentifier(
                    for: output.format
                ),
                outputShape: step.outputShape,
                imageTargetBytes: target,
                imageQuality: quality
            )
        }
        try workspace.stage.synchronize()
        return updated
    }

    private func enforceFinalTargets(
        _ items: inout [RunItem],
        in workspace: WorkflowWorkspace,
        cancellation: WorkflowCancellationToken
    ) throws {
        for index in items.indices {
            guard let target = items[index].imageTargetBytes,
                  items[index].kind == .file,
                  items[index].byteCount > target else {
                continue
            }
            try cancellation.check()
            let data = try Self.readStageData(
                items[index].name,
                in: workspace.stage,
                maximum: WorkflowImageLimits.maximumEncodedBytes
            )
            let step = WorkflowStep(
                kind: .compress,
                quality: UInt8(clamping: items[index].imageQuality),
                targetBytes: target
            )
            let output = try WorkflowImageProcessor.apply(
                step: step,
                data: data,
                cancellation: cancellation
            )
            let parts = WorkflowNames.split(items[index].name)
            let name = WorkflowNames.compose(
                base: parts.base,
                extension: output.format.fileExtension
            )
            guard WorkflowNames.isSafeComponent(name) else { throw WorkflowError.unsafeFileName }
            if name != items[index].name {
                guard try !workspace.stage.exists(name) else {
                    throw WorkflowError.unsafeFileName
                }
            }
            try Self.writeStageData(name, data: output.data, in: workspace.stage)
            if name != items[index].name {
                try Self.removeStageItem(items[index], in: workspace.stage)
                items[index].name = name
            }
            items[index].byteCount = UInt64(output.data.count)
            items[index].imageFormat = output.format
            items[index].imageType = WorkflowResultImageTypes.uniformTypeIdentifier(
                for: output.format
            )
        }
        try workspace.stage.synchronize()
    }

    // MARK: - Shortcuts

    private func runShortcut(
        _ step: WorkflowStep,
        index: Int,
        content: RunContent,
        textLimit: Int,
        in workspace: WorkflowWorkspace,
        cancellation: WorkflowCancellationToken
    ) throws -> RunContent {
        guard let bindings = shortcutBindings,
              let binding = try bindings.binding(forLogicalID: step.shortcutID) else {
            throw WorkflowError.shortcutNotBound
        }
        let declared: WorkflowContentType
        switch step.shortcutOutput {
        case .any:
            switch content {
            case .text: declared = .text
            case .files(let items):
                declared = items.count == 1 && items[0].isImage ? .image : .files
            }
        default:
            declared = step.shortcutOutput
        }

        let directory = try workspace.shortcutDirectory(index: index)
        var inputs: [URL] = []
        switch content {
        case .text(let text):
            let data = Data(text.utf8)
            guard data.count <= textLimit else {
                throw WorkflowError.textTooLarge
            }
            let input = directory.appendingPathComponent("input.txt")
            try data.write(to: input, options: [.atomic])
            inputs = [input]
        case .files(let items):
            inputs = items.map { workspace.stageURL.appendingPathComponent($0.name) }
        }
        let output = directory.appendingPathComponent(declared == .files ? "files" : "result")
        let request = WorkflowShortcutRunRequest(
            identifier: binding.identifier,
            inputURLs: inputs,
            outputURL: output,
            outputKind: declared
        )
        let result = try shortcutRunner.run(request, cancellation: cancellation)
        switch result {
        case .text(let text):
            guard declared == .text else { throw WorkflowError.shortcutOutputMismatch }
            guard text.utf8.count <= textLimit else {
                throw WorkflowError.textTooLarge
            }
            return .text(text)
        case .files(let urls):
            guard declared == .image || declared == .files, !urls.isEmpty else {
                throw WorkflowError.shortcutOutputMismatch
            }
            let snapshot = try WorkflowSourceSnapshot.capture(urls)
            let imported = try workspace.importSources(
                snapshot,
                urls: urls,
                cancellation: cancellation
            )
            var items = imported.map {
                RunItem(
                    name: $0.name,
                    kind: $0.kind,
                    byteCount: $0.byteCount,
                    imageFormat: nil
                )
            }
            if declared == .image {
                var taken = Set(
                    try workspace.stage.names(limit: WorkflowFileRules.maximumEntries)
                        .map(WorkflowNames.collisionKey)
                )
                for itemIndex in items.indices {
                    let data = try Self.readStageData(
                        items[itemIndex].name,
                        in: workspace.stage,
                        maximum: WorkflowImageLimits.maximumEncodedBytes
                    )
                    guard let format = WorkflowImageProcessor.detectFormat(data) else {
                        throw WorkflowError.shortcutOutputMismatch
                    }
                    items[itemIndex].imageFormat = format
                    items[itemIndex].imageType = WorkflowResultImageTypes
                        .uniformTypeIdentifier(for: format)
                    items[itemIndex].outputShape = .image
                    let previous = items[itemIndex].name
                    let previousKey = WorkflowNames.collisionKey(previous)
                    taken.remove(previousKey)
                    let parts = WorkflowNames.split(previous)
                    let name = try WorkflowNames.unique(
                        base: parts.base,
                        extension: format.fileExtension,
                        taken: &taken
                    )
                    if name != previous {
                        try workspace.stage.moveExclusive(
                            previous,
                            to: workspace.stage,
                            name: name
                        )
                        items[itemIndex].name = name
                    } else {
                        taken.insert(previousKey)
                    }
                }
            } else {
                for itemIndex in items.indices {
                    items[itemIndex].outputShape = .file
                }
            }
            if case .files(let previous) = content {
                for item in previous {
                    try Self.removeStageItem(item, in: workspace.stage)
                }
            }
            try workspace.stage.synchronize()
            return .files(
                items.map {
                    RunItem(
                        name: $0.name,
                        kind: $0.kind,
                        byteCount: $0.byteCount,
                        imageFormat: $0.imageFormat,
                        imageType: $0.imageType,
                        outputShape: $0.outputShape
                    )
                }
            )
        }
    }

    // MARK: - Stage helpers

    private static func readStageData(
        _ name: String,
        in stage: TransferDirectory,
        maximum: Int
    ) throws -> Data {
        let handle = try stage.openFile(name)
        defer { try? handle.close() }
        let signature = try TransferFileSignature(handle.fileDescriptor)
        guard signature.size >= 0, signature.size <= Int64(maximum) else {
            throw WorkflowError.fileTooLarge
        }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count == Int(signature.size),
              try TransferFileSignature(handle.fileDescriptor) == signature else {
            throw WorkflowError.sourceChanged
        }
        return data
    }

    private static func writeStageData(
        _ name: String,
        data: Data,
        in stage: TransferDirectory
    ) throws {
        let temporary = ".stage.\(UUID().uuidString)"
        try stage.write(temporary, data: data)
        do {
            try stage.move(temporary, to: stage, name: name)
        } catch {
            try? stage.removeFile(temporary)
            throw error
        }
    }

    private static func removeStageItem(_ item: RunItem, in stage: TransferDirectory) throws {
        switch item.kind {
        case .file:
            try stage.removeFile(item.name)
        case .directory:
            var remaining = WorkflowFileRules.maximumEntries * 2 + 16
            try stage.removeTree(item.name, remaining: &remaining)
        }
    }

    private static func totalBytes(of name: String, in stage: TransferDirectory) throws -> UInt64 {
        var total: UInt64 = 0
        var remaining = WorkflowFileRules.maximumEntries
        try measure(name, in: stage, depth: 1, total: &total, remaining: &remaining)
        return total
    }

    private static func measure(
        _ name: String,
        in directory: TransferDirectory,
        depth: Int,
        total: inout UInt64,
        remaining: inout Int
    ) throws {
        guard depth <= WorkflowFileRules.maximumDepth, remaining > 0 else {
            throw WorkflowError.capacityExceeded
        }
        remaining -= 1
        var info = stat()
        guard fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw WorkflowError.invalidSource
        }
        if info.st_mode & S_IFMT == S_IFDIR {
            let child = try directory.child(name)
            do {
                for childName in try child.names(limit: WorkflowFileRules.maximumEntries) {
                    try measure(
                        childName,
                        in: child,
                        depth: depth + 1,
                        total: &total,
                        remaining: &remaining
                    )
                }
            } catch {
                child.close()
                throw error
            }
            child.close()
        } else if info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 {
            total += UInt64(info.st_size)
        } else {
            throw WorkflowError.invalidSource
        }
    }

    /// Counts non-overlapping literal matches while projecting the final UTF-8
    /// size. The scan stops as soon as the result would exceed the run budget.
    private static func projectedReplacementBytes(
        in text: String,
        find: String,
        replacement: String,
        limit: Int,
        cancellation: WorkflowCancellationToken
    ) throws -> UInt64 {
        guard !find.isEmpty else { throw WorkflowError.emptyFind }
        let removed = UInt64(find.utf8.count)
        let added = UInt64(replacement.utf8.count)
        var projected = UInt64(text.utf8.count)
        var searchStart = text.startIndex
        var matches = 0
        while searchStart < text.endIndex,
              let range = text.range(of: find, options: [.literal], range: searchStart..<text.endIndex) {
            matches += 1
            if added > removed {
                projected += added - removed
            } else {
                projected -= min(projected, removed - added)
            }
            if projected > UInt64(limit) { return projected }
            searchStart = range.upperBound
            if matches.isMultiple(of: 1024) { try cancellation.check() }
        }
        return projected
    }
}
