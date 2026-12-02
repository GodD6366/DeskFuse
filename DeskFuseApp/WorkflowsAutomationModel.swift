import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI

enum WorkflowAutomationBridgeError: Error, Equatable {
    case unavailable
    case staleClipboard
    case manualRunActive
}

extension WorkflowAutomationBridgeError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "工作流或自动规则会话已关闭。"
        case .staleClipboard:
            return "剪贴板在触发后已变化，这条规则没有处理新内容。"
        case .manualRunActive:
            return "用户手动工作流正在运行；自动规则已跳过，未取消手动任务。"
        }
    }
}

/// Adapts the workflow automation controller's injected hooks to the app's
/// existing run and publication path. The target window is captured per run,
/// at the trigger boundary, and is never looked up as "whatever is frontmost"
/// when the result is published.
@MainActor
final class WorkflowAutomationBridge {
    private weak var runtime: AppRuntime?
    private let executionOwner = UUID()

    init(runtime: AppRuntime) {
        self.runtime = runtime
    }

    func hooks() -> NativeWorkflowAutomationHooks {
        NativeWorkflowAutomationHooks(
            prepareInput: { [weak self] activation, triggerTarget in
                guard let self else { throw NativeWorkflowAutomationError.closed }
                return try await self.prepareInput(activation, triggerTarget: triggerTarget)
            },
            run: { [weak self] request in
                guard let self else { throw NativeWorkflowAutomationError.closed }
                return try await self.run(request)
            },
            publish: { [weak self] result, context in
                guard let self else { throw NativeWorkflowAutomationError.closed }
                return try await self.publish(result, context)
            },
            cancelActiveRun: { [weak self] in
                await self?.cancelActiveRun()
            },
            definitions: { [weak self] in
                guard let self else { throw NativeWorkflowAutomationError.closed }
                return try await self.definitions()
            },
            frontmostBundleID: {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            },
            capturePasteTarget: {
                NativeWorkflowPasteController.captureFrontmost()
            }
        )
    }

