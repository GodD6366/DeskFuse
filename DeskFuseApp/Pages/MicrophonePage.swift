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
    @State private var showLinkSettings = false
    @State private var linkPeer = ""
    @State private var route = MicrophoneRoute.automatic
    @State private var host = ""
    @State private var maintenancePresented = false
    @State private var readerAppNames: [String] = []
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        model.usesMicrophoneLink ? [] : model.orderedOnlineMicrophoneSessions(forProvider: effectiveSide == .provider)
    }

    private var featuredOnlineSessions: [DevicesPeerSession] {
        Array(onlineSessions.prefix(2))
    }

    private var session: DevicesPeerSession? {
        onlineSessions.first
    }

    private var selectedPeer: TrustedPeer? {
        model.usesMicrophoneLink ? model.linkPeer : session?.peer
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

    private var linkSettings: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            Text("麦克风连接方式").font(DFType.bodyMedium)
            Text("两台 Mac 推荐使用主连接。在线时保持音频通道待命，应用使用麦克风时才采集。连接 Windows 或使用独立通道时，请在两端选择彼此。")
                .fixedSize(horizontal: false, vertical: true)
            Picker("连接", selection: $linkPeer) {
                Text("主连接常驻（推荐）").tag("")
                ForEach(model.peers.filter { $0.status == .trusted }, id: \.deviceID) { peer in
                    Text(peer.name + " · " + String(peer.deviceID.fingerprint.prefix(6))).tag(peer.deviceID.fingerprint)
                }
            }
            if !linkPeer.isEmpty {
                Picker("传输", selection: $route) {
                    ForEach(MicrophoneRoute.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if effectiveSide == .receiver && route != .bluetooth {
                    TextField("提供端局域网 IP 或主机名", text: $host)
                    if route == .automatic {
                        Text("优先尝试局域网，地址留空或连接失败时使用蓝牙。")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                Button("应用") {
                    model.configureMicrophoneLink(peer: linkPeer, route: route, host: host)
                    showLinkSettings = false
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(!linkPeer.isEmpty && effectiveSide == .receiver && route == .lan
                    && host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onChange(of: linkPeer) { _, next in
            host = model.sessionForFingerprint(next)?.knownHintAddresses.first ?? ""
        }
        .frame(width: 320)
        .padding(DFSpace.l)
    }

    private var topControlsBar: some View {
        let side = effectiveSide
        let featured = featuredOnlineSessions
        return HStack(spacing: DFSpace.m) {
            Button(model.usesMicrophoneLink ? "独立连接 · " + model.linkRoute.rawValue : "主连接常驻") {
                linkPeer = model.linkPeer?.deviceID.fingerprint ?? ""
                route = model.linkRoute
                host = model.linkHost
                showLinkSettings = true
            }
            .buttonStyle(.df(.secondary, compact: true))
            .popover(isPresented: $showLinkSettings) { linkSettings }
            if model.usesMicrophoneLink {
                Button("切回主连接") {
                    model.configureMicrophoneLink(peer: "", route: .automatic, host: "")
                }
                .buttonStyle(.df(.secondary, compact: true))
            } else {
                BluetoothPairingButton(model: model)
            }
            if featured.count > 1 {
                ViewThatFits(in: .horizontal) {
                    onlineSpotlightBar(side: side, featured: featured).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            Spacer(minLength: 0)
            DFSegmented(
                options: [
                    (.receiver, "使用远端麦克风"),
                    (.provider, "共享本机麦克风"),
                ],
                selection: sideBinding
            )
            .frame(width: 248)
        }
    }

    private func onlineSpotlightBar(side: MicrophoneSide, featured: [DevicesPeerSession]) -> some View {
        HStack(spacing: DFSpace.xs) {
            ForEach(Array(featured.enumerated()), id: \.element.id) { index, item in
                let isCurrent = index == 0
                let isStreaming = side == .provider
                    ? item.audioSnapshot?.capture != nil
                    : (item.audioSnapshot?.playback != nil || model.audioPlaybackOwner === item)
                let roleTag = isCurrent
                    ? (isStreaming ? "正在使用" : "当前设备")
                    : "刚刚使用"
                let dotColor: Color = isCurrent
                    ? (isStreaming ? DFPalette.success : DFPalette.accent)
                    : DFPalette.tertiaryText(scheme)

                if side == .receiver && !isCurrent {
                    Button {
                        let fp = item.peer.deviceID.fingerprint
                        selectedPeerID = fp
                        model.selectMicrophoneSourcePeer(fp)
                    } label: {
                        spotlightChipContent(
                            name: item.peer.name,
                            roleTag: roleTag,
                            dotColor: dotColor,
                            isCurrent: isCurrent
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    spotlightChipContent(
                        name: item.peer.name,
                        roleTag: roleTag,
                        dotColor: dotColor,
                        isCurrent: isCurrent
                    )
                }
            }
        }
        .padding(.horizontal, DFSpace.xs)
        .padding(.vertical, 3)
        .dfGlassPill()
    }

    private func spotlightChipContent(
        name: String,
        roleTag: String,
        dotColor: Color,
        isCurrent: Bool
    ) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(name)
                .font(DFType.caption.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? Color.primary : DFPalette.secondaryText(scheme))
                .lineLimit(1)
            Text(roleTag)
                .font(DFType.tiny.weight(.medium))
                .foregroundStyle(isCurrent ? DFPalette.accent : DFPalette.tertiaryText(scheme))
                .lineLimit(1)
        }
        .padding(.horizontal, DFSpace.s)
        .frame(height: 24)
        .background(
            isCurrent ? DFPalette.glassActivePill(scheme) : Color.clear,
            in: Capsule()
        )
        .contentShape(Capsule())
    }

    // MARK: - Status Model (Concise, Zero Protocol Chatter)

    private enum StageVisualPhase: Equatable {
        case streaming
        case silent
        case negotiating
        case standby
        case warning
    }

    private struct StageStatus {
        let visual: StageVisualPhase
        let coreLabel: String
        let title: String
        let detail: String?
        let tone: DFTone
        let leftBroken: Bool
        let rightBroken: Bool
    }

    private func evaluateStatus(side: MicrophoneSide, level: Double) -> StageStatus {
        let snapshot = session?.audioSnapshot
        let phase = side == .provider ? snapshot?.capture : snapshot?.playback

        if Self.galleryPreviewStreaming || phase == .active {
            if side == .provider, snapshot?.muted == true {
                return StageStatus(
                    visual: .silent,
                    coreLabel: "已静音",
                    title: "已静音",
                    detail: nil,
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
            if level > 0.02 {
                return StageStatus(
                    visual: .streaming,
                    coreLabel: "\(decibels(for: level)) dB",
                    title: side == .provider ? "正在发送声音" : "正在接收声音",
                    detail: nil,
                    tone: .success,
                    leftBroken: false,
                    rightBroken: false
                )
            }
            return StageStatus(
                visual: .silent,
                coreLabel: "无声音",
                title: "已连接，暂无声音",
                detail: "请对着麦克风说话",
                tone: .neutral,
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

        if model.usesMicrophoneLink {
            let streaming = model.linkStreaming
            let muted = side == .provider && model.linkMuted
            return StageStatus(
                visual: streaming && !muted ? .streaming : .standby,
                coreLabel: muted ? "已静音" : (streaming ? "\(decibels(for: level)) dB" : (model.linkConnected ? "待命" : "待连接")),
                title: muted ? "已静音" : model.linkStatus,
                detail: model.linkConnected ? nil : "请检查两端的独立连接设置",
                tone: model.linkConnected ? .success : .neutral,
                leftBroken: !model.linkConnected, rightBroken: !model.linkConnected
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

        if let error = snapshot?.error ?? session?.audioError {
            return StageStatus(
                visual: .warning,
                coreLabel: "异常",
                title: "未能传输声音",
                detail: error,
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

    // MARK: - Spatial Sonic Arena

    private func sonicArena(side: MicrophoneSide) -> some View {
        let snapshot = session?.audioSnapshot
        let rawLevel = Double(side == .provider ? snapshot?.captureLevel ?? 0 : snapshot?.playbackLevel ?? 0)
        let level = Self.galleryPreviewStreaming ? 0.22 : (model.usesMicrophoneLink ? Double(model.linkLevel) : rawLevel)
        let status = evaluateStatus(side: side, level: level)
        let isMuted = side == .provider && (model.usesMicrophoneLink ? model.linkMuted : snapshot?.muted == true)
        let shouldAnimate = !reduceMotion
            && !Self.galleryPreviewStreaming
            && (status.visual == .streaming || status.visual == .negotiating)

        return GeometryReader { proxy in
            let size = proxy.size
            let compact = size.width < 820 || size.height < 470
            let cx = size.width * 0.5
            let cy = size.height * (compact ? 0.38 : 0.40)
            let span = min(max(size.width * 0.33, compact ? 242 : 284), 328)
            let leftCx = cx - span
            let rightCx = cx + span
            let pedestalRadius: CGFloat = compact ? 46 : 52
            let orbitRadius: CGFloat = compact ? 112 : 128
            let needleInnerRadius: CGFloat = compact ? 70 : 80
            let coreDiameter: CGFloat = compact ? 124 : 140
            let nodeWidth: CGFloat = compact ? 184 : 208

            ZStack(alignment: .topLeading) {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
                    let time = Self.galleryPreviewStreaming
                        ? 1.45
                        : timeline.date.timeIntervalSinceReferenceDate
                    Canvas(rendersAsynchronously: false) { context, canvasSize in
                        drawSonicField(
                            in: &context,
                            size: canvasSize,
                            cx: cx,
                            cy: cy,
                            leftCx: leftCx,
                            rightCx: rightCx,
                            pedestalRadius: pedestalRadius,
                            orbitRadius: orbitRadius,
                            needleInnerRadius: needleInnerRadius,
                            level: level,
                            visual: status.visual,
                            leftBroken: status.leftBroken,
                            rightBroken: status.rightBroken,
                            time: time
                        )
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                sourceHardwareNode(
                    side: side,
                    pedestalDiameter: pedestalRadius * 2,
                    status: status,
                    isMuted: isMuted
                )
                .frame(width: nodeWidth)
                .offset(x: leftCx - nodeWidth * 0.5, y: cy - pedestalRadius)

                centralCoreOrb(diameter: coreDiameter, status: status, isMuted: isMuted)
                    .frame(width: coreDiameter, height: coreDiameter)
                    .offset(x: cx - coreDiameter * 0.5, y: cy - coreDiameter * 0.5)

                destinationHardwareNode(
                    side: side,
                    pedestalDiameter: pedestalRadius * 2,
                    status: status
                )
                .frame(width: nodeWidth)
                .offset(x: rightCx - nodeWidth * 0.5, y: cy - pedestalRadius)

                stageCaptionCluster(side: side, status: status)
                    .frame(maxWidth: 460)
                    .position(x: cx, y: min(size.height - (compact ? 42 : 52), cy + orbitRadius + (compact ? 64 : 74)))
            }
        }
    }

    // MARK: - Canvas Acoustic Field Renderer

    private func drawSonicField(
        in ctx: inout GraphicsContext,
        size: CGSize,
        cx: CGFloat,
        cy: CGFloat,
        leftCx: CGFloat,
        rightCx: CGFloat,
        pedestalRadius: CGFloat,
        orbitRadius: CGFloat,
        needleInnerRadius: CGFloat,
        level: Double,
        visual: StageVisualPhase,
        leftBroken: Bool,
        rightBroken: Bool,
        time: Double
    ) {
        let streaming = visual == .streaming
        let isWarning = visual == .warning
        let boostedLevel = min(1.0, pow(max(level, 0), 0.52) * 1.25)
        let cadence = 0.58 + 0.26 * sin(time * 2.4) + 0.16 * sin(time * 5.1 + 0.8)
        let voiceEnergy = streaming ? max(0.18, min(1.0, boostedLevel * cadence + boostedLevel * 0.35)) : 0

        // 1. Source pedestal pickup ring during active voice
        if streaming, !reduceMotion {
            let pulse = (time * 0.65).truncatingRemainder(dividingBy: 1.0)
            let pPhase = pulse < 0 ? pulse + 1 : pulse
            let haloR = pedestalRadius + 4 + CGFloat(pPhase) * 18
            let alpha = (1 - pPhase) * 0.24 * (0.5 + 0.5 * voiceEnergy)
            let rect = CGRect(x: leftCx - haloR, y: cy - haloR, width: haloR * 2, height: haloR * 2)
            ctx.stroke(Path(ellipseIn: rect), with: .color(DFPalette.accent.opacity(alpha)), lineWidth: 1.4)
        }

        // 2. Concentric sound ripples around central ring
        if streaming {
            for idx in 0 ..< 3 {
                let rawPhase = reduceMotion
                    ? Double(idx + 1) / 4.0
                    : ((time * 0.42 + Double(idx) / 3.0).truncatingRemainder(dividingBy: 1.0))
                let phase = rawPhase < 0 ? rawPhase + 1 : rawPhase
                let r = needleInnerRadius - 2 + CGFloat(phase) * (orbitRadius - needleInnerRadius + 24)
                let alpha = sin(phase * .pi) * 0.17 * (0.55 + 0.45 * voiceEnergy)
                let color = idx.isMultiple(of: 2) ? DFPalette.accent : DFPalette.brandCyan
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                    with: .color(color.opacity(alpha)),
                    lineWidth: 1.25
                )
            }
        } else if visual == .negotiating {
            let start = Angle.radians(reduceMotion ? 0 : time * 2.5)
            var arc = Path()
            arc.addArc(center: CGPoint(x: cx, y: cy), radius: orbitRadius - 4,
                       startAngle: start, endAngle: start + .radians(.pi * 0.9), clockwise: false)
            ctx.stroke(arc, with: .color(DFPalette.accent.opacity(0.48)),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }

        // 3. Outer orbit guide arcs
        if isWarning {
            for seg in 0 ..< 6 {
                let a0 = Double(seg) / 6.0 * (.pi * 2) + 0.15
                var arc = Path()
                arc.addArc(center: CGPoint(x: cx, y: cy), radius: orbitRadius,
                           startAngle: .radians(a0), endAngle: .radians(a0 + 0.74), clockwise: false)
                ctx.stroke(arc, with: .color(DFPalette.warning.opacity(0.5)),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
        } else {
            for (start, end) in [(-Double.pi * 0.85, -Double.pi * 0.15), (Double.pi * 0.15, Double.pi * 0.85)] {
                var arc = Path()
                arc.addArc(center: CGPoint(x: cx, y: cy), radius: orbitRadius,
                           startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
                ctx.stroke(arc, with: .color(DFPalette.line(scheme)), lineWidth: 1)
            }
        }

        // 4. Co-axial dotted acoustic lead lines between pedestals and central ring
        drawLeadConduit(
            in: &ctx,
            x1: leftCx + pedestalRadius + 10,
            x2: cx - orbitRadius - 6,
            y: cy,
            broken: leftBroken,
            streaming: streaming,
            activeColor: DFPalette.accent,
            time: time
        )
        drawLeadConduit(
            in: &ctx,
            x1: cx + orbitRadius + 6,
            x2: rightCx - pedestalRadius - 10,
            y: cy,
            broken: rightBroken,
            streaming: streaming,
            activeColor: DFPalette.success,
            time: time + 0.25
        )

        // 5. 64 radial sound-pressure needles
        let needleCount = 64
        let maxExcursion: CGFloat = orbitRadius - needleInnerRadius - 14
        for idx in 0 ..< needleCount {
            let ratio = Double(idx) / Double(needleCount)
            let angle = ratio * (.pi * 2) - (.pi * 0.5)
            let length: CGFloat

            if streaming {
                let w1 = sin(angle * 3 - time * 3.8)
                let w2 = cos(angle * 5 + time * 5.2)
                let w3 = sin(angle * 9 - time * 7.1)
                let harmonic = max(0, 0.46 + 0.32 * w1 + 0.24 * w2 + 0.16 * w3)
                length = 6.5 + CGFloat(harmonic * voiceEnergy) * maxExcursion
            } else if visual == .negotiating {
                let wave = 0.5 + 0.5 * sin(angle * 2 - time * 4.2)
                length = 6 + CGFloat(wave) * 10
            } else if isWarning {
                length = idx.isMultiple(of: 8) ? 2.5 : 6
            } else {
                length = 5.8
            }

            let cosA = CGFloat(cos(angle))
            let sinA = CGFloat(sin(angle))
            let p1 = CGPoint(x: cx + cosA * needleInnerRadius, y: cy + sinA * needleInnerRadius)
            let p2 = CGPoint(x: cx + cosA * (needleInnerRadius + length), y: cy + sinA * (needleInnerRadius + length))

            var tick = Path()
            tick.move(to: p1)
            tick.addLine(to: p2)

            let color: Color
            if isWarning {
                color = DFPalette.warning.opacity(0.6)
            } else if streaming || visual == .negotiating {
                let norm = min(1, max(0, Double((length - 6) / max(1, maxExcursion))))
                color = (norm > 0.52 ? DFPalette.brandCyan : DFPalette.accent)
                    .opacity(0.38 + norm * 0.58)
            } else {
                color = DFPalette.line(scheme).opacity(1.4)
            }

            ctx.stroke(tick, with: .color(color), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
        }
    }

    private func drawLeadConduit(
        in ctx: inout GraphicsContext,
        x1: CGFloat,
        x2: CGFloat,
        y: CGFloat,
        broken: Bool,
        streaming: Bool,
        activeColor: Color,
        time: Double
    ) {
        guard x2 > x1 + 10 else { return }
        var line = Path()
        line.move(to: CGPoint(x: x1, y: y))
        line.addLine(to: CGPoint(x: x2, y: y))

        let strokeColor: Color = broken
            ? DFPalette.warning.opacity(0.58)
            : (streaming ? activeColor.opacity(0.45) : DFPalette.line(scheme).opacity(1.5))

        ctx.stroke(
            line,
            with: .color(strokeColor),
            style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: broken ? [2, 5] : [3.5, 4.5])
        )

        let endpointColor: Color = broken
            ? DFPalette.warning
            : (streaming ? activeColor : DFPalette.secondaryText(scheme).opacity(0.45))

        for ax in [x1, x2] {
            ctx.fill(
                Path(ellipseIn: CGRect(x: ax - 2.4, y: y - 2.4, width: 4.8, height: 4.8)),
                with: .color(endpointColor)
            )
        }

        if streaming, !broken, !reduceMotion {
            for slot in 0 ..< 2 {
                let raw = (time * 0.85 + Double(slot) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let progress = raw < 0 ? raw + 1 : raw
                let px = x1 + (x2 - x1) * CGFloat(progress)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: px - 2.8, y: y - 2.8, width: 5.6, height: 5.6)),
                    with: .color(activeColor)
                )
            }
        }
    }

    // MARK: - Central Ceramic Core Orb

    private func centralCoreOrb(diameter: CGFloat, status: StageStatus, isMuted: Bool) -> some View {
        let borderColor: Color = status.tone == .warning
            ? DFPalette.warning.opacity(0.45)
            : (status.visual == .streaming ? DFPalette.accent.opacity(0.28) : DFPalette.line(scheme))

        let iconColor: Color = switch status.tone {
        case .warning, .danger: DFPalette.warning
        case .success, .accent: DFPalette.accent
        case .neutral, .beta: DFPalette.secondaryText(scheme)
        }

        let icon: DFLucideIcon = isMuted
            ? .micOff
            : (status.tone == .warning ? .alert : .mic)

        return VStack(spacing: DFSpace.xs) {
            DFIcon(icon, size: 22)
                .foregroundStyle(iconColor)
            Text(status.coreLabel)
                .font(status.visual == .streaming ? DFType.metricSmall : DFType.title)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
        .frame(width: diameter, height: diameter)
        .background {
            Circle()
                .fill(DFPalette.glassSelectedBlockFill(scheme))
                .shadow(
                    color: status.visual == .streaming
                        ? DFPalette.glassSelectionShadow(scheme)
                        : DFPalette.glassHoverShadow(scheme),
                    radius: status.visual == .streaming ? 20 : 16,
                    y: 5
                )
        }
        .overlay {
            Circle()
                .strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 1)
        }
        .overlay {
            Circle()
                .strokeBorder(borderColor, lineWidth: status.visual == .streaming ? 1.5 : 0.75)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(status.title)，\(status.coreLabel)")
    }

    // MARK: - Left & Right Hardware Pedestal Nodes

    private func sourceHardwareNode(
        side: MicrophoneSide,
        pedestalDiameter: CGFloat,
        status: StageStatus,
        isMuted: Bool
    ) -> some View {
        let canPickPeer = side == .receiver && onlineSessions.count > 1
        let canPickAudioInput = side == .provider && !model.audioDevices.isEmpty
        let isInteractive = canPickPeer || canPickAudioInput
        let isStreaming = status.visual == .streaming && !isMuted
        let hasWarning = status.leftBroken || isMuted

        let titleText: String = side == .receiver
            ? (selectedPeer?.name ?? (model.peers.isEmpty ? "未配对设备" : "暂无在线设备"))
            : selectedLocalAudioDeviceName

        let subStatus: (text: String, tone: DFTone) = {
            if side == .receiver {
                if model.usesMicrophoneLink && !model.linkConnected { return ("等待连接", .neutral) }
                guard selectedPeer != nil else {
                    return model.peers.isEmpty ? ("尚未配对", .neutral) : ("等待设备上线", .neutral)
                }
                return isStreaming ? ("内置麦克风", .accent) : ("已连接", .success)
            } else {
                if !Self.galleryPreviewStreaming, permission != .authorized { return ("未授权麦克风", .warning) }
                if isMuted { return ("已静音", .warning) }
                return model.audioDeviceUID.isEmpty ? ("系统默认", .accent) : ("指定输入", .accent)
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
                        sourceHardwareArtwork(side: side, size: pedestalDiameter * 0.64)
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
                    sourceHardwareArtwork(side: side, size: pedestalDiameter * 0.64)
                } badge: {
                    DFIcon(isMuted ? .micOff : .mic, size: 12)
                }
            }

            Text("声音来源")
                .font(DFType.caption)
                .foregroundStyle(DFPalette.tertiaryText(scheme))
                .padding(.top, DFSpace.s + 2)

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
                    .padding(.vertical, 3)
                    .background(DFPalette.glassStagePillFill(scheme), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.dfPressScale)
                .padding(.top, 3)
                .accessibilityLabel("声音来源：\(titleText)")
            } else {
                Text(titleText)
                    .font(DFType.bodyMedium)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .padding(.top, DFSpace.xs)
            }

            nodeDotSubtitle(text: subStatus.text, tone: subStatus.tone)
                .padding(.top, 3)

            if side == .provider, model.usesMicrophoneLink {
                Button(isMuted ? "取消静音" : "静音") { model.linkMuted.toggle() }
                    .buttonStyle(.df(.secondary, compact: true))
                    .padding(.top, DFSpace.s)
            } else if side == .provider,
               Self.galleryPreviewStreaming || session?.audioSnapshot?.capture == .active,
               let session {
                Button(isMuted ? "取消静音" : "静音") {
                    Task { await session.setAudioMuted(!isMuted) }
                }
                .buttonStyle(.df(.secondary, compact: true))
                .padding(.top, DFSpace.s)
            }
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
                    (item.audioSnapshot?.playback != nil || model.audioPlaybackOwner === item) ? " · 正在使用" : " · 当前"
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
        let isStreaming = status.visual == .streaming
        let hasWarning = status.rightBroken
        let titleText = side == .receiver
            ? "本机 · DeskFuse Mic"
            : (selectedPeer?.name ?? (model.peers.isEmpty ? "未配对设备" : "暂无在线设备"))

        let subStatus: (text: String, tone: DFTone) = {
            if side == .receiver {
                guard let audioComponents else {
                    return ("虚拟输入", .neutral)
                }
                switch componentState {
                case .checking:
                    return ("检测中…", .neutral)
                case .installedCurrent:
                    return audioComponents.usesDefaultInput
                        ? ("系统默认输入", .success)
                        : ("可在应用内选用", .neutral)
                case .needsAudioRestart:
                    return ("待重启服务", .warning)
                case .upgradeAvailable:
                    return ("可升级", .warning)
                case .notInstalled, .needsRepair:
                    return ("未就绪", .warning)
                }
            } else {
                if model.usesMicrophoneLink && !model.linkConnected { return ("等待连接", .neutral) }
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
                        size: pedestalDiameter * 0.64
                    )
                } else {
                    DeviceProductIconView(
                        displayName: selectedPeer?.name ?? "MacBook Pro",
                        size: pedestalDiameter * 0.64
                    )
                }
            } badge: {
                Image(systemName: "waveform")
                    .font(DFType.icon(.small, weight: .semibold))
            }

            Text("接收声音")
                .font(DFType.caption)
                .foregroundStyle(DFPalette.tertiaryText(scheme))
                .padding(.top, DFSpace.s + 2)

            Text(titleText)
                .font(DFType.bodyMedium)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .padding(.top, DFSpace.xs)

            nodeDotSubtitle(text: subStatus.text, tone: subStatus.tone)
                .padding(.top, 3)

            if side == .receiver {
                if let readerLabel = activeReaderChipText {
                    DFStatusPill(text: readerLabel, tone: .success)
                        .padding(.top, DFSpace.s)
                } else if let audioComponents,
                          componentState == .installedCurrent,
                          audioComponents.ready,
                          !audioComponents.usesDefaultInput {
                    Button("设为系统默认") {
                        Task { await audioComponents.setDefaultInput() }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    .padding(.top, DFSpace.s)
                }
            }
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

    private func stageCaptionCluster(side: MicrophoneSide, status: StageStatus) -> some View {
        VStack(spacing: DFSpace.xs + 1) {
            Text(status.title)
                .font(DFType.pageTitle)
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.center)

            if let detail = status.detail {
                Text(detail)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            stagePrimaryAction(side: side, status: status)
                .padding(.top, DFSpace.xs)
        }
    }

    @ViewBuilder
    private func stagePrimaryAction(side: MicrophoneSide, status: StageStatus) -> some View {
        let snapshot = session?.audioSnapshot
        let active = Self.galleryPreviewStreaming || (side == .provider
            ? snapshot?.capture == .active : snapshot?.playback == .active)

        if active {
            EmptyView()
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
        } else if model.usesMicrophoneLink && model.linkPeer != nil {
            EmptyView()
        } else if session?.mainActive != true {
            Button("前往设备") { navigate(.devices) }
                .buttonStyle(.df(.secondary, compact: true))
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
