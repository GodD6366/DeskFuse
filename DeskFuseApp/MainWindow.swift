import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

enum NativePage: String, CaseIterable, Identifiable {
    case clipboard, input, files, ai, microphone, mouse, remoteControl, workflows, devices, settings

    var id: Self { self }

    /// 兼容旧版偏好中已拆分的 `remoteDesktop` / `remoteApplications` 键。
    static func fromStoredRawValue(_ rawValue: String) -> Self? {
        if let direct = Self(rawValue: rawValue) {
            return direct
        }
        switch rawValue {
        case "remoteDesktop", "remoteApplications":
            return .remoteControl
        default:
            return nil
        }
    }

    var title: String {
        switch self {
        case .clipboard: "剪贴板"
        case .input: "键鼠共享"
        case .files: "局域网传输"
        case .ai: "AI 集成"
        case .microphone: "麦克风共享"
        case .mouse: "鼠标"
        case .remoteControl: "远程控制"
        case .workflows: "工作流"
        case .devices: "设备"
        case .settings: "设置"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .clipboard: .clipboard
        case .input: .keyboard
        case .files: .arrowUpDown
        case .ai: .bot
        case .microphone: .mic
        case .mouse: .mouse
        case .remoteControl: .monitor
        case .workflows: .workflow
        case .devices: .laptop
        case .settings: .settings
        }
    }

    var symbol: String {
        switch self {
        case .clipboard: "doc.on.clipboard"
        case .input: "keyboard"
        case .files: "arrow.up.arrow.down"
        case .ai: "sparkles"
        case .microphone: "mic"
        case .mouse: "computermouse"
        case .remoteControl: "display"
        case .workflows: "point.3.connected.trianglepath.dotted"
        case .devices: "laptopcomputer"
        case .settings: "gearshape"
        }
    }

    var section: String {
        switch self {
        case .clipboard, .input, .remoteControl, .files: "基础"
        case .mouse, .microphone, .workflows, .ai: "扩展"
        case .devices: "配置"
        case .settings: "设置"
        }
    }

    var isBeta: Bool { false }
    var needsDevices: Bool { [.input, .files, .microphone, .mouse, .devices, .remoteControl].contains(self) }
    var usesSplitPanes: Bool { [.clipboard, .workflows].contains(self) }
    /// 主内容区使用实体纯净表面承载阅读与操作，液态玻璃仅用于侧栏外框与顶层悬浮胶囊。
    var usesLiquidGlassStage: Bool { true }

    var feature: NativeFeature? {
        switch self {
        case .clipboard: .clipboard
        case .input: .input
        case .remoteControl: .remoteControl
        case .files: .files
        case .microphone: .microphone
        case .mouse: .mouse
        case .workflows: .workflows
        case .ai, .devices, .settings: nil
        }
    }

    static let primary: [NativePage] = [.clipboard, .input, .remoteControl, .files]
    static let extended: [NativePage] = [.mouse, .microphone, .workflows, .ai]
}

enum NativeSettingsCategory: String, CaseIterable, Identifiable {
    case general, permissions, about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "通用"
        case .permissions: "权限"
        case .about: "关于"
        }
    }

    var symbol: String {
        switch self {
        case .general: "switch.2"
        case .permissions: "lock.shield"
        case .about: "info.circle"
        }
    }
}

@MainActor
final class AutoMigrationBannerState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case migrating
        case v1Running
        case completed(entries: Int, settingsMigrated: Bool)
        case failed(String)
    }

    @Published var phase: Phase = .idle
    var retry: () -> Void = {}
    var skip: () -> Void = {}
    var dismiss: () -> Void = {}

    /// 迁移进行中、旧版未退出或失败等待处理时全局覆盖主界面，避免期间误操作。
    var blocksMainInterface: Bool {
        switch phase {
        case .migrating, .v1Running, .failed:
            true
        case .idle, .completed:
            false
        }
    }
}

@MainActor
final class MainWindowState: ObservableObject {
    struct NavigationLocation: Equatable {
        let page: NativePage
        let settingsCategory: NativeSettingsCategory
    }

    private static let lastPageKey = "df.native.lastPage"
    @Published var page: NativePage {
        didSet {
            if page != .settings { settingsFeatureTarget = nil }
            UserDefaults.standard.set(page.rawValue, forKey: Self.lastPageKey)
            recordNavigationIfNeeded()
        }
    }
    @Published var settingsCategory: NativeSettingsCategory = .general {
        didSet {
            if settingsCategory != .general { settingsFeatureTarget = nil }
            if page == .settings {
                recordNavigationIfNeeded()
            }
        }
    }
    @Published private(set) var settingsFeatureTarget: NativeFeature?

    func openFeatureSettings(_ feature: NativeFeature) {
        settingsCategory = .general
        settingsFeatureTarget = feature
        page = .settings
    }

    @Published var sidebarVisible = true
    @Published private(set) var backStack: [NavigationLocation] = []
    @Published private(set) var forwardStack: [NavigationLocation] = []
    @Published private(set) var devices: DevicesModel?
    @Published var selectedDeviceID = "__local__"
    @Published var helpPresented = false
    @Published var updateSheetPresented = false

