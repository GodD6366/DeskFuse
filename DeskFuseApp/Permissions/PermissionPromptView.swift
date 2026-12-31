import AppKit
import SwiftUI

// MARK: - Unified Permission Prompt Modal (Onboarding + Contextual In-Flow)

struct PermissionPromptView: View {
    @ObservedObject var coordinator: PermissionCoordinator
    let request: PermissionPromptRequest
    @State private var optionalExpanded = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var snapshot: DeskFusePermissionSnapshot { coordinator.snapshot }

    private var primaryPermissions: [DeskFusePermission] {
        request.requiredPermissions
    }

    private var missingPrimary: [DeskFusePermission] {
        snapshot.missing(in: primaryPermissions)
    }

    private var allPrimaryGranted: Bool {
        missingPrimary.isEmpty
    }

    private var firstMissingPrimary: DeskFusePermission? {
        missingPrimary.first
    }

    private var firstUnresolvedPrimary: DeskFusePermission? {
        missingPrimary.first { !snapshot[$0].isGrantedInSystemSettings }
    }

    private var primaryPendingRelaunch: [DeskFusePermission] {
        primaryPermissions.filter { snapshot[$0] == .grantedPendingRelaunch }
    }

    private var displayedPendingRelaunch: [DeskFusePermission] {
        let displayed = request.isOnboarding
            ? (primaryPermissions + (optionalExpanded ? DeskFusePermission.onboardingOptional : []))
            : primaryPermissions
        return displayed.filter { snapshot[$0] == .grantedPendingRelaunch }
    }

    private var guideOperatingSystemVersion: OperatingSystemVersion {
        coordinator.guideController.operatingSystemVersion
    }

    private var missingGuidedPermissions: [DeskFusePermission] {
        let displayed = request.isOnboarding
            ? (primaryPermissions + (optionalExpanded ? DeskFusePermission.onboardingOptional : []))
            : primaryPermissions
        return displayed.filter {
            $0.supportsFloatingGuide && !snapshot[$0].isGrantedInSystemSettings
        }
    }

    private var showsFloatingGuideTip: Bool {
        !missingGuidedPermissions.isEmpty
    }

    private var usesPickerGuideInTip: Bool {
        missingGuidedPermissions.contains {
            $0.usesPickerGuide(operatingSystemVersion: guideOperatingSystemVersion)
        }
    }

