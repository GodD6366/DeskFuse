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
            if model.inputEmergencyPaused {
                DFEmptyState(
                    icon: .keyboard, title: "键鼠共享已紧急暂停",
                    message: "键鼠只在本机生效。其他电脑需分别恢复共享。",
                    actionTitle: "恢复本机共享", action: { model.resumeInputLocally() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.gameActive {
                DFEmptyState(icon: .keyboard, title: "游戏期间已暂停键鼠共享",
                             message: "切出或退出游戏后，将按原设置自动恢复。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.showsInputLayout {
                layoutView
            } else {
                receiverOrWaitingView
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.settle, value: model.showsInputLayout)
        .background(Color.clear)
        .onAppear { model.autoEnableCrossingIfReady() }
        .onChange(of: model.screenInputAvailable) { _, _ in model.autoEnableCrossingIfReady() }
        .onChange(of: model.canConfigureInputLayout) { _, canConfigure in
            if canConfigure {
                model.autoEnableCrossingIfReady()
            }
        }
    }

    private var layoutView: some View {
        GeometryReader { proxy in
            let canvasHeight = max(416, proxy.size.height - 118)
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.l) {
                    header
                    InputMissingPermissionBanner(openPermissions: openPermissions)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    ScreenCanvasView(
                        model: model,
                        session: model.primaryScreenSession ?? model.temporaryHandoffNeighbor,
                        canvasHeight: canvasHeight,
                        navigate: navigate,
                        onAddScreen: { showAddScreenPopover = true }
                    )
                    // Below the canvas so a transient error never shifts the layout above it.
                    fileAccessNotice
                    if let error = model.inputError ?? model.onlineIncludedScreenSessions.compactMap(\.inputError).first {
                        inputErrorBanner(error)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.xs)
                .padding(.bottom, DFMetrics.pageInset)
            }
            .scrollIndicators(.never)
        }
    }

    private var sharingMenuTitle: String { model.freeHandoffEnabled ? "自由接管" : "共享选项" }

    private var sharingMenu: some View {
        Menu {
            Toggle("自由接管", isOn: Binding(
                get: { model.freeHandoffEnabled },
                set: { enabled in
                    model.setFreeHandoffEnabled(enabled)
                    if enabled { PermissionCoordinator.shared.ensurePermissions(.inputController) }
                }
            ))
            Toggle("允许同组设备长按 Esc 5 秒互相暂停键鼠", isOn: Binding(
                get: { model.groupPauseEnabled },
                set: { enabled in
                    model.setGroupPauseEnabled(enabled)
                    if enabled { PermissionCoordinator.shared.ensurePermissions(.inputController) }
                }
            ))
            Divider()
            Group {
                Toggle("共享本机键盘", isOn: Binding(
                    get: { model.sharesLocalKeyboard },
                    set: { model.setLocalInputSharing(keyboard: $0, mouse: model.sharesLocalMouse) }
                ))
                Toggle("共享本机鼠标和触控板", isOn: Binding(
                    get: { model.sharesLocalMouse },
                    set: { model.setLocalInputSharing(keyboard: model.sharesLocalKeyboard, mouse: $0) }
                ))
            }
            .disabled(!model.canChangeLocalInput)
            if model.showsInputLayout {
                Divider()
                Button("撤销屏幕调整") { Task { await model.restoreLayoutMove(redo: false) } }
                    .disabled(!model.hasLayoutHistory || model.layoutUndo.isEmpty)
                Button("重做屏幕调整") { Task { await model.restoreLayoutMove(redo: true) } }
                    .disabled(!model.hasLayoutHistory || model.layoutRedo.isEmpty)
            }
            if model.showsInputLayout, model.sharesLocalKeyboard, !model.sharesLocalMouse {
                Divider()
                ForEach(model.onlineIncludedScreenSessions.filter(\.inputAvailable), id: \.id) { peer in
                    Button("将键盘切换到“\(peer.peer.name)”") {
                        Task { await model.selectSharedKeyboardTarget(peer) }
                    }
                    .disabled(!model.canChangeLocalInput || model.inputEnvironment?.receiverPausedByUser == true
                              || model.inputEnvironment?.peerReceiverPaused.contains(peer.id.fingerprint) == true)
                }
            }
        } label: {
            HStack(spacing: DFSpace.xs) {
                Text(sharingMenuTitle)
                DFIcon(.chevronDown, size: 12).dfSecondaryText()
            }
        }
        .menuStyle(.button)
        .buttonStyle(.dfGlassSecondary)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("键鼠共享选项")
        .accessibilityValue(model.freeHandoffEnabled ? "自由接管已开启" : "自由接管已关闭")
    }

    private var receiverOrWaitingView: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: DFSpace.l) {
                    sharingMenu.frame(maxWidth: .infinity, alignment: .trailing)
                    switch model.inputRoleState {
                    case let .controlled(controllerFP):
                        controlledStage(controllerFP: controllerFP, paused: false)
                    case let .controlledPaused(controllerFP):
                        controlledStage(controllerFP: controllerFP, paused: true)
                    case .controllerSuspended, .waitingForController, .activeController:
                        InputWifiIdentityPill(model: model)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        VStack(spacing: DFSpace.l) {
                            waitingStage
                            receiverActionButtons
                        }
                        .padding(.horizontal, DFSpace.xxl)
                        .padding(.vertical, DFSpace.xl)
                        .frame(maxWidth: 580)
                        .dfGlassBlock(cornerRadius: DFRadius.glassShell)
                        .frame(maxHeight: .infinity)
                    }

                    fileAccessNotice
                    if let error = model.inputError ?? model.sessions.compactMap(\.inputError).first {
                        inputErrorBanner(error)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.s)
                .padding(.bottom, DFMetrics.pageInset)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollIndicators(.never)
        }
    }

    private func controlledStage(controllerFP: String, paused: Bool) -> some View {
        let session = model.sessionForFingerprint(controllerFP)
        let connected = session?.mainActive == true
        let receiving = connected && !paused && session?.inputLeaseActive == true
        let status: (title: String, tone: DFTone, hint: String)
        if paused {
            status = ("已暂停接收", .warning, "可恢复接收，或改用本机的键鼠控制其他电脑。")
        } else if receiving {
            status = ("正在接收键鼠", .success, "沿原路移回鼠标即可返回主控端。要切换主控，请先暂停接收。")
        } else if connected {
            status = ("等待鼠标移入", .accent, "从主控端将鼠标移过相接的屏幕边缘，即可操作这台 Mac。")
        } else {
            status = ("等待主控连接", .neutral, "请确认主控端已打开 DeskFuse，也可以在设备页重新连接。")
        }
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)

        return VStack(spacing: DFSpace.l) {
            HStack(spacing: DFSpace.m) {
                Circle()
                    .fill(status.tone.color)
                    .frame(width: 9, height: 9)
                    .padding(DFSpace.xs)
                    .background(status.tone.softFill, in: Circle())
                    .accessibilityHidden(true)
                Text(status.title).font(DFType.pageTitle)
                Spacer(minLength: DFSpace.s)
                HStack(spacing: DFSpace.s) {
                    Text("当前场景").font(DFType.detail).dfSecondaryText()
                    InputWifiIdentityPill(model: model)
                }
                receiverActionButtons
            }

            if !paused {
                ReceiverAccessibilityBanner(openPermissions: openPermissions)
            }

            VStack(spacing: 0) {
                receiverDiagram(controllerName: deviceDisplayName(for: controllerFP), session: session, receiving: receiving)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity, minHeight: 312, maxHeight: .infinity)
                    .background(DFDotGrid().allowsHitTesting(false))
                DFGlassDivider()
                HStack(spacing: DFSpace.s) {
                    DFIcon(.info, size: 14).dfSecondaryText()
                    Text(status.hint)
                        .font(DFType.detail).dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DFSpace.s)
                    Button("管理设备") { navigate(.devices) }
                        .buttonStyle(.dfGlassSecondary(compact: true))
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.vertical, DFSpace.m)
                .background(DFPalette.glassBlockFill(scheme).opacity(0.55))
            }
            .background(DFPalette.glassCanvasWell(scheme))
            .clipShape(shape)
            .overlay { shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline) }
        }
    }

    private func receiverDiagram(controllerName: String, session: DevicesPeerSession?, receiving: Bool) -> some View {
        let iface = session?.activeInterfaceNames.first { !NativeNetworkInterfaces.isSystemVirtualInterface($0) }
        let medium = DeviceLinkMedium.resolve(kind: session?.activeRouteDisplayKind, interfaceName: iface, active: session?.mainActive == true)
        let rtt = session?.controlRoundTripMilliseconds
        let latency = rtt.map { $0 == 0 ? "<1 ms" : "\($0) ms" }
        let linkLabel = latency.map { "\(medium.label) · \($0)" } ?? medium.label

        return GeometryReader { proxy in
            let width = proxy.size.width
            let iconSize = min(172, width * 0.22)
            let columnWidth = width * 0.44
            let inset = (columnWidth + iconSize) / 2 + DFSpace.s
            let y = iconSize / 2
            // 只有实际接收输入时才显示流动方向，暂停时仍可查看真实连接介质。
            let segment = DeviceLinkSegment(
                id: "controlled-link",
                from: CGPoint(x: inset, y: y),
                to: CGPoint(x: width - inset, y: y),
                medium: receiving ? medium : .offline,
                directional: receiving,
                curveSign: 0,
                rttMilliseconds: rtt
            )
            HStack(spacing: 0) {
                receiverDevice(name: controllerName, local: false, size: iconSize)
                    .frame(width: columnWidth)
                Spacer(minLength: 0)
                receiverDevice(name: DevicesModel.localDeviceName(), local: true, size: iconSize)
                    .frame(width: columnWidth)
            }
            .background(alignment: .top) {
                ZStack {
                    DeviceLinkCanvasView(segments: [segment], showsBadges: false)
                    DeviceLinkBadge(text: linkLabel, icon: medium.icon, tint: segment.tint, active: receiving)
                        .accessibilityLabel("连接方式 \(linkLabel)")
                }
                .frame(height: iconSize)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func receiverDevice(name: String, local: Bool, size: CGFloat) -> some View {
        VStack(spacing: DFSpace.s) {
            DeviceProductIconView(displayName: name,
                                  modelIdentifier: local ? DeviceProductIconResolver.localModelIdentifier : nil,
                                  size: size)
                .accessibilityHidden(true)
            Text(name)
                .font(DFType.title)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: DFSpace.xs + 2) {
                DFIcon(local ? .monitor : .keyboard, size: 14)
                Text(local ? "接收端 · 本机" : "主控端").font(DFType.detail.weight(.medium))
            }
            .foregroundStyle(local ? DFPalette.accent : DFPalette.secondaryText(scheme))
            .padding(.horizontal, DFSpace.m)
            .frame(height: DFMetrics.compactControlHeight)
            .background(local ? DFPalette.accentSoft : DFPalette.glassStagePillFill(scheme), in: Capsule())
        }
        .accessibilityElement(children: .combine)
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
                Text(waitingTitle)
                    .font(DFType.pageTitle)
                Text(waitingHint)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var receiverActionButtons: some View {
        switch model.inputRoleState {
        case .controlled:
            Button("暂停接收键鼠") {
                model.closeIncomingInputControl()
            }
            .buttonStyle(.dfGlassSecondary)
        case .controlledPaused:
            HStack(spacing: DFSpace.s) {
                DFGlassPrimaryActionPill("恢复接收键鼠", keycap: nil) {
                    model.resumeIncomingInputControl()
                    PermissionCoordinator.shared.ensurePermissions(.inputReceiver)
                }
                Button("改由本机主控", action: enableController)
                    .buttonStyle(.dfGlassSecondary)
            }
        case .controllerSuspended:
            DFGlassPrimaryActionPill("恢复本机主控", keycap: nil, action: enableController)
        case .waitingForController, .activeController:
            if model.peers.isEmpty {
                HStack(spacing: DFSpace.s) {
                    DFGlassPrimaryActionPill("前往设备页配对", keycap: nil) { navigate(.devices) }
                    Button("启用本机主控", action: enableController)
                        .buttonStyle(.dfGlassSecondary)
                }
            } else {
                DFGlassPrimaryActionPill("启用本机主控", keycap: nil, action: enableController)
            }
        }
    }

    private func enableController() {
        model.enableAsInputController()
        PermissionCoordinator.shared.ensurePermissions(
            .inputController,
            onGrantedLater: { [weak model] in model?.autoEnableCrossingIfReady() }
        )
    }

    private var receiverAccent: Color {
        if case .controllerSuspended = model.inputRoleState { return DFPalette.warning }
        return DFPalette.accent
    }

    private var waitingTitle: String {
        if case .controllerSuspended = model.inputRoleState { return "本机主控已自动暂停" }
        return model.peers.isEmpty ? "先配对另一台电脑" : "选择使用哪台电脑的键鼠"
    }

    private var waitingHint: String {
        if case .controllerSuspended = model.inputRoleState {
            if let message = model.inputEnvironment?.message, !message.isEmpty { return message }
            return "需要用这台 Mac 的键鼠时，可以恢复本机主控。"
        }
        if model.peers.isEmpty { return "配对后，在连接键盘和鼠标的电脑上启用主控，再添加另一台电脑的屏幕。" }
        return "使用这台 Mac 的键鼠，请启用本机主控。使用对方的键鼠，请在对方电脑上启用主控并添加本机屏幕。"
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
        return "其他设备"
    }

    @ViewBuilder private var fileAccessNotice: some View {
        if let issue = model.fileDragAccessIssue {
            DFNotice(
                tone: .warning, title: issue == .read ? "无法读取拖动的文件" : "无法写入目标文件夹",
                message: "请检查文件夹的读写权限。如果「文件与文件夹」中列出了 DeskFuse，请允许访问对应位置，然后重新拖动。",
                actionTitle: "打开文件与文件夹",
                action: {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders") {
                        NSWorkspace.shared.open(url)
                    }
                },
                onDismiss: { model.fileDragAccessIssue = nil }
            )
        }
    }

    private func inputErrorBanner(_ error: String) -> some View {
        let permission = MacInputEnvironment.cached()
        return VStack(alignment: .leading, spacing: DFSpace.xs) {
            DFNotice(tone: .warning, title: "键鼠共享暂不可用", message: error)
            HStack(spacing: DFSpace.s) {
                if !permission.accessibilityTrusted || !permission.postAccess {
                    Button("打开辅助功能设置") { DevicesModel.openInputPermissions() }
                }
                if model.showsInputLayout && !permission.listenAccess {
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

    private var layoutHint: String {
        if model.inputControlling {
            return model.sharesLocalMouse ? "沿相接的屏幕边缘移回本机" : "正在共享本机键盘"
        }
        if model.inputEnvironment?.receiverPausedByUser == true { return "恢复接收后即可跨屏接管" }
        if !model.sharesLocalMouse {
            return model.sharesLocalKeyboard ? "仅共享键盘，在「\(sharingMenuTitle)」中选择设备" : "本机键盘和鼠标均已停止共享"
        }
        guard model.freeHandoffEnabled else { return "拖动屏幕匹配实际位置，排布会随场景保存" }
        if let owner = model.receiveOwner, !owner.canYieldToLocalInput || owner.isReceivingFileDrag {
            let source = model.sharesLocalKeyboard ? "键鼠" : "鼠标"
            return "等对方松开按键或结束拖动，再用本机\(source)接管"
        }
        return "拖动屏幕调整位置，移过相接边缘即可接管"
    }

    private var header: some View {
        HStack(spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(model.freeHandoffEnabled ? "屏幕排布" : "本机主控").font(DFType.title)
                Text(layoutHint)
                    .font(DFType.detail).dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: DFSpace.s) {
                sharingMenu
                if !model.freeHandoffEnabled {
                    Button("结束主控") { model.stopAsInputController() }
                        .buttonStyle(.dfGlassSecondary)
                } else if model.inputEnvironment?.receiverPausedByUser == true {
                    Button("恢复接收") {
                        model.resumeIncomingInputControl()
                        PermissionCoordinator.shared.ensurePermissions(.inputReceiver)
                    }
                    .buttonStyle(.dfGlassSecondary)
                } else if model.inputEnvironment?.controlledByPeer != nil {
                    Button("暂停接收") { model.closeIncomingInputControl() }
                        .buttonStyle(.dfGlassSecondary)
                }
                InputWifiIdentityPill(model: model)
                Group {
                    if model.inputControlling {
                        Button("添加屏幕") { showAddScreenPopover.toggle() }
                            .buttonStyle(.dfGlassSecondary)
                    } else {
                        DFGlassPrimaryActionPill("添加屏幕", icon: .plus, keycap: nil) {
                            showAddScreenPopover.toggle()
                        }
                    }
                }
                .popover(isPresented: $showAddScreenPopover, arrowEdge: .bottom) {
                    addScreenPopover
                }
                if model.inputControlling {
                    DFGlassPrimaryActionPill("返回本机", keycap: nil) { model.endInputControl() }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var addScreenPopover: some View {
        let env = model.inputEnvironment
        let sceneTitle = env?.sceneKey.displayTitle
        let headerTitle = sceneTitle.map { "添加到「\($0)」的屏幕排布" } ?? "添加屏幕到排布"
        let statusByFingerprint = Dictionary(
            uniqueKeysWithValues: (env?.peerStatuses ?? []).map { ($0.fingerprint, $0) }
        )
        let candidates = model.availableScreenCandidatePeers
        var localCandidates: [TrustedPeer] = []
        var otherLocationCandidates: [(peer: TrustedPeer, ssid: String?)] = []
        for peer in candidates {
            let fp = peer.deviceID.fingerprint
            let online = model.session(for: peer)?.mainActive == true
            if online, case let .otherLocation(ssid) = statusByFingerprint[fp]?.scope {
                otherLocationCandidates.append((peer: peer, ssid: ssid))
            } else {
                localCandidates.append(peer)
            }
        }
        let onlineIncluded = model.onlineIncludedScreenSessions
        let offlineIncluded = model.offlineIncludedScreenPeers
        return VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(DFType.bodyMedium)
                Text("仅加入当前场景排布的设备参与跨屏与键鼠控制，其余设备仍可同步剪贴板。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            if localCandidates.isEmpty && otherLocationCandidates.isEmpty {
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
                if !localCandidates.isEmpty {
                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        if !otherLocationCandidates.isEmpty {
                            Text("当前场景可添加")
                                .font(DFType.caption)
                                .dfSecondaryText()
                        }
                        ForEach(localCandidates, id: \.deviceID.fingerprint) { peer in
                            let fp = peer.deviceID.fingerprint
                            let session = model.session(for: peer)
                            let online = session?.mainActive == true
                            let displaysCount = session?.inputRemoteDisplays.count ?? 0
                            let scope = statusByFingerprint[fp]?.scope
                            let detailText: String = {
                                guard online else { return "离线 · 上线后自动显示" }
                                let screenSuffix = displaysCount > 0 ? " · \(displaysCount) 个屏幕" : ""
                                switch scope {
                                case .sameDesk(.thunderboltDirect):
                                    return "雷电直连\(screenSuffix)"
                                case let .sameLanDifferentSSID(ssid):
                                    return "同局域网（\(ssid)）\(screenSuffix)"
                                default:
                                    return "在线\(screenSuffix)"
                                }
                            }()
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
                                    Text(detailText)
                                        .font(DFType.tiny)
                                        .dfSecondaryText()
                                        .lineLimit(1)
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
                } else {
                    HStack(spacing: DFSpace.s) {
                        DFIcon(.monitor, size: 14)
                            .dfSecondaryText()
                        Text("当前场景暂无其他可添加的屏幕")
                            .font(DFType.detail)
                            .dfSecondaryText()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, DFSpace.xs)
                }

                if !otherLocationCandidates.isEmpty {
                    if !localCandidates.isEmpty {
                        DFDivider()
                    }
                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        Text("其他网络在线（异地）")
                            .font(DFType.caption)
                            .dfSecondaryText()
                        ForEach(otherLocationCandidates, id: \.peer.deviceID.fingerprint) { item in
                            HStack(spacing: DFSpace.s) {
                                DeviceProductIconView(
                                    displayName: item.peer.name,
                                    modelIdentifier: nil,
                                    size: 26,
                                    statusTint: nil
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.peer.name)
                                        .font(DFType.body)
                                        .dfSecondaryText()
                                        .lineLimit(1)
                                    Text(item.ssid.map { "\($0) · 其他网络" } ?? "其他网络")
                                        .font(DFType.tiny)
                                        .dfSecondaryText()
                                        .lineLimit(1)
                                }
                                Spacer(minLength: DFSpace.s)
                                Button("远程控制") {
                                    showAddScreenPopover = false
                                    navigate(.remoteControl)
                                }
                                .buttonStyle(.df(.secondary, compact: true))
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }

            if !onlineIncluded.isEmpty {
                DFDivider()
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    Text("已加入的设备")
                        .font(DFType.caption)
                        .dfSecondaryText()
                    ForEach(onlineIncluded, id: \.peer.deviceID.fingerprint) { session in
                        let fp = session.peer.deviceID.fingerprint
                        HStack(spacing: DFSpace.s) {
                            Text(session.peer.name)
                                .font(DFType.detail)
                                .lineLimit(1)
                            if session.inputRemoteDisplays.isEmpty {
                                Text("等待屏幕信息")
                                    .font(DFType.caption)
                                    .dfSecondaryText()
                            }
                            Spacer()
                            Button("移出") {
                                model.removePeerFromScreenLayout(fp)
                            }
                            .buttonStyle(.df(.secondary, compact: true))
                        }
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
                Text("需要配对新电脑？")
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
        .frame(width: 344)
    }
}

// MARK: - 屏幕画布

struct ScreenCanvasView: View {
    @ObservedObject var model: DevicesModel
    var session: DevicesPeerSession?
    var canvasHeight: CGFloat = 416
    var navigate: (NativePage) -> Void
    var onAddScreen: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    private var pendingScreen: DevicesPeerSession? {
        model.onlineIncludedScreenSessions.first { $0.inputRemoteDisplays.isEmpty }
    }

    private var onlineCandidate: TrustedPeer? {
        model.availableScreenCandidatePeers.first { peer in
            guard model.session(for: peer)?.mainActive == true else { return false }
            if let status = model.inputEnvironment?.peerStatuses.first(where: {
                $0.fingerprint == peer.deviceID.fingerprint
            }), case .otherLocation = status.scope {
                return false
            }
            return true
        }
    }

    private var hasVisiblePeer: Bool {
        guard let layout = model.routingLayout else { return false }
        let unavailable = model.unavailableLayoutDisplays(layout)
        return layout.remoteDisplays.contains { !unavailable.contains($0.key) }
    }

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
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ZStack {
                    ScreenCanvasSurface(model: model, size: proxy.size)

                    VStack(spacing: 0) {
                        canvasOverlayHeader
                            .allowsHitTesting(false)
                        Spacer(minLength: 0)
                        if !hasVisiblePeer && (session == nil || pendingScreen != nil) {
                            HStack {
                                awaitingPeerBanner
                                    .frame(maxWidth: DFMetrics.mainColumnMinWidth, alignment: .leading)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(DFSpace.m)
                }
            }
            .frame(height: canvasHeight)
            if hasVisiblePeer, pendingScreen != nil {
                awaitingPeerBanner
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], DFSpace.m)
            }
            DFGlassDivider()
            canvasFooter(session)
        }
        .background(DFPalette.glassCanvasWell(scheme))
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.9)
        }
        .overlay {
            shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 10, y: 3)
    }

    private var awaitingPeerBanner: some View {
        let message: String
        let actionTitle: String
        let action: () -> Void
        if let pendingScreen {
            message = "正在等待 \(pendingScreen.peer.name) 的屏幕信息"
            actionTitle = "管理屏幕"
            action = onAddScreen
        } else if let onlineCandidate {
            message = "\(onlineCandidate.name) 已在线，尚未加入屏幕排布"
            actionTitle = "加入"
            action = { model.addPeerToScreenLayout(onlineCandidate.deviceID.fingerprint) }
        } else if model.peers.isEmpty {
            message = "先配对另一台电脑，即可添加屏幕"
            actionTitle = "前往设备"
            action = { navigate(.devices) }
        } else if model.includedScreenPeers.isEmpty {
            message = "添加另一台电脑的屏幕，即可跨屏共享键鼠"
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
                .lineLimit(2)
                .truncationMode(.middle)
                .foregroundStyle(Color.primary.opacity(0.86))
            Button(actionTitle, action: action)
                .buttonStyle(.dfGlassSecondary(compact: true))
                .fixedSize()
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .dfGlassFloatingSurface(cornerRadius: DFRadius.card)
    }

    private var canvasOverlayHeader: some View {
        HStack(spacing: DFSpace.m) {
            statusPill
            Spacer(minLength: DFSpace.s)
            Text(hasVisiblePeer && model.canMoveInputScreens ? "拖动四角缩放，屏幕边缘亮线标出可跨区域" : "pt 为屏幕逻辑尺寸")
                .font(DFType.caption)
                .dfSecondaryText()
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, 6)
                .dfGlassPill()
        }
    }

    private var statusPill: some View {
        HStack(spacing: DFSpace.s) {
            if model.inputEnvironment?.receiverPausedByUser == true {
                DFIcon(.alert, size: 12).foregroundStyle(DFPalette.warning)
                Text("已暂停接收键鼠").font(DFType.caption.weight(.semibold))
            } else if session != nil {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(DFPalette.glassTrack(scheme))
                        .frame(width: 42, height: 4)
                    Capsule()
                        .fill(model.inputControlling ? DFPalette.systemAccent : DFPalette.success)
                        .frame(width: model.inputControlling ? 32 : 16, height: 4)
                }
                Text(model.inputControlling ? "正在控制" : (model.inputReceiving ? "正在接收" : "键鼠在本机"))
                    .font(DFType.caption.weight(.semibold))
                    .fixedSize()
                HStack(spacing: 4) {
                    Circle()
                        .fill(model.inputControlling ? DFPalette.systemAccent : DFPalette.success)
                        .frame(width: 6, height: 6)
                    Text(statusDetail)
                        .font(DFType.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(model.inputControlling ? DFPalette.systemAccent : DFPalette.success)
                }
            } else {
                Circle()
                    .fill(DFPalette.systemAccent)
                    .frame(width: 6, height: 6)
                Text("\(screenCount) 个屏幕 · 本机")
                    .font(DFType.caption.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.84))
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, 6)
        .dfGlassPill()
    }

    private var statusDetail: String {
        if let owner = model.controlSession { return owner.peer.name }
        if let owner = model.receiveOwner { return owner.peer.name }
        return "\(screenCount) 个屏幕"
    }

    /// The transfer channel and drag capability are independent of the optional file shelf.
    static func fileDragHint(for model: DevicesModel) -> String {
        var online = model.onlineIncludedScreenSessions
        if let neighbor = model.temporaryHandoffNeighbor { online.append(neighbor) }
        if online.isEmpty {
            return model.mainActive && model.includedScreenPeers.isEmpty
                ? "文件直拖 · 先添加对方屏幕" : "文件直拖 · 尚未连接排布中的设备"
        }
        guard model.sharesLocalMouse else { return "文件直拖 · 请先共享本机鼠标和触控板" }
        guard model.connectionBlocksAreEmpty, let env = model.inputEnvironment, !env.pendingTransition else {
            return "文件直拖 · 等待当前场景就绪"
        }
        if env.receiverPausedByUser { return "文件直拖 · 请先恢复键鼠接收" }
        let permissions = MacInputEnvironment.cached()
        guard permissions.accessibilityTrusted, permissions.listenAccess else { return "文件直拖 · 请先授权辅助功能和输入监控" }
        let nearby = online.filter { env.sameDeskPeers.contains($0.id.fingerprint) && $0.inputPeerLinkLocality != .remoteTunnel }
        guard !nearby.isEmpty else { return "文件直拖 · 仅支持同桌设备" }
        let available = nearby.filter { !env.peerReceiverPaused.contains($0.id.fingerprint) && !$0.isLockScreenConnection }
        guard !available.isEmpty else { return "文件直拖 · 对方已锁屏或暂停接收" }
        let inputs = available.filter { $0.inputAvailable && !$0.inputRemoteDisplays.isEmpty }
        guard !inputs.isEmpty, let layout = model.routingLayout, model.routingLayoutScene == env.sceneKey else {
            return "文件直拖 · 等待键鼠连接和屏幕信息"
        }
        let neighbors = Set(layout.allSeams().filter { $0.source.deviceFingerprint == layout.localDevice }.map(\.target.deviceFingerprint))
        let adjacent = inputs.filter { neighbors.contains($0.id.fingerprint) }
        guard !adjacent.isEmpty else { return "文件直拖 · 请将对方屏幕与本机边缘相接" }
        let transfers = adjacent.filter(\.filesAvailable)
        if transfers.isEmpty {
            return "文件直拖 · " + (adjacent.first?.fileSendUnavailableReason ?? "文件传输通道未就绪")
        }
        let targets = transfers.filter(\.fileDragAvailable)
        guard !targets.isEmpty else { return "文件直拖 · 对方当前版本或连接不支持" }
        if !model.canConfigureInputLayout && !targets.contains(where: \.inputEnvironmentAvailable) {
            return "文件直拖 · 对方不支持自由接管"
        }
        return targets.count == adjacent.count
            ? "将文件拖过屏幕边缘，在对方电脑上松开"
            : "将文件拖过屏幕边缘 · \(targets.count) 台支持直拖"
    }

    private func canvasFooter(_ session: DevicesPeerSession?) -> some View {
        HStack(spacing: DFSpace.m) {
            if model.inputControlling {
                DFKeyboardHint(keys: "⌃⌥⌘Esc", label: "返回本机")
            } else {
                HStack(spacing: DFSpace.xs + 2) {
                    DFIcon(.folder, size: 12).dfSecondaryText()
                    Text(Self.fileDragHint(for: model))
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DFSpace.xs)
            if let snapshot = session?.mainSnapshot {
                DFGlassMicroBadge(
                    "\(snapshot.transport.rawValue.uppercased()) · \(state(snapshot.phase))\(session?.routeKind.map { " · \($0)" } ?? "")",
                    tint: snapshot.phase == .active ? DFPalette.success : nil
                )
            } else {
                DFGlassMicroBadge(session?.mainStatus ?? "未连接")
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .frame(minHeight: 40)
        .background(DFPalette.glassBlockFill(scheme).opacity(0.55))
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
    var nativeSize: CGSize? = nil
}

private struct CanvasViewport {
    let scale: CGFloat
    let offset: CGSize

    func rect(for frame: CGRect, delta: CGSize = .zero) -> CGRect {
        CGRect(
            x: frame.minX * scale + offset.width + delta.width,
            y: frame.minY * scale + offset.height + delta.height,
            width: frame.width * scale,
            height: frame.height * scale
        )
    }
}

private struct ActiveDrag {
    let deviceFingerprint: String
    let frozenScene: InputSceneKey
    let frozenLayout: ScreenLayout?
    let frozenUnavailable: Set<ScreenLayoutDisplayKey>
    let frozenScreens: [CanvasScreen]
    let frozenViewport: CanvasViewport
    var snap: ScreenLayoutSnapResult
}

private struct ActiveResize {
    let device: String
    let scene: InputSceneKey
    let original: ScreenLayout
    let unavailable: Set<ScreenLayoutDisplayKey>
    let size: CGSize
    let initialScale: Double
    var preview: ScreenLayout? = nil
    var scale: Double
}

private struct ScreenCanvasSurface: View {
    private static let coordinateSpaceName = "ScreenCanvasSurface"
    @ObservedObject var model: DevicesModel
    @ObservedObject private var wallpapers = ScreenWallpaper.shared
    let size: CGSize
    @Environment(\.colorScheme) private var scheme
    @State private var activeDrag: ActiveDrag?
    @State private var hoveredDisplayID: String?
    @State private var selectedDevice: String?
    @State private var resize: ActiveResize?
    @GestureState private var resizing = false
    @GestureState private var moving = false
    @FocusState private var canvasFocused: Bool

    var body: some View {
        let screens = activeDrag?.frozenScreens ?? currentScreens(preview: resizePreview)
        let viewport = activeDrag?.frozenViewport ?? viewport(for: screens)
        let deviceCount = Set(screens.map(\.deviceFingerprint)).count
        let canDrag = model.canMoveInputScreens && deviceCount > 1 && model.routingLayout != nil

        ZStack(alignment: .top) {
            DFDotGrid()
                .contentShape(Rectangle())
                .onTapGesture { selectedDevice = nil }

            ForEach(screens) { screen in
                screenTile(screen, viewport: viewport, canDrag: canDrag)
            }
            seamHighlights(viewport: viewport)
                .zIndex(12)
            if canDrag, activeDrag == nil, let selectedDevice,
               let layout = model.routingLayout,
               let display = layout.displays(of: selectedDevice).first,
               screens.contains(where: { $0.deviceFingerprint == selectedDevice }) {
                let group = screens.filter { $0.deviceFingerprint == selectedDevice }
                let bounds = viewport.rect(for: unionRect(group.map(\.frame)))
                resizeHandles(display: display, bounds: bounds, layout: layout)
                    .zIndex(15)
                scaleControls(display: display, layout: layout)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(DFSpace.s)
                    .zIndex(16)
            }

            if let drag = activeDrag {
                snapGuides(drag: drag, viewport: viewport)
                dragStatusPill(snapped: drag.snap.snapped)
                    .padding(.top, DFSpace.m)
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .focusable(canDrag)
        .focused($canvasFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: .down) { key in
            guard canvasFocused, canDrag, resize == nil, activeDrag == nil,
                  key.modifiers.contains(.command), !key.modifiers.contains(.option),
                  !key.modifiers.contains(.control), let selectedDevice, let layout = model.routingLayout,
                  let display = layout.displays(of: selectedDevice).first else { return .ignored }
            let delta = key.modifiers.contains(.shift) ? 0.01 : 0.10
            let increase = key.key == .rightArrow || key.key == .upArrow
            applyScale(display.layoutScale + (increase ? delta : -delta), device: selectedDevice, layout: layout)
            return .handled
        }
        .onChange(of: screens.map(\.id), initial: true) { _, _ in
            if !screens.contains(where: { $0.deviceFingerprint == selectedDevice }) {
                selectedDevice = screens.first(where: { !$0.local })?.deviceFingerprint
            }
        }
        .onChange(of: resizing) { _, active in
            if !active, resize != nil {
                resize = nil
                model.layoutPreview.cancelEditing()
            }
        }
        .onChange(of: moving) { _, active in
            if !active, activeDrag != nil {
                activeDrag = nil
                model.layoutPreview.cancelEditing()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.layoutPreview.cancelEditing()
        }
        .onDisappear { model.layoutPreview.cancelEditing() }
        .overlay(alignment: .bottomTrailing) {
            if !wallpapers.captureAllowed {
                Button("显示真实壁纸") {
                    let refreshWallpapers: @MainActor () -> Void = {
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
                    PermissionCoordinator.shared.ensurePermissions(
                        .screenWallpaper,
                        onAlreadyGranted: refreshWallpapers,
                        onGrantedLater: refreshWallpapers
                    )
                }
                .buttonStyle(.dfGlassSecondary(compact: true))
                .padding(DFSpace.s)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .task(id: wallpaperRequestKey) {
            await fetchWallpapersOnce()
        }
    }

    // Keep the original gesture snapshot until release, even if a peer edit
    // replaces the layout. Never restart from a new scene with old drag deltas.
    private var resizePreview: ScreenLayout? {
        guard let resize, resize.scene == model.currentInputSceneKey, resize.original == model.routingLayout else { return nil }
        return resize.preview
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

    private func currentScreens(preview: ScreenLayout? = nil) -> [CanvasScreen] {
        if let layout = preview ?? model.routingLayout {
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
                        tint: display.isLocal ? DFPalette.accent : Self.identityColor(for: fingerprint),
                        nativeSize: CGSize(width: display.nativeBounds.width, height: display.nativeBounds.height)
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
                guard bounds.width > 0, bounds.height > 0, !RemoteVirtualDisplayManager.isDeskFuseVirtualDisplay(id) else { return nil }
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
        let bottomInset: CGFloat = model.primaryScreenSession == nil ? 64 : 54
        let sideInset: CGFloat = 38

        let availW = max(120, size.width - sideInset * 2)
        let availH = max(120, size.height - topInset - bottomInset)

        let rawScale = min(availW / max(1, bounds.width), availH / max(1, bounds.height))
        // Keep a single display from blowing up edge-to-edge while preserving exact proportions.
        let maxSingleScale: CGFloat = screens.count == 1 ? 0.24 : 0.42
        let scale = min(rawScale, maxSingleScale)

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
        let selected = canDrag && selectedDevice == screen.deviceFingerprint
        let native = screen.nativeSize ?? screen.frame.size
        let dimmed = (model.controlSession != nil && !controlling && screen.local) || screen.offline
        let displayTitle = screen.showDisplayName ? "\(screen.deviceLabel) · \(screen.displayName)" : screen.deviceLabel
        let tileShape = RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)

        ZStack(alignment: .bottomLeading) {
            tileShape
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
                DFIcon(screen.local && !screen.showDisplayName ? .laptop : (native.width > 1800 ? .monitor : .laptop),
                       size: 11, lineWidth: 1.7)
                    .opacity(0.88)
                Circle()
                    .fill(screen.local ? DFPalette.accent : (screen.offline ? DFPalette.secondaryText(scheme) : DFPalette.success))
                    .frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(DFType.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(String(Int(native.width.rounded()))) × \(String(Int(native.height.rounded()))) pt")
                        .font(DFType.tiny.monospacedDigit())
                        .opacity(0.82)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.56), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: DFMetrics.hairline) }
            .padding(7)
            .opacity(rect.width >= 132 && rect.height >= 56 ? 1 : 0)
        }
        .frame(width: rect.width, height: rect.height)
        .clipShape(tileShape)
        .overlay {
            if screen.offline {
                tileShape
                    .strokeBorder(Color.primary.opacity(0.35),
                                  style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            } else {
                tileShape
                    .strokeBorder(
                        isDraggingDevice || controlling || selected
                            ? DFPalette.glassSelectionBorder(scheme)
                            : Color.white.opacity(hovered ? 0.56 : 0.34),
                        lineWidth: (isDraggingDevice || controlling || selected) ? 2 : 1
                    )
            }
        }
        .overlay {
            if !screen.offline, isDraggingDevice || controlling {
                RoundedRectangle(cornerRadius: DFRadius.control + 3, style: .continuous)
                    .strokeBorder(DFPalette.glassSelectionWash(scheme), lineWidth: 3)
                    .padding(-3)
                    .allowsHitTesting(false)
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
                    .background(DFPalette.systemAccent, in: Capsule())
                    .padding(7)
                    .allowsHitTesting(false)
            }
        }
        .compositingGroup()
        .shadow(
            color: (isDraggingDevice || controlling)
                ? DFPalette.glassSelectionShadow(scheme)
                : .black.opacity(hovered ? 0.20 : 0.12),
            radius: isDraggingDevice ? 16 : (hovered ? 10 : 6),
            y: isDraggingDevice ? 6 : 3
        )
        .opacity(dimmed ? 0.62 : 1)
        .contentShape(tileShape)
        .focusEffectDisabled()
        .onHover { over in
            hoveredDisplayID = over ? screen.id : (hoveredDisplayID == screen.id ? nil : hoveredDisplayID)
        }
        .onTapGesture {
            if canDrag {
                selectedDevice = screen.deviceFingerprint
                canvasFocused = true
            }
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

    private func applyScale(_ scale: Double, device: String, layout: ScreenLayout,
                            handle: ScreenLayoutResizeHandle = .center) {
        let scene = model.currentInputSceneKey
        let limits = ScreenLayout.editableScales
        let value = min(limits.upperBound, max(limits.lowerBound, scale))
        let preview = try? layout.resizingDevice(device, scale: value, handle: handle,
                                                 ignoring: model.unavailableLayoutDisplays(layout))
        model.layoutPreview.update(preview, in: model)
        model.layoutPreview.finish()
        Task {
            guard model.currentInputSceneKey == scene, model.routingLayout == layout else { return }
            await model.resizeDeviceInScreenLayout(device, scale: value, handle: handle)
        }
    }

    private func scaleControls(display: ScreenLayoutDisplay, layout: ScreenLayout) -> some View {
        let scale = resize?.scale ?? display.layoutScale
        let percent = Int((scale * 100).rounded())
        return HStack(spacing: DFSpace.s) {
            Text(resize != nil && resizePreview == nil ? "无法缩放" : (display.isLocal ? "本机布局" : "对端布局"))
                .font(DFType.caption.weight(.medium))
            Menu {
                ForEach([50, 75, 100, 125, 150, 200], id: \.self) { value in
                    Button("\(value)%") {
                        applyScale(Double(value) / 100, device: display.deviceFingerprint, layout: layout)
                    }
                }
            } label: {
                HStack(spacing: DFSpace.xs) {
                    Text("\(percent)%").monospacedDigit()
                    DFIcon(.chevronDown, size: 12)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.dfGlassSecondary(compact: true))
            .accessibilityLabel("屏幕布局比例 \(percent)%")
            Button("还原") { applyScale(1, device: display.deviceFingerprint, layout: layout) }
                .buttonStyle(.dfGlassSecondary(compact: true))
                .disabled(percent == 100)
        }
        .disabled(resize != nil)
        .fixedSize()
        .padding(.leading, DFSpace.s)
    }

    private func resizeHandles(display: ScreenLayoutDisplay, bounds: CGRect, layout: ScreenLayout) -> some View {
        ForEach(ScreenLayoutResizeHandle.allCases.filter { $0 != .center }, id: \.self) { handle in
            let left = handle == .topLeft || handle == .bottomLeft
            let top = handle == .topLeft || handle == .topRight
            Circle()
                .fill(DFPalette.accent)
                .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                .frame(width: 11, height: 11)
                .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
                .gesture(resizeGesture(display: display, bounds: bounds, handle: handle, layout: layout))
                .position(x: bounds.midX + (left ? -1 : 1) * max(15, bounds.width / 2),
                          y: bounds.midY + (top ? -1 : 1) * max(15, bounds.height / 2))
        }
    }

    private func resizeGesture(display: ScreenLayoutDisplay, bounds: CGRect,
                               handle: ScreenLayoutResizeHandle, layout: ScreenLayout) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
            .updating($resizing) { _, active, _ in active = true }
            .onChanged { value in
                guard activeDrag == nil else { return }
                canvasFocused = true
                var edit = resize ?? ActiveResize(
                    device: display.deviceFingerprint, scene: model.currentInputSceneKey,
                    original: layout, unavailable: model.unavailableLayoutDisplays(layout),
                    size: bounds.size, initialScale: display.layoutScale, scale: display.layoutScale
                )
                guard edit.scene == model.currentInputSceneKey, edit.original == model.routingLayout,
                      edit.unavailable == model.unavailableLayoutDisplays(edit.original) else {
                    model.layoutPreview.cancelEditing()
                    return
                }
                // Project onto the original diagonal. Auto-fitting the preview must
                // never change the gesture's scale or amplify the following sample.
                let w = Double(edit.size.width)
                let h = Double(edit.size.height)
                let dx = Double(value.translation.width) * (handle == .topLeft || handle == .bottomLeft ? -1 : 1)
                let dy = Double(value.translation.height) * (handle == .topLeft || handle == .topRight ? -1 : 1)
                let factor = 1 + (dx * w + dy * h) / max(1, w * w + h * h)
                let limits = ScreenLayout.editableScales
                let proposed = (edit.initialScale * factor * 100).rounded() / 100
                edit.scale = min(limits.upperBound, max(limits.lowerBound, proposed))
                edit.preview = try? edit.original.resizingDevice(edit.device, scale: edit.scale,
                                                                handle: handle, ignoring: edit.unavailable)
                resize = edit
                model.layoutPreview.update(edit.preview, in: model)
            }
            .onEnded { _ in
                defer { resize = nil }
                guard let edit = resize, model.currentInputSceneKey == edit.scene,
                      model.routingLayout == edit.original,
                      model.unavailableLayoutDisplays(edit.original) == edit.unavailable else {
                    model.layoutPreview.cancelEditing()
                    return
                }
                guard edit.scale != edit.initialScale else { model.layoutPreview.finish(); return }
                applyScale(edit.scale, device: edit.device, layout: edit.original, handle: handle)
            }
    }

    private func previewMove(_ drag: ActiveDrag, dx: Double, dy: Double) {
        guard let layout = drag.frozenLayout, model.currentInputSceneKey == drag.frozenScene,
              model.routingLayout == layout, model.unavailableLayoutDisplays(layout) == drag.frozenUnavailable else {
            model.layoutPreview.cancelEditing()
            return
        }
        let preview = try? layout.movingDevice(deviceFingerprint: drag.deviceFingerprint, dx: dx, dy: dy,
                                              ignoring: drag.frozenUnavailable)
        model.layoutPreview.update(preview, in: model)
    }

    private func dragGesture(for screen: CanvasScreen, viewport: CanvasViewport) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.coordinateSpaceName))
            .updating($moving) { _, active, _ in active = true }
            .onChanged { value in
                selectedDevice = screen.deviceFingerprint
                canvasFocused = true
                let baseDrag: ActiveDrag
                if let existing = activeDrag, existing.deviceFingerprint == screen.deviceFingerprint {
                    baseDrag = existing
                } else {
                    let layout = model.routingLayout
                    baseDrag = ActiveDrag(
                        deviceFingerprint: screen.deviceFingerprint,
                        frozenScene: model.currentInputSceneKey,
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
                previewMove(next, dx: preview.dx, dy: preview.dy)
            }
            .onEnded { value in
                guard let finished = activeDrag else { return }
                let rawDX = Double(value.translation.width / max(0.001, finished.frozenViewport.scale))
                let rawDY = Double(value.translation.height / max(0.001, finished.frozenViewport.scale))
                let finalDX = finished.snap.snapped ? finished.snap.dx : rawDX
                let finalDY = finished.snap.snapped ? finished.snap.dy : rawDY
                let targetFingerprint = finished.deviceFingerprint
                activeDrag = nil
                previewMove(finished, dx: finalDX, dy: finalDY)
                model.layoutPreview.finish()
                Task {
                    guard model.currentInputSceneKey == finished.frozenScene,
                          model.routingLayout == finished.frozenLayout else { return }
                    await model.moveDeviceInScreenLayout(
                        deviceFingerprint: targetFingerprint,
                        dx: finalDX,
                        dy: finalDY
                    )
                }
            }
    }

    @ViewBuilder
    private func seamHighlights(viewport: CanvasViewport) -> some View {
        if let layout = resizePreview ?? model.routingLayout, activeDrag == nil {
            let unavailable = model.unavailableLayoutDisplays(layout)
            Canvas { context, _ in
                for seam in layout.allSeams() {
                    guard !unavailable.contains(seam.source),
                          !unavailable.contains(seam.target),
                          seam.source.deviceFingerprint < seam.target.deviceFingerprint,
                          let source = layout.display(seam.source) else { continue }
                    let active = model.inputControlling || seam.source.deviceFingerprint == selectedDevice ||
                        seam.target.deviceFingerprint == selectedDevice
                    let color = DFPalette.accent.opacity(active ? 1 : 0.55)
                    let width: CGFloat = active ? 4 : 2
                    var path = Path()
                    let frame = viewport.rect(for: CGRect(x: source.frame.x, y: source.frame.y,
                                                         width: source.frame.width, height: source.frame.height))
                    if seam.sourceEdge.isVertical {
                        let x = seam.sourceEdge == .right ? frame.maxX : frame.minX
                        path.move(to: CGPoint(x: x, y: CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.height))
                        path.addLine(to: CGPoint(x: x, y: CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.height))
                    } else {
                        let y = seam.sourceEdge == .below ? frame.maxY : frame.minY
                        path.move(to: CGPoint(x: CGFloat(seam.overlap.lower) * viewport.scale + viewport.offset.width, y: y))
                        path.addLine(to: CGPoint(x: CGFloat(seam.overlap.upper) * viewport.scale + viewport.offset.width, y: y))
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
                .fill(snapped ? DFPalette.systemAccent : DFPalette.warning)
                .frame(width: 6, height: 6)
            Text(snapped ? "已贴合边缘 · 松手保存位置" : "松手后自动贴合最近边缘")
                .font(DFType.caption.weight(.semibold))
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, 6)
        .dfGlassPill()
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
            var path = Path()
            var y: CGFloat = 8
            while y < size.height {
                var x: CGFloat = 8
                while x < size.width {
                    path.addEllipse(in: CGRect(x: x, y: y, width: 1, height: 1))
                    x += step
                }
                y += step
            }
            context.fill(path, with: .color(.primary.opacity(0.10)))
        }
        .background(Color.primary.opacity(0.018))
    }
}

// MARK: - 缺权限顶部引导条（授完权自动消失）

private struct InputMissingPermissionBanner: View {
    let openPermissions: () -> Void
    @ObservedObject private var permissions = PermissionCoordinator.shared
    @Environment(\.colorScheme) private var scheme

    private var missingAccessibility: Bool {
        !permissions.snapshot.isGranted(.accessibility)
    }

    private var missingMonitoring: Bool {
        !permissions.snapshot.isGranted(.inputMonitoring)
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
                        Text("允许后即可跨屏共享键鼠，可在「设置 → 常规」查看全部权限。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: DFSpace.s)
                    Button("前往授权") {
                        PermissionCoordinator.shared.ensurePermissions(.inputController)
                    }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    Button("全部权限") { openPermissions() }
                        .buttonStyle(.df(.plain, compact: true))
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.vertical, DFSpace.m)
                .background {
                    ZStack {
                        RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                            .fill(DFPalette.glassBlockFill(scheme))
                        RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                            .fill(DFPalette.warning.opacity(0.10))
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                        .strokeBorder(DFPalette.warning.opacity(0.32), lineWidth: 0.75)
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 6, y: 2)
            }
        }
        .onAppear { permissions.beginLiveObservation() }
        .onDisappear { permissions.endLiveObservation() }
    }
}

// MARK: - 被控端辅助功能权限提示（接收键鼠仅需辅助功能）

private struct ReceiverAccessibilityBanner: View {
    let openPermissions: () -> Void
    @ObservedObject private var permissions = PermissionCoordinator.shared
    @Environment(\.colorScheme) private var scheme

    private var missingAccessibility: Bool {
        !permissions.snapshot.isGranted(.accessibility)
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
                        Text("允许后，已配对电脑的鼠标和键盘才能操作这台 Mac。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: DFSpace.s)
                    Button("前往开启") {
                        PermissionCoordinator.shared.ensurePermissions(.inputReceiver)
                    }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    Button("权限设置") { openPermissions() }
                        .buttonStyle(.df(.plain, compact: true))
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, DFSpace.s + 2)
                .background {
                    ZStack {
                        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                            .fill(DFPalette.glassBlockFill(scheme))
                        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                            .fill(DFPalette.warning.opacity(0.10))
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(DFPalette.warning.opacity(0.32), lineWidth: 0.75)
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 6, y: 2)
            }
        }
        .onAppear { permissions.beginLiveObservation() }
        .onDisappear { permissions.endLiveObservation() }
    }
}

// MARK: - 场景标识胶囊与详情弹层（支持 Wi-Fi 与雷电直连场景）

private struct InputWifiIdentityPill: View {
    @ObservedObject var model: DevicesModel
    @State private var showingDetail = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var env: InputEnvironmentSnapshot? { model.inputEnvironment }
    private var sceneKey: InputSceneKey { env?.sceneKey ?? .defaultScene }
    private var isThunderboltScene: Bool {
        if case .thunderbolt = sceneKey { return true }
        return false
    }
    private var observedSSID: String? { env?.observedSSID }
    private var wifiGranted: Bool { model.wifiPermissionState.isGranted }
    private var adoptedFromPeer: Bool { env?.adoptedFromPeer == true }

    private struct PeerStatusRow: Identifiable {
        let id: String
        let name: String
        let status: PeerEnvironmentStatus
    }

    private func peerDisplayName(for fingerprint: String) -> String {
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

    private var sameDeskRows: [PeerStatusRow] {
        guard let env else { return [] }
        return env.peerStatuses
            .filter { $0.scope.isSameDesk }
            .map { PeerStatusRow(id: $0.fingerprint, name: peerDisplayName(for: $0.fingerprint), status: $0) }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private var otherNetworkRows: [PeerStatusRow] {
        guard let env else { return [] }
        return env.peerStatuses
            .filter { !$0.scope.isSameDesk }
            .map { PeerStatusRow(id: $0.fingerprint, name: peerDisplayName(for: $0.fingerprint), status: $0) }
            .sorted { lhs, rhs in
                let lhsOrder: Int = if case .sameLanDifferentSSID = lhs.status.scope { 0 } else { 1 }
                let rhsOrder: Int = if case .sameLanDifferentSSID = rhs.status.scope { 0 } else { 1 }
                if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
                return (lhs.name, lhs.id) < (rhs.name, rhs.id)
            }
    }

    private var preferredControllerName: String? {
        guard let preferred = env?.preferredControllerForCurrentScene else { return nil }
        return peerDisplayName(for: preferred)
    }

    private var summary: String {
        if let title = env?.sceneKey.displayTitle { return title }
        if let observedSSID { return observedSSID }
        return wifiGranted ? "未连接 Wi-Fi" : "未读取 Wi-Fi"
    }

    private var needsAttention: Bool {
        if !model.freeHandoffEnabled, env?.conflict == true { return true }
        return !wifiGranted && sceneKey == .defaultScene
    }

    private var pillIcon: DFLucideIcon {
        if needsAttention { return .alert }
        return isThunderboltScene ? .zap : .wifi
    }

    var body: some View {
        Button {
            showingDetail.toggle()
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                DFIcon(pillIcon, size: 12, lineWidth: 1.9)
                    .foregroundStyle(needsAttention ? DFPalette.warning : DFPalette.secondaryText(scheme))
                Text(summary)
                    .font(DFType.detail.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, DFSpace.s + 4)
            .frame(height: 30)
            .background {
                ZStack {
                    Capsule().fill(hovering ? DFPalette.glassSecondaryButtonHover(scheme) : DFPalette.glassSecondaryButtonFill(scheme))
                    if needsAttention {
                        Capsule().fill(DFPalette.warning.opacity(scheme == .dark ? 0.14 : 0.08))
                    }
                }
            }
            .overlay {
                Capsule().strokeBorder(
                    needsAttention
                        ? DFPalette.warning.opacity(0.32)
                        : (hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme)),
                    lineWidth: 0.75
                )
            }
            .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: hovering ? 6 : 3.5, y: 1.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel("当前场景标识：\(summary)")
        .popover(isPresented: $showingDetail, arrowEdge: .bottom) {
            detailPopover
                .padding(DFSpace.l)
                .frame(width: 400, alignment: .leading)
        }
    }

    private var detailPopover: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFIcon(isThunderboltScene ? .zap : .wifi, size: 14, lineWidth: 1.9)
                    .foregroundStyle(DFPalette.accent)
                Text("当前场景标识")
                    .font(DFType.section)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DFSpace.l, verticalSpacing: DFSpace.s) {
                GridRow {
                    label("本机读取")
                    localValue
                }
                GridRow {
                    label("场景判定")
                    sceneDecisionValue
                }
                if !model.freeHandoffEnabled {
                    GridRow {
                        label("首选主控")
                        HStack(spacing: DFSpace.s) {
                            Text(preferredControllerName ?? "当前场景未保存主控")
                                .font(DFType.detail)
                            if let storageKey = env?.sceneKey.storageKey, preferredControllerName != nil {
                                Button("清除记忆") {
                                    model.forgetSceneControllerRule(storageKey: storageKey)
                                }
                                .buttonStyle(.df(.plain, compact: true))
                            }
                        }
                    }
                }
                GridRow {
                    label("当前桌面")
                    sameDeskPeerList
                }
            }

            if !otherNetworkRows.isEmpty {
                DFDivider()
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    Text("其他网络在线")
                        .font(DFType.caption)
                        .dfSecondaryText()
                    ForEach(otherNetworkRows) { row in
                        otherNetworkPeerRow(row)
                    }
                    Text("其他网络设备仍可正常同步剪贴板、传输文件与远程控制。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DFSpace.xxs)
                }
            }

            if let message = env?.message, !message.isEmpty, !model.freeHandoffEnabled || env?.pendingTransition == true {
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
    private var sceneDecisionValue: some View {
        HStack(spacing: DFSpace.s) {
            if let title = env?.sceneKey.displayTitle {
                Text(title)
                    .font(isThunderboltScene ? DFType.detail.weight(.medium) : DFType.mono)
                    .textSelection(.enabled)
                if adoptedFromPeer {
                    Text("采用对端上报")
                        .font(DFType.caption)
                        .dfSecondaryText()
                } else if isThunderboltScene {
                    Text("雷电直连自动识别")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            } else {
                Text("默认场景")
                    .font(DFType.detail)
                    .dfSecondaryText()
            }
        }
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
                    .foregroundStyle(needsAttention ? DFPalette.warning : DFPalette.secondaryText(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Button("前往授权") {
                    showingDetail = false
                    PermissionCoordinator.shared.ensurePermissions(
                        .wifiEnvironment,
                        onAlreadyGranted: { model.wifiEnvironmentObserver?.refreshNow() },
                        onGrantedLater: { [weak model] in model?.wifiEnvironmentObserver?.refreshNow() }
                    )
                }
                .buttonStyle(.df(.secondary, compact: true))
            }
        } else {
            Text(isThunderboltScene
                ? "未连接 Wi-Fi；已通过雷电直连识别当前桌面"
                : "未连接 Wi-Fi；有线网络会采用对端上报的标识")
                .font(DFType.detail)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var sameDeskPeerList: some View {
        if sameDeskRows.isEmpty {
            Text("暂无；同桌面设备连接后会自动归入")
                .font(DFType.detail)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                ForEach(sameDeskRows) { row in
                    sameDeskPeerRow(row)
                }
            }
        }
    }

    @ViewBuilder
    private func sameDeskPeerRow(_ row: PeerStatusRow) -> some View {
        switch row.status.scope {
        case .sameDesk(.thunderboltDirect):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DFSpace.s) {
                    Text(row.name)
                        .font(DFType.detail)
                        .lineLimit(1)
                    HStack(spacing: 3) {
                        DFIcon(.zap, size: 11, lineWidth: 2)
                        Text("雷电直连 · 同桌面")
                    }
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.success)
                }
                if let ssid = row.status.ssid {
                    Text("Wi-Fi: \(ssid)")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .textSelection(.enabled)
                }
            }
        case .sameDesk(.sameSSID):
            HStack(spacing: DFSpace.s) {
                Text(row.name)
                    .font(DFType.detail)
                    .lineLimit(1)
                if let ssid = row.status.ssid {
                    Text(ssid)
                        .font(DFType.mono)
                        .textSelection(.enabled)
                }
                HStack(spacing: 3) {
                    DFIcon(.checkCircle, size: 11, lineWidth: 2)
                    Text("同场景")
                }
                .font(DFType.caption)
                .foregroundStyle(DFPalette.success)
            }
        case .sameDesk(.sameLanWired), .sameDesk(.sameLanIncluded), .sameDesk(.defaultLegacy):
            HStack(spacing: DFSpace.s) {
                Text(row.name)
                    .font(DFType.detail)
                    .lineLimit(1)
                if let ssid = row.status.ssid {
                    Text(ssid)
                        .font(DFType.mono)
                        .dfSecondaryText()
                        .textSelection(.enabled)
                }
                HStack(spacing: 3) {
                    DFIcon(.checkCircle, size: 11, lineWidth: 2)
                    Text("同桌面")
                }
                .font(DFType.caption)
                .foregroundStyle(DFPalette.success)
            }
        case .sameLanDifferentSSID, .otherLocation:
            EmptyView()
        }
    }

    @ViewBuilder
    private func otherNetworkPeerRow(_ row: PeerStatusRow) -> some View {
        switch row.status.scope {
        case let .sameLanDifferentSSID(ssid):
            HStack(alignment: .center, spacing: DFSpace.s) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DFSpace.xs + 2) {
                        Text(row.name)
                            .font(DFType.detail)
                            .lineLimit(1)
                        Text(ssid)
                            .font(DFType.mono)
                            .dfSecondaryText()
                            .textSelection(.enabled)
                    }
                    Text("同局域网不同 Wi-Fi")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
                Spacer(minLength: DFSpace.s)
                if model.showsInputLayout {
                    Button("加入桌面") {
                        model.addPeerToScreenLayout(row.status.fingerprint)
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                }
            }
            .padding(.vertical, 2)
        case let .otherLocation(ssid):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DFSpace.xs + 2) {
                    Text(row.name)
                        .font(DFType.detail)
                        .lineLimit(1)
                    if let ssid {
                        Text(ssid)
                            .font(DFType.mono)
                            .dfSecondaryText()
                            .textSelection(.enabled)
                    }
                }
                Text("其他网络 · 不参与当前跨屏")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
            .padding(.vertical, 2)
        case .sameDesk:
            EmptyView()
        }
    }
}
