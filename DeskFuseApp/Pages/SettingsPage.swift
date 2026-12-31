import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import ServiceManagement
import SwiftUI

enum SettingsTopic: String, CaseIterable {
    case basics = "常规"
    case input = "键鼠与跨屏"
    case clipboard = "剪贴板"
    case files = "文件与暂存"
    case features = "功能管理"
}

/// Each search result uses the same live controls as its topic.
enum SettingsGroup: String, CaseIterable {
    case appearance = "外观与启动 外观模式 浅色 深色 主题 跟随系统 登录时启动 开机 自动启动 隐藏 Dock 图标 菜单栏"
    case operation = "连接与电源 运行 保持唤醒 常亮 睡眠 休眠 暂停新配对 附近 隐私"
    case layout = "键鼠共享 屏幕排列与自由接管 屏幕布局 屏幕摆放 排布 排列屏幕"
    case trail = "指针尾迹 尾迹时长 毫秒 鼠标轨迹 鼠标晃动轨迹 快速晃动 来回晃动 拖尾"
    case crossing = "跨屏保护 跨屏阻力 角落保护 边缘 全屏防误触 游戏 演示 锁定指针"
    case input = "键鼠输入 鼠标发送频率 Hz 指针速度 键盘 交换 Command Control Cmd Ctrl"
    case shortcuts = "设备切换 指针快捷键 临时放行 锁定 解锁 召回 跳转 轮换"
    case panel = "剪贴板浮窗快捷键 剪贴板快捷键 剪贴板历史快捷键 热键 唤起 录制 组合键 恢复默认"
    case history = "历史与存储 剪贴板历史 收集 截图 自动识别图片文字 OCR 搜索 容量 大小 保存时间 保留 天数 自动清理 同步缓存上限 GB"
    case drag = "跨屏拖动 跨屏拖放 跨屏拖拽 跨屏文件拖动 文件直拖 文件拖拽 文件拖动 文件拖放 拖文件 Finder 访达 导出拖动日志 传输 诊断"
    case shelf = "传输与暂存 文件暂存区 文件暂存抽屉 暂存抽屉快捷键 热键 拖放 晃动 局域网传输 访达 Finder 右键菜单 扩展 粘贴为文件 发送到其他电脑"
    case features = "功能管理 开启 关闭 后台"
    case permissions = "权限 授权 输入监控 辅助功能 录屏 屏幕录制 屏幕与系统音频 麦克风 定位服务 Wi-Fi WIFI 安全输入"
    case updates = "关于 版本 更新 升级 检查更新 推送 官网 发行说明 许可 隐私 声明 支持"
    case audio = "音频组件 麦克风驱动 DeskFuse Mic 音频驱动"
    case diagnostics = "帮助与诊断 反馈问题 报错 日志 导出 故障排查 数据目录 文件夹"

    var topic: SettingsTopic? {
        switch self {
        case .appearance, .operation: .basics
        case .layout, .trail, .crossing, .input, .shortcuts: .input
        case .panel, .history: .clipboard
        case .drag, .shelf: .files
        case .features: .features
        case .permissions, .updates, .diagnostics, .audio: nil
        }
    }
}

struct SettingsPageView: View {
    @ObservedObject var runtime: AppRuntime
    @Binding var category: NativeSettingsCategory
    @Binding var topic: SettingsTopic
    @Binding var generalQuery: String
    let featureTarget: NativeFeature?
    let audioComponents: AudioComponentsModel?
    let openPage: (NativePage) -> Void
    var openUpdateSheet: () -> Void = {}

    @State private var loginEnabled = false
    @State private var loginRequiresApproval = false
    @State private var loginBusy = false
    @State private var loginMessage: String?
    @State private var historySizeInput = ""
    @State private var historySizeMessage: String?
    @FocusState private var historySizeFocused: Bool

