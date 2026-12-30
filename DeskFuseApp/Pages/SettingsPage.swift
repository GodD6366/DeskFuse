import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ServiceManagement
import SwiftUI

struct SettingsPageView: View {
    @ObservedObject var runtime: AppRuntime
    let category: NativeSettingsCategory
    let featureTarget: NativeFeature?
    let audioComponents: AudioComponentsModel?
    var openInputPage: (() -> Void)? = nil
    var openUpdateSheet: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var generalQuery = ""
    @State private var loginEnabled = false
    @State private var loginRequiresApproval = false
    @State private var loginBusy = false
    @State private var loginMessage: String?
    @State private var historySizeInput = ""
    @State private var historySizeMessage: String?
    @FocusState private var historySizeFocused: Bool

    private enum ScrollTarget { case features }

    var body: some View {
        ScrollViewReader { proxy in
            settingsContent(proxy)
        }
    }

    private func settingsContent(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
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
                Group {
                    switch category {
                    case .general: general(proxy)
                    case .permissions: PermissionsPage()
                    case .about: about
                    }
                }
                .id(category)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: category)
            .frame(maxWidth: DFMetrics.formMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.s)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        // A legacy scrollbar would resize the centered form whenever the content
        // crosses the viewport height. Keep the disclosure labels under the pointer.
        .scrollIndicators(.never)
        .background(Color.clear)
        .task {
            loadFields()
            refreshLogin()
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

    // MARK: - 通用

    private enum GroupIndex: String, CaseIterable {
        case appearance = "外观模式 浅色 深色 系统 登录时启动 开机 自动启动 隐藏 Dock 图标 保持唤醒 常亮 睡眠 暂停新配对 附近 隐私"
        case pointer = "键鼠共享 跨屏与指针 跨屏保护 设备切换 键鼠输入 鼠标 指针 指针尾迹 尾迹时长 毫秒 鼠标轨迹 鼠标晃动轨迹 快速晃动 来回晃动 拖尾 全屏防误触 游戏 演示 跨屏阻力 角落保护 边缘 快捷键 临时放行 锁定 跳转 切换 设备 速度 频率 Hz 键盘 交换 Command Control"
        case history = "剪贴板历史 收集 截图 识别 图片 文字 OCR 搜索 容量 大小 保留 天数 自动清理"
        case features = "功能管理 剪贴板同步 键鼠共享 自由接管 文件直拖 文件拖拽 跨屏拖放 远程桌面 远程控制 局域网传输 手机 共享文件 工作流 麦克风 音频"
        case tools = "常用工具 剪贴板浮窗 快捷键 文件暂存区 暂存抽屉 拖放 晃动"
    }

    @ViewBuilder private func general(_ proxy: ScrollViewProxy) -> some View {
        let words = generalQuery.split(whereSeparator: { $0.isWhitespace })
        let groups = GroupIndex.allCases.filter { group in
            words.allSatisfy { group.rawValue.localizedCaseInsensitiveContains(String($0)) }
        }
        DFSearchField(placeholder: "搜索通用设置", text: $generalQuery)
        if groups.isEmpty {
            DFEmptyState(icon: .search, title: "未找到匹配的通用设置", message: "请尝试更短的关键词。",
                         actionTitle: "清除搜索", action: { generalQuery = "" })
        }
        if groups.contains(.appearance) { appearanceSettings }
        VStack(spacing: 0) {
            if groups.contains(.pointer), let devices = runtime.devices {
                PointerSettings(model: devices, controls: devices.pointerControls, searching: !words.isEmpty)
                    .disabled(!runtime.preferencesLoaded)
            }
            if groups.contains(.history) {
                SettingsDisclosure("剪贴板历史", icon: .clipboard, summary: Self.historySummary(runtime.preferences),
                                   initiallyExpanded: !words.isEmpty) { clipboardHistorySection }
            }
            if groups.contains(.features) {
                SettingsDisclosure("功能管理", icon: .sliders, summary: Self.featureSummary(runtime.preferences),
                                   initiallyExpanded: featureTarget != nil || !words.isEmpty) { featureControls }
                    .id(ScrollTarget.features)
                    .onAppear { if featureTarget != nil { proxy.scrollTo(ScrollTarget.features, anchor: .top) } }
            }
        }.id(words.isEmpty)
        if groups.contains(.tools) { tools }
    }

    private var appearanceSettings: some View {
        DFSection("外观与运行", icon: .monitor, padding: DFSpace.m) {
            DFSettingRow(title: "外观模式") {
                DFSegmented(
                    options: NativeAppearanceMode.allCases.map { ($0, $0 == .system ? "跟随系统" : $0.title) },
                    selection: Binding(
                        get: { runtime.preferences.appearance },
                        set: { mode in runtime.updatePreferences { $0.appearance = mode } }
                    )
                )
                .frame(width: 224)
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
            DFDivider()
            DFToggleRow("暂停新配对", detail: "暂停接受附近设备的新配对请求。已配对设备仍可发现和自动重连。", isOn: Binding(
                get: { runtime.preferences.newPairingPaused },
                set: { paused in runtime.updatePreferences { $0.newPairingPaused = paused } }
            ))
            .disabled(!runtime.preferencesLoaded)
            DFDivider()
            KeepAwakeSettingsRow(keepAwake: runtime.keepAwake, canChange: runtime.canChangeKeepAwake,
                                 select: runtime.setKeepAwake)
        }

    }

    private var tools: some View {
        let prefs = runtime.preferences
        let historyKey = prefs.historyPanelHotKey ?? NativeHistoryPanelHotKeyDefaults.binding
        return DFSection("常用工具", icon: .command, padding: DFSpace.m) {
            SettingsShortcutRow(
                title: "剪贴板浮窗快捷键", registration: .shared,
                shortcut: historyKey, defaultKey: NativeHistoryPanelHotKeyDefaults.binding,
                enabled: Binding(get: { prefs.historyPanelHotKeyEnabled }, set: { enabled in
                    runtime.updatePreferences {
                        $0.historyPanelHotKeyEnabled = enabled
                        $0.historyPanelHotKey = historyKey
                    }
                }),
                unavailable: prefs.isFeatureEnabled(.clipboard) ? nil : "剪贴板已关闭，可在功能管理中开启。",
                save: { key in runtime.updatePreferences { $0.historyPanelHotKey = key } }
            )
            DFDivider()
            DFToggleRow("文件暂存抽屉", detail: prefs.isFeatureEnabled(.files)
                        ? "拖住文件或文件夹，快速左右晃动鼠标 3 个来回即可打开。" : "局域网传输已关闭，可在功能管理中开启。", isOn: Binding(
                get: { runtime.preferences.fileShelfEnabled },
                set: { enabled in runtime.updatePreferences { $0.fileShelfEnabled = enabled } }
            ))
            DFDivider()
            SettingsShortcutRow(
                title: "暂存抽屉快捷键", registration: .shelf,
                shortcut: prefs.shelfHotKey ?? NativeHistoryPanelHotKeyDefaults.shelfBinding,
                defaultKey: NativeHistoryPanelHotKeyDefaults.shelfBinding,
                enabled: Binding(get: { prefs.shelfHotKey != nil }, set: { enabled in
                    runtime.updatePreferences { $0.shelfHotKey = enabled ? NativeHistoryPanelHotKeyDefaults.shelfBinding : nil }
                }),
                unavailable: prefs.fileShelfAvailable ? nil : "暂存抽屉未启用",
                save: { key in runtime.updatePreferences { $0.shelfHotKey = key } }
            )
        }
        .disabled(!runtime.preferencesLoaded)
    }

    private var featureControls: some View {
        DFSection(footer: "关闭功能也会停止相关后台任务。关闭剪贴板会同时停止本机记录和跨设备同步。") {
            ForEach(Array(NativeFeature.allCases.enumerated()), id: \.element.id) { index, feature in
                if index > 0 { DFDivider() }
                HStack(spacing: DFSpace.m) {
                    DFIcon(feature.icon, size: 15).dfSecondaryText().frame(width: 20)
                    Text(feature.title).font(DFType.body)
                    if feature == .input {
                        Text("排好屏幕后，可自由接管和跨屏拖动文件")
                            .font(DFType.caption).dfSecondaryText()
                    } else if feature == .workflows {
                        Text("关闭后保留配置，再次开启会恢复已启用的自动规则")
                            .font(DFType.caption).dfSecondaryText()
                    }
                    if feature.isBeta { DFBadge(text: "Beta", tone: .beta) }
                    Spacer(minLength: DFSpace.m)
                    if feature == .input, runtime.preferences.isFeatureEnabled(.input), let openInputPage {
                        Button("管理键鼠共享", action: openInputPage)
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
                .padding(.horizontal, DFSpace.s)
                .frame(minHeight: DFMetrics.rowHeight)
                .background {
                    if feature == featureTarget && !runtime.preferences.isFeatureEnabled(feature) {
                        RoundedRectangle(cornerRadius: DFRadius.row).fill(DFPalette.accent.opacity(DFOpacity.soft))
                    }
                }
            }
        }
        .disabled(!runtime.preferencesLoaded)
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

        DFSection(footer: "保存时间与容量上限同时生效：超出时间或容量上限时，优先清理最久未使用的记录；收藏与列表不受影响。") {
            DFToggleRow("自动识别图片文字",
                        detail: "复制截图或图片后在后台自动建立文字索引，方便直接搜索图中内容。",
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
                            ? "不限制跨设备同步保留期占用的空间，仅受同步过期时间与磁盘可用空间限制。"
                            : "跨设备同步保留期最多占用的空间，超出时优先释放较旧的同步保留。") {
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

        DFSection("许可与隐私", icon: .circleHelp) {
            DFSettingRow(title: "MITNC-1.1", detail: "© 2026 GodD6366") {
                HStack(spacing: DFSpace.s) {
                    documentButton("许可", file: "LICENSE")
                    documentButton("第三方声明", file: "THIRD_PARTY_NOTICES.md")
                    documentButton("隐私说明", file: "PRIVACY.md")
                }
            }
        }

        DFSection("帮助与诊断", icon: .circleHelp) {
            DFSettingRow(title: "反馈问题", detail: "生成最近 30 分钟的诊断包，供你附在反馈中。") {
                Button("反馈问题…") { DeskFuseSupport.feedback() }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            DFDivider()
            DFSettingRow(title: "诊断日志", detail: "最多保留 7 天，自动清理过期日志。可按时段导出 ZIP。") {
                HStack(spacing: DFSpace.s) {
                    Button("打开文件夹") { DeskFuseSupport.openLogsFolder() }
                        .buttonStyle(.df(.secondary, compact: true))
                    Button("导出…") { DeskFuseSupport.exportDiagnostics() }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }

        let showsAudioComponents = !runtime.preferences.isFeatureEnabled(.microphone) && audioComponents != nil
        SettingsDisclosure("故障排查与维护", icon: .settings,
                           summary: showsAudioComponents ? "数据目录 · 音频组件" : "数据目录") {
            DFSection {
                DFSettingRow(title: "数据目录") {
                    Button("在访达中打开") { NSWorkspace.shared.open(runtime.directory) }
                        .buttonStyle(.df(.secondary, compact: true))
                }
                Text(runtime.directory.path)
                    .font(DFType.mono)
                    .dfSecondaryText()
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, DFSpace.m)
            }
            if showsAudioComponents, let audioComponents {
                // The disabled feature page cannot present its normal driver controls.
                AudioComponentsView(model: audioComponents)
            }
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
    @Environment(\.colorScheme) private var scheme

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

            let core = DeskFusePermission.onboardingCore
            let granted = core.filter { snapshot.isGranted($0) }.count
            HStack(spacing: DFSpace.s) {
                DFStatusPill(text: "核心权限已生效 \(granted) / \(core.count)",
                             tone: granted == core.count ? .success : .neutral)
                Spacer(minLength: DFSpace.s)
                Button("重新检查") { coordinator.refreshLive(probeFreshTCC: true) }
                    .buttonStyle(.df(.secondary, compact: true))
                Button("打开权限引导") { coordinator.presentOnboarding(manual: true) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            if let notice = coordinator.lastNotice {
                Text(notice).font(DFType.caption).foregroundStyle(DFPalette.warning)
            }

            if showsRelaunchAssist, coordinator.canRelaunchApp() {
                let confirmedNames = snapshot.permissionsPendingRelaunch.map(\.title).joined(separator: "、")
                let confirmed = !confirmedNames.isEmpty
                DFNotice(
                    tone: confirmed ? .accent : .warning,
                    title: confirmed ? "系统已授予权限，重新打开即可生效" : "已在系统设置中允许但状态尚未更新？",
                    message: confirmed
                        ? "已检测到系统设置中授予了「\(confirmedNames)」，macOS 需重新启动应用进程以激活系统令牌。"
                        : "macOS 对输入监控、录屏等权限有时需要重新打开应用才能立即生效。",
                    actionTitle: "重新打开 DeskFuse",
                    action: { coordinator.relaunchApp() }
                )
            }

            DFSection("核心权限 · 键鼠共享与远程屏幕", icon: .shield, padding: DFSpace.m) {
                permissionRows(core)
            }
            DFSection("按需授权 · Wi-Fi 场景与麦克风", icon: .lock, padding: DFSpace.m) {
                permissionRows(DeskFusePermission.onboardingOptional)
            }
        }
        .onAppear { coordinator.beginLiveObservation() }
        .onDisappear { coordinator.endLiveObservation() }
    }

    private func permissionRows(_ permissions: [DeskFusePermission]) -> some View {
        ForEach(Array(permissions.enumerated()), id: \.element.id) { index, permission in
            if index > 0 { DFDivider() }
            permissionRow(permission)
        }
    }

    private func permissionRow(_ permission: DeskFusePermission) -> some View {
        let status = snapshot[permission]
        let isGuided = coordinator.guidedPermission == permission
        let isRequesting = coordinator.requestingPermissions.contains(permission)
        let optionalPrompt = !permission.isCoreOnboarding && status == .notDetermined
        let tone: DFTone = isGuided && !status.isGranted ? .accent : (optionalPrompt ? .neutral : status.tone)

        return HStack(spacing: DFSpace.m) {
            permissionIcon(status.isGranted ? .checkCircle : permission.icon, tone: tone)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(DFType.bodyMedium)
                Text(permission.displaySummary(operatingSystemVersion: coordinator.guideController.operatingSystemVersion))
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DFSpace.m)
            PermissionFlowActionButton(
                permission: permission,
                status: status,
                isGuided: isGuided,
                isRequesting: isRequesting,
                onAuthorize: { coordinator.requestPermission(permission) },
                onRefocus: { coordinator.guideController.reopenCurrentSettingsPane() },
                onRelaunch: coordinator.canRelaunchApp() ? { coordinator.relaunchApp() } : nil
            )
        }
        .padding(.vertical, DFSpace.xs)
        .frame(minHeight: 48)
    }

    private func permissionIcon(_ icon: DFLucideIcon, tone: DFTone) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .fill(tone.color.opacity(scheme == .dark ? 0.20 : 0.12))
            DFIcon(icon, size: 15, lineWidth: 1.8)
                .foregroundStyle(tone.color)
        }
        .frame(width: 28, height: 28)
    }
}

// MARK: - 关于页版本与更新

private struct AboutHeaderCard: View {
    @ObservedObject var updates: NativeUpdateModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DFSpace.l) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                DFPalette.systemAccent.opacity(scheme == .dark ? 0.18 : 0.10),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 6,
                            endRadius: 36
                        )
                    )
                    .frame(width: 68, height: 68)
                DeskFuseBrandMark(size: 56)
            }
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.s) {
                    Text("DeskFuse").font(DFType.onboardingTitle)
                    DFStatusPill(
                        text: updates.channel.displayTitle,
                        tone: updates.channel == .github ? .accent : .neutral
                    )
                }
                Text("版本 \(updates.currentVersionLabel)")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .textSelection(.enabled)
            }
            Spacer(minLength: DFSpace.s)
            if DeskFuseSupport.websiteURL != nil || DeskFuseSupport.releasesURL != nil || DeskFuseSupport.issuesURL != nil {
                Menu("支持链接") {
                    if let url = DeskFuseSupport.websiteURL { Link("官方网站", destination: url) }
                    if let url = DeskFuseSupport.releasesURL { Link("发行说明", destination: url) }
                    if let url = DeskFuseSupport.issuesURL { Link("已报告的问题", destination: url) }
                }
                .fixedSize()
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard(radius: DFRadius.glassInner)
    }
}

private struct AboutUpdateSection: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var updates: NativeUpdateModel
    var openUpdateSheet: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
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

