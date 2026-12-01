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
    public let pasteTarget: NativeWorkflowPasteTarget?
    public let cleanup: @Sendable () -> Void

    public init(
        descriptor: WorkflowAutomationInput,
        input: WorkflowInput,
        pasteTarget: NativeWorkflowPasteTarget? = nil,
        cleanup: @escaping @Sendable () -> Void = {}
    ) {
        self.descriptor = descriptor
        self.input = input
        self.pasteTarget = pasteTarget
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
    public let pasteTarget: NativeWorkflowPasteTarget?

    public init(
        runID: UUID,
        ruleID: String,
        workflowID: String,
        actionIndex: Int,
        origin: WorkflowAutomationOrigin,
        depth: UInt32,
        frontmostBundleID: String?,
        pasteTarget: NativeWorkflowPasteTarget? = nil
    ) {
        self.runID = runID
        self.ruleID = ruleID
        self.workflowID = workflowID
        self.actionIndex = actionIndex
        self.origin = origin
        self.depth = depth
        self.frontmostBundleID = frontmostBundleID
        self.pasteTarget = pasteTarget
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
        WorkflowAutomationActivation,
        NativeWorkflowPasteTarget?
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
    public typealias PasteTargetProvider = @MainActor @Sendable () -> NativeWorkflowPasteTarget?

    public let prepareInput: InputProvider
    public let run: Runner
    public let publish: Publisher
    public let cancelActiveRun: Canceller
    public let definitions: DefinitionsProvider
    public let frontmostBundleID: FrontmostProvider
    public let capturePasteTarget: PasteTargetProvider

    public init(
        prepareInput: @escaping InputProvider,
        run: @escaping Runner,
        publish: @escaping Publisher,
        cancelActiveRun: @escaping Canceller,
        definitions: @escaping DefinitionsProvider,
        frontmostBundleID: @escaping FrontmostProvider,
        capturePasteTarget: @escaping PasteTargetProvider
    ) {
        self.prepareInput = prepareInput
        self.run = run
        self.publish = publish
        self.cancelActiveRun = cancelActiveRun
        self.definitions = definitions
        self.frontmostBundleID = frontmostBundleID
        self.capturePasteTarget = capturePasteTarget
    }
    /// Keeps the original injected-hook API source compatible. New app hooks
    /// also receive the target captured at the trigger boundary.
    public init(
        prepareInput: @escaping @Sendable (WorkflowAutomationActivation) async throws -> NativeWorkflowAutomationInput,
        run: @escaping Runner, publish: @escaping Publisher,
        cancelActiveRun: @escaping Canceller, definitions: @escaping DefinitionsProvider,
        frontmostBundleID: @escaping FrontmostProvider
    ) {
        self.init(prepareInput: { activation, _ in try await prepareInput(activation) },
                  run: run, publish: publish, cancelActiveRun: cancelActiveRun,
                  definitions: definitions, frontmostBundleID: frontmostBundleID,
                  capturePasteTarget: { NativeWorkflowPasteController.captureFrontmost() })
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
/// Accessibility, install an event tap or write the pasteboard. The main actor
/// never calls a provider reader; every text, image or file URL read runs in the
/// disposable worker and is discarded if the generation moved meanwhile.
@MainActor
public final class NativeWorkflowClipboardObserver {
    public struct Snapshot: Equatable, Sendable {
        public let generation: Int
        public let input: WorkflowAutomationInput
        public let frontmostBundleID: String?
        public let pasteTarget: NativeWorkflowPasteTarget?

        public init(
            generation: Int,
            input: WorkflowAutomationInput,
            frontmostBundleID: String?,
            pasteTarget: NativeWorkflowPasteTarget? = nil
        ) {
            self.generation = generation
            self.input = input
            self.frontmostBundleID = frontmostBundleID
            self.pasteTarget = pasteTarget
        }
    }

    public typealias ChangeHandler = @MainActor (Snapshot) -> Void

    private let pasteboard: NSPasteboard
    private var loopTask: Task<Void, Never>?
    private var changeHandler: ChangeHandler?
    private var lastGeneration: Int?
    private var lifecycle: UInt64 = 0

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
        let epoch = lifecycle
        let effectiveInterval = interval < .milliseconds(50)
            ? Duration.milliseconds(50)
            : interval
        lastGeneration = pasteboard.changeCount
        latestSnapshot = nil
        loopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    try await ContinuousClock().sleep(for: effectiveInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isRunning, self.lifecycle == epoch else { return }
                let generation = self.pasteboard.changeCount
                guard generation != self.lastGeneration else { continue }
                self.lastGeneration = generation
                let snapshot: Snapshot
                do {
                    snapshot = try await self.capture(
                        generation: generation,
                        allowOwnPublication: false
                    )
                } catch {
                    guard !Task.isCancelled, self.isRunning, self.lifecycle == epoch else { return }
                    self.latestSnapshot = nil
                    continue
                }
                guard !Task.isCancelled, self.isRunning, self.lifecycle == epoch,
                      self.pasteboard.changeCount == generation else {
                    self.latestSnapshot = nil
                    continue
                }
                self.latestSnapshot = snapshot
                self.changeHandler?(snapshot)
            }
        }
    }

    public func stop() {
        lifecycle &+= 1
        loopTask?.cancel()
        loopTask = nil
        changeHandler = nil
        isRunning = false
        lastGeneration = nil
        latestSnapshot = nil
    }

    public func stopAndWait() async {
        let previous = loopTask
        stop()
        await previous?.value
    }

    /// Reads the current pasteboard without emitting a change. This is used by
    /// manual and hot key triggers, where the current input is intentional.
    /// Manual triggers may read a publication this app previously copied.
    public func snapshotNow(allowOwnPublication: Bool) async throws -> Snapshot {
        let epoch = lifecycle
        let generation = pasteboard.changeCount
        let snapshot = try await capture(
            generation: generation,
            allowOwnPublication: allowOwnPublication
        )
        guard epoch == lifecycle else { throw CancellationError() }
        guard pasteboard.changeCount == generation else {
            throw ClipboardCaptureError.changedDuringRead
        }
        latestSnapshot = snapshot
        return snapshot
    }

    public func isCurrentGeneration(_ generation: Int) -> Bool {
        pasteboard.changeCount == generation
    }

    private func capture(
        generation: Int,
        allowOwnPublication: Bool
    ) async throws -> Snapshot {
        // Capture the target before awaiting the provider read. The publication
        // path uses this exact target rather than looking up a new frontmost app.
        let target = NativeWorkflowPasteController.captureFrontmost()
        let frontmost = target?.bundleIdentifier
        let capture = try await WorkflowClipboardCapture.shared.capture(
            pasteboardName: pasteboard.name.rawValue,
            allowOwnPublication: allowOwnPublication,
            expectedChangeCount: generation
        )
        guard capture.generation == generation,
              pasteboard.changeCount == generation else {
            throw ClipboardCaptureError.changedDuringRead
        }
        return Snapshot(
            generation: generation,
            input: capture.descriptor,
            frontmostBundleID: frontmost,
            pasteTarget: target
        )
    }
}