    private func prepareInput(
        _ activation: WorkflowAutomationActivation,
        triggerTarget: NativeWorkflowPasteTarget?
    ) async throws -> NativeWorkflowAutomationInput {
        guard let runtime else { throw WorkflowAutomationBridgeError.unavailable }
        guard !runtime.isStopping else { throw NativeWorkflowAutomationError.closed }
        let pasteTarget: NativeWorkflowPasteTarget?
        if let expected = activation.frontmostBundleID {
            pasteTarget = triggerTarget?.bundleIdentifier == expected ? triggerTarget : nil
        } else {
            pasteTarget = triggerTarget
        }
        let allowOwnPublication = activation.origin.kind == .manual
            || activation.origin.kind == .hotKey
        let capture: WorkflowClipboardSnapshot
        do {
            capture = try await WorkflowClipboardCapture.shared.capture(
                pasteboardName: runtime.board.name.rawValue,
                allowOwnPublication: allowOwnPublication,
                expectedChangeCount: activation.origin.clipboardGeneration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ClipboardCaptureWorkerError {
            throw error
        } catch {
            throw WorkflowAutomationBridgeError.staleClipboard
        }
        guard !runtime.isStopping else { throw NativeWorkflowAutomationError.closed }
        if let generation = activation.origin.clipboardGeneration,
           generation != capture.generation {
            throw WorkflowAutomationBridgeError.staleClipboard
        }
        guard Self.matches(activation.input, capture.descriptor) else {
            throw WorkflowAutomationBridgeError.staleClipboard
        }
        let materialization = try await WorkflowClipboardCapture.materialize(
            capture,
            imageBaseDirectory: runtime.directory.appendingPathComponent(
                "WorkflowInputs",
                isDirectory: true
            )
        )
        guard runtime.board.changeCount == capture.generation else {
            materialization.cleanup()
            throw WorkflowAutomationBridgeError.staleClipboard
        }
        let prepared = NativeWorkflowAutomationInput(
            descriptor: capture.descriptor,
            input: materialization.input,
            pasteTarget: pasteTarget,
            cleanup: { materialization.cleanup() }
        )
        runtime.rememberAutomationRun(
            runID: activation.runID,
            generation: capture.generation,
            pasteTarget: pasteTarget
        )
        return prepared
    }

    private static func matches(
        _ expected: WorkflowAutomationInput,
        _ actual: WorkflowAutomationInput
    ) -> Bool {
        guard expected.contentType == actual.contentType,
              expected.byteCount == actual.byteCount else {
            return false
        }
        if let digest = expected.digest {
            return actual.digest == digest
        }
        return true
    }

    private func run(
        _ request: NativeWorkflowRunRequest
    ) async throws -> WorkflowExecutionResult {
        guard let runtime else { throw WorkflowAutomationBridgeError.unavailable }
        guard !runtime.isStopping else { throw NativeWorkflowAutomationError.closed }
        guard !runtime.manualWorkflowRunActive else {
            throw WorkflowAutomationBridgeError.manualRunActive
        }
        guard let session = runtime.workflows else {
            throw NativeWorkflowError.closed
        }
        return try await session.run(NativeWorkflowRunRequest(
            workflowID: request.workflowID, input: request.input,
            outputMode: request.outputMode, ownerID: executionOwner
        ))
    }

    private func publish(
        _ result: WorkflowExecutionResult,
        _ context: NativeWorkflowAutomationPublishContext
    ) async throws -> NativeWorkflowAutomationPublication {
        guard let runtime else { throw WorkflowAutomationBridgeError.unavailable }
        guard let run = runtime.automationContext(for: context.runID) else {
            throw WorkflowAutomationBridgeError.staleClipboard
        }
        let generation = run.generation
        let publication = try await runtime.publishWorkflowResult(
            result,
            expectedGeneration: generation,
            pasteTarget: context.pasteTarget ?? run.pasteTarget
        )
        if publication.copied {
            runtime.updateAutomationRun(
                runID: context.runID,
                generation: runtime.board.changeCount
            )
        }
        if case .unavailable(let failure) = publication.paste {
            runtime.enqueueAutomationWarning(
                "粘贴未执行：\(WorkflowPresentation.pasteFailure(failure))"
            )
        }
        // The remote receiver reads this bounded snapshot only while a peer
        // request for this run is outstanding. It never re-runs or re-publishes.
        NativeWorkflowRemoteResultLedger.shared.record(
            runID: context.runID,
            text: result.text,
            files: result.files,
            publishedFiles: publication.files,
            copied: publication.copied
        )
        guard publication.copied else {
            return NativeWorkflowAutomationPublication(
                files: publication.files,
                copied: false
            )
        }
        return NativeWorkflowAutomationPublication(
            clipboardGeneration: runtime.board.changeCount,
            contentDigest: Self.contentDigest(result, files: publication.files),
            files: publication.files,
            copied: true
        )
    }

    /// Echo fingerprint from the output we just published, not a second
    /// pasteboard provider read. The generation remains the primary key.
    private static func contentDigest(
        _ result: WorkflowExecutionResult,
        files: [URL]
    ) -> String? {
        let data: Data
        if result.files.isEmpty {
            data = Data(result.text.utf8)
        } else {
            data = files
                .prefix(WorkflowLimits.maximumFileEntries)
                .map(\.standardizedFileURL.absoluteString)
                .joined(separator: "\n")
                .data(using: .utf8) ?? Data()
        }
        guard data.count <= WorkflowAutomationLimits.maximumDigestBytes else {
            return nil
        }
        return WorkflowAutomationDigest.sha256Hex(data)
    }

    private func cancelActiveRun() async {
        await runtime?.workflows?.cancelActive(ownerID: executionOwner)
    }

    private func definitions() async throws -> [WorkflowDefinition] {
        guard let runtime, let session = runtime.workflows else {
            throw NativeWorkflowError.closed
        }
        return try await session.snapshot().definitions
    }
}

enum WorkflowQuickTriggerMode: String, CaseIterable, Identifiable {
    case manual
    case clipboard
    case hotKey

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: "仅手动"
        case .clipboard: "复制时自动"
        case .hotKey: "快捷键"
        }
    }
}

struct WorkflowAutomationActivityEntry: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let text: String
    let isError: Bool
}

struct WorkflowAutomationKeyChoice: Identifiable, Hashable {
    let name: String
    let code: UInt32

    var id: UInt32 { code }