    let runtime: AppRuntime
    let history: HistoryModel
    let autoMigration: AutoMigrationBannerState
    var audioComponents: AudioComponentsModel?
    @Published var showAudioSetup = false
    var openMigration: () -> Void = {}
    private var workflowModels: (WorkflowsModel, WorkflowsAutomationModel)?
    private var deviceStarted = false
    private var currentLocation: NavigationLocation
    private var isNavigatingHistory = false

    init(runtime: AppRuntime, autoMigration: AutoMigrationBannerState = AutoMigrationBannerState()) {
        self.runtime = runtime
        self.autoMigration = autoMigration
        self.history = HistoryModel(runtime: runtime)
        let saved = UserDefaults.standard.string(forKey: Self.lastPageKey).flatMap(NativePage.fromStoredRawValue)
        let initialPage = saved ?? .clipboard
        self.currentLocation = NavigationLocation(page: initialPage, settingsCategory: .general)
        self.page = initialPage
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func goBack() {
        guard let target = backStack.popLast() else { return }
        isNavigatingHistory = true
        defer { isNavigatingHistory = false }
        forwardStack.append(currentLocation)
        currentLocation = target
        settingsCategory = target.settingsCategory
        page = target.page
    }

    func goForward() {
        guard let target = forwardStack.popLast() else { return }
        isNavigatingHistory = true
        defer { isNavigatingHistory = false }
        backStack.append(currentLocation)
        currentLocation = target
        settingsCategory = target.settingsCategory
        page = target.page
    }

    private func recordNavigationIfNeeded() {
        guard !isNavigatingHistory else { return }
        let next = NavigationLocation(page: page, settingsCategory: settingsCategory)
        guard next != currentLocation else { return }
        backStack.append(currentLocation)
        if backStack.count > 50 {
            backStack.removeFirst(backStack.count - 50)
        }
        forwardStack.removeAll()
        currentLocation = next
    }

    var workflows: (WorkflowsModel, WorkflowsAutomationModel) {
        if let workflowModels { return workflowModels }
        let created = (WorkflowsModel(runtime: runtime), WorkflowsAutomationModel(runtime: runtime))
        workflowModels = created
        return created
    }

    func startDevices() -> DevicesModel? {
        guard runtime.isReady else { return nil }
        if let devices { return devices }
        let model = runtime.devicesModel()
        devices = model
        guard !deviceStarted else { return model }
        deviceStarted = true
        Task { await model.start() }
        return model
    }

    func release() {
        history.releaseViews()
        if let (model, automation) = workflowModels {
            model.releaseViews()
            automation.releaseViews()
        }
        workflowModels = nil
        devices?.cancelFromWindow()
        devices = nil
        deviceStarted = false
    }
}


@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    let state: MainWindowState
    private var hostingController: NSHostingController<MainShellView>?
    var model: HistoryModel { state.history }
    var didClose: (() -> Void)?

