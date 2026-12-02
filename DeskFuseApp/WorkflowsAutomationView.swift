import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct WorkflowsAutomationPanel: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: WorkflowsAutomationModel
    @ObservedObject var workflows: WorkflowsModel
    @State private var deletePending = false
    @State private var showsActivity = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            header
            DFDivider()
            if !model.hotKeyFailures.isEmpty {
                hotKeyConflictBanner
                DFDivider()
            }
            if model.controller == nil {
                unavailable
            } else {
                HSplitView {
                    sidebar
                        .frame(minWidth: 236, idealWidth: 268, maxWidth: 310)
                    editor
                        .frame(minWidth: 500)
                }
            }
            if showsActivity {
                DFDivider()
                activityPanel
                    .frame(height: 152)
            }
            if let error = model.error {
                DFDivider()
                DFNotice(tone: .warning, title: "自动规则没有完成操作", message: error,
                         onDismiss: { model.error = nil })
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.vertical, DFSpace.s)
            }
        }
        .dfWorkspace()
        .frame(minWidth: 980, minHeight: 680)
        .task(id: runtime.workflowReady) {
            guard runtime.workflowReady else { return }
            model.bind()
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await model.refresh()
            }
        }
        .confirmationDialog("删除这条自动规则？", isPresented: $deletePending, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await model.deleteSelected() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("规则、对应热键绑定和远端授权中的规则引用会一并移除。")
        }
    }

    // MARK: - 顶栏

    private var header: some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            DFIconTile(symbol: "bolt.badge.automatic", tone: .accent, size: 38)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                HStack(spacing: DFSpace.s) {
                    Text("高级规则").font(DFType.pageTitle)
                    DFStatusPill(text: model.isStarted ? "观察中" : "未启动",
                                 tone: model.isStarted ? .success : .neutral)
                }
                Text("多步骤串联、导入导出与活动日志。只想让单个工作流自动运行？在工作流页的「自动运行」里直接选。")
                    .font(DFType.detail)
                    .dfSecondaryText()
            }
            Spacer(minLength: DFSpace.s)
            if model.saving || model.refreshing {
                ProgressView().controlSize(.small)
            }
            if let runID = model.activeRunID {
                DFStatChip(symbol: "play.circle.fill", text: "运行 \(runID.uuidString.prefix(6))", tone: .accent)
            } else if model.queuedRunCount > 0 {
                DFStatChip(symbol: "clock", text: "队列 \(model.queuedRunCount)", tone: .neutral)
            }
            Toggle("", isOn: Binding(
                get: { model.isStarted },
                set: { value in Task { await model.setAutomationEnabled(value) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("启用自动规则")
            Text(model.isStarted ? "启用" : "停用")
                .font(DFType.caption)
                .dfSecondaryText()
            Toggle("活动日志", isOn: $showsActivity)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(DFType.caption)
            Button("完成") { dismiss() }
                .buttonStyle(.dfSecondary)
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .frame(height: 72)
    }

    private var unavailable: some View {
        DFEmptyState(symbol: "bolt.slash",
                     title: "自动规则暂不可用",
                     message: runtime.workflowError ?? "工作流目录尚未打开。",
                     actionTitle: "重试",
                     action: { runtime.retryWorkflows() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hotKeyConflictBanner: some View {
        VStack(spacing: DFSpace.xs) {
            ForEach(Array(model.hotKeyFailures.enumerated()), id: \.offset) { _, failure in
                HStack(spacing: DFSpace.xs) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(DFType.icon(.small, weight: .semibold))
                    Text("\(ruleName(failure.ruleID)) · \(failure.hotKey.displayName)：\(hotKeyFailureText(failure))")
                        .font(DFType.detail)
                    Spacer()
                }
                .foregroundStyle(DFPalette.danger)
            }
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .padding(.vertical, DFSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DFPalette.danger.opacity(DFOpacity.faint))
    }

    private func ruleName(_ id: String) -> String {
        model.rules.first { $0.id == id }?.name ?? id
    }

    // MARK: - 规则侧栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: DFSpace.xs) {
                Text("规则").font(DFType.bodyMedium)
                Text(model.rules.count.formatted())
                    .font(DFType.caption)
                    .monospacedDigit()
                    .dfSecondaryText()
                Spacer()
                Button { model.newRule(workflowID: workflows.definitions.first?.id ?? "") } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.dfIcon)
                .accessibilityLabel("新建自动规则")
                .disabled(model.isDirty || model.saving || (!model.hasLoadedDocument && !model.isStarted))
                Menu {
                    Button("导入规则…") { Task { await model.importRules() } }
                    Button("导出规则…") { model.exportRules() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(DFType.icon(.regular))
                        .dfSecondaryText()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.saving || (!model.hasLoadedDocument && !model.isStarted))
                .accessibilityLabel("规则文件操作")
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .frame(height: 46)
            DFDivider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.rules, id: \.id) { rule in
                        ruleRow(rule)
                    }
                }
                .padding(DFSpace.s)
            }
            .scrollIndicators(.never)

            if !model.isStarted, !model.hasLoadedDocument {
                DFNotice(tone: .neutral,
                         title: "本机规则尚未加载",
                         message: "打开总开关后才会读取规则、观察剪贴板并注册热键。")
                    .padding(DFSpace.s)
            } else if model.rules.isEmpty {
                HStack(spacing: DFSpace.xs) {
                    Text("用右侧新建第一条规则").font(DFType.caption).dfSecondaryText()
                    Spacer()
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.top, DFSpace.s)
            }

            if !model.grants.isEmpty {
                DFDivider()
                HStack(spacing: DFSpace.s) {
                    Image(systemName: "lock.shield")
                        .font(DFType.icon(.small))
                        .dfSecondaryText()
                    Text("远端授权 \(model.grants.count) 条 · 本期只读")
                        .font(DFType.caption)
                        .dfSecondaryText()
                    Spacer()
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .frame(height: 34)
            }
        }
        .background(DFPalette.canvas(scheme).opacity(0.35))
    }

    private func ruleRow(_ rule: WorkflowAutomationRule) -> some View {
        let selected = model.selection == rule.id
        return Button {
            model.select(rule.id)
        } label: {
            HStack(alignment: .top, spacing: DFSpace.s) {
                Toggle("", isOn: Binding(
                    get: { rule.isEnabled },
                    set: { value in Task { await model.setEnabled(rule, value) } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .padding(.top, 1)
                .disabled(model.saving)
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.name)
                        .font(DFType.bodyMedium)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text("\(WorkflowAutomationPresentation.trigger(rule.trigger)) · \(rule.actions.count) 个动作")
                        .font(DFType.tiny)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.s)
            .padding(.vertical, DFSpace.s)
            .background(selected ? DFPalette.selection.opacity(0.7) : .clear,
                        in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 编辑器

    @ViewBuilder private var editor: some View {
        if let draft = model.draft {
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.l) {
                    ruleHeader(draft)
                    flowStrip(draft)
                    if draft.trigger == .hotKey {
                        hotKeySection(draft)
                    }
                    conditionsSection(draft)
                    actionsSection(draft)
                    statusSection(draft)
                }
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DFMetrics.pageInset)
            }
            .scrollIndicators(.never)
        } else {
            DFEmptyState(symbol: "bolt",
                         title: "选择或新建自动规则",
                         message: canCreateRule
                            ? "规则只运行本机已保存的工作流，不携带脚本或任意命令。"
                            : "先启用自动规则，读取本机规则后再新建。",
                         actionTitle: canCreateRule ? "新建规则" : "启用自动规则",
                         action: {
                             if canCreateRule {
                                 model.newRule(workflowID: workflows.definitions.first?.id ?? "")
                             } else {
                                 Task { await model.setAutomationEnabled(true) }
                             }
                         })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var canCreateRule: Bool {
        model.isStarted || model.hasLoadedDocument
    }

    private func ruleHeader(_ draft: WorkflowAutomationRule) -> some View {
        DFSection {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    TextField("规则名称", text: Binding(
                        get: { model.draft?.name ?? "" },
                        set: { value in model.mutateDraft { $0.name = value } }
                    ))
                    .textFieldStyle(.plain)
                    .font(DFType.title)
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: 32)
                    .dfControlSurface(radius: DFRadius.badge)
                    Toggle("", isOn: Binding(
                        get: { model.draft?.isEnabled ?? false },
                        set: { value in model.mutateDraft { $0.isEnabled = value } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("启用规则")
                    Text(draft.isEnabled ? "启用" : "停用")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
                HStack(spacing: DFSpace.s) {
                    Text("触发").font(DFType.caption).dfSecondaryText()
                    DFSegmented(options: triggerOptions, selection: Binding(
                        get: { model.draft?.trigger ?? .manual },
                        set: { value in model.mutateDraft { $0.trigger = value } }
                    ))
                    .frame(width: 300)
                    Spacer()
                    if model.isDirty { DFBadge(text: "未保存", tone: .warning) }
                }
                if draft.trigger == .remote {
                    DFNotice(tone: .neutral, title: "远端授权触发",
                             message: "本期不可新建远端触发规则；已收到的规则保持停用。")
                }
                HStack(spacing: DFSpace.s) {
                    Button {
                        Task { await model.runNow(draft) }
                    } label: {
                        Label("立即运行", systemImage: "play.fill")
                    }
                    .buttonStyle(.dfSecondary)
                    .disabled(model.isDirty || !draft.isEnabled || !model.isStarted || model.saving
                        || draft.trigger != .manual)
                    Button(role: .destructive) {
                        deletePending = true
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .buttonStyle(.df(.destructive, compact: true))
                    .disabled(model.saving || model.savedRule == nil)
                    Spacer()
                    Button("还原") { model.revert() }
                        .buttonStyle(.dfSecondary)
                        .disabled(!model.isDirty || model.saving)
                    Button("保存") { Task { await model.saveDraft() } }
                        .buttonStyle(.dfPrimary)
                        .disabled(!model.isDirty || model.saving)
                }
            }
        }
    }

    private var triggerOptions: [(value: WorkflowAutomationTrigger, title: String)] {
        var options: [(value: WorkflowAutomationTrigger, title: String)] = [
            (.manual, "手动"),
            (.clipboardChange, "剪贴板变化"),
            (.hotKey, "全局快捷键"),
        ]
        if model.draft?.trigger == .remote {
            options.append((.remote, "远端授权"))
        }
        return options
    }

    private func flowStrip(_ draft: WorkflowAutomationRule) -> some View {
        HStack(spacing: DFSpace.s) {
            flowNode(symbol: triggerSymbol(draft.trigger),
                     title: WorkflowAutomationPresentation.trigger(draft.trigger),
                     detail: triggerDetail(draft.trigger))
            Image(systemName: "arrow.right")
                .font(DFType.icon(.small, weight: .semibold))
                .dfSecondaryText()
            flowNode(symbol: "line.3.horizontal.decrease",
                     title: "条件",
                     detail: conditionSummary(draft))
            Image(systemName: "arrow.right")
                .font(DFType.icon(.small, weight: .semibold))
                .dfSecondaryText()
            flowNode(symbol: "square.stack.3d.up",
                     title: "动作",
                     detail: "\(draft.actions.count) 个工作流")
        }
        .padding(DFSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private func flowNode(symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: DFSpace.s) {
            Image(systemName: symbol)
                .font(DFType.icon(.regular, weight: .semibold))
                .foregroundStyle(DFPalette.accent)
                .frame(width: 28, height: 28)
                .background(DFPalette.accentFaint, in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(DFType.caption.weight(.medium))
                Text(detail).font(DFType.tiny).dfSecondaryText().lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DFSpace.s)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(DFPalette.surface(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
    }

    private func hotKeySection(_ draft: WorkflowAutomationRule) -> some View {
        DFSection("全局快捷键", symbol: "command") {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    DFMenuPicker(accessibilityLabel: "按键",
                                 options: WorkflowAutomationKeyChoice.all.map { (value: $0.code, title: $0.name) },
                                 selection: $model.hotKeyKeyCode,
                                 width: 110)
                    HStack(spacing: DFSpace.xs) {
                        modifierKey("⌘", .command)
                        modifierKey("⇧", .shift)
                        modifierKey("⌥", .option)
                        modifierKey("⌃", .control)
                    }
                    Spacer()
                    if let hotKey = try? WorkflowHotKey(keyCode: model.hotKeyKeyCode, modifiers: model.hotKeyModifiers) {
                        Text(hotKey.displayName)
                            .font(DFType.monoStrong)
                            .padding(.horizontal, DFSpace.s)
                            .frame(height: 26)
                            .dfControlSurface(radius: DFRadius.badge)
                    } else {
                        DFBadge(text: "需要 ⌘/⌥/⌃ 之一", tone: .warning)
                    }
                }
                Text(hotKeySupportText(draft))
                    .font(DFType.caption)
                    .dfSecondaryText()
                ForEach(Array(model.hotKeyFailures.enumerated()), id: \.offset) { _, failure in
                    HStack(spacing: DFSpace.xs) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .font(DFType.icon(.small))
                        Text("\(failure.hotKey.displayName)：\(hotKeyFailureText(failure))")
                            .font(DFType.detail)
                    }
                    .foregroundStyle(DFPalette.danger)
                }
            }
        }
    }

    private func modifierKey(_ title: String, _ modifier: WorkflowHotKeyModifiers) -> some View {
        let active = model.hotKeyModifiers.contains(modifier)
        return Button {
            if active { model.hotKeyModifiers.remove(modifier) } else { model.hotKeyModifiers.insert(modifier) }
        } label: {
            Text(title)
                .font(DFType.keycap)
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 30, height: 26)
                .background(active ? DFPalette.accent : DFPalette.control(scheme),
                            in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func hotKeySupportText(_ draft: WorkflowAutomationRule) -> String {
        if let binding = model.hotKeyBinding {
            return binding.isEnabled
                ? "本机已绑定；保存后重新注册。"
                : "本机绑定已停用；启用规则后注册。"
        }
        return "尚未绑定；保存规则会写入绑定，启用后注册 Carbon 热键。注册冲突只影响对应绑定。"
    }

    private func conditionsSection(_ draft: WorkflowAutomationRule) -> some View {
        DFSection("条件与限制", symbol: "line.3.horizontal.decrease.circle") {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    Text("内容").font(DFType.caption).dfSecondaryText()
                    ForEach([WorkflowContentType.text, .image, .files], id: \.self) { type in
                        conditionChip(type, draft: draft)
                    }
                    Spacer()
                    Text("都不选表示任意内容")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
                DFDivider()
                fieldRow("仅在这些应用", text: bundleListBinding(include: true))
                fieldRow("排除这些应用", text: bundleListBinding(include: false))
                Text("按 bundle identifier 精确匹配，例如 com.apple.Safari；逗号或换行分隔。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                DFDivider()
                HStack(spacing: DFSpace.l) {
                    Toggle("限制输入体积", isOn: Binding(
                        get: { model.draft?.conditions.maximumInputBytes != nil },
                        set: { value in
                            model.mutateDraft { rule in
                                rule.conditions.maximumInputBytes = value ? 64 * 1_048_576 : nil
                            }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(DFType.detail)
                    if let bytes = draft.conditions.maximumInputBytes {
                        Stepper("\(bytes / 1_048_576) MiB", value: Binding(
                            get: { bytes / 1_048_576 },
                            set: { value in
                                model.mutateDraft { rule in
                                    rule.conditions.maximumInputBytes = max(1, min(64, value)) * 1_048_576
                                }
                            }
                        ), in: 1...64)
                        .font(DFType.detail)
                        .frame(width: 132)
                    }
                    Stepper("冷却 \(draft.cooldownMilliseconds / 1_000) 秒", value: Binding(
                        get: { Int(draft.cooldownMilliseconds / 1_000) },
                        set: { value in
                            model.mutateDraft { rule in
                                rule.cooldownMilliseconds = UInt32(max(0, min(600, value)) * 1_000)
                            }
                        }
                    ), in: 0...600)
                    .font(DFType.detail)
                    .frame(width: 150)
                    Stepper("排序 \(draft.order)", value: Binding(
                        get: { Int(draft.order) },
                        set: { value in
                            model.mutateDraft { $0.order = UInt32(max(0, min(10_000, value))) }
                        }
                    ), in: 0...10_000)
                    .font(DFType.detail)
                    .frame(width: 120)
                    Spacer()
                }
            }
        }
        .disabled(draft.trigger == .remote)
    }

    private func conditionChip(_ type: WorkflowContentType, draft: WorkflowAutomationRule) -> some View {
        let active = draft.conditions.contentTypes.contains(type)
        return Button {
            model.mutateDraft { rule in
                var types = rule.conditions.contentTypes
                if active {
                    types.removeAll { $0 == type }
                } else {
                    types.removeAll { $0 == .any }
                    if !types.contains(type) { types.append(type) }
                }
                rule.conditions.contentTypes = types
            }
        } label: {
            HStack(spacing: DFSpace.xs) {
                if active {
                    Image(systemName: "checkmark")
                        .font(DFType.icon(.micro, weight: .bold))
                }
                Text(WorkflowPresentation.contentType(type)).font(DFType.caption.weight(.medium))
            }
            .foregroundStyle(active ? DFPalette.accent : Color.secondary)
            .padding(.horizontal, DFSpace.s)
            .frame(height: 26)
            .background(active ? DFPalette.accentFaint : DFPalette.control(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    .strokeBorder(active ? DFPalette.accent.opacity(0.4) : DFPalette.line(scheme),
                                  lineWidth: DFMetrics.hairline)
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func actionsSection(_ draft: WorkflowAutomationRule) -> some View {
        DFSection("动作（按顺序执行）", symbol: "square.stack.3d.up") {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                ForEach(Array(draft.actions.indices), id: \.self) { index in
                    HStack(spacing: DFSpace.s) {
                        Text("\(index + 1)")
                            .font(DFType.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(DFPalette.accent)
                            .frame(width: 24, height: 24)
                            .background(DFPalette.accentFaint, in: Circle())
                        DFMenuPicker(accessibilityLabel: "工作流",
                                     options: workflowOptions,
                                     selection: workflowBinding(index: index),
                                     width: 240)
                        DFMenuPicker(accessibilityLabel: "发布方式",
                                     options: [(WorkflowOutputMode.configured, "按定义发布"),
                                               (.returnResult, "只保留结果")],
                                     selection: outputBinding(index: index),
                                     width: 132)
                        Spacer()
                        iconButton("chevron.up", help: "上移") { model.moveAction(at: index, by: -1) }
                            .disabled(index == 0)
                        iconButton("chevron.down", help: "下移") { model.moveAction(at: index, by: 1) }
                            .disabled(index >= draft.actions.count - 1)
                        iconButton("trash", help: "删除动作", tone: .danger) { model.removeAction(at: index) }
                            .disabled(draft.actions.count <= 1)
                    }
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: 42)
                    .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                }
                HStack(spacing: DFSpace.s) {
                    Button {
                        model.addAction(workflowID: workflows.definitions.first?.id ?? "")
                    } label: {
                        Label("添加动作", systemImage: "plus")
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(draft.actions.count >= WorkflowAutomationLimits.maximumActions)
                    Spacer()
                    Text("停用或缺失的工作流会在执行时报错并停止后续动作。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            }
        }
        .disabled(draft.trigger == .remote)
    }

    private func iconButton(_ symbol: String, help: String, tone: DFTone = .neutral,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(DFType.icon(.small, weight: .medium))
                .foregroundStyle(tone == .neutral ? Color.secondary : tone.color)
        }
        .buttonStyle(.dfIcon(size: 24))
        .accessibilityLabel(help)
    }

    private func statusSection(_ draft: WorkflowAutomationRule) -> some View {
        DFSection("运行状态", symbol: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                if model.diagnostics.isEmpty {
                    HStack(spacing: DFSpace.xs) {
                        Image(systemName: "checkmark.circle")
                            .font(DFType.icon(.small))
                            .foregroundStyle(DFPalette.success)
                        Text("没有配置提示。").font(DFType.detail).dfSecondaryText()
                    }
                } else {
                    ForEach(Array(model.diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                        HStack(alignment: .top, spacing: DFSpace.xs) {
                            Image(systemName: "info.circle")
                                .font(DFType.icon(.small))
                                .foregroundStyle(DFPalette.accent)
                            Text(diagnostic.message).font(DFType.detail)
                            Spacer()
                        }
                    }
                }
                Text(model.isStarted
                     ? "控制器已启动。自动规则与手动任务共用单执行槽；手动任务运行时，自动任务会明确失败并记录 busy。"
                     : "控制器未启动：不轮询剪贴板、不注册热键。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                if !model.grants.isEmpty {
                    Text("本机存有 \(model.grants.count) 条远端授权；本期没有创建或撤销入口，也不会自动接受远端触发。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            }
        }
    }

    // MARK: - 活动

    private var activityPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: DFSpace.s) {
                Text("活动").font(DFType.bodyMedium)
                if let notice = model.notice {
                    Text(notice).font(DFType.caption).dfSecondaryText().lineLimit(1)
                }
                Spacer()
                Button("清空") { model.clearActivities() }
                    .buttonStyle(.df(.plain, compact: true))
                    .disabled(model.activities.isEmpty)
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .frame(height: 36)
            DFDivider()
            if model.activities.isEmpty {
                HStack {
                    Text("还没有活动。启用控制器或运行规则后，这里显示执行、跳过、错误和热键冲突。")
                        .font(DFType.detail)
                        .dfSecondaryText()
                    Spacer()
                }
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.s)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.activities.reversed()) { entry in
                            HStack(alignment: .top, spacing: DFSpace.s) {
                                Text(entry.date.formatted(.dateTime.hour().minute().second()))
                                    .font(DFType.caption.monospacedDigit())
                                    .dfSecondaryText()
                                Text(entry.text)
                                    .font(DFType.detail)
                                    .textSelection(.enabled)
                                    .foregroundStyle(entry.isError ? DFPalette.danger : Color.primary)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.vertical, DFSpace.s)
                }
                .scrollIndicators(.never)
            }
        }
        .background(DFPalette.canvas(scheme).opacity(0.3))
    }

    // MARK: - 辅助

    private func fieldRow(_ title: String, text: Binding<String>) -> some View {
        HStack(spacing: DFSpace.m) {
            Text(title).font(DFType.body).frame(width: 108, alignment: .leading)
            TextField(title, text: text)
                .textFieldStyle(.plain)
                .font(DFType.detail)
                .padding(.horizontal, DFSpace.s)
                .frame(height: 28)
                .dfControlSurface(radius: DFRadius.badge)
        }
        .frame(minHeight: 34)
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

    private var workflowOptions: [(value: String, title: String)] {
        var options: [(value: String, title: String)] = workflows.definitions.map {
            (value: $0.id, title: $0.enabled ? $0.name : "\($0.name)（已停用）")
        }
        for action in model.draft?.actions ?? [] where !options.contains(where: { $0.value == action.workflowID }) {
            options.append((value: action.workflowID, title: "缺失：\(action.workflowID.prefix(8))"))
        }
        return options
    }

    private func workflowBinding(index: Int) -> Binding<String> {
        Binding(
            get: {
                guard let actions = model.draft?.actions, actions.indices.contains(index) else { return "" }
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
                guard let actions = model.draft?.actions, actions.indices.contains(index) else { return .configured }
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

    private func triggerSymbol(_ trigger: WorkflowAutomationTrigger) -> String {
        switch trigger {
        case .manual: "play.circle"
        case .clipboardChange: "doc.on.clipboard"
        case .hotKey: "command"
        case .remote: "network"
        }
    }

    private func triggerDetail(_ trigger: WorkflowAutomationTrigger) -> String {
        switch trigger {
        case .manual: "从界面运行"
        case .clipboardChange: "系统剪贴板更新时"
        case .hotKey: "按全局快捷键"
        case .remote: "远端授权（只读）"
        }
    }

    private func conditionSummary(_ draft: WorkflowAutomationRule) -> String {
        if draft.conditions.contentTypes.isEmpty || draft.conditions.contentTypes.contains(.any) {
            return "任意内容"
        }
        return draft.conditions.contentTypes
            .map { WorkflowPresentation.contentType($0) }
            .joined(separator: "、")
    }

    private func hotKeyFailureText(_ failure: NativeWorkflowHotKeyRegistrationFailure) -> String {
        switch failure.error {
        case .conflict: "已被其他应用占用"
        case .duplicate: "与本机其他绑定重复"
        case .invalidKey: "按键无效"
        case .notStarted: "热键中心尚未启动"
        case .failed(let status): "注册失败（OSStatus \(status)）"
        }
    }
}
