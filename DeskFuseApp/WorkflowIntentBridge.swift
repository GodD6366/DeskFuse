import AppIntents
import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import UniformTypeIdentifiers

enum WorkflowIntentError: Error, Equatable {
    case appNotRunning
    case unavailable
    case startupFailed(String)
    case workflowUnavailable(String)
    case workflowNotFound
    case workflowDisabled
    case configuredOutputInvalid
    case manualRunActive
    case automationUnavailable(String)
    case automationNotStarted
    case ruleNotFound
    case ruleDisabled
    case ruleNotManual
    case ruleSkipped(String)
    case clipboardUnavailable(String)
    case clipboardPreparation(String)
    case noClipboardInput
    case clipboardChanged
    case clipboardTooLarge
    case cancelled
    case resultEmpty
    case resultUnavailable(String)
    case runFailed(String)
}

extension WorkflowIntentError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .appNotRunning:
            return "DeskFuse 尚未启动，无法访问本机工作流。请先打开 DeskFuse 再重试。"
        case .unavailable:
            return "DeskFuse 正在退出或工作流会话已关闭。请重新打开 DeskFuse 后重试。"
        case .startupFailed(let message):
            return "DeskFuse 启动失败：\(message)"
        case .workflowUnavailable(let message):
            return "工作流会话不可用：\(message)"
        case .workflowNotFound:
            return "工作流已删除或不在本机目录中，请重新选择。"
        case .workflowDisabled:
            return "这个工作流已停用。请在 DeskFuse 中启用并保存后再运行。"
        case .configuredOutputInvalid:
            return "工作流的最后一个步骤不是复制或粘贴，不能执行流程末尾输出。请关闭“执行流程末尾输出”后重试。"
        case .manualRunActive:
            return "用户手动工作流正在运行。这个 intent 已跳过，没有取消手动任务；请等手动任务结束后重试。"
        case .automationUnavailable(let message):
            return "自动规则不可用：\(message)"
        case .automationNotStarted:
            return "自动规则尚未启用。请在 DeskFuse 工作流页面手动启用自动规则后重试；本入口不会自动注册全局快捷键或启动剪贴板观察。"
        case .ruleNotFound:
            return "规则已删除或不在本机目录中，请重新选择。"
        case .ruleDisabled:
            return "这条规则已停用。请在 DeskFuse 中启用后再运行。"
        case .ruleNotManual:
            return "这条规则不是手动触发规则，不能从 intent 直接执行。"
        case .ruleSkipped(let message):
            return "规则没有执行：\(message)"
        case .clipboardUnavailable(let message):
            return "剪贴板采集组件不可用：\(message)。未回退到 App 进程内读取。"
        case .clipboardPreparation(let message):
            return "剪贴板输入准备失败：\(message)"
        case .noClipboardInput:
            return "当前剪贴板没有可用的文字、图片或文件。"
        case .clipboardChanged:
            return "剪贴板在读取或执行期间已变化，这次请求没有处理新内容。"
        case .clipboardTooLarge:
            return "剪贴板内容超过工作流允许的大小。"
        case .cancelled:
            return "工作流已取消；可能由另一条本机任务接管。"
        case .resultEmpty:
            return "工作流没有返回可交付的结果。"
        case .resultUnavailable(let message):
            return "工作流结果未能交付：\(message)"
        case .runFailed(let message):
            return "工作流执行失败：\(message)"
        }
    }
}

struct WorkflowIntentRunResult: Sendable {
    let files: [IntentFile]
    let message: String
}

/// Bridges AppIntents to the app's existing workflow session and automation
/// controller. It never starts either subsystem and never accepts a script,
/// path, shell command or native Shortcuts identifier.
@MainActor
final class WorkflowIntentBridge {
    static let shared = WorkflowIntentBridge()

    private weak var runtime: AppRuntime?

    private init() {}

    func attach(_ runtime: AppRuntime) {
        self.runtime = runtime
    }