    init(runtime: AppRuntime, autoMigration: AutoMigrationBannerState = AutoMigrationBannerState(),
         legacyCleanup: LegacyCleanupModel = LegacyCleanupModel(),
         permissionCoordinator: PermissionCoordinator = .shared) {
        state = MainWindowState(runtime: runtime, autoMigration: autoMigration)
        let hosting = NSHostingController(rootView: MainShellView(runtime: runtime, state: state, autoMigration: autoMigration,
                                                                 legacyCleanup: legacyCleanup,
                                                                 permissionCoordinator: permissionCoordinator))
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.view.autoresizingMask = [.width, .height]
        self.hostingController = hosting

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: DFMetrics.windowDefault),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "DeskFuse"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.isMovableByWindowBackground = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        if #available(macOS 26.0, *), !DFDeveloper.galleryCapture {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: DFMetrics.windowDefault))
            glass.style = .regular
            glass.cornerRadius = 0
            glass.tintColor = nil
            glass.autoresizingMask = [.width, .height]
            glass.contentView = hosting.view
            window.contentView = glass
        } else {
            window.contentViewController = hosting
        }
        window.setContentSize(DFMetrics.windowDefault)
        window.minSize = DFMetrics.windowMinimum
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("DeskFuseNativeMainV2")
        window.setAccessibilityIdentifier("DeskFuseMain")
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("Programmatic native window") }

    func windowWillClose(_ notification: Notification) {
        state.release()
        didClose?()
    }

    func present(_ page: NativePage? = nil) {
        if let page { state.page = page }
        if page?.needsDevices == true { _ = state.startDevices() }
        window?.appearance = NSApp.appearance
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct MainShellView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    @ObservedObject var autoMigration: AutoMigrationBannerState
    @ObservedObject var legacyCleanup: LegacyCleanupModel
    @ObservedObject var permissionCoordinator: PermissionCoordinator
    @State private var cleanupPresented = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if !state.sidebarVisible {
                    collapsedWindowTopBar
                        .transition(.opacity)
                }
                HStack(spacing: 0) {
                    if state.sidebarVisible {
                        MainSidebar(runtime: runtime, state: state)
                            .frame(width: DFMetrics.sidebarWidth)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    VStack(spacing: 0) {
                        if state.sidebarVisible {
                            DFTopBar(
                                icon: state.page.icon,
                                title: state.page.title,
                                subtitle: state.page == .settings ? state.settingsCategory.title : nil,
                                badge: state.page.isBeta ? "Beta" : nil,
                                showSidebarToggle: false,
                                canGoBack: state.canGoBack,
                                canGoForward: state.canGoForward,
                                onBack: { withMotion(DFMotion.page) { state.goBack() } },
                                onForward: { withMotion(DFMotion.page) { state.goForward() } },
                                trailing: AnyView(pageActions)
                            )
                            if state.page.usesSplitPanes {
                                DFGlassDivider()
                            }
                        }
                        if case .completed = autoMigration.phase {
                            AutoMigrationBannerView(state: autoMigration, openCleanup: { cleanupPresented = true })
                            DFGlassDivider()
                        }
                        ZStack {
                            page
                                .id(state.page)
                                .transition(reduceMotion ? .opacity : .asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.992, anchor: .center)),
                                    removal: .opacity
                                ))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.clear)
                        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: state.page)
                    }
                    .modifier(MainStageSheetChrome(liquidStage: state.page.usesLiquidGlassStage))
                    .padding(.top, state.sidebarVisible ? DFMetrics.shellInset : 0)
                    .padding(.trailing, DFMetrics.shellInset)
                    .padding(.bottom, DFMetrics.shellInset)
                    .padding(.leading, state.sidebarVisible ? 0 : DFMetrics.shellInset)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.snappy, value: state.sidebarVisible)
            .disabled(autoMigration.blocksMainInterface)
            .accessibilityHidden(autoMigration.blocksMainInterface)

            if autoMigration.blocksMainInterface {
                AutoMigrationOverlayView(state: autoMigration)
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .dfGlassWindowChrome()
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: DFMetrics.windowMinimum.width, minHeight: DFMetrics.windowMinimum.height)
        .modifier(PairingRequestAlert(devices: state.devices ?? runtime.devices))
        .sheet(isPresented: $cleanupPresented) { LegacyCleanupView(model: legacyCleanup) }
        .sheet(isPresented: $state.updateSheetPresented) {
            UpdateReleaseSheet(
                runtime: runtime,
                updates: runtime.updates,
                close: { state.updateSheetPresented = false }
            )
        }
        .sheet(item: Binding(
            get: { autoMigration.blocksMainInterface ? nil : permissionCoordinator.inWindowRequest },
            set: { if $0 == nil { permissionCoordinator.dismissActivePrompt(markOnboardingCompleted: false) } }
        )) { request in
            PermissionPromptView(coordinator: permissionCoordinator, request: request)
        }
        .onAppear { legacyCleanup.refreshPresence() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            legacyCleanup.refreshPresence()
        }
    }

    /// 侧栏收起时渲染在主内容卡片上方的通透窗口顶栏：控件垂直居中对齐红黄绿交通灯，
    /// 避免交通灯压在主内容白色圆角卡上，并让剪贴板等分栏页面顶部边界保持平齐。
    private var collapsedWindowTopBar: some View {
        HStack(spacing: DFSpace.s) {
            Button {
                withMotion(DFMotion.snappy) { state.sidebarVisible = true }
            } label: {
                DFIcon(.panelLeft, size: 15, lineWidth: 1.7)
            }
            .buttonStyle(.dfGlassIcon(size: 26))
            .accessibilityLabel("显示侧栏")

            HStack(spacing: 1) {
                Button {
                    withMotion(DFMotion.page) { state.goBack() }
                } label: {
                    DFIcon(.chevronLeft, size: 13.5)
                }
                .buttonStyle(.dfGlassIcon(size: 24))
                .disabled(!state.canGoBack)
                .accessibilityLabel("后退")

                Button {
                    withMotion(DFMotion.page) { state.goForward() }
                } label: {
                    DFIcon(.chevronRight, size: 13.5)
                }
                .buttonStyle(.dfGlassIcon(size: 24))
                .disabled(!state.canGoForward)
                .accessibilityLabel("前进")
            }

            Rectangle()
                .fill(DFPalette.glassDivider(scheme))
                .frame(width: DFMetrics.hairline, height: 13)
                .padding(.horizontal, 2)

            HStack(spacing: DFSpace.xs + 2) {
                DFIcon(state.page.icon, size: 14, lineWidth: 1.8)
                    .foregroundStyle(DFPalette.systemAccent)
                Text(state.page.title)
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.opacity)
                if state.page == .settings {
                    DFIcon(.chevronRight, size: 11)
                        .dfSecondaryText()
                        .opacity(0.6)
                    Menu {
                        ForEach(NativeSettingsCategory.allCases) { category in
                            Button {
                                withMotion(DFMotion.page) { state.settingsCategory = category }
                            } label: {
                                if state.settingsCategory == category {
                                    Label(category.title, systemImage: "checkmark")
                                } else {
                                    Text(category.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: DFSpace.xs) {
                            Text(state.settingsCategory.title).font(DFType.body)
                            Image(systemName: "chevron.down").font(DFType.icon(.micro))
                        }
                        .dfSecondaryText()
                        .frame(minHeight: DFMetrics.iconButton)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("设置分类，当前为\(state.settingsCategory.title)")
                }
                if state.page.isBeta {
                    DFBadge(text: "Beta", tone: .beta)
                }
            }
            .animation(reduceMotion ? nil : DFMotion.page, value: state.page)

            Spacer(minLength: DFSpace.s)

            CollapsedTopBarUpdatePill(updates: runtime.updates, openSheet: { state.updateSheetPresented = true })
            SidebarHealthButton(runtime: runtime, state: state, updates: runtime.updates)
            pageActions
        }
        .padding(.leading, DFMetrics.trafficLightsInset)
        .padding(.trailing, DFMetrics.shellInset + DFSpace.xs)
        .frame(height: 30)
        .padding(.bottom, 6)
        .zIndex(1)
    }

    private var pageActions: some View {
        HStack(spacing: DFSpace.m) {
            if state.page == .clipboard, runtime.preferences.isFeatureEnabled(.clipboard), runtime.isReady {
                let active = runtime.clipboardSyncDeviceCount
                let paused = runtime.clipboardPausedDeviceCount
                HStack(spacing: DFSpace.xs) {
                    Circle().fill(active > 0 ? DFPalette.success : Color.secondary)
                        .frame(width: 7, height: 7)
                    if active > 0 {
                        Text("正在与 \(active) 台设备同步")
                    } else if paused > 0 {
                        Text("已暂停与 \(paused) 台设备同步")
                    } else {
                        Text("暂无可同步设备")
                    }
                }
                .font(DFType.detail)
                .dfSecondaryText()
                .accessibilityElement(children: .combine)
                DFGlassVerticalDivider().frame(height: DFSpace.l)
            }
            topBarOverflowMenu
        }
    }

    private var topBarOverflowMenu: some View {
        Menu {
            if state.page == .clipboard, let devices = runtime.devices, runtime.preferences.isFeatureEnabled(.clipboard) {
                ForEach(devices.sessions, id: \.id) { session in
                    Menu(session.peer.name) {
                        Picker("剪贴板同步", selection: Binding(
                            get: { session.clipboardDirection },
                            set: { session.setClipboardDirection($0) }
                        )) {
                            Text("双向").tag(ClipboardSyncDirection.both)
                            Text("仅发送").tag(ClipboardSyncDirection.sendOnly)
                            Text("仅接收").tag(ClipboardSyncDirection.receiveOnly)
                            Text("关闭").tag(ClipboardSyncDirection.paused)
                        }
                        .pickerStyle(.inline)
                    }
                }
                Divider()
            }
            Button(state.sidebarVisible ? "隐藏侧栏" : "显示侧栏") {
                withMotion(DFMotion.snappy) { state.sidebarVisible.toggle() }
            }
            Divider()
            Button("复制版本与环境信息") {
                Task { await DeskFuseSupport.copyEnvironment(runtime: runtime) }
            }
            Button("反馈问题…") {
                DeskFuseSupport.feedback()
            }
            Button("导出诊断日志…") {
                DeskFuseSupport.exportDiagnostics()
            }
        } label: {
            DFIcon(.ellipsis, size: 15)
                .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.78 : 0.72))
                .frame(width: 28, height: 28)
                .background(DFPalette.glassStageTrackFill(scheme), in: Circle())
                .overlay {
                    Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 28, height: 28)
        .fixedSize()
        .accessibilityLabel("更多操作")
    }

    @ViewBuilder private var page: some View {
        if let feature = state.page.feature, !runtime.preferences.isFeatureEnabled(feature) {
            FeatureDisabledGateView(feature: feature, runtime: runtime) {
                state.openFeatureSettings(feature)
            }
        } else {
            switch state.page {
            case .clipboard:
                ClipboardPageView(runtime: runtime, model: state.history,
                                  openWorkflows: { state.page = .workflows })
            case .ai:
                AIIntegrationPageView(runtime: runtime, model: runtime.aiIntegration)
            case .workflows:
                let (model, automation) = state.workflows
                WorkflowsPageView(runtime: runtime, model: model, automation: automation)
            case .settings:
                SettingsPageView(runtime: runtime, category: state.settingsCategory,
                                 featureTarget: state.settingsFeatureTarget,
                                 audioComponents: state.audioComponents,
                                 openMigration: state.openMigration,
                                 openCleanup: legacyCleanup.hasLegacyFolders ? { cleanupPresented = true } : nil,
                                 openUpdateSheet: { state.updateSheetPresented = true })
            case .input, .files, .microphone, .mouse, .devices, .remoteControl:
                DevicesGate(runtime: runtime, state: state) { devices in
                    let openPermissions: () -> Void = {
                        state.settingsCategory = .permissions
                        state.page = .settings
                    }
                    switch state.page {
                    case .input:
                        InputPageView(model: devices, navigate: { state.page = $0 },
                                      openPermissions: openPermissions)
                    case .files:
                        FilesPageView(model: devices, lanWeb: runtime.lanWeb, navigate: { state.page = $0 })
                    case .microphone:
                        MicrophonePageView(model: devices, navigate: { state.page = $0 },
                                           audioComponents: state.audioComponents,
                                           showAudioSetup: $state.showAudioSetup)
                    case .mouse:
                        MousePageView(model: devices, openPermissions: openPermissions)
                    case .remoteControl:
                        RemoteViewPage(model: devices, selection: $state.selectedDeviceID,
                                       openDevices: { state.page = .devices })
                    default:
                        DevicesPageView(model: devices, selection: $state.selectedDeviceID, openRemote: { state.page = $0 })
                    }
                }
            }
        }
    }
}

private struct DevicesGate<Content: View>: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    @ViewBuilder var content: (DevicesModel) -> Content

    var body: some View {
        if let error = runtime.startupError {
            DFEmptyState(icon: .alert, title: "本机数据未能打开", message: error,
                         actionTitle: "重试", action: { runtime.start() },
                         secondaryTitle: "反馈问题", secondaryAction: { DeskFuseSupport.feedback(error: error) })
        } else if let devices = state.devices {
            content(devices)
        } else {
            VStack(spacing: DFSpace.m) {
                ProgressView().controlSize(.small)
                Text("正在打开本机数据…").font(DFType.detail).dfSecondaryText()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: runtime.isReady) { _ = state.startDevices() }
        }
    }
}

