import DeskFuseCore
import Foundation

/// Receiver side of one authenticated main binding. It never starts a second
/// executor: admission and execution go through
/// `NativeWorkflowAutomationController.submitRemote`, which re-checks the local
/// grant and enqueues the existing automation run slot.
@MainActor
public final class NativeWorkflowRemoteReceiver {
    public struct Binding: Equatable, Sendable {
        public let peerID: String
        public let sessionID: String
        public let generation: UInt64

        public init(peerID: String, sessionID: String, generation: UInt64) {
            self.peerID = peerID
            self.sessionID = sessionID
            self.generation = generation
        }
    }

    public enum Event: Equatable, Sendable {
        case admitted(requestID: UUID, ruleID: String, runID: UUID)
        case rejected(requestID: UUID, code: WorkflowRemoteRejectionCode)
        case finished(requestID: UUID, runID: UUID, outcome: WorkflowRemoteOutcome)
        case abandoned(requestID: UUID, runID: UUID?)
    }

    private struct Pending {
        let request: WorkflowRemoteRequest
        var input: WorkflowAutomationInput
        var runID: UUID?
        var admissionSettled = false
        var admissionTimedOut = false
        var cancelRequested = false
        /// Terminal response is being built/materialized. The entry stays in
        /// `pending` so a duplicate request cannot be admitted again.
        var settling = false
        var admissionTimer: Task<Void, Never>?
        var resultTimer: Task<Void, Never>?
    }

    private struct Retained {
        let response: WorkflowRemoteResponse
        let at: ContinuousClock.Instant
    }

    public var onEvent: @MainActor (Event) -> Void = { _ in }
    /// Sends one Control message on the current binding. Message order is
    /// preserved by chaining on this MainActor.
    public var onSend: @MainActor (WorkflowRemoteMessage) async -> Void = { _ in }

    public let binding: Binding
    private let resultsDirectory: URL
    private let controller: @MainActor () -> NativeWorkflowAutomationController?
    private let manualRunActive: @MainActor () -> Bool
    private let isConnected: @MainActor () -> Bool

    private var authorizedRules: [String: String] = [:]
    private var pending: [UUID: Pending] = [:]
    private var runRequests: [UUID: UUID] = [:]
    private var earlyTerminals: [UUID: WorkflowAutomationRunOutcome] = [:]
    private var retained: [UUID: Retained] = [:]
    private var retainedOrder: [UUID] = []
    private var sendTail: Task<Void, Never>?
    private var lifecycle: UInt64 = 0
    private var closed = false

    private static let maximumRetained = WorkflowRemoteLimits.maximumRetainedRequests
    private static let retention: Duration = .milliseconds(
        Int64(WorkflowRemoteLimits.requestRetentionMilliseconds)
    )
    private static let resultWait: Duration = .milliseconds(
        Int64(WorkflowRemoteLimits.resultTimeoutMilliseconds)
    )

    public init(
        binding: Binding,
        resultsDirectory: URL,
        controller: @escaping @MainActor () -> NativeWorkflowAutomationController?,
        manualRunActive: @escaping @MainActor () -> Bool,
        isConnected: @escaping @MainActor () -> Bool
    ) {
        self.binding = binding
        self.resultsDirectory = resultsDirectory
        self.controller = controller
        self.manualRunActive = manualRunActive
        self.isConnected = isConnected
    }

    public var authorizedRuleCount: Int { authorizedRules.count }

    public func updateAuthorizedRules(_ rules: [WorkflowRemoteRuleDescriptor]) {
        authorizedRules = Dictionary(
            uniqueKeysWithValues: rules.prefix(WorkflowRemoteLimits.maximumAvailableRules).map {
                ($0.id, $0.name)
            }
        )
    }

    public func receive(_ message: WorkflowRemoteMessage) {
        guard !closed, isConnected() else { return }
        switch message {
        case .request(let request):
            handleRequest(request)
        case .cancel(let requestID):
            handleCancel(requestID)
        case .available, .response:
            break
        }
    }