    private var showsRelaunchAssist: Bool {
        if !displayedPendingRelaunch.isEmpty {
            return true
        }
        let displayed = request.isOnboarding
            ? (primaryPermissions + (optionalExpanded ? DeskFusePermission.onboardingOptional : []))
            : primaryPermissions
        return displayed.contains {
            $0.mayRequireRelaunch
                && coordinator.attemptedRelaunchSensitive.contains($0)
                && !snapshot.isGranted($0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.l) {
                    headerView

                    if snapshot.secureInput,
                       primaryPermissions.contains(.accessibility) || primaryPermissions.contains(.inputMonitoring) {
                        DFNotice(
                            tone: .warning,
                            title: "检测到系统安全输入已开启",
                            message: "当前有密码框或安全输入处于焦点中，退出该输入框后键鼠与改键权限即可正常工作。"
                        )
                    }

                    VStack(alignment: .leading, spacing: DFSpace.s) {
                        if request.isOnboarding {
                            HStack(spacing: DFSpace.s) {
                                DFSectionLabel("核心权限", icon: .shield)
                                Spacer()
                                Text("推荐全部开启以获得完整跨设备体验")
                                    .font(DFType.caption)
                                    .dfSecondaryText()
                            }
                        }

                        VStack(spacing: DFSpace.s) {
                            ForEach(primaryPermissions) { permission in
                                PermissionPromptCardRow(
                                    permission: permission,
                                    status: snapshot[permission],
                                    operatingSystemVersion: guideOperatingSystemVersion,
                                    isGuided: coordinator.guidedPermission == permission,
                                    isRequesting: coordinator.requestingPermissions.contains(permission),
                                    isEmphasizedNext: permission == (firstUnresolvedPrimary ?? firstMissingPrimary),
                                    canRelaunch: coordinator.canRelaunchApp(),
                                    onAuthorize: {
                                        coordinator.requestPermission(permission)
                                    },
                                    onRefocusGuide: {
                                        coordinator.guideController.reopenCurrentSettingsPane()
                                    },
                                    onRelaunch: {
                                        coordinator.relaunchApp()
                                    }
                                )
                            }
                        }
                    }

                    if request.isOnboarding {
                        VStack(alignment: .leading, spacing: DFSpace.s) {
                            DFSectionLabel("访达集成（可选）", icon: .folder)
                            FinderExtensionPermissionRow(permission: coordinator.finderExtension)
                                .padding(.horizontal, DFSpace.m)
                                .dfGlassBlock(cornerRadius: DFRadius.card)
                        }
                        optionalPermissionsSection
                    }

                    if showsFloatingGuideTip {
                        floatingGuideTipStrip
                    }

                    if showsRelaunchAssist {
                        relaunchAssistStrip
                    }

                    if let notice = coordinator.lastNotice {
                        DFNotice(tone: .warning, title: "提示", message: notice)
                    }
                }
                .padding(.horizontal, DFSpace.xl)
                .padding(.top, DFSpace.xl)
                .padding(.bottom, DFSpace.l)
            }
            .scrollIndicators(.never)

            DFGlassDivider()
            footerBar
        }
        .frame(
            width: request.isOnboarding ? 560 : 512,
            height: idealHeight
        )
        .background(DFPalette.glassStageFill(scheme))
        .onAppear {
            coordinator.refreshLive(probeFreshTCC: true)
        }
    }

    private var idealHeight: CGFloat {
        if request.isOnboarding {
            var height: CGFloat = 672
            if optionalExpanded { height += 188 }
            if showsRelaunchAssist { height += 68 }
            return min(720, height)
        } else {
            var height: CGFloat = primaryPermissions.count > 1 ? 444 : 362
            if showsRelaunchAssist { height += 68 }
            return min(580, height)
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack(alignment: .top, spacing: DFSpace.m + 2) {
            headerLeadingArtwork

            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.s) {
                    Text(headerTitle)
                        .font(DFType.pageTitle)
                        .foregroundStyle(.primary)
                    Spacer(minLength: DFSpace.xs)
                    progressPill
                }

                Text(headerSubtitle)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }
        }
    }

    @ViewBuilder
    private var headerLeadingArtwork: some View {
        if request.isOnboarding {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (allPrimaryGranted ? DFPalette.success : DFPalette.systemAccent)
                                    .opacity(scheme == .dark ? 0.22 : 0.12),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 30
                        )
                    )
                    .frame(width: 54, height: 54)
                DeskFuseBrandMark(size: 42)
            }
        } else {
            let tint: Color = allPrimaryGranted ? DFPalette.success : DFPalette.systemAccent
            let icon: DFLucideIcon = allPrimaryGranted
                ? .checkCircle
                : (primaryPermissions.count == 1 ? primaryPermissions[0].icon : .shield)
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(tint.opacity(scheme == .dark ? 0.20 : 0.12))
                    .overlay {
                        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                            .strokeBorder(tint.opacity(0.28), lineWidth: 0.75)
                    }
                DFIcon(icon, size: 20, lineWidth: 1.9)
                    .foregroundStyle(tint)
            }
            .frame(width: 44, height: 44)
        }
    }

    private var headerTitle: String {
        switch request.kind {
        case let .onboarding(manual):
            if allPrimaryGranted {
                "系统权限已就绪"
            } else {
                manual ? "系统权限引导" : "完成权限设置"
            }
        case let .contextual(context):
            allPrimaryGranted ? "所需权限已就绪" : context.title
        }
    }

    private var headerSubtitle: String {
        switch request.kind {
        case .onboarding:
            if allPrimaryGranted {
                "核心权限均已允许，现在可以完整体验跨设备键鼠共享、远程屏幕共享、自动粘贴与鼠标按键。"
            } else {
                "新安装 DeskFuse 需要授予以下核心 macOS 权限；Wi-Fi 场景与麦克风会在实际使用时按需申请。"
            }
        case let .contextual(context):
            if allPrimaryGranted {
                "系统权限已生效，可以继续当前操作。"
            } else {
                context.subtitle
            }
        }
    }

    private var progressPill: some View {
        let granted = primaryPermissions.filter { snapshot.isGranted($0) }.count
        let total = primaryPermissions.count
        let label = allPrimaryGranted
            ? "已就绪"
            : "\(granted) / \(total) 已允许"
        return DFStatusPill(text: label, tone: allPrimaryGranted ? .success : .warning)
    }

    // MARK: - Optional Section (Onboarding Only)

    private var optionalPermissionsSection: some View {
        let optionalGranted = DeskFusePermission.onboardingOptional.filter { snapshot.isGranted($0) }.count
        let optionalTotal = DeskFusePermission.onboardingOptional.count
        return VStack(alignment: .leading, spacing: DFSpace.s) {
            Button {
                withMotion(DFMotion.snappy) { optionalExpanded.toggle() }
            } label: {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.chevronRight, size: 12, lineWidth: 2.0)
                        .rotationEffect(.degrees(optionalExpanded ? 90 : 0))
                        .dfSecondaryText()
                    DFIcon(.sparkle, size: 13)
                        .foregroundStyle(DFPalette.accent)
                    Text("按需权限（Wi-Fi 场景、麦克风 · 使用时再申请）")
                        .font(DFType.detail.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(optionalGranted)/\(optionalTotal)")
                        .font(DFType.caption)
                        .monospacedDigit()
                        .dfSecondaryText()
                }
                .padding(.horizontal, DFSpace.m)
                .frame(minHeight: 36)
                .background(DFPalette.glassStagePillFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                }
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            }
            .buttonStyle(.plain)

            if optionalExpanded {
                VStack(spacing: DFSpace.s) {
                    ForEach(DeskFusePermission.onboardingOptional) { permission in
                        PermissionPromptCardRow(
                            permission: permission,
                            status: snapshot[permission],
                            operatingSystemVersion: guideOperatingSystemVersion,
                            isGuided: coordinator.guidedPermission == permission,
                            isRequesting: coordinator.requestingPermissions.contains(permission),
                            isEmphasizedNext: false,
                            canRelaunch: coordinator.canRelaunchApp(),
                            onAuthorize: {
                                coordinator.requestPermission(permission)
                            },
                            onRefocusGuide: {
                                coordinator.guideController.reopenCurrentSettingsPane()
                            },
                            onRelaunch: {
                                coordinator.relaunchApp()
                            }
                        )
                    }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Helpful Strips

    private var floatingGuideTipStrip: some View {
        let pickerMode = usesPickerGuideInTip
        let tipMessage = pickerMode
            ? "点击「前往授权」后，系统设置下方会自动贴靠悬浮引导卡——按引导开启列表开关或点按「+」添加 DeskFuse（支持一键拷贝 App 路径并在选取窗口按 ⇧⌘G 粘贴），授完权会自动返回。"
            : "点击「前往授权」后，系统设置下方会自动贴靠悬浮引导卡——按住 DeskFuse 图标向上拖入权限列表，或直接开启列表中已有开关，授完权会自动返回。"
        return HStack(alignment: .top, spacing: DFSpace.s + 2) {
            DFIcon(pickerMode ? .plusCircle : .arrowUp, size: 14, lineWidth: 2.0)
                .foregroundStyle(DFPalette.systemAccent)
                .padding(.top, 2)
            Text(tipMessage)
                .font(DFType.caption)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DFPalette.accentSoft,
            in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.systemAccent.opacity(0.22), lineWidth: 0.75)
        }
    }

    private var relaunchAssistStrip: some View {
        let confirmedNames = displayedPendingRelaunch.map(\.title).joined(separator: "、")
        let confirmedInTCC = !confirmedNames.isEmpty
        let tint: Color = confirmedInTCC ? DFPalette.systemAccent : DFPalette.warning
        let message = confirmedInTCC
            ? "已检测到系统设置中授予了「\(confirmedNames)」，macOS 需重新打开应用进程才能立即生效。"
            : "已在系统设置中勾选但状态仍未刷新？macOS 对输入监控与录屏权限有时需要重新打开应用生效。"
        return HStack(spacing: DFSpace.m) {
            DFIcon(.refreshCw, size: 14, lineWidth: 1.9)
                .foregroundStyle(tint)
            Text(message)
                .font(DFType.caption)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DFSpace.s)
            if coordinator.canRelaunchApp() {
                Button(confirmedInTCC ? "立即重新打开" : "重新打开 DeskFuse") {
                    coordinator.relaunchApp()
                }
                .buttonStyle(.df(confirmedInTCC ? .primary : .secondary, compact: true))
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tint.opacity(scheme == .dark ? 0.14 : 0.08),
            in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 0.75)
        }
    }

    // MARK: - Footer Action Bar

    private var footerBar: some View {
        HStack(spacing: DFSpace.s) {
            Button {
                coordinator.refreshLive(probeFreshTCC: true)
            } label: {
                HStack(spacing: DFSpace.xs + 1) {
                    DFIcon(.refreshCw, size: 12, lineWidth: 1.9)
                    Text("重新检查")
                }
            }
            .buttonStyle(.dfGlassSecondary(compact: true))

            Spacer(minLength: DFSpace.s)

            if allPrimaryGranted {
                let ctaTitle = request.isOnboarding
                    ? "开始使用 DeskFuse"
                    : (request.context?.continueButtonTitle ?? "完成")
                DFGlassPrimaryActionPill(ctaTitle, icon: .check, keycap: nil) {
                    coordinator.dismissActivePrompt(markOnboardingCompleted: request.isOnboarding)
                }
            } else {
                Button(request.isOnboarding ? "稍后设置" : "稍后再说") {
                    coordinator.dismissActivePrompt(markOnboardingCompleted: request.isOnboarding)
                }
                .buttonStyle(.dfGlassSecondary)

                if let nextPermission = firstUnresolvedPrimary {
                    let buttonLabel = nextPermission.supportsFloatingGuide
                        ? "前往授权「\(nextPermission.title)」"
                        : "授权「\(nextPermission.title)」"
                    DFGlassPrimaryActionPill(
                        buttonLabel,
                        icon: nextPermission.supportsFloatingGuide ? .external : .arrowRight,
                        keycap: nil
                    ) {
                        coordinator.requestPermission(nextPermission)
                    }
                } else if !primaryPendingRelaunch.isEmpty, coordinator.canRelaunchApp() {
                    DFGlassPrimaryActionPill(
                        "重新打开 DeskFuse 生效",
                        icon: .refreshCw,
                        keycap: nil
                    ) {
                        coordinator.relaunchApp()
                    }
                }
            }
        }
        .padding(.horizontal, DFSpace.xl)
        .padding(.vertical, DFSpace.m)
        .background(DFPalette.glassBlockFill(scheme).opacity(0.65))
    }
}