struct PairingRequestAlert: ViewModifier {
    let devices: DevicesModel?

    func body(content: Content) -> some View {
        if let devices { content.modifier(Bound(model: devices)) } else { content }
    }

    private struct Bound: ViewModifier {
        @ObservedObject var model: DevicesModel

        func body(content: Content) -> some View {
            content.alert("配对请求", isPresented: Binding(get: { model.pairingRequest != nil }, set: { _ in }),
                          presenting: model.pairingRequest) { request in
                Button("允许") { model.approvePairing(request) }
                Button("拒绝", role: .cancel) { model.rejectPairing(request) }
            } message: { request in
                Text("“\(request.name)”请求加入设备网络。允许后，同一网络内已配对的设备会自动互联。")
            }
        }
    }
}

// MARK: - 侧栏

private struct MainSidebar: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sidebarNavNamespace
    @Namespace private var settingsCategoryNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DFSpace.xs) {
                Spacer(minLength: 0)
                SidebarHealthButton(runtime: runtime, state: state, updates: runtime.updates)
                Button {
                    withMotion(DFMotion.snappy) { state.sidebarVisible = false }
                } label: {
                    DFIcon(.panelLeft, size: 15, lineWidth: 1.7)
                }
                .buttonStyle(.dfGlassIcon(size: 26))
                .accessibilityLabel("隐藏侧栏")
            }
            .padding(.leading, DFMetrics.trafficLightsInset)
            .padding(.trailing, DFSpace.s + 2)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .zIndex(1)

            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.xxs) {
                    ForEach(NativePage.primary) { pageRow($0) }

                    sectionHeader("扩展")
                    ForEach(NativePage.extended) { pageRow($0) }

                    sectionHeader("配置")
                    pageRow(.devices)
                    settingsSection
                }
                .padding(.horizontal, 10)
                .padding(.top, DFSpace.s)
                .padding(.bottom, DFSpace.s)
                .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.snappy, value: state.page)
            }
            .scrollIndicators(.never)

            SidebarUpdateCard(updates: runtime.updates, openSheet: { state.updateSheetPresented = true })
            SidebarFooter(runtime: runtime, state: state)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(DFType.caption.weight(.medium))
            .foregroundStyle(DFPalette.secondaryText(scheme))
            .padding(.leading, 10)
            .padding(.top, 16)
            .padding(.bottom, 4)
    }

    @ViewBuilder private func pageRow(_ page: NativePage) -> some View {
        let disabled = page.feature.map { !runtime.preferences.isFeatureEnabled($0) } ?? false
        Button {
            withMotion(DFMotion.snappy) { state.page = page }
        } label: {
            if page == .devices, let devices = state.devices {
                DFSidebarRow(title: page.title, icon: page.icon, selected: state.page == page,
                             trailingText: devices.peers.isEmpty ? "未添加" : "\(devices.peers.count) 台",
                             trailingTone: .neutral,
                             selectionNamespace: sidebarNavNamespace)
            } else {
                DFSidebarRow(title: page.title, icon: page.icon, selected: state.page == page,
                             badge: disabled ? nil : (page.isBeta ? "Beta" : nil),
                             trailingText: disabled ? "已关闭" : nil,
                             trailingTone: .neutral,
                             selectionNamespace: sidebarNavNamespace)
            }
        }
        .buttonStyle(.dfPressScale)
        .opacity(disabled && state.page != page ? 0.65 : 1)
        .accessibilityAddTraits(state.page == page ? .isSelected : [])
    }

    @ViewBuilder private var settingsSection: some View {
        Button {
            withMotion(DFMotion.snappy) { state.page = .settings }
        } label: {
            DFSidebarRow(title: "设置", icon: .settings, selected: state.page == .settings,
                         selectionNamespace: sidebarNavNamespace)
        }
        .buttonStyle(.dfPressScale)
        .accessibilityAddTraits(state.page == .settings ? .isSelected : [])

        if state.page == .settings {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(NativeSettingsCategory.allCases) { category in
                    Button {
                        withMotion(DFMotion.snappy) { state.settingsCategory = category }
                    } label: {
                        Text(category.title)
                            .font(state.settingsCategory == category ? DFType.bodyMedium : DFType.body)
                            .foregroundStyle(state.settingsCategory == category ? Color.primary : DFPalette.secondaryText(scheme))
                            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                            .padding(.horizontal, DFSpace.m)
                            .background {
                                if state.settingsCategory == category {
                                    RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                                        .fill(DFPalette.glassSidebarSelection(scheme))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                                                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                                        }
                                        .matchedGeometryEffect(id: "settings-sub-pill", in: settingsCategoryNamespace)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                    }
                    .buttonStyle(.dfPressScale)
                    .accessibilityAddTraits(state.settingsCategory == category ? .isSelected : [])
                }
            }
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(DFPalette.line(scheme))
                    .frame(width: 1)
            }
            .padding(.leading, 10)
            .padding(.top, DFSpace.xs)
            .padding(.bottom, DFSpace.xs)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
        }
    }
}

