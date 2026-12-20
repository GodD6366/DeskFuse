import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

struct MousePageView: View {
    let openPermissions: () -> Void
    @ObservedObject private var profiles: MouseProfilesModel
    @ObservedObject private var hardware: MouseHardwareModel
    @ObservedObject private var inventory: MouseDeviceInventory
    @StateObject private var live = MouseHardwareLiveController()

    @State private var deviceID: String?
    @State private var canvasMode: MousePhotoModel.CanvasMode = .layout
    @State private var selectedAppBundleID: String?
    @State private var saving = false
    @State private var recording: MousePhotoModel.Control?
    @State private var primaryEdit: MouseActionIntent?
    @State private var pendingClear: ScopeClear?
    @State private var appPickerPresented = false
    @State private var wheelPopoverPresented = false
    @State private var activeDockPopover: DockPopover?
    @State private var ioMessage: String?
    @State private var hoveredDockItem: DockPopover?
    @Namespace private var dockViewNS
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 确认弹窗始终对应用户点菜单时看到的配置范围。
    private struct ScopeClear {
        let profileID: UUID?
        let bundleID: String?
        let name: String
        let count: Int
        let removeApp: Bool
    }

    private enum DockPopover: Hashable {
        case feel
        case smartShift
        case deviceInfo
        case sync
    }

    init(model: DevicesModel, openPermissions: @escaping () -> Void = {}) {
        self.openPermissions = openPermissions
        _profiles = ObservedObject(wrappedValue: model.mouseProfilesModel)
        _hardware = ObservedObject(wrappedValue: model.mouseHardware)
        _inventory = ObservedObject(wrappedValue: model.mouseHardware.inventory)
    }

    private var mouse: MouseDeviceOption? {
        inventory.options.first { $0.id == deviceID } ?? inventory.options.first
    }

    private var availableModes: [MousePhotoModel.CanvasMode] {
        MousePhotoModel.availableModes(for: mouse?.model)
    }

    private var effectiveMode: MousePhotoModel.CanvasMode {
        availableModes.contains(canvasMode) ? canvasMode : MousePhotoModel.defaultMode(for: mouse?.model)
    }

    private var editable: Bool {
        profiles.loaded && !profiles.busy && !saving
    }

    private var acceptsMXButtons: Bool {
        mouse?.model == .mxMaster3 && mouse?.address != nil
    }

    private var acceptsG502Buttons: Bool {
        mouse?.model == .g502Lightspeed && mouse?.address != nil
    }

    private var configuredApplications: [MouseApplicationMapping] {
        profiles.selected?.applications ?? []
    }

    private var activeAppInfo: MouseAppResolver.AppChoice? {
        guard let bundleID = selectedAppBundleID else { return nil }
        return MouseAppResolver.displayInfo(for: bundleID)
    }

    private var currentScopeMappingCount: Int {
        if let bundleID = selectedAppBundleID {
            return configuredApplications.first { $0.bundleID == bundleID }?.controls.count ?? 0
        }
        return profiles.selected?.global.count ?? 0
    }