    private var searchWords: [String] {
        generalQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private var visibleGroups: Set<SettingsGroup> {
        let words = searchWords
        return Set(SettingsGroup.allCases.filter { group in
            if words.isEmpty { return group.topic == topic }
            if group == .features { return !matchingFeatures.isEmpty }
            if group == .audio && audioComponents == nil { return false }
            var index = (group.topic?.rawValue ?? "") + " " + group.rawValue
            if group == .shelf || group == .permissions {
                index += " 访达权限 Finder权限 访达扩展 Finder扩展 访达右键菜单 Finder右键菜单 访达右键扩展 Finder右键扩展"
            }
            return words.allSatisfy { index.localizedCaseInsensitiveContains($0) }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            if category == .general {
                generalToolbar
                    .frame(maxWidth: DFMetrics.formMaxWidth)
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.vertical, DFSpace.s)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.l) {
                        preferenceNotices
                        switch category {
                        case .general: general(proxy)
                        case .permissions: PermissionsPage()
                        case .about: about
                        }
                    }
                    .frame(maxWidth: DFMetrics.formMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.top, DFSpace.s)
                    .padding(.bottom, DFMetrics.pageBottomInset)
                }
                // A different result set starts at the top. Keep the focused search field mounted.
                .id(searchWords)
                .id(topic)
                .id(category)
            }
        }
        .task {
            loadFields()
            refreshLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !loginBusy { refreshLogin() }
        }
        .onChange(of: runtime.preferencesLoaded) { _, loaded in if loaded { loadFields() } }
        .onChange(of: runtime.preferences.historyPayloadBytes) { _, bytes in
            if !historySizeFocused {
                historySizeInput = Self.formatGigabytesInput(bytes)
                historySizeMessage = nil
            }
        }
        .onChange(of: historySizeFocused) { _, focused in
            if !focused { commitHistorySizeInput() }
        }
    }

    @ViewBuilder private var preferenceNotices: some View {
        if let error = runtime.preferencesError {
            DFNotice(tone: .warning, title: "设置没有保存成功", message: error,
                     actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
        }
        if !runtime.preferencesLoaded, runtime.startupError != nil, runtime.canResetPreferences {
            DFNotice(tone: .danger, title: "设置未能读取",
                     message: "恢复默认设置只重置选项，保留历史、文件和配对记录。",
                     actionTitle: "恢复默认并重试", action: { runtime.resetPreferencesAndRetry() })
                .disabled(runtime.preferencesSaving)
        }
    }

    // MARK: - 通用

    private var generalToolbar: some View {
        HStack(spacing: DFSpace.m) {
            if searchWords.isEmpty {
                DFSegmented(options: SettingsTopic.allCases.map { ($0, $0.rawValue) }, selection: $topic)
                    .accessibilityLabel("通用设置分组")
            } else {
                Button("返回\(topic.rawValue)") { generalQuery = "" }
                    .buttonStyle(.df(.secondary, compact: true))
                Text("找到 \(visibleGroups.count) 组设置")
                    .font(DFType.detail).dfSecondaryText()
                Spacer(minLength: 0)
            }
            DFSearchField(placeholder: "搜索设置", text: $generalQuery, shortcut: "⌘ F")
                .frame(width: 208)
                .onExitCommand { generalQuery = "" }
        }
    }

    @ViewBuilder private func general(_ proxy: ScrollViewProxy) -> some View {
        let groups = visibleGroups
        if groups.isEmpty {
            DFEmptyState(icon: .search, title: "没有找到匹配的设置", message: "试试「轨迹」「暂存」或「权限」。",
                         actionTitle: "清除搜索", action: { generalQuery = "" })
        }
        if groups.contains(.appearance) { appearanceSettings }
        if groups.contains(.operation) { operationSettings }
        inputSettings(groups)
        if groups.contains(.panel) { clipboardShortcut }
        if groups.contains(.history) {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                DFSectionLabel("历史与存储", icon: .clipboard, trailing: Self.historySummary(runtime.preferences))
                clipboardHistorySection
            }
        }
        if groups.contains(.drag) { fileDragSettings }
        if groups.contains(.shelf) { shelfSettings }
        if groups.contains(.features) { featureControls(proxy) }
        relatedSettings(groups)
    }

    @ViewBuilder private func inputSettings(_ groups: Set<SettingsGroup>) -> some View {
        if groups.contains(.layout) {
            DFSection("键鼠共享", icon: .keyboard, padding: DFSpace.m) {
                inputLayoutRow
            }
        }
        if !groups.isDisjoint(with: [.trail, .crossing, .shortcuts, .input]) {
            if let devices = runtime.devices {
                PointerSettings(model: devices, controls: devices.pointerControls, groups: groups)
                    .disabled(!runtime.preferencesLoaded)
            } else {
                DFNotice(tone: .neutral, title: "键鼠设置暂不可用", message: "请在键鼠共享中查看设备和连接状态。",
                         actionTitle: "打开键鼠共享", action: { openPage(.input) })
            }
        }
    }

    @ViewBuilder private func relatedSettings(_ groups: Set<SettingsGroup>) -> some View {
        if groups.contains(.permissions) || groups.contains(.updates) {
            DFSection("其他设置", icon: .settings, padding: DFSpace.m) {
                if groups.contains(.permissions) {
                    DFSettingRow(title: "权限", detail: "输入监控、辅助功能、录屏、定位、麦克风与访达右键扩展") {
                        Button("查看权限") { category = .permissions }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
                if groups.contains(.permissions) && groups.contains(.updates) { DFDivider() }
                if groups.contains(.updates) {
                    DFSettingRow(title: "关于 DeskFuse", detail: "版本、软件更新、支持链接与许可") {
                        Button("前往关于") { category = .about }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
            }
        }
        if groups.contains(.diagnostics) { diagnostics }
        if groups.contains(.audio), let audioComponents {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                DFSectionLabel("音频组件", icon: .mic)
                AudioComponentsView(model: audioComponents)
            }
        }
    }

    private var appearanceSettings: some View {
        DFSection("外观与启动", icon: .monitor, padding: DFSpace.m) {
            DFSettingRow(title: "外观模式") {
                DFSegmented(
                    options: NativeAppearanceMode.allCases.map { ($0, $0 == .system ? "跟随系统" : $0.title) },
                    selection: Binding(
                        get: { runtime.preferences.appearance },
                        set: { mode in runtime.updatePreferences { $0.appearance = mode } }
                    )
                )
                .frame(width: 224)
                .accessibilityLabel("外观模式")
            }
            .disabled(!runtime.preferencesLoaded)
            DFDivider()
            DFToggleRow("登录时启动", detail: loginMessage, isOn: Binding(
                get: { loginEnabled }, set: setLogin
            ))
            .disabled(loginBusy)
            if loginRequiresApproval {
                Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.df(.secondary, compact: true))
                    .padding(.bottom, DFSpace.s)
            }
            DFDivider()
            DFToggleRow("隐藏 Dock 图标", detail: "隐藏后可从菜单栏打开 DeskFuse。", isOn: Binding(
                get: { runtime.preferences.hideDockIcon },
                set: { hidden in runtime.updatePreferences { $0.hideDockIcon = hidden } }
            ))
            .disabled(!runtime.preferencesLoaded)
        }
    }

    private var operationSettings: some View {
        DFSection("连接与电源", icon: .power, padding: DFSpace.m) {
            DFToggleRow("暂停新配对", detail: "已配对设备仍可发现和自动重连。", isOn: Binding(
                get: { runtime.preferences.newPairingPaused },
                set: { paused in runtime.updatePreferences { $0.newPairingPaused = paused } }
            ))
            .disabled(!runtime.preferencesLoaded)
            DFDivider()
            KeepAwakeSettingsRow(keepAwake: runtime.keepAwake, canChange: runtime.canChangeKeepAwake,
                                 select: runtime.setKeepAwake)
        }
    }

    private var inputLayoutRow: some View {
        let enabled = runtime.preferences.isFeatureEnabled(.input)
        return DFSettingRow(title: "屏幕排列与自由接管", detail: enabled
                            ? "按实际位置排好屏幕，即可用任一台电脑的键鼠跨屏操作。"
                            : "键鼠共享已关闭。开启后，已获准的电脑可以操作这台 Mac。") {
            Button(enabled ? "排列屏幕" : "管理功能") {
                if enabled { openPage(.input) } else { showFeatures() }
            }
            .buttonStyle(.df(.secondary, compact: true))
        }
    }

    private func showFeatures() {
        topic = .features
    }

    private var fileDragSettings: some View {
        DFSection("跨屏拖动", icon: .folder, padding: DFSpace.m) {
            if let model = runtime.devices, runtime.preferences.isFeatureEnabled(.input) {
                FileDragStatusRow(model: model, openInput: { openPage(.input) })
            } else {
                inputLayoutRow
            }
            DFDivider()
            DFSettingRow(title: "文件拖动日志", detail: "单独导出最近 30 分钟的拖动记录和相关状态。") {
                Button("导出拖动日志…") { DeskFuseSupport.exportDiagnostics(fileDragOnly: true) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
        }
    }

    @ViewBuilder private var clipboardShortcut: some View {
        let prefs = runtime.preferences
        let historyKey = prefs.historyPanelHotKey ?? NativeHistoryPanelHotKeyDefaults.binding
        if !prefs.isFeatureEnabled(.clipboard) {
            DFNotice(title: "剪贴板已关闭", message: "开启后恢复本机记录和跨设备同步。",
                     actionTitle: "管理功能", action: showFeatures)
        }
        DFSection("剪贴板浮窗", icon: .command, padding: DFSpace.m) {
            SettingsShortcutRow(
                title: "剪贴板浮窗快捷键", registration: .shared,
                shortcut: historyKey, defaultKey: NativeHistoryPanelHotKeyDefaults.binding,
                enabled: Binding(get: { prefs.historyPanelHotKeyEnabled }, set: { enabled in
                    runtime.updatePreferences {
                        $0.historyPanelHotKeyEnabled = enabled
                        $0.historyPanelHotKey = historyKey
                    }
                }),
                unavailable: prefs.isFeatureEnabled(.clipboard) ? nil : "开启剪贴板后可设置快捷键。",
                save: { key in runtime.updatePreferences { $0.historyPanelHotKey = key } }
            )
        }
        .disabled(!runtime.preferencesLoaded)
    }

    private var shelfSettings: some View {
        let prefs = runtime.preferences
        let filesEnabled = prefs.isFeatureEnabled(.files)
        return DFSection("传输与暂存", icon: .tray, padding: DFSpace.m) {
            FinderExtensionPermissionRow(permission: PermissionCoordinator.shared.finderExtension)
            DFDivider()
            DFToggleRow("粘贴为文件", detail: "将剪贴板中的图片、文本或文件保存到右键选定的文件夹。", isOn: Binding(
                get: { runtime.preferences.pasteAsFileEnabled },
                set: { enabled in
                    let wasEnabled = runtime.preferences.pasteAsFileEnabled
                    runtime.updatePreferences { $0.pasteAsFileEnabled = enabled }
                    if enabled, !wasEnabled, runtime.preferences.pasteAsFileEnabled {
                        PermissionCoordinator.shared.finderExtension.offerGuidance()
                    }
                }
            ))
            DFDivider()
            DFSettingRow(title: "局域网传输", detail: filesEnabled ? "发送文件或文件夹，查看传输进度。" : "已关闭，暂存抽屉也会暂停使用。") {
                Button(filesEnabled ? "查看传输" : "管理功能") {
                    if filesEnabled { openPage(.files) } else { showFeatures() }
                }
                .buttonStyle(.df(.secondary, compact: true))
            }
            DFDivider()
            DFToggleRow("文件暂存抽屉", detail: "开启后可右键添加到暂存区，或拖住文件左右快速晃动 3 个来回。关闭抽屉不影响跨屏直拖。", isOn: Binding(
                get: { runtime.preferences.fileShelfEnabled },
                set: { enabled in runtime.updatePreferences { $0.fileShelfEnabled = enabled } }
            ))
            if prefs.fileShelfEnabled || !searchWords.isEmpty {
                DFDivider()
                SettingsShortcutRow(
                    title: "暂存抽屉快捷键", registration: .shelf,
                    shortcut: prefs.shelfHotKey ?? NativeHistoryPanelHotKeyDefaults.shelfBinding,
                    defaultKey: NativeHistoryPanelHotKeyDefaults.shelfBinding,
                    enabled: Binding(get: { prefs.shelfHotKey != nil }, set: { enabled in
                        runtime.updatePreferences { $0.shelfHotKey = enabled ? NativeHistoryPanelHotKeyDefaults.shelfBinding : nil }
                    }),
                    unavailable: prefs.fileShelfAvailable ? nil : (filesEnabled ? "开启抽屉后可设置快捷键。" : "开启局域网传输后可设置快捷键。"),
                    save: { key in runtime.updatePreferences { $0.shelfHotKey = key } }
                )
            }
        }
        .disabled(!runtime.preferencesLoaded)
    }

    private var matchingFeatures: [NativeFeature] {
        let words = searchWords
        return NativeFeature.allCases.filter { feature in
            let aliases = switch feature {
            case .clipboard: "剪贴板同步"
            case .remoteControl: "远程桌面"
            case .files: "共享文件 文件传输 手机"
            case .mouse: "鼠标自定义"
            case .microphone: "音频"
            default: ""
            }
            let section = NativePage.primary.contains { $0.feature == feature } ? "基础功能" : "扩展功能"
            let index = "\(SettingsGroup.features.rawValue) \(section) 开启\(feature.title) 关闭\(feature.title) \(aliases)"
            return words.allSatisfy { index.localizedCaseInsensitiveContains($0) }
        }
    }

    private func featureControls(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            if searchWords.isEmpty {
                DFSectionLabel("基础功能", icon: .sliders, trailing: "全部功能 · " + Self.featureSummary(runtime.preferences))
                featureRows(NativePage.primary.compactMap(\.feature))
                DFSectionLabel("扩展功能", icon: .stack).padding(.top, DFSpace.s)
                featureRows(NativePage.extended.compactMap(\.feature))
            } else {
                DFSectionLabel("功能管理", icon: .sliders)
                featureRows(matchingFeatures)
            }
            Text("关闭功能会停止相关后台任务，并保留已有配置。")
                .font(DFType.caption).dfSecondaryText()
        }
        .disabled(!runtime.preferencesLoaded)
        .task(id: featureTarget) {
            if let featureTarget, searchWords.isEmpty {
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(featureTarget, anchor: .center) }
            }
        }
    }

    private func featureDetail(_ feature: NativeFeature) -> String {
        switch feature {
        case .clipboard: "同时管理本机历史记录和跨设备同步。"
        case .input: "排好屏幕后，可自由接管和跨屏拖动文件。"
        case .workflows: "重新开启时会恢复之前启用的自动规则。"
        default: feature.bullets.first ?? feature.summary
        }
    }

    private func featureRows(_ features: [NativeFeature]) -> some View {
        DFSection(padding: DFSpace.s) {
            ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                if index > 0 { DFDivider() }
                HStack(spacing: DFSpace.m) {
                    DFIcon(feature.icon, size: 16).dfSecondaryText().frame(width: DFMetrics.iconButton)
                    DFSettingRow(title: feature.title, detail: featureDetail(feature), badge: feature.isBeta ? "Beta" : nil) {
                        if feature == .input, runtime.preferences.isFeatureEnabled(.input) {
                            Button("管理键鼠共享") { openPage(.input) }
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                        Toggle(feature.title, isOn: Binding(
                            get: { runtime.preferences.isFeatureEnabled(feature) },
                            set: { runtime.setFeature(feature, enabled: $0) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, DFSpace.s)
                .padding(.vertical, DFSpace.xs)
                .background {
                    if feature == featureTarget && !runtime.preferences.isFeatureEnabled(feature) {
                        RoundedRectangle(cornerRadius: DFRadius.row).fill(DFPalette.accent.opacity(DFOpacity.soft))
                    }
                }
                .id(feature)
            }
        }
    }

    static func featureSummary(_ prefs: NativePreferences) -> String {
        let features = NativeFeature.allCases
        return "已开启 \(features.filter { prefs.isFeatureEnabled($0) }.count) / \(features.count)"
    }

    static func historySummary(_ prefs: NativePreferences) -> String {
        guard prefs.isFeatureEnabled(.clipboard) else { return "剪贴板已关闭" }
        let ocr = prefs.automaticImageOCR ? "自动识别图片文字" : "不自动识别图片文字"
        let age = prefs.historyRetentionDays.map(retentionLabel) ?? "时间不限"
        let capacity = prefs.historyUnlimitedCapacity ? "容量不限" : "\(formatGigabytesInput(prefs.historyPayloadBytes)) GB"
        return "\(ocr) · \(age) · \(capacity)"
    }

    private static let historyRetentionOptions: [UInt32] = [0, 7, 14, 30, 90, 180, 365]
    private static let syncBufferOptions: [Int] = [
        0,
        256 * 1_048_576,
        512 * 1_048_576,
        1_073_741_824,
        2 * 1_073_741_824,
        4 * 1_073_741_824,
    ]

    @ViewBuilder private var clipboardHistorySection: some View {
        let currentRetention = runtime.preferences.historyRetentionDays ?? 0
        let currentSyncBuffer = runtime.preferences.clipboardSyncBufferUnlimited
            ? 0
            : runtime.preferences.clipboardSyncBufferBytes

        DFSection(footer: "达到保存时间或容量上限时，优先清理最久未使用的记录。收藏与列表不受影响。", padding: DFSpace.m) {
            DFToggleRow("自动识别图片文字",
                        detail: "复制截图或图片后，可在历史中搜索图中文字。",
                        isOn: Binding(
                            get: { runtime.preferences.automaticImageOCR },
                            set: { enabled in
                                runtime.updatePreferences { $0.automaticImageOCR = enabled }
                            }
                        ))
            DFDivider()
            DFSettingRow(title: "保存时间") {
                Picker("保存时间", selection: Binding(
                    get: { runtime.preferences.historyRetentionDays ?? 0 },
                    set: { value in
                        runtime.updatePreferences { $0.historyRetentionDays = value == 0 ? nil : value }
                    }
                )) {
                    ForEach(Self.historyRetentionOptions, id: \.self) { days in
                        Text(Self.retentionLabel(days)).tag(days)
                    }
                    if !Self.historyRetentionOptions.contains(currentRetention) {
                        Text(Self.retentionLabel(currentRetention)).tag(currentRetention)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            DFDivider()
            DFSettingRow(title: "历史容量上限",
                         detail: runtime.preferences.historyUnlimitedCapacity
                            ? "不限制总占用，仅受保存时间与磁盘可用空间限制。"
                            : (historySizeMessage ?? "输入容量（GB），回车或失焦生效。")) {
                HStack(spacing: DFSpace.s) {
                    Picker("历史容量上限模式", selection: Binding(
                        get: { runtime.preferences.historyUnlimitedCapacity },
                        set: { unlimited in
                            historySizeMessage = nil
                            runtime.updatePreferences { $0.historyUnlimitedCapacity = unlimited }
                        }
                    )) {
                        Text("不限").tag(true)
                        Text("自定义").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()

                    if !runtime.preferences.historyUnlimitedCapacity {
                        HStack(spacing: DFSpace.xs) {
                            TextField("例如 2", text: $historySizeInput)
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .font(DFType.mono)
                                .frame(width: 76)
                                .focused($historySizeFocused)
                                .onSubmit { commitHistorySizeInput() }
                            Text("GB")
                                .font(DFType.detail)
                                .dfSecondaryText()
                        }
                    }
                }
            }
            DFDivider()
            DFSettingRow(title: "同步缓存上限",
                         detail: runtime.preferences.clipboardSyncBufferUnlimited
                            ? "仅受同步过期时间与磁盘可用空间限制。"
                            : "跨设备同步的缓存超出上限时，优先释放较旧的内容。") {
                Picker("同步缓存上限", selection: Binding(
                    get: {
                        runtime.preferences.clipboardSyncBufferUnlimited
                            ? 0
                            : runtime.preferences.clipboardSyncBufferBytes
                    },
                    set: { value in
                        runtime.updatePreferences { prefs in
                            if value == 0 {
                                prefs.clipboardSyncBufferUnlimited = true
                            } else {
                                prefs.clipboardSyncBufferUnlimited = false
                                prefs.clipboardSyncBufferBytes = value
                            }
                        }
                    }
                )) {
                    ForEach(Self.syncBufferOptions, id: \.self) { bytes in
                        Text(Self.byteSizeLabel(bytes)).tag(bytes)
                    }
                    if !Self.syncBufferOptions.contains(currentSyncBuffer) {
                        Text(Self.byteSizeLabel(currentSyncBuffer)).tag(currentSyncBuffer)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .disabled(!runtime.preferencesLoaded)
    }

    private static func formatGigabytesInput(_ bytes: Int) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        let rounded = (gb * 100).rounded() / 100
        if abs(rounded - rounded.rounded()) < 0.005 {
            return String(Int(rounded.rounded()))
        }
        if abs(rounded * 10 - (rounded * 10).rounded()) < 0.05 {
            return String(format: "%.1f", rounded)
        }
        return String(format: "%.2f", rounded)
    }

    private func commitHistorySizeInput() {
        let trimmed = historySizeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            historySizeInput = Self.formatGigabytesInput(runtime.preferences.historyPayloadBytes)
            historySizeMessage = nil
            return
        }
        guard let value = Double(trimmed), value.isFinite, value >= 0.1, value <= 1024 else {
            historySizeMessage = "请输入 0.1 到 1024 之间的数字（单位 GB）。"
            return
        }
        let bytes = min(HistoryDiskBudget.maximumPayloadBytes, max(8 * 1_048_576, Int((value * 1_073_741_824.0).rounded())))
        historySizeMessage = nil
        historySizeInput = Self.formatGigabytesInput(bytes)
        if bytes != runtime.preferences.historyPayloadBytes {
            runtime.updatePreferences { $0.historyPayloadBytes = bytes }
        }
    }

    private static func retentionLabel(_ days: UInt32) -> String {
        switch days {
        case 0: "不限"
        case 365: "最近 1 年"
        default: "最近 \(days) 天"
        }
    }

    private static func byteSizeLabel(_ bytes: Int) -> String {
        if bytes == 0 {
            return "不限"
        }
        if bytes >= 1_073_741_824, bytes % 1_073_741_824 == 0 {
            return "\(bytes / 1_073_741_824) GB"
        }
        if bytes >= 1_048_576, bytes % 1_048_576 == 0 {
            return "\(bytes / 1_048_576) MB"
        }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }

    // MARK: - 关于

    private func documentButton(_ label: String, file: String) -> some View {
        Button(label) {
            guard let url = Bundle.main.resourceURL?.appendingPathComponent(file),
                  FileManager.default.fileExists(atPath: url.path),
                  let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
                if let source = URL(string: "https://github.com/GodD6366/DeskFuse/blob/main/" + file) {
                    NSWorkspace.shared.open(source)
                }
                return
            }
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        }
        .buttonStyle(.df(.secondary, compact: true))
    }

    @ViewBuilder private var about: some View {
        AboutHeaderCard(updates: runtime.updates)
        AboutUpdateSection(runtime: runtime, updates: runtime.updates, openUpdateSheet: openUpdateSheet)

        diagnostics
        if !runtime.preferences.isFeatureEnabled(.microphone), let audioComponents {
            // Keep driver maintenance reachable even when the microphone page is disabled.
            SettingsDisclosure("音频组件", icon: .mic, summary: "安装与维护") {
                AudioComponentsView(model: audioComponents)
            }
        }
        DFSection("许可与隐私", icon: .shield, padding: DFSpace.m) {
            DFSettingRow(title: "MITNC-1.1", detail: "© 2026 GodD6366") {
                HStack(spacing: DFSpace.s) {
                    documentButton("许可", file: "LICENSE")
                    documentButton("第三方声明", file: "THIRD_PARTY_NOTICES.md")
                    documentButton("隐私说明", file: "PRIVACY.md")
                }
            }
        }
    }

    private var diagnostics: some View {
        DFSection("帮助与诊断", icon: .circleHelp, padding: DFSpace.m) {
            DFSettingRow(title: "诊断日志", detail: "按时段导出 ZIP，最多保留 7 天。") {
                HStack(spacing: DFSpace.s) {
                    Button("打开文件夹") { DeskFuseSupport.openLogsFolder() }
                        .buttonStyle(.df(.secondary, compact: true))
                    Button("导出日志…") { DeskFuseSupport.exportDiagnostics() }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
            DFDivider()
            DFSettingRow(title: "反馈问题", detail: "生成最近 30 分钟的诊断包，可自行附在反馈中。") {
                Button("反馈问题…") { DeskFuseSupport.feedback() }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            DFDivider()
            DFSettingRow(title: "数据目录") {
                Button("在访达中打开") { NSWorkspace.shared.open(runtime.directory) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            Text(runtime.directory.path)
                .font(DFType.mono)
                .dfSecondaryText()
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, DFSpace.s)
        }
    }

    private func loadFields() {
        historySizeInput = Self.formatGigabytesInput(runtime.preferences.historyPayloadBytes)
        historySizeMessage = nil
    }

    private func refreshLogin() {
        let status = SMAppService.mainApp.status
        loginEnabled = status == .enabled || status == .requiresApproval
        loginRequiresApproval = status == .requiresApproval
        loginMessage = status == .requiresApproval ? "请在系统登录项设置中允许 DeskFuse。" : nil
    }

    private func setLogin(_ enabled: Bool) {
        guard !loginBusy else { return }
        loginBusy = true
        Task { @MainActor in
            defer { loginBusy = false }
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                refreshLogin()
                DFLog.info("settings", "login enabled=\(loginEnabled) approvalRequired=\(loginRequiresApproval)")
            } catch {
                refreshLogin()
                DFLog.warning("settings", "login update failed requested=\(enabled) type=\(type(of: error))")
                loginMessage = "登录启动未能更新。请从应用程序目录运行，或在系统设置中调整。"
                runtime.recordFailure(error)
            }
        }
    }
}

private struct FileDragStatusRow: View {
    @ObservedObject var model: DevicesModel
    let openInput: () -> Void

    var body: some View {
        DFSettingRow(title: "从访达拖到另一台电脑", detail: ScreenCanvasView.fileDragHint(for: model)) {
            Button("管理键鼠共享", action: openInput)
                .buttonStyle(.df(.secondary, compact: true))
        }
    }
}

struct SettingsDisclosure<Content: View>: View {
    let title: String
    let icon: DFLucideIcon?
    let summary: String?
    let content: Content
    @State private var expanded: Bool

    init(_ title: String, icon: DFLucideIcon? = nil, summary: String? = nil, initiallyExpanded: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.summary = summary
        _expanded = State(initialValue: initiallyExpanded)
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            DisclosureGroup(isExpanded: $expanded) {
                // DisclosureGroup clips its content to a rectangle. Keep the card's
                // shadow inside that boundary so it can fade around all four corners.
                VStack(alignment: .leading, spacing: DFSpace.l) { content }
                    .padding(DFSpace.l)
            } label: {
                HStack(spacing: DFSpace.s) {
                    if let icon {
                        DFIcon(icon, size: 15).dfSecondaryText().accessibilityHidden(true)
                    }
                    Text(title).font(DFType.bodyMedium).fixedSize()
                    Spacer(minLength: DFSpace.s)
                    if let summary {
                        Text(summary).font(DFType.detail).dfSecondaryText()
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minHeight: DFMetrics.cardRowHeight)
                .contentShape(Rectangle())
                // On macOS the native triangle handles its own clicks, not the label.
                .onTapGesture { withMotion(DFMotion.page) { expanded.toggle() } }
            }
            DFDivider()
        }
    }
}

private struct SettingsShortcutRow: View {
    let title: String
    @ObservedObject var registration: NativeHistoryPanelHotKey
    let shortcut: WorkflowHotKey
    let defaultKey: WorkflowHotKey
    @Binding var enabled: Bool
    let unavailable: String?
    let save: (WorkflowHotKey) -> Void
    @State private var editing = false

    var body: some View {
        DFSettingRow(title: title, detail: unavailable) {
            if enabled, unavailable == nil {
                if shortcut != defaultKey {
                    Button("恢复默认") { save(defaultKey) }
                        .buttonStyle(.df(.plain, compact: true))
                }
                Button { editing = true } label: {
                    HStack(spacing: DFSpace.s) {
                        DFShortcutKeycaps(binding: shortcut)
                        DFIcon(.pencil, size: 13).dfSecondaryText()
                    }
                    .padding(.horizontal, DFSpace.xs)
                    .frame(minHeight: DFMetrics.controlHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("录制\(title)，当前为\(shortcut.displayName)")
                .popover(isPresented: $editing) {
                    DFShortcutRecorder(binding: shortcut, startRecording: true) { key in
                        save(key)
                        editing = false
                    }
                    .frame(width: 360)
                    .padding(DFSpace.l)
                }
            }
            Toggle(title, isOn: $enabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(unavailable != nil)
        }
        if enabled, unavailable == nil, let failure = registration.lastFailure {
            Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                .font(DFType.caption).foregroundStyle(DFPalette.danger)
                .padding(.bottom, DFSpace.s)
        }
    }
}

// MARK: - 全局权限总览

private struct PermissionsPage: View {
    @ObservedObject private var coordinator = PermissionCoordinator.shared

    private var snapshot: DeskFusePermissionSnapshot { coordinator.snapshot }

    private var showsRelaunchAssist: Bool {
        if !snapshot.permissionsPendingRelaunch.isEmpty {
            return true
        }
        return DeskFusePermission.allCases.contains {
            $0.mayRequireRelaunch
                && coordinator.attemptedRelaunchSensitive.contains($0)
                && !snapshot.isGranted($0)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            if snapshot.secureInput {
                DFNotice(tone: .warning, title: "系统安全输入已开启",
                         message: "本机不能采集键盘输入。接收其他设备的键鼠时，鼠标仍可正常使用。")
            }

            if showsRelaunchAssist, coordinator.canRelaunchApp() {
                let confirmedNames = snapshot.permissionsPendingRelaunch.map(\.title).joined(separator: "、")
                let confirmed = !confirmedNames.isEmpty
                DFNotice(
                    tone: confirmed ? .accent : .warning,
                    title: confirmed ? "重新打开后生效" : "已允许，但状态还没更新？",
                    message: confirmed
                        ? "你已在系统设置中允许「\(confirmedNames)」。请重新打开 DeskFuse 以使用这些权限。"
                        : "更改输入监控、屏幕录制等权限后，可能需要重新打开 DeskFuse。",
                    actionTitle: "重新打开 DeskFuse",
                    action: { coordinator.relaunchApp() }
                )
            }

            VStack(alignment: .leading, spacing: DFSpace.s) {
                coreHeader
                if let notice = coordinator.lastNotice {
                    Text(notice)
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DFSection(padding: DFSpace.m) {
                    permissionRows(DeskFusePermission.onboardingCore)
                }
            }
            DFSection("按需授权", icon: .lock, padding: DFSpace.m) {
                permissionRows(DeskFusePermission.onboardingOptional)
                DFDivider().padding(.leading, DFMetrics.iconButton + DFSpace.m)
                FinderExtensionPermissionRow(permission: coordinator.finderExtension)
            }
        }
        .onAppear { coordinator.beginLiveObservation() }
        .onDisappear { coordinator.endLiveObservation() }
    }

    private var coreHeader: some View {
        let core = DeskFusePermission.onboardingCore
        let granted = core.filter { snapshot.isGranted($0) }.count
        return HStack(spacing: DFSpace.s) {
            DFSectionLabel("核心权限", icon: .shield)
                .fixedSize()
            Text("已生效 \(granted) / \(core.count)")
                .font(DFType.caption)
                .monospacedDigit()
                .dfSecondaryText()
            Spacer(minLength: DFSpace.s)
            Button("重新检查") { coordinator.refreshLive(probeFreshTCC: true) }
                .buttonStyle(.df(.plain, compact: true))
            Button("打开权限引导") { coordinator.presentOnboarding(manual: true) }
                .buttonStyle(.df(granted < core.count ? .primary : .secondary, compact: true))
        }
    }

    private func permissionRows(_ permissions: [DeskFusePermission]) -> some View {
        ForEach(Array(permissions.enumerated()), id: \.element.id) { index, permission in
            if index > 0 { DFDivider().padding(.leading, DFMetrics.iconButton + DFSpace.m) }
            permissionRow(permission)
        }
    }

    private func permissionRow(_ permission: DeskFusePermission) -> some View {
        let status = snapshot[permission]
        let isGuided = coordinator.guidedPermission == permission
        let isRequesting = coordinator.requestingPermissions.contains(permission)

        return HStack(spacing: DFSpace.m) {
            DFIconTile(icon: permission.icon, tone: isGuided && !status.isGranted ? .accent : .neutral, size: DFMetrics.iconButton)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(permission.title).font(DFType.bodyMedium)
                Text(permission.displaySummary(operatingSystemVersion: coordinator.guideController.operatingSystemVersion))
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            PermissionFlowActionButton(
                permission: permission,
                status: status,
                isGuided: isGuided,
                isRequesting: isRequesting,
                onAuthorize: { coordinator.requestPermission(permission) },
                onRefocus: { coordinator.guideController.reopenCurrentSettingsPane() },
                onRelaunch: coordinator.canRelaunchApp() ? { coordinator.relaunchApp() } : nil
            )
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, DFSpace.s)
        .frame(minHeight: DFMetrics.cardRowHeight)
    }
}

// MARK: - 关于页版本与更新

private struct AboutHeaderCard: View {
    @ObservedObject var updates: NativeUpdateModel

    var body: some View {
        HStack(spacing: DFSpace.m) {
            DeskFuseBrandMark(size: DFMetrics.cardRowHeight)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.s) {
                    Text("DeskFuse").font(DFType.title)
                    DFStatusPill(
                        text: updates.channel.displayTitle,
                        tone: updates.channel == .github ? .accent : .neutral
                    )
                }
                .fixedSize()
                Text("版本 \(updates.currentVersionLabel)")
                    .font(DFType.detail)
                    .monospacedDigit()
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .layoutPriority(1)
            Spacer(minLength: DFSpace.s)
            if DeskFuseSupport.websiteURL != nil || DeskFuseSupport.releasesURL != nil || DeskFuseSupport.issuesURL != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DFSpace.xs) { supportLinks }
                        .buttonStyle(.df(.plain, compact: true))
                        .fixedSize()
                    Menu("支持链接") { supportLinks }
                        .fixedSize()
                }
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    @ViewBuilder private var supportLinks: some View {
        if let url = DeskFuseSupport.websiteURL { Link("官方网站", destination: url) }
        if let url = DeskFuseSupport.releasesURL { Link("发行说明", destination: url) }
        if let url = DeskFuseSupport.issuesURL { Link("已报告的问题", destination: url) }
    }
}

private struct AboutUpdateSection: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var updates: NativeUpdateModel
    var openUpdateSheet: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            if let notice = updates.updatedNotice {
                DFNotice(
                    tone: .success,
                    title: notice,
                    message: "已完成启动自检并保留原有数据与设置。",
                    actionTitle: "知道了",
                    action: { updates.dismissUpdatedNotice() }
                )
            }
            if let recovery = updates.recoveryError {
                DFNotice(
                    tone: .warning,
                    title: "上次更新未完成",
                    message: recovery,
                    actionTitle: "知道了",
                    action: { updates.dismissRecoveryError() }
                )
            }
            if case let .failed(reason) = updates.phase {
                DFNotice(
                    tone: .warning,
                    title: "更新未能完成",
                    message: reason
                )
            }

            DFSection("软件更新", icon: .refreshCw, footer: sectionFooter, padding: DFSpace.m) {
                switch updates.phase {
                case let .downloading(source, received, total):
                    downloadingRow(source: source, received: received, total: total)
                case .waitingForIdle:
                    DFSettingRow(title: "等待空闲后安装", detail: "当前操作结束后，DeskFuse 会自动重启并安装更新。") {
                        Button("取消") { updates.cancelActiveUpdate() }
                            .buttonStyle(.df(.plain, compact: true))
                    }
                case .staging, .launchingHelper:
                    DFSettingRow(
                        title: updates.phase == .staging ? "正在校验安装包签名与完整性…" : "正在退出并启动更新安装器…",
                        detail: "安装后将自动打开新版本。启动自检失败时会恢复到当前版本。"
                    ) {
                        ProgressView().controlSize(.small)
                    }
                case .idle, .checking, .failed:
                    primaryStatusRow
                    if let peer = updates.newerPeerOffer {
                        DFDivider()
                        lanPeerOfferRow(peer)
                    } else if let peer = updates.newerPeerVersion {
                        DFDivider()
                        lanPeerVersionRow(peerID: peer.peerID, info: peer.info)
                    }
                }
            }
            if updates.channel.allowsPeerSharing, !updates.isBusy || updates.phase == .checking {
                peerSharingSection
            }
        }
    }

    private var peerSharingSection: some View {
        DFSection("更新其他设备", icon: .monitor, padding: DFSpace.m) {
            DFToggleRow(
                "自动推送新版本",
                detail: "将本机版本推送给版本较旧的已连接设备安装。仅限更新通道和架构相同的设备。",
                isOn: Binding(
                    get: { runtime.preferences.automaticPeerUpdate },
                    set: { enabled in
                        runtime.updatePreferences { $0.automaticPeerUpdate = enabled }
                    }
                )
            )
            .disabled(!runtime.preferencesLoaded)
            if updates.olderPeerCount > 0 {
                DFDivider()
                DFSettingRow(
                    title: "\(updates.olderPeerCount) 台设备可以更新",
                    detail: "推送本机版本 \(updates.currentVersionLabel)"
                ) {
                    Button("全部推送更新") { _ = updates.pushToAllOlderPeers() }
                        .buttonStyle(.df(.secondary, compact: true))
                        .disabled(updates.isBusy)
                }
            }
        }
    }

    private var sectionFooter: String {
        switch updates.channel {
        case .github:
            return "每 12 小时从 GitHub Releases 检查正式版，连接失败时改用镜像。安装前会校验更新包。"
        case .lan:
            return "同一更新通道的已配对 Mac 可在局域网内互传更新包。安装前会校验签名和 SHA-256。"
        case .manual:
            return "手动安装包不会自动检查或替换，如需升级请下载新版覆盖安装。"
        case .development:
            return "开发版不自动安装更新。如需自动更新，请使用正式版或局域网版。"
        }
    }

    private func downloadingRow(source: String, received: UInt64, total: UInt64) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.m) {
                Text("正在从 \(source) 下载更新…")
                    .font(DFType.bodyMedium)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(total > 0 ? "\(formatBytes(received)) / \(formatBytes(total))" : "已下载 \(formatBytes(received))")
                    .font(DFType.caption)
                    .monospacedDigit()
                    .dfSecondaryText()
                    .fixedSize()
                Button("取消") { updates.cancelActiveUpdate() }
                    .buttonStyle(.df(.plain, compact: true))
                    .fixedSize()
            }
            Group {
                if total > 0 {
                    ProgressView(value: Double(min(received, total)), total: Double(total))
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.linear)
            .accessibilityLabel("更新下载进度")
        }
        .padding(.vertical, DFSpace.s)
    }

    @ViewBuilder
    private func lanPeerOfferRow(_ peer: NativeUpdateModel.PeerUpdateState) -> some View {
        DFSettingRow(
            title: "局域网新版本 \(peer.offer.release.displayLabel)",
            detail: "来自「\(peer.peerName)」 · \(formatBytes(peer.offer.size))"
        ) {
            if updates.canAutoInstall,
               let session = runtime.peerSession(forFingerprint: peer.peerID) {
                Button("从局域网更新") {
                    updates.installFromPeer(peerID: peer.peerID, session: session)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy)
                .fixedSize()
            } else {
                DFStatusPill(text: updates.canAutoInstall ? "等待设备连接" : "需先移入应用程序目录", tone: .warning)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func lanPeerVersionRow(peerID: String, info: PeerUpdateVersion) -> some View {
        let session = runtime.peerSession(forFingerprint: peerID)
        DFSettingRow(
            title: "局域网新版本 \(info.release.displayLabel)",
            detail: updates.pushMessages[peerID] ?? "来自已连接设备「\(updates.peerName(peerID))」"
        ) {
            if !updates.canAutoInstall {
                DFStatusPill(text: "需先移入应用程序目录", tone: .warning)
                    .fixedSize()
            } else if let session, session.canRequestPeerOffer {
                Button(updates.isRequestingUpdate(from: peerID) ? "请求中…" : "从局域网更新") {
                    updates.requestUpdate(fromPeer: peerID, session: session)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy || updates.isRequestingUpdate(from: peerID))
                .fixedSize()
            } else {
                DFStatusPill(text: "请从对方设备推送", tone: .neutral)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var primaryStatusRow: some View {
        if updates.hasNewerGitHubOffer, let offer = updates.githubOffer {
            DFSettingRow(
                title: "发现新版本 \(offer.release.displayLabel)",
                detail: updates.channel == .github
                    ? (updates.canAutoInstall
                        ? "大小 \(formatBytes(offer.size))，校验通过后自动重启更新。"
                        : "请先将 DeskFuse 放入“应用程序”目录以支持自动更新。")
                    : "当前为\(updates.channel.displayTitle)，可在发行说明页查看公开版本。"
            ) {
                HStack(spacing: DFSpace.s) {
                    Button("查看更新内容") { openUpdateSheet() }
                        .buttonStyle(.df(.plain, compact: true))
                    if updates.channel == .github, updates.canAutoInstall {
                        Button("立即更新") { updates.installGitHubUpdate() }
                            .buttonStyle(.df(.primary, compact: true))
                            .disabled(updates.isBusy)
                    } else if let url = URL(string: offer.releasePageURL) {
                        Button("查看版本") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
                .fixedSize()
            }
        } else {
            DFSettingRow(title: statusTitle, detail: statusDetail) {
                if updates.channel != .manual {
                    Button(updates.phase == .checking ? "检查中…" : "检查更新") {
                        Task { await updates.checkForUpdates() }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(updates.isBusy)
                    .fixedSize()
                }
            }
        }
    }

    private var statusTitle: String {
        if let note = updates.statusNote, !note.isEmpty {
            return note
        }
        switch updates.channel {
        case .github: return "自动检查正式版更新"
        case .lan: return "在局域网中检查更新"
        case .manual: return "手动安装更新"
        case .development: return "本地开发版本"
        }
    }

    private var statusDetail: String? {
        if let checked = updates.lastCheckedAt {
            return "上次检查 \(checked.formatted(date: .abbreviated, time: .shortened))"
        }
        return nil
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
