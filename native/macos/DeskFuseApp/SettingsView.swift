import AppKit
import DeskFuseCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var runtime: AppRuntime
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
            Toggle("自动记录剪贴板历史", isOn: Binding(get: { runtime.automaticHistory }, set: { runtime.setAutomaticHistory($0) })).disabled(!runtime.preferencesLoaded)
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
            if !runtime.preferencesLoaded, runtime.startupError != nil {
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
    private func loadFields() {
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
