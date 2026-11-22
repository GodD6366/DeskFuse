import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct WorkflowsView: View {
    @ObservedObject var runtime: AppRuntime
    @StateObject var model: WorkflowsModel
    @StateObject var automation: WorkflowsAutomationModel
    @State private var deletePending = false
    @State private var pane: Pane = .definitions

    private enum Pane: String, CaseIterable {
        case definitions
        case automation
    }

    init(
        runtime: AppRuntime,
        model: WorkflowsModel,
        automation: WorkflowsAutomationModel
    ) {
        self.runtime = runtime
        _model = StateObject(wrappedValue: model)
        _automation = StateObject(wrappedValue: automation)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !runtime.workflowReady {
                unavailable
            } else if pane == .automation {
                WorkflowsAutomationPanel(
                    runtime: runtime,
                    model: automation,
                    workflows: model
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    sidebar.frame(minWidth: 220, idealWidth: 250, maxWidth: 320)
                    editor.frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let error = model.error {
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭", systemImage: "xmark") { model.error = nil }.labelStyle(.iconOnly)
                }.padding(12).background(.quaternary.opacity(0.3))
            }
            Divider()
            footer
        }
        .frame(minWidth: 860, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: runtime.workflowReady) {
            guard runtime.workflowReady else { return }
            await model.load(preserveDraft: true)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if !model.saving, !model.running { await model.load(preserveDraft: true) }
            }
        }
        .onDisappear { model.releaseViews() }
        .confirmationDialog(
            "删除这个工作流？",
            isPresented: $deletePending,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) { Task { await model.deleteSelected() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除会保留可恢复的删除标记；当前工作流列表里不再显示。")
        }
        .confirmationDialog("清理 \(model.cleanupIDs.count) 个旧结果？", isPresented: $model.cleanupRequested,
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) { Task { await model.cleanResults() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("保留当前结果、剪贴板引用和运行中的文件。若其他应用仍在使用旧结果文件，请先完成保存。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up").font(.title2).foregroundStyle(.secondary)
            Picker("", selection: $pane) {
                Text("工作流").tag(Pane.definitions)
                Text("自动规则").tag(Pane.automation)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            Spacer()
            if model.loading || model.saving { ProgressView().controlSize(.small) }
            if pane == .definitions {
                Button("新建", systemImage: "plus") { Task { await model.createWorkflow() } }
                    .disabled(model.running || model.saving)
                Button("复制", systemImage: "doc.on.doc") { Task { await model.duplicateSelected() } }
                    .disabled(model.savedDefinition == nil || model.running || model.saving)
                Button("删除", systemImage: "trash") { deletePending = true }
                    .disabled(model.savedDefinition == nil || model.running || model.saving)
                Button("重新载入", systemImage: "arrow.clockwise") { Task { await model.load() } }
                    .disabled(model.running || model.isDirty || model.saving)
            }
        }.padding(16)
    }

    private var unavailable: some View {
        VStack(spacing: 12) {
            if let message = runtime.workflowError ?? runtime.startupError {
                ContentUnavailableView {
                    Label("工作流未能打开", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message).textSelection(.enabled)
                } actions: {
                    Button("重试") {
                        if runtime.workflowError != nil { runtime.retryWorkflows() }
                        else { runtime.start() }
                    }
                }
            } else {
                ProgressView()
                Text("正在打开工作流目录…").foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebar: some View {
        VStack(spacing: 10) {
            List(
                selection: Binding(
                    get: { model.selection },
                    set: { value in
                        guard let value else { return }
                        Task { await model.select(value) }
                    }
                )
            ) {
                ForEach(model.definitions, id: \.id) { definition in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(definition.enabled ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            Text(definition.name).lineLimit(2)
                        }
                        Text("\(WorkflowPresentation.contentType(definition.inputType)) · \(definition.steps.count) 步")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .tag(definition.id)
                }
            }
            .listStyle(.sidebar)
            .disabled(model.saving || model.running)
            if model.definitions.isEmpty, !model.loading {
                ContentUnavailableView {
                    Label("还没有工作流", systemImage: "square.stack.3d.up")
                } description: {
                    Text("新建一个，选择输入与步骤，保存后启用。")
                } actions: {
                    Button("新建工作流") { Task { await model.createWorkflow() } }
                }
                .frame(maxHeight: 240)
            }
            if !model.conflicts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("并发版本").font(.headline)
                    ForEach(model.conflicts, id: \.id) { conflict in
                        HStack {
                            Text(model.conflictWorkflowName(conflict)).font(.caption).lineLimit(1)
                            Spacer()
                            Button("恢复") { Task { await model.restoreConflict(conflict) } }
                                .controlSize(.small)
                        }
                    }
                }
                .padding(12)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 10)
            }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder private var editor: some View {
        if let draft = model.draft {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    editorHeader(draft)
                    stepEditors(draft)
                    runPanel(draft)
                }
                .padding(20)
                .disabled(model.saving)
            }
        } else {
            ContentUnavailableView(
                "选择或新建工作流",
                systemImage: "slider.horizontal.3",
                description: Text("左侧选择工作流后编辑步骤、绑定快捷指令并运行。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func editorHeader(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TextField(
                    "名称",
                    text: Binding(
                        get: { model.draft?.name ?? "" },
                        set: { value in model.mutateDraft { $0.name = value } }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.title3)
                Toggle(
                    "启用",
                    isOn: Binding(
                        get: { model.draft?.enabled ?? false },
                        set: { value in model.mutateDraft { $0.enabled = value } }
                    )
                )
                .toggleStyle(.switch)
            }
            HStack {
                Picker(
                    "输入类型",
                    selection: Binding(
                        get: { model.draft?.inputType ?? .any },
                        set: { value in model.mutateDraft { $0.inputType = value } }
                    )
                ) {
                    ForEach(WorkflowContentType.allCases, id: \.self) { type in
                        Text(WorkflowPresentation.contentType(type)).tag(type)
                    }
                }
                .frame(maxWidth: 260)
                Spacer()
                if model.isDirty {
                    Label("未保存", systemImage: "pencil.circle.fill")
                        .font(.callout).foregroundStyle(.orange)
                }
                Button("还原") { model.revert() }
                    .disabled(!model.isDirty || model.running)
                Button("保存") { Task { await model.save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isDirty || model.saving || model.running)
            }
            Text("最多 32 步。处理步骤顺序执行；末尾只能是复制或粘贴。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func stepEditors(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("步骤").font(.headline)
                Spacer()
                Menu("添加步骤") {
                    ForEach(
                        WorkflowStepKind.allCases.filter { $0 != .copy && $0 != .paste },
                        id: \.self
                    ) { kind in
                        Button(WorkflowPresentation.stepKind(kind)) {
                            Task { await model.addStep(kind) }
                        }
                    }
                }
                .disabled(
                    draft.steps.count >= WorkflowLimits.maximumStepCount
                        || model.running
                )
            }
            .padding(.bottom, 8)
            ForEach(Array(draft.steps.indices), id: \.self) { index in
                StepEditor(
                    step: model.stepBinding(index: index),
                    index: index,
                    isOutput: index == draft.steps.count - 1,
                    isFirst: index == 0,
                    isLastProcessing: index == draft.steps.count - 2,
                    model: model
                )
                if index < draft.steps.count - 1 { Divider() }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
    }

    private func runPanel(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("运行").font(.headline)
            Picker("输入", selection: $model.inputMode) {
                ForEach(WorkflowInputMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)

            if model.inputMode == .files {
                HStack {
                    Button("选择文件或文件夹…", systemImage: "folder") { chooseInputFiles() }
                        .disabled(model.running)
                    if !model.inputFiles.isEmpty {
                        Button("清空") { model.inputFiles = [] }.disabled(model.running)
                        Text("\(model.inputFiles.count) 项").foregroundStyle(.secondary)
                    }
                }
                if !model.inputFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.inputFiles, id: \.path) { url in
                            Text(url.path).font(.caption).lineLimit(1).textSelection(.enabled)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
                }
            } else {
                Text("读取当前剪贴板的文字、图片或文件引用；执行期间剪贴板变化时不会覆盖新内容。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if draft.steps.last?.kind == .paste {
                Text(WorkflowPresentation.pasteUnavailable)
                    .font(.callout).foregroundStyle(.orange)
            }

            HStack(spacing: 12) {
                Button("运行", systemImage: "play.fill") { model.startRun() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canRun)
                if model.running {
                    Button("取消", systemImage: "stop.fill") { model.cancelRun() }
                    ProgressView().controlSize(.small)
                }
                if let summary = model.lastResultSummary {
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.canRun, let reason = runDisabledReason(draft) {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            if !model.lastResultText.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("文字结果").font(.callout.weight(.semibold))
                    Text(model.lastResultText)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.lastResultTextTruncated {
                        Text("这里只显示前 4000 个字符；完整结果已复制。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            }
            if !model.lastResultFiles.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.lastResultFiles, id: \.path) { url in
                            Text(url.path).font(.caption).lineLimit(1).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting(model.lastResultFiles)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
    }

    private func runDisabledReason(_ draft: WorkflowDefinition) -> String? {
        if model.running { return nil }
        if model.isDirty { return "先保存当前修改。" }
        if !draft.enabled { return "这个工作流当前停用。" }
        if model.inputMode == .files, model.inputFiles.isEmpty { return "先选择输入文件或文件夹。" }
        return nil
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let notice = model.notice {
                Text(notice).foregroundStyle(.secondary)
            } else {
                Text("定义可同步 · 接收定义不会运行")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("清理旧结果…") { Task { await model.prepareResultCleanup() } }
                .disabled(model.running || model.saving)
            Button("复制诊断") { Task {
                let text = await runtime.diagnostics(error: model.error ?? runtime.workflowError)
                let board = runtime.board
                board.clearContents()
                board.setString(text, forType: .string)
            } }
            .disabled(model.running)
            Button("反馈问题", systemImage: "bubble.left") { HistoryView.feedback() }
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func chooseInputFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.prompt = "选择"
        if panel.runModal() == .OK {
            model.inputFiles = panel.urls
        }
    }
}

private enum WorkflowResizeMode: String, CaseIterable, Identifiable {
    case longestEdge
    case scale

    var id: String { rawValue }
}

private struct StepEditor: View {
    @Binding var step: WorkflowStep
    let index: Int
    let isOutput: Bool
    let isFirst: Bool
    let isLastProcessing: Bool
    @ObservedObject var model: WorkflowsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("\(index + 1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 22, alignment: .trailing)
                if isOutput {
                    Picker("输出方式", selection: $step.kind) {
                        Text("复制").tag(WorkflowStepKind.copy)
                        Text("粘贴").tag(WorkflowStepKind.paste)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 180)
                } else {
                    Picker(
                        "步骤类型",
                        selection: Binding(
                            get: { step.kind },
                            set: { kind in
                                step = WorkflowPresentation.retarget(step, to: kind)
                            }
                        )
                    ) {
                        ForEach(
                            WorkflowStepKind.allCases.filter { $0 != .copy && $0 != .paste },
                            id: \.self
                        ) { kind in
                            Text(WorkflowPresentation.stepKind(kind)).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                }
                Spacer()
                if !isOutput {
                    Button {
                        Task { await model.moveStep(at: index, by: -1) }
                    } label: { Image(systemName: "chevron.up") }
                    .disabled(isFirst || model.running)
                    .help("上移")
                    Button {
                        Task { await model.moveStep(at: index, by: 1) }
                    } label: { Image(systemName: "chevron.down") }
                    .disabled(isLastProcessing || model.running)
                    .help("下移")
                    Button {
                        Task { await model.removeStep(at: index) }
                    } label: { Image(systemName: "trash") }
                    .disabled(model.running)
                    .help("删除步骤")
                }
            }
            Group {
                switch step.kind {
                case .compress:
                    imageQuality
                    imageTarget
                    imageOutputShape
                case .resize:
                    resizeControls
                    imageOutputShape
                case .convert:
                    Picker("目标格式", selection: $step.format) {
                        ForEach(WorkflowImageFormat.allCases, id: \.self) { format in
                            Text(WorkflowPresentation.imageFormat(format)).tag(format)
                        }
                    }
                    .frame(maxWidth: 260)
                    imageQuality
                    imageOutputShape
                case .systemShortcut:
                    shortcutControls
                case .textReplace:
                    parameterField("查找内容（区分大小写）", text: $step.find)
                    parameterField("替换为", text: $step.replacement)
                case .textTrim:
                    Text("删除整段文字首尾空白，不改动中间内容。").foregroundStyle(.secondary)
                case .rename:
                    parameterField("查找内容（可选）", text: $step.find)
                    parameterField("替换为（可选）", text: $step.replacement)
                    HStack {
                        parameterField("前缀", text: $step.prefix)
                        parameterField("后缀", text: $step.suffix)
                    }
                    Text("只修改顶层项目名称；文件保留扩展名，目录内部名称不变。")
                        .font(.caption).foregroundStyle(.secondary)
                case .zip:
                    Text("把当前全部顶层文件和目录打成一个 ZIP，保持目录层级。")
                        .foregroundStyle(.secondary)
                case .copy:
                    Text("把当前结果写入系统剪贴板。文字保持文字，单张图片保持图片，其余结果以文件引用发布。")
                        .foregroundStyle(.secondary)
                case .paste:
                    Text(WorkflowPresentation.pasteUnavailable)
                        .foregroundStyle(.orange)
                }
            }
            .disabled(model.running)
        }
        .padding(.vertical, 10)
    }

    private var imageQuality: some View {
        HStack {
            Text("质量").frame(width: 72, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(step.quality) },
                    set: { step.quality = UInt8(min(100, max(1, $0.rounded()))) }
                ),
                in: 1...100,
                step: 1
            )
            Text("\(step.quality)").monospacedDigit().frame(width: 32, alignment: .trailing)
        }
    }

    private var imageTarget: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                "限制最终体积",
                isOn: Binding(
                    get: { step.targetBytes != nil },
                    set: { step.targetBytes = $0 ? 2 * 1024 * 1024 : nil }
                )
            )
            .toggleStyle(.checkbox)
            if step.targetBytes != nil {
                HStack {
                    Text("目标体积（MiB）").frame(width: 140, alignment: .leading)
                    TextField(
                        "2",
                        value: Binding(
                            get: { Double(step.targetBytes ?? 2 * 1024 * 1024) / 1_048_576 },
                            set: { value in
                                let bytes = UInt64(max(0, value) * 1_048_576)
                                step.targetBytes = bytes
                            }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                }
            }
        }
    }

    private var imageOutputShape: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("输出形态", selection: $step.outputShape) {
                ForEach(WorkflowImageOutputShape.allCases, id: \.self) { shape in
                    Text(WorkflowPresentation.outputShape(shape)).tag(shape)
                }
            }
            .frame(maxWidth: 260)
            Text("输出形态当前只随定义保存；共享结果物化在下一批接入。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var resizeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(
                "缩放方式",
                selection: Binding(
                    get: { step.maxEdge != nil ? WorkflowResizeMode.longestEdge : .scale },
                    set: { mode in
                        if mode == .longestEdge {
                            step.maxEdge = step.maxEdge ?? 2048
                            step.scalePercent = nil
                        } else {
                            step.scalePercent = step.scalePercent ?? 80
                            step.maxEdge = nil
                        }
                    }
                )
            ) {
                Text("最长边").tag(WorkflowResizeMode.longestEdge)
                Text("按比例").tag(WorkflowResizeMode.scale)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)
            if step.maxEdge != nil {
                HStack {
                    Text("最长边（像素）").frame(width: 100, alignment: .leading)
                    Stepper(
                        value: Binding(
                            get: { Int(step.maxEdge ?? 2048) },
                            set: { step.maxEdge = UInt32(min(16_384, max(1, $0))) }
                        ),
                        in: 1...16_384
                    ) {
                        Text("\(step.maxEdge ?? 2048)").monospacedDigit()
                    }
                }
            } else {
                HStack {
                    Text("缩放比例").frame(width: 100, alignment: .leading)
                    Stepper(
                        value: Binding(
                            get: { Int(step.scalePercent ?? 80) },
                            set: { step.scalePercent = UInt32(min(100, max(1, $0))) }
                        ),
                        in: 1...100
                    ) {
                        Text("\(step.scalePercent ?? 80)%").monospacedDigit()
                    }
                }
            }
        }
    }

    private var shortcutControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            parameterField("逻辑 ID（随定义保存）", text: $step.shortcutID)
            parameterField("显示名称", text: $step.shortcutName)
            Picker("返回类型", selection: $step.shortcutOutput) {
                ForEach(WorkflowContentType.allCases, id: \.self) { type in
                    Text(WorkflowPresentation.contentType(type)).tag(type)
                }
            }
            .frame(maxWidth: 260)
            HStack {
                if let binding = model.binding(for: step.shortcutID) {
                    Label("本机绑定：\(binding.name)", systemImage: "link")
                        .foregroundStyle(.secondary)
                } else {
                    Label("本机尚未绑定", systemImage: "link.badge.plus")
                        .foregroundStyle(.orange)
                }
                Spacer()
                Menu("选择本机快捷指令") {
                    ForEach(model.shortcutOptions, id: \.identifier) { descriptor in
                        Button(descriptor.name) {
                            Task { await model.bindShortcut(stepIndex: index, descriptor: descriptor) }
                        }
                    }
                    if !model.shortcutOptions.isEmpty { Divider() }
                    Button("读取或刷新本机快捷指令…") { Task { await model.loadShortcuts() } }
                }
                if model.binding(for: step.shortcutID) != nil {
                    Button("解除绑定") {
                        Task { await model.removeShortcutBinding(logicalID: step.shortcutID) }
                    }
                }
            }
            Text("快捷指令本体只留在本机；定义只保存逻辑 ID。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func parameterField(_ title: String, text: Binding<String>) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).frame(width: 160, alignment: .leading)
            TextField(title, text: text, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
        }
    }
}
