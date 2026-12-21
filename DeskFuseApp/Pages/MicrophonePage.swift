import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

private enum MicrophoneSide: String, Hashable {
    case receiver
    case provider
}

struct MicrophonePageView: View {
    /// Gallery-only preview overrides that do not open a microphone.
    @MainActor static var galleryPreviewStreaming = false
    @MainActor static var galleryPreviewSide: String?

    @ObservedObject var model: DevicesModel
    let navigate: (NativePage) -> Void
    let audioComponents: AudioComponentsModel?
    @Binding var showAudioSetup: Bool

    @AppStorage("df.native.microphone.side") private var storedSide: String = ""
    @AppStorage(DevicesModel.microphoneSourceKey) private var selectedPeerID: String = ""
    @State private var permission = NativeAudioCapture.microphonePermission
    @State private var componentState: AudioComponentsModel.InstallState = .checking
    @State private var maintenancePresented = false
    @State private var readerAppNames: [String] = []
    @Environment(\.colorScheme) private var scheme

    private var effectiveSide: MicrophoneSide {
        if let previewSide = Self.galleryPreviewSide, let parsed = MicrophoneSide(rawValue: previewSide) {
            return parsed
        }
        if let side = MicrophoneSide(rawValue: storedSide) {
            return side
        }
        if model.sessions.contains(where: { $0.audioSnapshot?.capture == .active }) {
            return .provider
        }
        return .receiver
    }

    private var sideBinding: Binding<MicrophoneSide> {
        Binding(
            get: { effectiveSide },
            set: { next in
                storedSide = next.rawValue
                if next == .provider {
                    closeMaintenance()
                    if NativeAudioCapture.microphonePermission != .authorized {
                        PermissionCoordinator.shared.ensurePermissions(
                            .microphoneProvider,
                            onGrantedLater: { [weak model] in
                                permission = NativeAudioCapture.microphonePermission
                                model?.microphoneDemandChanged()
                            }
                        )
                    }
                }
                model.microphoneDemandChanged()
            }
        )
    }

    private var localName: String {
        DevicesModel.localDeviceName()
    }

    private var onlineSessions: [DevicesPeerSession] {
        model.orderedOnlineMicrophoneSessions(forProvider: effectiveSide == .provider)
    }

    private var session: DevicesPeerSession? {
        onlineSessions.first
    }

    private var selectedPeer: TrustedPeer? {
        session?.peer
    }

    private var selectedLocalAudioDeviceName: String {
        if model.audioDeviceUID.isEmpty {
            return localName
        }
        return model.audioDevices.first(where: { $0.uid == model.audioDeviceUID })?.name ?? localName
    }

    private var isMaintenanceOpen: Bool {
        maintenancePresented || showAudioSetup
    }

    private var shouldTrackReaderApps: Bool {
        effectiveSide == .receiver && (model.microphoneInUse || session?.audioSnapshot?.playback == .active)
    }

