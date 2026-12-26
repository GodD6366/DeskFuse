import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI

enum WorkflowTemplate: String, CaseIterable, Identifiable {
    case blank
    case compressImage
    case cleanText
    case zipFiles

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blank: "空白工作流"
        case .compressImage: "图片压缩转 JPEG"
        case .cleanText: "清理文字首尾空白"
        case .zipFiles: "文件打包为 ZIP"
        }
    }

    var subtitle: String {
        switch self {
        case .blank: "从零自由组合步骤"
        case .compressImage: "图片 → 转 JPEG → 压缩 85% → 复制"
        case .cleanText: "文字 → 去首尾空白 → 复制"
        case .zipFiles: "文件 → 打包 ZIP → 复制"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .blank: .plus
        case .compressImage: .photo
        case .cleanText: .text
        case .zipFiles: .folder
        }
    }

    func makeDefinition() -> WorkflowDefinition {
        let id = UUID().uuidString.lowercased()
        switch self {
        case .blank:
            return WorkflowDefinition(
                id: id,
                name: "新建工作流",
                enabled: true,
                inputType: .any,
                steps: [WorkflowStep(kind: .copy)]
            )
        case .compressImage:
            return WorkflowDefinition(
                id: id,
                name: "图片压缩转 JPEG",
                enabled: true,
                inputType: .image,
                steps: [
                    WorkflowStep(kind: .convert, format: .jpeg),
                    WorkflowStep(kind: .compress, quality: 85),
                    WorkflowStep(kind: .copy),
                ]
            )
        case .cleanText:
            return WorkflowDefinition(
                id: id,
                name: "清理文字空白",
                enabled: true,
                inputType: .text,
                steps: [
                    WorkflowStep(kind: .textTrim),
                    WorkflowStep(kind: .copy),
                ]
            )
        case .zipFiles:
            return WorkflowDefinition(
                id: id,
                name: "打包为 ZIP",
                enabled: true,
                inputType: .files,
                steps: [
                    WorkflowStep(kind: .zip),
                    WorkflowStep(kind: .copy),
                ]
            )
        }
    }
}

enum WorkflowInputMode: String, CaseIterable, Identifiable {
    case clipboard
    case files

    var id: String { rawValue }

    var title: String {
        switch self {
        case .clipboard: "当前剪贴板"
        case .files: "文件或文件夹"
        }
    }
}

