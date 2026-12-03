import AppKit
import SwiftUI

struct AudioComponentsView: View {
    @ObservedObject var model: AudioComponentsModel
    var onClose: (() -> Void)? = nil
    @State private var confirmsUninstall = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
            if let reason = model.installBlockReason, !model.ready {
                Text(reason)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .padding(.bottom, DFSpace.s)
            }
            if let error = model.errorMessage {
                DFNotice(
                    tone: .warning,
                    title: "未能完成操作",
                    message: error,
                    actionTitle: "反馈问题",
                    action: { DeskFuseSupport.feedback(error: model.errorDetail ?? error) }
                )
                .padding(.vertical, DFSpace.s)
            } else if let success = model.successMessage {
                Text(success)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .padding(.bottom, DFSpace.s)
            }
            if model.state != .checking, model.state != .notInstalled || model.errorMessage != nil {
                DFDivider()
                maintenanceSection
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .padding(.vertical, onClose == nil ? 0 : DFSpace.xs)
        .modifier(AudioComponentsSurface(floating: onClose != nil))
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }

    private var headerRow: some View {
        DFSettingRow(title: "DeskFuse Mic", detail: summary, symbol: "waveform.badge.mic") {
            HStack(spacing: DFSpace.xs) {
                if model.busy || model.state == .checking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(summary)
                } else if model.state != .installedCurrent {
                    primaryAction
                } else if model.usesDefaultInput {
                    DFStatusPill(text: "系统默认输入", tone: .neutral)
                } else if model.ready {
                    Button("设为系统默认") { Task { await model.setDefaultInput() } }
                        .buttonStyle(.df(.secondary, compact: true))
                }
                if let onClose {
                    Button(action: onClose) {
                        DFIcon(.x, size: 13)
                    }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("关闭驱动维护")
                }
            }
        }
    }

    private var summary: String {
        if model.busy { return model.busyMessage }
        switch model.state {
        case .checking:
            return "正在检测系统输入设备…"
        case .notInstalled:
            return model.usesLegacyDefaultInput
                ? "当前默认是旧版麦克风，安装时会自动替换。"
                : "安装后可在通话和语音应用中选用。"
        case .installedCurrent:
            return model.usesLegacyDefaultInput
                ? "当前系统默认仍是旧版麦克风，请切换为 DeskFuse Mic。"
                : (model.usesDefaultInput ? "系统默认输入已指向此设备。" : "已安装，可在应用内单独选用。")
        case .upgradeAvailable:
            return "有新版虚拟麦克风组件可用。"
        case .needsRepair:
            return "虚拟麦克风组件需要修复。"
        case .needsAudioRestart:
            return "驱动已写入，重启音频服务后生效。"
        }
    }

    @ViewBuilder private var primaryAction: some View {
        switch model.state {
        case .notInstalled, .upgradeAvailable, .needsRepair:
            Button(model.primaryInstallTitle) { run(.install) }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(!model.canInstall)
        case .needsAudioRestart:
            Button("重启音频服务") { run(.restartAudio) }
                .buttonStyle(.df(.primary, compact: true))
        case .checking, .installedCurrent:
            EmptyView()
        }
    }

    private var maintenanceSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            if model.state != .notInstalled {
                Text("操作需要管理员授权，并会短暂中断本机录音和播放。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .padding(.top, DFSpace.s)
                HStack(spacing: DFSpace.s) {
                    if model.state != .needsAudioRestart {
                        Button("重启音频服务") { run(.restartAudio) }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                    if model.state == .installedCurrent || model.state == .needsAudioRestart {
                        Button("重新安装") { run(.install) }
                            .buttonStyle(.df(.secondary, compact: true))
                            .disabled(!model.canInstall)
                    }
                    Button("卸载…") {
                        withMotion(DFMotion.snappy) { confirmsUninstall = true }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                }
                .padding(.bottom, DFSpace.xs)
            }
            if confirmsUninstall, model.state != .notInstalled {
                DFDivider()
                DFSettingRow(title: "卸载 DeskFuse Mic？", detail: "卸载后这台 Mac 将无法接收远端麦克风。") {
                    HStack(spacing: DFSpace.xs) {
                        Button("取消") {
                            withMotion(DFMotion.snappy) { confirmsUninstall = false }
                        }
                        .buttonStyle(.df(.secondary, compact: true))
                        Button("确认卸载") {
                            confirmsUninstall = false
                            run(.uninstall)
                        }
                        .buttonStyle(.df(.destructive, compact: true))
                    }
                }
            }
            DFDivider()
            DFDisclosure("技术诊断", icon: .circleHelp) {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    Text([model.errorDetail, model.diagnostics].compactMap { $0 }.joined(separator: "\n"))
                        .font(DFType.mono)
                        .dfSecondaryText()
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重新检测") { Task { await model.refresh() } }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .disabled(model.busy)
    }

    private func run(_ action: AudioComponentsModel.Action) {
        Task { await model.perform(action) }
    }
}

private struct AudioComponentsSurface: ViewModifier {
    let floating: Bool

    func body(content: Content) -> some View {
        if floating {
            content.dfFloating(opaque: false)
        } else {
            content.dfCard()
        }
    }
}
