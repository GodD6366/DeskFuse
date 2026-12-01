import DeskFuseCore
import Foundation

/// Binds the remote workflow dialect to one authenticated main connection.
/// Both roles share the same Control binding, so a request that outlives its
/// session cannot be replayed on a newer one.
@MainActor
public final class NativeWorkflowRemoteConnection {
    public struct Snapshot: Equatable, Sendable {
        public var isAvailable: Bool
        public var receivingEnabled: Bool
        /// Rules this Mac currently allows the peer to run.
        public var localGrantedRules: [WorkflowRemoteRuleDescriptor]
        /// Rules the peer announced as granted for this binding.
        public var remoteRules: [WorkflowRemoteRuleDescriptor]
        public var sender: NativeWorkflowRemoteSender.State
        public var localResultFiles: [URL]
        public var error: String?

        public var lastResult: WorkflowRemoteResult? {
            if case let .result(_, result) = sender { return result }
            return nil
        }
    }

    public var onSnapshot: @MainActor (Snapshot) -> Void = { _ in }

    public private(set) var snapshot: Snapshot
    public let binding: NativeWorkflowRemoteReceiver.Binding

    private let main: NativeMainNode
    private let controller: @MainActor () -> NativeWorkflowAutomationController?
    private let receiver: NativeWorkflowRemoteReceiver
    private let sender = NativeWorkflowRemoteSender()
    private var closeToken: UUID?
    private var activitiesTask: Task<Void, Never>?
    private var closed = false
    private var receivingEnabled = false
    private var localGrantedRules: [WorkflowRemoteRuleDescriptor] = []
    private var localResultFiles: [URL] = []
    private var lastError: String?

    public init(
        main: NativeMainNode,
        resultsDirectory: URL,
        controller: @escaping @MainActor () -> NativeWorkflowAutomationController?,
        manualRunActive: @escaping @MainActor () -> Bool
    ) throws {
        guard main.isActive, main.workflowRemoteAvailable,
              let binding = main.snapshot.binding else {
            throw ControlProtocolError.unsupportedCapability
        }
        let peerID = main.snapshot.peer.fingerprint
        let sessionID = binding.sessionID.uuidString.lowercased()
        let remoteBinding = NativeWorkflowRemoteReceiver.Binding(
            peerID: peerID,
            sessionID: sessionID,
            generation: binding.generation
        )
        self.main = main
        self.controller = controller
        self.binding = remoteBinding
        self.receiver = NativeWorkflowRemoteReceiver(
            binding: remoteBinding,
            resultsDirectory: resultsDirectory,
            controller: controller,
            manualRunActive: manualRunActive,
            isConnected: { [weak main] in
                guard let main, main.isActive, let current = main.snapshot.binding else {
                    return false
                }
                return current == binding
            }
        )
        snapshot = Snapshot(
            isAvailable: true,
            receivingEnabled: false,
            localGrantedRules: [],
            remoteRules: [],
            sender: .idle,
            localResultFiles: [],
            error: nil
        )
        receiver.onSend = { [weak self] message in
            await self?.send(message)
        }
        receiver.onEvent = { [weak self] event in
            self?.handle(event)
        }
        sender.onSend = { [weak self] message in
            await self?.send(message)
        }
        sender.onState = { [weak self] state in
            self?.senderChanged(state)
        }
        sender.onAvailability = { [weak self] rules in
            guard let self else { return }
            self.publish(remoteRules: rules)
        }
    }

    public func start() async {
        guard !closed else { return }
        do {
            closeToken = try main.observeClose { [weak self] _ in self?.close() }
        } catch {
            lastError = "连接已关闭，远端工作流未启用。"
            publish()
            return
        }
        main.onWorkflowRemote = { [weak self] message in
            guard let self, !self.closed else { throw ControlProtocolError.closed }
            self.route(message)
        }
        bindControllerActivities()
        await refreshAuthorization(announce: true)
    }

