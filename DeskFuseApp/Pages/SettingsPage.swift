import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ServiceManagement
import SwiftUI

struct SettingsPageView: View {
    @ObservedObject var runtime: AppRuntime
    let category: NativeSettingsCategory
    var openAudioComponents: () -> Void = {}
    var openMigration: () -> Void = {}
    var openCleanup: (() -> Void)?
    @ObservedObject private var hotKeyRegistration = NativeHistoryPanelHotKey.shared
    @ObservedObject private var shelfHotKeyRegistration = NativeHistoryPanelHotKey.shelf
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var historyPanelHotKeyEnabled = true
    @State private var historyPanelHotKeyCode: UInt32 = NativeHistoryPanelHotKeyDefaults.binding.keyCode
    @State private var historyPanelHotKeyModifiers: WorkflowHotKeyModifiers = NativeHistoryPanelHotKeyDefaults.binding.modifiers
    @State private var historyPanelHotKeyMessage: String?
    @State private var loginEnabled = false
    @State private var loginRequiresApproval = false
    @State private var loginBusy = false
    @State private var loginMessage: String?
    @State private var historySizeInput = ""
    @State private var historySizeMessage: String?
    @FocusState private var historySizeFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.xl) {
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
                    case .general: general
                    case .permissions: PermissionsPage()
                    case .about: about
                    }
                }
                .id(category)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
            }
            .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: category)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.s)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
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

    @ViewBuilder private var general: some View {
        DFSection("外观", icon: .monitor) {
            DFSettingRow(title: "外观模式", detail: "自动模式下跟随 macOS 系统深色或浅色外观。") {
                DFSegmented(
                    options: NativeAppearanceMode.allCases.map { ($0, $0.title) },
                    selection: Binding(
                        get: { runtime.preferences.appearance },
                        set: { mode in
                            runtime.updatePreferences { $0.appearance = mode }
                        }
                    )
                )
                .frame(width: 210)
            }
        }
        .disabled(!runtime.preferencesLoaded)

        DFSection("功能", icon: .sliders,
                  footer: "这些开关只在这里；关闭后停止相关后台任务，对应页面会显示演示和重新开启入口。") {
            ForEach(Array(NativeFeature.allCases.enumerated()), id: \.element.id) { index, feature in
                if index > 0 { DFDivider() }
                HStack(spacing: DFSpace.m) {
                    DFIcon(feature.icon, size: 15)
                        .dfSecondaryText()
                        .frame(width: 20)
                    HStack(spacing: DFSpace.s) {
                        Text(feature.title)
                            .font(DFType.body)
                        if feature.isBeta {
                            DFBadge(text: "Beta", tone: .beta)
                        }
                    }
                    Spacer(minLength: DFSpace.m)
                    Toggle(feature.title, isOn: Binding(
                        get: { runtime.preferences.isFeatureEnabled(feature) },
                        set: { runtime.setFeature(feature, enabled: $0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(.vertical, DFSpace.xs)
                .frame(minHeight: DFMetrics.rowHeight)
            }
        }
        .disabled(!runtime.preferencesLoaded)

        DFSection("启动", icon: .power) {
            DFToggleRow("登录时启动", detail: loginMessage, isOn: Binding(
                get: { loginEnabled },
                set: { setLogin($0) }
            ))
            .disabled(loginBusy)
            if loginRequiresApproval {
                DFDivider()
                DFSettingRow(title: "系统登录项审批", detail: "macOS 需要你在系统设置中允许 DeskFuse 后台启动。") {
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
            DFDivider()
            DFToggleRow("隐藏 Dock 图标",
                        detail: "隐藏后只保留菜单栏图标；仍可从菜单栏打开主窗口和设置。",
                        isOn: Binding(
                            get: { runtime.preferences.hideDockIcon },
                            set: { hidden in
                                runtime.updatePreferences { $0.hideDockIcon = hidden }
                            }
                        ))
            .disabled(!runtime.preferencesLoaded)
        }

        KeepAwakeSettingsSection(keepAwake: runtime.keepAwake, canChange: runtime.canChangeKeepAwake,
                                 select: runtime.setKeepAwake)

        clipboardHistorySection

        DFSection("剪贴板浮窗快捷键", icon: .command,
                  footer: "点击下方录制框后按下组合键即可更新；如果与其他软件冲突，会在此提示。") {
            DFToggleRow("使用全局快捷键唤出浮窗", isOn: Binding(
                get: { historyPanelHotKeyEnabled },
                set: { enabled in
                    historyPanelHotKeyEnabled = enabled
                    saveHistoryPanelHotKey(enabled: enabled)
                }
            ))
            if historyPanelHotKeyEnabled {
                DFDivider()
                DFShortcutRecorder(
                    binding: currentHistoryPanelHotKey,
                    isDisabled: !runtime.preferencesLoaded
                ) { recorded in
                    historyPanelHotKeyCode = recorded.keyCode
                    historyPanelHotKeyModifiers = recorded.modifiers
                    historyPanelHotKeyMessage = nil
                    saveHistoryPanelHotKey(enabled: historyPanelHotKeyEnabled)
                }
                .padding(.vertical, DFSpace.s)
                HStack(spacing: DFSpace.s) {
                    registrationStatus
                    Spacer()
                    if currentHistoryPanelHotKey != NativeHistoryPanelHotKeyDefaults.binding {
                        Button("恢复默认") {
                            let binding = NativeHistoryPanelHotKeyDefaults.binding
                            historyPanelHotKeyCode = binding.keyCode
                            historyPanelHotKeyModifiers = binding.modifiers
                            historyPanelHotKeyMessage = nil
                            saveHistoryPanelHotKey(enabled: historyPanelHotKeyEnabled)
                        }
                        .buttonStyle(.df(.plain, compact: true))
                    }
                }
                .padding(.bottom, DFSpace.s)
                if let historyPanelHotKeyMessage {
                    Text(historyPanelHotKeyMessage)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.warning)
                        .padding(.bottom, DFSpace.xs)
                }
            }
        }
        .disabled(!runtime.preferencesLoaded)

        DFSection("文件暂存抽屉快捷键", icon: .command) {
            DFToggleRow("使用全局快捷键打开抽屉", isOn: Binding(
                get: { runtime.preferences.shelfHotKey != nil },
                set: { enabled in
                    runtime.updatePreferences { $0.shelfHotKey = enabled ? NativeHistoryPanelHotKeyDefaults.shelfBinding : nil }
                }
            ))
            if let binding = runtime.preferences.shelfHotKey {
                DFDivider()
                DFShortcutRecorder(binding: binding) { recorded in
                    runtime.updatePreferences { $0.shelfHotKey = recorded }
                }
                .padding(.vertical, DFSpace.s)
                if let failure = shelfHotKeyRegistration.lastFailure {
                    Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                        .font(DFType.caption).foregroundStyle(DFPalette.danger)
                        .padding(.bottom, DFSpace.s)
                }
            }
        }
        .disabled(!runtime.preferencesLoaded)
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

        DFSection("剪贴板历史", icon: .clipboard,
                  footer: "保存时间与容量上限同时生效：超出时间或容量上限时，优先清理最久未使用的记录；收藏与列表不受影响。") {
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
            DFSettingRow(title: "自动同步缓冲区",
                         detail: runtime.preferences.clipboardSyncBufferUnlimited
                            ? "不限制跨设备同步保留期占用的空间，仅受同步过期时间与磁盘可用空间限制。"
                            : "跨设备同步保留期最多占用的空间，超出时优先释放较旧的同步保留。") {
                Picker("自动同步缓冲区", selection: Binding(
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

    @ViewBuilder private var registrationStatus: some View {
        if let failure = hotKeyRegistration.lastFailure, historyPanelHotKeyEnabled {
            Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                .font(DFType.caption).foregroundStyle(DFPalette.danger).lineLimit(2)
        } else if historyPanelHotKeyEnabled, hotKeyRegistration.isRegistered {
            DFStatusPill(text: "已启用 \(hotKeyRegistration.activeBinding?.displayName ?? "")", tone: .success)
        } else if let binding = currentHistoryPanelHotKey {
            Text(binding.displayName).font(DFType.keycap).dfSecondaryText()
        }
    }

    // MARK: - 关于

    @ViewBuilder private var about: some View {
        AboutHeaderCard(updates: runtime.updates)
        AboutUpdateSection(runtime: runtime, updates: runtime.updates)

        DFSection("帮助与反馈", icon: .circleHelp) {
            DFSettingRow(title: "反馈问题", detail: "自动生成最近 30 分钟日志的诊断包并在访达中选中，拖入 Issue 即可。") {
                Button("反馈问题…") { DeskFuseSupport.feedback() }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            DFDivider()
            DFSettingRow(title: "诊断日志", detail: "保留近 7 天，不含剪贴板与文件内容。导出包含崩溃报告。") {
                HStack(spacing: DFSpace.s) {
                    Button("打开文件夹") { DeskFuseSupport.openLogsFolder() }
                        .buttonStyle(.df(.secondary, compact: true))
                    Button("导出…") { DeskFuseSupport.exportDiagnostics() }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
            if DeskFuseSupport.websiteURL != nil || DeskFuseSupport.releasesURL != nil || DeskFuseSupport.issuesURL != nil {
                DFDivider()
                DFSettingRow(title: "相关链接") {
                    HStack(spacing: DFSpace.s) {
                        if let url = DeskFuseSupport.websiteURL {
                            Button("官方网站") { NSWorkspace.shared.open(url) }
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                        if let url = DeskFuseSupport.releasesURL {
                            Button("发行说明") { NSWorkspace.shared.open(url) }
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                        if let url = DeskFuseSupport.issuesURL {
                            Button("已报告的问题") { NSWorkspace.shared.open(url) }
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                    }
                }
            }
        }

        DFDisclosure("故障排查与维护", icon: .sliders) {
            VStack(spacing: 0) {
                DFSettingRow(title: "数据目录", detail: runtime.directory.path) {
                    Button("在访达中打开") { NSWorkspace.shared.open(runtime.directory) }
                        .buttonStyle(.df(.secondary, compact: true))
                }
                DFDivider()
                DFSettingRow(title: "虚拟麦克风", detail: "在麦克风共享页安装和维护 DeskFuse Mic。") {
                    Button("前往麦克风共享", action: openAudioComponents)
                        .buttonStyle(.df(.secondary, compact: true))
                }
                DFDivider()
                DFSettingRow(title: "从旧版迁移", detail: "离线导入旧版数据，原数据保留。") {
                    Button("打开迁移…", action: openMigration)
                        .buttonStyle(.df(.secondary, compact: true))
                }
                if let openCleanup {
                    DFDivider()
                    DFSettingRow(title: "旧版数据和日志") {
                        Button("释放空间…", action: openCleanup)
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
                DFDivider()
                DFSettingRow(title: "恢复默认设置", detail: "只重置选项，保留历史、文件和配对记录。") {
                    Button("恢复默认…", role: .destructive) { runtime.resetPreferencesAndRetry() }
                        .buttonStyle(.df(.destructive, compact: true))
                        .disabled(!runtime.canResetPreferences)
                }
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .dfCard()
        }
    }

    // MARK: - 状态同步

    private var currentHistoryPanelHotKey: WorkflowHotKey? {
        try? WorkflowHotKey(keyCode: historyPanelHotKeyCode, modifiers: historyPanelHotKeyModifiers)
    }

    private func saveHistoryPanelHotKey(enabled: Bool) {
        if enabled, currentHistoryPanelHotKey == nil {
            historyPanelHotKeyMessage = "快捷键需要 ⌘、⌥ 或 ⌃ 中的至少一个修饰键。"
            return
        }
        let binding = currentHistoryPanelHotKey ?? NativeHistoryPanelHotKeyDefaults.binding
        var next = runtime.preferences
        next.historyPanelHotKeyEnabled = enabled
        next.historyPanelHotKey = binding
        do {
            runtime.updatePreferences(try next.validated())
            historyPanelHotKeyMessage = nil
        } catch {
            historyPanelHotKeyMessage = "快捷键设置未保存，请检查组合键。"
        }
    }

    private func loadFields() {
        historyPanelHotKeyEnabled = runtime.preferences.historyPanelHotKeyEnabled
        let hotKey = runtime.preferences.historyPanelHotKey ?? NativeHistoryPanelHotKeyDefaults.binding
        historyPanelHotKeyCode = hotKey.keyCode
        historyPanelHotKeyModifiers = hotKey.modifiers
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
            } catch {
                refreshLogin()
                loginMessage = "登录启动未能更新。请从应用程序目录运行，或在系统设置中调整。"
                runtime.recordFailure(error)
            }
        }
    }
}

// MARK: - 全局权限总览

private struct PermissionsPage: View {
    @State private var environment: MacInputEnvironment?
    @State private var microphone = NativeAudioCapture.microphonePermission
    @State private var wifiPermission = NativeWifiEnvironmentObserver.currentPermissionState()
    @State private var wifiObserver = NativeWifiEnvironmentObserver()
    @State private var requestingMicrophone = false
    @State private var settingsError: String?
    @Environment(\.colorScheme) private var scheme

    private var accessibilityAllowed: Bool? {
        guard let environment else { return nil }
        return environment.accessibilityTrusted && environment.postAccess
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.xl) {
            if environment?.secureInput == true {
                DFNotice(tone: .warning, title: "系统安全输入已开启",
                         message: "本机不能采集键盘输入。作为被控端时，DeskFuse 不会因此交还鼠标控制。")
            }

            DFSection("系统权限", icon: .shield,
                      footer: "各功能在缺少对应权限时也会自动提示。修改辅助功能或输入监控后，macOS 可能要求重新打开 DeskFuse。") {
                permissionRow("辅助功能", allowed: accessibilityAllowed,
                              detail: "用于接收对方键鼠和执行粘贴。", pane: "Privacy_Accessibility")
                DFDivider()
                permissionRow("输入监控", allowed: environment?.listenAccess,
                              detail: "用于把本机键鼠发到另一台 Mac、以及响应鼠标按键。", pane: "Privacy_ListenEvent")
                DFDivider()
                wifiRow
                DFDivider()
                microphoneRow
            }

            HStack(spacing: DFSpace.s) {
                Button("重新检查") { refresh() }
                    .buttonStyle(.dfSecondary)
                Spacer()
            }

            if let settingsError {
                Text(settingsError).font(DFType.caption).foregroundStyle(DFPalette.warning)
            }
        }
        .task {
            refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                refresh()
            }
        }
    }

    private var wifiRow: some View {
        HStack(spacing: DFSpace.m) {
            permissionIcon(wifiPermission.isGranted ? .checkCircle : .wifi,
                           tone: wifiPermission.isGranted ? .success : .warning)
            VStack(alignment: .leading, spacing: 1) {
                Text("定位服务（Wi-Fi 名称）").font(DFType.body)
                Text("仅用于读取当前 Wi-Fi 名称以按网络记住主控与屏幕排布，不收集地理位置。")
                    .font(DFType.tiny).dfSecondaryText()
            }
            Spacer()
            if wifiPermission.isGranted {
                DFStatusPill(text: "已允许", tone: .success)
            } else if wifiPermission == .notDetermined {
                Button("请求权限") {
                    if !wifiObserver.authorize() {
                        settingsError = "系统设置未能打开，请手动进入“隐私与安全性 → 定位服务”检查权限。"
                    }
                    wifiPermission = NativeWifiEnvironmentObserver.currentPermissionState()
                }
                .buttonStyle(.df(.secondary, compact: true))
            } else {
                HStack(spacing: DFSpace.s) {
                    DFStatusPill(text: wifiPermission.label, tone: .warning)
                    Button("打开系统设置") { openPane("Privacy_LocationServices") }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .frame(minHeight: 46)
    }

    private var microphoneRow: some View {
        HStack(spacing: DFSpace.m) {
            permissionIcon(microphone == .authorized ? .checkCircle : .micOff,
                           tone: microphone == .authorized ? .success : .warning)
            VStack(alignment: .leading, spacing: 1) {
                Text("麦克风").font(DFType.body)
                Text(microphoneDetail).font(DFType.tiny).dfSecondaryText()
            }
            Spacer()
            if microphone == .authorized {
                DFStatusPill(text: "已允许", tone: .success)
            } else if microphone == .notDetermined {
                Button("请求权限") {
                    requestingMicrophone = true
                    Task { @MainActor in
                        microphone = await NativeAudioCapture.requestMicrophonePermission()
                        requestingMicrophone = false
                    }
                }
                .buttonStyle(.df(.secondary, compact: true))
                .disabled(requestingMicrophone)
            } else {
                HStack(spacing: DFSpace.s) {
                    DFStatusPill(text: "未允许", tone: .warning)
                    Button("打开系统设置") { openPane("Privacy_Microphone") }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .frame(minHeight: 46)
    }

    private var microphoneDetail: String {
        switch microphone {
        case .authorized: "用于把本机麦克风声音分享给另一台 Mac。"
        case .notDetermined: "分享本机麦克风前需要系统授权。"
        case .denied: "已拒绝，请在系统设置中允许。"
        case .restricted: "当前系统策略限制麦克风访问。"
        }
    }

    private func permissionRow(_ title: String, allowed: Bool?, detail: String, pane: String) -> some View {
        HStack(spacing: DFSpace.m) {
            permissionIcon(allowed == true ? .checkCircle : .shield,
                           tone: allowed == true ? .success : (allowed == nil ? .neutral : .warning))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(DFType.body)
                Text(detail).font(DFType.tiny).dfSecondaryText()
            }
            Spacer()
            if allowed == true {
                DFStatusPill(text: "已允许", tone: .success)
            } else {
                HStack(spacing: DFSpace.s) {
                    DFStatusPill(text: allowed == nil ? "检查中" : "未允许", tone: allowed == nil ? .neutral : .warning)
                    Button("打开系统设置") { openPane(pane) }
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .frame(minHeight: 46)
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

    private func refresh() {
        environment = MacInputEnvironment.current()
        microphone = NativeAudioCapture.microphonePermission
        wifiPermission = NativeWifiEnvironmentObserver.currentPermissionState()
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
            }
            Spacer()
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard(radius: DFRadius.glassInner)
    }
}

private struct AboutUpdateSection: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var updates: NativeUpdateModel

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
                }
            }
        }
    }

    private var sectionFooter: String {
        switch updates.channel {
        case .github:
            return "优先从 GitHub Releases 检查正式版本，无法连接时回退独立站点镜像；安装包校验通过后在外部助手中安全替换。"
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

    private var statusDetail: String {
        if let checked = updates.lastCheckedAt {
            return "上次检查：\(checked.formatted(date: .omitted, time: .shortened))"
        }
        return "当前版本 \(updates.currentVersionLabel)"
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