// MARK: - Permission Row Card (Used Inside Modal)

private struct PermissionPromptCardRow: View {
    let permission: DeskFusePermission
    let status: DeskFusePermissionStatus
    var operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    let isGuided: Bool
    let isRequesting: Bool
    let isEmphasizedNext: Bool
    var canRelaunch: Bool = false
    let onAuthorize: () -> Void
    let onRefocusGuide: () -> Void
    var onRelaunch: (() -> Void)? = nil

    @Environment(\.colorScheme) private var scheme

    private var iconTone: DFTone {
        if status.isGranted { return .success }
        if status.needsRelaunchToActivate || isGuided || isEmphasizedNext { return .accent }
        return .warning
    }

    var body: some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control + 2, style: .continuous)
                    .fill(iconTone.color.opacity(scheme == .dark ? 0.20 : 0.12))
                DFIcon(status.isGranted ? .checkCircle : permission.icon, size: 16, lineWidth: 1.9)
                    .foregroundStyle(iconTone.color)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: DFSpace.xs + 2) {
                    Text(permission.title)
                        .font(DFType.bodyMedium.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    ForEach(permission.featureTags, id: \.self) { tag in
                        DFGlassMicroBadge(tag)
                    }
                }

                Text(permission.displaySummary(operatingSystemVersion: operatingSystemVersion))
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingControl
        }
        .padding(.horizontal, DFSpace.m + 2)
        .padding(.vertical, DFSpace.m)
        .dfGlassBlock(cornerRadius: DFRadius.card, selected: isGuided)
    }

    @ViewBuilder
    private var trailingControl: some View {
        if status.isGranted {
            DFStatusPill(text: "已允许", tone: .success)
        } else if status.needsRelaunchToActivate {
            HStack(spacing: DFSpace.xs + 2) {
                DFStatusPill(text: status.pillTitle, tone: .accent)
                if canRelaunch, let onRelaunch {
                    Button("重新打开", action: onRelaunch)
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        } else if isRequesting {
            HStack(spacing: DFSpace.xs + 2) {
                ProgressView()
                    .controlSize(.small)
                Text("请求中…")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
        } else if isGuided {
            let waitingLabel = permission.usesPickerGuide(operatingSystemVersion: operatingSystemVersion)
                ? "等待授权…"
                : "等待拖入…"
            Button(action: onRefocusGuide) {
                HStack(spacing: DFSpace.xs) {
                    DFIcon(.external, size: 11.5)
                    Text(waitingLabel)
                }
            }
            .buttonStyle(.df(.secondary, compact: true))
        } else {
            let needsSystemPrompt = !permission.supportsFloatingGuide && status == .notDetermined
            let title = needsSystemPrompt ? "请求权限" : "前往授权"
            Button(action: onAuthorize) {
                HStack(spacing: DFSpace.xs) {
                    if !needsSystemPrompt {
                        DFIcon(.external, size: 11.5)
                    }
                    Text(title)
                }
            }
            .buttonStyle(.df(isEmphasizedNext ? .primary : .secondary, compact: true))
        }
    }
}

// MARK: - Reusable PermissionFlow Action Button (For Settings / Banners / Feature Gates)

struct PermissionFlowActionButton: View {
    let permission: DeskFusePermission
    let status: DeskFusePermissionStatus
    var isGuided: Bool = false
    var isRequesting: Bool = false
    var emphasized: Bool = false
    var compact: Bool = true
    let onAuthorize: () -> Void
    var onRefocus: (() -> Void)? = nil
    var onRelaunch: (() -> Void)? = nil

    var body: some View {
        if status.isGranted {
            DFStatusPill(text: "已允许", tone: .success)
        } else if status.needsRelaunchToActivate {
            HStack(spacing: DFSpace.s) {
                DFStatusPill(text: status.pillTitle, tone: .accent)
                if let onRelaunch {
                    Button("重新打开", action: onRelaunch)
                        .buttonStyle(.df(.primary, compact: compact))
                }
            }
        } else if isRequesting {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 28, minHeight: 26)
        } else if isGuided {
            Button {
                (onRefocus ?? onAuthorize)()
            } label: {
                HStack(spacing: DFSpace.xs) {
                    DFIcon(.external, size: 11.5)
                    Text("等待授权…")
                }
            }
            .buttonStyle(.df(.secondary, compact: compact))
        } else {
            let needsSystemPrompt = !permission.supportsFloatingGuide && status == .notDetermined
            HStack(spacing: DFSpace.s) {
                if !needsSystemPrompt {
                    DFStatusPill(text: status.pillTitle, tone: .warning)
                }
                Button(action: onAuthorize) {
                    HStack(spacing: DFSpace.xs) {
                        if !needsSystemPrompt {
                            DFIcon(.external, size: 11.5)
                        }
                        Text(needsSystemPrompt ? "请求权限" : "前往授权")
                    }
                }
                .buttonStyle(.df(emphasized ? .primary : .secondary, compact: compact))
            }
        }
    }
}

// MARK: - Standalone Permission Prompt Window (Used When Main Window Is Closed)

@MainActor
final class PermissionPromptWindowController: NSWindowController, NSWindowDelegate {
    private let coordinator: PermissionCoordinator
    private var hostingController: NSHostingController<StandalonePermissionPromptRoot>?
    var didClose: (() -> Void)?

    init(coordinator: PermissionCoordinator) {
        self.coordinator = coordinator
        let root = StandalonePermissionPromptRoot(coordinator: coordinator)
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingController = hosting

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 512, height: 340),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "DeskFuse 系统权限"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.contentViewController = hosting
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("Programmatic permission prompt window")
    }

    func present(appearance: NSAppearance?) {
        window?.appearance = appearance
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        didClose?()
    }
}

private struct StandalonePermissionPromptRoot: View {
    @ObservedObject var coordinator: PermissionCoordinator
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let request = coordinator.standaloneRequest {
                VStack(spacing: 0) {
                    Color.clear.frame(height: DFSpace.m)
                    PermissionPromptView(coordinator: coordinator, request: request)
                }
                .background(DFPalette.glassStageFill(scheme))
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous))
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
    }
}