    static let all: [WorkflowAutomationKeyChoice] = [
        .init(name: "A", code: 0x00), .init(name: "B", code: 0x0B),
        .init(name: "C", code: 0x08), .init(name: "D", code: 0x02),
        .init(name: "E", code: 0x0E), .init(name: "F", code: 0x03),
        .init(name: "G", code: 0x05), .init(name: "H", code: 0x04),
        .init(name: "I", code: 0x22), .init(name: "J", code: 0x26),
        .init(name: "K", code: 0x28), .init(name: "L", code: 0x25),
        .init(name: "M", code: 0x2E), .init(name: "N", code: 0x2D),
        .init(name: "O", code: 0x1F), .init(name: "P", code: 0x23),
        .init(name: "Q", code: 0x0C), .init(name: "R", code: 0x0F),
        .init(name: "S", code: 0x01), .init(name: "T", code: 0x11),
        .init(name: "U", code: 0x20), .init(name: "V", code: 0x09),
        .init(name: "W", code: 0x0D), .init(name: "X", code: 0x07),
        .init(name: "Y", code: 0x10), .init(name: "Z", code: 0x06),
        .init(name: "0", code: 0x1D), .init(name: "1", code: 0x12),
        .init(name: "2", code: 0x13), .init(name: "3", code: 0x14),
        .init(name: "4", code: 0x15), .init(name: "5", code: 0x17),
        .init(name: "6", code: 0x16), .init(name: "7", code: 0x1A),
        .init(name: "8", code: 0x1C), .init(name: "9", code: 0x19),
        .init(name: "F1", code: 0x7A), .init(name: "F2", code: 0x78),
        .init(name: "F3", code: 0x63), .init(name: "F4", code: 0x76),
        .init(name: "F5", code: 0x60), .init(name: "F6", code: 0x61),
        .init(name: "F7", code: 0x62), .init(name: "F8", code: 0x64),
        .init(name: "F9", code: 0x65), .init(name: "F10", code: 0x6D),
        .init(name: "F11", code: 0x67), .init(name: "F12", code: 0x6F),
    ]
}

