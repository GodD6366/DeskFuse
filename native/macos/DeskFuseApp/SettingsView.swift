import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject private var hotKeyRegistration = NativeHistoryPanelHotKey.shared
    @State private var retentionEnabled = false
    @State private var retentionDays: UInt32 = 30
    @State private var excludedApps = ""
    @State private var historyPanelHotKeyEnabled = false
    @State private var historyPanelHotKeyCode: UInt32 = NativeHistoryPanelHotKeyDefaults.binding.keyCode
    @State private var historyPanelHotKeyModifiers: WorkflowHotKeyModifiers = NativeHistoryPanelHotKeyDefaults.binding.modifiers
    @State private var historyPanelHotKeyMessage: String?
    @State private var entries = 5000
    @State private var historyMiB = 1024
    @State private var transferMiB = 1024
    @State private var loginEnabled = false
    @State private var loginBusy = false
    @State private var loginMessage: String?
    @State private var saved = false
    @State private var validationMessage: String?
    var body: some View {
        Form {
            PermissionsSettingsSection()
            Toggle("自动记录剪贴板历史", isOn: Binding(get: { runtime.automaticHistory }, set: { runtime.setAutomaticHistory($0) })).disabled(!runtime.preferencesLoaded)
            Section("历史记录策略") {
                Toggle("按天清理未受保护历史", isOn: $retentionEnabled)
                if retentionEnabled { TextField("保留天数", value: $retentionDays, format: .number) }
                Text("只清理超过保留期的普通历史，收藏、列表成员、当前剪贴板和传输读取中的内容仍保留。保存后后台分批执行；关闭不会恢复已清理条目。")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("排除应用 bundle ID（每行一个）", text: $excludedApps, axis: .vertical)
                    .lineLimit(3...6).textFieldStyle(.roundedBorder)
                Button("选择要排除的应用…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = false
                    guard panel.runModal() == .OK else { return }
                    var values = exclusionValues
                    for url in panel.urls {
                        if let id = Bundle(url: url)?.bundleIdentifier, !values.contains(id) { values.append(id) }
                    }
                    excludedApps = values.joined(separator: "\n")
                }
                Text("来源按复制变化被观察时的前台应用识别；排除只控制本机历史采集，不是系统级防泄漏。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("保存历史策略") {
                    var next = runtime.preferences
                    next.historyRetentionDays = retentionEnabled ? retentionDays : nil
                    next.historyExcludedBundleIDs = exclusionValues
                    do { runtime.updatePreferences(try next.validated()); validationMessage = nil }
                    catch { validationMessage = "保留天数必须大于零；排除列表最多 256 个合法 bundle ID，每个不超过 255 字节。" }
                }
            }.disabled(!runtime.preferencesLoaded)
            Section("历史浮窗") {
                Toggle(
                    "启用全局快捷键",
                    isOn: Binding(
                        get: { historyPanelHotKeyEnabled },
                        set: { enabled in
                            historyPanelHotKeyEnabled = enabled
                            saveHistoryPanelHotKey(enabled: enabled)
                        }
                    )
                )
                .disabled(!runtime.preferencesLoaded)
                HStack(spacing: 12) {
                    Picker(
                        "按键",
                        selection: $historyPanelHotKeyCode
                    ) {
                        ForEach(NativeHistoryPanelHotKeyChoice.all) { choice in
                            Text(choice.name).tag(choice.keyCode)
                        }
                    }
                    .frame(maxWidth: 140)
                    HStack(spacing: 6) {
                        historyPanelHotKeyModifierToggle("⌘", .command)
                        historyPanelHotKeyModifierToggle("⇧", .shift)
                        historyPanelHotKeyModifierToggle("⌥", .option)
                        historyPanelHotKeyModifierToggle("⌃", .control)
                    }
                    Spacer()
                    if let binding = currentHistoryPanelHotKey {
                        Text(binding.displayName)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("需要 ⌘/⌥/⌃ 之一")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                .disabled(!runtime.preferencesLoaded)
                HStack(spacing: 8) {
                    Button("保存快捷键") {
                        saveHistoryPanelHotKey(
                            enabled: historyPanelHotKeyEnabled
                        )
                    }
                    Button("恢复默认") {
                        let binding = NativeHistoryPanelHotKeyDefaults.binding
                        historyPanelHotKeyCode = binding.keyCode
                        historyPanelHotKeyModifiers = binding.modifiers
                        historyPanelHotKeyMessage = nil
                    }
                    Spacer()
                    if let failure = hotKeyRegistration.lastFailure,
                       historyPanelHotKeyEnabled {
                        Label(
                            failure.message,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    } else if historyPanelHotKeyEnabled,
                              hotKeyRegistration.isRegistered {
                        Text(
                            "已注册 \(hotKeyRegistration.activeBinding?.displayName ?? "")"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    } else if historyPanelHotKeyEnabled {
                        Text("已保存，等待注册")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!runtime.preferencesLoaded)
                if let historyPanelHotKeyMessage {
                    Text(historyPanelHotKeyMessage)
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Text("默认关闭。只有启用后才向系统注册一个独占 Carbon 组合键；修改组合键后点“保存快捷键”生效。构造和保存设置不会读取剪贴板，也不会请求辅助功能权限。冲突会显示在这里，不会回退到其他按键。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("存储") {
                TextField("历史条数", value: $entries, format: .number)
                TextField("历史内容上限（MiB）", value: $historyMiB, format: .number)
                TextField("文件发送/接收各自上限（MiB）", value: $transferMiB, format: .number)
                Text("容量调整在下次启动生效。已有受保护内容超出新上限时会明确失败，不会静默删除。").font(.callout).foregroundStyle(.secondary)
                Button("保存容量设置") {
                    guard (100...100_000).contains(entries), (8...16_384).contains(historyMiB), (16...8192).contains(transferMiB) else {
                        saved = false; validationMessage = "历史条数需为 100–100000，历史容量为 8–16384 MiB，文件容量为 16–8192 MiB。"; return
                    }
                    validationMessage = nil
                    var next = runtime.preferences; next.historyEntries = entries
                    next.historyPayloadBytes = historyMiB * 1024 * 1024; next.transferPayloadBytes = UInt64(transferMiB) * 1024 * 1024
                    runtime.updatePreferences(next); saved = true
                }
                if let validationMessage { Text(validationMessage).foregroundStyle(.orange) }
                if runtime.preferencesSaving { Text("正在保存设置…").font(.callout) }
                else if saved, runtime.preferencesError == nil { Text("设置已保存，容量将在下次启动使用。").font(.callout).foregroundStyle(.secondary) }
                if let error = runtime.preferencesError { Text(error).foregroundStyle(.orange) }
            }.disabled(!runtime.preferencesLoaded)
            if !runtime.preferencesLoaded, runtime.startupError != nil, runtime.canResetPreferences {
                Text("设置未能读取。恢复默认设置只重置选项，保留历史、文件和配对记录。").font(.callout)
                Button("恢复默认设置并重试启动") { runtime.resetPreferencesAndRetry() }.disabled(runtime.preferencesSaving)
                if let error = runtime.preferencesError { Text(error).foregroundStyle(.orange) }
            }
            Section("启动") {
                Toggle("登录时启动", isOn: Binding(get: { loginEnabled }, set: { setLogin($0) })).disabled(loginBusy)
                if let loginMessage { Text(loginMessage).font(.callout).foregroundStyle(.secondary) }
                Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
            }
            Section {
                Text("配对、键鼠控制、文件接收和自动剪贴板同步仍需各自明确开启。保存屏幕位置不会自动开始控制。").font(.callout).foregroundStyle(.secondary)
                Button("反馈问题") { HistoryView.feedback() }
            }
        }.formStyle(.grouped).padding(16).frame(minWidth: 520, minHeight: 480)
        .task {
            loadFields()
            refreshLogin()
        }
        .onChange(of: runtime.preferencesLoaded) { _, loaded in if loaded { loadFields() } }
    }
    private var exclusionValues: [String] {
        var seen = Set<String>()
        return excludedApps.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private var currentHistoryPanelHotKey: WorkflowHotKey? {
        try? WorkflowHotKey(
            keyCode: historyPanelHotKeyCode,
            modifiers: historyPanelHotKeyModifiers
        )
    }
    @ViewBuilder
    private func historyPanelHotKeyModifierToggle(
        _ symbol: String,
        _ option: WorkflowHotKeyModifiers
    ) -> some View {
        let selected = historyPanelHotKeyModifiers.contains(option)
        Button {
            historyPanelHotKeyModifiers = selected
                ? historyPanelHotKeyModifiers.subtracting(option)
                : historyPanelHotKeyModifiers.union(option)
        } label: {
            Text(symbol)
                .font(.system(.callout, design: .monospaced))
                .frame(width: 24, height: 24)
                .background(
                    selected
                        ? Color.accentColor.opacity(0.22)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5)
                )
        }
        .buttonStyle(.plain)
    }
    private func saveHistoryPanelHotKey(enabled: Bool) {
        guard let binding = currentHistoryPanelHotKey else {
            historyPanelHotKeyEnabled = false
            historyPanelHotKeyMessage = "快捷键需要 Command、Option 或 Control 中的至少一个修饰键。"
            return
        }
        var next = runtime.preferences
        next.historyPanelHotKeyEnabled = enabled
        next.historyPanelHotKey = binding
        do {
            let validated = try next.validated()
            runtime.updatePreferences(validated)
            historyPanelHotKeyMessage = nil
        } catch {
            historyPanelHotKeyMessage = "快捷键设置未保存，请检查组合键。"
        }
    }
    private func loadFields() {
        retentionEnabled = runtime.preferences.historyRetentionDays != nil
        retentionDays = runtime.preferences.historyRetentionDays ?? 30
        excludedApps = runtime.preferences.historyExcludedBundleIDs.joined(separator: "\n")
        historyPanelHotKeyEnabled = runtime.preferences.historyPanelHotKeyEnabled
        let hotKey = runtime.preferences.historyPanelHotKey
            ?? NativeHistoryPanelHotKeyDefaults.binding
        historyPanelHotKeyCode = hotKey.keyCode
        historyPanelHotKeyModifiers = hotKey.modifiers
        entries = runtime.preferences.historyEntries
        historyMiB = runtime.preferences.historyPayloadBytes / 1024 / 1024
        transferMiB = Int(runtime.preferences.transferPayloadBytes / 1024 / 1024)
    }
    private func refreshLogin() {
        let status = SMAppService.mainApp.status
        loginEnabled = status == .enabled || status == .requiresApproval
        loginMessage = status == .requiresApproval ? "请在系统登录项设置中允许 DeskFuse。" : nil
    }
    private func setLogin(_ enabled: Bool) {
        guard !loginBusy else { return }; loginBusy = true
        Task { @MainActor in
            defer { loginBusy = false }
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                refreshLogin()
            } catch { refreshLogin(); loginMessage = "登录启动未能更新。请从应用程序目录运行受支持的安装版，或在系统设置中调整。"; runtime.recordFailure(error) }
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    var didClose: (() -> Void)?
    init(runtime: AppRuntime) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(runtime: runtime)))
        window.title = "DeskFuse Native Dev · 设置"
        window.styleMask = [.titled, .closable, .resizable]; window.setContentSize(NSSize(width: 560, height: 580))
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ notification: Notification) { didClose?() }
}
