import AppKit
import DeskFuseCore
import Foundation

public enum NativeWorkflowAutomationError: Error, Equatable, Sendable {
    case notStarted
    case alreadyStarted
    case closed
    case busy
    case emptyClipboard
    case ruleNotFound(String)
    case invalidHotKeyTarget(String)
    case hotKeyNotBound(String)
    case invalidImport
    case definitionNotFound(String)
    case definitionDisabled(String)
    case unsupportedInputOverride
}

public struct NativeWorkflowAutomationInput: Sendable {
    public let descriptor: WorkflowAutomationInput
    public let input: WorkflowInput
    public let cleanup: @Sendable () -> Void

    public init(
        descriptor: WorkflowAutomationInput,
        input: WorkflowInput,
        cleanup: @escaping @Sendable () -> Void = {}
    ) {
        self.descriptor = descriptor
        self.input = input
        self.cleanup = cleanup
    }
}

public struct NativeWorkflowAutomationPublishContext: Sendable {
    public let runID: UUID
    public let ruleID: String
    public let workflowID: String
    public let actionIndex: Int
    public let origin: WorkflowAutomationOrigin
    public let depth: UInt32
    public let frontmostBundleID: String?

    public init(
        runID: UUID,
        ruleID: String,
        workflowID: String,
        actionIndex: Int,
        origin: WorkflowAutomationOrigin,
        depth: UInt32,
        frontmostBundleID: String?
    ) {
        self.runID = runID
        self.ruleID = ruleID
        self.workflowID = workflowID
        self.actionIndex = actionIndex
        self.origin = origin
        self.depth = depth
        self.frontmostBundleID = frontmostBundleID
    }
}

public struct NativeWorkflowAutomationPublication: Sendable {
    public let clipboardGeneration: Int?
    public let contentDigest: String?
    public let files: [URL]
    public let copied: Bool

    public init(
        clipboardGeneration: Int? = nil,
        contentDigest: String? = nil,
        files: [URL] = [],
        copied: Bool = false
    ) {
        self.clipboardGeneration = clipboardGeneration
        self.contentDigest = contentDigest
        self.files = files
        self.copied = copied
    }
}

/// The app supplies exactly the same run and publication operations used by a
/// manual run. The controller owns scheduling, cancellation and error reporting;
/// it never opens a second execution path.
public struct NativeWorkflowAutomationHooks: Sendable {
    public typealias InputProvider = @Sendable (
        WorkflowAutomationActivation
    ) async throws -> NativeWorkflowAutomationInput
    public typealias Runner = @Sendable (
        NativeWorkflowRunRequest
    ) async throws -> WorkflowExecutionResult
    public typealias Publisher = @Sendable (
        WorkflowExecutionResult,
        NativeWorkflowAutomationPublishContext
    ) async throws -> NativeWorkflowAutomationPublication
    public typealias Canceller = @Sendable () async -> Void
    public typealias DefinitionsProvider = @Sendable () async throws -> [WorkflowDefinition]
    public typealias FrontmostProvider = @MainActor @Sendable () -> String?

    public let prepareInput: InputProvider
    public let run: Runner
    public let publish: Publisher
    public let cancelActiveRun: Canceller
    public let definitions: DefinitionsProvider
    public let frontmostBundleID: FrontmostProvider

    public init(
        prepareInput: @escaping InputProvider,
        run: @escaping Runner,
        publish: @escaping Publisher,
        cancelActiveRun: @escaping Canceller,
        definitions: @escaping DefinitionsProvider,
        frontmostBundleID: @escaping FrontmostProvider
    ) {
        self.prepareInput = prepareInput
        self.run = run
        self.publish = publish
        self.cancelActiveRun = cancelActiveRun
        self.definitions = definitions
        self.frontmostBundleID = frontmostBundleID
    }
}

public struct NativeWorkflowAutomationSnapshot: Sendable {
    public let rules: [WorkflowAutomationRule]
    public let hotKeys: [WorkflowAutomationHotKeyBinding]
    public let grants: [WorkflowAutomationRemoteGrant]
    public let diagnostics: [WorkflowAutomationDiagnostic]
    public let hotKeyFailures: [NativeWorkflowHotKeyRegistrationFailure]
    public let activeRunID: UUID?
    public let queuedRunCount: Int
    public let isStarted: Bool
    public let lastError: String?

    public init(
        rules: [WorkflowAutomationRule],
        hotKeys: [WorkflowAutomationHotKeyBinding],
        grants: [WorkflowAutomationRemoteGrant],
        diagnostics: [WorkflowAutomationDiagnostic],
        hotKeyFailures: [NativeWorkflowHotKeyRegistrationFailure],
        activeRunID: UUID?,
        queuedRunCount: Int,
        isStarted: Bool,
        lastError: String?
    ) {
        self.rules = rules
        self.hotKeys = hotKeys
        self.grants = grants
        self.diagnostics = diagnostics
        self.hotKeyFailures = hotKeyFailures
        self.activeRunID = activeRunID
        self.queuedRunCount = queuedRunCount
        self.isStarted = isStarted
        self.lastError = lastError
    }
}