    func workflowEntities(for identifiers: [String]?) async throws -> [WorkflowEntity] {
        let runtime = try await readyRuntime()
        guard let session = runtime.workflows else {
            throw WorkflowIntentError.workflowUnavailable(
                runtime.workflowError ?? "工作流会话尚未打开。"
            )
        }
        let snapshot = try await session.snapshot()
        let selected = identifiers.map(Set.init)
        return snapshot.definitions
            .filter { $0.enabled && (selected?.contains($0.id) ?? true) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { WorkflowEntity(id: $0.id, name: $0.name) }
    }

    func ruleEntities(for identifiers: [String]?) async throws -> [WorkflowRuleEntity] {
        let runtime = try await readyRuntime()
        guard let automation = runtime.automation else {
            throw WorkflowIntentError.automationUnavailable("自动规则控制器尚未创建。")
        }
        do {
            try await automation.loadDocument()
        } catch {
            throw WorkflowIntentError.automationUnavailable(Self.describe(error))
        }
        let snapshot = await automation.snapshot()
        let selected = identifiers.map(Set.init)
        return snapshot.rules
            .filter {
                $0.isEnabled
                    && $0.trigger == .manual
                    && (selected?.contains($0.id) ?? true)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map {
                WorkflowRuleEntity(
                    id: $0.id,
                    name: $0.name,
                    actionCount: $0.actions.count
                )
            }
    }

    func runWorkflow(
        workflowID: String,
        performOutput: Bool
    ) async throws -> WorkflowIntentRunResult {
        let runtime = try await readyRuntime()
        guard let session = runtime.workflows else {
            throw WorkflowIntentError.workflowUnavailable(
                runtime.workflowError ?? "工作流会话尚未打开。"
            )
        }

        let snapshot = try await session.snapshot()
        guard let definition = snapshot.definitions.first(where: { $0.id == workflowID }) else {
            throw WorkflowIntentError.workflowNotFound
        }
        guard definition.enabled else {
            throw WorkflowIntentError.workflowDisabled
        }
        guard !runtime.manualWorkflowRunActive else {
            throw WorkflowIntentError.manualRunActive
        }

        guard await runtime.beginManualWorkflowRun() else {
            throw WorkflowIntentError.manualRunActive
        }
        defer { runtime.endManualWorkflowRun() }

        let outputMode: WorkflowOutputMode = performOutput ? .configured : .returnResult
        let pasteTarget = performOutput
            ? NativeWorkflowPasteController.captureFrontmost()
            : nil
        let prepared = try await prepareClipboardInput(runtime: runtime)
        defer { prepared.temporary?.remove() }
        try Task.checkCancellation()

        let result: WorkflowExecutionResult
        do {
            result = try await session.run(
                NativeWorkflowRunRequest(
                    workflowID: workflowID,
                    input: prepared.input,
                    outputMode: outputMode
                )
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.runError(error)
        }
        defer { result.lease?.close() }
        try Task.checkCancellation()
        guard runtime.workflows === session else { throw WorkflowIntentError.cancelled }

        let publication: NativeWorkflowPublication
        do {
            publication = try await runtime.publishWorkflowResult(
                result,
                expectedGeneration: prepared.generation,
                pasteTarget: pasteTarget
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.publicationError(error)
        }

        let files = try await Self.intentFiles(result: result, publication: publication)
        return WorkflowIntentRunResult(
            files: files,
            message: Self.runMessage(
                name: definition.name,
                performOutput: performOutput,
                publication: publication,
                fileCount: files.count
            )
        )
    }

    func runRule(ruleID: String) async throws -> String {
        let runtime = try await readyRuntime()
        guard !runtime.manualWorkflowRunActive else {
            throw WorkflowIntentError.manualRunActive
        }
        guard let automation = runtime.automation else {
            throw WorkflowIntentError.automationUnavailable("自动规则控制器尚未创建。")
        }
        do {
            try await automation.loadDocument()
        } catch {
            throw WorkflowIntentError.automationUnavailable(Self.describe(error))
        }
        let snapshot = await automation.snapshot()
        guard snapshot.isStarted else {
            throw WorkflowIntentError.automationNotStarted
        }
        guard let rule = snapshot.rules.first(where: { $0.id == ruleID }) else {
            throw WorkflowIntentError.ruleNotFound
        }
        guard rule.isEnabled else {
            throw WorkflowIntentError.ruleDisabled
        }
        guard rule.trigger == .manual else {
            throw WorkflowIntentError.ruleNotManual
        }

        guard !runtime.manualWorkflowRunActive else {
            throw WorkflowIntentError.manualRunActive
        }
        let admission: WorkflowAutomationAdmission
        do {
            admission = try await automation.submitManual(ruleIDs: [ruleID])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkflowIntentError.ruleSkipped(Self.describe(error))
        }
        if let skip = admission.skips.first {
            throw WorkflowIntentError.ruleSkipped(Self.ruleSkipDescription(skip))
        }
        guard let activation = admission.activations.first else {
            throw WorkflowIntentError.ruleSkipped("规则没有被自动规则调度器接纳。")
        }
        return "已提交规则「\(rule.name)」的 \(activation.actions.count) 个动作；"
            + "运行 \(activation.runID.uuidString) 已进入本机自动规则执行槽。"
    }

    private func readyRuntime() async throws -> AppRuntime {
        guard let runtime else { throw WorkflowIntentError.appNotRunning }
        if runtime.isStopping { throw WorkflowIntentError.unavailable }
        if runtime.workflows == nil {
            for _ in 0..<200 {
                try Task.checkCancellation()
                if runtime.workflows != nil { break }
                if runtime.isStopping { throw WorkflowIntentError.unavailable }
                if runtime.preferencesLoaded, !runtime.preferences.isFeatureEnabled(.workflows) {
                    throw WorkflowIntentError.workflowUnavailable("工作流已关闭。请在 DeskFuse 的「工作流」页面开启后重试。")
                }
                if let error = runtime.workflowError {
                    throw WorkflowIntentError.workflowUnavailable(error)
                }
                if let error = runtime.startupError, !runtime.isReady {
                    throw WorkflowIntentError.startupFailed(error)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        guard runtime.workflows != nil else {
            throw WorkflowIntentError.workflowUnavailable(
                runtime.workflowError
                    ?? "工作流会话尚未打开。请打开 DeskFuse 完成启动后重试。"
            )
        }
        return runtime
    }

    private func prepareClipboardInput(
        runtime: AppRuntime
    ) async throws -> (
        input: WorkflowInput,
        generation: Int,
        temporary: NativeWorkflowTemporaryInput?
    ) {
        let capture: WorkflowClipboardSnapshot
        do {
            capture = try await WorkflowClipboardCapture.shared.capture(
                pasteboardName: runtime.board.name.rawValue,
                allowOwnPublication: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ClipboardCaptureError {
            switch error {
            case .empty, .unsupported, .sensitive, .universalClipboard, .ownPublication,
                 .multipleItems, .fileTransferRequired:
                throw WorkflowIntentError.noClipboardInput
            case .changedDuringRead:
                throw WorkflowIntentError.clipboardChanged
            case .tooLarge:
                throw WorkflowIntentError.clipboardTooLarge
            case .timeout:
                throw WorkflowIntentError.clipboardUnavailable("采集超时")
            }
        } catch let error as ClipboardCaptureWorkerError {
            throw WorkflowIntentError.clipboardUnavailable(Self.describe(error))
        } catch {
            throw WorkflowIntentError.clipboardUnavailable(Self.describe(error))
        }

        let materialization: WorkflowClipboardMaterialization
        do {
            materialization = try await WorkflowClipboardCapture.materialize(
                capture,
                imageBaseDirectory: runtime.directory.appendingPathComponent(
                    "WorkflowInputs",
                    isDirectory: true
                )
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkflowIntentError.clipboardPreparation(Self.describe(error))
        }
        guard runtime.board.changeCount == capture.generation else {
            materialization.cleanup()
            throw WorkflowIntentError.clipboardChanged
        }
        return (materialization.input, capture.generation, materialization.temporary)
    }

    @concurrent private static func intentFiles(
        result: WorkflowExecutionResult,
        publication: NativeWorkflowPublication
    ) async throws -> [IntentFile] {
        try Task.checkCancellation()
        if !publication.files.isEmpty {
            return publication.files.map { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    return IntentFile(fileURL: url, type: .folder)
                }
                let type = UTType(filenameExtension: url.pathExtension) ?? .data
                if let size = values?.fileSize, size <= 8 * 1024 * 1024,
                   let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                    return IntentFile(
                        data: data,
                        filename: url.lastPathComponent,
                        type: type
                    )
                }
                return IntentFile(fileURL: url, type: type)
            }
        }
        if !result.text.isEmpty {
            return [
                IntentFile(
                    data: Data(result.text.utf8),
                    filename: "result.txt",
                    type: .plainText
                )
            ]
        }
        throw WorkflowIntentError.resultEmpty
    }

    nonisolated private static func runMessage(
        name: String,
        performOutput: Bool,
        publication: NativeWorkflowPublication,
        fileCount: Int
    ) -> String {
        guard performOutput else {
            return "已运行工作流「\(name)」，返回 \(fileCount) 个结果文件。"
        }
        switch publication.paste {
        case .pasted(let target):
            return "已运行工作流「\(name)」并粘贴到 \(target.localizedName)。"
        case .unavailable(let failure):
            let copied = publication.copied ? "结果已复制到剪贴板" : "结果未复制"
            return "已运行工作流「\(name)」；\(copied)，但未粘贴："
                + pasteFailureDescription(failure)
        case .notRequested:
            return publication.copied
                ? "已运行工作流「\(name)」，结果已复制到剪贴板。"
                : "已运行工作流「\(name)」，返回 \(fileCount) 个结果文件。"
        }
    }

    nonisolated private static func pasteFailureDescription(
        _ failure: NativeWorkflowPasteFailure
    ) -> String {
        switch failure {
        case .targetNotCaptured:
            return "没有可确认的原前台应用。"
        case .targetIsDeskFuse:
            return "原前台应用是 DeskFuse。"
        case .targetTerminated:
            return "原目标应用已关闭或已被替换。"
        case .targetNotFrontmost:
            return "原目标应用已不在最前。"
        case .accessibilityDenied:
            return "没有辅助功能权限。"
        case .clipboardChanged:
            return "剪贴板在发布前已变化。"
        case .pasteboardUnavailable:
            return "剪贴板不可用。"
        case .eventInjectionFailed:
            return "粘贴事件发送失败。"
        }
    }

    nonisolated private static func runError(_ error: Error) -> WorkflowIntentError {
        if let error = error as? WorkflowError {
            switch error {
            case .workflowNotFound:
                return .workflowNotFound
            case .workflowDisabled:
                return .workflowDisabled
            case .cancelled:
                return .cancelled
            case .invalidOutput:
                return .configuredOutputInvalid
            default:
                break
            }
        }
        return .runFailed(describe(error))
    }

    nonisolated private static func publicationError(_ error: Error) -> WorkflowIntentError {
        if let error = error as? NativeWorkflowError {
            switch error {
            case .clipboardChanged:
                return .clipboardChanged
            case .invalidResult, .publicationFailed:
                return .resultUnavailable(describe(error))
            case .closed, .pasteUnavailable, .emptyClipboard, .noInput:
                break
            }
        }
        if let error = error as? WorkflowError, error == .cancelled {
            return .cancelled
        }
        return .resultUnavailable(describe(error))
    }

    nonisolated private static func ruleSkipDescription(
        _ skip: WorkflowAutomationSkip
    ) -> String {
        let reason: String
        switch skip.reason {
        case .notTargeted:
            reason = "不在本次目标规则内"
        case .disabled:
            reason = "规则已停用"
        case .triggerMismatch:
            reason = "触发方式不匹配"
        case .conditionsNotMatched:
            reason = "条件不匹配"
        case .cooldown:
            reason = "仍在冷却期"
        case .remoteUnauthorized:
            reason = "没有有效的本机远端授权"
        case .missingHotKeyBinding:
            reason = "没有可用的快捷键绑定"
        case .duplicateEvent:
            reason = "重复事件已忽略"
        case .alreadyQueued:
            reason = "同一规则已在队列"
        case .queueFull:
            reason = "执行队列已满"
        case .depthExceeded:
            reason = "自动触发链已超过层数上限"
        case .echoSuppressed:
            reason = "检测到自身发布回环，已抑制"
        case .staleClipboard:
            reason = "剪贴板代次已过期"
        case .noMatchingRule:
            reason = "没有匹配规则"
        case .duplicateRuleID:
            reason = "规则 ID 重复"
        case .invalidRule:
            reason = "规则无效"
        }
        if let detail = skip.detail, !detail.isEmpty {
            return "\(reason)（\(detail)）"
        }
        return reason
    }

    nonisolated private static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError,
           let description = error.errorDescription,
           !description.isEmpty {
            return description
        }
        return String(describing: error)
    }
}
