import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct WorkflowsAutomationPanel: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: WorkflowsAutomationModel
    @ObservedObject var workflows: WorkflowsModel
    @State private var deletePending = false
    @State private var showsActivity = true

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !model.hotKeyFailures.isEmpty {
                hotKeyConflictBanner
                Divider()
            }
            if model.controller == nil {
                unavailable
            } else {
                HSplitView {
                    sidebar.frame(minWidth: 240, idealWidth: 270, maxWidth: 340)
                    editor.frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if showsActivity {
                Divider()
                activityPanel.frame(height: 150)
            }
            if let error = model.error {
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭", systemImage: "xmark") { model.error = nil }
                        .labelStyle(.iconOnly)
                }
                .padding(12)
                .background(.quaternary.opacity(0.3))
            }
        }
        .task(id: runtime.workflowReady) {
            guard runtime.workflowReady else { return }
            model.bind()
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refresh()
            }
        }
        .confirmationDialog(
            "删除这条自动规则？",
            isPresented: $deletePending,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                Task { await model.deleteSelected() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("规则、对应热键绑定和远端授权中的规则引用会一并移除。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.badge.automatic")
                .font(.title2).foregroundStyle(.secondary)
            Text("自动规则").font(.title3.weight(.semibold))
            Toggle(
                "启用自动规则",
                isOn: Binding(
                    get: { model.isStarted },
                    set: { value in
                        Task { await model.setAutomationEnabled(value) }
                    }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            if model.saving || model.refreshing {
                ProgressView().controlSize(.small)
            }
            Spacer()
            if let runID = model.activeRunID {
                Label(
                    "运行 \(runID.uuidString.prefix(8))",
                    systemImage: "play.circle"
                )
                .font(.callout).foregroundStyle(.secondary)
            } else if model.queuedRunCount > 0 {
                Text("队列 \(model.queuedRunCount)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(model.isStarted ? "观察中" : "未启动")
                .font(.callout)
                .foregroundStyle(
                    model.isStarted ? Color.green : Color.secondary
                )
            Toggle("活动日志", isOn: $showsActivity)
                .toggleStyle(.checkbox)
                .controlSize(.small)
        }
        .padding(16)
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label("自动规则暂不可用", systemImage: "bolt.slash")
        } description: {
            Text(runtime.workflowError ?? "工作流目录尚未打开。")
        } actions: {
            Button("重试") { runtime.retryWorkflows() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hotKeyConflictBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(
                Array(model.hotKeyFailures.enumerated()),
                id: \.offset
            ) { _, failure in
                Label(
                    "\(ruleName(failure.ruleID)) · \(failure.hotKey.displayName)：\(hotKeyFailureText(failure))",
                    systemImage: "exclamationmark.octagon.fill"
                )
                .font(.callout)
                .foregroundStyle(Color.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.08))
    }

    private func ruleName(_ id: String) -> String {
        model.rules.first { $0.id == id }?.name ?? id
    }

    private var sidebar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button("新建", systemImage: "plus") {
                    model.newRule(
                        workflowID: workflows.definitions.first?.id ?? ""
                    )
                }
                .disabled(
                    model.isDirty
                        || model.saving
                        || (!model.hasLoadedDocument && !model.isStarted)
                )
                Button("导入…", systemImage: "square.and.arrow.down") {
                    Task { await model.importRules() }
                }
                .disabled(
                    model.saving
                        || (!model.hasLoadedDocument && !model.isStarted)
                )
                Button("导出…", systemImage: "square.and.arrow.up") {
                    model.exportRules()
                }
                .disabled(
                    model.saving
                        || (!model.hasLoadedDocument && !model.isStarted)
                )
            }
            .controlSize(.small)
            .padding(.horizontal, 10)

            List(
                selection: Binding(
                    get: { model.selection },
                    set: { value in
                        guard let value else { return }
                        model.select(value)
                    }
                )
            ) {
                ForEach(model.rules, id: \.id) { rule in
                    HStack(spacing: 8) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { rule.isEnabled },
                                set: { value in
                                    Task { await model.setEnabled(rule, value) }
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .disabled(model.saving)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.name).lineLimit(2)
                            Text(
                                "\(WorkflowAutomationPresentation.trigger(rule.trigger)) · \(rule.actions.count) 个动作"
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(rule.id)
                }
            }
            .listStyle(.sidebar)

            if !model.isStarted, !model.hasLoadedDocument {
                VStack(alignment: .leading, spacing: 6) {
                    Label("本机规则尚未加载", systemImage: "lock")
                        .font(.callout.weight(.semibold))
                    Text("本机规则未能加载。请查看错误并重试；打开总开关后才会观察剪贴板和注册热键。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 10)
            } else if model.rules.isEmpty {
                ContentUnavailableView {
                    Label("还没有自动规则", systemImage: "bolt")
                } description: {
                    Text("规则默认停用；导入的规则也保持停用。")
                }
                .frame(maxHeight: 180)
            }

            if !model.grants.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("远端授权 \(model.grants.count) 条")
                        .font(.caption.weight(.semibold))
                    Text("本期只显示已存授权，不提供授权编辑，也不会因此执行远端规则。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 10)
            }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder private var editor: some View {
        if let draft = model.draft {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    basics(draft)
                    if draft.trigger == .hotKey {
                        hotKeySection(draft)
                    }
                    conditions(draft)
                    actions(draft)
                    configurationStatus(draft)
                }
                .padding(20)
            }
        } else {
            ContentUnavailableView(
                "选择或新建自动规则",
                systemImage: "bolt",
                description: Text("规则只运行本机已保存的工作流，不携带脚本或任意命令。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func basics(_ draft: WorkflowAutomationRule) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TextField(
                    "规则名称",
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
                        get: { model.draft?.isEnabled ?? false },
                        set: { value in
                            model.mutateDraft { $0.isEnabled = value }
                        }
                    )
                )
                .toggleStyle(.switch)
            }
            HStack {
                if draft.trigger == .remote {
                    Label("远端授权触发（本期不可新建）", systemImage: "network")
                        .foregroundStyle(.secondary)
                } else {
                    Picker(
                        "触发",
                        selection: Binding(
                            get: { model.draft?.trigger ?? .manual },
                            set: { value in
                                model.mutateDraft { $0.trigger = value }
                            }
                        )
                    ) {
                        Text("手动").tag(WorkflowAutomationTrigger.manual)
                        Text("剪贴板变化").tag(WorkflowAutomationTrigger.clipboardChange)
                        Text("全局快捷键").tag(WorkflowAutomationTrigger.hotKey)
                    }
                    .frame(maxWidth: 240)
                }
                Spacer()
                if model.isDirty {
                    Label("未保存", systemImage: "pencil.circle.fill")
                        .font(.callout).foregroundStyle(.orange)
                }
                Button("还原") { model.revert() }
                    .disabled(!model.isDirty || model.saving)
                Button("保存") { Task { await model.saveDraft() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isDirty || model.saving)
            }
            HStack(spacing: 12) {
                if draft.trigger == .manual {
                    Button("立即运行", systemImage: "play.fill") {
                        Task { await model.runNow(draft) }
                    }
                    .disabled(
                        model.isDirty
                            || !draft.isEnabled
                            || !model.isStarted
                            || model.saving
                    )
                    .help("使用当前剪贴板作为输入；需要已启用且已保存")
                } else {
                    Text(
                        draft.trigger == .hotKey
                            ? "保存并启用后，按绑定的全局快捷键触发。"
                            : "保存并启用后，剪贴板变化时自动触发。"
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }
                Button("删除", systemImage: "trash") { deletePending = true }
                    .disabled(model.saving || model.savedRule == nil)
                Spacer()
                Text("侧栏开关立即生效；这里修改在保存后生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
    }

    private func hotKeySection(_ draft: WorkflowAutomationRule) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("全局快捷键").font(.headline)
            HStack(spacing: 16) {
                Picker(
                    "按键",
                    selection: Binding(
                        get: { model.hotKeyKeyCode },
                        set: { value in model.hotKeyKeyCode = value }
                    )
                ) {
                    ForEach(WorkflowAutomationKeyChoice.all) { choice in
                        Text(choice.name).tag(choice.code)
                    }
                }
                .frame(maxWidth: 180)
                HStack(spacing: 10) {
                    modifierToggle("⌘", .command)
                    modifierToggle("⇧", .shift)
                    modifierToggle("⌥", .option)
                    modifierToggle("⌃", .control)
                }
                Spacer()
                if let hotKey = try? WorkflowHotKey(
                    keyCode: model.hotKeyKeyCode,
                    modifiers: model.hotKeyModifiers
                ) {
                    Text(hotKey.displayName)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text("需要 Command/Option/Control 之一")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            if let binding = model.hotKeyBinding {
                Text(
                    binding.isEnabled
                        ? "本机已绑定；保存后重新注册。"
                        : "本机绑定已停用；启用规则后注册。"
                )
                .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("尚未绑定；保存规则会写入绑定，启用后注册 Carbon 热键。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !model.hotKeyFailures.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(
                        Array(model.hotKeyFailures.enumerated()),
                        id: \.offset
                    ) { _, failure in
                        Label(
                            "\(failure.hotKey.displayName)：\(hotKeyFailureText(failure))",
                            systemImage: "exclamationmark.octagon.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.red)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            Text("注册冲突只影响对应绑定；不会安装全局事件监听或吞掉普通按键。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
    }

    private func modifierToggle(
        _ title: String,
        _ modifier: WorkflowHotKeyModifiers
    ) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { model.hotKeyModifiers.contains(modifier) },
                set: { value in
                    if value {
                        model.hotKeyModifiers.insert(modifier)
                    } else {
                        model.hotKeyModifiers.remove(modifier)
                    }
                }
            )
        )
        .toggleStyle(.button)
        .controlSize(.small)
    }

    private func conditions(_ draft: WorkflowAutomationRule) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("条件").font(.headline)
            HStack(spacing: 16) {
                ForEach(
                    [WorkflowContentType.text, .image, .files],
                    id: \.self
                ) { type in
                    Toggle(
                        WorkflowPresentation.contentType(type),
                        isOn: Binding(
                            get: {
                                model.draft?.conditions.contentTypes.contains(type)
                                    ?? false
                            },
                            set: { value in
                                model.mutateDraft { rule in
                                    var types = rule.conditions.contentTypes
                                    if value {
                                        types.removeAll { $0 == .any }
                                        if !types.contains(type) { types.append(type) }
                                    } else {
                                        types.removeAll { $0 == type }
                                    }
                                    rule.conditions.contentTypes = types
                                }
                            }
                        )
                    )
                    .toggleStyle(.checkbox)
                }
            }
            Text("都不选表示任意内容。当前输入只来自系统剪贴板。")
                .font(.caption).foregroundStyle(.secondary)
            labeledField(
                "仅在这些应用",
                text: bundleListBinding(include: true)
            )
            labeledField(
                "排除这些应用",
                text: bundleListBinding(include: false)
            )
            Text("按 bundle identifier 精确匹配，例如 com.apple.Safari；逗号或换行分隔。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Toggle(
                    "限制输入体积",
                    isOn: Binding(
                        get: { model.draft?.conditions.maximumInputBytes != nil },
                        set: { value in
                            model.mutateDraft { rule in
                                rule.conditions.maximumInputBytes = value
                                    ? 64 * 1_048_576
                                    : nil
                            }
                        }
                    )
                )
                .toggleStyle(.checkbox)
                if let bytes = draft.conditions.maximumInputBytes {
                    Stepper(
                        value: Binding(
                            get: { bytes / 1_048_576 },
                            set: { value in
                                model.mutateDraft { rule in
                                    rule.conditions.maximumInputBytes = max(
                                        1,
                                        min(64, value)
                                    ) * 1_048_576
                                }
                            }
                        ),
                        in: 1...64
                    ) {
                        Text("\(bytes / 1_048_576) MiB").monospacedDigit()
                    }
                }
                Spacer()
                Stepper(
                    "冷却 \(draft.cooldownMilliseconds / 1_000) 秒",
                    value: Binding(
                        get: { Int(draft.cooldownMilliseconds / 1_000) },
                        set: { value in
                            model.mutateDraft { rule in
                                rule.cooldownMilliseconds = UInt32(
                                    max(0, min(600, value)) * 1_000
                                )
                            }
                        }
                    ),
                    in: 0...600
                )
            }
            Stepper(
                "排序 \(draft.order)",
                value: Binding(
                    get: { Int(draft.order) },
                    set: { value in
                        model.mutateDraft {
                            $0.order = UInt32(max(0, min(10_000, value)))
                        }
                    }
                ),
                in: 0...10_000
            )
            .frame(maxWidth: 240)
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        .disabled(draft.trigger == .remote)
    }

    private func actions(_ draft: WorkflowAutomationRule) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("动作（按顺序执行）").font(.headline)
                Spacer()
                Button("添加动作", systemImage: "plus") {
                    model.addAction(
                        workflowID: workflows.definitions.first?.id ?? ""
                    )
                }
                .disabled(
                    draft.actions.count >= WorkflowAutomationLimits.maximumActions
                )
            }
            ForEach(Array(draft.actions.indices), id: \.self) { index in
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                    Picker(
                        "工作流",
                        selection: workflowBinding(index: index)
                    ) {
                        ForEach(
                            workflows.definitions,
                            id: \.id
                        ) { definition in
                            Text(
                                definition.enabled
                                    ? definition.name
                                    : "\(definition.name)（已停用）"
                            )
                            .tag(definition.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Picker(
                        "发布",
                        selection: outputBinding(index: index)
                    ) {
                        Text("按定义发布").tag(WorkflowOutputMode.configured)
                        Text("只保留结果").tag(WorkflowOutputMode.returnResult)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 150)
                    Spacer()
                    Button {
                        model.moveAction(at: index, by: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(index == 0)
                    .help("上移")
                    Button {
                        model.moveAction(at: index, by: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(index >= draft.actions.count - 1)
                    .help("下移")
                    Button {
                        model.removeAction(at: index)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(draft.actions.count <= 1)
                    .help("删除动作")
                }
            }
            Text("动作只引用本机已保存的工作流；停用或缺失的工作流会在执行时报错并停止后续动作。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        .disabled(draft.trigger == .remote)
    }

    private func configurationStatus(_ draft: WorkflowAutomationRule) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("配置状态").font(.headline)
            if model.diagnostics.isEmpty {
                Text("没有配置提示。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(
                    Array(model.diagnostics.enumerated()),
                    id: \.offset
                ) { _, diagnostic in
                    Label(diagnostic.message, systemImage: "info.circle")
                        .font(.callout)
                }
            }
            if !model.grants.isEmpty {
                Text("本机存有 \(model.grants.count) 条远端授权；本期没有创建或撤销入口，也不会自动接受远端触发。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(
                model.isStarted
                    ? "控制器已启动。自动规则与手动任务共用单执行槽；手动任务运行时，自动任务会明确失败并记录 busy。"
                    : "控制器未启动：不轮询剪贴板、不注册热键。"
            )
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
    }

    private var activityPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("活动").font(.headline)
                if let notice = model.notice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("清空") { model.clearActivities() }
                    .controlSize(.small)
                    .buttonStyle(.plain)
                    .disabled(model.activities.isEmpty)
            }
            if model.activities.isEmpty {
                Text("还没有活动。启用控制器或运行规则后，这里显示执行、跳过、错误和热键冲突。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.activities.reversed()) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(
                                    entry.date.formatted(
                                        .dateTime.hour().minute().second()
                                    )
                                )
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                Text(entry.text)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .foregroundStyle(
                                        entry.isError ? Color.red : Color.primary
                                    )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
    }

    private func labeledField(_ title: String, text: Binding<String>) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).frame(width: 110, alignment: .leading)
            TextField(title, text: text, axis: .vertical)
                .lineLimit(1...2)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func bundleListBinding(include: Bool) -> Binding<String> {
        Binding(
            get: {
                let values = include
                    ? model.draft?.conditions.frontmostBundleIDs ?? []
                    : model.draft?.conditions.excludedFrontmostBundleIDs ?? []
                return values.joined(separator: ", ")
            },
            set: { value in
                let values = value
                    .split(whereSeparator: { $0 == "," || $0 == "\n" })
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                model.mutateDraft { rule in
                    if include {
                        rule.conditions.frontmostBundleIDs = values
                    } else {
                        rule.conditions.excludedFrontmostBundleIDs = values
                    }
                }
            }
        )
    }

    private func workflowBinding(index: Int) -> Binding<String> {
        Binding(
            get: {
                guard let actions = model.draft?.actions,
                      actions.indices.contains(index) else { return "" }
                return actions[index].workflowID
            },
            set: { value in
                model.mutateDraft { rule in
                    guard rule.actions.indices.contains(index) else { return }
                    rule.actions[index].workflowID = value
                }
            }
        )
    }

    private func outputBinding(index: Int) -> Binding<WorkflowOutputMode> {
        Binding(
            get: {
                guard let actions = model.draft?.actions,
                      actions.indices.contains(index) else { return .configured }
                return actions[index].outputMode
            },
            set: { value in
                model.mutateDraft { rule in
                    guard rule.actions.indices.contains(index) else { return }
                    rule.actions[index].outputMode = value
                }
            }
        )
    }

    private func hotKeyFailureText(
        _ failure: NativeWorkflowHotKeyRegistrationFailure
    ) -> String {
        switch failure.error {
        case .conflict:
            return "已被其他应用占用"
        case .duplicate:
            return "与本机其他绑定重复"
        case .invalidKey:
            return "按键无效"
        case .notStarted:
            return "热键中心尚未启动"
        case .failed(let status):
            return "注册失败（OSStatus \(status)）"
        }
    }
}
