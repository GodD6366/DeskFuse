import DeskFuseCore
import Foundation

/// Requester side of one authenticated main binding. At most one request is in
/// flight. A timeout never retries and never re-runs: the request identifier is
/// abandoned and a late server result is ignored.
@MainActor
public final class NativeWorkflowRemoteSender {
    public enum State: Equatable, Sendable {
        case idle
        case sending(requestID: UUID, ruleID: String)
        /// The receiver answered `admissionTimeout`. The run may still start;
        /// the sender keeps listening for one late result until the deadline.
        case unknown(requestID: UUID, detail: String)
        case accepted(requestID: UUID, runID: UUID)
        case cancelling(requestID: UUID, runID: UUID?)
        case result(requestID: UUID, result: WorkflowRemoteResult)
        case cancelled(requestID: UUID, runID: UUID, actionIndex: Int?)
        case failed(requestID: UUID, code: WorkflowRemoteRejectionCode, detail: String)
        case unavailable(String)
    }

    public var onState: @MainActor (State) -> Void = { _ in }
    public var onAvailability: @MainActor ([WorkflowRemoteRuleDescriptor]) -> Void = { _ in }
    public var onSend: @MainActor (WorkflowRemoteMessage) async -> Void = { _ in }

    public private(set) var state: State = .idle
    public private(set) var availableRules: [WorkflowRemoteRuleDescriptor] = []

    private var active: UUID?
    private var activeRuleID: String?
    private var acceptedRunID: UUID?
    private var terminal = false
    private var deadline: Task<Void, Never>?
    private var closed = false
    private var sendTail: Task<Void, Never>?

    public init() {}

    public var hasActiveRequest: Bool { active != nil && !terminal }

    /// Starts one request. Returns false when another request is still in
    /// flight or the capability is unavailable.
    @discardableResult
    public func send(ruleID: String) -> Bool {
        guard !closed, active == nil, WorkflowIdentifierRules.isValid(ruleID) else {
            return false
        }
        let request = try? WorkflowRemoteRequest(
            ruleID: ruleID,
            sentAtMilliseconds: NativePairingClock.milliseconds
        )
        guard let request else { return false }
        active = request.id
        activeRuleID = ruleID
        acceptedRunID = nil
        terminal = false
        publish(.sending(requestID: request.id, ruleID: ruleID))
        let id = request.id
        send(.request(request))
        deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .milliseconds(Int64(WorkflowRemoteLimits.resultTimeoutMilliseconds))
            )
            guard !Task.isCancelled else { return }
            self?.deadlineElapsed(id)
        }
        return true
    }

    public func cancel() {
        guard !closed, let active, !terminal else { return }
        let runID = acceptedRunID
        publish(.cancelling(requestID: active, runID: runID))
        send(.cancel(requestID: active))
    }

    public func receive(_ message: WorkflowRemoteMessage) {
        guard !closed else { return }
        switch message {
        case let .available(rules):
            availableRules = rules
            onAvailability(rules)
        case .request, .cancel:
            break
        case let .response(response):
            handle(response)
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        deadline = nil
        active = nil
        acceptedRunID = nil
        availableRules.removeAll()
        sendTail = nil
    }

    private func handle(_ response: WorkflowRemoteResponse) {
        guard let active, response.requestID == active, !terminal else { return }
        switch response {
        case let .accepted(_, runID):
            acceptedRunID = runID
            publish(.accepted(requestID: active, runID: runID))
        case let .rejected(_, code, detail):
            if code == .admissionTimeout {
                // Not terminal: the receiver may still report a run result.
                publish(.unknown(requestID: active, detail: detail))
            } else {
                finish(.failed(requestID: active, code: code, detail: detail))
            }
        case let .result(_, result):
            finish(.result(requestID: active, result: result))
        case let .cancelled(_, runID, actionIndex):
            finish(.cancelled(requestID: active, runID: runID, actionIndex: actionIndex))
        }
    }

    private func deadlineElapsed(_ requestID: UUID) {
        guard !closed, active == requestID, !terminal else { return }
        // No retry, no rerun. The request is abandoned even if it is still
        // running on the peer.
        terminal = true
        active = nil
        acceptedRunID = nil
        deadline = nil
        publish(.unavailable("对端在 120 秒内没有返回结果；不会自动重试。"))
    }

    private func finish(_ state: State) {
        guard !closed else { return }
        terminal = true
        active = nil
        acceptedRunID = nil
        deadline?.cancel()
        deadline = nil
        publish(state)
    }

    private func publish(_ value: State) {
        switch value {
        case .idle: break
        case .sending: DFLog.info("workflows", "remote requested")
        case .accepted: DFLog.info("workflows", "remote accepted")
        case .result: DFLog.info("workflows", "remote result received")
        case .cancelling, .cancelled: DFLog.info("workflows", "remote cancellation")
        case .unknown, .unavailable: DFLog.warning("workflows", "remote unavailable or timed out")
        case let .failed(_, code, _): DFLog.warning("workflows", "remote failed code=\(code)")
        }
        state = value
        onState(value)
    }

    private func send(_ message: WorkflowRemoteMessage) {
        let previous = sendTail
        sendTail = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !self.closed else { return }
            await self.onSend(message)
        }
    }
}
