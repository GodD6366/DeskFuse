import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ImageIO
import SwiftUI

struct InputPageView: View {
    @ObservedObject var model: DevicesModel
    let navigate: (NativePage) -> Void
    var openPermissions: () -> Void = {}
    @State private var copiedInputError: String?
    @State private var showAddScreenPopover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.canConfigureInputLayout {
                controllerView
            } else {
                receiverOrWaitingView
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.settle, value: model.canConfigureInputLayout)
        .background(Color.clear)
        .onAppear { model.autoEnableCrossingIfReady() }
        .onChange(of: model.screenInputAvailable) { _, _ in model.autoEnableCrossingIfReady() }
        .onChange(of: model.canConfigureInputLayout) { _, canConfigure in
            if canConfigure {
                model.autoEnableCrossingIfReady()
            }
        }
    }

    private var controllerView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                header
                InputMissingPermissionBanner(openPermissions: openPermissions)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                ScreenCanvasView(
                    model: model,
                    session: model.primaryScreenSession,
                    navigate: navigate,
                    onAddScreen: { showAddScreenPopover = true }
                )
                // Below the canvas so a transient error never shifts the layout above it.
                if let error = model.inputError ?? model.onlineIncludedScreenSessions.compactMap(\.inputError).first {
                    inputErrorBanner(error)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if !model.onlineIncludedScreenSessions.isEmpty {
                    participants
                }
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.xs)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
    }

    private var receiverOrWaitingView: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                InputWifiIdentityPill(model: model)
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.m)

            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: DFSpace.l) {
                        switch model.inputRoleState {
                        case let .controlled(controllerFP):
                            controlledStage(controllerFP: controllerFP, paused: false)
                        case let .controlledPaused(controllerFP):
                            controlledStage(controllerFP: controllerFP, paused: true)
                        case .controllerSuspended, .waitingForController, .activeController:
                            waitingStage
                        }

                        receiverActionButtons

                        if case .controlled = model.inputRoleState {
                            ReceiverAccessibilityBanner(openPermissions: openPermissions)
                                .frame(maxWidth: 520)
                        }

                        if let error = model.inputError ?? model.sessions.compactMap(\.inputError).first {
                            inputErrorBanner(error)
                                .frame(maxWidth: 520)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.vertical, DFSpace.l)
                }
                .scrollIndicators(.never)
            }
        }
    }

    private func controlledStage(controllerFP: String, paused: Bool) -> some View {
        let controllerName = deviceDisplayName(for: controllerFP)
        let session = model.sessionForFingerprint(controllerFP)
        let iface = session?.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let active = (session?.mainActive == true) && !paused
        let medium = DeviceLinkMedium.resolve(kind: session?.activeRouteDisplayKind, interfaceName: iface, active: active)

        return VStack(spacing: DFSpace.l) {
            GeometryReader { geometry in
                let w = geometry.size.width
                let h = geometry.size.height
                let midY = h * 0.5
                let offset = min(160, max(112, w * 0.24))
                let leftPos = CGPoint(x: w * 0.5 - offset, y: midY)
                let rightPos = CGPoint(x: w * 0.5 + offset, y: midY)
                let segment = DeviceLinkSegment(
                    id: "controlled-link",
                    from: CGPoint(x: leftPos.x + 52, y: midY - 10),
                    to: CGPoint(x: rightPos.x - 54, y: midY - 10),
                    medium: medium,
                    badgeText: paused ? "已关闭控制" : medium.label,
                    directional: true
                )

                ZStack(alignment: .topLeading) {
                    DeviceLinkCanvasView(segments: [segment])
                        .frame(width: w, height: h)

                    VStack(spacing: 6) {
                        DeviceProductIconView(displayName: controllerName, size: 92)
                        Text(controllerName)
                            .font(DFType.caption.weight(.medium))
                            .dfSecondaryText()
                            .lineLimit(1)
                    }
                    .frame(width: 140)
                    .position(leftPos)

                    VStack(spacing: 6) {
                        ZStack {
                            if !paused {
                                Circle()
                                    .fill(
                                        RadialGradient(
                                            colors: [
                                                DFPalette.success.opacity(scheme == .dark ? 0.16 : 0.10),
                                                Color.clear,
                                            ],
                                            center: .center,
                                            startRadius: 12,
                                            endRadius: 72
                                        )
                                    )
                                    .frame(width: 136, height: 136)
                            }
                            DeviceProductIconView(
                                displayName: DevicesModel.localDeviceName(),
                                modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                                size: 96,
                                statusTint: paused ? nil : DFPalette.success
                            )
                        }
                        .frame(height: 96)
                        Text(DevicesModel.localDeviceName())
                            .font(DFType.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .frame(width: 140)
                    .position(rightPos)
                }
            }
            .frame(height: 156)
            .frame(maxWidth: 600)

            VStack(spacing: DFSpace.s) {
                Text(receiverTitle)
                    .font(DFType.pageTitle)
                DFStatusPill(text: receiverCompactStatus, tone: receiverPillTone)
            }
        }
    }

    private var waitingStage: some View {
        VStack(spacing: DFSpace.l) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                receiverAccent.opacity(scheme == .dark ? 0.14 : 0.08),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 12,
                            endRadius: 86
                        )
                    )
                    .frame(width: 164, height: 164)
                DeviceProductIconView(
                    displayName: DevicesModel.localDeviceName(),
                    modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                    size: 112
                )
            }

            VStack(spacing: DFSpace.s) {
                Text(receiverTitle)
                    .font(DFType.pageTitle)
                DFStatusPill(text: receiverCompactStatus, tone: receiverPillTone)
                if let envMessage = receiverEnvironmentHint {
                    Text(envMessage)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DFSpace.xxs)
                }
            }
        }
    }

    @ViewBuilder
    private var receiverActionButtons: some View {
        switch model.inputRoleState {
        case .controlled:
            Button("关闭控制") {
                model.closeIncomingInputControl()
            }
            .buttonStyle(.df(.secondary, compact: false))
        case .controlledPaused:
            HStack(spacing: DFSpace.s) {
                Button("恢复被控") {
                    model.resumeIncomingInputControl()
                }
                .buttonStyle(.dfPrimary)
                Button("改由这台 Mac 主控") {
                    model.enableAsInputController()
                }
                .buttonStyle(.dfSecondary)
            }
        case .controllerSuspended:
            Button("使用此 Mac 作为主控") {
                model.enableAsInputController()
            }
            .buttonStyle(.dfPrimary)
        case .waitingForController, .activeController:
            Button("在此 Mac 启用主控") {
                model.enableAsInputController()
            }
            .buttonStyle(.dfPrimary)
        }
    }

    private var receiverCompactStatus: String {
        switch model.inputRoleState {
        case let .controlled(controllerFP):
            model.receiveOwner?.peer.deviceID.fingerprint == controllerFP ? "正在接收键鼠" : "已就绪"
        case .controlledPaused:
            "已暂停接收"
        case .controllerSuspended:
            "已切换至其他主控"
        case .waitingForController, .activeController:
            "等待主控连接"
        }
    }

    private var receiverPillTone: DFTone {
        switch model.inputRoleState {
        case .controlled: .success
        case .controlledPaused, .controllerSuspended: .warning
        case .waitingForController, .activeController: .neutral
        }
    }

    private var receiverAccent: Color {
        switch model.inputRoleState {
        case .controlled: DFPalette.success
        case .controlledPaused, .controllerSuspended: DFPalette.warning
        case .waitingForController, .activeController: DFPalette.accent
        }
    }

    private var receiverTitle: String {
        switch model.inputRoleState {
        case .controlled: "被控状态"
        case .controlledPaused: "已关闭控制"
        case .controllerSuspended: "主控已自动暂停"
        case .waitingForController, .activeController: "等待主控"
        }
    }

    private var receiverEnvironmentHint: String? {
        guard case .controllerSuspended = model.inputRoleState,
              let message = model.inputEnvironment?.message, !message.isEmpty else {
            return nil
        }
        return message
    }

    private func deviceDisplayName(for fingerprint: String) -> String {
        if fingerprint == model.identity?.deviceID.fingerprint {
            return "这台 Mac"
        }
        if let peer = model.peers.first(where: { $0.deviceID.fingerprint == fingerprint }) {
            return peer.name
        }
        if let session = model.sessions.first(where: { $0.peer.deviceID.fingerprint == fingerprint }) {
            return session.peer.name
        }
        return String(fingerprint.prefix(8))
    }

    private func inputErrorBanner(_ error: String) -> some View {
        let permission = MacInputEnvironment.current()
        return VStack(alignment: .leading, spacing: DFSpace.xs) {
            DFNotice(tone: .warning, title: "键鼠共享暂不可用", message: error)
            HStack(spacing: DFSpace.s) {
                if !permission.accessibilityTrusted || !permission.postAccess {
                    Button("打开辅助功能设置") { DevicesModel.openInputPermissions() }
                }
                if model.canConfigureInputLayout && !permission.listenAccess {
                    Button("打开输入监控设置") { DevicesModel.openInputPermissions(monitoring: true) }
                }
                if model.canConfigureInputLayout {
                    Button("重新开始控制") { Task { await model.retryInputControl() } }
                        .disabled(!permission.accessibilityTrusted || !permission.listenAccess || !model.screenInputAvailable)
                }
                Button(copiedInputError == error ? "已复制" : "复制诊断") {
                    if DeskFuseSupport.copy(model.diagnostics()) { copiedInputError = error }
                }
                Button("反馈问题") { DeskFuseSupport.feedback(error: error) }
            }
            .buttonStyle(.df(.secondary, compact: true))
            .padding(.horizontal, DFSpace.m)
        }
        .onChange(of: error) { _, _ in copiedInputError = nil }
        .onDisappear { copiedInputError = nil }
    }

    private var header: some View {
        HStack(spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text("当前屏幕排布").font(DFType.title)
                Text(stateSubtitle).font(DFType.detail).dfSecondaryText().lineLimit(1)
            }
            Spacer(minLength: DFSpace.s)
            HStack(spacing: DFSpace.s) {
                if model.inputControlling {
                    Button("返回本机") { model.endInputControl() }
                        .buttonStyle(.dfSecondary)
                } else if model.screenInputAvailable {
                    Button(model.screenCrossing ? "暂停跨屏" : "开启跨屏") {
                        model.setUserScreenCrossing(!model.screenCrossing)
                    }
                    .buttonStyle(.dfSecondary)
                }
                Button("结束主控") {
                    model.stopAsInputController()
                }
                .buttonStyle(.dfSecondary)
                InputWifiIdentityPill(model: model)
                Button {
                    showAddScreenPopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        DFIcon(.plus, size: 12, lineWidth: 2.1)
                        Text("添加屏幕")
                    }
                }
                .buttonStyle(.dfPrimary)
                .popover(isPresented: $showAddScreenPopover, arrowEdge: .bottom) {
                    addScreenPopover
                }
            }
        }
    }

    private var addScreenPopover: some View {
        let candidates = model.availableScreenCandidatePeers
        let offlineIncluded = model.offlineIncludedScreenPeers
        return VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: 3) {
                Text("添加屏幕到排布")
                    .font(DFType.bodyMedium)
                Text("仅加入排布的设备参与跨屏与键鼠控制，其余设备仍可同步剪贴板。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            if candidates.isEmpty {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.monitor, size: 14)
                        .dfSecondaryText()
                    Text(model.peers.isEmpty ? "还没有已配对的设备" : "已配对的设备都已加入屏幕排布")
                        .font(DFType.detail)
                        .dfSecondaryText()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, DFSpace.s)
            } else {
                VStack(spacing: DFSpace.xs) {
                    ForEach(candidates, id: \.deviceID.fingerprint) { peer in
                        let fp = peer.deviceID.fingerprint
                        let session = model.session(for: peer)
                        let online = session?.mainActive == true
                        let displaysCount = session?.inputRemoteDisplays.count ?? 0
                        HStack(spacing: DFSpace.s) {
                            DeviceProductIconView(
                                displayName: peer.name,
                                modelIdentifier: nil,
                                size: 26,
                                statusTint: online ? DFPalette.success : nil
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(peer.name)
                                    .font(DFType.body)
                                    .lineLimit(1)
                                Text(online
                                    ? (displaysCount > 0 ? "在线 · \(displaysCount) 个屏幕" : "在线")
                                    : "离线 · 上线后自动显示")
                                    .font(DFType.tiny)
                                    .dfSecondaryText()
                            }
                            Spacer(minLength: DFSpace.s)
                            Button("添加") {
                                model.addPeerToScreenLayout(fp)
                                if model.availableScreenCandidatePeers.isEmpty {
                                    showAddScreenPopover = false
                                }
                            }
                            .buttonStyle(.df(.primary, compact: true))
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            if !offlineIncluded.isEmpty {
                DFDivider()
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    Text("已加入但离线")
                        .font(DFType.caption)
                        .dfSecondaryText()
                    ForEach(offlineIncluded, id: \.deviceID.fingerprint) { peer in
                        let fp = peer.deviceID.fingerprint
                        HStack(spacing: DFSpace.s) {
                            Text(peer.name)
                                .font(DFType.detail)
                                .lineLimit(1)
                            Spacer()
                            Button("移出") {
                                model.removePeerFromScreenLayout(fp)
                            }
                            .buttonStyle(.df(.secondary, compact: true))
                        }
                    }
                }
            }

            DFDivider()
            HStack {
                Text("需要配对新的 Mac？")
                    .font(DFType.caption)
                    .dfSecondaryText()
                Spacer()
                Button("前往设备页") {
                    showAddScreenPopover = false
                    navigate(.devices)
                }
                .buttonStyle(.df(.plain, compact: true))
            }
        }
        .padding(DFSpace.l)
        .frame(width: 332)
    }

    private var stateSubtitle: String {
        if let owner = model.controlSession { return "正在控制 \(owner.peer.name)。按 ⌃⌥⌘Esc 可返回本机。" }
        return "拖动屏幕以匹配实际位置；当前 Wi-Fi 的主控与屏幕排布会自动记住。"
    }

    private var participants: some View {
        let onlineScreens = model.onlineIncludedScreenSessions
        return VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                DFSectionLabel("屏幕设备", icon: .users)
                Spacer()
                Text("\(onlineScreens.count + 1) 台").font(DFType.caption).dfSecondaryText()
            }
            VStack(spacing: 0) {
                participantRow(name: DevicesModel.localDeviceName(), detail: "本机 · 主控", active: true,
                               modelID: DeviceProductIconResolver.localModelIdentifier,
                               trailing: model.controlSession == nil ? "键鼠在本机" : "鼠标已移出")
                ForEach(onlineScreens, id: \.peer.deviceID.fingerprint) { session in
                    let fp = session.peer.deviceID.fingerprint
                    DFDivider()
                    participantRow(name: session.peer.name, detail: "在线 · 被控",
                                   active: true, modelID: nil,
                                   trailing: peerTrailing(session),
                                   actions: AnyView(
                                    HStack(spacing: DFSpace.xs) {
                                        if model.controlSession === session {
                                            Button("返回本机") { model.endInputControl() }
                                                .buttonStyle(.df(.secondary, compact: true))
                                        }
                                        Button("移出屏幕") { model.removePeerFromScreenLayout(fp) }
                                            .buttonStyle(.df(.secondary, compact: true))
                                    }
                                   ))
                }
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .dfCard()
        }
    }

    private func peerTrailing(_ session: DevicesPeerSession) -> String {
        if model.controlSession === session { return "正在控制" }
        if model.inputEnvironment?.peerReceiverPaused.contains(session.peer.deviceID.fingerprint) == true {
            return "对方已关闭控制"
        }
        if session.mainActive && session.inputAvailable { return "可控制" }
        if session.mainActive { return "对方未就绪" }
        return "离线"
    }

    private func participantRow(name: String, detail: String, active: Bool,
                                modelID: String?, trailing: String,
                                actions: AnyView = AnyView(EmptyView())) -> some View {
        HStack(spacing: DFSpace.m) {
            DeviceProductIconView(displayName: name, modelIdentifier: modelID, size: 30,
                                  statusTint: active ? DFPalette.success : nil)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(DFType.body)
                Text(detail).font(DFType.tiny).dfSecondaryText()
            }
            Spacer()
            Text(trailing).font(DFType.caption).dfSecondaryText()
                .frame(minWidth: 72, alignment: .trailing)
            actions
        }
        .frame(minHeight: 46)
    }
}

