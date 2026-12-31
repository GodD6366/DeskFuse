import FinderSync
import Foundation
import SwiftUI

/// Finder Sync is an optional app extension. It has its own enablement
/// check and never participates in the core TCC or relaunch requirements.
@MainActor
final class FinderExtensionPermission: ObservableObject {
    enum Status: Equatable {
        case unavailable, registering, disabled, enabled, registrationFailed

        private static var enablementGuide: String {
            let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "DeskFuse"
            let path: String
            if #available(macOS 15, *) {
                path = "通用 → 登录项与扩展"
            } else {
                path = "隐私与安全性 → 扩展"
            }
            return "在「系统设置 → \(path)」中找到「访达」，启用「\(name)」即可右键粘贴或发送文件。"
        }

        var detail: String {
            switch self {
            case .unavailable: "当前版本未包含访达扩展，请使用带扩展的 DeskFuse 应用。"
            case .registering: "正在向系统注册访达右键菜单…"
            case .disabled: Self.enablementGuide
            case .enabled: "在访达中右键展开「DeskFuse」，即可粘贴为文件或发送到其他电脑。"
            case .registrationFailed: "未能注册访达扩展。请重新注册，或将 DeskFuse 移到「应用程序」后重新打开。"
            }
        }

        var actionTitle: String? {
            switch self {
            case .unavailable, .registering: nil
            case .registrationFailed: "重新注册"
            case .disabled: "前往启用"
            case .enabled: "管理扩展"
            }
        }
    }

    @Published private(set) var status: Status = .unavailable
    @Published private(set) var showsIntroduction = false
    private let introductionKey = "DeskFuse.FinderMenu.introduced.v1"
    private var plugin: URL?
    private var registrationFailed = false

    func register(_ plugin: URL) {
        guard status != .registering else { return }
        let firstRegistration = self.plugin == nil
        self.plugin = plugin
        status = .registering
        // Register the current bundle on upgrades. Only the user changes
        // the Finder switch, including after deliberately disabling it.
        Task { [weak self] in
            let registered = await Task.detached(priority: .utility) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
                process.arguments = ["-a", plugin.path]
                do { try process.run() } catch { return false }
                let deadline = ContinuousClock.now + .seconds(10)
                while process.isRunning, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if process.isRunning {
                    process.terminate()
                    return false
                }
                return process.terminationStatus == 0
            }.value
            guard let self else { return }
            self.registrationFailed = !registered
            self.readSystemStatus()
            // Retrying from a visible notice must keep the next step on screen.
            if firstRegistration, self.status != .enabled {
                self.showsIntroduction = !UserDefaults.standard.bool(forKey: self.introductionKey)
            }
        }
    }

    func refresh() {
        guard plugin != nil, status != .registering else { return }
        readSystemStatus()
    }

    private func readSystemStatus() {
        let next: Status = FIFinderSyncController.isExtensionEnabled
            ? .enabled : (registrationFailed ? .registrationFailed : .disabled)
        guard status != next else { return }
        status = next
        if next == .enabled { dismissIntroduction() }
    }

    func markIntroduced() {
        guard plugin != nil else { return }
        UserDefaults.standard.set(true, forKey: introductionKey)
    }

    func dismissIntroduction() {
        markIntroduced()
        if showsIntroduction { showsIntroduction = false }
    }

    func offerGuidance() {
        refresh()
        if status == .disabled || status == .registrationFailed { manage() }
    }

    func manage() {
        guard let plugin, status != .registering else { return }
        if status == .registrationFailed {
            register(plugin)
            return
        }
        FIFinderSyncController.showExtensionManagementInterface()
    }
}

/// Shown once to existing installations that already completed onboarding.
struct FinderExtensionIntroduction: View {
    @ObservedObject var permission: FinderExtensionPermission

    var body: some View {
        if permission.showsIntroduction {
            DFNotice(
                tone: .accent, title: "启用访达右键菜单", message: permission.status.detail,
                actionTitle: permission.status.actionTitle,
                action: { permission.manage() }, onDismiss: { permission.dismissIntroduction() }
            )
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.vertical, DFSpace.s)
            .onAppear { permission.markIntroduced() }
            .onDisappear { permission.dismissIntroduction() }
        }
    }
}

/// Shared by onboarding, Permissions and Files so all three show the same state.
struct FinderExtensionPermissionRow: View {
    @ObservedObject var permission: FinderExtensionPermission

    var body: some View {
        HStack(spacing: DFSpace.m) {
            DFIconTile(icon: .folder, tone: .neutral, size: DFMetrics.iconButton)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text("访达扩展（右键菜单）").font(DFType.bodyMedium)
                Text(permission.status.detail)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actions.fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: DFMetrics.cardRowHeight)
        .padding(.vertical, DFSpace.s)
        .onAppear {
            permission.refresh()
            permission.dismissIntroduction()
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch permission.status {
        case .unavailable:
            DFStatusPill(text: "未安装", tone: .neutral)
        case .registering:
            ProgressView().controlSize(.small)
        case .enabled, .disabled, .registrationFailed:
            HStack(spacing: DFSpace.s) {
                if permission.status != .registrationFailed {
                    let enabled = permission.status == .enabled
                    DFStatusPill(text: enabled ? "已启用" : "未启用", tone: enabled ? .success : .warning)
                }
                if let title = permission.status.actionTitle {
                    Button(title) { permission.manage() }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
    }
}
