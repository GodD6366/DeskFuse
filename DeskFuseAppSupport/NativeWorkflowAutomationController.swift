import AppKit
import DeskFuseCore
import Foundation

/// App-facing owner of automatic workflow rules. It wires the pure rule engine
/// to Carbon hot keys, clipboard observation and the existing
/// `NativeWorkflowSession.run` path through injected closures.
@MainActor
public final class NativeWorkflowAutomationController {
    private final class ManualInputLease {
        let input: NativeWorkflowAutomationInput
        private var remainingConsumers: Int
        private var activeConsumers = 0
        private var cleaned = false

        init(input: NativeWorkflowAutomationInput, consumers: Int) {
            self.input = input
            self.remainingConsumers = max(0, consumers)
        }

        func begin() -> NativeWorkflowAutomationInput {
            remainingConsumers = max(0, remainingConsumers - 1)
            activeConsumers += 1
            return input
        }

        func end() {
            activeConsumers = max(0, activeConsumers - 1)
            cleanupIfDone()
        }

        func cancelRemaining() {
            remainingConsumers = 0
            cleanupIfDone()
        }

        private func cleanupIfDone() {
            guard !cleaned, remainingConsumers == 0, activeConsumers == 0 else { return }
            cleaned = true
            input.cleanup()
        }
    }

    private struct TriggerTarget {
        let target: NativeWorkflowPasteTarget?
        var generation: Int? = nil
        var admittedRuns: Set<UUID>? = nil
        var finishedRuns: Set<UUID> = []
    }

    private let store: WorkflowAutomationStore
    private let engine: WorkflowAutomationEngine
    private let hooks: NativeWorkflowAutomationHooks
    private let hotKeys: NativeWorkflowHotKeyCenter
    private let clipboardObserver: NativeWorkflowClipboardObserver
    private let clipboardInterval: Duration

    private var document = WorkflowAutomationDocument()
    public private(set) var isDocumentLoaded = false
    private var pumpTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    private var activityContinuations: [UUID: AsyncStream<WorkflowAutomationActivity>.Continuation] = [:]
    private var pendingManualInputs: [UUID: ManualInputLease] = [:]
    private var triggerTargets: [UUID: TriggerTarget] = [:]
    private var hotKeyFailures: [NativeWorkflowHotKeyRegistrationFailure] = []
    private var mutationInFlight = false
    private var isClosed = false
    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0
    private var runEpoch: UInt64 = 0
    private var performing = false
    private var performingRunID: UUID?
    private var cancellationsInFlight = 0

    public private(set) var isStarted = false
    public private(set) var lastError: String?

    /// Construction allocates no OS resources and registers no hot key.
    public init(
        directory: URL,
        hooks: NativeWorkflowAutomationHooks,
        clipboardInterval: Duration = .milliseconds(250),
        pasteboard: NSPasteboard = .general
    ) {
        self.store = WorkflowAutomationStore(directory: directory)
        self.engine = WorkflowAutomationEngine()
        self.hooks = hooks
        self.hotKeys = NativeWorkflowHotKeyCenter()
        self.clipboardObserver = NativeWorkflowClipboardObserver(pasteboard: pasteboard)
        self.clipboardInterval = clipboardInterval
    }

    /// Opens only the local document. No observation, hot keys or execution.
    public func loadDocument() async throws {
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        if isDocumentLoaded { return }
        guard !isStarting, !mutationInFlight else { throw NativeWorkflowAutomationError.busy }
        mutationInFlight = true
        defer { mutationInFlight = false }
        let generation = lifecycleGeneration
        let loaded = try await store.load()
        guard !isClosed, lifecycleGeneration == generation else { throw CancellationError() }
        document = loaded
        isDocumentLoaded = true
    }

    public func start() async throws {
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        guard !isStarted else { throw NativeWorkflowAutomationError.alreadyStarted }
        guard !isStarting else { throw NativeWorkflowAutomationError.busy }
        guard !mutationInFlight else { throw NativeWorkflowAutomationError.busy }
        isStarting = true
        defer { isStarting = false }
        lifecycleGeneration &+= 1
        runEpoch &+= 1
        performing = false
        let generation = lifecycleGeneration
        lastError = nil

        let loaded: WorkflowAutomationDocument
        do {
            loaded = try await store.load()
        } catch {
            report(error)
            throw error
        }
        guard lifecycleGeneration == generation else { throw CancellationError() }
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        document = loaded
        isDocumentLoaded = true
        do {
            try await engine.configure(loaded)
        } catch {
            report(error)
            throw error
        }
        guard lifecycleGeneration == generation else {
            await engine.reset()
            throw CancellationError()
        }

        let diagnostics = await engine.currentDiagnostics()
        guard lifecycleGeneration == generation else {
            await engine.reset()
            throw CancellationError()
        }
        emitDiagnostics(diagnostics)
        do {
            hotKeyFailures = try hotKeys.start(
                bindings: activeHotKeys(),
                onTrigger: { [weak self] bindingID in
                    self?.handleHotKey(bindingID)
                }
            )
            reportHotKeyFailures()
        } catch {
            hotKeyFailures = []
            report(error)
        }

        clipboardObserver.start(interval: clipboardInterval) { [weak self] snapshot in
            self?.handleClipboard(snapshot)
        }
        isStarted = true
        pumpTask = Task { @MainActor [weak self] in
            await self?.pump()
        }
        emit(.started)
    }