@MainActor
final class WorkflowsAutomationModel: ObservableObject {
    @Published private(set) var rules: [WorkflowAutomationRule] = []
    @Published private(set) var hotKeys: [WorkflowAutomationHotKeyBinding] = []
    @Published private(set) var grants: [WorkflowAutomationRemoteGrant] = []
    @Published private(set) var diagnostics: [WorkflowAutomationDiagnostic] = []
    @Published private(set) var hotKeyFailures: [NativeWorkflowHotKeyRegistrationFailure] = []
    @Published private(set) var activities: [WorkflowAutomationActivityEntry] = []
    @Published private(set) var activeRunID: UUID?
    @Published private(set) var queuedRunCount = 0
    @Published private(set) var isStarted = false
    @Published private(set) var hasLoadedDocument = false
    @Published private(set) var refreshing = false
    @Published private(set) var saving = false
    @Published var selection: String?
    @Published var draft: WorkflowAutomationRule?
    @Published var error: String? {
        didSet { DFLog.change("workflow-automation", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published var notice: String?
    @Published var hotKeyKeyCode: UInt32 = 0x0B
    @Published var hotKeyModifiers: WorkflowHotKeyModifiers = [.command, .shift]

    private let runtime: AppRuntime
    private var activityTask: Task<Void, Never>?
    private weak var observedController: NativeWorkflowAutomationController?
    private var released = false

    init(runtime: AppRuntime) {
        self.runtime = runtime
    }

    var controller: NativeWorkflowAutomationController? {
        runtime.automationController
    }

    var savedRule: WorkflowAutomationRule? {
        guard let selection else { return nil }
        return rules.first { $0.id == selection }
    }

    var isDirty: Bool {
        guard let draft else { return false }
        return savedRule != draft
    }

    var hotKeyBinding: WorkflowAutomationHotKeyBinding? {
        guard let rule = draft else { return nil }
        return hotKeys.first { $0.ruleID == rule.id }
    }

    func bind() {
        guard let controller else {
            activityTask?.cancel()
            activityTask = nil
            observedController = nil
            return
        }
        if let observedController, observedController === controller { return }
        activityTask?.cancel()
        observedController = controller
        hasLoadedDocument = false
        isStarted = false
        activityTask = Task { [weak self] in
            for await activity in controller.activities() {
                guard !Task.isCancelled else { return }
                self?.append(activity)
            }
        }
    }

    func refresh() async {
        bind()
        guard let controller else {
            rules = []
            hotKeys = []
            grants = []
            diagnostics = []
            hotKeyFailures = []
            isStarted = false
            activeRunID = nil
            queuedRunCount = 0
            if runtime.workflowError == nil, !runtime.workflowReady {
                error = "工作流会话尚未打开，自动规则暂不可用。"
            }
            return
        }
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await controller.loadDocument()
            hasLoadedDocument = true
        } catch {
            self.error = String(describing: error)
            return
        }
        let snapshot = await controller.snapshot()
        rules = snapshot.rules.sorted {
            $0.order == $1.order ? $0.id < $1.id : $0.order < $1.order
        }
        hotKeys = snapshot.hotKeys
        grants = snapshot.grants
        diagnostics = snapshot.diagnostics
        hotKeyFailures = snapshot.hotKeyFailures
        activeRunID = snapshot.activeRunID
        queuedRunCount = snapshot.queuedRunCount
        isStarted = snapshot.isStarted
        if snapshot.isStarted || !snapshot.rules.isEmpty {
            hasLoadedDocument = true
        }
        for warning in runtime.takeAutomationWarnings() {
            appendWarning(warning)
        }
        if let selection, let current = rules.first(where: { $0.id == selection }) {
            if draft == nil || !isDirty {
                draft = current
            }
            if !isDirty { syncHotKey(current) }
        } else if let draft, draft.id == selection, isDirty {
            // Keep an unsaved new or edited rule until the user saves/reverts.
        } else if let first = rules.first {
            selection = first.id
            draft = first
            syncHotKey(first)
        } else {
            selection = nil
            draft = nil
        }
    }

    func select(_ id: String) {
        if isDirty {
            notice = "当前规则有未保存修改；保存或还原后再切换。"
            return
        }
        selection = id
        draft = rules.first { $0.id == id }
        error = nil
        if let rule = draft { syncHotKey(rule) }
    }

    private func syncHotKey(_ rule: WorkflowAutomationRule) {
        guard rule.trigger == .hotKey,
              let binding = hotKeys.first(where: { $0.ruleID == rule.id }) else {
            return
        }
        hotKeyKeyCode = binding.hotKey.keyCode
        hotKeyModifiers = binding.hotKey.modifiers
    }

    func newRule(workflowID: String) {
        guard hasLoadedDocument || isStarted else {
            error = "正在加载本机规则，请稍后再试。"
            return
        }
        guard !workflowID.isEmpty else {
            error = "先创建一个工作流，再添加自动规则。"
            return
        }
        let rule = WorkflowAutomationRule(
            id: UUID().uuidString.lowercased(),
            name: "新自动规则",
            trigger: .clipboardChange,
            conditions: WorkflowAutomationConditions(),
            actions: [WorkflowAutomationAction(workflowID: workflowID)],
            isEnabled: false,
            cooldownMilliseconds: WorkflowAutomationLimits.defaultCooldownMilliseconds,
            order: UInt32(rules.count)
        )
        selection = rule.id
        draft = rule
        hotKeyKeyCode = 0x0B
        hotKeyModifiers = [.command, .shift]
        error = nil
        notice = "编辑好条件与动作后点保存即可生效。"
    }

    // MARK: - 工作流内联触发方式（简化路径）

    func primaryRule(for workflowID: String) -> WorkflowAutomationRule? {
        let singleAction = rules.filter {
            $0.trigger != .remote
                && $0.actions.count == 1
                && $0.actions.first?.workflowID == workflowID
        }
        return singleAction.first(where: { $0.isEnabled }) ?? singleAction.first
    }

    func extraRules(for workflowID: String) -> [WorkflowAutomationRule] {
        let primaryID = primaryRule(for: workflowID)?.id
        return rules.filter { rule in
            rule.id != primaryID && rule.actions.contains(where: { $0.workflowID == workflowID })
        }
    }

    func quickTriggerMode(for workflowID: String) -> WorkflowQuickTriggerMode {
        guard let rule = primaryRule(for: workflowID), rule.isEnabled else { return .manual }
        switch rule.trigger {
        case .clipboardChange: return .clipboard
        case .hotKey: return .hotKey
        case .manual, .remote: return .manual
        }
    }

    func quickHotKey(for workflowID: String) -> WorkflowHotKey? {
        guard let rule = primaryRule(for: workflowID) else { return nil }
        return hotKeys.first { $0.ruleID == rule.id }?.hotKey
    }

    func quickHotKeyFailure(for workflowID: String) -> NativeWorkflowHotKeyRegistrationFailure? {
        guard let rule = primaryRule(for: workflowID) else { return nil }
        return hotKeyFailures.first { $0.ruleID == rule.id }
    }

    func defaultAvailableHotKey(excludingRuleID: String?) -> WorkflowHotKey? {
        let used = Set(
            hotKeys
                .filter { $0.ruleID != excludingRuleID }
                .map { "\($0.hotKey.modifiers.rawValue):\($0.hotKey.keyCode)" }
        )
        let preferredCodes: [UInt32] = [0x28, 0x0B, 0x2D, 0x1F, 0x25, 0x2E, 0x12, 0x13, 0x14, 0x15]
        let candidates = preferredCodes.compactMap {
            try? WorkflowHotKey(keyCode: $0, modifiers: [.command, .shift])
        }
        return candidates.first { !used.contains("\($0.modifiers.rawValue):\($0.keyCode)") }
            ?? candidates.first
    }

    func applyQuickTrigger(
        for definition: WorkflowDefinition,
        mode: WorkflowQuickTriggerMode,
        hotKey: WorkflowHotKey? = nil,
        frontmostBundleIDs: [String]? = nil,
        excludedBundleIDs: [String]? = nil,
        cooldownSeconds: Int? = nil
    ) async {
        guard let controller, !saving else { return }
        saving = true
        defer { saving = false }
        error = nil
        do {
            try await controller.loadDocument()
            hasLoadedDocument = true
            let currentSnapshot = await controller.snapshot()
            rules = currentSnapshot.rules.sorted {
                $0.order == $1.order ? $0.id < $1.id : $0.order < $1.order
            }
            hotKeys = currentSnapshot.hotKeys

            let existing = primaryRule(for: definition.id)
            if mode == .manual {
                if let existing, existing.isEnabled {
                    try await controller.setRuleEnabled(existing.id, enabled: false)
                }
                await refresh()
                notice = "已切换为仅手动运行"
                return
            }

            var conditions = existing?.conditions ?? WorkflowAutomationConditions()
            conditions.contentTypes = definition.inputType == .any ? [] : [definition.inputType]
            if let frontmostBundleIDs {
                conditions.frontmostBundleIDs = frontmostBundleIDs
            }
            if let excludedBundleIDs {
                conditions.excludedFrontmostBundleIDs = excludedBundleIDs
            }
            let cooldownMs: UInt32
            if let cooldownSeconds {
                cooldownMs = UInt32(max(0, min(600, cooldownSeconds)) * 1_000)
            } else {
                cooldownMs = existing?.cooldownMilliseconds ?? WorkflowAutomationLimits.defaultCooldownMilliseconds
            }
            let ruleID = existing?.id ?? UUID().uuidString.lowercased()
            let ruleName = String(definition.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            let trigger: WorkflowAutomationTrigger = mode == .clipboard ? .clipboardChange : .hotKey
            let rule = WorkflowAutomationRule(
                id: ruleID,
                name: ruleName.isEmpty ? "自动工作流" : ruleName,
                trigger: trigger,
                conditions: conditions,
                actions: [WorkflowAutomationAction(workflowID: definition.id, outputMode: .configured)],
                isEnabled: true,
                cooldownMilliseconds: cooldownMs,
                order: existing?.order ?? UInt32(rules.count)
            )
            try rule.validate()
            try await controller.upsertRule(rule)

            var activeHotKey: WorkflowHotKey?
            if mode == .hotKey {
                guard let targetHotKey = hotKey
                    ?? quickHotKey(for: definition.id)
                    ?? defaultAvailableHotKey(excludingRuleID: ruleID) else {
                    throw WorkflowAutomationError.invalidHotKey
                }
                _ = try await controller.bindHotKey(ruleID: ruleID, hotKey: targetHotKey)
                activeHotKey = targetHotKey
            }

            if !controller.isStarted {
                try await controller.start()
            }
            await refresh()
            if mode == .clipboard {
                notice = "已开启：复制\(definition.inputType == .any ? "内容" : WorkflowPresentation.contentType(definition.inputType))时自动运行"
            } else if let activeHotKey {
                notice = "已开启：按 \(activeHotKey.displayName) 运行"
            }
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func syncPrimaryRuleMetadata(for definition: WorkflowDefinition) async {
        guard let controller, !saving, let existing = primaryRule(for: definition.id) else { return }
        let targetTypes: [WorkflowContentType] = definition.inputType == .any ? [] : [definition.inputType]
        let trimmed = String(definition.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let targetName = trimmed.isEmpty ? existing.name : trimmed
        guard existing.conditions.contentTypes != targetTypes || existing.name != targetName else { return }
        var updated = existing
        updated.name = targetName
        updated.conditions.contentTypes = targetTypes
        saving = true
        defer { saving = false }
        do {
            try await controller.upsertRule(updated)
            await refresh()
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func revert() {
        draft = savedRule
        error = nil
    }

    func mutateDraft(_ body: (inout WorkflowAutomationRule) -> Void) {
        guard var draft else { return }
        body(&draft)
        self.draft = draft
    }

    func addAction(workflowID: String) {
        mutateDraft { rule in
            guard rule.actions.count < WorkflowAutomationLimits.maximumActions,
                  !workflowID.isEmpty else { return }
            rule.actions.append(
                WorkflowAutomationAction(workflowID: workflowID)
            )
        }
    }

    func removeAction(at index: Int) {
        mutateDraft { rule in
            guard rule.actions.count > 1,
                  rule.actions.indices.contains(index) else { return }
            rule.actions.remove(at: index)
        }
    }

    func moveAction(at index: Int, by delta: Int) {
        mutateDraft { rule in
            let target = index + delta
            guard rule.actions.indices.contains(index),
                  rule.actions.indices.contains(target) else { return }
            rule.actions.swapAt(index, target)
        }
    }

    func clearActivities() {
        activities.removeAll()
    }

    func saveDraft() async {
        guard let controller, let draft, !saving else { return }
        guard hasLoadedDocument || isStarted else {
            error = "先打开一次“启用自动规则”以加载本机规则，避免覆盖已有规则。"
            return
        }
        saving = true
        defer { saving = false }
        error = nil
        do {
            try draft.validate()
            var hotKey: WorkflowHotKey?
            if draft.trigger == .hotKey {
                hotKey = try WorkflowHotKey(
                    keyCode: hotKeyKeyCode,
                    modifiers: hotKeyModifiers
                )
            }
            try await controller.upsertRule(draft)
            if let hotKey {
                _ = try await controller.bindHotKey(
                    ruleID: draft.id,
                    hotKey: hotKey
                )
            }
            if draft.isEnabled, !controller.isStarted {
                try await controller.start()
            }
            selection = draft.id
            await refresh()
            self.draft = rules.first { $0.id == draft.id } ?? draft
            notice = draft.isEnabled
                ? "已保存并启用"
                : "已保存（已停用）"
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func setEnabled(_ rule: WorkflowAutomationRule, _ enabled: Bool) async {
        guard let controller, !saving else { return }
        if enabled, rule.trigger == .hotKey,
           !hotKeys.contains(where: { $0.ruleID == rule.id }) {
            error = "这条规则还没有绑定全局快捷键，不能启用。"
            return
        }
        saving = true
        defer { saving = false }
        do {
            try await controller.setRuleEnabled(rule.id, enabled: enabled)
            if enabled, !controller.isStarted {
                try await controller.start()
            }
            await refresh()
            notice = enabled ? "已启用" : "已停用"
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func deleteSelected() async {
        guard let controller, let selection, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await controller.removeRule(id: selection)
            self.selection = nil
            draft = nil
            await refresh()
            notice = "已删除规则"
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func runNow(_ rule: WorkflowAutomationRule) async {
        guard let controller else {
            error = "自动规则控制器尚未就绪。"
            return
        }
        guard isStarted else {
            error = "先打开“启用自动规则”，再试运行。"
            return
        }
        guard rule.trigger == .manual else {
            error = "只有“手动”规则可以立即试运行；剪贴板规则和快捷键规则按各自触发方式执行。"
            return
        }
        guard !runtime.manualWorkflowRunActive else {
            error = "用户手动工作流正在运行；自动规则不会抢占或取消它。"
            return
        }
        do {
            let admission = try await controller.submitManual(ruleIDs: [rule.id])
            if admission.accepted {
                notice = "已加入自动规则队列"
            } else {
                let reason = admission.skips.first.map {
                    WorkflowAutomationPresentation.skip($0)
                } ?? "没有匹配的规则"
                notice = "未执行：\(reason)"
            }
            await refresh()
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func setAutomationEnabled(_ enabled: Bool) async {
        guard !saving else { return }
        guard let controller else {
            error = "工作流目录尚未打开。"
            return
        }
        saving = true
        defer { saving = false }
        do {
            if enabled {
                try await controller.start()
                notice = "自动规则已启动；只有已启用的规则会响应。"
            } else {
                await controller.stop()
                notice = "自动规则已停止；热键和剪贴板观察已注销。"
            }
            await refresh()
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func exportRules() {
        guard let controller else { return }
        guard hasLoadedDocument || isStarted else {
            error = "先加载本机规则，再导出。"
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "deskfuse-workflow-automation.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try controller.exportRules().write(to: url, options: .atomic)
            notice = "已导出 \(rules.count) 条规则；不包含热键绑定和远端授权。"
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func importRules() async {
        guard let controller else { return }
        guard hasLoadedDocument || isStarted else {
            error = "先打开一次“启用自动规则”以加载本机规则，再导入；避免覆盖已有规则。"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let result = try await controller.importRules(from: data)
            await refresh()
            notice = "已导入 \(result.imported.count) 条规则，全部保持停用。"
            if !result.skipped.isEmpty {
                error = "\(result.skipped.count) 条规则因 ID 重复或容量上限未导入。"
            }
        } catch {
            self.error = WorkflowAutomationPresentation.message(error)
        }
    }

    func releaseViews() {
        released = true
        activityTask?.cancel()
        activityTask = nil
    }

    private func append(_ activity: WorkflowAutomationActivity) {
        guard !released else { return }
        switch activity {
        case .activated(let activation):
            activeRunID = activation.runID
        case .completed(let runID, _, _),
             .cancelled(let runID, _, _),
             .failed(let runID, _, _, _):
            activeRunID = nil
            runtime.finishAutomationRun(runID)
        default:
            break
        }
        let isError: Bool
        switch activity {
        case .failed, .hotKeyConflict, .error:
            isError = true
        default:
            isError = false
        }
        activities.append(
            WorkflowAutomationActivityEntry(
                id: UUID(),
                date: Date(),
                text: WorkflowAutomationPresentation.activity(activity),
                isError: isError
            )
        )
        if activities.count > 200 {
            activities.removeFirst(activities.count - 200)
        }
        if isError,
           case .failed(_, _, _, let message) = activity {
            error = message
        }
        if case .hotKeyConflict(_, _, let message) = activity {
            error = message
        }
    }

    private func appendWarning(_ message: String) {
        guard !released else { return }
        activities.append(
            WorkflowAutomationActivityEntry(
                id: UUID(),
                date: Date(),
                text: message,
                isError: true
            )
        )
        if activities.count > 200 {
            activities.removeFirst(activities.count - 200)
        }
        error = message
    }
}

enum WorkflowAutomationPresentation {
    static func trigger(_ value: WorkflowAutomationTrigger) -> String {
        switch value {
        case .manual: "手动"
        case .clipboardChange: "剪贴板变化"
        case .hotKey: "全局快捷键"
        case .remote: "远端授权"
        }
    }

    static func origin(_ value: WorkflowAutomationOrigin) -> String {
        switch value.kind {
        case .manual: "手动"
        case .clipboardChange: "剪贴板变化"
        case .hotKey: "快捷键"
        case .remote: "远端"
        }
    }

    static func skip(_ skip: WorkflowAutomationSkip) -> String {
        let rule = skip.ruleID.map { "规则 \($0)：" } ?? ""
        let reason: String
        switch skip.reason {
        case .notTargeted: reason = "不在本次目标规则内"
        case .disabled: reason = "规则已停用"
        case .triggerMismatch: reason = "触发方式不匹配"
        case .conditionsNotMatched: reason = "条件不匹配"
        case .cooldown: reason = "仍在冷却期"
        case .remoteUnauthorized: reason = "没有有效的本机远端授权"
        case .missingHotKeyBinding: reason = "没有可用的快捷键绑定"
        case .duplicateEvent: reason = "重复事件已忽略"
        case .alreadyQueued: reason = "同名事件已在队列"
        case .queueFull: reason = "执行队列已满"
        case .depthExceeded: reason = "自动触发链已超过层数上限"
        case .echoSuppressed: reason = "检测到自身发布回环，已抑制"
        case .staleClipboard: reason = "剪贴板代次已过期"
        case .noMatchingRule: reason = "没有匹配规则"
        case .duplicateRuleID: reason = "规则 ID 重复"
        case .invalidRule: reason = "规则无效"
        }
        if let detail = skip.detail, !detail.isEmpty {
            return "\(rule)\(reason)（\(detail)）"
        }
        return rule + reason
    }

    static func activity(_ activity: WorkflowAutomationActivity) -> String {
        switch activity {
        case .started:
            return "控制器已启动，开始观察已启用的规则。"
        case .stopped:
            return "控制器已停止，热键与剪贴板观察已注销。"
        case .activated(let activation):
            return "开始 \(activation.ruleName)：\(origin(activation.origin))，\(activation.actions.count) 个动作"
        case .actionStarted(_, _, let index, let workflowID):
            return "动作 \(index + 1) 开始：\(workflowID)"
        case .actionCompleted(_, _, let index, let workflowID, let steps):
            return "动作 \(index + 1) 完成：\(workflowID)（\(steps) 步）"
        case .completed(_, let ruleID, let actionCount):
            return "规则 \(ruleID) 完成 \(actionCount) 个动作"
        case .cancelled(_, let ruleID, let index):
            return "规则 \(ruleID) 已取消\(index.map { "（动作 \($0 + 1)）" } ?? "")"
        case .failed(_, let ruleID, let index, let message):
            return "规则 \(ruleID) 失败\(index.map { "（动作 \($0 + 1)）" } ?? "")：\(message)"
        case .skipped(let skip):
            return WorkflowAutomationPresentation.skip(skip)
        case .diagnostic(let diagnostic):
            return "配置提示：\(diagnostic.message)"
        case .hotKeyConflict(_, let hotKey, let message):
            return "快捷键 \(hotKey.displayName) 注册冲突：\(message)"
        case .error(let message):
            return message
        }
    }

    static func message(_ error: any Error) -> String {
        if let error = error as? WorkflowAutomationBridgeError {
            switch error {
            case .unavailable:
                return "工作流或自动规则会话已关闭。"
            case .staleClipboard:
                return "剪贴板在触发后已变化，这条规则没有处理新内容。"
            case .manualRunActive:
                return "用户手动工作流正在运行；自动规则已跳过，未取消手动任务。"
            }
        }
        if let error = error as? NativeWorkflowAutomationError {
            switch error {
            case .busy:
                return "自动规则正在执行或保存，请稍后重试。"
            case .notStarted:
                return "先启用自动规则。"
            case .alreadyStarted:
                return "自动规则已经启动。"
            case .closed:
                return "自动规则会话已关闭。"
            case .emptyClipboard:
                return "当前剪贴板没有可用的文字、图片或文件。"
            case .hotKeyNotBound:
                return "先为这条规则绑定全局快捷键。"
            case .invalidHotKeyTarget:
                return "只有“全局快捷键”触发的规则可以绑定快捷键。"
            case .invalidImport:
                return "文件不是有效的自动规则导出文档。"
            case .definitionNotFound(let id):
                return "工作流不存在：\(id)"
            case .definitionDisabled(let id):
                return "工作流已停用：\(id)"
            default:
                return String(describing: error)
            }
        }
        if let error = error as? WorkflowAutomationError {
            switch error {
            case .invalidRule: return "规则名称、冷却时间或动作数量无效。"
            case .invalidConditions: return "条件无效；目标应用标识不能为空，且总量受上限约束。"
            case .invalidAction: return "动作引用的工作流 ID 无效。"
            case .invalidHotKey: return "快捷键无效；至少需要 Command、Option 或 Control 之一。"
            case .duplicateHotKey: return "这条快捷键已被本机其他规则占用。"
            case .capacityExceeded: return "规则、动作、快捷键或授权数量超过上限。"
            case .corruptStore: return "自动规则文件损坏，未覆盖原文件。"
            case .busy: return "自动规则正在执行，暂不能修改。"
            case .closed: return "自动规则存储已关闭。"
            default: return String(describing: error)
            }
        }
        if let error = error as? NativeWorkflowHotKeyRegistrationError {
            switch error {
            case .conflict: return "这个全局快捷键已被其他应用占用。"
            case .duplicate: return "这个全局快捷键与其他本机绑定重复。"
            case .invalidKey: return "快捷键无效。"
            case .notStarted: return "热键中心尚未启动。"
            case .failed(let status): return "快捷键注册失败（OSStatus \(status)）。"
            }
        }
        if let error = error as? NativeWorkflowError {
            switch error {
            case .clipboardChanged: return "执行期间剪贴板已变化，结果没有覆盖当前内容。"
            case .emptyClipboard: return "当前剪贴板没有可用的内容。"
            case .closed: return "工作流会话已关闭。"
            case .publicationFailed: return "工作流结果未能发布。"
            default: return WorkflowPresentation.message(error)
            }
        }
        if error is CancellationError { return "已取消。" }
        return WorkflowPresentation.message(error)
    }
}