private struct SidebarFooter: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: DFSpace.s) {
            DeskFuseBrandMark(size: 18)
            Text("DeskFuse")
                .font(DFType.bodyMedium.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
            Menu {
                Picker("外观", selection: Binding(
                    get: { runtime.preferences.appearance },
                    set: { mode in runtime.updatePreferences { $0.appearance = mode } }
                )) {
                    ForEach(NativeAppearanceMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol)
                            .tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                DFIcon(runtime.preferences.appearance.icon, size: 15, lineWidth: 1.7)
                    .dfSecondaryText()
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : DFMotion.snappy, value: runtime.preferences.appearance)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .fixedSize()
            .accessibilityLabel("外观切换")

            Menu {
                Button("反馈问题…") { DeskFuseSupport.feedback() }
                Button("导出诊断日志…") { DeskFuseSupport.exportDiagnostics() }
                Button("复制版本与环境信息") { Task { await DeskFuseSupport.copyEnvironment(runtime: runtime) } }
                Divider()
                if let url = DeskFuseSupport.websiteURL {
                    Button("官方网站") { NSWorkspace.shared.open(url) }
                }
                if let url = DeskFuseSupport.issuesURL {
                    Button("已报告的问题") { NSWorkspace.shared.open(url) }
                }
                if let url = DeskFuseSupport.releasesURL {
                    Button("发行说明") { NSWorkspace.shared.open(url) }
                }
            } label: {
                DFIcon(.circleHelp, size: 15, lineWidth: 1.7)
                    .dfSecondaryText()
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .fixedSize()
            .accessibilityLabel("帮助与反馈")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - 运行状态与帮助

struct HealthIssue: Identifiable {
    let id: String
    let tone: DFTone
    let short: String
    let title: String
    var detail: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
}

private struct SidebarHealthButton: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    @ObservedObject var updates: NativeUpdateModel
    @State private var showing = false
    @State private var devicesRevision = 0

    var body: some View {
        let _ = devicesRevision
        let issues = state.healthIssues
        Button { showing.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                DFIcon(.bell, size: 15, lineWidth: 1.7)
                if let first = issues.first {
                    Circle()
                        .fill(first.tone.color)
                        .frame(width: 6, height: 6)
                        .offset(x: 2, y: -1)
                }
            }
        }
        .buttonStyle(.dfGlassIcon(size: 26))
        .accessibilityLabel(issues.isEmpty ? "运行状态：一切正常" : (issues.count == 1 ? "运行状态：\(issues[0].short)" : "运行状态：\(issues.count) 项需要留意"))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            HealthPopover(runtime: runtime, state: state, issues: issues, close: { showing = false })
        }
        .onReceive(state.devices?.objectWillChange.eraseToAnyPublisher() ?? Empty<Void, Never>().eraseToAnyPublisher()) {
            devicesRevision &+= 1
        }
        .task(id: runtime.isReady) { _ = state.startDevices() }
    }
}

extension MainWindowState {
    var healthIssues: [HealthIssue] {
        var issues: [HealthIssue] = []
        let updates = runtime.updates
        if let error = runtime.startupError {
            issues.append(HealthIssue(id: "runtime", tone: .danger, short: "运行异常", title: "本机数据未能打开",
                                      detail: error, actionTitle: "反馈问题",
                                      action: { DeskFuseSupport.feedback(error: error) }))
        }
        if let error = runtime.preferencesError {
            issues.append(HealthIssue(id: "prefs", tone: .warning, short: "设置未保存", title: "设置没有保存成功",
                                      detail: error))
        }
        if let recovery = updates.recoveryError {
            issues.append(HealthIssue(id: "update-recovery", tone: .warning, short: "更新已回滚",
                                      title: "上次更新未完成，已保留旧版本", detail: recovery,
                                      actionTitle: "查看更新",
                                      action: {
                                          self.settingsCategory = .about
                                          self.page = .settings
                                      }))
        } else if let prompt = updates.activeUpdatePrompt {
            issues.append(HealthIssue(id: "update-available", tone: .accent, short: "有新版本",
                                      title: "发现新版本 \(prompt.versionText)",
                                      detail: prompt.cardHeadline,
                                      actionTitle: "查看更新",
                                      action: {
                                          self.updateSheetPresented = true
                                      }))
        }
        if let devices = runtime.devices {
            if devices.peers.isEmpty {
                issues.append(HealthIssue(id: "no-device", tone: .accent, short: "未连接电脑",
                                          title: "还没有添加其他电脑",
                                          detail: "添加另一台 Mac 后，才能同步剪贴板、共享键鼠和传输文件。",
                                          actionTitle: "添加电脑",
                                          action: { self.page = .devices }))
            }
            for peer in devices.peers {
                guard let session = devices.session(for: peer), session.mainActive,
                      let error = session.inputError ?? session.clipboardError ?? session.transferError ?? session.audioError
                else { continue }
                issues.append(HealthIssue(id: peer.deviceID.fingerprint, tone: .warning,
                                          short: "设备异常", title: "\(peer.name) 遇到问题",
                                          detail: error,
                                          actionTitle: "查看设备", action: { self.showDevice(peer.deviceID.fingerprint) }))
            }
            if let error = devices.discoveryError {
                issues.append(HealthIssue(id: "discovery", tone: .warning, short: "设备发现异常",
                                          title: "无法发现附近设备", detail: error,
                                          actionTitle: "查看设备", action: { self.showDevice() }))
            }
            if let error = devices.inputError {
                issues.append(HealthIssue(id: "input", tone: .warning, short: "键鼠暂不可用",
                                          title: "键鼠共享遇到问题", detail: error,
                                          actionTitle: "查看",
                                          action: { self.page = .input }))
            }
            if let error = devices.connectionError {
                issues.append(HealthIssue(id: "connection", tone: .warning, short: "连接异常",
                                          title: "设备连接遇到问题", detail: error,
                                          actionTitle: "查看",
                                          action: { self.showDevice() }))
            }
        }
        return issues
    }

