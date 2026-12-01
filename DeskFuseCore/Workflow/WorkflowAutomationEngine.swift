import Foundation

/// Serial, bounded scheduler for automatic workflow rules. It evaluates rules
/// but never executes a workflow itself; the host dequeues an activation and
/// calls the injected `NativeWorkflowSession.run` path.
public actor WorkflowAutomationEngine {
    private struct PublishedOutput {
        let runID: UUID
        let ruleID: String
        let depth: UInt32
        let clipboardGeneration: Int?
        let digest: String?
        let recordedAt: Date
    }

    private var rules: [WorkflowAutomationRule] = []
    private var hotKeys: [WorkflowAutomationHotKeyBinding] = []
    private var grants: [WorkflowAutomationRemoteGrant] = []
    private var diagnostics: [WorkflowAutomationDiagnostic] = []

    private var queue: [WorkflowAutomationActivation] = []
    private var active: WorkflowAutomationActivation?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private var lastActivation: [String: Date] = [:]
    private var recentEvents: [String: Date] = [:]
    private var published: [UUID: PublishedOutput] = [:]
    private var lastPublication: PublishedOutput?
    private var lastClipboardGeneration: Int?

    private var closed = false
    private var configurationMutation = false
    private let maximumQueuedRuns: Int
    private let now: @Sendable () -> Date

    public init(
        maximumQueuedRuns: Int = WorkflowAutomationLimits.maximumQueuedRuns,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maximumQueuedRuns = min(
            max(maximumQueuedRuns, 1),
            WorkflowAutomationLimits.maximumQueuedRuns
        )
        self.now = now
    }

    /// Used once at startup and after a persisted mutation. Reconfiguring while
    /// work is active is rejected instead of silently changing an in-flight
    /// plan.
    public func configure(
        _ document: WorkflowAutomationDocument,
        preserveRuntimeState: Bool = false
    ) throws {
        try ensureOpen()
        if !configurationMutation {
            try ensureIdle()
        }
        try document.validate()
        rules = document.rules
        hotKeys = document.hotKeys
        grants = document.grants
        if !preserveRuntimeState {
            lastActivation.removeAll()
            recentEvents.removeAll()
            published.removeAll()
            lastPublication = nil
            lastClipboardGeneration = nil
        }
        rebuildDiagnostics()
        resumeWaiters()
    }

    public func currentDocument() throws -> WorkflowAutomationDocument {
        try ensureOpen()
        return try WorkflowAutomationDocument(rules: rules, hotKeys: hotKeys, grants: grants)
    }

    public func replaceRules(_ values: [WorkflowAutomationRule]) throws {
        try ensureOpen()
        guard !configurationMutation else { throw WorkflowAutomationError.busy }
        try ensureIdle()
        let document = try WorkflowAutomationDocument(
            rules: values,
            hotKeys: hotKeys,
            grants: grants
        )
        try configure(document)
    }

    public func replaceHotKeys(_ values: [WorkflowAutomationHotKeyBinding]) throws {
        try ensureOpen()
        guard !configurationMutation else { throw WorkflowAutomationError.busy }
        try ensureIdle()
        let document = try WorkflowAutomationDocument(
            rules: rules,
            hotKeys: values,
            grants: grants
        )
        try configure(document)
    }

    public func replaceGrants(_ values: [WorkflowAutomationRemoteGrant]) throws {
        try ensureOpen()
        guard !configurationMutation else { throw WorkflowAutomationError.busy }
        try ensureIdle()
        let document = try WorkflowAutomationDocument(
            rules: rules,
            hotKeys: hotKeys,
            grants: values
        )
        try configure(document)
    }

    public func currentDiagnostics() -> [WorkflowAutomationDiagnostic] {
        diagnostics
    }

    public func isBusy() -> Bool {
        active != nil || !queue.isEmpty || configurationMutation
    }

    /// The controller holds this gate across its disk write so a new trigger
    /// cannot slip between "engine is idle" and "new document is installed".
    public func beginConfigurationMutation() throws {
        try ensureOpen()
        guard !configurationMutation else { throw WorkflowAutomationError.busy }
        try ensureIdle()
        configurationMutation = true
    }

    public func endConfigurationMutation() {
        configurationMutation = false
        resumeWaiters()
    }

    public func pendingCount() -> Int {
        queue.count + (active == nil ? 0 : 1)
    }

    public func activeActivation() -> WorkflowAutomationActivation? {
        active
    }

    public func submit(
        _ event: WorkflowAutomationEvent,
        targeting ruleIDs: Set<String>? = nil
    ) throws -> WorkflowAutomationAdmission {
        try ensureOpen()
        guard !configurationMutation else { throw WorkflowAutomationError.busy }
        let date = now()
        prune(date)
        try event.validate()

        if event.origin.depth > WorkflowAutomationLimits.maximumDepth {
            return rejected(
                event.id,
                WorkflowAutomationSkip(
                    reason: .depthExceeded,
                    detail: "depth=\(event.origin.depth)"
                )
            )
        }

        // A clipboard generation equal to our own published output is allowed
        // to feed other rules at depth + 1, but the rule that produced it may
        // not re-trigger itself.
        var causingRuleID: String?
        if let causedBy = event.origin.causedByRunID {
            guard let publication = published[causedBy]
                    ?? (lastPublication?.runID == causedBy ? lastPublication : nil) else {
                return rejected(
                    event.id,
                    WorkflowAutomationSkip(
                        reason: .echoSuppressed,
                        detail: "unknown causation run"
                    )
                )
            }
            causingRuleID = publication.ruleID
        } else if let publication = unattributedEcho(for: event) {
            return rejected(
                event.id,
                WorkflowAutomationSkip(
                    reason: .echoSuppressed,
                    detail: "output of rule \(publication.ruleID)"
                )
            )
        }

        if event.origin.kind == .clipboardChange,
           let generation = event.origin.clipboardGeneration,
           let last = lastClipboardGeneration,
           generation <= last {
            return rejected(
                event.id,
                WorkflowAutomationSkip(
                    reason: .staleClipboard,
                    detail: "generation=\(generation), last=\(last)"
                )
            )
        }
        if event.origin.kind == .clipboardChange,
           let generation = event.origin.clipboardGeneration,
           let publishedGeneration = lastPublication?.clipboardGeneration {
            if generation < publishedGeneration {
                return rejected(
                    event.id,
                    WorkflowAutomationSkip(
                        reason: .staleClipboard,
                        detail: "generation=\(generation), published=\(publishedGeneration)"
                    )
                )
            }
            if generation > publishedGeneration {
                lastPublication = nil
            }
        }

        let remoteGrant: WorkflowAutomationRemoteGrant?
        if event.origin.kind == .remote {
            guard let grant = matchingRemoteGrant(for: event, at: date) else {
                return rejected(
                    event.id,
                    WorkflowAutomationSkip(
                        reason: .remoteUnauthorized,
                        detail: "peer/session/generation has no local grant"
                    )
                )
            }
            remoteGrant = grant
        } else {
            remoteGrant = nil
        }

        if event.origin.kind != .manual {
            let fingerprint = fingerprint(for: event, targeting: ruleIDs)
            if let seen = recentEvents[fingerprint],
               date.timeIntervalSince(seen) < WorkflowAutomationLimits.eventDeduplicationSeconds {
                return rejected(
                    event.id,
                    WorkflowAutomationSkip(reason: .duplicateEvent)
                )
            }
            recentEvents[fingerprint] = date
        }

        if event.origin.kind == .clipboardChange,
           let generation = event.origin.clipboardGeneration {
            lastClipboardGeneration = generation
        }

        if let remoteGrant {
            return try evaluate(
                event,
                targeting: ruleIDs,
                causingRuleID: causingRuleID,
                remoteGrant: remoteGrant,
                at: date
            )
        }
        return try evaluate(
            event,
            targeting: ruleIDs,
            causingRuleID: causingRuleID,
            at: date
        )
    }

    public func submitManual(
        ruleIDs: Set<String>? = nil,
        input: WorkflowAutomationInput,
        frontmostBundleID: String?,
        eventID: UUID = UUID(),
        depth: UInt32 = 0,
        causedByRunID: UUID? = nil
    ) throws -> WorkflowAutomationAdmission {
        let event = WorkflowAutomationEvent(
            id: eventID,
            origin: WorkflowAutomationOrigin(
                kind: .manual,
                causedByRunID: causedByRunID,
                depth: depth
            ),
            frontmostBundleID: frontmostBundleID,
            input: input
        )
        return try submit(event, targeting: ruleIDs)
    }

    public func submitClipboard(
        generation: Int,
        input: WorkflowAutomationInput,
        frontmostBundleID: String?,
        eventID: UUID = UUID(),
        causedByRunID: UUID? = nil,
        depth: UInt32 = 0
    ) throws -> WorkflowAutomationAdmission {
        let event = WorkflowAutomationEvent(
            id: eventID,
            origin: WorkflowAutomationOrigin(
                kind: .clipboardChange,
                clipboardGeneration: generation,
                causedByRunID: causedByRunID,
                depth: depth
            ),
            frontmostBundleID: frontmostBundleID,
            input: input
        )
        return try submit(event)
    }

    public func submitHotKey(
        bindingID: String,
        input: WorkflowAutomationInput,
        frontmostBundleID: String?,
        eventID: UUID = UUID(),
        causedByRunID: UUID? = nil,
        depth: UInt32 = 0
    ) throws -> WorkflowAutomationAdmission {
        guard let binding = hotKeys.first(where: { $0.id == bindingID }) else {
            return rejected(
                eventID,
                WorkflowAutomationSkip(
                    reason: .missingHotKeyBinding,
                    detail: "binding \(bindingID) is not local"
                )
            )
        }
        guard binding.isEnabled else {
            return rejected(
                eventID,
                WorkflowAutomationSkip(
                    ruleID: binding.ruleID,
                    reason: .missingHotKeyBinding,
                    detail: "binding is disabled"
                )
            )
        }
        let event = WorkflowAutomationEvent(
            id: eventID,
            origin: WorkflowAutomationOrigin(
                kind: .hotKey,
                hotKeyBindingID: bindingID,
                causedByRunID: causedByRunID,
                depth: depth
            ),
            frontmostBundleID: frontmostBundleID,
            input: input
        )
        return try submit(event, targeting: [binding.ruleID])
    }

    public func submitRemote(
        peerID: String,
        sessionID: String,
        grantGeneration: UInt64,
        ruleIDs: Set<String>? = nil,
        input: WorkflowAutomationInput,
        frontmostBundleID: String?,
        eventID: UUID = UUID(),
        depth: UInt32 = 0
    ) throws -> WorkflowAutomationAdmission {
        let event = WorkflowAutomationEvent(
            id: eventID,
            origin: WorkflowAutomationOrigin(
                kind: .remote,
                peerID: peerID,
                sessionID: sessionID,
                grantGeneration: grantGeneration,
                depth: depth
            ),
            frontmostBundleID: frontmostBundleID,
            input: input
        )
        return try submit(event, targeting: ruleIDs)
    }

    /// Returns the activation that produced a clipboard generation. The host
    /// uses this to mark a subsequent clipboard event as a caused chain rather
    /// than an unrelated copy.
    public func causation(forClipboardGeneration generation: Int) -> WorkflowAutomationCausation? {
        prune(now())
        let publication = lastPublication.flatMap {
            $0.clipboardGeneration == generation ? $0 : nil
        } ?? published.values.first(where: {
            $0.clipboardGeneration == generation
        })
        guard let publication else {
            return nil
        }
        return WorkflowAutomationCausation(
            runID: publication.runID,
            ruleID: publication.ruleID,
            depth: publication.depth
        )
    }

    public func recordPublication(
        runID: UUID,
        clipboardGeneration: Int?,
        digest: String?
    ) {
        guard let activation = active, activation.runID == runID else { return }
        let date = now()
        let output = PublishedOutput(
            runID: runID,
            ruleID: activation.ruleID,
            depth: activation.depth,
            clipboardGeneration: clipboardGeneration,
            digest: digest,
            recordedAt: date
        )
        published[runID] = output
        lastPublication = output
        prune(date)
    }

    public func next() -> WorkflowAutomationActivation? {
        guard !closed, !configurationMutation, active == nil, !queue.isEmpty else {
            return nil
        }
        let next = queue.removeFirst()
        active = next
        return next
    }

    /// Admission can precede execution by other queued runs. Recheck expiry
    /// and session grants before each action and before publishing its output.
    public func validateExecution(runID: UUID) throws {
        guard !closed, let active, active.runID == runID else {
            throw WorkflowAutomationError.closed
        }
        if active.origin.kind == .remote {
            guard let peer = active.origin.peerID, let session = active.origin.sessionID,
                  let generation = active.origin.grantGeneration,
                  grants.contains(where: {
                      $0.isValid(peerID: peer, sessionID: session, generation: generation,
                                 ruleID: active.ruleID, at: now())
                  }) else { throw WorkflowAutomationError.invalidGrant }
        }
    }

    public func complete(runID: UUID, outcome: WorkflowAutomationRunOutcome) {
        guard active?.runID == runID else { return }
        _ = outcome
        active = nil
        resumeWaiters()
    }

    /// Suspends until there is queued work or the scheduler is reset. Only the
    /// controller pump should await this.
    public func waitForWork() async {
        if closed { return }
        if configurationMutation {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
            return
        }
        if !queue.isEmpty && active == nil { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func reset() {
        queue.removeAll()
        active = nil
        lastActivation.removeAll()
        recentEvents.removeAll()
        published.removeAll()
        lastPublication = nil
        lastClipboardGeneration = nil
        configurationMutation = false
        resumeWaiters()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        reset()
    }

    private func evaluate(
        _ event: WorkflowAutomationEvent,
        targeting: Set<String>?,
        causingRuleID: String?,
        remoteGrant: WorkflowAutomationRemoteGrant? = nil,
        at date: Date
    ) throws -> WorkflowAutomationAdmission {
        var activations: [WorkflowAutomationActivation] = []
        var skips: [WorkflowAutomationSkip] = []

        let ordered = rules.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
        }

        for rule in ordered {
            if let targeting, !targeting.contains(rule.id) {
                continue
            }
            guard rule.isEnabled else {
                if targeting != nil {
                    skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .disabled))
                }
                continue
            }
            guard trigger(rule.trigger, matches: event.origin.kind) else {
                if targeting != nil {
                    skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .triggerMismatch))
                }
                continue
            }
            if rule.trigger == .hotKey {
                guard let bindingID = event.origin.hotKeyBindingID,
                      hotKeys.contains(where: {
                          $0.id == bindingID && $0.ruleID == rule.id && $0.isEnabled
                      }) else {
                    skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .missingHotKeyBinding))
                    continue
                }
            }
            if rule.trigger == .remote {
                guard let remoteGrant,
                      let peerID = event.origin.peerID,
                      let sessionID = event.origin.sessionID,
                      let generation = event.origin.grantGeneration,
                      remoteGrant.isValid(
                          peerID: peerID,
                          sessionID: sessionID,
                          generation: generation,
                          ruleID: rule.id,
                          at: date
                      ) else {
                    skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .remoteUnauthorized))
                    continue
                }
            }
            if rule.id == causingRuleID {
                skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .echoSuppressed))
                continue
            }
            if active?.ruleID == rule.id
                || queue.contains(where: { $0.ruleID == rule.id }) {
                skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .alreadyQueued))
                continue
            }
            guard rule.conditions.matches(
                input: event.input,
                frontmostBundleID: event.frontmostBundleID
            ) else {
                skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .conditionsNotMatched))
                continue
            }
            if rule.cooldownMilliseconds > 0,
               let previous = lastActivation[rule.id],
               date.timeIntervalSince(previous) * 1000 < Double(rule.cooldownMilliseconds) {
                skips.append(WorkflowAutomationSkip(ruleID: rule.id, reason: .cooldown))
                continue
            }
            do {
                try rule.validate()
            } catch {
                skips.append(
                    WorkflowAutomationSkip(
                        ruleID: rule.id,
                        reason: .invalidRule,
                        detail: "规则验证失败"
                    )
                )
                continue
            }
            activations.append(
                WorkflowAutomationActivation(
                    eventID: event.id,
                    runID: UUID(),
                    ruleID: rule.id,
                    ruleName: rule.name,
                    origin: event.origin,
                    frontmostBundleID: event.frontmostBundleID,
                    input: event.input,
                    actions: rule.actions,
                    depth: event.origin.depth,
                    enqueuedAt: date
                )
            )
        }

        if activations.isEmpty {
            if skips.isEmpty {
                skips.append(WorkflowAutomationSkip(reason: .noMatchingRule))
            }
            return WorkflowAutomationAdmission(
                eventID: event.id,
                activations: [],
                skips: skips
            )
        }

        let pending = queue.count + (active == nil ? 0 : 1)
        guard pending + activations.count <= maximumQueuedRuns else {
            return rejected(
                event.id,
                WorkflowAutomationSkip(
                    reason: .queueFull,
                    detail: "queued=\(pending), incoming=\(activations.count), limit=\(maximumQueuedRuns)"
                )
            )
        }

        for activation in activations {
            lastActivation[activation.ruleID] = date
        }
        queue.append(contentsOf: activations)
        resumeWaiters()
        return WorkflowAutomationAdmission(
            eventID: event.id,
            activations: activations,
            skips: skips
        )
    }

    private func matchingRemoteGrant(
        for event: WorkflowAutomationEvent,
        at date: Date
    ) -> WorkflowAutomationRemoteGrant? {
        guard let peerID = event.origin.peerID,
              let sessionID = event.origin.sessionID,
              let generation = event.origin.grantGeneration else {
            return nil
        }
        return grants.first {
            $0.peerID == peerID
                && $0.sessionID == sessionID
                && $0.generation == generation
                && $0.expiresAt.map { date < $0 } ?? true
        }
    }

    private func unattributedEcho(for event: WorkflowAutomationEvent) -> PublishedOutput? {
        guard event.origin.kind == .clipboardChange,
              event.origin.causedByRunID == nil else {
            return nil
        }
        let candidates = (lastPublication.map { [$0] } ?? []) + Array(published.values)
        let date = now()
        for publication in candidates {
            if let publishedGeneration = publication.clipboardGeneration {
                if event.origin.clipboardGeneration == publishedGeneration {
                    return publication
                }
                continue
            }
            if let digest = event.input.digest,
               publication.digest == digest,
               date.timeIntervalSince(publication.recordedAt)
                   <= WorkflowAutomationLimits.publicationEchoSeconds {
                return publication
            }
        }
        return nil
    }

    private func fingerprint(
        for event: WorkflowAutomationEvent,
        targeting: Set<String>?
    ) -> String {
        var components = [
            event.origin.kind.rawValue,
            event.origin.clipboardGeneration.map(String.init) ?? "",
            event.origin.peerID ?? "",
            event.origin.sessionID ?? "",
            event.origin.grantGeneration.map(String.init) ?? "",
            event.origin.hotKeyBindingID ?? "",
            event.frontmostBundleID ?? "",
            event.input.contentType.rawValue,
            String(event.input.byteCount),
            event.input.digest ?? "",
        ]
        if let targeting {
            components.append(targeting.sorted().joined(separator: "\u{0}"))
        }
        return components.joined(separator: "\u{0}")
    }

    private func trigger(
        _ trigger: WorkflowAutomationTrigger,
        matches origin: WorkflowAutomationOrigin.Kind
    ) -> Bool {
        switch (trigger, origin) {
        case (.manual, .manual),
             (.clipboardChange, .clipboardChange),
             (.hotKey, .hotKey),
             (.remote, .remote):
            true
        default:
            false
        }
    }

    private func rejected(
        _ eventID: UUID,
        _ skip: WorkflowAutomationSkip
    ) -> WorkflowAutomationAdmission {
        WorkflowAutomationAdmission(
            eventID: eventID,
            activations: [],
            skips: [skip]
        )
    }

    private func rebuildDiagnostics() {
        let date = now()
        var values: [WorkflowAutomationDiagnostic] = []
        for rule in rules where rule.isEnabled {
            switch rule.trigger {
            case .hotKey:
                let hasBinding = hotKeys.contains {
                    $0.ruleID == rule.id && $0.isEnabled
                }
                if !hasBinding {
                    values.append(
                        WorkflowAutomationDiagnostic(
                            ruleID: rule.id,
                            kind: .missingHotKeyBinding,
                            message: "规则已启用，但本机没有可注册的全局快捷键绑定。"
                        )
                    )
                }
            case .remote:
                let hasGrant = grants.contains {
                    $0.ruleIDs.contains(rule.id)
                        && ($0.expiresAt.map { date < $0 } ?? true)
                }
                if !hasGrant {
                    values.append(
                        WorkflowAutomationDiagnostic(
                            ruleID: rule.id,
                            kind: .missingRemoteGrant,
                            message: "远端规则已启用，但本机尚未授予 peer/session/代次。"
                        )
                    )
                }
            case .manual, .clipboardChange:
                break
            }
            do {
                try rule.validate()
            } catch {
                values.append(
                    WorkflowAutomationDiagnostic(
                        ruleID: rule.id,
                        kind: .invalidRule,
                        message: "规则字段无效，不会执行。"
                    )
                )
            }
        }
        diagnostics = values
    }

    private func prune(_ date: Date) {
        let eventCutoff = date.addingTimeInterval(-WorkflowAutomationLimits.eventDeduplicationSeconds)
        recentEvents = recentEvents.filter { $0.value >= eventCutoff }
        if recentEvents.count > WorkflowAutomationLimits.maximumRecentEvents {
            let retained = recentEvents
                .sorted { $0.value > $1.value }
                .prefix(WorkflowAutomationLimits.maximumRecentEvents)
            recentEvents = Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0.value) })
        }
        let echoCutoff = date.addingTimeInterval(-WorkflowAutomationLimits.publicationEchoSeconds)
        published = published.filter { $0.value.recordedAt >= echoCutoff }
    }

    private func ensureIdle() throws {
        guard active == nil, queue.isEmpty else {
            throw WorkflowAutomationError.busy
        }
    }

    private func ensureOpen() throws {
        if closed { throw WorkflowAutomationError.closed }
    }

    private func resumeWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