            DFSection("软件更新", icon: .refreshCw, footer: sectionFooter) {
                if case let .downloading(source, received, total) = updates.phase {
                    downloadingRow(source: source, received: received, total: total)
                } else if updates.phase == .waitingForIdle {
                    DFSettingRow(title: "等待空闲后安装", detail: "当前操作结束后，DeskFuse 会自动重启并安装更新。") {
                        Button("取消") { updates.cancelActiveUpdate() }
                            .buttonStyle(.df(.plain, compact: true))
                    }
                } else if updates.phase == .staging || updates.phase == .launchingHelper {
                    HStack(spacing: DFSpace.m) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(updates.phase == .staging ? "正在校验安装包签名与完整性…" : "正在退出并启动更新安装器…")
                                .font(DFType.body)
                            Text("替换完成后会自动启动新版本；如果启动自检失败，会自动回滚到当前版本。")
                                .font(DFType.tiny)
                                .dfSecondaryText()
                        }
                        Spacer()
                    }
                    .padding(.vertical, DFSpace.s)
                } else {
                    if let peer = updates.newerPeerOffer {
                        lanPeerOfferRow(peer)
                        DFDivider()
                    } else if let peer = updates.newerPeerVersion {
                        lanPeerVersionRow(peerID: peer.peerID, info: peer.info)
                        DFDivider()
                    }
                    primaryStatusRow
                    if updates.channel.allowsPeerSharing {
                        DFDivider()
                        DFToggleRow(
                            "自动更新对端版本",
                            detail: "当本机版本高于已连接的同通道、同架构设备时，自动将当前版本推送给对端安装。",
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
                                title: "\(updates.olderPeerCount) 台已连接设备版本较旧",
                                detail: "可立即推送当前版本 \(updates.currentVersionLabel) 给所有较旧对端。"
                            ) {
                                Button("全部推送更新") {
                                    _ = updates.pushToAllOlderPeers()
                                }
                                .buttonStyle(.df(.secondary, compact: true))
                                .disabled(updates.isBusy)
                            }
                        }
                    }
                }
            }
        }
    }

    private var sectionFooter: String {
        switch updates.channel {
        case .github:
            return "每 12 小时自动从 GitHub Releases 检查正式版本，无法连接时回退独立站点镜像；安装包校验通过后在外部助手中安全替换。"
        case .lan:
            return "局域网内部版在同通道已配对的 Mac 之间比较版本、互传更新包，经过签名与 SHA-256 校验后自动替换。"
        case .manual:
            return "手动安装包不会自动检查或替换，如需升级请下载新版覆盖安装。"
        case .development:
            return "本地开发构建不会自动替换应用；打包正式版或局域网版后支持自动升级。"
        }
    }

    @ViewBuilder
    private func downloadingRow(source: String, received: UInt64, total: UInt64) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                Text("正在从 \(source) 下载更新…")
                    .font(DFType.body)
                Spacer()
                Text("\(formatBytes(received)) / \(formatBytes(total))")
                    .font(DFType.caption)
                    .dfSecondaryText()
                Button("取消") { updates.cancelActiveUpdate() }
                    .buttonStyle(.df(.plain, compact: true))
            }
            ProgressView(value: total > 0 ? Double(received) / Double(total) : 0)
                .progressViewStyle(.linear)
        }
        .padding(.vertical, DFSpace.s)
    }

    @ViewBuilder
    private func lanPeerOfferRow(_ peer: NativeUpdateModel.PeerUpdateState) -> some View {
        DFSettingRow(
            title: "局域网新版本 \(peer.offer.release.displayLabel)",
            detail: "来自已连接设备「\(peer.peerName)」（\(formatBytes(peer.offer.size))）"
        ) {
            if updates.canAutoInstall,
               let session = runtime.peerSession(forFingerprint: peer.peerID) {
                Button("从局域网更新") {
                    updates.installFromPeer(peerID: peer.peerID, session: session)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy)
            } else {
                DFStatusPill(text: "需先移入应用程序目录", tone: .warning)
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
            } else if let session, session.canRequestPeerOffer {
                Button(updates.isRequestingUpdate(from: peerID) ? "请求中…" : "从局域网更新") {
                    updates.requestUpdate(fromPeer: peerID, session: session)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy || updates.isRequestingUpdate(from: peerID))
            } else {
                DFStatusPill(text: "请从对方设备推送", tone: .neutral)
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
                        .buttonStyle(.df(.secondary, compact: true))
                    if updates.channel == .github, updates.canAutoInstall {
                        Button("立即更新") { updates.installGitHubUpdate() }
                            .buttonStyle(.df(.primary, compact: true))
                            .disabled(updates.isBusy)
                    } else if let url = URL(string: offer.releasePageURL) {
                        Button("查看版本") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
            }
        } else {
            DFSettingRow(title: statusTitle, detail: statusDetail) {
                if updates.channel != .manual {
                    Button(updates.phase == .checking ? "检查中…" : "检查更新") {
                        Task { await updates.checkForUpdates() }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(updates.isBusy)
                }
            }
        }
    }

    private var statusTitle: String {
        if let note = updates.statusNote, !note.isEmpty {
            return note
        }
        switch updates.channel {
        case .github: return "GitHub 自动更新已就绪"
        case .lan: return "局域网内部版"
        case .manual: return "手动安装版本"
        case .development: return "本地开发版本"
        }
    }

    private var statusDetail: String? {
        if let checked = updates.lastCheckedAt {
            return "上次检查：\(checked.formatted(date: .omitted, time: .shortened))"
        }
        return nil
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