    private func showDevice(_ id: String = "__local__") {
        selectedDeviceID = id
        page = .devices
    }
}

private struct HealthPopover: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var state: MainWindowState
    let issues: [HealthIssue]
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                Text("运行状态").font(DFType.title)
                Spacer()
                Button { close() } label: { DFIcon(.x, size: 13) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("关闭运行状态")
            }
            if issues.isEmpty {
                Text("当前没有需要处理的问题。").font(DFType.detail).dfSecondaryText()
            } else {
                ForEach(issues) { issue in
                    HStack(alignment: .top, spacing: DFSpace.s) {
                        Circle().fill(issue.tone.color).frame(width: 6, height: 6).padding(.top, 6)
                        VStack(alignment: .leading, spacing: DFSpace.xxs) {
                            Text(issue.title).font(DFType.bodyMedium)
                            if let detail = issue.detail {
                                Text(detail).font(DFType.detail).dfSecondaryText()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: DFSpace.s)
                        if let title = issue.actionTitle, let action = issue.action {
                            Button(title) { action(); close() }
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                    }
                }
            }
            Divider()
            Button("反馈问题…") { DeskFuseSupport.feedback() }.buttonStyle(.dfPlain)
        }
        .padding(DFSpace.l)
        .frame(width: 340)
    }
}