    /// Explicit local authorization. It grants every enabled `.remote` rule
    /// bound to exactly this peer/session/generation.
    public func setReceivingEnabled(_ enabled: Bool) async throws {
        guard !closed else { throw ControlProtocolError.closed }
        guard let controller = controller() else {
            throw NativeWorkflowRemoteAuthorization.AuthorizationError.unavailable
        }
        if enabled {
            let rules = try await NativeWorkflowRemoteAuthorization.eligibleRules(controller)
            guard !closed else { throw ControlProtocolError.closed }
            guard !rules.isEmpty else {
                throw NativeWorkflowRemoteAuthorization.AuthorizationError.noEnabledRules
            }
            _ = try await NativeWorkflowRemoteAuthorization.grantAll(
                controller,
                peerID: binding.peerID,
                sessionID: binding.sessionID,
                generation: binding.generation
            )
            guard !closed else { throw ControlProtocolError.closed }
            receivingEnabled = true
            localGrantedRules = NativeWorkflowRemoteAuthorization.descriptors(rules: rules)
            receiver.updateAuthorizedRules(localGrantedRules)
            lastError = nil
            announceAvailability()
            publish()
        } else {
            try await NativeWorkflowRemoteAuthorization.revoke(
                controller,
                peerID: binding.peerID,
                sessionID: binding.sessionID
            )
            guard !closed else { return }
            receivingEnabled = false
            localGrantedRules = []
            receiver.updateAuthorizedRules([])
            announceAvailability()
            publish()
        }
    }

    @discardableResult
    public func trigger(ruleID: String) -> Bool {
        guard !closed, main.isActive, main.workflowRemoteAvailable else {
            lastError = "当前连接不支持远端工作流。"
            publish()
            return false
        }
        return sender.send(ruleID: ruleID)
    }

    public func cancelOutgoing() {
        guard !closed else { return }
        sender.cancel()
    }

    /// Durable local result files from the last completed remote run. Sharing
    /// them is a separate, explicit transfer action.
    public func shareableResultFiles() -> [URL] {
        localResultFiles
    }

    public func close() {
        guard !closed else { return }
        closed = true
        activitiesTask?.cancel()
        activitiesTask = nil
        sender.close()
        let controller = controller()
        let binding = self.binding
        Task { @MainActor in
            if let controller {
                try? await NativeWorkflowRemoteAuthorization.revoke(
                    controller,
                    peerID: binding.peerID,
                    sessionID: binding.sessionID
                )
            }
        }
        receiver.close()
        if let closeToken { main.removeCloseObserver(closeToken) }
        closeToken = nil
        main.onWorkflowRemote = { _ in }
        publish()
    }

    // MARK: - Routing

    private func route(_ message: WorkflowRemoteMessage) {
        guard !closed else { return }
        switch message {
        case .available, .response:
            sender.receive(message)
        case .request, .cancel:
            receiver.receive(message)
        }
    }

    private func send(_ message: WorkflowRemoteMessage) async {
        guard !closed, main.isActive, main.workflowRemoteAvailable else { return }
        do {
            try await main.sendWorkflowRemote(message) { [weak self] in
                self?.closed == false && self?.main.isActive == true
            }
        } catch {
            if !closed { lastError = "远端工作流消息未能发送：\(String(describing: error))" }
        }
    }