    public func activity(_ activity: WorkflowAutomationActivity) {
        guard !closed else { return }
        switch activity {
        case let .completed(runID, _, actionCount):
            finish(runID: runID, outcome: .completed(actionCount: actionCount))
        case let .cancelled(runID, _, actionIndex):
            finish(runID: runID, outcome: .cancelled(actionIndex: actionIndex))
        case let .failed(runID, _, actionIndex, message):
            finish(runID: runID, outcome: .failed(actionIndex: actionIndex, message: message))
        default:
            break
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        lifecycle &+= 1
        for entry in pending.values {
            entry.admissionTimer?.cancel()
            entry.resultTimer?.cancel()
        }
        pending.removeAll()
        runRequests.removeAll()
        earlyTerminals.removeAll()
        retained.removeAll()
        retainedOrder.removeAll()
        authorizedRules.removeAll()
        sendTail = nil
    }

    // MARK: - Requests

    private func handleRequest(_ request: WorkflowRemoteRequest) {
        if let response = retainedResponse(for: request.id) {
            send(response)
            return
        }
        if let entry = pending[request.id] {
            // A duplicate never admits or runs anything again.
            guard !entry.settling else { return }
            if let runID = entry.runID {
                send(.accepted(requestID: request.id, runID: runID))
            }
            return
        }
        guard authorizedRules[request.ruleID] != nil else {
            reject(request.id, .unauthorized, "本机没有授予该规则")
            return
        }
        guard let controller = controller() else {
            reject(request.id, .unavailable, "本机工作流会话未打开")
            return
        }
        guard controller.isStarted else {
            reject(request.id, .notEnabled, "本机未启用自动规则")
            return
        }
        guard !manualRunActive() else {
            reject(request.id, .manualRunActive, "本机手动工作流正在运行")
            return
        }
        guard pending.count < WorkflowRemoteLimits.maximumInflightRequests else {
            reject(request.id, .queueFull, "对端待处理请求已满")
            return
        }
        let lifecycle = self.lifecycle
        let binding = self.binding
        pending[request.id] = Pending(
            request: request,
            input: WorkflowAutomationInput(contentType: .text, byteCount: 0)
        )
        let admission = Task { @MainActor [weak self] in
            let outcome: Result<WorkflowAutomationAdmission, any Error>
            do {
                outcome = .success(
                    try await controller.submitRemote(
                        peerID: binding.peerID,
                        sessionID: binding.sessionID,
                        grantGeneration: binding.generation,
                        ruleIDs: [request.ruleID]
                    )
                )
            } catch {
                outcome = .failure(error)
            }
            self?.admissionSettled(request.id, outcome: outcome, lifecycle: lifecycle)
        }
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .milliseconds(Int64(WorkflowRemoteLimits.admissionTimeoutMilliseconds))
            )
            guard !Task.isCancelled else { return }
            self?.admissionTimedOut(request.id, lifecycle: lifecycle)
        }
        pending[request.id]?.admissionTimer = timer
        // The admission task owns its own lifetime; cancelling it here would
        // abort an admission that may already be queued locally.
        _ = admission
    }

    private func admissionSettled(
        _ requestID: UUID,
        outcome: Result<WorkflowAutomationAdmission, any Error>,
        lifecycle: UInt64
    ) {
        guard !closed, self.lifecycle == lifecycle,
              var entry = pending[requestID],
              !entry.admissionSettled else { return }
        entry.admissionSettled = true
        entry.admissionTimer?.cancel()
        entry.admissionTimer = nil
        guard isConnected() else {
            pending.removeValue(forKey: requestID)
            return
        }
        switch outcome {
        case let .success(admission):
            guard let activation = admission.activations.first else {
                pending[requestID] = entry
                let skip = admission.skips.first
                reject(
                    requestID,
                    Self.code(for: skip?.reason),
                    skip?.detail ?? "本机规则未接受这次请求"
                )
                return
            }
            entry.runID = activation.runID
            entry.input = activation.input
            pending[requestID] = entry
            runRequests[activation.runID] = requestID
            if !entry.admissionTimedOut {
                send(.accepted(requestID: requestID, runID: activation.runID))
            }
            onEvent(.admitted(requestID: requestID, ruleID: entry.request.ruleID, runID: activation.runID))
            startResultTimer(requestID: requestID, runID: activation.runID, lifecycle: lifecycle)
            if entry.cancelRequested {
                Task { @MainActor [weak self] in
                    await self?.cancel(
                        requestID: requestID,
                        runID: activation.runID,
                        lifecycle: lifecycle
                    )
                }
            }
            if let outcome = earlyTerminals.removeValue(forKey: activation.runID) {
                finish(runID: activation.runID, outcome: outcome)
            }
        case let .failure(error):
            pending[requestID] = entry
            reject(requestID, Self.code(for: error), Self.describe(error))
        }
    }

    /// The requester gave up waiting for an admission answer. Nothing is
    /// retried. If admission lands later, the run is tracked and its result is
    /// sent late; the requester may still accept that result for this request.
    private func admissionTimedOut(_ requestID: UUID, lifecycle: UInt64) {
        guard !closed, self.lifecycle == lifecycle,
              var entry = pending[requestID],
              !entry.admissionSettled,
              !entry.admissionTimedOut else { return }
        entry.admissionTimedOut = true
        pending[requestID] = entry
        reject(requestID, .admissionTimeout, "3 秒内未完成本机准入")
    }

    /// Bounded server-side wait. The local run may continue after this; the
    /// receiver stops tracking it instead of inventing an outcome.
    private func startResultTimer(requestID: UUID, runID: UUID, lifecycle: UInt64) {
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.resultWait)
            guard !Task.isCancelled, let self, !self.closed,
                  self.lifecycle == lifecycle,
                  self.runRequests[runID] == requestID else { return }
            self.runRequests.removeValue(forKey: runID)
            self.pending.removeValue(forKey: requestID)
            NativeWorkflowRemoteResultLedger.shared.forget(runID: runID)
            self.onEvent(.abandoned(requestID: requestID, runID: runID))
        }
        pending[requestID]?.resultTimer = timer
    }

    private func handleCancel(_ requestID: UUID) {
        if let response = retainedResponse(for: requestID) {
            send(response)
            return
        }
        guard var entry = pending[requestID] else {
            reject(requestID, .unavailable, "请求不存在或已过期")
            return
        }
        guard !entry.settling else { return }
        entry.cancelRequested = true
        pending[requestID] = entry
        guard let runID = entry.runID else {
            // Still admitting. `admissionSettled` cancels right after it learns
            // the run identifier.
            return
        }
        let lifecycle = self.lifecycle
        Task { @MainActor [weak self] in
            await self?.cancel(requestID: requestID, runID: runID, lifecycle: lifecycle)
        }
    }

    private func cancel(requestID: UUID, runID: UUID, lifecycle: UInt64) async {
        guard !closed, self.lifecycle == lifecycle, isConnected() else { return }
        guard !manualRunActive() else {
            reject(requestID, .manualRunActive, "本机手动工作流正在运行，未取消耗时槽")
            return
        }
        guard let controller = controller() else {
            reject(requestID, .unavailable, "本机工作流会话未打开")
            return
        }
        guard await controller.cancel(runID: runID) else {
            // Queued or already finished. There is no run-scoped removal for a
            // queued activation, so report it instead of cancelling someone
            // else's work.
            reject(requestID, .unavailable, "该运行不在执行槽，无法精确取消")
            return
        }
        guard !closed, self.lifecycle == lifecycle else { return }
    }

    // MARK: - Terminal responses

    private func finish(runID: UUID, outcome: WorkflowAutomationRunOutcome) {
        guard let requestID = runRequests.removeValue(forKey: runID) else {
            // A run can start before its admission call resumes. Buffer only
            // while such an admission is outstanding, so unrelated local runs
            // never accumulate here.
            let admissionOutstanding = pending.values.contains { !$0.admissionSettled }
            if admissionOutstanding, earlyTerminals.count < 16 {
                earlyTerminals[runID] = outcome
            }
            return
        }
        guard var entry = pending[requestID] else { return }
        guard !entry.settling else { return }
        entry.settling = true
        entry.admissionTimer?.cancel()
        entry.resultTimer?.cancel()
        entry.admissionTimer = nil
        entry.resultTimer = nil
        pending[requestID] = entry
        let lifecycle = self.lifecycle
        let input = entry.input
        let wasCancelled: Bool
        if case .cancelled = outcome { wasCancelled = true } else { wasCancelled = false }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let response: WorkflowRemoteResponse
            if wasCancelled {
                var index: Int?
                if case let .cancelled(value) = outcome { index = value }
                response = .cancelled(requestID: requestID, runID: runID, actionIndex: index)
            } else {
                response = await self.makeResultResponse(
                    requestID: requestID,
                    runID: runID,
                    outcome: outcome,
                    input: input
                )
            }
            guard !self.closed, self.lifecycle == lifecycle, self.isConnected() else { return }
            self.retain(response)
            self.send(response)
            self.pending.removeValue(forKey: requestID)
            self.onEvent(.finished(requestID: requestID, runID: runID, outcome: Self.remoteOutcome(outcome)))
            NativeWorkflowRemoteResultLedger.shared.forget(runID: runID)
        }
    }

    private func makeResultResponse(
        requestID: UUID,
        runID: UUID,
        outcome: WorkflowAutomationRunOutcome,
        input: WorkflowAutomationInput
    ) async -> WorkflowRemoteResponse {
        let entry = NativeWorkflowRemoteResultLedger.shared.entry(for: runID)
        let materialized = await materialize(entry)
        let inlineLimit = WorkflowRemoteLimits.maximumInlineResultBytes
        let inline: String? = {
            guard let text = entry?.text, !text.isEmpty,
                  text.utf8.count <= inlineLimit else { return nil }
            return text
        }()
        let byteCount = entry?.textByteCount ?? 0
        let result = WorkflowRemoteResult(
            runID: runID,
            outcome: Self.remoteOutcome(outcome),
            text: inline,
            textByteCount: byteCount,
            textDigest: entry?.textDigest,
            truncated: UInt64(inline?.utf8.count ?? 0) < byteCount
                || (entry?.truncated ?? false),
            materializedFileName: materialized?.lastPathComponent,
            files: (entry?.files ?? []).map {
                WorkflowRemoteFileDescriptor(
                    name: $0.name,
                    byteCount: $0.byteCount,
                    kind: $0.kind,
                    availableLocally: $0.url != nil
                )
            },
            inputContentType: input.contentType,
            inputByteCount: input.byteCount
        )
        return .result(requestID: requestID, result: result)
    }

    /// Full text is written as `result.txt` through the existing bounded
    /// writer. A failure leaves the file name nil; the response then says only
    /// that the text was too large for this channel.
    private func materialize(_ entry: NativeWorkflowRemoteResultLedger.Entry?) async -> URL? {
        guard let entry, !entry.text.isEmpty, !entry.truncated else { return nil }
        let staged = try? await NativeWorkflowResultMaterializer.stageText(
            entry.text,
            baseDirectory: resultsDirectory
        )
        return staged?.textFile
    }

    // MARK: - Responses

    private func reject(
        _ requestID: UUID,
        _ code: WorkflowRemoteRejectionCode,
        _ detail: String
    ) {
        guard !closed, isConnected() else { return }
        let response = WorkflowRemoteResponse.rejected(
            requestID: requestID,
            code: code,
            detail: String(detail.prefix(WorkflowRemoteLimits.maximumFailureMessageBytes))
        )
        retain(response)
        send(response)
        onEvent(.rejected(requestID: requestID, code: code))
    }

    private func send(_ response: WorkflowRemoteResponse) {
        let message = WorkflowRemoteMessage.response(response)
        let previous = sendTail
        sendTail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !self.closed else { return }
            await self.onSend(message)
        }
    }

    private func retain(_ response: WorkflowRemoteResponse) {
        pruneRetained()
        retained[response.requestID] = Retained(response: response, at: .now)
        retainedOrder.removeAll { $0 == response.requestID }
        retainedOrder.append(response.requestID)
        while retainedOrder.count > Self.maximumRetained {
            retained.removeValue(forKey: retainedOrder.removeFirst())
        }
    }

    private func retainedResponse(for requestID: UUID) -> WorkflowRemoteResponse? {
        pruneRetained()
        return retained[requestID]?.response
    }

    private func pruneRetained() {
        guard !retainedOrder.isEmpty else { return }
        let now = ContinuousClock.now
        var expired: [UUID] = []
        for requestID in retainedOrder {
            guard let value = retained[requestID] else {
                expired.append(requestID)
                continue
            }
            if now - value.at >= Self.retention { expired.append(requestID) }
        }
        for requestID in expired {
            retained.removeValue(forKey: requestID)
            retainedOrder.removeAll { $0 == requestID }
        }
    }

    // MARK: - Mapping

    private static func remoteOutcome(_ outcome: WorkflowAutomationRunOutcome) -> WorkflowRemoteOutcome {
        switch outcome {
        case let .completed(actionCount): .completed(actionCount: actionCount)
        case let .cancelled(actionIndex): .cancelled(actionIndex: actionIndex)
        case let .failed(actionIndex, message): .failed(actionIndex: actionIndex, message: message)
        }
    }

    private static func code(for reason: WorkflowAutomationSkip.Reason?) -> WorkflowRemoteRejectionCode {
        switch reason {
        case .remoteUnauthorized, .none: .unauthorized
        case .disabled: .disabled
        case .triggerMismatch: .ruleNotRemote
        case .noMatchingRule, .notTargeted: .ruleNotFound
        case .alreadyQueued, .duplicateEvent: .duplicate
        case .queueFull: .queueFull
        case .cooldown: .busy
        case .conditionsNotMatched, .depthExceeded, .echoSuppressed, .staleClipboard: .unavailable
        case .missingHotKeyBinding: .unsupported
        case .duplicateRuleID, .invalidRule: .malformed
        }
    }

    private static func code(for error: any Error) -> WorkflowRemoteRejectionCode {
        if let error = error as? NativeWorkflowAutomationError {
            switch error {
            case .notStarted, .alreadyStarted: return .notEnabled
            case .closed: return .unavailable
            case .busy: return .busy
            case .emptyClipboard: return .inputUnavailable
            case .ruleNotFound, .definitionNotFound, .definitionDisabled,
                 .invalidHotKeyTarget, .hotKeyNotBound, .invalidImport,
                 .unsupportedInputOverride:
                return .unavailable
            }
        }
        if let error = error as? WorkflowAutomationError {
            switch error {
            case .invalidGrant, .duplicateGrant: return .unauthorized
            case .busy: return .busy
            case .capacityExceeded: return .queueFull
            case .closed: return .unavailable
            default: return .unavailable
            }
        }
        if let error = error as? WorkflowError {
            switch error {
            case .cancelled: return .cancelled
            default: return .unavailable
            }
        }
        return .unavailable
    }

    private static func describe(_ error: any Error) -> String {
        String(String(describing: error).prefix(WorkflowRemoteLimits.maximumFailureMessageBytes))
    }
}
