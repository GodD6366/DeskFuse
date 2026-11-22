import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Lives only while the settings view is mounted. Refreshing reads non-prompting
/// preflights; only the explicit microphone button may request a TCC decision.
struct PermissionsSettingsSection: View {
    @State private var environment: MacInputEnvironment?
    @State private var microphone = NativeAudioPermission.notDetermined
    @State private var requestingMicrophone = false
    @State private var settingsError: String?

    var body: some View {
        Section("权限与输入状态") {
            permissionRow("辅助功能", allowed: environment?.accessibilityTrusted,
                          detail: "用于接收键鼠和受控粘贴。", pane: "Privacy_Accessibility")
            permissionRow("输入监控", allowed: environment?.listenAccess,
                          detail: "用于把本机键鼠发送到对端。", pane: "Privacy_ListenEvent")
            permissionRow("输入投递", allowed: environment?.postAccess,
                          detail: "用于向本机应用投递对端输入。", pane: "Privacy_Accessibility")
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("麦克风")
                    Text(microphoneStatus).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if microphone == .notDetermined {
                    Button("请求麦克风权限") {
                        requestingMicrophone = true
                        Task { @MainActor in
                            microphone = await NativeAudioCapture.requestMicrophonePermission()
                            requestingMicrophone = false
                        }
                    }.disabled(requestingMicrophone)
                } else if microphone != .authorized {
                    Button("打开系统设置") { openPane("Privacy_Microphone") }
                } else {
                    Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            if environment?.secureInput == true {
                Label("系统安全输入已开启，键鼠捕获与投递会暂停。请结束密码输入或退出启用安全输入的应用后重试。",
                      systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Button("重新检查") { refresh() }
                Spacer()
                Button("反馈权限问题") { HistoryView.feedback() }
            }
            Text("从系统设置修改后，macOS 可能要求重新打开 App。权限允许后，仍需在设备页开启对应接收或控制。")
                .font(.callout).foregroundStyle(.secondary)
            if let settingsError { Text(settingsError).font(.callout).foregroundStyle(.orange) }
        }
        .task {
            refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                refresh()
            }
        }
    }

    private func permissionRow(_ title: String, allowed: Bool?, detail: String, pane: String) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if allowed == true {
                Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Text(allowed == nil ? "检查中" : "未允许").font(.callout).foregroundStyle(.secondary)
                Button("打开系统设置") { openPane(pane) }
            }
        }
    }

    private var microphoneStatus: String {
        switch microphone {
        case .authorized: "发送音频前仍会检查本机会话同意。"
        case .notDetermined: "发送本机麦克风前需要系统授权。"
        case .denied: "已拒绝，请在系统设置中允许。"
        case .restricted: "当前系统策略限制麦克风访问。"
        }
    }

    private func refresh() {
        environment = MacInputEnvironment.current()
        microphone = NativeAudioCapture.microphonePermission
    }

    private func openPane(_ name: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(name)"),
              NSWorkspace.shared.open(url) else {
            settingsError = "系统设置未能打开，请手动进入“隐私与安全性”检查权限。"
            return
        }
        settingsError = nil
    }
}
