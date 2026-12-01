import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct WorkflowsPageView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: WorkflowsModel
    @ObservedObject var automation: WorkflowsAutomationModel
    @State private var editingStep: StepEditor?
    @State private var shortcutStep: Int?
    @State private var showingAutomation = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if model.definitions.isEmpty, !model.loading {
                emptyLibrary
            } else {
                HStack(spacing: 0) {
                    workflowList
                        .frame(width: 268)
                        .frame(maxHeight: .infinity)
                    DFVerticalDivider()
                    editor
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task {
            await model.load()
            await model.loadShortcuts()
        }
        .sheet(item: $editingStep) { editor in
            WorkflowStepSheet(step: editor.step, index: editor.index, model: model)
        }
        .sheet(isPresented: Binding(
            get: { shortcutStep != nil },
            set: { if !$0 { shortcutStep = nil } }
        )) {
            if let index = shortcutStep { shortcutSheet(index) }
        }
        .sheet(isPresented: $showingAutomation) {
            WorkflowsAutomationPanel(runtime: runtime, model: automation, workflows: model)
                .frame(minWidth: 980, minHeight: 680)
        }
    }

    private var emptyLibrary: some View {
        VStack(spacing: DFSpace.l) {
            DFEmptyState(icon: .workflow,
                         title: "把重复操作串成一条流水线",
                         message: "工作流按顺序处理当前输入，运行一次即可完成压缩、转换、重命名或复制。",
                         actionTitle: "新建工作流",
                         action: { Task { await model.createWorkflow() } },
                         secondaryTitle: "设置自动规则",
                         secondaryAction: { showingAutomation = true })
            HStack(spacing: DFSpace.l) {
                emptyCapability("输入来自剪贴板", icon: .clipboard)
                emptyCapability("每步可单独调整", icon: .sliders)
                emptyCapability("结果可复制或粘贴", icon: .copy)
            }
            .padding(.bottom, DFSpace.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DFPalette.canvas(scheme))
    }

    private func emptyCapability(_ title: String, icon: DFLucideIcon) -> some View {
        HStack(spacing: DFSpace.xs) {
            DFIcon(icon, size: 13)
                .foregroundStyle(DFPalette.accent)
            Text(title).font(DFType.caption).dfSecondaryText()
        }
        .padding(.horizontal, DFSpace.m)
        .frame(height: 30)
        .background(DFPalette.surface(scheme), in: Capsule())
        .overlay {
            Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private var workflowList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("工作流").font(DFType.bodyMedium)
                Spacer()
                Button { Task { await model.createWorkflow() } } label: { DFIcon(.plus, size: 15) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("新建工作流")
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .frame(height: 46)
            DFDivider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.definitions, id: \.id) { definition in
                        workflowRow(definition)
                    }
                }
                .padding(DFSpace.s)
            }
            .scrollIndicators(.never)
            DFDivider()
            Button { showingAutomation = true } label: {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.sparkle, size: 14).dfSecondaryText()
                    Text("自动规则").font(DFType.body)
                    Spacer()
                    DFIcon(.chevronRight, size: 12).dfSecondaryText()
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(DFPalette.canvas(scheme))
    }

    private func workflowRow(_ definition: WorkflowDefinition) -> some View {
        let selected = model.selection == definition.id
        return Button {
            Task { await model.select(definition.id) }
        } label: {
            HStack(alignment: .top, spacing: DFSpace.s) {
                DFIcon(.workflow, size: 14)
                    .foregroundStyle(definition.enabled ? DFPalette.accent : DFPalette.secondaryText(scheme))
                    .frame(width: 28, height: 28)
                    .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(definition.name).font(DFType.bodyMedium).lineLimit(1)
                    Text("\(definition.steps.count) 步 · \(WorkflowPresentation.contentType(definition.inputType))")
                        .font(DFType.tiny).dfSecondaryText()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
            .background(selected ? DFPalette.surface(scheme) : .clear,
                        in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("复制") { Task { await model.duplicateSelected() } }
            Button("删除…", role: .destructive) { Task { await model.deleteSelected() } }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var editor: some View {
        if let draft = model.draft {
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.l) {
                    editorHeader(draft)
                    pipeline(draft)
                    runPanel(draft)
                    if let error = model.error {
                        DFNotice(tone: .warning, title: "工作流没有完成", message: error,
                                 actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
                    }
                }
                .frame(maxWidth: 800, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DFMetrics.pageInset)
            }
            .scrollIndicators(.never)
            .background(DFPalette.canvas(scheme))
        } else {
            DFEmptyState(icon: .workflow, title: "选择或新建一个工作流",
                         message: "把常用操作串成一条流水线，运行一次即可完成。",
                         actionTitle: "新建工作流", action: { Task { await model.createWorkflow() } })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DFPalette.canvas(scheme))
        }
    }

    private func editorHeader(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                TextField("工作流名称", text: Binding(
                    get: { model.draft?.name ?? "" },
                    set: { value in model.mutateDraft { $0.name = value } }
                ))
                .textFieldStyle(.plain)
                .font(DFType.pageTitle)
                .frame(maxWidth: 420)
                Toggle("启用", isOn: Binding(
                    get: { model.draft?.enabled ?? false },
                    set: { value in model.mutateDraft { $0.enabled = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                Spacer()
                if model.saving { ProgressView().controlSize(.small) }
                if model.isDirty {
                    Button("撤销修改") { model.revert() }
                        .buttonStyle(.dfSecondary)
                }
                Button("保存") { Task { await model.save() } }
                    .buttonStyle(.dfPrimary)
                    .disabled(!model.isDirty || model.saving || model.running)
            }
            HStack(spacing: DFSpace.s) {
                Text("输入").font(DFType.caption).dfSecondaryText()
                DFMenuPicker(accessibilityLabel: "输入类型",
                             options: WorkflowContentType.allCases.map { (value: $0, title: WorkflowPresentation.contentType($0)) },
                             selection: Binding(
                                get: { model.draft?.inputType ?? .any },
                                set: { value in model.mutateDraft { $0.inputType = value } }
                             ),
                             width: 150)
                if let message = model.notice {
                    Text(message).font(DFType.caption).foregroundStyle(DFPalette.success)
                }
                Spacer()
                if !model.conflicts.isEmpty {
                    DFStatusPill(text: "\(model.conflicts.count) 个快捷键冲突", tone: .warning)
                }
            }
        }
    }

    private func pipeline(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                DFSectionLabel("步骤", icon: .workflow)
                Spacer()
                Menu {
                    ForEach(WorkflowStepKind.allCases, id: \.self) { kind in
                        Button(WorkflowPresentation.stepKind(kind)) {
                            Task { await model.addStep(kind) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        DFIcon(.plus, size: 12)
                        Text("添加步骤")
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.running)
            }
            ScrollView(.horizontal) {
                HStack(spacing: DFSpace.s) {
                    inputNode(draft)
                    ForEach(Array(draft.steps.enumerated()), id: \.offset) { index, step in
                        connector
                        stepCard(step, index: index, count: draft.steps.count)
                    }
                }
                .padding(.vertical, DFSpace.xs)
            }
            .scrollIndicators(.never)
        }
    }

    private func inputNode(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            DFIcon(.inbox, size: 18)
                .foregroundStyle(DFPalette.accent)
            Text("输入").font(DFType.bodyMedium)
            Text(WorkflowPresentation.contentType(draft.inputType))
                .font(DFType.tiny).dfSecondaryText()
        }
        .padding(DFSpace.m)
        .frame(width: 126, height: 118, alignment: .topLeading)
        .dfCard(radius: DFRadius.control)
    }

    private var connector: some View {
        DFIcon(.arrowRight, size: 13)
            .dfSecondaryText()
            .frame(width: 18)
    }

    private func stepCard(_ step: WorkflowStep, index: Int, count: Int) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                Text(String(format: "%02d", index + 1))
                    .font(DFType.tiny.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(DFPalette.accent)
                Spacer()
                Menu {
                    Button("编辑…") { editingStep = StepEditor(index: index, step: step) }
                    if step.kind == .systemShortcut {
                        Button("绑定快捷键…") { shortcutStep = index }
                    }
                    Divider()
                    Button("上移") { Task { await model.moveStep(at: index, by: -1) } }
                        .disabled(index == 0)
                    Button("下移") { Task { await model.moveStep(at: index, by: 1) } }
                        .disabled(index == count - 1)
                    Button("删除", role: .destructive) { Task { await model.removeStep(at: index) } }
                } label: {
                    DFIcon(.ellipsis, size: 13).dfSecondaryText()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            DFIcon(stepIcon(step.kind), size: 17)
                .foregroundStyle(DFPalette.accent)
            Text(WorkflowPresentation.stepKind(step.kind))
                .font(DFType.bodyMedium)
            Text(summary(step))
                .font(DFType.tiny).dfSecondaryText().lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            if step.kind == .systemShortcut {
                Text(shortcutName(step))
                    .font(DFType.tiny)
                    .foregroundStyle(DFPalette.accent)
                    .lineLimit(1)
            }
        }
        .padding(DFSpace.m)
        .frame(width: 156, height: 118, alignment: .topLeading)
        .background(DFPalette.surface(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
        .onTapGesture { editingStep = StepEditor(index: index, step: step) }
    }

    private func stepIcon(_ kind: WorkflowStepKind) -> DFLucideIcon {
        switch kind {
        case .compress: .sliders
        case .resize: .photo
        case .convert: .refreshCw
        case .systemShortcut: .command
        case .textReplace: .pencil
        case .textTrim: .text
        case .rename: .doc
        case .zip: .folder
        case .copy: .copy
        case .paste: .clipboard
        }
    }

    private func summary(_ step: WorkflowStep) -> String {
        switch step.kind {
        case .compress: return "质量 \(step.quality)%"
        case .resize:
            if let percent = step.scalePercent { return "缩放到 \(percent)%" }
            if let edge = step.maxEdge { return "最长边 \(edge)px" }
            return "按最长边缩放"
        case .convert: return WorkflowPresentation.imageFormat(step.format)
        case .systemShortcut: return shortcutName(step)
        case .textReplace: return "“\(step.find)” → “\(step.replacement)”"
        case .textTrim: return "去掉首尾空白"
        case .rename: return "\(step.prefix)…\(step.suffix)"
        case .zip: return "打包为 ZIP"
        case .copy: return "复制结果"
        case .paste: return "粘贴到前台应用"
        }
    }

    private func shortcutName(_ step: WorkflowStep) -> String {
        if let binding = model.binding(for: step.shortcutID) { return binding.name }
        return step.shortcutName.isEmpty ? "尚未绑定" : step.shortcutName
    }

    private func runPanel(_ draft: WorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                DFSectionLabel("运行", icon: .play)
                Spacer()
                if model.running {
                    Button("取消") { model.cancelRun() }
                        .buttonStyle(.dfSecondary)
                } else {
                    Button("运行一次") { model.startRun() }
                        .buttonStyle(.dfPrimary)
                        .disabled(!model.canRun)
                }
            }
            HStack(spacing: DFSpace.s) {
                DFSegmented(options: WorkflowInputMode.allCases.map { (value: $0, title: $0.title) },
                            selection: $model.inputMode)
                    .frame(width: 250)
                if model.inputMode == .files {
                    Button("选择文件…") { chooseFiles() }
                        .buttonStyle(.dfSecondary)
                    Text(model.inputFiles.isEmpty ? "尚未选择" : "\(model.inputFiles.count) 个文件")
                        .font(DFType.caption).dfSecondaryText()
                }
                Spacer()
                if let summary = model.lastResultSummary {
                    Text(summary).font(DFType.caption).dfSecondaryText()
                }
            }
            if !model.lastResultText.isEmpty {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    HStack {
                        Text("结果").font(DFType.bodyMedium)
                        Spacer()
                        Button("复制文字") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.lastResultText, forType: .string)
                        }
                        .buttonStyle(.df(.secondary, compact: true))
                    }
                    Text(model.lastResultText)
                        .font(DFType.body)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.lastResultTextTruncated {
                        Text("结果较长，当前仅显示前 1 MiB。").font(DFType.caption).dfSecondaryText()
                    }
                }
                .padding(DFMetrics.cardPadding)
                .dfCard()
            }
            if !model.lastResultFiles.isEmpty {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    ForEach(model.lastResultFiles, id: \.path) { url in
                        HStack(spacing: DFSpace.s) {
                            DFIcon(.doc, size: 14).dfSecondaryText()
                            Text(url.lastPathComponent).font(DFType.body).lineLimit(1)
                            Spacer()
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                .buttonStyle(.df(.plain, compact: true))
                        }
                    }
                }
                .padding(DFMetrics.cardPadding)
                .dfCard()
            }
            if model.cleanupRequested {
                DFNotice(tone: .warning, title: "结果文件尚未清理",
                         message: "关闭结果或清理临时文件后可释放磁盘空间。",
                         actionTitle: "清理", action: { Task { await model.cleanResults() } })
            }
            Text("运行只处理当前剪贴板或你选择的文件快照；不会在后台持续监听。")
                .font(DFType.caption).dfSecondaryText()
        }
        .padding(DFMetrics.cardPadding)
        .dfCard()
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        model.inputFiles = panel.urls
    }

    private func shortcutSheet(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            Text("绑定快捷键").font(DFType.title)
            Text("快捷键只保存在本机，不会随工作流同步到其他 Mac。")
                .font(DFType.detail).dfSecondaryText()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.shortcutOptions, id: \.identifier) { option in
                        Button {
                            shortcutStep = nil
                            Task { await model.bindShortcut(stepIndex: index, descriptor: option) }
                        } label: {
                            HStack {
                                Text(option.name).font(DFType.body)
                                Spacer()
                                DFIcon(.chevronRight, size: 12)
                                    .dfSecondaryText()
                            }
                            .padding(.horizontal, DFSpace.m)
                            .frame(height: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 320)
            HStack {
                if let step = model.draft.flatMap({ $0.steps.indices.contains(index) ? $0.steps[index] : nil }),
                   let binding = model.binding(for: step.shortcutID) {
                    Button("移除绑定", role: .destructive) {
                        shortcutStep = nil
                        Task { await model.removeShortcutBinding(logicalID: binding.logicalID) }
                    }
                }
                Spacer()
                Button("取消") { shortcutStep = nil }
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 440)
    }
}

private struct StepEditor: Identifiable {
    let id = UUID()
    let index: Int
    let step: WorkflowStep
}

private struct WorkflowStepSheet: View {
    let index: Int
    @ObservedObject var model: WorkflowsModel
    @Environment(\.dismiss) private var dismiss
    @State private var step: WorkflowStep

    init(step: WorkflowStep, index: Int, model: WorkflowsModel) {
        self.index = index
        self.model = model
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            HStack {
                Text(WorkflowPresentation.stepKind(step.kind)).font(DFType.title)
                Spacer()
                Text(String(format: "步骤 %02d", index + 1)).font(DFType.caption).dfSecondaryText()
            }
            switch step.kind {
            case .compress:
                integerField("质量", value: Binding(
                    get: { Int(step.quality) },
                    set: { step.quality = UInt8(clamping: $0) }
                ), unit: "%")
                optionalBytesField("目标大小", value: $step.targetBytes)
            case .resize:
                optionalUIntField("最长边", value: $step.maxEdge, unit: "px")
                optionalUIntField("缩放比例", value: $step.scalePercent, unit: "%")
                Text("两项都留空会按最长边 2048px 处理。")
                    .font(DFType.caption).dfSecondaryText()
            case .convert:
                DFMenuPicker(accessibilityLabel: "输出格式",
                             options: WorkflowImageFormat.allCases.map { (value: $0, title: WorkflowPresentation.imageFormat($0)) },
                             selection: $step.format, width: 200)
                DFMenuPicker(accessibilityLabel: "输出形态",
                             options: WorkflowImageOutputShape.allCases.map { (value: $0, title: WorkflowPresentation.outputShape($0)) },
                             selection: $step.outputShape, width: 200)
            case .textReplace:
                TextField("查找", text: $step.find).textFieldStyle(.roundedBorder)
                TextField("替换为", text: $step.replacement).textFieldStyle(.roundedBorder)
            case .rename:
                TextField("前缀", text: $step.prefix).textFieldStyle(.roundedBorder)
                TextField("后缀", text: $step.suffix).textFieldStyle(.roundedBorder)
            default:
                Text(description).font(DFType.detail).dfSecondaryText()
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("应用") {
                    model.mutateDraft { draft in
                        guard draft.steps.indices.contains(index) else { return }
                        draft.steps[index] = step
                    }
                    dismiss()
                }
                .buttonStyle(.dfPrimary)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 460)
    }

    private var description: String {
        switch step.kind {
        case .systemShortcut: "这一步会触发一个已绑定的系统快捷键；快捷键在本机单独绑定。"
        case .textTrim: "去掉文字首尾的空白和换行，不需要额外参数。"
        case .zip: "把输入文件打包成一个 ZIP。"
        case .copy: "把结果写入剪贴板，结束流水线。"
        case .paste: "把结果粘贴到运行时最前面的应用。"
        default: "这一步没有额外参数。"
        }
    }

    private func integerField(_ title: String, value: Binding<Int>, unit: String) -> some View {
        HStack {
            Text(title).font(DFType.body)
            Spacer()
            TextField(title, value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 90)
                .multilineTextAlignment(.trailing)
            Text(unit).font(DFType.caption).dfSecondaryText()
        }
    }

    private func optionalUIntField(_ title: String, value: Binding<UInt32?>, unit: String) -> some View {
        HStack {
            Text(title).font(DFType.body)
            Spacer()
            TextField(title, text: Binding(
                get: { value.wrappedValue.map(String.init) ?? "" },
                set: { value.wrappedValue = UInt32($0.trimmingCharacters(in: .whitespaces)) }
            ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 100)
                .multilineTextAlignment(.trailing)
            Text(unit).font(DFType.caption).dfSecondaryText()
        }
    }

    private func optionalBytesField(_ title: String, value: Binding<UInt64?>) -> some View {
        HStack {
            Text(title).font(DFType.body)
            Spacer()
            TextField(title, text: Binding(
                get: { value.wrappedValue.map(String.init) ?? "" },
                set: { value.wrappedValue = UInt64($0.trimmingCharacters(in: .whitespaces)) }
            ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
                .multilineTextAlignment(.trailing)
            Text("bytes").font(DFType.caption).dfSecondaryText()
        }
    }
}