    /// Stops observation, unregisters every hot key, cancels the active run and
    /// drains queued work. The store stays open so `start` can be called again.
    public func stop() async {
        lifecycleGeneration &+= 1
        runEpoch &+= 1
        guard isStarted else { return }
        isStarted = false
        pumpTask?.cancel()
        hotKeys.stop()
        await clipboardObserver.stopAndWait()
        let engineActive = await engine.activeActivation()
        let hadActiveRun = performing || engineActive != nil
        runEpoch &+= 1
        runTask?.cancel()
        if hadActiveRun {
            await hooks.cancelActiveRun()
        }
        if let runTask {
            _ = await runTask.result
        }
        runTask = nil
        for lease in pendingManualInputs.values {
            lease.cancelRemaining()
        }
        pendingManualInputs.removeAll()
        triggerTargets.removeAll()
        await engine.reset()
        if let pumpTask {
            _ = await pumpTask.result
        }
        pumpTask = nil
        hotKeyFailures.removeAll()
        emit(.stopped)
    }

    public func shutdown() async {
        lifecycleGeneration &+= 1
        runEpoch &+= 1
        if isStarted { await stop() }
        guard !isClosed else { return }
        isClosed = true
        await engine.close()
        await store.close()
        for continuation in activityContinuations.values {
            continuation.finish()
        }
        activityContinuations.removeAll()
    }