    private func bindControllerActivities() {
        activitiesTask?.cancel()
        activitiesTask = Task { @MainActor [weak self] in
            var attempts = 0
            while !Task.isCancelled {
                guard let self, !self.closed else { return }
                if let controller = self.controller() {
                    await self.refreshAuthorization(announce: true)
                    guard !Task.isCancelled, !self.closed else { return }
                    for await activity in controller.activities() {
                        guard !Task.isCancelled, !self.closed else { return }
                        self.receiver.activity(activity)
                    }
                    return
                }
                attempts += 1
                if attempts >= 120 { return }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Reads the authoritative grants and mirrors only what this binding may
    /// run. Never called automatically except at start.
    private func refreshAuthorization(announce: Bool) async {
        guard !closed else { return }
        guard let controller = controller() else {
            if announce { announceAvailability() }
            publish()
            return
        }
        guard let grant = await NativeWorkflowRemoteAuthorization.currentGrant(
            controller,
            peerID: binding.peerID,
            sessionID: binding.sessionID,
            generation: binding.generation
        ) else {
            receivingEnabled = false
            localGrantedRules = []
            receiver.updateAuthorizedRules([])
            if announce { announceAvailability() }
            publish()
            return
        }
        guard !closed else { return }
        let rules = await controller.snapshot().rules
        guard !closed else { return }
        let byID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        let descriptors = NativeWorkflowRemoteAuthorization.descriptors(
            rules: grant.ruleIDs.compactMap { byID[$0] }
        )
        receivingEnabled = true
        localGrantedRules = descriptors
        receiver.updateAuthorizedRules(descriptors)
        if announce { announceAvailability() }
        publish()
    }

    private func announceAvailability() {
        guard !closed, main.isActive, main.workflowRemoteAvailable else { return }
        let message = WorkflowRemoteMessage.available(localGrantedRules)
        Task { @MainActor [weak self] in
            await self?.send(message)
        }
        // The peer may attach its handler a moment after the session becomes
        // active. One bounded repeat closes that gap without polling.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, !self.closed,
                  self.main.isActive else { return }
            await self.send(WorkflowRemoteMessage.available(self.localGrantedRules))
        }
    }

    private func senderChanged(_ state: NativeWorkflowRemoteSender.State) {
        switch state {
        case .sending, .accepted:
            lastError = nil
        default:
            break
        }
        publish(sender: state)
    }

    private func handle(_ event: NativeWorkflowRemoteReceiver.Event) {
        switch event {
        case let .finished(_, runID, _):
            // Durable files from the run this Mac just executed. Sharing them
            // remains a separate, explicit transfer action.
            localResultFiles = NativeWorkflowRemoteResultLedger.shared
                .entry(for: runID)?
                .files
                .compactMap(\.url) ?? []
            lastError = nil
            publish()
        case .admitted:
            lastError = nil
            publish()
        case .abandoned:
            break
        case let .rejected(_, code):
            lastError = Self.message(for: code)
            publish()
        }
    }

    private func publish(
        sender: NativeWorkflowRemoteSender.State? = nil,
        remoteRules: [WorkflowRemoteRuleDescriptor]? = nil
    ) {
        if let sender { snapshot.sender = sender }
        if let remoteRules { snapshot.remoteRules = remoteRules }
        snapshot.isAvailable = !closed && main.isActive
        snapshot.receivingEnabled = receivingEnabled
        snapshot.localGrantedRules = localGrantedRules
        snapshot.localResultFiles = localResultFiles
        snapshot.error = lastError
        onSnapshot(snapshot)
    }

    private static func message(for code: WorkflowRemoteRejectionCode) -> String {
        switch code {
        case .unsupported: "对端不支持这项操作。"
        case .unauthorized: "对端没有授予规则；请在对端打开远端工作流授权。"
        case .notEnabled: "对端尚未启用自动规则。"
        case .ruleNotFound: "对端没有这条规则。"
        case .ruleNotRemote: "对端规则不是“远端授权”触发。"
        case .queueFull: "对端待处理队列已满。"
        case .duplicate: "对端判定为重复请求，未重新运行。"
        case .admissionTimeout: "对端 3 秒内未确认准入；结果未知，不会自动重试。"
        case .manualRunActive: "对端正在手动运行工作流。"
        case .disabled: "对端规则已停用。"
        case .malformed: "请求格式无效。"
        case .busy: "对端正忙。"
        case .unavailable: "对端暂时无法执行。"
        case .cancelled: "对端已取消。"
        case .inputUnavailable: "对端没有可用的输入。"
        }
    }
}