    var body: some View {
        ZStack {
            stageBackground

            VStack(spacing: 0) {
                topOverlayBar
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.top, DFSpace.m)
                    .padding(.bottom, DFSpace.xs)

                if let banner = activeStatusBanner {
                    banner
                        .padding(.horizontal, DFMetrics.pageInset)
                        .padding(.bottom, DFSpace.xs)
                        .transition(.opacity)
                }

                MouseStageCanvas(
                    model: mouse?.model,
                    mode: effectiveMode,
                    title: actionTitle,
                    state: mappingState,
                    isInheritedFromGlobal: isInheritedFromGlobal,
                    liveDPI: live.dpiSetting.map { Int($0.dpi) },
                    liveWheelMode: live.smartShift?.wheelMode,
                    actionEditor: { controls, dismiss in
                        MouseActionPickerPopover(
                            controls: controls,
                            scopeName: activeAppInfo?.name,
                            directMapping: directMapping,
                            globalMapping: globalMapping,
                            state: mappingState,
                            requiresGlobalMXFirst: requiresGlobalMXFirst,
                            allowsDisable: allowsDisable,
                            enabled: editable,
                            save: { control, action in
                                dismiss()
                                save(control, action: action)
                            },
                            record: { control in
                                dismiss()
                                recording = control
                            },
                            switchToGlobal: {
                                dismiss()
                                withMotion(DFMotion.snappy) { selectedAppBundleID = nil }
                            }
                        )
                    },
                    dpiEditor: { _ in
                        if let address = mouse?.address {
                            MouseFeelPopover(
                                address: address,
                                model: mouse?.model,
                                live: live,
                                manager: hardware.manager
                            )
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomFloatingDock
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.bottom, DFSpace.l)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { hardware.startBackground() }
        .task { if !profiles.loaded { await profiles.refresh() } }
        .task(id: mouse?.address) {
            await live.observe(address: mouse?.address, model: mouse?.model, hardware: hardware)
        }
        .onAppear {
            canvasMode = MousePhotoModel.defaultMode(for: mouse?.model)
            profiles.refreshEnvironment()
        }
        .onChange(of: mouse?.id) { _, _ in
            canvasMode = MousePhotoModel.defaultMode(for: mouse?.model)
            activeDockPopover = nil
        }
        .onChange(of: mouse?.model) { _, next in
            if !MousePhotoModel.availableModes(for: next).contains(canvasMode) {
                canvasMode = MousePhotoModel.defaultMode(for: next)
            }
        }
        .onChange(of: configuredApplications.map(\.bundleID)) { _, ids in
            if let current = selectedAppBundleID, !ids.contains(current) {
                selectedAppBundleID = nil
            }
        }
        .alert(
            "修改左键？",
            isPresented: Binding(get: { primaryEdit != nil }, set: { if !$0 { primaryEdit = nil } }),
            presenting: primaryEdit
        ) { action in
            Button("确认修改") { commit(MousePhotoModel.standardControls[0], action: action) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("启用映射后，左键将执行新动作。按住 ⌥ 再点左键，仍可正常点击。")
        }
        .alert(
            pendingClear?.removeApp == true ? "移除应用配置？" : "重置按键？",
            isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
            presenting: pendingClear
        ) { scope in
            Button(scope.removeApp ? "移除" : "重置", role: .destructive) {
                Task {
                    guard editable, profiles.selection == scope.profileID else { return }
                    if scope.removeApp, let bundleID = scope.bundleID {
                        await profiles.removeApplication(bundleID)
                    } else {
                        await profiles.resetScope(bundleID: scope.bundleID)
                        hardware.refreshMXRemap()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { scope in
            if scope.bundleID == nil {
                Text("将清除 \(scope.count) 项全局按键设置，保留各应用的专属设置。")
            } else if scope.removeApp {
                Text("将移除「\(scope.name)」的专属配置，按键改用全局设置。")
            } else {
                Text("将清除「\(scope.name)」的 \(scope.count) 项专属设置，保留应用并沿用全局设置。")
            }
        }
        .sheet(item: $recording) { control in
            MouseShortcutRecordingSheet(
                control: control,
                scopeName: activeAppInfo?.name,
                record: { intent in
                    recording = nil
                    save(control, action: intent)
                },
                cancel: {
                    recording = nil
                }
            )
        }
    }

    // MARK: - Stage Background

    private var stageBackground: some View {
        ZStack {
            DFPalette.glassCanvasWell(scheme)
            DFDotGrid()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Top Overlay Bar (Device Identity + Wheel Popover + App Scope Switcher)

    private var topOverlayBar: some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                deviceIdentityCluster.frame(height: 30)
                HStack(spacing: DFSpace.xs + 2) {
                    Circle().fill(deviceStatusTone.color).frame(width: 6, height: 6)
                    Text(deviceStatusLabel).font(DFType.caption).dfSecondaryText().lineLimit(1)
                }
                .frame(minHeight: 22)
            }
            Spacer(minLength: DFSpace.s)
            VStack(alignment: .trailing, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.s) {
                    wheelPopoverButton
                    appScopeCluster
                    overflowMenuButton
                }
                HStack(spacing: DFSpace.s) {
                    Text(scopeSummary).font(DFType.caption).dfSecondaryText()
                    if selectedAppBundleID != nil {
                        Button("切回全局") {
                            withMotion(DFMotion.snappy) { selectedAppBundleID = nil }
                        }
                        .buttonStyle(.df(.plain, compact: true))
                    }
                }
                .frame(minHeight: 22)
            }
        }
    }

    private var scopeSummary: String {
        guard profiles.loaded else { return "正在读取按键配置…" }
        if selectedAppBundleID != nil {
            return "专属设置 \(currentScopeMappingCount) 项 · 其余按键沿用全局设置"
        }
        if currentScopeMappingCount == 0 { return "点击鼠标图旁的按键标签，设置全局动作" }
        return "全局设置 \(currentScopeMappingCount) 项 · \(configuredApplications.count) 个应用有专属配置"
    }

    private var deviceIdentityCluster: some View {
        HStack(spacing: DFSpace.s) {
            if inventory.options.count > 1 {
                Menu {
                    ForEach(inventory.options) { option in
                        Button {
                            deviceID = option.id
                        } label: {
                            if option.id == mouse?.id {
                                Label(option.name, systemImage: "checkmark")
                            } else {
                                Text(option.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: DFSpace.xs + 2) {
                        DFIcon(.mouse, size: 15)
                            .foregroundStyle(DFPalette.accent)
                        Text(mouse?.name ?? "通用鼠标")
                            .font(DFType.bodyMedium.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 210)
                        DFIcon(.chevronDown, size: 12)
                            .dfSecondaryText()
                    }
                    .padding(.horizontal, DFSpace.s + 3)
                    .frame(height: 30)
                    .background(DFPalette.glassSecondaryButtonFill(scheme), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                    }
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1.5)
                    .contentShape(Capsule())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("切换鼠标设备")
            } else {
                HStack(spacing: DFSpace.xs + 2) {
                    DFIcon(.mouse, size: 15)
                        .foregroundStyle(mouse == nil ? DFPalette.secondaryText(scheme) : DFPalette.accent)
                    Text(mouse?.name ?? "通用鼠标")
                        .font(DFType.bodyMedium.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                }
            }

            if saving {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在保存")
            }
        }
    }

    private var deviceStatusTone: DFTone {
        if hardware.mxRecoveryManifest != nil || hardware.mxRemapError != nil || hardware.g502RemapError != nil { return .warning }
        if mouse == nil { return .neutral }
        if (acceptsMXButtons && hardware.mxRemapActive) || (acceptsG502Buttons && hardware.g502RemapActive) || profiles.standardActive { return .success }
        return .neutral
    }

    private var deviceStatusLabel: String {
        if mouse == nil {
            return "未检测到外接鼠标 · 可编辑标准按键"
        }
        if acceptsMXButtons && hardware.mxRemapActive {
            return "已连接 · 实体键已接管"
        }
        if acceptsG502Buttons && hardware.g502RemapActive {
            return "已连接 · 实体键监听中"
        }
        return profiles.standardActive ? "已连接 · 标准按键映射中" : "已连接"
    }

    private var wheelPopoverButton: some View {
        let active = profiles.reverseWheel || profiles.smoothWheel
        let highlighted = active || wheelPopoverPresented
        return Button {
            wheelPopoverPresented.toggle()
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                DFIcon(.arrowUpDown, size: 12)
                    .foregroundStyle(highlighted ? DFPalette.accent : DFPalette.secondaryText(scheme))
                Text("滚轮")
                    .font(DFType.detail.weight(.medium))
                    .foregroundStyle(highlighted ? Color.primary : DFPalette.secondaryText(scheme))
                DFIcon(.chevronDown, size: 11)
                    .dfSecondaryText()
                    .rotationEffect(.degrees(wheelPopoverPresented ? 180 : 0))
            }
            .padding(.horizontal, DFSpace.s + 3)
            .frame(height: 30)
            .background(
                highlighted ? DFPalette.accentSoft : DFPalette.glassSecondaryButtonFill(scheme),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        highlighted ? DFPalette.systemAccent.opacity(0.38) : DFPalette.glassBlockBorder(scheme),
                        lineWidth: 0.75
                    )
            }
            .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .fixedSize()
        .accessibilityLabel("鼠标滚轮：反转方向与平滑滚动，不影响触控板")
        .popover(isPresented: $wheelPopoverPresented, arrowEdge: .bottom) {
            MouseWheelPopover(profiles: profiles) {
                PermissionCoordinator.shared.ensurePermissions(.mouseRemapping)
            }
        }
    }

    private var appScopeCluster: some View {
        HStack(spacing: DFSpace.xs) {
            Menu {
                Button {
                    withMotion(DFMotion.snappy) { selectedAppBundleID = nil }
                } label: {
                    let count = profiles.selected?.global.count ?? 0
                    let label = count > 0 ? "所有 App（\(count) 项）" : "所有 App"
                    if selectedAppBundleID == nil {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }

                if !configuredApplications.isEmpty {
                    Divider()
                    ForEach(configuredApplications, id: \.bundleID) { app in
                        let info = MouseAppResolver.displayInfo(for: app.bundleID)
                        let label = app.controls.isEmpty ? info.name : "\(info.name)（\(app.controls.count) 项）"
                        Button {
                            withMotion(DFMotion.snappy) { selectedAppBundleID = app.bundleID }
                        } label: {
                            if selectedAppBundleID == app.bundleID {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }

                if let info = activeAppInfo {
                    Divider()
                    Button("移除「\(info.name)」专属配置…", role: .destructive) {
                        requestScopeClear(removeApp: true)
                    }
                    .disabled(!editable)
                }

                Divider()
                Button("添加应用…") {
                    appPickerPresented = true
                }
                .disabled(!editable)
            } label: {
                HStack(spacing: DFSpace.xs + 2) {
                    if let icon = activeAppInfo?.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 15, height: 15)
                    } else {
                        DFIcon(.grid, size: 13)
                            .foregroundStyle(selectedAppBundleID == nil ? DFPalette.secondaryText(scheme) : DFPalette.accent)
                    }
                    Text(activeAppInfo?.name ?? "所有 App")
                        .font(DFType.detail.weight(.medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 155)
                    DFIcon(.chevronDown, size: 11)
                        .dfSecondaryText()
                }
                .padding(.horizontal, DFSpace.s + 3)
                .frame(height: 30)
                .background(
                    selectedAppBundleID == nil ? DFPalette.glassSecondaryButtonFill(scheme) : DFPalette.accentSoft,
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .strokeBorder(
                            selectedAppBundleID == nil
                                ? DFPalette.glassBlockBorder(scheme)
                                : DFPalette.systemAccent.opacity(0.38),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1.5)
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("应用配置范围")
            .accessibilityValue(activeAppInfo?.name ?? "所有 App")

            Button {
                appPickerPresented.toggle()
            } label: {
                DFIcon(.plus, size: 14)
                    .foregroundStyle(Color.primary)
                    .frame(width: 30, height: 30)
                    .background(DFPalette.glassSecondaryButtonFill(scheme), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                    }
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1.5)
                    .contentShape(Circle())
            }
            .buttonStyle(.dfPressScale)
            .disabled(!editable)
            .accessibilityLabel("添加应用专属配置")
            .popover(isPresented: $appPickerPresented, arrowEdge: .bottom) {
                MouseAppPickerPopover(
                    existingBundleIDs: Set(configuredApplications.map(\.bundleID)),
                    onSelect: { bundleID in
                        appPickerPresented = false
                        addAndSelectApplication(bundleID)
                    },
                    onBrowse: {
                        appPickerPresented = false
                        browseForApplication()
                    }
                )
            }
        }
    }

    private func requestScopeClear(removeApp: Bool) {
        pendingClear = ScopeClear(
            profileID: profiles.selection,
            bundleID: selectedAppBundleID,
            name: activeAppInfo?.name ?? "所有 App",
            count: currentScopeMappingCount,
            removeApp: removeApp
        )
    }

    private var overflowMenuButton: some View {
        Menu {
            Button(selectedAppBundleID == nil ? "重置全局按键…" : "重置当前应用按键…", role: .destructive) {
                requestScopeClear(removeApp: false)
            }
            .disabled(!editable || currentScopeMappingCount == 0)

            Button("重新读取配置") {
                Task { await profiles.refresh() }
            }
            .disabled(profiles.busy)

            Divider()

            Button("导出配置…") { exportCurrentProfile() }
                .disabled(profiles.selected == nil)

            Button("导入配置…") { importProfileFromDisk() }
                .disabled(!editable)

            Divider()

            Button("检查输入权限") {
                requestOrOpenMousePermissions()
            }
        } label: {
            DFIcon(.ellipsis, size: 14)
                .foregroundStyle(Color.primary)
                .frame(width: 30, height: 30)
                .background(DFPalette.glassSecondaryButtonFill(scheme), in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1.5)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("更多鼠标选项")
    }

    // MARK: - Transient Inline Banner (Only when Actionable)

    private var activeStatusBanner: AnyView? {
        if let error = profiles.error {
            return AnyView(
                compactFloatingBanner(
                    tone: .warning,
                    text: "鼠标配置未保存：\(error)",
                    actionTitle: "重新读取",
                    action: { Task { await profiles.refresh() } }
                )
            )
        }
        if hardware.mxRecoveryManifest != nil {
            return AnyView(
                compactFloatingBanner(
                    tone: .warning,
                    text: hardware.mxRemapError ?? "鼠标实体扩展键尚未确认恢复原有功能。",
                    actionTitle: "重试恢复",
                    action: { hardware.recoverMXRemap() }
                )
            )
        }
        if profiles.standardEnabled {
            switch profiles.standardState {
            case .missingPermissions:
                return AnyView(
                    compactFloatingBanner(
                        tone: .warning,
                        text: "已配置鼠标改键，需要授予「辅助功能」和「输入监控」权限后生效。",
                        actionTitle: "前往授权",
                        action: { requestOrOpenMousePermissions() }
                    )
                )
            case .secureInputBlocked:
                return AnyView(
                    compactFloatingBanner(
                        tone: .warning,
                        text: "系统安全输入已开启，鼠标改键暂时暂停，退出密码框或安全输入后自动恢复。",
                        actionTitle: nil,
                        action: nil
                    )
                )
            case .tapUnavailable:
                return AnyView(
                    compactFloatingBanner(
                        tone: .warning,
                        text: "鼠标改键监听未能启动，请重新打开 DeskFuse，或在权限页重新检查「辅助功能」和「输入监控」。",
                        actionTitle: "检查权限",
                        action: { requestOrOpenMousePermissions() }
                    )
                )
            case .disabled, .idleNoMappings, .active:
                break
            }
        }
        if let error = hardware.mxRemapError ?? hardware.g502RemapError {
            return AnyView(
                compactFloatingBanner(
                    tone: .warning,
                    text: error,
                    actionTitle: nil,
                    action: nil
                )
            )
        }
        if let ioMessage {
            return AnyView(
                compactFloatingBanner(
                    tone: .accent,
                    text: ioMessage,
                    actionTitle: "知道了",
                    action: { self.ioMessage = nil }
                )
            )
        }
        return nil
    }

    private func compactFloatingBanner(
        tone: DFTone,
        text: String,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        HStack(spacing: DFSpace.s) {
            Circle()
                .fill(tone.color)
                .frame(width: 6.5, height: 6.5)
            Text(text)
                .font(DFType.caption)
                .foregroundStyle(Color.primary)
                .lineLimit(2)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.df(.secondary, compact: true))
            }
        }
        .padding(.leading, DFSpace.m)
        .padding(.trailing, actionTitle == nil ? DFSpace.m : DFSpace.xs + 2)
        .padding(.vertical, DFSpace.xs + 2)
        .dfGlassPill()
    }

    // MARK: - Bottom Floating Capsule Dock (Meso-inspired)

    private var bottomFloatingDock: some View {
        HStack(spacing: DFSpace.xs) {
            if availableModes.count > 1 {
                dockViewSwitcher
                DFVerticalDivider()
                    .frame(height: 18)
                    .padding(.horizontal, DFSpace.xs)
            }

            if let address = mouse?.address,
               live.supportsFeelControls || mouse?.model == .g502Lightspeed {
                dockToolButton(.feel, icon: .sliders, title: "手感") {
                    MouseFeelPopover(
                        address: address,
                        model: mouse?.model,
                        live: live,
                        manager: hardware.manager
                    )
                }
            }

            if let address = mouse?.address,
               live.supportsSmartShift,
               mouse?.model != .g502Lightspeed {
                dockToolButton(
                    .smartShift,
                    icon: .arrowUpDown,
                    title: "SmartShift",
                    accentDot: live.smartShift.map { $0.autoDisengage < 255 ? DFPalette.accent : nil } ?? nil
                ) {
                    MouseSmartShiftPopover(
                        address: address,
                        live: live,
                        manager: hardware.manager
                    )
                }
            }

            dockToolButton(
                .deviceInfo,
                icon: .info,
                title: "设备信息",
                accentDot: (!live.driverConflictNames.isEmpty || hardware.mxRecoveryManifest != nil || hardware.mxRemapError != nil || hardware.g502RemapError != nil)
                    ? DFPalette.warning
                    : nil
            ) {
                MouseDeviceInfoPopover(
                    mouse: mouse,
                    profiles: profiles,
                    hardware: hardware,
                    live: live,
                    openPermissions: {
                        activeDockPopover = nil
                        requestOrOpenMousePermissions()
                    }
                )
            }

            dockToolButton(
                .sync,
                icon: .link,
                title: "同步",
                accentDot: profiles.selectionAcknowledged ? DFPalette.success : nil
            ) {
                MouseSyncPopover(
                    profiles: profiles,
                    onExport: {
                        activeDockPopover = nil
                        exportCurrentProfile()
                    },
                    onImport: {
                        activeDockPopover = nil
                        importProfileFromDisk()
                    }
                )
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 44)
        .dfGlassPill()
    }

    private var dockViewSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(availableModes, id: \.self) { mode in
                let selected = effectiveMode == mode
                let shape = Capsule()
                Button {
                    withMotion(DFMotion.snappy) { canvasMode = mode }
                } label: {
                    Text(mode.title)
                        .font(DFType.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : DFPalette.secondaryText(scheme))
                        .lineLimit(1)
                        .padding(.horizontal, DFSpace.m)
                        .frame(height: 28)
                        .background {
                            if selected {
                                shape
                                    .fill(DFPalette.glassNestedActivePill(scheme))
                                    .overlay {
                                        shape.strokeBorder(DFPalette.glassNestedActiveBorder(scheme), lineWidth: DFMetrics.hairline)
                                    }
                                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1)
                                    .matchedGeometryEffect(id: "mouse-dock-view", in: dockViewNS)
                            }
                        }
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: effectiveMode)
        .padding(3)
        .background(
            DFPalette.glassNestedTrack(scheme),
            in: Capsule()
        )
    }

    private func dockToolButton<PopoverContent: View>(
        _ item: DockPopover,
        icon: DFLucideIcon,
        title: String,
        accentDot: Color? = nil,
        @ViewBuilder popover: @escaping () -> PopoverContent
    ) -> some View {
        let isOpen = activeDockPopover == item
        let isHovered = hoveredDockItem == item
        let shape = Capsule()

        return Button {
            activeDockPopover = isOpen ? nil : item
        } label: {
            HStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    DFIcon(icon, size: 13)
                        .foregroundStyle(isOpen ? DFPalette.accent : DFPalette.secondaryText(scheme))
                    if let accentDot {
                        Circle()
                            .fill(accentDot)
                            .frame(width: 5, height: 5)
                            .offset(x: 2, y: -2)
                    }
                }
                Text(title)
                    .font(DFType.caption.weight(.medium))
                    .foregroundStyle(isOpen ? Color.primary : Color.primary.opacity(0.88))
                    .lineLimit(1)
                Image(systemName: "chevron.up")
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .padding(.horizontal, DFSpace.s + 3)
            .frame(height: 32)
            .background(
                isOpen
                    ? DFPalette.accentSoft
                    : (isHovered ? DFPalette.glassSidebarHover(scheme) : Color.clear),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredDockItem = inside ? item : (hoveredDockItem == item ? nil : hoveredDockItem)
        }
        .popover(
            isPresented: Binding(
                get: { activeDockPopover == item },
                set: { presented in
                    if !presented, activeDockPopover == item { activeDockPopover = nil }
                }
            ),
            arrowEdge: .top
        ) {
            popover()
        }
    }

    // MARK: - Mapping State & Resolution

    private func requestOrOpenMousePermissions() {
        let alreadyGranted = PermissionCoordinator.shared.ensurePermissions(
            .mouseRemapping,
            onGrantedLater: { [weak profiles, weak hardware] in
                profiles?.refreshEnvironment()
                hardware?.refreshMXRemap()
            }
        )
        if alreadyGranted {
            openPermissions()
        }
    }

    private func globalMapping(_ control: MousePhotoModel.Control) -> MouseActionIntent? {
        profiles.selected?.global.first { $0.controlID == control.id }?.action
    }

    private func directMapping(_ control: MousePhotoModel.Control) -> MouseActionIntent? {
        if let bundleID = selectedAppBundleID {
            return configuredApplications
                .first { $0.bundleID == bundleID }?
                .controls
                .first { $0.controlID == control.id }?
                .action
        }
        return globalMapping(control)
    }

    private func effectiveMapping(_ control: MousePhotoModel.Control) -> MouseActionIntent? {
        directMapping(control) ?? (selectedAppBundleID != nil ? globalMapping(control) : nil)
    }

    private func isInheritedFromGlobal(_ control: MousePhotoModel.Control) -> Bool {
        selectedAppBundleID != nil && directMapping(control) == nil && globalMapping(control) != nil
    }

    private func requiresGlobalMXFirst(_ control: MousePhotoModel.Control) -> Bool {
        selectedAppBundleID != nil
            && acceptsMXButtons
            && MXButtonExecution.controls.contains(control.id)
            && globalMapping(control) == nil
    }

    private func allowsDisable(_ control: MousePhotoModel.Control) -> Bool {
        !(acceptsG502Buttons && MXButtonExecution.g502Controls.contains(control.id))
    }

    private func mappingState(_ control: MousePhotoModel.Control) -> MousePhotoModel.MappingState {
        let configuredAction = effectiveMapping(control)
        if acceptsMXButtons, MXButtonExecution.controls.contains(control.id) {
            guard let action = configuredAction else { return .original }
            guard MXButtonExecution.supports(action) else { return .hardwareUnavailable }
            guard globalMapping(control) != nil else { return .disabled }
            guard profiles.standardEnabled else { return .disabled }
            let environment = MacInputEnvironment.cached()
            guard environment.canPost, environment.listenAccess else { return .waitingForInputAccess }
            return hardware.mxRemapActive ? .active : .disabled
        }
        if acceptsG502Buttons, MXButtonExecution.g502Controls.contains(control.id) {
            guard let action = configuredAction else { return .original }
            guard MXButtonExecution.supportsG502(action) else { return .hardwareUnavailable }
            guard profiles.standardEnabled else { return .disabled }
            let environment = MacInputEnvironment.cached()
            guard environment.canPost, environment.listenAccess else { return .waitingForInputAccess }
            return hardware.g502RemapActive ? .active : .disabled
        }
        return control.mappingState(
            configured: configuredAction != nil,
            standardEnabled: profiles.standardEnabled,
            standardActive: profiles.standardActive
        )
    }

    private func actionTitle(_ control: MousePhotoModel.Control) -> String {
        let direct = directMapping(control)
        let effective = effectiveMapping(control)
        let actionName = effective.map(MouseActionCatalog.title)
        switch mappingState(control) {
        case .original:
            return "跟随默认"
        case .active:
            if selectedAppBundleID != nil, direct == nil, let actionName {
                return "跟随默认 · \(actionName)"
            }
            return actionName ?? "跟随默认"
        case .disabled:
            return "\(actionName ?? "已保存") · 未启用"
        case .waitingForInputAccess:
            return "\(actionName ?? "已保存") · 待授权"
        case .hardwareUnavailable:
            return actionName.map { "\($0) · 未生效" } ?? "暂不支持改键"
        }
    }

    // MARK: - Actions & Persistence

    private func save(_ control: MousePhotoModel.Control, action: MouseActionIntent?) {
        if control.id == StandardMouseControl.primaryID, let action, action != .mouseButton(0) {
            primaryEdit = action
        } else {
            commit(control, action: action)
        }
    }

    private func commit(_ control: MousePhotoModel.Control, action: MouseActionIntent?) {
        guard editable, directMapping(control) != action,
              action == nil || mappingState(control).allowsNewMapping else { return }
        let targetScope = selectedAppBundleID
        saving = true
        let profiles = self.profiles
        let hardware = self.hardware
        Task { [profiles, hardware] in
            defer { saving = false }
            await profiles.setButton(control.id, action: action, bundleID: targetScope)
            hardware.refreshMXRemap()
            if action != nil {
                PermissionCoordinator.shared.ensurePermissions(
                    .mouseRemapping,
                    onGrantedLater: { [weak profiles, weak hardware] in
                        profiles?.refreshEnvironment()
                        hardware?.refreshMXRemap()
                    }
                )
            }
        }
    }

    private func addAndSelectApplication(_ bundleID: String) {
        guard editable else { return }
        saving = true
        Task {
            defer { saving = false }
            await profiles.addApplication(bundleID)
            if profiles.selected?.applications.contains(where: { $0.bundleID == bundleID }) == true {
                withMotion(DFMotion.snappy) { selectedAppBundleID = bundleID }
            }
        }
    }

    private func browseForApplication() {
        let panel = NSOpenPanel()
        panel.title = "选择要单独配置鼠标按键的应用"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty else { return }
        addAndSelectApplication(bundleID)
    }

    private func exportCurrentProfile() {
        guard let profile = profiles.selected else { return }
        do {
            let data = try profiles.exportProfile(profile)
            let panel = NSSavePanel()
            panel.title = "导出鼠标按键配置"
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "deskfuse-mouse-profile.json"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
            ioMessage = "配置已导出至 \(url.lastPathComponent)。"
        } catch {
            ioMessage = "导出配置失败：\(error.localizedDescription)"
        }
    }

    private func importProfileFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "导入鼠标按键配置"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let profiles = self.profiles
        let hardware = self.hardware
        Task { [profiles, hardware] in
            do {
                let data = try Data(contentsOf: url)
                let ok = await profiles.importProfile(data)
                if ok {
                    hardware.refreshMXRemap()
                    if profiles.standardEnabled {
                        PermissionCoordinator.shared.ensurePermissions(
                            .mouseRemapping,
                            onGrantedLater: { [weak profiles, weak hardware] in
                                profiles?.refreshEnvironment()
                                hardware?.refreshMXRemap()
                            }
                        )
                        ioMessage = "已导入配置并自动启用改键。"
                    } else {
                        ioMessage = "已导入配置。"
                    }
                }
            } catch {
                ioMessage = "读取配置文件失败：\(error.localizedDescription)"
            }
        }
    }
}