// MARK: - 屏幕画布

struct ScreenCanvasView: View {
    @ObservedObject var model: DevicesModel
    var session: DevicesPeerSession?
    var navigate: (NativePage) -> Void
    var onAddScreen: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    private var screenCount: Int {
        if let layout = model.routingLayout {
            let unavailable = model.unavailableLayoutDisplays(layout)
            let visibleCount = layout.displays.filter { !unavailable.contains($0.key) }.count
            if visibleCount > 0 { return visibleCount }
        }
        let local = max(1, model.inputLocalDisplays.isEmpty ? NSScreen.screens.count : model.inputLocalDisplays.count)
        let remote = model.onlineIncludedScreenSessions.reduce(0) { $0 + $1.inputRemoteDisplays.count }
        return local + remote
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ZStack {
                    ScreenCanvasSurface(model: model, size: proxy.size)

                    VStack(spacing: 0) {
                        canvasOverlayHeader
                            .allowsHitTesting(false)
                        Spacer(minLength: 0)
                        if session == nil {
                            HStack {
                                awaitingPeerBanner
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(DFSpace.m)
                }
            }
            .frame(height: 412)
            DFDivider()
            canvasFooter(session)
        }
        .background(DFPalette.surface(scheme))
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private var awaitingPeerBanner: some View {
        let message: String
        let actionTitle: String
        let action: () -> Void
        if model.peers.isEmpty {
            message = "还没有已配对的电脑，先配对另一台 Mac 后即可添加屏幕"
            actionTitle = "前往设备"
            action = { navigate(.devices) }
        } else if model.includedScreenPeers.isEmpty {
            message = "尚未添加远端屏幕，点击“添加屏幕”选择要跨屏控制的设备（其余设备仅同步剪贴板）"
            actionTitle = "添加屏幕"
            action = onAddScreen
        } else {
            message = "已加入的屏幕目前离线，上线后自动出现在画布中"
            actionTitle = "管理屏幕"
            action = onAddScreen
        }
        return HStack(spacing: DFSpace.s) {
            DFIcon(.monitor, size: 14)
                .dfSecondaryText()
            Text(message)
                .font(DFType.detail)
                .dfSecondaryText()
            Button(actionTitle, action: action)
                .buttonStyle(.df(.plain, compact: true))
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .background(DFPalette.surface(scheme).opacity(0.94),
                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private var canvasOverlayHeader: some View {
        HStack(spacing: DFSpace.m) {
            statusPill
            Spacer(minLength: DFSpace.s)
            Text("拖动屏幕以匹配实际摆放位置 · pt 为 macOS 逻辑尺寸")
                .font(DFType.caption)
                .dfSecondaryText()
                .padding(.horizontal, DFSpace.s)
                .padding(.vertical, DFSpace.xs)
                .background(DFPalette.surface(scheme).opacity(0.84), in: Capsule())
        }
    }

    private var statusPill: some View {
        HStack(spacing: DFSpace.s) {
            if session != nil {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(DFPalette.control(scheme))
                        .frame(width: 42, height: 4)
                    Capsule()
                        .fill(model.inputControlling ? DFPalette.accent : DFPalette.success)
                        .frame(width: model.inputControlling ? 32 : 16, height: 4)
                }
                Text(model.inputControlling ? "正在控制" : (model.inputReceiving ? "正在接收" : "键鼠在本机"))
                    .font(DFType.caption.weight(.medium))
                HStack(spacing: 4) {
                    Circle()
                        .fill(model.inputControlling ? DFPalette.accent : DFPalette.success)
                        .frame(width: 6, height: 6)
                    Text(statusDetail)
                        .font(DFType.caption.weight(.medium))
                        .foregroundStyle(model.inputControlling ? DFPalette.accent : DFPalette.success)
                }
            } else {
                Circle()
                    .fill(DFPalette.accent)
                    .frame(width: 6, height: 6)
                Text("\(screenCount) 个屏幕 · 本机")
                    .font(DFType.caption.weight(.medium))
                    .dfSecondaryText()
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, 6)
        .background(DFPalette.surface(scheme).opacity(0.92), in: Capsule())
        .overlay {
            Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private var statusDetail: String {
        if let owner = model.controlSession { return owner.peer.name }
        if let owner = model.receiveOwner { return owner.peer.name }
        if let transport = session?.mainSnapshot?.transport {
            return "\(transport.rawValue.uppercased()) · 就绪"
        }
        return "就绪"
    }

    private func canvasFooter(_ session: DevicesPeerSession?) -> some View {
        HStack(spacing: DFSpace.m) {
            HStack(spacing: DFSpace.xs) {
                DFIcon(.command, size: 12)
                Text(model.inputControlling ? "返回本机：⌃⌥⌘Esc" : "边缘相接处即为真实跨屏通道")
            }
            .font(DFType.caption).dfSecondaryText()
            Spacer()
            if let snapshot = session?.mainSnapshot {
                Text("\(snapshot.transport.rawValue.uppercased()) · \(state(snapshot.phase))\(session?.routeKind.map { " · \($0)" } ?? "")")
                    .font(DFType.caption).dfSecondaryText()
            } else {
                Text(session?.mainStatus ?? "未连接").font(DFType.caption).dfSecondaryText()
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .frame(height: 38)
    }

    private func state(_ phase: MainConnectionPhase) -> String {
        switch phase {
        case .prepared: "已准备"
        case .waiting: "等待连接"
        case .connecting: "正在连接"
        case .checkingTrust: "验证信任"
        case .active: "会话就绪"
        case .closed: "已断开"
        }
    }
}

private struct CanvasScreen: Identifiable {
    let id: String
    let displayID: String
    let deviceFingerprint: String
    let deviceLabel: String
    let displayName: String
    let showDisplayName: Bool
    let frame: CGRect
    let local: Bool
    let offline: Bool
    let image: NSImage?
    let tint: Color
}

private struct CanvasViewport {
    let scale: CGFloat
    let offset: CGSize

    func rect(for frame: CGRect, delta: CGSize = .zero) -> CGRect {
        CGRect(
            x: frame.minX * scale + offset.width + delta.width,
            y: frame.minY * scale + offset.height + delta.height,
            width: max(48, frame.width * scale),
            height: max(34, frame.height * scale)
        )
    }
}

private struct ActiveDrag {
    let deviceFingerprint: String
    let frozenLayout: ScreenLayout?
    let frozenUnavailable: Set<ScreenLayoutDisplayKey>
    let frozenScreens: [CanvasScreen]
    let frozenViewport: CanvasViewport
    var snap: ScreenLayoutSnapResult
}

private struct ScreenCanvasSurface: View {
    private static let coordinateSpaceName = "ScreenCanvasSurface"
    @ObservedObject var model: DevicesModel
    @ObservedObject private var wallpapers = ScreenWallpaper.shared
    let size: CGSize
    @Environment(\.colorScheme) private var scheme
    @State private var activeDrag: ActiveDrag?
    @State private var hoveredDisplayID: String?

    var body: some View {
        let screens = activeDrag?.frozenScreens ?? currentScreens()
        let viewport = activeDrag?.frozenViewport ?? viewport(for: screens)
        let deviceCount = Set(screens.map(\.deviceFingerprint)).count
        let canDrag = model.canConfigureInputLayout && !model.inputControlling && deviceCount > 1 && model.routingLayout != nil

        ZStack(alignment: .top) {
            DFDotGrid()

            // Highlight active cross-device seams when controlling or hovering.
            seamHighlights(screens: screens, viewport: viewport)

            ForEach(screens) { screen in
                screenTile(screen, viewport: viewport, canDrag: canDrag)
            }

            if let drag = activeDrag {
                snapGuides(drag: drag, viewport: viewport)
                dragStatusPill(snapped: drag.snap.snapped)
                    .padding(.top, DFSpace.m)
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .overlay(alignment: .bottomTrailing) {
            if !wallpapers.captureAllowed {
                Button("显示真实壁纸") {
                    wallpapers.requestCaptureAccess()
                    Task {
                        let before = wallpapers.previews.mapValues(\.jpeg)
                        await wallpapers.refresh()
                        if wallpapers.previews.mapValues(\.jpeg) != before {
                            for session in model.sessions where session.mainActive {
                                session.reannounceWallpapers()
                            }
                        }
                    }
                }
                .buttonStyle(.df(.secondary, compact: true))
                .padding(DFSpace.s)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .task(id: wallpaperRequestKey) {
            await fetchWallpapersOnce()
        }
    }

    private var wallpaperRequestKey: String {
        model.sessions
            .filter(\.mainActive)
            .map { session in
                let displayIDs = session.inputRemoteDisplays.map(\.id).sorted().joined(separator: ",")
                return "\(session.id):\(session.wallpaperPullAvailable):\(displayIDs)"
            }
            .sorted()
            .joined(separator: "|")
    }

    /// Fetches local wallpaper previews once and asks online peers for their current wallpapers.
    private func fetchWallpapersOnce() async {
        for session in model.sessions where session.mainActive {
            session.requestRemoteWallpapers()
        }
        await wallpapers.refresh()
    }

    private func currentScreens() -> [CanvasScreen] {
        if let layout = model.routingLayout {
            let names = model.screenLayoutDeviceNames()
            let unavailable = model.unavailableLayoutDisplays(layout)
            let visibleDisplays = layout.displays.filter { !unavailable.contains($0.key) }
            if !visibleDisplays.isEmpty {
                let countsByDevice = Dictionary(grouping: visibleDisplays, by: \.key.deviceFingerprint)
                    .mapValues(\.count)

                return visibleDisplays.map { display in
                    let fingerprint = display.key.deviceFingerprint
                    let deviceLabel = display.isLocal
                        ? "这台 Mac"
                        : (names[fingerprint] ?? String(fingerprint.prefix(8)))
                    let multi = (countsByDevice[fingerprint] ?? 1) > 1
                    let frame = CGRect(
                        x: display.frame.x,
                        y: display.frame.y,
                        width: display.frame.width,
                        height: display.frame.height
                    )
                    let remoteImage = display.isLocal
                        ? ScreenWallpaper.image(for: display.key.displayID)
                        : model.sessions.first(where: { $0.peer.deviceID.fingerprint == fingerprint })?
                            .inputRemoteWallpapers[display.key.displayID]
                    return CanvasScreen(
                        id: "\(fingerprint):\(display.key.displayID)",
                        displayID: display.key.displayID,
                        deviceFingerprint: fingerprint,
                        deviceLabel: deviceLabel,
                        displayName: display.name,
                        showDisplayName: multi,
                        frame: frame,
                        local: display.isLocal,
                        offline: false,
                        image: remoteImage,
                        tint: display.isLocal ? DFPalette.accent : Self.identityColor(for: fingerprint)
                    )
                }
            }
        }

        return fallbackLocalScreens()
    }

    private func fallbackLocalScreens() -> [CanvasScreen] {
        let localFingerprint = model.localFingerprint.isEmpty ? "local" : model.localFingerprint
        let locals: [(id: String, name: String, rect: CGRect)]
        if !model.inputLocalDisplays.isEmpty {
            locals = model.inputLocalDisplays.map {
                ($0.id, $0.name, CGRect(x: $0.bounds.x, y: $0.bounds.y,
                                        width: $0.bounds.width, height: $0.bounds.height))
            }
        } else {
            let live = NSScreen.screens.compactMap { screen -> (String, String, CGRect)? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                let id = CGDirectDisplayID(number.uint32Value)
                let bounds = CGDisplayBounds(id)
                guard bounds.width > 0, bounds.height > 0 else { return nil }
                return (String(id), screen.localizedName, bounds)
            }
            locals = live.isEmpty
                ? [("main", DevicesModel.localDeviceName(), CGRect(x: 0, y: 0, width: 1512, height: 982))]
                : live
        }

        let multi = locals.count > 1
        var result = locals.map { item in
            CanvasScreen(
                id: "\(localFingerprint):\(item.id)",
                displayID: item.id,
                deviceFingerprint: localFingerprint,
                deviceLabel: "这台 Mac",
                displayName: item.name,
                showDisplayName: multi,
                frame: item.rect,
                local: true,
                offline: false,
                image: ScreenWallpaper.image(for: item.id),
                tint: DFPalette.accent
            )
        }

        // If a connected screen-included session already reported remote displays
        // before routingLayout resolves, place them flush edge-to-edge.
        if let session = model.primaryScreenSession, !session.inputRemoteDisplays.isEmpty {
            let localUnion = unionRect(result.map(\.frame))
            let remoteRects = session.inputRemoteDisplays.map {
                CGRect(x: $0.bounds.x, y: $0.bounds.y, width: $0.bounds.width, height: $0.bounds.height)
            }
            let remoteUnion = unionRect(remoteRects)
            let offsetX: CGFloat
            let offsetY: CGFloat
            switch session.remoteScreenSide {
            case .left:
                offsetX = localUnion.minX - remoteUnion.maxX
                offsetY = localUnion.maxY - remoteUnion.maxY
            case .right:
                offsetX = localUnion.maxX - remoteUnion.minX
                offsetY = localUnion.maxY - remoteUnion.maxY
            case .above:
                offsetX = localUnion.midX - remoteUnion.midX
                offsetY = localUnion.minY - remoteUnion.maxY
            case .below:
                offsetX = localUnion.midX - remoteUnion.midX
                offsetY = localUnion.maxY - remoteUnion.minY
            }
            let peerMulti = session.inputRemoteDisplays.count > 1
            let peerFP = session.peer.deviceID.fingerprint
            for (display, rect) in zip(session.inputRemoteDisplays, remoteRects) {
                result.append(CanvasScreen(
                    id: "\(peerFP):\(display.id)",
                    displayID: display.id,
                    deviceFingerprint: peerFP,
                    deviceLabel: session.peer.name,
                    displayName: display.name,
                    showDisplayName: peerMulti,
                    frame: rect.offsetBy(dx: offsetX, dy: offsetY),
                    local: false,
                    offline: false,
                    image: session.inputRemoteWallpapers[display.id],
                    tint: Self.identityColor(for: peerFP)
                ))
            }
        }
        return result
    }

    private func unionRect(_ rects: [CGRect]) -> CGRect {
        guard var result = rects.first else { return CGRect(x: 0, y: 0, width: 1512, height: 982) }
        for rect in rects.dropFirst() { result = result.union(rect) }
        return result
    }

    private func viewport(for screens: [CanvasScreen]) -> CanvasViewport {
        let bounds = unionRect(screens.map(\.frame))
        let topInset: CGFloat = 58
        let bottomInset: CGFloat = model.primaryScreenSession == nil ? 64 : 28
        let sideInset: CGFloat = 38

        let availW = max(120, size.width - sideInset * 2)
        let availH = max(120, size.height - topInset - bottomInset)

        let rawScale = min(availW / max(1, bounds.width), availH / max(1, bounds.height))
        // Keep a single display from blowing up edge-to-edge while preserving exact proportions.
        let maxSingleScale: CGFloat = screens.count == 1 ? 0.24 : 0.42
        let scale = max(0.02, min(rawScale, maxSingleScale))

        let renderedW = bounds.width * scale
        let renderedH = bounds.height * scale
        let originX = sideInset + (availW - renderedW) / 2 - bounds.minX * scale
        let originY = topInset + (availH - renderedH) / 2 - bounds.minY * scale
        return CanvasViewport(scale: scale, offset: CGSize(width: originX, height: originY))
    }

    @ViewBuilder
    private func screenTile(_ screen: CanvasScreen, viewport: CanvasViewport, canDrag: Bool) -> some View {
        let isDraggingDevice = activeDrag?.deviceFingerprint == screen.deviceFingerprint
        let dragOffset = isDraggingDevice
            ? CGSize(
                width: CGFloat(activeDrag?.snap.dx ?? 0) * viewport.scale,
                height: CGFloat(activeDrag?.snap.dy ?? 0) * viewport.scale
            )
            : .zero
        let rect = viewport.rect(for: screen.frame, delta: dragOffset)
        let peerSession = model.sessions.first { $0.peer.deviceID.fingerprint == screen.deviceFingerprint }
        let controlling = !screen.local && peerSession != nil && model.controlSession === peerSession
        let hovered = hoveredDisplayID == screen.id
        let dimmed = (model.controlSession != nil && !controlling && screen.local) || screen.offline
        let displayTitle = screen.showDisplayName ? "\(screen.deviceLabel) · \(screen.displayName)" : screen.deviceLabel

        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                .fill(DFPalette.control(scheme))

            if let image = screen.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: rect.width, height: rect.height)
                    .clipped()
                    .saturation(screen.offline ? 0 : 1)
            } else {
                RemoteScreenArtwork(tint: screen.tint, seed: screen.deviceFingerprint, offline: screen.offline)
            }

            if screen.offline {
                Color.black.opacity(0.24)
                    .allowsHitTesting(false)
            }

            LinearGradient(colors: [.clear, .black.opacity(0.32)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)

            // Bottom-left frosted pill matching the shipping DeskFuse layout card.
            HStack(spacing: 6) {
                DFIcon(screen.local && !screen.showDisplayName ? .laptop : (screen.frame.width > 1800 ? .monitor : .laptop),
                       size: 11, lineWidth: 1.7)
                    .opacity(0.88)
                Circle()
                    .fill(screen.local ? DFPalette.accent : (screen.offline ? DFPalette.secondaryText(scheme) : DFPalette.success))
                    .frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(DFType.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(String(Int(screen.frame.width.rounded()))) × \(String(Int(screen.frame.height.rounded()))) pt")
                        .font(DFType.tiny.monospacedDigit())
                        .opacity(0.82)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.58), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: DFMetrics.hairline) }
            .padding(7)
        }
        .frame(width: rect.width, height: rect.height)
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous))
        .overlay {
            if screen.offline {
                RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.35),
                                  style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            } else {
                RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                    .strokeBorder(
                        isDraggingDevice || controlling
                            ? DFPalette.accent
                            : Color.primary.opacity(hovered ? 0.24 : 0.14),
                        lineWidth: (isDraggingDevice || controlling) ? 2 : 1
                    )
            }
        }
        .overlay(alignment: .topTrailing) {
            if screen.offline {
                Text("离线")
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(7)
                    .allowsHitTesting(false)
            } else if controlling {
                Text("控制中")
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DFPalette.accent, in: Capsule())
                    .padding(7)
                    .allowsHitTesting(false)
            }
        }
        .shadow(
            color: .black.opacity(isDraggingDevice ? 0.24 : (hovered ? 0.16 : 0.10)),
            radius: isDraggingDevice ? 14 : (hovered ? 8 : 4),
            y: isDraggingDevice ? 6 : 2
        )
        .opacity(dimmed ? 0.62 : 1)
        .contentShape(RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous))
        .onHover { over in
            hoveredDisplayID = over ? screen.id : (hoveredDisplayID == screen.id ? nil : hoveredDisplayID)
        }
        .highPriorityGesture(
            dragGesture(for: screen, viewport: viewport),
            including: canDrag ? .all : .none
        )
        .contextMenu {
            if !screen.local {
                Button("移出屏幕排布") {
                    model.removePeerFromScreenLayout(screen.deviceFingerprint)
                }
            }
        }
        .position(x: rect.midX, y: rect.midY)
        .zIndex(isDraggingDevice ? 10 : (hovered ? 2 : 1))
    }

    private func dragGesture(for screen: CanvasScreen, viewport: CanvasViewport) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpaceName))
            .onChanged { value in
                let baseDrag: ActiveDrag
                if let existing = activeDrag, existing.deviceFingerprint == screen.deviceFingerprint {
                    baseDrag = existing
                } else {
                    let layout = model.routingLayout
                    baseDrag = ActiveDrag(
                        deviceFingerprint: screen.deviceFingerprint,
                        frozenLayout: layout,
                        frozenUnavailable: layout.map { model.unavailableLayoutDisplays($0) } ?? [],
                        frozenScreens: currentScreens(),
                        frozenViewport: viewport,
                        snap: ScreenLayoutSnapResult(dx: 0, dy: 0, snapped: false)
                    )
                }

                let rawDX = Double(value.translation.width / max(0.001, baseDrag.frozenViewport.scale))
                let rawDY = Double(value.translation.height / max(0.001, baseDrag.frozenViewport.scale))
                let magnetDistance = 16.0 / Double(max(0.001, baseDrag.frozenViewport.scale))

                let preview: ScreenLayoutSnapResult
                if let layout = baseDrag.frozenLayout,
                   let result = try? layout.previewDeviceMove(
                        deviceFingerprint: screen.deviceFingerprint,
                        dx: rawDX,
                        dy: rawDY,
                        snapDistance: magnetDistance,
                        ignoring: baseDrag.frozenUnavailable
                   ) {
                    preview = result
                } else {
                    preview = ScreenLayoutSnapResult(dx: rawDX, dy: rawDY, snapped: false)
                }

                var next = baseDrag
                next.snap = preview
                activeDrag = next
            }
            .onEnded { value in
                guard let finished = activeDrag else { return }
                let rawDX = Double(value.translation.width / max(0.001, finished.frozenViewport.scale))
                let rawDY = Double(value.translation.height / max(0.001, finished.frozenViewport.scale))
                let finalDX = finished.snap.snapped ? finished.snap.dx : rawDX
                let finalDY = finished.snap.snapped ? finished.snap.dy : rawDY
                let targetFingerprint = finished.deviceFingerprint
                activeDrag = nil
                Task {
                    await model.moveDeviceInScreenLayout(
                        deviceFingerprint: targetFingerprint,
                        dx: finalDX,
                        dy: finalDY
                    )
                }
            }
    }

    @ViewBuilder
    private func seamHighlights(screens: [CanvasScreen], viewport: CanvasViewport) -> some View {
        if let layout = activeDrag?.frozenLayout ?? model.routingLayout, activeDrag == nil {
            let unavailable = model.unavailableLayoutDisplays(layout)
            Canvas { context, _ in
                for seam in layout.allSeams() {
                    guard !unavailable.contains(seam.source),
                          !unavailable.contains(seam.target),
                          seam.source.deviceFingerprint < seam.target.deviceFingerprint,
                          let source = layout.display(seam.source) else { continue }
                    let active = model.inputControlling
                    let color = DFPalette.accent.opacity(active ? 0.85 : 0.28)
                    let width: CGFloat = active ? 2.5 : 1.5
                    var path = Path()
                    switch seam.sourceEdge {
                    case .right:
                        let x = CGFloat(source.frame.maxX) * viewport.scale + viewport.offset.width
                        let y1 = CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.height
                        let y2 = CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.height
                        path.move(to: CGPoint(x: x, y: y1))
                        path.addLine(to: CGPoint(x: x, y: y2))
                    case .left:
                        let x = CGFloat(source.frame.minX) * viewport.scale + viewport.offset.width
                        let y1 = CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.height
                        let y2 = CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.height
                        path.move(to: CGPoint(x: x, y: y1))
                        path.addLine(to: CGPoint(x: x, y: y2))
                    case .below:
                        let y = CGFloat(source.frame.maxY) * viewport.scale + viewport.offset.height
                        let x1 = CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.width
                        let x2 = CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.width
                        path.move(to: CGPoint(x: x1, y: y))
                        path.addLine(to: CGPoint(x: x2, y: y))
                    case .above:
                        let y = CGFloat(source.frame.minY) * viewport.scale + viewport.offset.height
                        let x1 = CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.width
                        let x2 = CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.width
                        path.move(to: CGPoint(x: x1, y: y))
                        path.addLine(to: CGPoint(x: x2, y: y))
                    }
                    context.stroke(path, with: .color(color),
                                   style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func snapGuides(drag: ActiveDrag, viewport: CanvasViewport) -> some View {
        Canvas { context, canvasSize in
            if let gx = drag.snap.guideX {
                let x = CGFloat(gx) * viewport.scale + viewport.offset.width
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: canvasSize.height))
                context.stroke(path, with: .color(DFPalette.accent.opacity(0.75)),
                               style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            if let gy = drag.snap.guideY {
                let y = CGFloat(gy) * viewport.scale + viewport.offset.height
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: canvasSize.width, y: y))
                context.stroke(path, with: .color(DFPalette.accent.opacity(0.75)),
                               style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .allowsHitTesting(false)
        .zIndex(20)
    }

    private func dragStatusPill(snapped: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(snapped ? DFPalette.accent : DFPalette.warning)
                .frame(width: 6, height: 6)
            Text(snapped ? "已贴合边缘 · 松手保存位置" : "松手后自动贴合最近边缘")
                .font(DFType.caption.weight(.medium))
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, 6)
        .background(DFPalette.surface(scheme).opacity(0.95), in: Capsule())
        .overlay {
            Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
        .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
        .zIndex(25)
        .allowsHitTesting(false)
    }

    private static func identityColor(for fingerprint: String) -> Color {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in fingerprint.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        let palette = DFPalette.identity
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Lush macOS-inspired desktop wallpaper fallback for remote displays when no remote wallpaper image is synced.
private struct RemoteScreenArtwork: View {
    let tint: Color
    let seed: String
    let offline: Bool

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let baseGradient = Gradient(colors: [
                DFPalette.brandCyan.opacity(0.65),
                tint.opacity(0.78),
                DFPalette.brandViolet.opacity(0.62),
            ])
            context.fill(
                Path(rect),
                with: .linearGradient(baseGradient, startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height))
            )

            // Flowing layered horizon ribbon reminiscent of macOS abstract wave wallpapers.
            var ribbon1 = Path()
            ribbon1.move(to: CGPoint(x: -size.width * 0.1, y: size.height * 0.56))
            ribbon1.addCurve(
                to: CGPoint(x: size.width * 1.1, y: size.height * 0.34),
                control1: CGPoint(x: size.width * 0.28, y: size.height * 0.24),
                control2: CGPoint(x: size.width * 0.68, y: size.height * 0.78)
            )
            ribbon1.addLine(to: CGPoint(x: size.width * 1.1, y: size.height * 1.1))
            ribbon1.addLine(to: CGPoint(x: -size.width * 0.1, y: size.height * 1.1))
            ribbon1.closeSubpath()
            context.fill(
                ribbon1,
                with: .linearGradient(
                    Gradient(colors: [Color.white.opacity(0.28), tint.opacity(0.35), Color.black.opacity(0.28)]),
                    startPoint: CGPoint(x: 0, y: size.height * 0.3),
                    endPoint: CGPoint(x: size.width, y: size.height)
                )
            )

            var highlight = Path()
            highlight.move(to: CGPoint(x: 0, y: size.height * 0.50))
            highlight.addCurve(
                to: CGPoint(x: size.width, y: size.height * 0.44),
                control1: CGPoint(x: size.width * 0.34, y: size.height * 0.32),
                control2: CGPoint(x: size.width * 0.66, y: size.height * 0.68)
            )
            context.stroke(
                highlight,
                with: .linearGradient(
                    Gradient(colors: [Color.white.opacity(0.06), Color.white.opacity(0.55), Color.white.opacity(0.08)]),
                    startPoint: CGPoint(x: 0, y: size.height * 0.5),
                    endPoint: CGPoint(x: size.width, y: size.height * 0.5)
                ),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
            )
        }
        .saturation(offline ? 0 : 1)
    }
}

struct DFDotGrid: View {
    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 16
            var y: CGFloat = 8
            while y < size.height {
                var x: CGFloat = 8
                while x < size.width {
                    let rect = CGRect(x: x, y: y, width: 1, height: 1)
                    context.fill(Path(ellipseIn: rect), with: .color(.primary.opacity(0.10)))
                    x += step
                }
                y += step
            }
        }
        .background(Color.primary.opacity(0.018))
    }
}

// MARK: - 缺权限顶部引导条（授完权自动消失）

private struct InputMissingPermissionBanner: View {
    let openPermissions: () -> Void
    @State private var environment: MacInputEnvironment?

    private var missingAccessibility: Bool {
        guard let environment else { return false }
        return !environment.accessibilityTrusted || !environment.postAccess
    }

    private var missingMonitoring: Bool {
        guard let environment else { return false }
        return !environment.listenAccess
    }

    private var missingList: String {
        var names: [String] = []
        if missingAccessibility { names.append("辅助功能") }
        if missingMonitoring { names.append("输入监控") }
        return names.joined(separator: "、")
    }

    var body: some View {
        Group {
            if missingAccessibility || missingMonitoring {
                HStack(spacing: DFSpace.m) {
                    DFIcon(.shield, size: 16, lineWidth: 1.8)
                        .foregroundStyle(DFPalette.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("需要开启系统权限：\(missingList)")
                            .font(DFType.bodyMedium)
                        Text("允许后即可把鼠标移过屏幕边缘控制另一台 Mac；完整状态可在「设置 → 权限」查看。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: DFSpace.s)
                    Button("打开系统设置") {
                        DevicesModel.openInputPermissions(monitoring: !missingAccessibility && missingMonitoring)
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    Button("全部权限") { openPermissions() }
                        .buttonStyle(.df(.plain, compact: true))
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.vertical, DFSpace.m)
                .background(DFPalette.warning.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(DFPalette.warning.opacity(0.28), lineWidth: DFMetrics.hairline)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                environment = MacInputEnvironment.current()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

// MARK: - 被控端辅助功能权限提示（接收键鼠仅需辅助功能）

private struct ReceiverAccessibilityBanner: View {
    let openPermissions: () -> Void
    @State private var environment: MacInputEnvironment?

    private var missingAccessibility: Bool {
        guard let environment else { return false }
        return !environment.accessibilityTrusted || !environment.postAccess
    }

    var body: some View {
        Group {
            if missingAccessibility {
                HStack(spacing: DFSpace.m) {
                    DFIcon(.shield, size: 15, lineWidth: 1.8)
                        .foregroundStyle(DFPalette.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("需要开启辅助功能权限")
                            .font(DFType.bodyMedium)
                        Text("允许后主控电脑的鼠标和键盘才能操作这台 Mac。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: DFSpace.s)
                    Button("前往开启") {
                        DevicesModel.openInputPermissions(monitoring: false)
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    Button("权限设置") { openPermissions() }
                        .buttonStyle(.df(.plain, compact: true))
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, DFSpace.s)
                .background(DFPalette.warning.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.warning.opacity(0.28), lineWidth: DFMetrics.hairline)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                environment = MacInputEnvironment.current()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

// MARK: - Wi-Fi 标识胶囊与详情弹层（对齐 V1 InputWifiIdentityView）

private struct InputWifiIdentityPill: View {
    @ObservedObject var model: DevicesModel
    @State private var showingDetail = false
    @Environment(\.colorScheme) private var scheme

    private var env: InputEnvironmentSnapshot? { model.inputEnvironment }
    private var observedSSID: String? { env?.observedSSID }
    private var effectiveSSID: String? { env?.effectiveSSID }
    private var wifiGranted: Bool { model.wifiPermissionState.isGranted }
    private var adoptedFromPeer: Bool { env?.adoptedFromPeer == true }

    private struct PeerRow: Identifiable {
        let id: String
        let name: String
        let ssid: String
        let matches: Bool?
    }

    private var peerRows: [PeerRow] {
        guard let env else { return [] }
        let reference = effectiveSSID ?? observedSSID
        let localFP = model.identity?.deviceID.fingerprint
        return env.peerSSIDs.map { fingerprint, ssid in
            let name: String
            if fingerprint == localFP {
                name = "这台 Mac"
            } else if let peer = model.peers.first(where: { $0.deviceID.fingerprint == fingerprint }) {
                name = peer.name
            } else {
                name = String(fingerprint.prefix(8))
            }
            return PeerRow(id: fingerprint, name: name, ssid: ssid, matches: reference.map { $0 == ssid })
        }
        .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private var preferredControllerName: String? {
        guard let preferred = env?.preferredControllerForCurrentSSID else { return nil }
        if preferred == model.identity?.deviceID.fingerprint { return "这台 Mac" }
        return model.peers.first(where: { $0.deviceID.fingerprint == preferred })?.name ?? String(preferred.prefix(8))
    }

    private var summary: String {
        if let effectiveSSID { return effectiveSSID }
        if let observedSSID { return observedSSID }
        return wifiGranted ? "未连接 Wi-Fi" : "未读取 Wi-Fi"
    }

    private var needsAttention: Bool {
        !wifiGranted || env?.conflict == true || peerRows.contains(where: { $0.matches == false })
    }

    var body: some View {
        Button {
            showingDetail.toggle()
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                DFIcon(.wifi, size: 12, lineWidth: 1.9)
                    .foregroundStyle(needsAttention ? DFPalette.warning : DFPalette.secondaryText(scheme))
                Text(summary)
                    .font(DFType.detail.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                if needsAttention {
                    DFIcon(.alert, size: 11, lineWidth: 2)
                        .foregroundStyle(DFPalette.warning)
                }
            }
            .padding(.horizontal, DFSpace.s + 2)
            .frame(height: 26)
            .background(DFPalette.control(scheme), in: Capsule())
            .overlay {
                Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Wi-Fi 标识：\(summary)")
        .popover(isPresented: $showingDetail, arrowEdge: .bottom) {
            detailPopover
                .padding(DFSpace.l)
                .frame(width: 390, alignment: .leading)
        }
    }

    private var detailPopover: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFIcon(.wifi, size: 14, lineWidth: 1.9)
                    .foregroundStyle(DFPalette.accent)
                Text("Wi-Fi 场景标识")
                    .font(DFType.section)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DFSpace.l, verticalSpacing: DFSpace.s) {
                GridRow {
                    label("本机读取")
                    localValue
                }
                GridRow {
                    label("场景判定")
                    if let effectiveSSID {
                        HStack(spacing: DFSpace.s) {
                            Text(effectiveSSID)
                                .font(DFType.mono)
                                .textSelection(.enabled)
                            if adoptedFromPeer {
                                Text("采用对端上报")
                                    .font(DFType.caption)
                                    .dfSecondaryText()
                            }
                        }
                    } else {
                        Text("未确定").font(DFType.detail).dfSecondaryText()
                    }
                }
                GridRow {
                    label("首选主控")
                    HStack(spacing: DFSpace.s) {
                        Text(preferredControllerName ?? "该网络未保存主控")
                            .font(DFType.detail)
                        if let ssid = effectiveSSID, preferredControllerName != nil {
                            Button("清除记忆") {
                                model.forgetWifiControllerRule(ssid: ssid)
                            }
                            .buttonStyle(.df(.plain, compact: true))
                        }
                    }
                }
                GridRow {
                    label("对端上报")
                    peerList
                }
            }

            if let message = env?.message, !message.isEmpty {
                DFDivider()
                Text(message)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(DFType.detail).dfSecondaryText().gridColumnAlignment(.leading)
    }

    @ViewBuilder
    private var localValue: some View {
        if let observedSSID {
            Text(observedSSID)
                .font(DFType.mono)
                .textSelection(.enabled)
        } else if !wifiGranted {
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                Text("未读取：需要定位授权才能读取 Wi-Fi 名称（不会收集地理位置）")
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("前往授权") {
                    model.authorizeWifiPermission()
                }
                .buttonStyle(.df(.secondary, compact: true))
            }
        } else {
            Text("未连接 Wi-Fi；有线网络会采用对端上报的标识")
                .font(DFType.detail)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var peerList: some View {
        if peerRows.isEmpty {
            Text("暂无；对端与本机连接后会自动上报")
                .font(DFType.detail)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                ForEach(peerRows) { peer in
                    HStack(spacing: DFSpace.s) {
                        Text(peer.name).font(DFType.detail)
                        Text(peer.ssid).font(DFType.mono).textSelection(.enabled)
                        if let matches = peer.matches {
                            HStack(spacing: 3) {
                                DFIcon(matches ? .checkCircle : .alert, size: 11, lineWidth: 2)
                                Text(matches ? "一致" : "不一致")
                            }
                            .font(DFType.caption)
                            .foregroundStyle(matches ? DFPalette.success : DFPalette.warning)
                        }
                    }
                }
            }
        }
    }
}