    public func activities() -> AsyncStream<WorkflowAutomationActivity> {
        guard !isClosed else {
            return AsyncStream { $0.finish() }
        }
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let id = UUID()
            activityContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.activityContinuations[id] = nil
                }
            }
        }
    }

    public func snapshot() async -> NativeWorkflowAutomationSnapshot {
        NativeWorkflowAutomationSnapshot(
            rules: document.rules,
            hotKeys: document.hotKeys,
            grants: document.grants,
            diagnostics: await engine.currentDiagnostics(),
            hotKeyFailures: hotKeyFailures,
            activeRunID: await engine.activeActivation()?.runID,
            queuedRunCount: await engine.pendingCount(),
            isStarted: isStarted,
            lastError: lastError
        )
    }

    // MARK: - Rules

    public func upsertRule(_ rule: WorkflowAutomationRule) async throws {
        try rule.validate()
        try await mutate { document in
            if let index = document.rules.firstIndex(where: { $0.id == rule.id }) {
                document.rules[index] = rule
            } else {
                guard document.rules.count < WorkflowAutomationLimits.maximumRules else {
                    throw WorkflowAutomationError.capacityExceeded
                }
                document.rules.append(rule)
            }
            Self.sanitizeCrossReferences(in: &document)
        }
    }

    public func removeRule(id: String) async throws {
        try await mutate { document in
            guard document.rules.contains(where: { $0.id == id }) else {
                throw NativeWorkflowAutomationError.ruleNotFound(id)
            }
            document.rules.removeAll { $0.id == id }
            document.hotKeys.removeAll { $0.ruleID == id }
            document.grants = document.grants.compactMap { grant in
                var copy = grant
                copy.ruleIDs.removeAll { $0 == id }
                return copy.ruleIDs.isEmpty ? nil : copy
            }
        }
    }

    public func setRuleEnabled(_ id: String, enabled: Bool) async throws {
        try await mutate { document in
            guard let index = document.rules.firstIndex(where: { $0.id == id }) else {
                throw NativeWorkflowAutomationError.ruleNotFound(id)
            }
            if enabled, document.rules[index].trigger == .hotKey {
                guard let bindingIndex = document.hotKeys.firstIndex(where: {
                    $0.ruleID == id
                }) else {
                    throw NativeWorkflowAutomationError.hotKeyNotBound(id)
                }
                document.hotKeys[bindingIndex].isEnabled = true
            }
            document.rules[index].isEnabled = enabled
        }
    }

    public func bindHotKey(
        ruleID: String,
        hotKey: WorkflowHotKey
    ) async throws -> WorkflowAutomationHotKeyBinding {
        guard let rule = document.rules.first(where: { $0.id == ruleID }),
              rule.trigger == .hotKey else {
            throw NativeWorkflowAutomationError.invalidHotKeyTarget(ruleID)
        }
        let existingID = document.hotKeys.first(where: { $0.ruleID == ruleID })?.id
        let binding = try WorkflowAutomationHotKeyBinding(
            id: existingID ?? UUID().uuidString.lowercased(),
            ruleID: ruleID,
            hotKey: hotKey,
            isEnabled: true
        )
        try await mutate { document in
            document.hotKeys.removeAll {
                $0.ruleID == ruleID || $0.id == binding.id
            }
            document.hotKeys.append(binding)
        }
        return binding
    }

    public func removeHotKey(bindingID: String) async throws {
        try await mutate { document in
            guard let binding = document.hotKeys.first(where: { $0.id == bindingID }) else {
                throw NativeWorkflowAutomationError.hotKeyNotBound(bindingID)
            }
            document.hotKeys.removeAll { $0.id == bindingID }
            if let index = document.rules.firstIndex(where: { $0.id == binding.ruleID }) {
                document.rules[index].isEnabled = false
            }
        }
    }

    public func exportRules() throws -> Data {
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        guard !isStarting, !mutationInFlight else {
            throw NativeWorkflowAutomationError.busy
        }
        let exchange = try WorkflowAutomationExchange(rules: document.rules)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(exchange)
    }

    /// Imported rules are always persisted disabled. Hot keys and remote grants
    /// are never part of an exchange document.
    public func importRules(from data: Data) async throws -> WorkflowAutomationImportResult {
        try await mergeImportedRules(from: data)
    }

    /// Remote rule reception has the same inactive-by-default contract as a
    /// local file import. It never copies a grant.
    public func receiveRemoteRules(from data: Data) async throws -> WorkflowAutomationImportResult {
        try await mergeImportedRules(from: data)
    }

    // MARK: - Remote grants

    public func grantRemoteTrigger(
        peerID: String,
        sessionID: String,
        generation: UInt64,
        ruleIDs: Set<String>,
        expiresAt: Date? = nil
    ) async throws -> WorkflowAutomationRemoteGrant {
        guard !ruleIDs.isEmpty else { throw WorkflowAutomationError.invalidGrant }
        for ruleID in ruleIDs {
            guard document.rules.contains(where: {
                $0.id == ruleID && $0.trigger == .remote
            }) else {
                throw WorkflowAutomationError.invalidGrant
            }
        }
        let grant = try WorkflowAutomationRemoteGrant(
            peerID: peerID,
            sessionID: sessionID,
            generation: generation,
            ruleIDs: Array(ruleIDs),
            expiresAt: expiresAt
        )
        try await mutate(reapplyHotKeys: false) { document in
            document.grants.removeAll {
                $0.peerID == peerID && $0.sessionID == sessionID
            }
            guard document.grants.count < WorkflowAutomationLimits.maximumGrants else {
                throw WorkflowAutomationError.capacityExceeded
            }
            document.grants.append(grant)
        }
        return grant
    }

    public func revokeRemoteGrant(id: String) async throws {
        try await mutate(reapplyHotKeys: false) { document in
            guard document.grants.contains(where: { $0.id == id }) else {
                throw WorkflowAutomationError.invalidGrant
            }
            document.grants.removeAll { $0.id == id }
        }
    }

    // MARK: - Triggers

    /// Manual rules use the same engine and the same injected run/publication
    /// path as automatic rules. Passing an explicit input is limited to one
    /// targeted rule so the queued input has one clear owner.
    @discardableResult
    public func submitManual(
        ruleIDs: Set<String>? = nil,
        input: NativeWorkflowAutomationInput? = nil
    ) async throws -> WorkflowAutomationAdmission {
        guard isStarted else { throw NativeWorkflowAutomationError.notStarted }
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        if input != nil {
            guard let ruleIDs, ruleIDs.count == 1 else {
                throw NativeWorkflowAutomationError.unsupportedInputOverride
            }
        }

        let lifecycle = lifecycleGeneration
        let triggerTarget = hooks.capturePasteTarget()
        let effectiveTriggerTarget = input?.pasteTarget ?? triggerTarget
        let descriptor: WorkflowAutomationInput
        var clipboardGeneration: Int?
        if let input {
            descriptor = input.descriptor
        } else {
            let snapshot = try await currentClipboardSnapshot(allowOwnPublication: true)
            guard isStarted, !isClosed, lifecycleGeneration == lifecycle else {
                throw CancellationError()
            }
            descriptor = snapshot.input
            clipboardGeneration = snapshot.generation
        }

        let eventID = UUID()
        if let input {
            let leased = input.pasteTarget == nil
                ? NativeWorkflowAutomationInput(
                    descriptor: input.descriptor,
                    input: input.input,
                    pasteTarget: triggerTarget,
                    cleanup: input.cleanup
                )
                : input
            pendingManualInputs[eventID] = ManualInputLease(input: leased, consumers: 1)
        } else {
            triggerTargets[eventID] = TriggerTarget(target: triggerTarget, generation: clipboardGeneration)
        }

        do {
            let admission = try await engine.submitManual(
                ruleIDs: ruleIDs,
                input: descriptor,
                frontmostBundleID: effectiveTriggerTarget?.bundleIdentifier
                    ?? hooks.frontmostBundleID(),
                eventID: eventID
            )
            guard isStarted, !isClosed, lifecycleGeneration == lifecycle else {
                pendingManualInputs.removeValue(forKey: eventID)?.cancelRemaining()
                triggerTargets.removeValue(forKey: eventID)
                throw CancellationError()
            }
            if admission.activations.isEmpty,
               let lease = pendingManualInputs.removeValue(forKey: eventID) {
                lease.cancelRemaining()
            }
            if admission.activations.isEmpty {
                triggerTargets.removeValue(forKey: eventID)
            }
            emitAdmission(admission)
            return admission
        } catch {
            if let lease = pendingManualInputs.removeValue(forKey: eventID) {
                lease.cancelRemaining()
            }
            triggerTargets.removeValue(forKey: eventID)
            report(error)
            throw error
        }
    }

    @discardableResult
    public func submitRemote(
        peerID: String,
        sessionID: String,
        grantGeneration: UInt64,
        ruleIDs: Set<String>? = nil
    ) async throws -> WorkflowAutomationAdmission {
        guard isStarted else { throw NativeWorkflowAutomationError.notStarted }
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        let lifecycle = lifecycleGeneration
        let triggerTarget = hooks.capturePasteTarget()
        let snapshot = try await currentClipboardSnapshot(allowOwnPublication: false)
        guard isStarted, !isClosed, lifecycleGeneration == lifecycle else {
            throw CancellationError()
        }
        let eventID = UUID()
        triggerTargets[eventID] = TriggerTarget(target: triggerTarget, generation: snapshot.generation)
        do {
            let admission = try await engine.submitRemote(
                peerID: peerID,
                sessionID: sessionID,
                grantGeneration: grantGeneration,
                ruleIDs: ruleIDs,
                input: snapshot.input,
                frontmostBundleID: triggerTarget?.bundleIdentifier ?? hooks.frontmostBundleID(),
                eventID: eventID
            )
            guard isStarted, !isClosed, lifecycleGeneration == lifecycle else {
                triggerTargets.removeValue(forKey: eventID)
                throw CancellationError()
            }
            if admission.activations.isEmpty {
                triggerTargets.removeValue(forKey: eventID)
            }
            emitAdmission(admission)
            return admission
        } catch {
            triggerTargets.removeValue(forKey: eventID)
            report(error)
            throw error
        }
    }

    public func cancelActive() async {
        guard let runID = performingRunID else { return }
        _ = await cancel(runID: runID)
    }

    /// Check and close the precise run's gate before the first suspension.
    /// The scheduler cannot start a replacement while cancellation is draining.
    @discardableResult
    public func cancel(runID: UUID) async -> Bool {
        guard isStarted, performingRunID == runID, let task = runTask else { return false }
        cancellationsInFlight += 1
        defer { cancellationsInFlight -= 1 }
        runEpoch &+= 1
        task.cancel()
        await hooks.cancelActiveRun()
        await task.value
        return true
    }

    // MARK: - Scheduler

    private func pump() async {
        while !Task.isCancelled && isStarted {
            while cancellationsInFlight > 0, !Task.isCancelled, isStarted {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
            let epoch = runEpoch
            guard let activation = await engine.next() else {
                await engine.waitForWork()
                continue
            }
            guard !Task.isCancelled, isStarted, epoch == runEpoch else {
                await cancelBeforeStart(activation)
                if !isStarted || Task.isCancelled { return }
                continue
            }
            await execute(activation, epoch: epoch)
        }
    }

    private func execute(
        _ activation: WorkflowAutomationActivation,
        epoch: UInt64
    ) async {
        guard isStarted, !Task.isCancelled, epoch == runEpoch else {
            await cancelBeforeStart(activation)
            return
        }
        performing = true
        performingRunID = activation.runID
        DFLog.info("workflow-automation", "run=\(DFLog.tag(activation.runID.uuidString)) activated")
        emit(.activated(activation))
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.perform(activation, epoch: epoch)
        }
        runTask = task
        await task.value
        performing = false
        performingRunID = nil
        runTask = nil
    }

    private func perform(
        _ activation: WorkflowAutomationActivation,
        epoch: UInt64
    ) async {
        guard epoch == runEpoch, isStarted, !Task.isCancelled else {
            await cancelBeforeStart(activation)
            return
        }
        performing = true
        defer { finishTrigger(activation) }
        var actionIndex: Int?
        var outcome: WorkflowAutomationRunOutcome = .failed(
            actionIndex: nil,
            message: "未执行"
        )
        do {
            let (prepared, lease) = try await materializeInput(for: activation)
            guard epoch == runEpoch, isStarted, !Task.isCancelled else {
                throw CancellationError()
            }
            defer {
                if let lease {
                    lease.end()
                } else {
                    prepared.cleanup()
                }
            }

            let definitions = try await hooks.definitions()
            guard epoch == runEpoch, isStarted, !Task.isCancelled else {
                throw CancellationError()
            }
            var byID: [String: WorkflowDefinition] = [:]
            for definition in definitions {
                byID[definition.id] = definition
            }

            for (index, action) in activation.actions.enumerated() {
                actionIndex = index
                try Task.checkCancellation()
                try await engine.validateExecution(runID: activation.runID)
                guard let definition = byID[action.workflowID] else {
                    throw NativeWorkflowAutomationError.definitionNotFound(action.workflowID)
                }
                guard definition.enabled else {
                    throw NativeWorkflowAutomationError.definitionDisabled(action.workflowID)
                }
                emit(
                    .actionStarted(
                        runID: activation.runID,
                        ruleID: activation.ruleID,
                        actionIndex: index,
                        workflowID: action.workflowID
                    )
                )
                let result = try await hooks.run(
                    NativeWorkflowRunRequest(
                        workflowID: action.workflowID,
                        input: prepared.input,
                        outputMode: action.outputMode
                    )
                )
                do {
                    try Task.checkCancellation()
                    guard epoch == runEpoch, isStarted else {
                        throw CancellationError()
                    }
                    try await engine.validateExecution(runID: activation.runID)
                    let publication = try await hooks.publish(
                        result,
                        NativeWorkflowAutomationPublishContext(
                            runID: activation.runID,
                            ruleID: activation.ruleID,
                            workflowID: action.workflowID,
                            actionIndex: index,
                            origin: activation.origin,
                            depth: activation.depth,
                            frontmostBundleID: activation.frontmostBundleID,
                            pasteTarget: prepared.pasteTarget
                        )
                    )
                    result.lease?.close()
                    await engine.recordPublication(
                        runID: activation.runID,
                        clipboardGeneration: publication.clipboardGeneration,
                        digest: publication.contentDigest
                    )
                    emit(
                        .actionCompleted(
                            runID: activation.runID,
                            ruleID: activation.ruleID,
                            actionIndex: index,
                            workflowID: action.workflowID,
                            executedStepCount: result.executedStepCount
                        )
                    )
                } catch {
                    result.lease?.close()
                    throw error
                }
            }

            try Task.checkCancellation()
            actionIndex = nil
            outcome = .completed(actionCount: activation.actions.count)
        } catch is CancellationError {
            outcome = .cancelled(actionIndex: actionIndex)
        } catch WorkflowError.cancelled {
            outcome = .cancelled(actionIndex: actionIndex)
        } catch {
            outcome = .failed(actionIndex: actionIndex, message: Self.describe(error))
        }

        await engine.complete(runID: activation.runID, outcome: outcome)
        performing = false
        switch outcome {
        case .completed(let actionCount):
            DFLog.info("workflow-automation", "run=\(DFLog.tag(activation.runID.uuidString)) completed actions=\(actionCount)")
            emit(
                .completed(
                    runID: activation.runID,
                    ruleID: activation.ruleID,
                    actionCount: actionCount
                )
            )
        case .cancelled(let actionIndex):
            DFLog.info("workflow-automation", "run=\(DFLog.tag(activation.runID.uuidString)) cancelled")
            emit(
                .cancelled(
                    runID: activation.runID,
                    ruleID: activation.ruleID,
                    actionIndex: actionIndex
                )
            )
        case .failed(let actionIndex, let message):
            DFLog.warning("workflow-automation", "run=\(DFLog.tag(activation.runID.uuidString)) failed action=\(actionIndex.map { String($0) } ?? "none")")
            lastError = message
            emit(
                .failed(
                    runID: activation.runID,
                    ruleID: activation.ruleID,
                    actionIndex: actionIndex,
                    message: message
                )
            )
        }
    }

    // MARK: - Clipboard and hot keys

    private func handleClipboard(_ snapshot: NativeWorkflowClipboardObserver.Snapshot) {
        guard isStarted, !isClosed else { return }
        let lifecycle = lifecycleGeneration
        let eventID = UUID()
        triggerTargets[eventID] = TriggerTarget(target: snapshot.pasteTarget, generation: snapshot.generation)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.isStarted, !self.isClosed,
                  self.lifecycleGeneration == lifecycle else {
                self.triggerTargets.removeValue(forKey: eventID)
                return
            }
            let causation = await self.engine.causation(
                forClipboardGeneration: snapshot.generation
            )
            guard self.isStarted, !self.isClosed,
                  self.lifecycleGeneration == lifecycle else {
                self.triggerTargets.removeValue(forKey: eventID)
                return
            }
            do {
                let admission = try await self.engine.submitClipboard(
                    generation: snapshot.generation,
                    input: snapshot.input,
                    frontmostBundleID: snapshot.frontmostBundleID,
                    eventID: eventID,
                    causedByRunID: causation?.runID,
                    depth: causation.map { $0.depth + 1 } ?? 0
                )
                guard self.isStarted, !self.isClosed,
                      self.lifecycleGeneration == lifecycle else {
                    self.triggerTargets.removeValue(forKey: eventID)
                    return
                }
                if admission.activations.isEmpty {
                    self.triggerTargets.removeValue(forKey: eventID)
                }
                self.emitAdmission(admission)
            } catch {
                self.triggerTargets.removeValue(forKey: eventID)
                self.report(error)
            }
        }
    }

    private func handleHotKey(_ bindingID: String) {
        guard isStarted, !isClosed else { return }
        let lifecycle = lifecycleGeneration
        let triggerTarget = hooks.capturePasteTarget()
        let frontmost = triggerTarget?.bundleIdentifier ?? hooks.frontmostBundleID()
        Task { @MainActor [weak self] in
            guard let self, self.isStarted, !self.isClosed,
                  self.lifecycleGeneration == lifecycle else {
                return
            }
            let eventID = UUID()
            do {
                let snapshot = try await self.currentClipboardSnapshot(allowOwnPublication: true)
                guard self.isStarted, !self.isClosed,
                      self.lifecycleGeneration == lifecycle else {
                    return
                }
                self.triggerTargets[eventID] = TriggerTarget(target: triggerTarget, generation: snapshot.generation)
                let admission = try await self.engine.submitHotKey(
                    bindingID: bindingID,
                    input: snapshot.input,
                    frontmostBundleID: frontmost,
                    eventID: eventID
                )
                guard self.isStarted, !self.isClosed,
                      self.lifecycleGeneration == lifecycle else {
                    self.triggerTargets.removeValue(forKey: eventID)
                    return
                }
                if admission.activations.isEmpty {
                    self.triggerTargets.removeValue(forKey: eventID)
                }
                self.emitAdmission(admission)
            } catch {
                self.triggerTargets.removeValue(forKey: eventID)
                if !(error is CancellationError) {
                    self.report(error)
                }
            }
        }
    }

    // MARK: - Persistence and registration

    private func mutate(
        reapplyHotKeys: Bool = true,
        _ body: (inout WorkflowAutomationDocument) throws -> Void
    ) async throws {
        try await loadDocument()
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        guard !isStarting else { throw NativeWorkflowAutomationError.busy }
        guard !mutationInFlight else { throw NativeWorkflowAutomationError.busy }
        mutationInFlight = true
        defer { mutationInFlight = false }

        if isStarted {
            guard await !engine.isBusy() else {
                throw NativeWorkflowAutomationError.busy
            }
        }

        var gateHeld = false
        if isStarted {
            try await engine.beginConfigurationMutation()
            gateHeld = true
        }
        do {
            var next = document
            try body(&next)
            try next.validate()
            try await store.save(next)
            document = next

            if isStarted {
                try await engine.configure(next, preserveRuntimeState: true)
                emitDiagnostics(await engine.currentDiagnostics())
                if reapplyHotKeys {
                    applyHotKeys()
                }
            }
        } catch {
            if gateHeld {
                await engine.endConfigurationMutation()
            }
            report(error)
            throw error
        }
        if gateHeld {
            await engine.endConfigurationMutation()
        }
    }

    private func mergeImportedRules(from data: Data) async throws -> WorkflowAutomationImportResult {
        guard !isClosed else { throw NativeWorkflowAutomationError.closed }
        guard data.count <= WorkflowAutomationLimits.maximumDocumentBytes else {
            throw WorkflowAutomationError.capacityExceeded
        }
        let exchange: WorkflowAutomationExchange
        do {
            exchange = try JSONDecoder().decode(WorkflowAutomationExchange.self, from: data)
        } catch {
            throw NativeWorkflowAutomationError.invalidImport
        }

        var imported: [WorkflowAutomationRule] = []
        var skipped: [WorkflowAutomationSkip] = []
        try await mutate(reapplyHotKeys: false) { document in
            for rule in exchange.rules {
                let copy = rule.importedCopy()
                if document.rules.contains(where: { $0.id == copy.id }) {
                    skipped.append(
                        WorkflowAutomationSkip(
                            ruleID: copy.id,
                            reason: .duplicateRuleID
                        )
                    )
                    continue
                }
                guard document.rules.count < WorkflowAutomationLimits.maximumRules else {
                    throw WorkflowAutomationError.capacityExceeded
                }
                document.rules.append(copy)
                imported.append(copy)
            }
        }
        return WorkflowAutomationImportResult(imported: imported, skipped: skipped)
    }

    private func applyHotKeys() {
        guard isStarted else { return }
        let bindings = activeHotKeys()
        do {
            if hotKeys.isStarted {
                hotKeyFailures = try hotKeys.replace(bindings: bindings)
            } else {
                hotKeyFailures = try hotKeys.start(
                    bindings: bindings,
                    onTrigger: { [weak self] bindingID in
                        self?.handleHotKey(bindingID)
                    }
                )
            }
            reportHotKeyFailures()
        } catch {
            hotKeyFailures = []
            report(error)
        }
    }

    private func activeHotKeys() -> [WorkflowAutomationHotKeyBinding] {
        document.hotKeys.filter { binding in
            binding.isEnabled
                && document.rules.contains(where: {
                    $0.id == binding.ruleID
                        && $0.isEnabled
                        && $0.trigger == .hotKey
                })
        }
    }

    private static func sanitizeCrossReferences(
        in document: inout WorkflowAutomationDocument
    ) {
        var ruleByID: [String: WorkflowAutomationRule] = [:]
        for rule in document.rules {
            ruleByID[rule.id] = rule
        }
        document.hotKeys.removeAll { binding in
            ruleByID[binding.ruleID]?.trigger != .hotKey
        }
        document.grants = document.grants.compactMap { grant in
            var copy = grant
            copy.ruleIDs.removeAll { ruleID in
                ruleByID[ruleID]?.trigger != .remote
            }
            return copy.ruleIDs.isEmpty ? nil : copy
        }
    }

    private func currentClipboardSnapshot(
        allowOwnPublication: Bool
    ) async throws -> NativeWorkflowClipboardObserver.Snapshot {
        let lifecycle = lifecycleGeneration
        let snapshot = try await clipboardObserver.snapshotNow(
            allowOwnPublication: allowOwnPublication
        )
        guard isStarted, !isClosed, lifecycleGeneration == lifecycle else {
            throw CancellationError()
        }
        return snapshot
    }

    private func materializeInput(
        for activation: WorkflowAutomationActivation
    ) async throws -> (NativeWorkflowAutomationInput, ManualInputLease?) {
        if let lease = pendingManualInputs.removeValue(forKey: activation.eventID) {
            return (lease.begin(), lease)
        }
        let trigger = triggerTargets[activation.eventID]
        if let generation = trigger?.generation, !clipboardObserver.isCurrentGeneration(generation) {
            throw ClipboardCaptureError.changedDuringRead
        }
        let prepared = try await hooks.prepareInput(activation, trigger?.target)
        if let generation = trigger?.generation, !clipboardObserver.isCurrentGeneration(generation) {
            prepared.cleanup()
            throw ClipboardCaptureError.changedDuringRead
        }
        return (prepared, nil)
    }

    private func emit(_ activity: WorkflowAutomationActivity) {
        for continuation in activityContinuations.values {
            continuation.yield(activity)
        }
    }

    private func emitAdmission(_ admission: WorkflowAutomationAdmission) {
        if var trigger = triggerTargets[admission.eventID] {
            let runs = Set(admission.activations.map(\.runID))
            trigger.admittedRuns = runs
            if runs.isSubset(of: trigger.finishedRuns) { triggerTargets.removeValue(forKey: admission.eventID) }
            else { triggerTargets[admission.eventID] = trigger }
        }
        for skip in admission.skips {
            emit(.skipped(skip))
        }
    }

    private func finishTrigger(_ activation: WorkflowAutomationActivation) {
        guard var trigger = triggerTargets[activation.eventID] else { return }
        trigger.finishedRuns.insert(activation.runID)
        if let runs = trigger.admittedRuns, runs.isSubset(of: trigger.finishedRuns) {
            triggerTargets.removeValue(forKey: activation.eventID)
        } else { triggerTargets[activation.eventID] = trigger }
    }

    private func cancelBeforeStart(_ activation: WorkflowAutomationActivation) async {
        performing = false
        finishTrigger(activation)
        if let lease = pendingManualInputs.removeValue(forKey: activation.eventID) {
            lease.cancelRemaining()
        }
        await engine.complete(runID: activation.runID, outcome: .cancelled(actionIndex: nil))
        emit(
            .cancelled(
                runID: activation.runID,
                ruleID: activation.ruleID,
                actionIndex: nil
            )
        )
    }

    private func emitDiagnostics(_ diagnostics: [WorkflowAutomationDiagnostic]) {
        for diagnostic in diagnostics {
            emit(.diagnostic(diagnostic))
        }
    }

    private func reportHotKeyFailures() {
        for failure in hotKeyFailures {
            let message: String
            switch failure.error {
            case .conflict:
                message = "全局快捷键 \(failure.hotKey.displayName) 已被其他应用占用，规则未注册。"
            case .duplicate:
                message = "全局快捷键 \(failure.hotKey.displayName) 与其他本机绑定重复。"
            case .invalidKey:
                message = "全局快捷键无效。"
            case .notStarted:
                message = "热键中心尚未启动。"
            case .failed(let status):
                message = "全局快捷键注册失败（OSStatus \(status)）。"
            }
            lastError = message
            emit(
                .hotKeyConflict(
                    ruleID: failure.ruleID,
                    hotKey: failure.hotKey,
                    message: message
                )
            )
        }
    }

    private func report(_ error: any Error) {
        let message = Self.describe(error)
        lastError = message
        emit(.error(message))
    }

    private static func describe(_ error: any Error) -> String {
        if error is ClipboardCaptureError || error is ClipboardCaptureWorkerError {
            return HistoryPresentation.recovery(error)
        }
        if let error = error as? NativeWorkflowAutomationError {
            switch error {
            case .notStarted: return "自动规则控制器尚未启动。"
            case .alreadyStarted: return "自动规则控制器已经启动。"
            case .closed: return "自动规则控制器已关闭。"
            case .busy: return "自动规则正在执行或保存，请稍后再试。"
            case .emptyClipboard: return "当前剪贴板没有可用的文字、文件或图片。"
            case .ruleNotFound(let id): return "规则不存在：\(id)。"
            case .invalidHotKeyTarget(let id): return "规则 \(id) 不是快捷键触发，不能绑定全局快捷键。"
            case .hotKeyNotBound(let id): return "规则或绑定尚未配置全局快捷键：\(id)。"
            case .invalidImport: return "导入文件不是有效的自动规则文档。"
            case .definitionNotFound(let id): return "工作流不存在：\(id)。"
            case .definitionDisabled(let id): return "工作流已停用：\(id)。"
            case .unsupportedInputOverride: return "指定输入时只能针对一条手动规则运行。"
            }
        }
        if let error = error as? WorkflowAutomationError {
            switch error {
            case .invalidRule: return "自动规则字段无效。"
            case .invalidConditions: return "自动规则条件字段无效。"
            case .invalidAction: return "自动规则动作字段无效。"
            case .duplicateRule(let id): return "规则 ID 重复：\(id)。"
            case .invalidHotKey: return "全局快捷键字段无效。"
            case .duplicateHotKey: return "本机存在重复的全局快捷键绑定。"
            case .invalidGrant: return "远端授权无效，必须绑定 peer、session 和代次。"
            case .duplicateGrant: return "同一 peer/session/代次只能有一份本机授权。"
            case .invalidEvent: return "触发事件字段无效。"
            case .capacityExceeded: return "自动规则、快捷键、授权或队列超过本机上限。"
            case .corruptStore: return "本机自动规则文件损坏，未覆盖原文件。"
            case .busy: return "自动规则正在执行，暂不能修改。"
            case .closed: return "自动规则存储已关闭。"
            }
        }
        if let error = error as? NativeWorkflowHotKeyRegistrationError {
            switch error {
            case .notStarted: return "热键中心尚未启动。"
            case .duplicate: return "全局快捷键重复。"
            case .conflict: return "全局快捷键已被占用。"
            case .invalidKey: return "全局快捷键无效。"
            case .failed(let status): return "全局快捷键注册失败（OSStatus \(status)）。"
            }
        }
        if let error = error as? ClipboardCaptureError {
            switch error {
            case .timeout: return "读取剪贴板超过 500 毫秒，已终止采集。"
            case .tooLarge: return "剪贴板内容超过工作流输入上限，未读取。"
            case .changedDuringRead: return "读取期间剪贴板已变化，本次没有使用不完整的内容。"
            case .empty, .unsupported, .sensitive, .universalClipboard, .ownPublication, .multipleItems,
                 .fileTransferRequired:
                return "当前剪贴板没有可用的文字、文件或图片。"
            }
        }
        if let error = error as? ClipboardCaptureWorkerError {
            switch error {
            case .unavailable: return "剪贴板采集组件不可用，未回退到 App 进程内读取。"
            case .busy: return "上一项剪贴板采集尚未结束，请稍后重试。"
            case .invalidReply, .workerFailed: return "剪贴板采集组件没有返回完整结果，本次未读取内容。"
            }
        }
        if let error = error as? WorkflowError {
            switch error {
            case .cancelled: return "已取消。"
            case .workflowDisabled: return "工作流已停用。"
            case .workflowNotFound: return "工作流不存在。"
            default: return String(describing: error)
            }
        }
        if let error = error as? NativeWorkflowError {
            switch error {
            case .clipboardChanged: return "执行期间剪贴板已变化，结果没有覆盖当前内容。"
            case .emptyClipboard: return "当前剪贴板没有可用的文字、文件或图片。"
            case .noInput: return "没有可用的工作流输入。"
            case .closed: return "工作流会话已关闭。"
            case .publicationFailed: return "工作流结果未能发布。"
            default: return String(describing: error)
            }
        }
        if error is CancellationError { return "已取消。" }
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return description
        }
        return String(describing: error)
    }
}