/// Polls the system pasteboard only on change count. It does not request
/// Accessibility, install an event tap or write the pasteboard. Reads happen on
/// the main actor because NSPasteboard is not thread-safe.
@MainActor
public final class NativeWorkflowClipboardObserver {
    public struct Snapshot: Equatable, Sendable {
        public let generation: Int
        public let input: WorkflowAutomationInput
        public let frontmostBundleID: String?

        public init(
            generation: Int,
            input: WorkflowAutomationInput,
            frontmostBundleID: String?
        ) {
            self.generation = generation
            self.input = input
            self.frontmostBundleID = frontmostBundleID
        }
    }

    public typealias ChangeHandler = @MainActor (Snapshot) -> Void

    private let pasteboard: NSPasteboard
    private var loopTask: Task<Void, Never>?
    private var changeHandler: ChangeHandler?
    private var lastGeneration: Int?

    public private(set) var latestSnapshot: Snapshot?
    public private(set) var isRunning = false

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public func start(
        interval: Duration = .milliseconds(250),
        onChange: @escaping ChangeHandler
    ) {
        stop()
        changeHandler = onChange
        isRunning = true
        let effectiveInterval = interval < .milliseconds(50)
            ? Duration.milliseconds(50)
            : interval
        lastGeneration = pasteboard.changeCount
        latestSnapshot = capture(generation: lastGeneration ?? pasteboard.changeCount)
        loopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await ContinuousClock().sleep(for: effectiveInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isRunning else { return }
                let generation = self.pasteboard.changeCount
                guard generation != self.lastGeneration else { continue }
                self.lastGeneration = generation
                guard let snapshot = self.capture(generation: generation) else {
                    self.latestSnapshot = nil
                    continue
                }
                self.latestSnapshot = snapshot
                self.changeHandler?(snapshot)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        changeHandler = nil
        isRunning = false
        lastGeneration = nil
        latestSnapshot = nil
    }

    /// Reads the current pasteboard without emitting a change. This is used by
    /// manual and hot key triggers, where the current input is intentional.
    public func snapshotNow() -> Snapshot? {
        let generation = pasteboard.changeCount
        let snapshot = capture(generation: generation)
        latestSnapshot = snapshot
        return snapshot
    }

    private func capture(generation: Int) -> Snapshot? {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            let bounded = Array(urls.prefix(WorkflowLimits.maximumFileEntries))
            let bytes = fileByteCount(bounded)
            let digestData = bounded
                .map(\.standardizedFileURL.absoluteString)
                .joined(separator: "\n")
                .data(using: .utf8) ?? Data()
            return Snapshot(
                generation: generation,
                input: WorkflowAutomationInput(
                    contentType: .files,
                    byteCount: bytes,
                    digest: WorkflowAutomationDigest.sha256Hex(digestData)
                ),
                frontmostBundleID: frontmost
            )
        }

        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            return Snapshot(
                generation: generation,
                input: WorkflowAutomationInput(
                    contentType: .text,
                    byteCount: data.count,
                    digest: data.count <= WorkflowAutomationLimits.maximumDigestBytes
                        ? WorkflowAutomationDigest.sha256Hex(data)
                        : nil
                ),
                frontmostBundleID: frontmost
            )
        }

        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pasteboard.data(forType: type) else { continue }
            return Snapshot(
                generation: generation,
                input: WorkflowAutomationInput(
                    contentType: .image,
                    byteCount: data.count,
                    digest: data.count <= WorkflowAutomationLimits.maximumDigestBytes
                        ? WorkflowAutomationDigest.sha256Hex(data)
                        : nil
                ),
                frontmostBundleID: frontmost
            )
        }

        return nil
    }

    private func fileByteCount(_ urls: [URL]) -> Int {
        var total = 0
        var entries = 0
        let limit = Int(WorkflowLimits.maximumFileTotalBytes)
        for url in urls {
            if entries >= WorkflowLimits.maximumFileEntries { break }
            entries += 1
            let values = try? url.resourceValues(forKeys: [
                .fileSizeKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
            ])
            guard values?.isSymbolicLink != true else { continue }
            if values?.isDirectory == true {
                let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey],
                    options: [.skipsPackageDescendants]
                )
                while let child = enumerator?.nextObject() as? URL,
                      entries < WorkflowLimits.maximumFileEntries {
                    entries += 1
                    let childValues = try? child.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                    guard childValues?.isSymbolicLink != true else { continue }
                    total += childValues?.fileSize ?? 0
                    if total >= limit { return limit }
                }
            } else {
                total += values?.fileSize ?? 0
            }
            if total >= limit { return limit }
        }
        return total
    }
}
