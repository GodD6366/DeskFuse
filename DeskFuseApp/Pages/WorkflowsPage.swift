import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

struct WorkflowsPageView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: WorkflowsModel
    @ObservedObject var automation: WorkflowsAutomationModel
    @State private var editingStep: StepEditor?
    @State private var shortcutStep: Int?
    @State private var workflowQuery = ""
    @State private var loadingLibrary = true
    @State private var choosingTemplate = false
    @State private var pendingDeletion: WorkflowDefinition?
    @State private var showingAutomation = false
    @State private var hoveredWorkflowID: AnyHashable?
    @Namespace private var workflowListNS
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let error = runtime.startupError {
                DFEmptyState(icon: .alert, title: "本机数据未能打开", message: error,
                             actionTitle: "重试", action: { runtime.start() },
                             secondaryTitle: "反馈问题", secondaryAction: { DeskFuseSupport.feedback(error: error) })
            } else if !runtime.workflowReady, let error = runtime.workflowError {
                DFEmptyState(icon: .workflow, title: "无法打开工作流", message: error,
                             actionTitle: "重试", action: { runtime.retryWorkflows() })
            } else if !runtime.workflowReady || loadingLibrary || (model.loading && model.definitions.isEmpty) {
                ProgressView("正在读取工作流…")
            } else if model.definitions.isEmpty {
                emptyLibrary
            } else {
                HStack(spacing: 0) {
                    workflowList
                        .frame(width: 240)
                        .frame(maxHeight: .infinity)
                    DFVerticalDivider()
                    editor
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: runtime.workflowReady) {
            loadingLibrary = true
            guard runtime.workflowReady else { return }
            await model.load(preserveDraft: true)
            guard !Task.isCancelled else { return }
            loadingLibrary = false
            await automation.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: AIWorkflowDraft.didSave)) { notification in
            guard let source = notification.object as? AppRuntime, source === runtime, runtime.workflowReady else { return }
            Task { await model.load(preserveDraft: true) }
        }
        .onChange(of: model.selection) { _, _ in
            automation.notice = nil
        }
        .onChange(of: showingAutomation) { _, showing in
            if !showing { Task { await automation.refresh() } }
        }
        .alert("删除工作流？", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { workflow in
            Button("删除", role: .destructive) {
                Task {
                    await model.select(workflow.id)
                    guard model.savedDefinition?.id == workflow.id else { return }
                    await model.deleteSelected()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { workflow in
            Text("将删除「\(workflow.name)」及其所有步骤。此操作无法撤销。")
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

    @ViewBuilder private var emptyLibrary: some View {
        if let error = model.error {
            DFEmptyState(icon: .workflow, title: "工作流操作未完成", message: error,
                         actionTitle: "重新读取", action: { Task { await model.load() } })
        } else {
            DFEmptyState(icon: .workflow, title: "新建第一个工作流",
                         message: "用模板清理文字、压缩图片或打包文件，也可以从空白开始。创建后点「运行一次」查看结果。",
                         actionTitle: "从模板或空白创建…", action: { choosingTemplate = true },
                         secondaryTitle: "高级规则",
                         secondaryAction: { showingAutomation = true })
                .disabled(model.saving)
                .confirmationDialog("选择工作流模板", isPresented: $choosingTemplate, titleVisibility: .visible) {
                    templateChoices
                    Button("取消", role: .cancel) {}
                }
        }
    }

    private var templateChoices: some View {
        ForEach(WorkflowTemplate.allCases) { template in
            Button(template.title) {
                workflowQuery = ""
                Task { await model.createWorkflow(template: template) }
            }
        }
    }

    private var matchingWorkflows: [WorkflowDefinition] {
        let query = workflowQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.definitions }
        return model.definitions.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var workflowList: some View {
        let matches = matchingWorkflows
        return VStack(spacing: 0) {
            HStack(spacing: DFSpace.s) {
                DFGlassSearchField(placeholder: "搜索工作流", text: $workflowQuery, shortcut: nil, height: 30)
                Menu {
                    templateChoices
                } label: {
                    DFIcon(.plus, size: 14)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.running || model.saving)
                .accessibilityLabel("新建工作流或从模板创建")
            }
            .padding(.horizontal, DFSpace.m)
            .frame(height: 52)
            DFGlassDivider()
            ScrollView {
                LazyVStack(spacing: DFSpace.xs) {
                    if matches.isEmpty, !model.loading {
                        Text("没有匹配的工作流").font(DFType.bodyMedium)
                            .padding(.top, DFSpace.xl)
                        Button("清除搜索") { workflowQuery = "" }
                            .buttonStyle(.df(.plain, compact: true))
                    }
                    ForEach(matches, id: \.id) { definition in
                        workflowRow(definition)
                    }
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, DFSpace.s + 2)
            }
            .scrollIndicators(.never)
            DFGlassDivider()
            Button { showingAutomation = true } label: {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.sparkle, size: 14)
                        .foregroundStyle(DFPalette.systemAccent)
                    Text("高级规则").font(DFType.bodyMedium)
                    Spacer()
                    DFIcon(.chevronRight, size: 12).dfSecondaryText()
                }
                .padding(.horizontal, DFSpace.s)
                .frame(height: 36)
                .background(DFPalette.glassStagePillFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
            }
            .buttonStyle(.dfPressScale)
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
        }
        .background(Color.clear)
    }

    private func workflowRow(_ definition: WorkflowDefinition) -> some View {
        let selected = model.selection == definition.id
        let hovering = hoveredWorkflowID == AnyHashable(definition.id)
        let rowShape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        return Button {
            _ = withMotion(DFMotion.snappy) {
                Task { await model.select(definition.id) }
            }
        } label: {
            HStack(alignment: .top, spacing: DFSpace.s) {
                DFIcon(.workflow, size: 14)
                    .foregroundStyle(definition.enabled ? DFPalette.systemAccent : DFPalette.secondaryText(scheme))
                    .frame(width: 28, height: 28)
                    .background(
                        definition.enabled ? DFPalette.accentSoft : DFPalette.glassBlockSubtle(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(definition.name)
                        .font(selected ? DFType.bodyMedium.weight(.semibold) : DFType.bodyMedium)
                        .lineLimit(1)
                    Text("\(definition.steps.count) 步 · \(WorkflowPresentation.contentType(definition.inputType))")
                        .font(DFType.tiny).dfSecondaryText()
                }
                Spacer(minLength: 0)
                if !definition.enabled {
                    DFBadge(text: "停用", tone: .neutral)
                }
            }
            .padding(.horizontal, DFSpace.s)
            .padding(.vertical, DFSpace.s)
            .background {
                if selected {
                    rowShape
                        .fill(DFPalette.glassSidebarSelection(scheme))
                        .overlay {
                            rowShape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 5, y: 1.5)
                        .matchedGeometryEffect(id: "workflow-list-pill", in: workflowListNS)
                } else if hovering {
                    rowShape
                        .fill(DFPalette.glassSidebarHover(scheme))
                }
            }
            .contentShape(rowShape)
        }
        .buttonStyle(.dfPressScale)
        .disabled(model.running || model.saving)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hoveredWorkflowID = $0 ? AnyHashable(definition.id) : (hoveredWorkflowID == AnyHashable(definition.id) ? nil : hoveredWorkflowID) }
        .contextMenu {
            Button("复制") {
                Task {
                    await model.select(definition.id)
                    guard model.savedDefinition?.id == definition.id else { return }
                    workflowQuery = ""
                    await model.duplicateSelected()
                }
            }
            .disabled(model.running || model.saving)
            Button("删除…", role: .destructive) { pendingDeletion = definition }
                .disabled(model.running || model.saving)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var editor: some View {
        ZStack {
            if let draft = model.draft {
                VStack(spacing: 0) {
                    editorHeader
                        .padding(.horizontal, DFMetrics.pageInset)
                        .padding(.vertical, DFSpace.m)
                        .disabled(model.running || model.saving)
                    DFGlassDivider()
                    ScrollViewReader { proxy in
                        VStack(spacing: 0) {
                            editorContent(draft)
                            DFGlassDivider()
                            runBar {
                                proxy.scrollTo("workflow-result", anchor: .top)
                            }
                        }
                        .onChange(of: model.error) { _, error in
                            if error != nil { proxy.scrollTo("workflow-error", anchor: .top) }
                        }
                    }
                }
                .id(draft.id)
                .transition(.opacity)
            } else {
                DFEmptyState(icon: .workflow, title: "选择或新建一个工作流",
                             message: "把常用操作串成一条流水线，运行一次即可完成。",
                             actionTitle: "新建工作流", action: { Task { await model.createWorkflow() } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                    .background(Color.clear)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: model.selection)
    }

    private func editorContent(_ draft: WorkflowDefinition) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                if let error = model.error {
                    DFNotice(tone: .warning, title: "工作流没有完成", message: error,
                             actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
                        .id("workflow-error")
                }
                pipeline(draft)
                    .disabled(model.running || model.saving)
                if let saved = model.savedDefinition {
                    WorkflowAutoRunCard(
                        automation: automation,
                        definition: saved,
                        isDirty: model.isDirty,
                        onOpenAdvanced: { showingAutomation = true }
                    )
                }
                runResults
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DFMetrics.pageInset)
        }
        .scrollIndicators(.never)
    }

    private var editorHeader: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                TextField("工作流名称", text: Binding(
                    get: { model.draft?.name ?? "" },
                    set: { value in model.mutateDraft { $0.name = value } }
                ))
                .textFieldStyle(.plain)
                .font(DFType.pageTitle)
                .frame(maxWidth: 420)
                Spacer(minLength: DFSpace.m)
                if model.saving { ProgressView().controlSize(.small) }
                if model.isDirty {
                    Button("撤销修改") { model.revert() }
                        .buttonStyle(.dfSecondary)
                }
                Button("保存") {
                    Task {
                        await model.save()
                        // 名称或输入类型变化后，同步该工作流的自动规则，避免规则条件滞后。
                        if !model.isDirty, let saved = model.savedDefinition {
                            await automation.syncPrimaryRuleMetadata(for: saved)
                        }
                    }
                }
                .buttonStyle(.dfPrimary)
                .disabled(!model.isDirty || model.saving || model.running)
                Toggle("启用", isOn: Binding(
                    get: { model.draft?.enabled ?? false },
                    set: { value in Task { await model.setEnabled(value) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            if model.notice != nil || !model.conflicts.isEmpty {
                HStack(spacing: DFSpace.s) {
                    if let message = model.notice {
                        Text(message).font(DFType.caption).dfSecondaryText().lineLimit(2)
                    }
                    Spacer()
                    if !model.conflicts.isEmpty {
                        DFStatusPill(text: "\(model.conflicts.count) 个同步冲突", tone: .warning)
                    }
                }
            }
        }
    }

    private func pipeline(_ draft: WorkflowDefinition) -> some View {
        let processing = Array(draft.steps.prefix(draft.processingStepCount))
        return VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                DFSectionLabel("步骤", icon: .workflow)
                Spacer()
                Menu {
                    ForEach(WorkflowPresentation.processingStepKinds, id: \.self) { kind in
                        Button(WorkflowPresentation.stepKind(kind)) {
                            Task { await model.addStep(kind) }
                        }
                        .disabled(!WorkflowPresentation.isStepCompatible(kind, with: draft.processingOutputType))
                    }
                } label: {
                    HStack(spacing: 5) {
                        DFIcon(.plus, size: 12, lineWidth: 2.0)
                        Text("添加步骤")
                            .font(DFType.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, DFSpace.s + 3)
                    .frame(height: 28)
                    .background(DFPalette.glassSecondaryButtonFill(scheme), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                    }
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1)
                    .contentShape(Capsule())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.running || draft.steps.count >= WorkflowLimits.maximumStepCount)
            }
            VStack(alignment: .leading, spacing: 0) {
                inputRow
                ForEach(Array(processing.enumerated()), id: \.offset) { index, step in
                    connector
                    stepRow(step, index: index, processingCount: processing.count)
                }
                connector
                outputRow(draft.resultTarget)
            }
            .animation(reduceMotion ? nil : DFMotion.snappy, value: draft.steps.count)
        }
    }

    private var inputRow: some View {
        HStack(spacing: DFSpace.m) {
            DFIcon(.inbox, size: 16)
                .foregroundStyle(DFPalette.accent)
                .frame(width: 28)
            Text("输入类型").font(DFType.bodyMedium)
            Spacer()
            DFMenuPicker(accessibilityLabel: "输入类型",
                         options: WorkflowContentType.allCases.map { (value: $0, title: WorkflowPresentation.contentType($0)) },
                         selection: Binding(
                            get: { model.draft?.inputType ?? .any },
                            set: { value in model.mutateDraft { $0.inputType = value } }
                         ),
                         width: 150)
        }
        .padding(.horizontal, DFSpace.m)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .dfCard(radius: DFRadius.card)
    }

    /// 竖向连接线，对齐到序号列的中心。
    private var connector: some View {
        Rectangle()
            .fill(DFPalette.glassDivider(scheme))
            .frame(width: DFMetrics.hairline * 2, height: 12)
            .padding(.leading, DFSpace.m + 13)
    }

    private func stepRow(_ step: WorkflowStep, index: Int, processingCount: Int) -> some View {
        let isShortcut = step.kind == .systemShortcut
        let edit = {
            if isShortcut { shortcutStep = index }
            else { editingStep = StepEditor(index: index, step: step) }
        }
        return HStack(spacing: DFSpace.m) {
            Text(String(format: "%02d", index + 1))
                .font(DFType.tiny.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(DFPalette.accent)
                .frame(width: 28)
            DFIcon(stepIcon(step.kind), size: 16)
                .foregroundStyle(DFPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(WorkflowPresentation.stepKind(step.kind)).font(DFType.bodyMedium)
                if isShortcut {
                    Button(summary(step), action: edit)
                        .buttonStyle(.df(.plain, compact: true))
                } else {
                    Text(summary(step))
                        .font(DFType.caption).dfSecondaryText().lineLimit(1)
                }
            }
            Spacer(minLength: DFSpace.s)
            Button {
                Task { await model.moveStep(at: index, by: -1) }
            } label: {
                DFIcon(.chevronRight, size: 12)
                    .rotationEffect(.degrees(-90))
            }
            .buttonStyle(.dfGlassIcon(size: 26))
            .disabled(index == 0 || model.running)
            .accessibilityLabel("上移")
            Button {
                Task { await model.moveStep(at: index, by: 1) }
            } label: {
                DFIcon(.chevronRight, size: 12)
                    .rotationEffect(.degrees(90))
            }
            .buttonStyle(.dfGlassIcon(size: 26))
            .disabled(index >= processingCount - 1 || model.running)
            .accessibilityLabel("下移")
            Menu {
                if !isShortcut {
                    Button("编辑…", action: edit)
                    Divider()
                }
                Button("删除", role: .destructive) { Task { await model.removeStep(at: index) } }
                    .disabled(model.draft?.steps.count == 1)
            } label: {
                DFIcon(.ellipsis, size: 14)
                    .dfSecondaryText()
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, DFSpace.m)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .modifier(DFHoverCard())
        .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        .onTapGesture(perform: edit)
    }

    /// 流水线末端：结果去向（只保留 / 复制 / 粘贴，三选一）；自动运行共用这一设置。
    private func outputRow(_ target: WorkflowResultTarget) -> some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            DFIcon(target == .paste ? .clipboard : (target == .copy ? .copy : .eye), size: 16)
                .foregroundStyle(DFPalette.accent)
                .frame(width: 28, height: 32)
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(spacing: DFSpace.s) {
                    Text("结果去向").font(DFType.bodyMedium)
                    Spacer(minLength: 0)
                    DFSegmented(
                        options: WorkflowPresentation.outputTargets,
                        selection: Binding(
                            get: { target },
                            set: { value in
                                Task { await model.setOutput(value) }
                                if value == .paste {
                                    PermissionCoordinator.shared.ensurePermissions(.workflowPaste)
                                }
                            }
                        )
                    )
                    .frame(width: 320)
                }
                Text(WorkflowPresentation.outputHint(target))
                    .font(DFType.caption).dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard(radius: DFRadius.card)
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
        return step.shortcutName.isEmpty ? "选择快捷指令…" : "选择快捷指令…（\(step.shortcutName) 本机未绑定）"
    }

    private var inputOptions: [(value: WorkflowInputMode, title: String)] {
        WorkflowInputMode.allCases.map { mode in
            (mode, mode == .files && model.draft?.inputType == .image ? "图片文件" : mode.title)
        }
    }

    private func runBar(showResult: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                if model.draft?.inputType == .text {
                    Text("当前剪贴板 · 文字").font(DFType.bodyMedium)
                } else {
                    DFSegmented(options: inputOptions, selection: $model.inputMode)
                        .frame(width: 210)
                        .disabled(model.running)
                }
                if model.inputMode == .files {
                    Button(model.inputFiles.isEmpty ? "选择文件…" : "已选 \(model.inputFiles.count) 项…") { chooseFiles() }
                        .buttonStyle(.df(.secondary, compact: true))
                        .disabled(model.running)
                }
                Spacer(minLength: 0)
                if model.running {
                    ProgressView().controlSize(.small)
                    Button("取消运行") { model.cancelRun() }
                        .buttonStyle(.dfSecondary)
                } else {
                    Button("运行一次") { model.startRun() }
                        .buttonStyle(.dfPrimary)
                        .disabled(!model.canRun)
                }
            }
            HStack(spacing: DFSpace.s) {
                Text(runHint).font(DFType.caption).dfSecondaryText()
                Spacer(minLength: 0)
                if model.lastResultSummary != nil {
                    Button("查看上次结果", action: showResult)
                        .buttonStyle(.df(.plain, compact: true))
                }
            }
            .frame(minHeight: DFMetrics.compactControlHeight)
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .padding(.vertical, DFSpace.m)
    }

    private var runHint: String {
        if model.running { return "正在处理本次输入…" }
        if model.saving { return "正在保存工作流…" }
        if !runtime.workflowReady { return "正在等待工作流服务就绪。" }
        if model.draft?.enabled == false { return "打开右上角的「启用」开关后即可运行。" }
        if model.hasUnboundShortcut { return "请先在步骤中绑定本机快捷指令。" }
        if model.inputMode == .files, model.inputFiles.isEmpty {
            return model.draft?.inputType == .image ? "请选择一张图片。" : "请选择一个或多个文件或文件夹。"
        }
        if model.isDirty { return "运行前会先保存当前修改。" }
        if model.inputMode == .files { return "本次只处理选中的文件或文件夹。" }
        switch model.draft?.inputType {
        case .text: return "先复制一段文字，再点「运行一次」。"
        case .image: return "先复制一张图片，或切换到文件输入。"
        case .files: return "先在访达中复制文件或文件夹。"
        default: return "先复制文字、图片或文件，再点「运行一次」。"
        }
    }

    @ViewBuilder
    private var runResults: some View {
        if let summary = model.lastResultSummary {
            DFSectionLabel("上次运行 · \(summary)", icon: .play)
                .id("workflow-result")
        }
        Group {
            if !model.lastResultText.isEmpty {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    HStack {
                        Text("结果").font(DFType.bodyMedium)
                        Spacer()
                        Button(model.lastResultTextTruncated ? "复制预览" : "复制文字") {
                            do {
                                try runtime.copyRecognizedText(model.lastResultText)
                                model.notice = model.lastResultTextTruncated ? "已复制预览文字" : "已复制文字"
                            } catch {
                                model.error = "未能复制结果，请重试。"
                            }
                        }
                        .buttonStyle(.df(.secondary, compact: true))
                    }
                    Text(model.lastResultText)
                        .font(DFType.body)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.lastResultTextTruncated {
                        Text("预览仅包含前 4,000 个字符。").font(DFType.caption).dfSecondaryText()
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
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        let imageOnly = model.draft?.inputType == .image
        panel.canChooseDirectories = !imageOnly
        panel.allowsMultipleSelection = !imageOnly
        if imageOnly { panel.allowedContentTypes = [.image] }
        guard panel.runModal() == .OK else { return }
        model.inputFiles = panel.urls
    }

    private func shortcutSheet(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            Text("绑定系统快捷指令").font(DFType.title)
            Text("选择要执行的快捷指令。绑定只保存在本机，其他 Mac 需单独绑定。")
                .font(DFType.detail).dfSecondaryText()
            ScrollView {
                if model.loadingShortcuts {
                    ProgressView("正在读取快捷指令…")
                } else if model.shortcutOptions.isEmpty {
                    DFEmptyState(icon: .command, title: "没有可用的快捷指令",
                                 message: model.shortcutError ?? "在「快捷指令」应用中新建指令后，重新读取。",
                                 actionTitle: "重新读取", action: { Task { await model.loadShortcuts() } })
                }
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
        .task { await model.loadShortcuts() }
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
                Text("只填一项。最长边为 1–16,384 px，缩放比例为 1–100%。")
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
        case .systemShortcut: "这一步会执行本机绑定的系统快捷指令。"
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