    var body: some View {
        let side = effectiveSide
        ZStack {
            stageBackground

            VStack(spacing: 0) {
                topControlsBar
                    .padding(.horizontal, DFMetrics.pageInset)
                    .padding(.top, DFSpace.m)

                if let activeSession = session {
                    ObservedAudioSession(session: activeSession) {
                        sonicArena(side: side)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    sonicArena(side: side)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if let audioComponents, side == .receiver || isMaintenanceOpen {
                    bottomDriverDock(audioComponents: audioComponents)
                        .padding(.bottom, DFSpace.l)
                } else {
                    Spacer()
                        .frame(height: DFSpace.l)
                }
            }

            if isMaintenanceOpen, let audioComponents {
                Color.black.opacity(scheme == .dark ? 0.28 : 0.08)
                    .ignoresSafeArea()
                    .onTapGesture { closeMaintenance() }
                    .transition(.opacity)
                    .accessibilityHidden(true)

                VStack {
                    Spacer(minLength: DFSpace.xl)
                    AudioComponentsView(model: audioComponents, onClose: { closeMaintenance() })
                        .frame(width: 400)
                        .padding(.bottom, 66)
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
                }
                .padding(.horizontal, DFMetrics.pageInset)
                .zIndex(5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
        .task {
            if let audioComponents {
                await audioComponents.refresh()
                componentState = audioComponents.state
            }
        }
        .onAppear {
            model.refreshAudioDevices()
            permission = NativeAudioCapture.microphonePermission
            if let audioComponents {
                componentState = audioComponents.state
            }
            if showAudioSetup {
                maintenancePresented = true
            }
            refreshReaderApps()
            model.microphoneDemandChanged()
        }
        .onChange(of: showAudioSetup) { _, newValue in
            withMotion(DFMotion.snappy) {
                maintenancePresented = newValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = NativeAudioCapture.microphonePermission
            model.refreshAudioDevices()
            refreshReaderApps()
            if let audioComponents {
                Task { await audioComponents.refresh() }
            }
        }
        .onReceive(audioComponents?.$state.eraseToAnyPublisher() ?? Just(.checking).eraseToAnyPublisher()) {
            componentState = $0
        }
        .onReceive(PermissionCoordinator.shared.$snapshot) { _ in
            let next = NativeAudioCapture.microphonePermission
            if permission != next {
                permission = next
                model.microphoneDemandChanged()
            }
        }
        .task(id: shouldTrackReaderApps) {
            guard shouldTrackReaderApps else {
                readerAppNames = []
                return
            }
            while !Task.isCancelled {
                refreshReaderApps()
                try? await Task.sleep(for: .milliseconds(1200))
            }
        }
        .onDisappear {
            maintenancePresented = false
            showAudioSetup = false
        }
    }

    private func closeMaintenance() {
        withMotion(DFMotion.snappy) {
            maintenancePresented = false
            showAudioSetup = false
        }
    }

    private func refreshReaderApps() {
        guard shouldTrackReaderApps else {
            readerAppNames = []
            return
        }
        let processes = NativeVirtualMicrophoneUsageObserver.activeReaderProcesses()
        var names: [String] = []
        for proc in processes {
            let resolved: String
            if proc.bundleID == "com.apple.Sound-Settings.extension" {
                resolved = "系统声音设置"
            } else if let appName = NSRunningApplication(processIdentifier: proc.pid)?.localizedName, !appName.isEmpty {
                resolved = appName
            } else {
                resolved = "音频应用"
            }
            if !names.contains(resolved) {
                names.append(resolved)
            }
        }
        readerAppNames = names
    }

    // MARK: - Top Bar & Background

    private var stageBackground: some View {
        RadialGradient(
            colors: [
                DFPalette.systemAccent.opacity(scheme == .dark ? 0.08 : 0.05),
                Color.clear,
            ],
            center: .init(x: 0.5, y: 0.42),
            startRadius: 24,
            endRadius: 430
        )
        .ignoresSafeArea()
    }

    private var topControlsBar: some View {
        DFSegmented(
            options: [
                (.receiver, "使用远端麦克风"),
                (.provider, "共享本机麦克风"),
            ],
            selection: sideBinding
        )
        .frame(width: 312)
    }

    // MARK: - Status Model (Concise, Zero Protocol Chatter)

    private enum StageVisualPhase: Equatable {
        case streaming
        case silent
        case muted
        case negotiating
        case standby
        case warning
    }

    /// 同一份会话状态驱动标题、声路和两端的硬件提示。
    private struct StageStatus {
        let visual: StageVisualPhase
        let coreLabel: String
        let title: String
        let detail: String?
        let tone: DFTone
        let leftBroken: Bool
        let rightBroken: Bool

        var hasSignalPath: Bool { visual == .streaming || visual == .silent }
    }

    private func evaluateStatus(side: MicrophoneSide, level: Double) -> StageStatus {
        let snapshot = session?.audioSnapshot
        let phase = side == .provider ? snapshot?.capture : snapshot?.playback

        if Self.galleryPreviewStreaming || phase == .active {
            if side == .provider, snapshot?.muted == true {
                return StageStatus(
                    visual: .muted,
                    coreLabel: "已静音",
                    title: "本机麦克风已静音",
                    detail: "对方暂时听不到你的声音",
                    tone: .warning,
                    leftBroken: false,
                    rightBroken: false
                )
            }
            if side == .receiver, !Self.galleryPreviewStreaming, snapshot?.playbackReaderAttached != true {
                return StageStatus(
                    visual: .negotiating,
                    coreLabel: "接入中",
                    title: "正在接入 DeskFuse Mic",
                    detail: nil,
                    tone: .accent,
                    leftBroken: false,
                    rightBroken: false
                )
            }
            let audible = level > 0.02
            let detail: String
            if side == .receiver {
                let reader = activeReaderChipText ?? "应用正在使用"
                detail = audible ? "\(reader)本机的 DeskFuse Mic" : "\(reader)，请对着远端麦克风说话"
            } else {
                detail = audible ? "\(selectedPeer?.name ?? "对方") 正在使用这台 Mac 的麦克风" : "请对着本机麦克风说话"
            }
            return StageStatus(
                visual: audible ? .streaming : .silent,
                coreLabel: "\(decibels(for: level)) dB",
                title: audible ? (side == .provider ? "正在发送声音" : "正在接收声音") : "已接入，暂无声音",
                detail: detail,
                tone: audible ? .success : .warning,
                leftBroken: false,
                rightBroken: false
            )
        }

        if !model.microphoneEnabled {
            return StageStatus(
                visual: .warning,
                coreLabel: "已关闭",
                title: "麦克风共享已关闭",
                detail: nil,
                tone: .warning,
                leftBroken: true,
                rightBroken: true
            )
        }

        if side == .receiver, audioComponents != nil {
            switch componentState {
            case .checking:
                return StageStatus(
                    visual: .standby,
                    coreLabel: "检测中",
                    title: "正在检查 DeskFuse Mic",
                    detail: nil,
                    tone: .neutral,
                    leftBroken: false,
                    rightBroken: false
                )
            case .upgradeAvailable:
                return StageStatus(
                    visual: .warning,
                    coreLabel: "可升级",
                    title: "请升级虚拟麦克风",
                    detail: nil,
                    tone: .warning,
                    leftBroken: false,
                    rightBroken: true
                )
            case .needsAudioRestart:
                return StageStatus(
                    visual: .warning,
                    coreLabel: "待重启",
                    title: "DeskFuse Mic 未就绪",
                    detail: "重启系统音频服务后生效",
                    tone: .warning,
                    leftBroken: false,
                    rightBroken: true
                )
            case .notInstalled, .needsRepair:
                return StageStatus(
                    visual: .warning,
                    coreLabel: "未就绪",
                    title: componentState == .notInstalled ? "尚未安装 DeskFuse Mic" : "DeskFuse Mic 需要修复",
                    detail: nil,
                    tone: .warning,
                    leftBroken: false,
                    rightBroken: true
                )
            case .installedCurrent:
                break
            }
        }

        if side == .provider, permission != .authorized {
            return StageStatus(
                visual: .warning,
                coreLabel: "需权限",
                title: "需要麦克风权限",
                detail: nil,
                tone: .warning,
                leftBroken: true,
                rightBroken: false
            )
        }

        guard selectedPeer != nil, session?.mainActive == true else {
            let hasPairedPeers = !model.peers.isEmpty
            return StageStatus(
                visual: .standby,
                coreLabel: hasPairedPeers ? "待连接" : "未配对",
                title: hasPairedPeers ? "暂无在线设备" : "尚未配对设备",
                detail: hasPairedPeers ? "在线设备接入后会自动显示" : nil,
                tone: .neutral,
                leftBroken: hasPairedPeers ? (side == .receiver) : true,
                rightBroken: hasPairedPeers ? (side == .provider) : true
            )
        }

        if phase == .negotiating {
            return StageStatus(
                visual: .negotiating,
                coreLabel: "连接中",
                title: "正在连接麦克风",
                detail: nil,
                tone: .accent,
                leftBroken: false,
                rightBroken: false
            )
        }

        if snapshot?.error != nil || session?.audioError != nil {
            return StageStatus(
                visual: .warning,
                coreLabel: "异常",
                title: "未能传输声音",
                detail: "请重试，或通过反馈问题提交诊断信息",
                tone: .warning,
                leftBroken: false,
                rightBroken: true
            )
        }

        if session?.audioAvailable != true {
            return StageStatus(
                visual: .warning,
                coreLabel: "不支持",
                title: "对方版本不支持麦克风共享",
                detail: nil,
                tone: .warning,
                leftBroken: side == .receiver,
                rightBroken: side == .provider
            )
        }

        if side == .receiver && model.microphoneInUse {
            return StageStatus(
                visual: .negotiating,
                coreLabel: "连接中",
                title: "正在连接麦克风",
                detail: nil,
                tone: .accent,
                leftBroken: false,
                rightBroken: false
            )
        }

        return StageStatus(
            visual: .standby,
            coreLabel: "待机",
            title: side == .provider ? "等待对方使用" : "等待应用使用",
            detail: side == .provider ? nil : "在通话或录音应用中选择 DeskFuse Mic",
            tone: .neutral,
            leftBroken: false,
            rightBroken: false
        )
    }

    private func decibels(for level: Double) -> Int {
        let clamped = min(max(level, 0.001), 1.0)
        let db = Int((20.0 * log10(clamped)).rounded())
        return min(0, max(-48, db))
    }

    // MARK: - Signal path

    private func sonicArena(side: MicrophoneSide) -> some View {
        let snapshot = session?.audioSnapshot
        let rawLevel = Double(side == .provider ? snapshot?.captureLevel ?? 0 : snapshot?.playbackLevel ?? 0)
        let level = Self.galleryPreviewStreaming ? 0.22 : rawLevel
        let status = evaluateStatus(side: side, level: level)

        return GeometryReader { proxy in
            let compact = proxy.size.width < 820 || proxy.size.height < 540
            let diameter: CGFloat = compact ? 106 : 144
            let nodeWidth: CGFloat = compact ? 184 : 212
            let space = compact ? DFSpace.xl : DFSpace.xxxl
            VStack(spacing: 0) {
                Spacer(minLength: DFSpace.s)
                stageCaptionCluster(status)
                    .frame(maxWidth: 560, minHeight: compact ? 56 : 78)
                Spacer(minLength: DFSpace.l)
                HStack(alignment: .top, spacing: 0) {
                    sourceHardwareNode(side: side, pedestalDiameter: diameter, status: status)
                        .frame(width: nodeWidth)

                    VStack(spacing: 0) {
                        signalPath(status, level: level)
                            .id(side.rawValue + (selectedPeer?.deviceID.fingerprint ?? "") + model.audioDeviceUID)
                            .frame(height: diameter)
                            .padding(.horizontal, -(nodeWidth - diameter) / 2)
                        Text(status.coreLabel)
                            .font(status.hasSignalPath ? DFType.metric : DFType.title)
                            .monospacedDigit()
                            .frame(height: DFMetrics.controlHeight)
                            .padding(.top, DFSpace.xl + DFSpace.xl)
                        if status.hasSignalPath {
                            Text(side == .receiver ? "接收电平" : "发送电平")
                                .font(DFType.detail)
                                .dfSecondaryText()
                                .padding(.top, DFSpace.s)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    destinationHardwareNode(side: side, pedestalDiameter: diameter, status: status)
                        .frame(width: nodeWidth)
                }
                .frame(maxWidth: DFMetrics.focusMaxWidth)
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, space)
                Spacer(minLength: DFSpace.l)
                stagePrimaryAction(side: side, status: status)
                    .frame(height: DFMetrics.controlHeight)
                Spacer(minLength: DFSpace.s)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func signalPath(_ status: StageStatus, level: Double) -> some View {
        let connected = status.hasSignalPath
        return ZStack {
            GeometryReader { proxy in
                Path { path in
                    path.move(to: CGPoint(x: 0, y: proxy.size.height / 2))
                    path.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height / 2))
                }
                .stroke(style: StrokeStyle(lineWidth: 1.5, dash: connected ? [] : [3, 6]))
                .foregroundStyle(connected ? DFPalette.accent.opacity(0.32) : DFPalette.tertiaryText(scheme).opacity(0.5))
            }
            if connected {
                MicrophoneLevelTrace(level: level, preview: Self.galleryPreviewStreaming)
                    .padding(.horizontal, DFSpace.xxxl)
                DFIcon(.arrowRight, size: 20)
                    .foregroundStyle(DFPalette.accent)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, DFSpace.m)
            } else if status.visual == .negotiating {
                ProgressView().controlSize(.small)
                    .frame(width: 58, height: 58)
                    .background(DFPalette.glassBlockFill(scheme), in: Circle())
            } else {
                DFIcon(status.visual == .muted ? .micOff : (status.visual == .warning ? .alert : .mic), size: 24)
                    .foregroundStyle(status.tone.color)
                    .frame(width: 58, height: 58)
                    .background(DFPalette.glassBlockFill(scheme), in: Circle())
            }
        }
        .accessibilityHidden(true)
    }

    private func sourceHardwareNode(
        side: MicrophoneSide,
        pedestalDiameter: CGFloat,
        status: StageStatus
    ) -> some View {
        let isMuted = status.visual == .muted
        let canPickPeer = side == .receiver && onlineSessions.count > 1
        let canPickAudioInput = side == .provider && !model.audioDevices.isEmpty
        let isInteractive = canPickPeer || canPickAudioInput
        let isStreaming = status.hasSignalPath
        let hasWarning = status.leftBroken || isMuted

        let titleText: String = side == .receiver
            ? (selectedPeer?.name ?? (model.peers.isEmpty ? "未配对设备" : "暂无在线设备"))
            : selectedLocalAudioDeviceName

        let subStatus: (text: String, tone: DFTone) = {
            if side == .receiver {
                guard selectedPeer != nil else {
                    return model.peers.isEmpty ? ("尚未配对", .neutral) : ("等待设备上线", .neutral)
                }
                return ("远端麦克风", .neutral)
            } else {
                if !Self.galleryPreviewStreaming, permission != .authorized { return ("未授权麦克风", .warning) }
                if isMuted { return ("已静音", .warning) }
                return model.audioDeviceUID.isEmpty ? ("系统默认输入", .neutral) : ("\(localName)（本机）", .neutral)
            }
        }()

        return VStack(spacing: 0) {
            if isInteractive {
                Button {
                    popSourceContextMenu(side: side)
                } label: {
                    hardwarePedestal(
                        diameter: pedestalDiameter,
                        isStreaming: isStreaming,
                        hasWarning: hasWarning,
                        badgeTone: hasWarning ? .warning : (isStreaming ? .accent : .neutral)
                    ) {
                        sourceHardwareArtwork(side: side, size: pedestalDiameter * 0.78)
                    } badge: {
                        DFIcon(isMuted ? .micOff : .mic, size: 12)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换声音来源，当前为 \(titleText)")
            } else {
                hardwarePedestal(
                    diameter: pedestalDiameter,
                    isStreaming: isStreaming,
                    hasWarning: hasWarning,
                    badgeTone: hasWarning ? .warning : (isStreaming ? .accent : .neutral)
                ) {
                    sourceHardwareArtwork(side: side, size: pedestalDiameter * 0.78)
                } badge: {
                    DFIcon(isMuted ? .micOff : .mic, size: 12)
                }
            }

            Text("声音来源")
                .font(DFType.detail)
                .dfSecondaryText()
                .frame(height: DFSpace.l)
                .padding(.top, DFSpace.xl)

            if isInteractive {
                Button {
                    popSourceContextMenu(side: side)
                } label: {
                    HStack(spacing: DFSpace.xs) {
                        Text(titleText)
                            .font(DFType.bodyMedium)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(DFType.icon(.micro, weight: .semibold))
                            .dfSecondaryText()
                    }
                    .padding(.horizontal, DFSpace.s + 2)
                    .frame(minWidth: 138, minHeight: DFMetrics.controlHeight)
                    .background(DFPalette.glassStagePillFill(scheme), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.dfPressScale)
                .padding(.top, DFSpace.s)
                .accessibilityLabel("声音来源：\(titleText)")
            } else {
                Text(titleText)
                    .font(DFType.title)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .frame(height: DFMetrics.controlHeight)
                    .padding(.top, DFSpace.s)
            }

            nodeDotSubtitle(text: subStatus.text, tone: subStatus.tone)
                .padding(.top, DFSpace.s)
        }
    }

    private func popSourceContextMenu(side: MicrophoneSide) {
        let menu = NSMenu()
        if side == .receiver {
            let online = onlineSessions
            for (index, item) in online.enumerated() {
                let peer = item.peer
                let fp = peer.deviceID.fingerprint
                let suffix: String = if index == 0 {
                    (item.audioSnapshot?.playback == .active && item.audioSnapshot?.playbackReaderAttached == true) ? " · 正在使用" : " · 当前"
                } else if index == 1 {
                    " · 刚刚使用"
                } else {
                    ""
                }
                let itemMenu = NSMenuItem(
                    title: "\(peer.name)\(suffix)",
                    action: nil,
                    keyEquivalent: ""
                )
                itemMenu.state = (fp == selectedPeer?.deviceID.fingerprint) ? .on : .off
                itemMenu.representedObject = MenuActionBox { [weak model] in
                    selectedPeerID = fp
                    model?.selectMicrophoneSourcePeer(fp)
                }
                itemMenu.target = itemMenu.representedObject as AnyObject
                itemMenu.action = #selector(MenuActionBox.invoke)
                menu.addItem(itemMenu)
            }
        } else {
            let defaultItem = NSMenuItem(title: "系统默认（\(localName)）", action: nil, keyEquivalent: "")
            defaultItem.state = model.audioDeviceUID.isEmpty ? .on : .off
            defaultItem.representedObject = MenuActionBox { [weak model] in
                model?.audioDeviceUID = ""
            }
            defaultItem.target = defaultItem.representedObject as AnyObject
            defaultItem.action = #selector(MenuActionBox.invoke)
            menu.addItem(defaultItem)

            for device in model.audioDevices {
                let uid = device.uid
                let item = NSMenuItem(title: device.name, action: nil, keyEquivalent: "")
                item.state = (model.audioDeviceUID == uid) ? .on : .off
                item.representedObject = MenuActionBox { [weak model] in
                    model?.audioDeviceUID = uid
                }
                item.target = item.representedObject as AnyObject
                item.action = #selector(MenuActionBox.invoke)
                menu.addItem(item)
            }

            menu.addItem(.separator())
            let refreshItem = NSMenuItem(title: "刷新输入设备", action: nil, keyEquivalent: "")
            refreshItem.representedObject = MenuActionBox { [weak model] in
                model?.refreshAudioDevices()
            }
            refreshItem.target = refreshItem.representedObject as AnyObject
            refreshItem.action = #selector(MenuActionBox.invoke)
            menu.addItem(refreshItem)
        }

        if let event = NSApp.currentEvent, let view = NSApp.keyWindow?.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    @ViewBuilder
    private func sourceHardwareArtwork(side: MicrophoneSide, size: CGFloat) -> some View {
        if side == .receiver {
            DeviceProductIconView(displayName: selectedPeer?.name ?? "MacBook Pro", size: size)
        } else if model.audioDeviceUID.isEmpty {
            DeviceProductIconView(
                displayName: localName,
                modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                size: size
            )
        } else {
            DFIcon(.mic, size: size * 0.44)
                .foregroundStyle(DFPalette.accent)
        }
    }

    private func destinationHardwareNode(
        side: MicrophoneSide,
        pedestalDiameter: CGFloat,
        status: StageStatus
    ) -> some View {
        let isStreaming = status.hasSignalPath
        let hasWarning = status.rightBroken
        let titleText = side == .receiver
            ? "\(localName)（本机）"
            : (selectedPeer?.name ?? (model.peers.isEmpty ? "未配对设备" : "暂无在线设备"))

        let subStatus: (text: String, tone: DFTone) = {
            if side == .receiver {
                guard let audioComponents else {
                    return ("DeskFuse Mic", .neutral)
                }
                switch componentState {
                case .checking:
                    return ("检测中…", .neutral)
                case .installedCurrent:
                    return audioComponents.usesDefaultInput
                        ? ("DeskFuse Mic · 系统默认", .success)
                        : ("DeskFuse Mic", .neutral)
                case .needsAudioRestart:
                    return ("待重启服务", .warning)
                case .upgradeAvailable:
                    return ("可升级", .warning)
                case .notInstalled, .needsRepair:
                    return ("未就绪", .warning)
                }
            } else {
                guard selectedPeer != nil else {
                    return model.peers.isEmpty ? ("尚未配对", .neutral) : ("等待设备上线", .neutral)
                }
                return ("已连接", .success)
            }
        }()

        return VStack(spacing: 0) {
            hardwarePedestal(
                diameter: pedestalDiameter,
                isStreaming: isStreaming,
                hasWarning: hasWarning,
                badgeTone: hasWarning ? .warning : (isStreaming ? .success : .neutral)
            ) {
                if side == .receiver {
                    DeviceProductIconView(
                        displayName: localName,
                        modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                        size: pedestalDiameter * 0.78
                    )
                } else {
                    DeviceProductIconView(
                        displayName: selectedPeer?.name ?? "MacBook Pro",
                        size: pedestalDiameter * 0.78
                    )
                }
            } badge: {
                Image(systemName: "waveform")
                    .font(DFType.icon(.small, weight: .semibold))
            }

            Text("接收设备")
                .font(DFType.detail)
                .dfSecondaryText()
                .frame(height: DFSpace.l)
                .padding(.top, DFSpace.xl)

            Text(titleText)
                .font(DFType.title)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .frame(height: DFMetrics.controlHeight)
                .padding(.top, DFSpace.s)

            nodeDotSubtitle(text: subStatus.text, tone: subStatus.tone)
                .padding(.top, DFSpace.s)
        }
    }

    private var activeReaderChipText: String? {
        if let first = readerAppNames.first {
            return readerAppNames.count > 1
                ? "\(first) 等 \(readerAppNames.count) 个应用正在使用"
                : "\(first) 正在使用"
        }
        return nil
    }

    private func hardwarePedestal<Art: View, Badge: View>(
        diameter: CGFloat,
        isStreaming: Bool,
        hasWarning: Bool,
        badgeTone: DFTone,
        @ViewBuilder art: () -> Art,
        @ViewBuilder badge: () -> Badge
    ) -> some View {
        let strokeColor: Color = hasWarning
            ? DFPalette.warning.opacity(0.5)
            : (isStreaming ? badgeTone.color.opacity(0.45) : DFPalette.glassBlockBorder(scheme))

        let badgeBackground: Color = badgeTone == .neutral
            ? DFPalette.glassSelectedBlockFill(scheme)
            : badgeTone.color

        let badgeForeground: Color = badgeTone == .neutral
            ? DFPalette.secondaryText(scheme)
            : .white

        return ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle()
                    .fill(DFPalette.glassBlockFill(scheme))
                    .shadow(
                        color: isStreaming ? DFPalette.glassSelectionShadow(scheme) : DFPalette.glassAmbientShadow(scheme),
                        radius: 14,
                        y: 4
                    )
                Circle()
                    .strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.9)
                Circle()
                    .strokeBorder(strokeColor, lineWidth: isStreaming ? 1.25 : 0.75)
                art()
            }
            .frame(width: diameter, height: diameter)
            .background {
                Circle().stroke(strokeColor.opacity(0.30), lineWidth: 1)
                    .padding(-DFSpace.s)
            }

            ZStack {
                Circle()
                    .fill(badgeBackground)
                Circle()
                    .strokeBorder(DFPalette.glassSelectedBlockFill(scheme), lineWidth: 1.5)
                badge()
                    .foregroundStyle(badgeForeground)
            }
            .frame(width: 28, height: 28)
            .shadow(color: DFShadow.rowColor, radius: 3, y: 1)
            .offset(x: -2, y: -2)
            .accessibilityHidden(true)
        }
    }

    private func nodeDotSubtitle(text: String, tone: DFTone) -> some View {
        let dotColor: Color = switch tone {
        case .neutral: DFPalette.tertiaryText(scheme)
        case .accent: DFPalette.accent
        case .success: DFPalette.success
        case .warning, .beta: DFPalette.warning
        case .danger: DFPalette.danger
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(text)
                .font(DFType.caption)
                .dfSecondaryText()
                .lineLimit(1)
        }
    }

    // MARK: - Stage Caption & Contextual Action

    private func stageCaptionCluster(_ status: StageStatus) -> some View {
        VStack(spacing: DFSpace.s) {
            HStack(spacing: DFSpace.m) {
                Circle().fill(status.tone.color)
                    .frame(width: 10, height: 10)
                    .background(status.tone.softFill, in: Circle().inset(by: -5))
                Text(status.title)
                    .font(DFType.display)
            }
            if let detail = status.detail {
                Text(detail)
                    .font(DFType.body)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func stagePrimaryAction(side: MicrophoneSide, status: StageStatus) -> some View {
        let snapshot = session?.audioSnapshot
        let active = Self.galleryPreviewStreaming || (side == .provider
            ? snapshot?.capture == .active : snapshot?.playback == .active)

        if active {
            if side == .provider, let session {
                let muted = snapshot?.muted == true
                Button {
                    Task { await session.setAudioMuted(!muted) }
                } label: {
                    Label(muted ? "取消静音" : "静音", systemImage: muted ? "mic" : "mic.slash")
                        .frame(minWidth: 108)
                }
                .buttonStyle(.df(muted ? .primary : .secondary))
            }
        } else if !model.microphoneEnabled {
            Button("打开设置") { navigate(.settings) }
                .buttonStyle(.df(.secondary, compact: true))
        } else if side == .receiver, let audioComponents, componentState != .installedCurrent, componentState != .checking {
            switch componentState {
            case .notInstalled, .upgradeAvailable, .needsRepair:
                Button(audioComponents.primaryInstallTitle) {
                    Task { await audioComponents.perform(.install) }
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(!audioComponents.canInstall || audioComponents.busy)
            case .needsAudioRestart:
                Button("重启音频服务") {
                    Task { await audioComponents.perform(.restartAudio) }
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(audioComponents.busy)
            case .checking, .installedCurrent:
                EmptyView()
            }
        } else if side == .provider, permission != .authorized {
            permissionActionButton
        } else if session?.mainActive != true {
            Button("前往设备") { navigate(.devices) }
                .buttonStyle(.df(.secondary, compact: true))
        } else if side == .receiver, status.visual == .standby, let audioComponents,
                  componentState == .installedCurrent, audioComponents.ready, !audioComponents.usesDefaultInput {
            Button("设为系统默认输入") {
                Task { await audioComponents.setDefaultInput() }
            }
            .buttonStyle(.df(.secondary))
        } else if status.tone == .warning, let error = snapshot?.error ?? session?.audioError {
            HStack(spacing: DFSpace.s) {
                Button("重试") { model.retryMicrophonePlayback(for: session) }
                    .buttonStyle(.df(.primary, compact: true))
                Button("反馈问题") { DeskFuseSupport.feedback(error: error) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
        }
    }

    @ViewBuilder
    private var permissionActionButton: some View {
        if permission == .authorized {
            DFStatusPill(text: "已允许", tone: .success)
        } else {
            Button(permission == .notDetermined ? "请求权限" : "前往授权") {
                PermissionCoordinator.shared.ensurePermissions(
                    .microphoneProvider,
                    onAlreadyGranted: {
                        permission = NativeAudioCapture.microphonePermission
                        model.microphoneDemandChanged()
                    },
                    onGrantedLater: { [weak model] in
                        permission = NativeAudioCapture.microphonePermission
                        model?.microphoneDemandChanged()
                    }
                )
            }
            .buttonStyle(.df(permission == .notDetermined ? .primary : .secondary, compact: true))
        }
    }

    // MARK: - Bottom Floating Driver Dock

    private func bottomDriverDock(audioComponents: AudioComponentsModel) -> some View {
        let dockInfo: (text: String, tone: DFTone) = {
            if audioComponents.busy { return (audioComponents.busyMessage, .accent) }
            switch componentState {
            case .checking:
                return ("正在检测 DeskFuse Mic…", .neutral)
            case .installedCurrent:
                return ("DeskFuse Mic 已就绪", .success)
            case .upgradeAvailable:
                return ("DeskFuse Mic 有更新", .warning)
            case .needsAudioRestart:
                return ("DeskFuse Mic 待重启", .warning)
            case .notInstalled:
                return ("DeskFuse Mic 未安装", .warning)
            case .needsRepair:
                return ("DeskFuse Mic 需修复", .warning)
            }
        }()

        let dotColor: Color = switch dockInfo.tone {
        case .success: DFPalette.success
        case .warning, .beta: DFPalette.warning
        case .accent: DFPalette.accent
        case .danger: DFPalette.danger
        case .neutral: DFPalette.tertiaryText(scheme)
        }

        return HStack(spacing: DFSpace.m) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(dockInfo.text)
                    .font(DFType.detail.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
            }

            Button {
                withMotion(DFMotion.snappy) {
                    let next = !isMaintenanceOpen
                    maintenancePresented = next
                    showAudioSetup = next
                }
            } label: {
                HStack(spacing: DFSpace.xs) {
                    Text("驱动维护")
                        .font(DFType.caption.weight(.medium))
                    DFIcon(.chevronRight, size: 11)
                        .rotationEffect(.degrees(isMaintenanceOpen ? 90 : -90))
                }
                .foregroundStyle(Color.primary)
                .padding(.horizontal, DFSpace.s + 3)
                .frame(height: DFMetrics.compactControlHeight)
                .background(DFPalette.glassSecondaryButtonFill(scheme), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.dfPressScale)
            .accessibilityLabel("驱动维护")
        }
        .padding(.leading, DFSpace.l)
        .padding(.trailing, 7)
        .frame(height: 38)
        .dfGlassPill()
    }
}

/// 只使用会话已发布的电平，最新值居中，向两侧展开最近的变化。
private struct MicrophoneLevelTrace: View {
    let level: Double
    let preview: Bool
    private static let radius = 26
    @State private var samples: [Double] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let radius = Self.radius
            let step = size.width / CGFloat(2 * radius + 1)
            let width = min(4, step * 0.65)
            var trace = Path()
            for index in -radius...radius {
                let distance = abs(index)
                let value = samples.dropLast(distance).last ?? 0
                let strength = min(1, sqrt(max(0, value) * 2))
                let height = max(width, size.height * CGFloat(strength) * 0.86)
                let x = size.width / 2 + CGFloat(index) * step
                let rect = CGRect(x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)
                trace.addRoundedRect(in: rect, cornerSize: CGSize(width: width / 2, height: width / 2))
            }
            let colors = [DFPalette.accent.opacity(0.5), DFPalette.accent, DFPalette.systemAccent, DFPalette.accent.opacity(0.5)]
            context.fill(trace, with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
        }
        .onChange(of: level, initial: true) { _, value in
            if preview {
                // 静态图集没有连续的采集数据，使用固定的示意电平。
                samples = [0, 0.01, 0.03, 0.07, 0.02, 0.04, 0.12, 0.17, 0.08, 0.03, 0.05, 0.02,
                           0.01, 0.03, 0.08, 0.12, 0.07, 0.19, 0.32, 0.21, 0.11, 0.06, 0.13, 0.08, 0.19, 0.14, value]
            } else if reduceMotion || value == 0 {
                samples = [value]
            } else {
                samples = Array(samples.suffix(Self.radius)) + [value]
            }
        }
    }
}

@MainActor
private struct ObservedAudioSession<Content: View>: View {
    @ObservedObject var session: DevicesPeerSession
    let content: () -> Content

    var body: some View {
        let _ = session.audioSnapshot
        content()
    }
}

@MainActor
private final class MenuActionBox: NSObject {
    private let handler: @MainActor () -> Void

    init(_ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke() {
        handler()
    }
}
