import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

/// 工作流编辑页内的“什么时候自动运行”卡片。
///
/// 把原本需要「新建规则 → 选触发 → 选条件 → 选动作 → 保存 → 启用 → 绑定热键」的七步流程，
/// 收敛为一个三选一开关（仅手动 / 复制时自动 / 快捷键），选完立即生效，无需保存。
/// 多步骤、多工作流或导入导出等进阶场景仍然走「高级规则」面板。
struct WorkflowAutoRunCard: View {
    @ObservedObject var automation: WorkflowsAutomationModel
    let definition: WorkflowDefinition
    /// 工作流本身有未保存修改时，自动规则会读到旧定义，先要求保存。
    let isDirty: Bool
    let onOpenAdvanced: () -> Void

    @Environment(\.colorScheme) private var scheme

    private static let cooldownChoices = [0, 1, 3, 5, 10, 30, 60]

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                DFSectionLabel("自动运行", icon: .sparkle)
                Spacer()
                if automation.saving { ProgressView().controlSize(.small) }
                if let notice = automation.notice, !automation.saving, automation.error == nil {
                    Text(notice).font(DFType.caption).foregroundStyle(DFPalette.success)
                }
            }

            DFSegmented(
                options: WorkflowQuickTriggerMode.allCases.map { (value: $0, title: $0.title) },
                selection: Binding(
                    get: { mode },
                    set: { value in
                        guard value != mode else { return }
                        Task { await automation.applyQuickTrigger(for: definition, mode: value) }
                    }
                )
            )
            .frame(width: 300)
            .disabled(!canEdit)

            Text(modeDescription)
                .font(DFType.caption)
                .dfSecondaryText()

            if mode == .hotKey { hotKeyRow }
            if mode != .manual { appScopeRow }
            if mode == .clipboard { cooldownRow }
            outputNote

            if let failure = automation.quickHotKeyFailure(for: definition.id), mode == .hotKey {
                DFNotice(tone: .warning,
                         title: "快捷键没有注册成功",
                         message: "\(failure.hotKey.displayName)：\(failureText(failure))。换一组组合键即可。")
            } else if automation.error != nil {
                DFNotice(tone: .warning, title: "自动规则遇到问题",
                         actionTitle: "查看详情", action: onOpenAdvanced, onDismiss: { automation.error = nil })
            } else if mode != .manual, !automation.isStarted, !automation.refreshing {
                DFNotice(tone: .warning, title: "自动规则已暂停",
                         message: "在「高级规则」中启用后，自动触发才会生效。",
                         actionTitle: "高级规则", action: onOpenAdvanced)
            }
            if isDirty {
                Text("工作流有未保存的修改，保存后再调整自动运行。")
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
            } else if !definition.enabled {
                Text("这个工作流已停用。打开右上角的「启用」开关后即可设置自动运行。")
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
            }

            footer
        }
        .padding(DFMetrics.cardPadding)
        .dfCard()
    }

    // MARK: - 子视图

    private var hotKeyRow: some View {
        DFShortcutRecorder(
            binding: automation.quickHotKey(for: definition.id),
            placeholder: "例如 ⌃⌥V，在任何应用里按下即运行",
            isDisabled: !canEdit,
            onRecord: { hotKey in
                Task { await automation.applyQuickTrigger(for: definition, mode: .hotKey, hotKey: hotKey) }
            }
        )
    }

    private var appScopeRow: some View {
        let apps = rule?.conditions.frontmostBundleIDs ?? []
        return VStack(alignment: .leading, spacing: DFSpace.xs) {
            HStack(spacing: DFSpace.s) {
                Text("生效范围").font(DFType.caption).dfSecondaryText()
                if apps.isEmpty {
                    Text("所有应用").font(DFType.detail)
                } else {
                    ForEach(apps, id: \.self) { id in appChip(id, in: apps) }
                }
                Button {
                    addApp(to: apps)
                } label: {
                    Label(apps.isEmpty ? "只在某个应用里…" : "添加应用…", systemImage: "plus")
                }
                .buttonStyle(.df(.plain, compact: true))
                .disabled(!canEdit)
                Spacer(minLength: 0)
            }
        }
    }

    private func appChip(_ bundleID: String, in apps: [String]) -> some View {
        HStack(spacing: DFSpace.xs) {
            Text(Self.appName(bundleID)).font(DFType.caption.weight(.medium))
            Button {
                let remaining = apps.filter { $0 != bundleID }
                Task { await apply(frontmost: remaining) }
            } label: {
                Image(systemName: "xmark")
                    .font(DFType.icon(.micro, weight: .bold))
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除 \(Self.appName(bundleID))")
        }
        .foregroundStyle(DFPalette.accent)
        .padding(.leading, DFSpace.s)
        .padding(.trailing, DFSpace.xs)
        .frame(height: 26)
        .background(DFPalette.accentFaint, in: Capsule())
    }

    private var cooldownRow: some View {
        HStack(spacing: DFSpace.s) {
            Text("两次运行间隔").font(DFType.caption).dfSecondaryText()
            DFMenuPicker(
                accessibilityLabel: "两次运行最短间隔",
                options: cooldownOptions,
                selection: Binding(
                    get: { cooldownSeconds },
                    set: { value in
                        Task { await apply(cooldownSeconds: value) }
                    }
                ),
                width: 110
            )
            .disabled(!canEdit)
            Text("避免结果写回剪贴板后重复触发").font(DFType.caption).dfSecondaryText()
            Spacer(minLength: 0)
        }
    }

    /// 结果去向在上面的步骤流水线末端设置，这里只按触发方式提示它的实际效果。
    @ViewBuilder private var outputNote: some View {
        if let hint = outputHint {
            HStack(alignment: .firstTextBaseline, spacing: DFSpace.xs) {
                Text("运行后：\(outputKind.title)").font(DFType.caption.weight(.medium))
                Text(hint)
            }
            .font(DFType.caption)
            .dfSecondaryText()
        }
    }

    private var outputKind: WorkflowResultTarget {
        definition.resultTarget
    }

    private var outputHint: String? {
        switch (mode, outputKind) {
        case (.manual, _): nil
        case (.clipboard, .paste): "每次复制都会往当前应用粘贴一次；不想被打断，就选「复制到剪贴板」。"
        case (.clipboard, .copy): "处理后的结果会替换剪贴板内容。"
        case (_, .keep): "自动运行后结果不会写入剪贴板，也不会粘贴；一般请选复制或粘贴。"
        case (.hotKey, .paste): "在哪个应用里按快捷键，就把结果粘贴到哪个应用。"
        case (.hotKey, .copy): "结果只写入剪贴板；想按下快捷键就直接替换当前内容，选「粘贴到当前应用」。"
        }
    }

    private var footer: some View {
        let extra = automation.extraRules(for: definition.id).count
        return HStack(spacing: DFSpace.s) {
            if extra > 0 {
                Text("另有 \(extra) 条高级规则也会触发这个工作流")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
            Spacer()
            Text("多步骤串联、导入导出、活动日志")
                .font(DFType.caption)
                .dfSecondaryText()
            Button(action: onOpenAdvanced) {
                Text("高级规则…")
            }
            .buttonStyle(.df(.plain, compact: true))
        }
    }

    // MARK: - 状态

    private var rule: WorkflowAutomationRule? {
        automation.primaryRule(for: definition.id)
    }

    private var mode: WorkflowQuickTriggerMode {
        automation.quickTriggerMode(for: definition.id)
    }

    private var canEdit: Bool {
        definition.enabled && !isDirty && !automation.saving && !automation.refreshing && automation.hasLoadedDocument
    }

    private var cooldownSeconds: Int {
        Int((rule?.cooldownMilliseconds ?? WorkflowAutomationLimits.defaultCooldownMilliseconds) / 1_000)
    }

    private var cooldownOptions: [(value: Int, title: String)] {
        var values = Self.cooldownChoices
        if !values.contains(cooldownSeconds) { values.append(cooldownSeconds); values.sort() }
        return values.map { (value: $0, title: $0 == 0 ? "不限制" : "\($0) 秒") }
    }

    private var modeDescription: String {
        let input = definition.inputType == .any
            ? "内容"
            : WorkflowPresentation.contentType(definition.inputType)
        switch mode {
        case .manual:
            return "只在你点击「运行一次」时运行。"
        case .clipboard:
            return "每次复制\(input)后自动运行，结果按步骤设置发布。"
        case .hotKey:
            return "在任何应用里按下快捷键，就用当前剪贴板里的\(input)运行。"
        }
    }

    // MARK: - 动作

    private func apply(frontmost: [String]? = nil, cooldownSeconds: Int? = nil) async {
        await automation.applyQuickTrigger(
            for: definition,
            mode: mode,
            frontmostBundleIDs: frontmost,
            cooldownSeconds: cooldownSeconds
        )
    }

    private func addApp(to current: [String]) {
        let panel = NSOpenPanel()
        panel.title = "选择生效的应用"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        guard !current.contains(bundleID) else { return }
        Task { await apply(frontmost: current + [bundleID]) }
    }

    private static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return bundleID
        }
        return FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    private func failureText(_ failure: NativeWorkflowHotKeyRegistrationFailure) -> String {
        switch failure.error {
        case .conflict: "已被其他应用占用"
        case .duplicate: "与本机其他绑定重复"
        case .invalidKey: "按键无效"
        case .notStarted: "热键中心尚未启动"
        case .failed(let status): "注册失败（OSStatus \(status)）"
        }
    }
}