@MainActor
final class WorkflowsModel: ObservableObject {
    @Published private(set) var definitions: [WorkflowDefinition] = []
    @Published private(set) var bindings: [WorkflowShortcutBinding] = []
    @Published private(set) var conflicts: [WorkflowConflict] = []
    @Published var selection: String?
    @Published var draft: WorkflowDefinition? {
        didSet {
            guard draft?.id != oldValue?.id || draft?.inputType != oldValue?.inputType else { return }
            inputMode = draft?.inputType == .files ? .files : .clipboard
            inputFiles = []
            notice = nil
            clearRunResult()
        }
    }
    @Published var loading = false
    @Published var saving = false
    @Published var running = false
    @Published var error: String? {
        didSet { DFLog.change("workflows", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published var notice: String?
    @Published var inputMode: WorkflowInputMode = .clipboard
    @Published var inputFiles: [URL] = []
    @Published private(set) var shortcutOptions: [WorkflowShortcutDescriptor] = []
    @Published private(set) var loadingShortcuts = false
    @Published private(set) var shortcutError: String?
    @Published var lastResultText = ""
    @Published var lastResultTextTruncated = false
    @Published var lastResultFiles: [URL] = []
    @Published var lastResultSummary: String?
    @Published var cleanupRequested = false
    @Published private(set) var cleanupIDs: [UUID] = []

    private let runtime: AppRuntime
    private let launchPasteTarget: NativeWorkflowPasteTarget?
    private var runTask: Task<Void, Never>?
    private var released = false

    init(runtime: AppRuntime) {
        self.runtime = runtime
        self.launchPasteTarget = NativeWorkflowPasteController.captureFrontmost()
    }

    var savedDefinition: WorkflowDefinition? {
        guard let selection else { return nil }
        return definitions.first { $0.id == selection }
    }

    var isDirty: Bool {
        guard let draft, let savedDefinition else { return draft != nil }
        return draft != savedDefinition
    }

    var hasUnboundShortcut: Bool {
        draft?.steps.contains { $0.kind == .systemShortcut && binding(for: $0.shortcutID) == nil } == true
    }

    var canRun: Bool {
        runtime.workflowReady
            && !running
            && !saving
            && !hasUnboundShortcut
            && (draft?.enabled ?? savedDefinition?.enabled) == true
            && (inputMode == .clipboard || !inputFiles.isEmpty)
    }

    func load(preserveDraft: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            guard let session = runtime.workflows else {
                error = runtime.workflowError ?? "工作流会话尚未打开。"
                return
            }
            let snapshot = try await session.snapshot()
            guard runtime.workflows === session else { return }
            let previous = preserveDraft && isDirty ? draft : nil
            definitions = snapshot.definitions
            bindings = snapshot.bindings
            conflicts = snapshot.conflicts
            if let previous, definitions.contains(where: { $0.id == previous.id }) {
                selection = previous.id
                draft = previous
            } else if let selection, definitions.contains(where: { $0.id == selection }) {
                draft = definitions.first { $0.id == selection }
            } else {
                selection = definitions.first?.id
                draft = definitions.first
            }
            error = definitions.isEmpty ? nil : snapshot.bindingError
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func select(_ id: String) async {
        guard id != selection else { return }
        if isDirty {
            await save()
            guard !isDirty else { return }
        }
        selection = id
        draft = definitions.first { $0.id == id }
        error = nil
    }

    func mutateDraft(_ body: (inout WorkflowDefinition) -> Void) {
        guard !running, var value = draft else { return }
        body(&value)
        draft = value
    }

    func stepBinding(index: Int) -> Binding<WorkflowStep> {
        Binding(
            get: {
                guard let draft = self.draft, draft.steps.indices.contains(index) else {
                    return WorkflowStep(kind: .copy)
                }
                return draft.steps[index]
            },
            set: { next in
                guard !self.running, var draft = self.draft,
                      draft.steps.indices.contains(index) else { return }
                draft.steps[index] = next
                self.draft = draft
            }
        )
    }

    func setEnabled(_ enabled: Bool) async {
        guard !running, !saving, var value = draft else { return }
        value.enabled = enabled
        draft = value
        await save()
        if isDirty {
            draft?.enabled = savedDefinition?.enabled ?? !enabled
        } else if error == nil {
            notice = enabled ? "已启用" : "已停用"
        }
    }

    func setInputType(_ inputType: WorkflowContentType) async {
        guard !running, !saving, var value = draft, value.inputType != inputType else { return }
        value.inputType = inputType
        draft = value
        await save()
    }

    func setOutputKind(_ kind: WorkflowStepKind) async {
        guard !running, !saving, kind == .copy || kind == .paste,
              var value = draft, !value.steps.isEmpty else { return }
        if value.steps[value.steps.count - 1].kind == kind { return }
        value.steps[value.steps.count - 1] = WorkflowStep(kind: kind)
        draft = value
        await save()
    }

    func updateStep(at index: Int, to step: WorkflowStep) async {
        guard !running, !saving, var value = draft,
              value.steps.indices.contains(index) else { return }
        value.steps[index] = step
        draft = value
        await save()
    }

    func save() async {
        guard !saving, !running, let draft, draft != savedDefinition else { return }
        guard let session = runtime.workflows else {
            error = runtime.workflowError ?? "工作流会话尚未打开。"
            return
        }
        saving = true
        defer { saving = false }
        error = nil
        do {
            try await session.save(draft)
            selection = draft.id
            await load(preserveDraft: false)
            notice = "已保存"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func revert() {
        guard !running else { return }
        draft = savedDefinition
        error = nil
    }

    func createWorkflow(template: WorkflowTemplate = .blank) async {
        guard !running, !saving, !loading, let session = runtime.workflows else { return }
        if isDirty {
            await save()
            guard !isDirty else { return }
        }
        let definition = template.makeDefinition()
        saving = true
        defer { saving = false }
        do {
            try await session.save(definition)
            selection = definition.id
            await load()
            if draft?.id == definition.id { notice = "已创建，默认手动运行" }
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func duplicateSelected() async {
        guard !running, let session = runtime.workflows else { return }
        if isDirty {
            await save()
            guard !isDirty else { return }
        }
        guard let source = savedDefinition else { return }
        let copy = WorkflowDefinition(
            id: UUID().uuidString.lowercased(),
            name: WorkflowPresentation.copyName(source.name),
            enabled: source.enabled,
            inputType: source.inputType,
            steps: source.steps
        )
        do {
            try await session.save(copy)
            await load()
            selection = copy.id
            draft = definitions.first { $0.id == copy.id } ?? copy
            notice = "已复制"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func deleteSelected() async {
        guard !running, let selection, let session = runtime.workflows else { return }
        do {
            try await session.delete(workflowID: selection)
            self.selection = nil
            draft = nil
            await load()
            notice = "已删除"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func addStep(_ kind: WorkflowStepKind) async {
        guard !running, kind != .copy, kind != .paste,
              var definition = draft,
              definition.steps.count < WorkflowLimits.maximumStepCount else {
            return
        }
        definition.steps.insert(WorkflowPresentation.defaultStep(kind), at: definition.processingStepCount)
        draft = definition
        await save()
    }

    /// 结果去向是可选的末尾步骤：复制 / 粘贴各占一个步骤，“只保留结果”则没有。
    func setOutput(_ target: WorkflowResultTarget) async {
        guard !running, var definition = draft, definition.resultTarget != target else { return }
        let processing = Array(definition.steps.prefix(definition.processingStepCount))
        guard target != .keep || !processing.isEmpty else {
            notice = "至少需要一个处理步骤，才能只保留结果。"
            return
        }
        definition.steps = processing
        if let kind = target.stepKind { definition.steps.append(WorkflowStep(kind: kind)) }
        draft = definition
        await save()
    }

    func removeStep(at index: Int) async {
        guard !running, var definition = draft,
              index >= 0, index < definition.processingStepCount,
              definition.steps.count > 1 else { return }
        definition.steps.remove(at: index)
        draft = definition
        await save()
    }

    func moveStep(at index: Int, by delta: Int) async {
        guard !running, var definition = draft,
              index >= 0, index < definition.processingStepCount else { return }
        let target = index + delta
        guard target >= 0, target < definition.processingStepCount else { return }
        definition.steps.swapAt(index, target)
        draft = definition
        await save()
    }

    func binding(for logicalID: String) -> WorkflowShortcutBinding? {
        bindings.first { $0.logicalID == logicalID }
    }

    func loadShortcuts() async {
        guard !loadingShortcuts, let session = runtime.workflows else { return }
        loadingShortcuts = true
        defer { loadingShortcuts = false }
        shortcutOptions = []
        shortcutError = nil
        do {
            shortcutOptions = try await session.listShortcuts()
        } catch {
            shortcutError = "无法读取本机快捷指令，请检查「快捷指令」应用后重试。"
        }
    }

    func bindShortcut(stepIndex: Int, descriptor: WorkflowShortcutDescriptor) async {
        guard !running, var definition = draft,
              definition.steps.indices.contains(stepIndex),
              definition.steps[stepIndex].kind == .systemShortcut,
              let session = runtime.workflows else { return }
        if definition.steps[stepIndex].shortcutID.isEmpty {
            definition.steps[stepIndex].shortcutID = UUID().uuidString.lowercased()
        }
        let logicalID = definition.steps[stepIndex].shortcutID
        do {
            _ = try await session.bindShortcut(
                logicalID: logicalID,
                identifier: descriptor.identifier,
                name: descriptor.name
            )
            definition.steps[stepIndex].shortcutName = descriptor.name
            draft = definition
            bindings = try await session.snapshot().bindings
            await save()
            notice = "已绑定 \(descriptor.name)"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func removeShortcutBinding(logicalID: String) async {
        guard let session = runtime.workflows else { return }
        do {
            try await session.removeShortcutBinding(logicalID: logicalID)
            bindings = try await session.snapshot().bindings
            notice = "已解除本机绑定"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func restoreConflict(_ conflict: WorkflowConflict) async {
        guard let session = runtime.workflows else { return }
        do {
            try await session.restoreConflict(id: conflict.id)
            await load()
            notice = "已恢复并发版本"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    func conflictWorkflowName(_ conflict: WorkflowConflict) -> String {
        guard let id = try? WorkflowRecord.workflowID(fromKey: conflict.record.key) else {
            return conflict.record.key
        }
        return definitions.first { $0.id == id }?.name ?? id
    }

    func startRun() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.performRun()
            self.runTask = nil
        }
    }

    func cancelRun() {
        runTask?.cancel()
        guard let session = runtime.workflows else { return }
        Task { await session.cancelActive() }
        notice = "正在取消…"
    }

    func prepareResultCleanup() async {
        guard !running, !saving, let session = runtime.workflows else { return }
        saving = true
        defer { saving = false }
        do {
            let results = try await session.retainedResults(protecting: lastResultFiles)
            cleanupIDs = results.filter { !$0.isProtected }.map(\.id)
            if cleanupIDs.isEmpty { notice = "没有可清理的旧结果。" }
            else { cleanupRequested = true }
        } catch { self.error = WorkflowPresentation.message(error) }
    }

    func cleanResults() async {
        guard !running, !saving, let session = runtime.workflows else { return }
        saving = true
        defer { saving = false; cleanupIDs = [] }
        do {
            let report = try await session.removeRetainedResults(cleanupIDs, protecting: lastResultFiles)
            notice = "已清理 \(report.removed.count) 个旧结果；保留 \(report.protected.count) 个使用中的结果。"
            if !report.skipped.isEmpty { error = "\(report.skipped.count) 个结果未能清理，可稍后重试。" }
        } catch { self.error = WorkflowPresentation.message(error) }
    }

    func releaseViews() {
        released = true
        if running { cancelRun() }
    }

    private func clearRunResult() {
        lastResultSummary = nil
        lastResultFiles = []
        lastResultText = ""
        lastResultTextTruncated = false
    }

    private func performRun() async {
        guard !running, !saving else { return }
        if isDirty {
            await save()
            guard !isDirty else { return }
        }
        guard let definition = savedDefinition else {
            error = "请选择一个工作流。"
            return
        }
        guard definition.enabled else {
            error = "这个工作流已停用。请打开右上角开关后再运行。"
            return
        }
        guard let session = runtime.workflows else {
            error = runtime.workflowError ?? "工作流会话尚未打开。"
            return
        }

        let pasteTarget = definition.steps.last?.kind == .paste
            ? Self.pasteTarget(launch: launchPasteTarget)
            : nil
        guard await runtime.beginManualWorkflowRun() else {
            error = "已有手动或系统快捷指令任务正在运行，请等待完成后再试。"
            return
        }
        defer { runtime.endManualWorkflowRun() }
        running = true
        error = nil
        notice = nil
        clearRunResult()

        var temporaryInput: NativeWorkflowTemporaryInput?
        var result: WorkflowExecutionResult?
        defer {
            temporaryInput?.remove()
            result?.lease?.close()
            running = false
        }

        do {
            let prepared = try await prepareInput()
            temporaryInput = prepared.temporary
            try Task.checkCancellation()
            result = try await session.run(
                NativeWorkflowRunRequest(workflowID: definition.id, input: prepared.input)
            )
            try Task.checkCancellation()
            guard let result else { throw NativeWorkflowError.invalidResult }
            guard runtime.workflows === session else { throw NativeWorkflowError.closed }
            let publication = try await runtime.publishWorkflowResult(
                result,
                expectedGeneration: prepared.generation,
                pasteTarget: pasteTarget
            )
            lastResultText = String(result.text.prefix(4_000))
            lastResultTextTruncated = result.text.count > 4_000
            lastResultFiles = publication.files
            switch publication.paste {
            case .pasted(let target):
                lastResultSummary = "已向 \(target.localizedName) 发送粘贴"
            case .unavailable(let failure):
                lastResultSummary = publication.copied
                    ? "已复制；未粘贴。结果已保留。"
                    : "已生成结果；未粘贴。结果已保留。"
                error = WorkflowPresentation.pasteFailure(failure)
                if failure == .accessibilityDenied, !runtime.ephemeral {
                    PermissionCoordinator.shared.ensurePermissions(.workflowPaste)
                }
            case .notRequested:
                if publication.copied {
                    if result.presentation.isText {
                        lastResultSummary = "已复制文字（\(result.text.count) 个字符）"
                    } else if let image = publication.files.first, publication.files.count == 1,
                              !result.presentation.images.isEmpty {
                        lastResultSummary = "已复制图片 \(image.lastPathComponent)"
                    } else {
                        lastResultSummary = "已复制 \(publication.files.count) 个文件或文件夹"
                    }
                } else {
                    lastResultSummary = "已生成结果"
                }
            }
            if !released {
                notice = lastResultSummary
            }
        } catch is CancellationError {
            if !released { notice = "已取消" }
        } catch WorkflowError.cancelled {
            if !released { notice = "已取消" }
        } catch NativeWorkflowError.clipboardChanged {
            self.error = "执行期间剪贴板已变化，结果没有覆盖当前内容。"
        } catch {
            self.error = WorkflowPresentation.message(error)
        }
    }

    private static func pasteTarget(
        launch: NativeWorkflowPasteTarget?
    ) -> NativeWorkflowPasteTarget? {
        let live = NativeWorkflowPasteController.captureFrontmost()
        if let live, !NativeWorkflowPasteController.isDeskFuse(live) {
            return live
        }
        if let launch, !NativeWorkflowPasteController.isDeskFuse(launch) {
            return launch
        }
        return live ?? launch
    }

    private func prepareInput() async throws -> (
        input: WorkflowInput,
        generation: Int,
        temporary: NativeWorkflowTemporaryInput?
    ) {
        switch inputMode {
        case .files:
            guard !inputFiles.isEmpty else { throw NativeWorkflowError.noInput }
            return (.files(inputFiles), runtime.board.changeCount, nil)
        case .clipboard:
            return try await prepareClipboardInput()
        }
    }

    private func prepareClipboardInput() async throws -> (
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
        } catch let error as ClipboardCaptureError {
            switch error {
            case .empty, .unsupported, .sensitive, .universalClipboard, .ownPublication, .multipleItems,
                 .fileTransferRequired:
                throw NativeWorkflowError.emptyClipboard
            case .changedDuringRead:
                throw NativeWorkflowError.clipboardChanged
            case .tooLarge, .timeout:
                throw error
            }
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
            throw NativeWorkflowError.clipboardChanged
        }
        return (materialization.input, capture.generation, materialization.temporary)
    }

}

/// 流水线末端的结果去向。`keep` 表示不写剪贴板、也不粘贴，结果只保留在工作流里。
enum WorkflowResultTarget: Hashable, CaseIterable {
    case keep
    case copy
    case paste

    var stepKind: WorkflowStepKind? {
        switch self {
        case .keep: nil
        case .copy: .copy
        case .paste: .paste
        }
    }

    var title: String {
        switch self {
        case .keep: "只保留结果"
        case .copy: "复制到剪贴板"
        case .paste: "粘贴到当前应用"
        }
    }
}

extension WorkflowDefinition {
    var resultTarget: WorkflowResultTarget {
        switch steps.last?.kind {
        case .copy: .copy
        case .paste: .paste
        default: .keep
        }
    }

    /// 不含末尾复制 / 粘贴的处理步骤数量。
    var processingStepCount: Int {
        resultTarget == .keep ? steps.count : steps.count - 1
    }

    /// The next step consumes the previous step's output, including a shortcut's declared type.
    var processingOutputType: WorkflowContentType {
        steps.prefix(processingStepCount).reduce(inputType) { type, step in
            switch step.kind {
            case .textReplace, .textTrim: .text
            case .rename, .zip: .files
            case .systemShortcut: step.shortcutOutput
            case .compress, .resize, .convert, .copy, .paste: type
            }
        }
    }
}

enum WorkflowPresentation {
    static let outputTargets: [(value: WorkflowResultTarget, title: String)] =
        WorkflowResultTarget.allCases.map { (value: $0, title: $0.title) }

    static func outputHint(_ target: WorkflowResultTarget) -> String {
        switch target {
        case .keep: "结果只显示在这里，不写入剪贴板。适合手动运行后先看一眼。"
        case .copy: "结果写入剪贴板，需要时自己按 ⌘V 粘贴。"
        case .paste: "结果会写入剪贴板，并粘贴到运行时最前面的应用。"
        }
    }

    static let pasteUnavailable = "“粘贴”只在能确认原前台应用、该应用仍是当前最前应用、不是 DeskFuse，且已授予辅助功能权限时执行；不会自动请求权限。窗口打开前的前台应用会作为候选；发布时目标不在最前或无法确认时，结果会复制到剪贴板并保留为文件，不会把 DeskFuse 当作粘贴目标。"

    static func pasteFailure(_ failure: NativeWorkflowPasteFailure) -> String {
        switch failure {
        case .targetNotCaptured:
            return "没有可确认的原前台应用，未粘贴。结果已复制到剪贴板并保留为结果文件。"
        case .targetIsDeskFuse:
            return "当前最前应用是 DeskFuse，不能把编辑器自身当作粘贴目标，未粘贴。结果已复制到剪贴板并保留为结果文件。"
        case .targetTerminated:
            return "原目标应用已关闭或已被替换，未粘贴。结果已复制到剪贴板并保留为结果文件。"
        case .targetNotFrontmost:
            return "原目标应用已不在最前，焦点发生变化，未粘贴。结果已复制到剪贴板并保留为结果文件。"
        case .accessibilityDenied:
            return "没有辅助功能权限，未发送粘贴。结果已复制到剪贴板并保留为结果文件；可在“系统设置 > 隐私与安全性 > 辅助功能”中授权后重试。"
        case .clipboardChanged:
            return "发布后剪贴板被其他应用改变，未粘贴。结果文件仍保留，可重新复制。"
        case .pasteboardUnavailable:
            return "当前不是系统通用剪贴板，未发送粘贴。结果已保留为文件；正式运行会使用系统剪贴板。"
        case .eventInjectionFailed:
            return "系统没有接受粘贴事件，未粘贴。结果已复制到剪贴板并保留为结果文件。"
        }
    }

    static let processingStepKinds: [WorkflowStepKind] = [
        .compress, .resize, .convert,
        .textReplace, .textTrim,
        .rename, .zip,
        .systemShortcut,
    ]

    static func stepCategory(_ kind: WorkflowStepKind) -> String {
        switch kind {
        case .compress, .resize, .convert: "图片处理"
        case .textReplace, .textTrim: "文字处理"
        case .rename, .zip: "文件处理"
        case .systemShortcut: "系统集成"
        case .copy, .paste: "输出"
        }
    }

    static func isStepCompatible(_ kind: WorkflowStepKind, with inputType: WorkflowContentType) -> Bool {
        switch kind {
        case .compress, .resize, .convert:
            inputType == .any || inputType == .image || inputType == .files
        case .textReplace, .textTrim:
            inputType == .any || inputType == .text
        case .rename, .zip:
            inputType == .any || inputType == .files
        case .systemShortcut, .copy, .paste:
            true
        }
    }

    static func stepKind(_ kind: WorkflowStepKind) -> String {
        switch kind {
        case .compress: "图片压缩"
        case .resize: "调整尺寸"
        case .convert: "格式转换"
        case .systemShortcut: "系统快捷指令"
        case .textReplace: "文字替换"
        case .textTrim: "首尾清理"
        case .rename: "批量重命名"
        case .zip: "ZIP 打包"
        case .copy: "复制"
        case .paste: "粘贴"
        }
    }

    static func contentType(_ type: WorkflowContentType) -> String {
        switch type {
        case .any: "任意"
        case .text: "文字"
        case .image: "图片"
        case .files: "文件"
        }
    }

    static func imageFormat(_ format: WorkflowImageFormat) -> String {
        switch format {
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .webp: "WebP"
        case .heic: "HEIC"
        }
    }

    static func outputShape(_ shape: WorkflowImageOutputShape) -> String {
        switch shape {
        case .followSource: "跟随输入"
        case .image: "图片"
        case .file: "文件"
        }
    }

    static func copyName(_ name: String) -> String {
        let suffix = " 副本"
        let maximum = WorkflowLimits.maximumNameCharacters - suffix.count
        return String(name.prefix(maximum)) + suffix
    }

    static func defaultStep(_ kind: WorkflowStepKind) -> WorkflowStep {
        switch kind {
        case .compress:
            WorkflowStep(kind: .compress, quality: 85)
        case .resize:
            WorkflowStep(kind: .resize, maxEdge: 2048)
        case .convert:
            WorkflowStep(kind: .convert, format: .jpeg)
        case .systemShortcut:
            WorkflowStep(kind: .systemShortcut, shortcutID: UUID().uuidString.lowercased())
        case .textReplace:
            WorkflowStep(kind: .textReplace, find: "查找内容", replacement: "查找内容")
        case .textTrim:
            WorkflowStep(kind: .textTrim)
        case .rename:
            WorkflowStep(kind: .rename)
        case .zip:
            WorkflowStep(kind: .zip)
        case .copy:
            WorkflowStep(kind: .copy)
        case .paste:
            WorkflowStep(kind: .paste)
        }
    }

    static func retarget(_ step: WorkflowStep, to kind: WorkflowStepKind) -> WorkflowStep {
        var next = step
        next.kind = kind
        switch kind {
        case .resize:
            if next.maxEdge == nil, next.scalePercent == nil { next.maxEdge = 2048 }
        case .textReplace:
            if next.find.isEmpty { next.find = "查找内容" }
        case .systemShortcut:
            if next.shortcutID.isEmpty { next.shortcutID = UUID().uuidString.lowercased() }
        case .compress, .convert:
            if next.quality == 0 { next.quality = 85 }
        case .textTrim, .rename, .zip, .copy, .paste:
            break
        }
        return next
    }

    static func isImage(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "webp", "heic", "heif", "tif", "tiff", "gif", "bmp":
            true
        default:
            false
        }
    }

    static func message(_ error: any Error) -> String {
        if error is ClipboardCaptureError || error is ClipboardCaptureWorkerError {
            return HistoryPresentation.recovery(error)
        }
        if let error = error as? NativeWorkflowError {
            switch error {
            case .closed: return "工作流会话已关闭。重新打开工作流窗口后再试。"
            case .pasteUnavailable: return pasteUnavailable
            case .clipboardChanged: return "执行期间剪贴板已变化，结果没有覆盖当前内容。"
            case .emptyClipboard: return "当前剪贴板没有可用的文字、文件或图片。"
            case .noInput: return "还没有选择输入文件或文件夹。"
            case .invalidResult: return "工作流结果未通过私有目录校验，未发布。"
            case .publicationFailed: return "结果未能写入剪贴板。请检查剪贴板状态后重试。"
            }
        }
        if let error = error as? WorkflowError {
            switch error {
            case .invalidName: return "名称不能为空，且不能超过 80 个字符。"
            case .invalidStepCount: return "工作流需要 1–32 个步骤。"
            case .invalidOutput: return "“复制”或“粘贴”只能作为最后一个步骤，且只能有一个。"
            case .workflowDisabled: return "这个工作流已停用。"
            case .workflowNotFound: return "工作流不存在，可能已被删除。"
            case .emptyFind: return "文字替换的“查找内容”不能为空。"
            case .invalidRename: return "重命名参数不能包含斜杠或空字符。"
            case .invalidImageParameters: return "图片参数超出允许范围，或“最长边/比例”只能选择一种。"
            case .textStepTypeMismatch(let index): return "第 \(index + 1) 步需要文字输入，但前面的步骤产出了其他类型。"
            case .fileStepTypeMismatch(let index): return "第 \(index + 1) 步需要文件输入，但前面的步骤产出了其他类型。"
            case .imageStepTypeMismatch(let index): return "第 \(index + 1) 步需要图片或文件输入。"
            case .unsupportedStep(let index, let kind): return "第 \(index + 1) 步“\(stepKind(kind))”与当前输入或前面的输出不兼容。"
            case .invalidShortcut(let index): return "第 \(index + 1) 步缺少有效的快捷指令逻辑 ID。"
            case .shortcutNotBound: return "这台 Mac 还没有绑定该快捷指令。请在步骤里选择本机快捷指令。"
            case .shortcutNotFound: return "绑定的快捷指令已不存在，请重新绑定。"
            case .shortcutFailed, .shortcutTimedOut: return "系统快捷指令没有完成。检查快捷指令本身后重试。"
            case .shortcutOutputMismatch: return "系统快捷指令返回的类型与步骤声明不一致。"
            case .unsupportedInputType: return "当前输入类型不符合工作流要求。"
            case .cancelled: return "已取消。"
            case .recursiveExecution: return "检测到工作流递归调用，已阻止。"
            case .textTooLarge: return "文字结果超过本机处理上限。"
            case .invalidSource, .sourceChanged: return "输入文件在运行期间发生变化，已停止且未发布结果。"
            case .fileTooLarge, .capacityExceeded: return "输入或结果超过允许的大小/数量上限。"
            case .imageDecodeFailed, .imageEncodeFailed: return "图片无法解码或编码。"
            case .imageEncodingUnsupported(let format): return "当前系统不支持编码 \(imageFormat(format))。"
            case .imageTooLarge, .imageTargetUnreachable: return "图片超过大小上限，或无法压到目标体积。"
            case .corruptStore: return "工作流目录文件损坏，未覆盖原文件。请保留目录并反馈问题。"
            default: return String(describing: error)
            }
        }
        if let error = error as? WorkflowShortcutBindingError {
            switch error {
            case .corrupt: return "本机快捷指令绑定文件损坏。"
            }
        }
        if let error = error as? ClipboardCaptureError {
            switch error {
            case .timeout:
                return "读取剪贴板超过 500 毫秒，已终止采集。请确认来源应用仍在使用中，然后重试。"
            case .tooLarge:
                return "剪贴板内容超过工作流输入上限，未读取。"
            case .changedDuringRead:
                return "读取期间剪贴板已变化，本次没有使用不完整的内容。"
            case .empty, .unsupported, .sensitive, .universalClipboard, .ownPublication, .multipleItems,
                 .fileTransferRequired:
                return "当前剪贴板没有可用的文字、文件或图片。"
            }
        }
        if let error = error as? ClipboardCaptureWorkerError {
            switch error {
            case .unavailable:
                return "剪贴板采集组件不可用，未回退到 App 进程内读取。请重新安装或反馈问题。"
            case .busy:
                return "上一项剪贴板采集尚未结束，请稍后重试。"
            case .invalidReply, .workerFailed:
                return "剪贴板采集组件没有返回完整结果，本次未读取内容。"
            }
        }
        return String(describing: error)
    }
}
