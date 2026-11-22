import Foundation

/// This Native core stage executes plain text only. Files, images, system
/// shortcuts and network replication remain separate integrations.
public enum WorkflowInput: Equatable, Sendable {
    case text(String)

    public var contentType: WorkflowContentType {
        .text
    }

    public var text: String {
        switch self {
        case .text(let value): value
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

public struct WorkflowExecutionResult: Equatable, Sendable {
    public let text: String
    public let output: WorkflowOutputDisposition
    public let executedStepCount: Int
    public let definitionID: String
    public let definitionRevision: WorkflowRevision?
    public let definitionDigest: String
    public let catalogDigest: String?
}

/// Cooperative cancellation for a synchronous text run. It is checked before
/// and after each step, during long replacement scans, and before output.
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

    public init(loopGuard: WorkflowLoopGuard = WorkflowLoopGuard()) {
        self.loopGuard = loopGuard
    }

    public func execute(
        _ plan: WorkflowExecutionPlan,
        input: WorkflowInput,
        cancellation: WorkflowCancellationToken = WorkflowCancellationToken()
    ) throws -> WorkflowExecutionResult {
        try cancellation.check()
        return try loopGuard.withExecution(of: plan.definition.id) {
            try Self.run(plan, input: input, cancellation: cancellation)
        }
    }

    private static func run(
        _ plan: WorkflowExecutionPlan,
        input: WorkflowInput,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowExecutionResult {
        guard plan.definition.inputType == .any || plan.definition.inputType == .text else {
            throw WorkflowError.unsupportedInputType
        }
        var text = input.text
        guard text.utf8.count <= plan.maximumTextBytes else {
            throw WorkflowError.textTooLarge
        }

        var executed = 0
        for (index, step) in plan.definition.steps.enumerated() {
            try cancellation.check()
            switch step.kind {
            case .textTrim:
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .textReplace:
                guard !step.find.isEmpty else { throw WorkflowError.emptyFind }
                let projected = try projectedReplacementBytes(
                    in: text,
                    find: step.find,
                    replacement: step.replacement,
                    limit: plan.maximumTextBytes,
                    cancellation: cancellation
                )
                guard projected <= UInt64(plan.maximumTextBytes) else {
                    throw WorkflowError.textTooLarge
                }
                text = text.replacingOccurrences(
                    of: step.find,
                    with: step.replacement,
                    options: [.literal]
                )
                guard text.utf8.count <= plan.maximumTextBytes else {
                    throw WorkflowError.textTooLarge
                }
            case .copy, .paste:
                // The output step is semantic only; the host performs the
                // pasteboard action after checking its own generation/focus.
                break
            default:
                throw WorkflowError.unsupportedStep(index: index, kind: step.kind)
            }
            try cancellation.check()
            executed += 1
        }

        try cancellation.check()
        guard executed == plan.definition.steps.count,
              let last = plan.definition.steps.last,
              last.kind == .copy || last.kind == .paste else {
            throw WorkflowError.invalidOutput
        }
        return WorkflowExecutionResult(
            text: text,
            output: plan.output,
            executedStepCount: executed,
            definitionID: plan.definition.id,
            definitionRevision: plan.definitionRevision,
            definitionDigest: plan.definitionDigest,
            catalogDigest: plan.catalogDigest
        )
    }

    /// Counts non-overlapping literal matches while projecting the final UTF-8
    /// size. The scan stops as soon as the result would exceed the run budget,
    /// so a small search string plus a large replacement cannot amplify memory
    /// without bound.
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