private struct AutoMigrationOverlayView: View {
    @ObservedObject var state: AutoMigrationBannerState
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(scheme == .dark ? 0.36 : 0.14))
                .ignoresSafeArea()

            VStack(spacing: DFSpace.l) {
                DeskFuseBrandMark(size: 52)

                switch state.phase {
                case .migrating:
                    VStack(spacing: DFSpace.s) {
                        Text("正在迁移旧版数据")
                            .font(DFType.pageTitle)
                        Text("正在从旧版 DeskFuse 自动迁入剪贴板历史与设置，原旧版数据完整保留。迁移完成后将自动进入主界面。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: DFSpace.s) {
                        ProgressView().controlSize(.small)
                        Text("迁移期间请勿退出或操作窗口…")
                            .font(DFType.detail)
                            .dfSecondaryText()
                    }
                    .padding(.horizontal, DFSpace.l)
                    .padding(.vertical, DFSpace.s)
                    .dfControlSurface()

                case .v1Running:
                    VStack(spacing: DFSpace.s) {
                        HStack(spacing: DFSpace.s) {
                            DFIcon(.alert, size: 18)
                                .foregroundStyle(DFPalette.warning)
                            Text("请先退出旧版 DeskFuse")
                                .font(DFType.pageTitle)
                        }
                        Text("检测到旧版 DeskFuse 正在运行。请先退出旧版后再点击「重试迁移」，以避免迁入期间产生冲突；原数据不会被修改。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: DFSpace.m) {
                        Button("暂不迁移", action: state.skip)
                            .buttonStyle(.dfSecondary)
                        Button("重试迁移", action: state.retry)
                            .buttonStyle(.dfPrimary)
                    }

                case .failed(let message):
                    VStack(spacing: DFSpace.s) {
                        HStack(spacing: DFSpace.s) {
                            DFIcon(.alert, size: 18)
                                .foregroundStyle(DFPalette.warning)
                            Text("自动迁移未完成")
                                .font(DFType.pageTitle)
                        }
                        Text(message)
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: DFSpace.m) {
                        Button("先进入主界面", action: state.dismiss)
                            .buttonStyle(.dfSecondary)
                        Button("重试迁移", action: state.retry)
                            .buttonStyle(.dfPrimary)
                    }

                case .idle, .completed:
                    EmptyView()
                }
            }
            .padding(DFSpace.xxl)
            .frame(maxWidth: 460)
            .background(DFPalette.surface(scheme), in: RoundedRectangle(cornerRadius: DFRadius.panel, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.panel, style: .continuous)
                    .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
            }
            .shadow(color: DFShadow.hoverColor, radius: 24, y: 10)
            .padding(DFSpace.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .allowsHitTesting(true)
        .accessibilityAddTraits(.isModal)
    }
}

private struct AutoMigrationBannerView: View {
    @ObservedObject var state: AutoMigrationBannerState
    let openCleanup: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DFSpace.s) {
            switch state.phase {
            case .idle:
                EmptyView()
            case .migrating:
                ProgressView().controlSize(.small)
                Text("正在从旧版 DeskFuse 自动迁入剪贴板历史与设置，原数据保留不变…")
                    .font(DFType.detail)
                    .dfSecondaryText()
                Spacer()
            case .v1Running:
                DFIcon(.alert, size: 14)
                    .foregroundStyle(DFPalette.warning)
                Text("检测到旧版 DeskFuse 正在运行，退出旧版后可自动迁入历史与设置。")
                    .font(DFType.detail)
                Spacer()
                Button("重试迁移", action: state.retry)
                    .buttonStyle(.df(.primary, compact: true))
                Button("暂不迁移", action: state.skip)
                    .buttonStyle(.df(.secondary, compact: true))
            case .completed(let entries, let settingsMigrated):
                DFIcon(.checkCircle, size: 14)
                    .foregroundStyle(DFPalette.success)
                Text(completedMessage(entries: entries, settingsMigrated: settingsMigrated))
                    .font(DFType.detail)
                Spacer()
                Button("释放空间", action: openCleanup)
                    .buttonStyle(.df(.primary, compact: true))
                Button("知道了", action: state.dismiss)
                    .buttonStyle(.df(.secondary, compact: true))
            case .failed(let message):
                DFIcon(.alert, size: 14)
                    .foregroundStyle(DFPalette.warning)
                Text("自动迁移未完成：\(message)")
                    .font(DFType.detail)
                    .lineLimit(2)
                Spacer()
                Button("重试", action: state.retry)
                    .buttonStyle(.df(.secondary, compact: true))
                Button("关闭", action: state.dismiss)
                    .buttonStyle(.dfPlain)
            }
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.vertical, DFSpace.s)
        .background(bannerTint)
    }

    private var bannerTint: Color {
        switch state.phase {
        case .idle:
            Color.clear
        case .migrating:
            DFPalette.accent.opacity(scheme == .dark ? 0.14 : 0.08)
        case .v1Running, .failed:
            DFPalette.warning.opacity(scheme == .dark ? 0.14 : 0.08)
        case .completed:
            DFPalette.success.opacity(scheme == .dark ? 0.14 : 0.08)
        }
    }

    private func completedMessage(entries: Int, settingsMigrated: Bool) -> String {
        let countText = String(entries)
        if settingsMigrated {
            return "已自动迁入旧版数据（\(countText) 条剪贴板历史及设置）。"
        }
        return "已自动迁入旧版剪贴板历史（\(countText) 条）。"
    }
}

/// 统一承载主窗口右侧实体内容容器：与左侧玻璃侧栏拉开清晰层次，不透出窗后壁纸或杂乱页面。
private struct MainStageSheetChrome: ViewModifier {
    let liquidStage: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        let fill: Color = if reduceTransparency {
            DFPalette.contentCanvas(scheme)
        } else if liquidStage {
            DFPalette.glassStageFill(scheme)
        } else {
            DFPalette.glassSheetFill(scheme)
        }
        content
            .background(fill)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    DFPalette.line(scheme),
                    lineWidth: DFMetrics.hairline
                )
            }
            .shadow(color: DFShadow.sheetShadowColor(scheme), radius: 6, y: 1.5)
    }
}

