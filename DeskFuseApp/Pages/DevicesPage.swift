import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

private let localSelectionID = "__local__"

struct DevicesPageView: View {
    @ObservedObject var model: DevicesModel
    @Binding var selection: String
    @State private var showingAdd = false
    @State private var forgetting: TrustedPeer?
    @State private var hoveredDeviceID: String?
    @State private var topologyPage = 0
    @Namespace private var deviceListNS
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let topologyPageSize = DevicesTopologyPlanner.pageSize

    let openRemote: ((NativePage) -> Void)?

    init(model: DevicesModel, selection: Binding<String>, openRemote: ((NativePage) -> Void)? = nil) {
        self.model = model
        self.openRemote = openRemote
        self._selection = selection
    }

    var body: some View {
        VStack(spacing: 0) {
            deviceSwitcherBar
            if !model.nearbyAddableDevices.isEmpty {
                nearbyBanner
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.snappy, value: model.nearbyAddableDevices.count)
        .background(Color.clear)
        .onChange(of: selection) { _, newValue in
            syncTopologyPage(for: newValue)
        }
        .onChange(of: model.peers.count) { _, _ in
            clampTopologyPage()
        }
        .task { await model.startDiscovery() }
        .onDisappear { model.stopDiscovery() }
        .sheet(isPresented: $showingAdd) {
            AddDeviceSheet(model: model)
        }
        .confirmationDialog("解除本机与这台设备的配对？", isPresented: Binding(
            get: { forgetting != nil },
            set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible) {
            if let peer = forgetting {
                Button("解除配对", role: .destructive) {
                    forgetting = nil
                    Task {
                        await model.forget(peer)
                        if selection == peer.deviceID.fingerprint {
                            selection = localSelectionID
                        }
                    }
                }
            }
            Button("取消", role: .cancel) { forgetting = nil }
        } message: {
            Text("本机将移除信任记录，并关闭当前会话。对端的记录需要在对端单独解除；之后重新配对即可恢复。")
        }
    }

    // MARK: - 顶部设备切换栏

    private var deviceSwitcherBar: some View {
        HStack(spacing: DFSpace.s) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    DFGlassCapsuleTrack(padding: 3, luminous: true) {
                        HStack(spacing: 2) {
                            switcherPill(
                                id: localSelectionID,
                                title: DevicesModel.localDeviceName(),
                                modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                                dotColor: model.identityReady ? DFPalette.success : DFPalette.warning,
                                reconnecting: false
                            ) {
                                selection = localSelectionID
                            }
                            .id(localSelectionID)

                            ForEach(orderedTopologyPeers, id: \.deviceID.fingerprint) { peer in
                                let session = model.session(for: peer)
                                let active = session?.mainActive == true
                                switcherPill(
                                    id: peer.deviceID.fingerprint,
                                    title: peer.name,
                                    modelIdentifier: nil,
                                    dotColor: active ? DFPalette.success : DFPalette.tertiaryText(scheme),
                                    reconnecting: session?.reconnecting == true
                                ) {
                                    selection = peer.deviceID.fingerprint
                                    if session == nil { _ = model.createSession(peer) }
                                }
                                .id(peer.deviceID.fingerprint)
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.never)
                .mask {
                    if orderedTopologyPeers.count > 3 {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(
                                colors: [Color.black, Color.black.opacity(0)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 22)
                        }
                    } else {
                        Rectangle()
                    }
                }
                .onChange(of: selection) { _, target in
                    withMotion(DFMotion.snappy) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }

            Spacer(minLength: DFSpace.s)

            Button { Task { await refresh() } } label: {
                DFIcon(.refreshCw, size: 13.5)
            }
            .buttonStyle(.dfGlassIcon(size: 30))
            .background(DFPalette.glassStageTrackFill(scheme), in: Circle())
            .overlay {
                Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
            }
            .accessibilityLabel("刷新设备")

            if model.peers.isEmpty {
                DFGlassPrimaryActionPill("添加电脑", icon: .plus, keycap: nil) {
                    showingAdd = true
                }
            } else {
                Button { showingAdd = true } label: {
                    HStack(spacing: 5) {
                        DFIcon(.plus, size: 12, lineWidth: 2.1)
                        Text("添加电脑")
                    }
                }
                .buttonStyle(.dfGlassSecondary)
            }
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .padding(.top, DFSpace.xs)
        .padding(.bottom, DFSpace.s)
    }

    private func switcherPill(
        id: String,
        title: String,
        modelIdentifier: String?,
        dotColor: Color,
        reconnecting: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let selected = selection == id
        let hovering = hoveredDeviceID == id
        return Button {
            withMotion(DFMotion.snappy) { action() }
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                DeviceProductIconView(
                    displayName: title,
                    modelIdentifier: modelIdentifier,
                    size: 19
                )
                Text(title)
                    .font(selected ? DFType.detail.weight(.semibold) : DFType.detail.weight(.medium))
                    .foregroundStyle(selected ? Color.primary : DFPalette.secondaryText(scheme))
                    .lineLimit(1)
                if reconnecting {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, DFSpace.s + 3)
            .frame(height: 28)
            .background {
                if selected {
                    Capsule()
                        .fill(DFPalette.glassActivePill(scheme))
                        .overlay {
                            Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1.5)
                        .matchedGeometryEffect(id: "device-switcher-pill", in: deviceListNS)
                } else if hovering {
                    Capsule()
                        .fill(DFPalette.glassSidebarHover(scheme))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hoveredDeviceID = $0 ? id : (hoveredDeviceID == id ? nil : hoveredDeviceID) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var nearbyBanner: some View {
        ScrollView(.horizontal) {
            HStack(spacing: DFSpace.s) {
                ForEach(model.nearbyAddableDevices) { device in
                    HStack(spacing: DFSpace.s) {
                        DeviceProductIconView(displayName: device.name, size: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.name)
                                .font(DFType.detail.weight(.medium))
                                .lineLimit(1)
                            Text(device.purpose == .pairing ? "同一网络 · 可配对" : "同一网络 · 在线")
                                .font(DFType.tiny)
                                .dfSecondaryText()
                        }
                        Button("添加") {
                            Task { await model.connectDiscovered(device) }
                        }
                        .buttonStyle(.df(.primary, compact: true))
                        .disabled(!model.canInitiatePairing)
                    }
                    .padding(.horizontal, DFSpace.m)
                    .padding(.vertical, DFSpace.s)
                    .background {
                        ZStack {
                            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                                .fill(DFPalette.glassBlockFill(scheme))
                            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                                .fill(DFPalette.glassSelectionWash(scheme))
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                            .strokeBorder(DFPalette.systemAccent.opacity(0.28), lineWidth: 0.75)
                    }
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 6, y: 2)
                }
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.bottom, DFSpace.s)
        }
        .scrollIndicators(.never)
    }

    // MARK: - 主内容区

    /// The topology stage stays mounted across device switches; only the highlight and
    /// the identity line change. The content below swaps per selection.
    private var detailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                localHeroStage

                ZStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: DFSpace.m) { selectionContent }
                        .id(selection)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: selection)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.xs)
            .padding(.bottom, DFSpace.l)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.clear)
    }

    @ViewBuilder
    private var selectionContent: some View {
        if let peer = selectedPeer {
            if let openRemote {
                HStack(spacing: DFSpace.s) {
                    Button { openRemote(.remoteDesktop) } label: {
                        Label("远程桌面", systemImage: "display")
                    }
                    .buttonStyle(.dfGlassSecondary)
                    Button { openRemote(.remoteApplications) } label: {
                        Label("远程应用", systemImage: "macwindow.on.rectangle")
                    }
                    .buttonStyle(.dfGlassSecondary)
                    Spacer()
                }
            }
            if let session = model.session(for: peer) {
                PeerDetailView(model: model, peer: peer, session: session, forget: { forgetting = peer })
            } else {
                UnmanagedPeerDetailView(model: model, peer: peer, forget: { forgetting = peer })
            }
        } else {
            localDetailContent
        }
    }

    private var selectedPeer: TrustedPeer? {
        guard selection != localSelectionID else { return nil }
        return model.peers.first { $0.deviceID.fingerprint == selection }
    }

    // MARK: - 本机中心舞台与 Bento 网格

    /// 在线设备优先排在前列，确保多设备（含 > 6 台）场景下活跃链路优先出现在拱桥首屏。
    private var orderedTopologyPeers: [TrustedPeer] {
        DevicesTopologyPlanner.orderedPeers(model.peers) { peer in
            peerTopologyPriority(peer)
        }
    }

    private func peerTopologyPriority(_ peer: TrustedPeer) -> Int {
        guard let session = model.session(for: peer) else { return 2 }
        if session.mainActive { return 0 }
        if session.reconnecting { return 1 }
        return 2
    }

    private var topologyPageCount: Int {
        DevicesTopologyPlanner.pageCount(peerCount: orderedTopologyPeers.count)
    }

    private var currentTopologyPage: Int {
        DevicesTopologyPlanner.clampedPage(topologyPage, peerCount: orderedTopologyPeers.count)
    }

    private var visibleTopologyPeers: [TrustedPeer] {
        DevicesTopologyPlanner.pageSlice(orderedTopologyPeers, page: currentTopologyPage)
    }

    private func syncTopologyPage(for targetSelection: String) {
        guard targetSelection != localSelectionID else { return }
        guard let targetPage = DevicesTopologyPlanner.pageIndex(
            for: targetSelection,
            in: orderedTopologyPeers
        ) else {
            return
        }
        if targetPage != topologyPage {
            withMotion(DFMotion.snappy) { topologyPage = targetPage }
        }
    }

    private func clampTopologyPage() {
        let clamped = DevicesTopologyPlanner.clampedPage(topologyPage, peerCount: orderedTopologyPeers.count)
        if topologyPage != clamped {
            topologyPage = clamped
        }
    }

    private var localDetailContent: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            if let error = model.error {
                DFNotice(tone: .warning, title: "配对未完成", message: error)
            }
            if let error = model.connectionError {
                DFNotice(tone: .warning, title: "连接未建立", message: error)
            }
            if let error = model.discoveryError {
                DFNotice(tone: .warning, title: "设备发现暂不可用", message: error,
                         actionTitle: "重新扫描", action: { Task { await model.startDiscovery(restart: true) } })
            }
            localBentoGrid
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var localHeroStage: some View {
        let pagePeers = visibleTopologyPeers
        let stageHeight: CGFloat = pagePeers.count >= 3 ? 228 : 212
        let focused = selectedPeer?.deviceID.fingerprint
        let onlineCount = model.peers.filter { model.session(for: $0)?.mainActive == true }.count

        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                GeometryReader { geometry in
                    let w = geometry.size.width
                    let h = geometry.size.height
                    let layout = computeTopologyLayout(width: w, height: h, peers: pagePeers)
                    let segments = layout.segments.map { segment in
                        var copy = segment
                        copy.dimmed = focused != nil && segment.id != focused
                        return copy
                    }

                    ZStack(alignment: .topLeading) {
                        // 本机中枢柔光底晕（自适应浅色/深色系统外观）
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        DFPalette.systemAccent.opacity(scheme == .dark ? 0.14 : 0.08),
                                        Color.clear,
                                    ],
                                    center: .center,
                                    startRadius: 10,
                                    endRadius: 118
                                )
                            )
                            .frame(width: 236, height: 236)
                            .position(layout.localCenter)
                            .allowsHitTesting(false)

                        DeviceLinkCanvasView(segments: segments)
                            .frame(width: w, height: h)
                            .animation(reduceMotion ? nil : DFMotion.snappy, value: focused)
                            .animation(reduceMotion ? nil : DFMotion.snappy, value: currentTopologyPage)

                        localHubNode(focused: focused, onlineCount: onlineCount)
                            .position(layout.localCenter)

                        if pagePeers.isEmpty {
                            addSatelliteCard(width: layout.cardWidth)
                                .position(layout.addCenter)
                        } else {
                            ForEach(Array(zip(pagePeers, layout.peerCenters)), id: \.0.deviceID.fingerprint) { peer, center in
                                satellitePeerCard(peer, focused: focused, width: layout.cardWidth)
                                    .position(center)
                            }
                        }
                    }
                }
                .frame(height: stageHeight)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.top, DFSpace.m)
            .padding(.bottom, topologyPageCount > 1 ? DFSpace.xs : DFSpace.s)

            if topologyPageCount > 1 {
                topologyPaginationBar
                    .padding(.bottom, DFSpace.m)
            }

            DFGlassDivider()

            selectionFooterBar(onlineCount: onlineCount)
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.vertical, DFSpace.m)
                .animation(reduceMotion ? nil : DFMotion.snappy, value: selection)
        }
        .frame(maxWidth: .infinity)
        .dfCard(radius: DFRadius.glassInner)
    }

    private func localHubNode(focused: String?, onlineCount: Int) -> some View {
        let isLocalFocused = focused == nil
        let subtitle: String = {
            if model.peers.isEmpty {
                return model.identityReady ? "本机中枢 · 运行中" : "正在读取身份…"
            }
            return "本机中枢 · \(onlineCount)/\(model.peers.count) 台在线"
        }()

        return Button {
            withMotion(DFMotion.snappy) { selection = localSelectionID }
        } label: {
            HStack(spacing: DFSpace.s + 2) {
                DeviceProductIconView(
                    displayName: DevicesModel.localDeviceName(),
                    modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                    size: 36,
                    statusTint: model.identityReady ? DFPalette.success : DFPalette.warning
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(subtitle)
                        .font(DFType.tiny.weight(.medium))
                        .foregroundStyle(isLocalFocused ? DFPalette.accent : DFPalette.secondaryText(scheme))
                        .lineLimit(1)
                    Text(DevicesModel.localDeviceName())
                        .font(DFType.detail.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
            .frame(width: 224, height: 56)
            .dfGlassBlock(cornerRadius: DFRadius.panel, selected: isLocalFocused)
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.panel, style: .continuous))
        }
        .buttonStyle(.dfPressScale)
    }

    private var topologyPaginationBar: some View {
        let total = topologyPageCount
        let page = currentTopologyPage
        let totalPeers = orderedTopologyPeers.count

        return HStack(spacing: DFSpace.s) {
            DFGlassCapsuleTrack(padding: 3, luminous: true) {
                HStack(spacing: DFSpace.xs) {
                    Button {
                        withMotion(DFMotion.snappy) {
                            topologyPage = max(0, page - 1)
                        }
                    } label: {
                        DFIcon(.chevronLeft, size: 12.5)
                    }
                    .buttonStyle(.dfGlassIcon(size: 24))
                    .disabled(page == 0)
                    .accessibilityLabel("上一页设备")

                    HStack(spacing: 4) {
                        ForEach(0..<total, id: \.self) { index in
                            let active = index == page
                            Button {
                                withMotion(DFMotion.snappy) { topologyPage = index }
                            } label: {
                                Capsule()
                                    .fill(active ? DFPalette.systemAccent : DFPalette.tertiaryText(scheme).opacity(0.38))
                                    .frame(width: active ? 18 : 6, height: 6)
                                    .padding(.vertical, 6)
                                    .padding(.horizontal, 2)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("第 \(index + 1) 页")
                        }
                    }
                    .padding(.horizontal, DFSpace.xs)

                    Text("第 \(page + 1)/\(total) 页 · 共 \(totalPeers) 台")
                        .font(DFType.tiny.weight(.medium))
                        .monospacedDigit()
                        .dfSecondaryText()
                        .padding(.trailing, DFSpace.xs)

                    Button {
                        withMotion(DFMotion.snappy) {
                            topologyPage = min(total - 1, page + 1)
                        }
                    } label: {
                        DFIcon(.chevronRight, size: 12.5)
                    }
                    .buttonStyle(.dfGlassIcon(size: 24))
                    .disabled(page >= total - 1)
                    .accessibilityLabel("下一页设备")
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func selectionFooterBar(onlineCount: Int) -> some View {
        if let peer = selectedPeer {
            if let session = model.session(for: peer) {
                PeerIdentityHeader(peer: peer, session: session)
            } else {
                HStack(spacing: DFSpace.s) {
                    Text(peer.name)
                        .font(DFType.title)
                        .lineLimit(1)
                    DFStatusPill(text: "已配对 · 尚未建立会话", tone: .neutral)
                    Spacer(minLength: DFSpace.s)
                }
            }
        } else {
            HStack(spacing: DFSpace.s) {
                Text(DevicesModel.localDeviceName())
                    .font(DFType.title)
                    .lineLimit(1)
                DFStatusPill(
                    text: model.identityReady ? "运行中 · \(friendlyOSVersion)" : "正在读取身份…",
                    tone: model.identityReady ? .success : .warning
                )
                Spacer(minLength: DFSpace.s)
                if !model.peers.isEmpty {
                    DFGlassMicroBadge("在线 \(onlineCount) / \(model.peers.count) 台", luminous: true)
                }
            }
        }
    }

    private func linkInfo(for peer: TrustedPeer) -> (medium: DeviceLinkMedium, badge: String?, reconnecting: Bool) {
        let session = model.session(for: peer)
        let active = session?.mainActive == true
        let iface = session?.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let medium = DeviceLinkMedium.resolve(kind: session?.activeRouteDisplayKind, interfaceName: iface, active: active)
        let badge: String?
        if active {
            if let rtt = session?.controlRoundTripMilliseconds {
                let rttText = rtt == 0 ? "<1 ms" : "\(rtt) ms"
                badge = "\(medium.label) · \(rttText)"
            } else {
                badge = medium.label
            }
        } else if session?.reconnecting == true {
            badge = "重连中"
        } else {
            badge = nil
        }
        return (medium, badge, session?.reconnecting == true)
    }

    private func computeTopologyLayout(width: CGFloat, height: CGFloat, peers: [TrustedPeer]) -> DevicesTopologyLayout {
        let descriptors = peers.map { peer -> DevicesTopologyPeerDescriptor in
            let info = linkInfo(for: peer)
            return DevicesTopologyPeerDescriptor(
                id: peer.deviceID.fingerprint,
                medium: info.medium,
                badgeText: info.badge,
                reconnecting: info.reconnecting
            )
        }
        return DevicesTopologyPlanner.layout(width: width, height: height, peers: descriptors)
    }

    private func addSatelliteCard(width: CGFloat) -> some View {
        Button {
            showingAdd = true
        } label: {
            HStack(spacing: DFSpace.s + 2) {
                DFIcon(.plusCircle, size: 20, lineWidth: 1.5)
                    .foregroundStyle(DFPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("添加另一台电脑")
                        .font(DFType.detail.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("同一局域网自动发现")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s + 2)
            .frame(width: width)
            .background {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(DFPalette.glassBlockSubtle(scheme).opacity(scheme == .dark ? 0.55 : 0.72))
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1.5)
            }
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .strokeBorder(DFPalette.glassBlockBorder(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        }
        .buttonStyle(.dfPressScale)
    }

    private func satellitePeerCard(_ peer: TrustedPeer, focused: String?, width: CGFloat) -> some View {
        let session = model.session(for: peer)
        let active = session?.mainActive == true
        let isFocused = focused == peer.deviceID.fingerprint
        let dimmed = focused != nil && !isFocused
        let statusText: String = {
            if let session, session.mainActive {
                let transport = session.mainSnapshot?.transport == .quic ? "QUIC" : "TCP"
                return "\(transport) · 在线"
            }
            if session?.reconnecting == true { return "正在重连" }
            return "离线"
        }()

        return Button {
            withMotion(DFMotion.snappy) { selection = peer.deviceID.fingerprint }
            if session == nil { _ = model.createSession(peer) }
        } label: {
            HStack(spacing: DFSpace.s + 2) {
                DeviceProductIconView(
                    displayName: peer.name,
                    size: width >= 180 ? 32 : 28,
                    statusTint: active ? DFPalette.success : nil
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name)
                        .font(DFType.detail.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(statusText)
                        .font(DFType.caption)
                        .foregroundStyle(active ? DFPalette.success : DFPalette.secondaryText(scheme))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s + 2)
            .frame(width: width)
            .dfGlassBlock(cornerRadius: DFRadius.card, selected: isFocused)
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        }
        .buttonStyle(.dfPressScale)
        .opacity(dimmed ? 0.58 : 1)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: focused)
    }

    private var localBentoGrid: some View {
        let onlineCount = model.peers.filter { model.session(for: $0)?.mainActive == true }.count
        let topInterfaces = Array(model.networkInterfaces.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }.prefix(2))

        return HStack(alignment: .top, spacing: DFSpace.m) {
            // 卡片 1：已配对设备
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(spacing: DFSpace.xs + 2) {
                    DFIcon(.laptop, size: 13).dfSecondaryText()
                    Text("已配对设备").font(DFType.caption.weight(.medium)).dfSecondaryText()
                    Spacer()
                }
                .frame(height: 26)

                HStack(alignment: .firstTextBaseline, spacing: DFSpace.xs) {
                    Text("\(onlineCount)")
                        .font(DFType.metric)
                    Text("/ \(model.peers.count) 台在线")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }

                Spacer(minLength: 0)

                if model.peers.isEmpty {
                    Button("添加电脑") { showingAdd = true }
                        .buttonStyle(.df(.secondary, compact: true))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DFSpace.xs) {
                            ForEach(orderedTopologyPeers, id: \.deviceID.fingerprint) { peer in
                                let active = model.session(for: peer)?.mainActive == true
                                Button {
                                    withMotion(DFMotion.snappy) { selection = peer.deviceID.fingerprint }
                                } label: {
                                    HStack(spacing: DFSpace.xs + 2) {
                                        Circle()
                                            .fill(active ? DFPalette.success : DFPalette.tertiaryText(scheme))
                                            .frame(width: 6, height: 6)
                                        Text(peer.name)
                                            .font(DFType.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                        DFIcon(.chevronRight, size: 11).dfSecondaryText()
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.dfPressScale)
                            }
                        }
                    }
                    .scrollIndicators(orderedTopologyPeers.count > 3 ? .automatic : .never)
                    .frame(maxHeight: 84)

                    if orderedTopologyPeers.count > 3 {
                        Text("共 \(orderedTopologyPeers.count) 台 · 向下滚动查看全部")
                            .font(DFType.tiny)
                            .dfSecondaryText()
                    }
                }
            }
            .padding(DFSpace.m)
            .frame(maxWidth: .infinity, minHeight: 136, alignment: .topLeading)
            .dfCard()

            // 卡片 2：键鼠协同
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(spacing: DFSpace.xs + 2) {
                    DFIcon(.keyboard, size: 13).dfSecondaryText()
                    Text("键鼠协同").font(DFType.caption.weight(.medium)).dfSecondaryText()
                    Spacer()
                }
                .frame(height: 26)

                Text(localInputHeadline)
                    .font(DFType.title)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Text(localInputDetail)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DFSpace.m)
            .frame(maxWidth: .infinity, minHeight: 136, alignment: .topLeading)
            .dfCard()

            // 卡片 3：局域网发现
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(spacing: DFSpace.xs + 2) {
                    DFIcon(.wifi, size: 13).dfSecondaryText()
                    Text("局域网发现").font(DFType.caption.weight(.medium)).dfSecondaryText()
                    Spacer()
                    Button {
                        Task { await model.startDiscovery(restart: true) }
                    } label: {
                        DFIcon(.refreshCw, size: 12)
                    }
                    .buttonStyle(.dfIcon(size: 26))
                    .accessibilityLabel("重新扫描局域网设备")
                }
                .frame(height: 26)

                Text(discoveryHeadline)
                    .font(DFType.title)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if topInterfaces.isEmpty {
                    Text(model.nearbyAddableDevices.isEmpty ? "同一局域网设备会自动显示" : "发现 \(model.nearbyAddableDevices.count) 台附近设备")
                        .font(DFType.caption)
                        .dfSecondaryText()
                } else {
                    HStack(spacing: DFSpace.xs) {
                        ForEach(topInterfaces) { iface in
                            DFGlassMicroBadge(iface.title, luminous: true)
                        }
                    }
                }
            }
            .padding(DFSpace.m)
            .frame(maxWidth: .infinity, minHeight: 136, alignment: .topLeading)
            .dfCard()
        }
    }

    private var friendlyOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    private var localInputHeadline: String {
        if let owner = model.controlSession { return "控制 \(owner.peer.name)" }
        if let owner = model.receiveOwner { return "接收 \(owner.peer.name)" }
        return model.screenCrossing ? "自动跨屏已开启" : "键鼠在本机"
    }

    private var localInputDetail: String {
        if model.controlSession != nil {
            return "当前正将本机键鼠输入发送至对端设备。"
        }
        if model.receiveOwner != nil {
            return "当前正接收来自远端设备的键鼠控制。"
        }
        return model.screenCrossing ? "光标移出屏幕边缘时自动切换设备。" : "配对并排列屏幕位置后即可跨屏控制。"
    }

    private var discoveryHeadline: String {
        if model.discovering && !model.discoveryReady && model.discoveryError == nil {
            return "正在扫描…"
        }
        if model.discoveryReady {
            return model.nearbyAddableDevices.isEmpty ? "正在监听局域网" : "发现 \(model.nearbyAddableDevices.count) 台设备"
        }
        return "未开启"
    }

    private func refresh() async {
        model.refreshSessions()
        if !model.identityReady { await model.start() }
        await model.startDiscovery(restart: true)
    }
}

// MARK: - 已配对设备详情

private struct PeerDetailView: View {
    @ObservedObject var model: DevicesModel
    let peer: TrustedPeer
    @ObservedObject var session: DevicesPeerSession
    let forget: () -> Void
    @State private var editingAddress = false
    @State private var host = ""
    @State private var port = ""
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeIssueMessage: String? {
        if let featureError = session.inputError ?? session.clipboardError ?? session.transferError ?? session.audioError {
            return featureError
        }
        if session.reconnecting { return nil }
        return session.mainError
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            if let error = activeIssueMessage {
                DFNotice(
                    tone: .warning,
                    title: "设备遇到问题",
                    message: error,
                    actionTitle: !session.mainActive && session.canReconnect ? "重新连接" : nil,
                    action: !session.mainActive && session.canReconnect ? { Task { await session.reconnect() } } : nil
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            DFAdaptiveColumns(sideWidth: 344, mainMinWidth: 420, spacing: DFSpace.m, equalHeight: true) {
                routeCard
                sideColumn
            }
        }
    }

    // MARK: - 两栏等高卡片（左：连接与路由；右：信息与同步 + 局域网更新 + 解绑）

    private var routeCard: some View {
        routeSection
            .padding(DFMetrics.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .dfCard(radius: DFRadius.glassInner)
    }

    private var sideColumn: some View {
        let updates = model.runtime?.updates
        let hasPeerRelation = updates.map { $0.relation(for: peer.deviceID.fingerprint) != .none } == true
        let showUpdates = updates != nil && (
            (session.mainActive && session.updatesAvailable && updates?.channel.allowsPeerSharing == true)
            || hasPeerRelation
            || updates?.pushMessages[peer.deviceID.fingerprint] != nil
        )

        return VStack(alignment: .leading, spacing: 0) {
            // Clipboard always syncs; only a legacy per-peer pause gets a resume row.
            if session.clipboardSyncPaused, session.canChangeClipboardSync {
                infoAndSyncSection
                    .padding(DFMetrics.cardPadding)
                DFGlassDivider()
            }

            if let updates, showUpdates {
                PeerUpdateSection(
                    updates: updates,
                    peerID: peer.deviceID.fingerprint,
                    session: session
                )
                .padding(DFMetrics.cardPadding)
            } else {
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    DFSectionLabel("局域网更新", icon: .download)
                    Text(session.mainActive ? "已连接，等待版本信息同步。" : "连接建立后可直接在局域网内同步应用版本。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(DFMetrics.cardPadding)
            }

            Spacer(minLength: DFSpace.s)

            DFGlassDivider()

            HStack(spacing: DFSpace.s) {
                Text("配对于 \(peer.trustedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(1)
                Spacer(minLength: DFSpace.s)
                Button("解除配对…", role: .destructive, action: forget)
                    .buttonStyle(.df(.destructive, compact: true))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .padding(.vertical, DFSpace.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dfCard(radius: DFRadius.glassInner)
    }

    // MARK: - 连接与路由

    private struct RouteRowItem: Identifiable {
        let id: String
        let active: Bool
        let interfaceName: String?
        let endpoint: String
        let source: String
        let path: String
        let status: String
        let rttMs: UInt64?
        let isLowestLatency: Bool
        let canSwitch: Bool
    }

    private var routeItems: [RouteRowItem] {
        var items: [RouteRowItem] = []
        let activeInterfaces = session.activeInterfaceNames.filter { !NativeNetworkInterfaces.isSystemVirtualInterface($0) }
        let activeIface = activeInterfaces.first
        let transport = session.mainSnapshot?.transport == .quic ? "QUIC" : "TCP"
        let probedByName = Dictionary(
            session.probedRoutes.map { ($0.interfaceName, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let lowestReachableIface = session.probedRoutes
            .filter { $0.reachable && $0.rttMilliseconds != nil }
            .sorted { ($0.rttMilliseconds ?? UInt64.max, $0.rank, $0.interfaceName) < ($1.rttMilliseconds ?? UInt64.max, $1.rank, $1.interfaceName) }
            .first?.interfaceName

        var activeEndpointText: String?
        if session.mainActive {
            let ifaceLabel: String = {
                if let name = activeIface {
                    if let kind = model.interfaceKind(name) { return "\(kind) · \(name)" }
                    return name
                }
                return session.activeRouteDisplayKind ?? ""
            }()
            let endpoint = session.activeRemoteEndpoint
                ?? (ifaceLabel.isEmpty ? "局域网直连" : ifaceLabel)
            activeEndpointText = endpoint
            let localIP = activeIface.flatMap { name in
                probedByName[name]?.localAddress ?? model.ipv4Interfaces.first(where: { $0.name == name })?.address
            }
            let pathText = [endpoint == ifaceLabel ? nil : ifaceLabel, localIP.map { "本机 \($0)" }]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            let source = session.manualAddress != nil ? "手动地址 · \(transport)" : "局域网 · \(transport)"
            let measuredRTT = activeIface.flatMap { probedByName[$0]?.rttMilliseconds } ?? session.controlRoundTripMilliseconds
            items.append(RouteRowItem(
                id: "active",
                active: true,
                interfaceName: activeIface,
                endpoint: endpoint,
                source: source,
                path: pathText,
                status: "当前连接",
                rttMs: measuredRTT,
                isLowestLatency: activeIface != nil && activeIface == lowestReachableIface,
                canSwitch: false
            ))
        }

        let localIPv4s = model.ipv4Interfaces.isEmpty
            ? NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: model.networkInterfaces)
            : model.ipv4Interfaces
        let seenSet = Set(model.interfacesSeen(for: peer.deviceID))

        var candidateRows: [RouteRowItem] = []
        for ipv4 in localIPv4s {
            if session.mainActive, ipv4.name == activeIface { continue }
            let probed = probedByName[ipv4.name]
            let peerAddress = probed?.remoteAddress
            let endpointText = peerAddress.map { "\($0)（\(ipv4.title)）" } ?? "\(ipv4.title) · \(ipv4.address)"
            let statusText: String = {
                if let probed {
                    if probed.reachable {
                        return ipv4.name == lowestReachableIface ? "最低延迟" : "可用"
                    }
                    if session.peerRouteAdvertisement != nil {
                        return "不可达"
                    }
                }
                if seenSet.contains(ipv4.name) { return "已发现" }
                return "本机 IPv4"
            }()
            let pathText = peerAddress != nil ? "本机 \(ipv4.address)" : "未探测到同网段对端"
            let allowSwitch = session.canSwitchRoute && (probed?.reachable == true || session.peerRouteAdvertisement == nil)
            candidateRows.append(RouteRowItem(
                id: "ipv4-\(ipv4.id)",
                active: false,
                interfaceName: ipv4.name,
                endpoint: endpointText,
                source: ipv4.title,
                path: pathText,
                status: statusText,
                rttMs: probed?.rttMilliseconds,
                isLowestLatency: ipv4.name == lowestReachableIface,
                canSwitch: allowSwitch
            ))
        }

        candidateRows.sort { lhs, rhs in
            let lRTT = lhs.rttMs ?? UInt64.max
            let rRTT = rhs.rttMs ?? UInt64.max
            if lRTT != rRTT { return lRTT < rRTT }
            let lRank = model.networkInterfaces.first(where: { $0.name == lhs.interfaceName })?.rank ?? 3
            let rRank = model.networkInterfaces.first(where: { $0.name == rhs.interfaceName })?.rank ?? 3
            return (lRank, lhs.endpoint) < (rRank, rhs.endpoint)
        }
        items.append(contentsOf: candidateRows)

        if let manual = session.manualAddress {
            let manualEndpoint = "\(manual.host):\(manual.port)"
            if manualEndpoint != activeEndpointText {
                items.append(RouteRowItem(
                    id: "manual-\(manualEndpoint)",
                    active: false,
                    interfaceName: nil,
                    endpoint: manualEndpoint,
                    source: "手动配置",
                    path: "",
                    status: session.mainActive ? "备用" : "待连接",
                    rttMs: nil,
                    isLowestLatency: false,
                    canSwitch: false
                ))
            }
        }
        return items
    }

    private var routeSection: some View {
        let items = routeItems
        let interfaces = model.networkInterfaces.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
        var pickerOptions: [(value: String, title: String)] = [
            (value: "", title: "自动 · 最低延迟")
        ]
        for iface in interfaces {
            pickerOptions.append((value: iface.name, title: "仅 \(iface.title)"))
        }
        if !model.selectedNetworkInterface.isEmpty,
           !interfaces.contains(where: { $0.name == model.selectedNetworkInterface }) {
            pickerOptions.append((value: model.selectedNetworkInterface, title: "\(model.selectedNetworkInterface)（当前不可用）"))
        }

        let primaryItems = items.filter { $0.status != "不可达" }
        let unreachableItems = items.filter { $0.status == "不可达" }
        let collapseUnreachable = !primaryItems.isEmpty && !unreachableItems.isEmpty

        return VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFSectionLabel("链路", icon: .arrowUpDown)
                if !primaryItems.isEmpty {
                    DFGlassMicroBadge("\(primaryItems.count) 条可达", tint: DFPalette.success)
                }
                Spacer(minLength: DFSpace.xs)
                DFMenuPicker(
                    accessibilityLabel: "优先链路",
                    options: pickerOptions,
                    selection: Binding(
                        get: { model.selectedNetworkInterface },
                        set: { model.selectNetworkInterface($0) }
                    ),
                    width: 162
                )
                .disabled(model.busy || model.hasAttempt)
                Button {
                    model.interfaceInventory.refresh()
                    Task {
                        await model.startDiscovery(restart: true)
                        session.probeAllIPv4Routes(autoUpgrade: true)
                    }
                } label: {
                    DFIcon(.refreshCw, size: 13)
                }
                .buttonStyle(.dfGlassIcon(size: 28))
                .accessibilityLabel("刷新链路")
            }

            if items.isEmpty {
                Text("暂未发现连接地址")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .padding(.vertical, DFSpace.s)
            } else {
                VStack(spacing: DFSpace.xs + 2) {
                    ForEach(collapseUnreachable ? primaryItems : items) { item in
                        routeRow(item)
                    }
                }
            }

            if session.canSwitchRoute, routeMismatch {
                Button("按所选链路重新连接") { Task { _ = await session.reconnectOnSelectedRoute() } }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    .disabled(session.busy)
            }

            if !session.mainActive {
                DFGlassDivider()
                inlineRecoveryActions
            }

            Spacer(minLength: 0)

            if collapseUnreachable {
                DFGlassDivider()
                unreachableRoutesStrip(unreachableItems)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func unreachableRoutesStrip(_ items: [RouteRowItem]) -> some View {
        HStack(spacing: DFSpace.s) {
            Text("其他接口")
                .font(DFType.tiny.weight(.medium))
                .dfSecondaryText()
                .fixedSize(horizontal: true, vertical: false)

            ScrollView(.horizontal) {
                HStack(spacing: DFSpace.xs + 2) {
                    ForEach(items) { item in
                        let title: String = {
                            if let name = item.interfaceName {
                                let kind = model.interfaceKind(name) ?? item.source
                                return kind.contains(name) ? kind : "\(kind) \(name)"
                            }
                            return item.source
                        }()
                        HStack(spacing: 4) {
                            DFIcon(routeMedium(for: item)?.icon ?? .wifi, size: 10.5)
                                .foregroundStyle(DFPalette.tertiaryText(scheme))
                            Text(title)
                                .font(DFType.tiny.weight(.medium))
                                .dfSecondaryText()
                                .lineLimit(1)
                            Text("不可达")
                                .font(DFType.tiny)
                                .foregroundStyle(DFPalette.warning.opacity(0.9))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, DFSpace.s)
                        .padding(.vertical, 3.5)
                        .background(DFPalette.glassStagePillFill(scheme), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    private var inlineRecoveryActions: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                Button("更改地址") {
                    if !editingAddress {
                        host = session.manualAddress?.host ?? ""
                        port = session.manualAddress?.port ?? ""
                    }
                    withMotion(DFMotion.snappy) { editingAddress.toggle() }
                }
                Button("重新发现") { Task { await session.rediscoverAddress() } }
            }
            if editingAddress {
                HStack(spacing: DFSpace.s) {
                    TextField("对端 IPv4 或主机名", text: $host).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $port).textFieldStyle(.roundedBorder).frame(width: 84)
                    Button("连接") { Task { await model.connect(peer, host: host, port: port, replacingAddress: true) } }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .buttonStyle(.df(.secondary, compact: true))
        .disabled(session.busy)
        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.snappy, value: editingAddress)
    }

    private func routeMedium(for item: RouteRowItem) -> DeviceLinkMedium? {
        guard let name = item.interfaceName else { return nil }
        return DeviceLinkMedium.resolve(kind: model.interfaceKind(name), interfaceName: name, active: true)
    }

    /// Icon-led row: medium glyph + medium name + interface tag, latency on the right.
    private func routeRow(_ item: RouteRowItem) -> some View {
        let medium = routeMedium(for: item)
        let unreachable = item.status == "不可达"
        let tint: Color = unreachable ? DFPalette.tertiaryText(scheme) : (medium?.tint ?? DFPalette.secondaryText(scheme))
        let title: String = {
            if let name = item.interfaceName { return model.interfaceKind(name) ?? item.source }
            return item.source
        }()

        return HStack(spacing: DFSpace.m) {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(tint.opacity(scheme == .dark ? 0.22 : 0.14))
                DFIcon(medium?.icon ?? .link, size: 14)
                    .foregroundStyle(tint)
            }
            .frame(width: 28, height: 28)

            HStack(spacing: 6) {
                Text(title)
                    .font(DFType.body)
                    .foregroundStyle(unreachable ? DFPalette.secondaryText(scheme) : Color.primary)
                if let name = item.interfaceName, !title.contains(name) {
                    Text(name)
                        .font(DFType.caption)
                        .monospaced()
                        .dfSecondaryText()
                }
                if item.active {
                    routeBadge("当前", tint: DFPalette.accent)
                } else if item.isLowestLatency {
                    routeBadge("最快", tint: DFPalette.success)
                }
            }
            .lineLimit(1)

            Spacer(minLength: DFSpace.s)

            if item.canSwitch, let ifaceName = item.interfaceName, !unreachable {
                Button("切换") {
                    Task { _ = await session.switchToInterface(ifaceName) }
                }
                .buttonStyle(.dfGlassSecondary(compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(session.busy)
            }

            Group {
                if let rtt = item.rttMs {
                    Text(rtt == 0 ? "<1 ms" : "\(rtt) ms")
                        .foregroundStyle(item.isLowestLatency || item.active ? DFPalette.success : DFPalette.secondaryText(scheme))
                } else {
                    Text(unreachable ? "不可达" : "—")
                        .foregroundStyle(unreachable ? DFPalette.warning : DFPalette.tertiaryText(scheme))
                }
            }
            .font(DFType.detail.monospacedDigit())
            .frame(minWidth: 44, alignment: .trailing)

            RouteLatencyBars(
                level: RouteLatencyBars.level(rtt: item.rttMs, unreachable: unreachable),
                tint: unreachable ? DFPalette.warning : tint
            )
        }
        .padding(.horizontal, DFSpace.s)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
                .fill(item.active ? DFPalette.glassSelectionWash(scheme) : Color.clear)
        )
        .overlay {
            if item.active {
                RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
                    .strokeBorder(DFPalette.systemAccent.opacity(0.24), lineWidth: DFMetrics.hairline)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
    }

    private func routeBadge(_ text: String, tint: Color) -> some View {
        DFGlassMicroBadge(text, tint: tint)
    }

    private var routeMismatch: Bool {
        let selected = model.selectedNetworkInterface
        if !selected.isEmpty {
            return session.routeInterface != selected
        }
        guard let active = session.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) }) else {
            return false
        }
        let activeRank = model.networkInterfaces.first(where: { $0.name == active })?.rank
            ?? (active.hasPrefix("bridge") ? 0 : 3)
        let seen = model.interfacesSeen(for: peer.deviceID)
        let seenHigher = seen.contains { name in
            guard !NativeNetworkInterfaces.isSystemVirtualInterface(name) else { return false }
            let rank = model.networkInterfaces.first(where: { $0.name == name })?.rank
                ?? (name.hasPrefix("bridge") ? 0 : 3)
            return rank < activeRank
        }
        if seenHigher { return true }
        let hasProbedReachable = session.probedRoutes.contains(where: { $0.reachable && $0.rttMilliseconds != nil })
        if hasProbedReachable {
            return MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
                activeInterfaceName: active,
                activeRTTMilliseconds: session.controlRoundTripMilliseconds,
                selectedInterfaceName: "",
                canSwitchRoute: session.canSwitchRoute,
                isManualEndpoint: session.manualAddress != nil,
                isBusyOrStreaming: false,
                probedRoutes: session.probedRoutes,
                availableInterfaces: model.networkInterfaces,
                attemptedTokens: []
            ) != nil
        }
        return MainRouteUpgradePolicy.preferredUpgradeCandidate(
            activeInterfaceName: active,
            selectedInterfaceName: "",
            canSwitchRoute: session.canSwitchRoute,
            isManualEndpoint: session.manualAddress != nil,
            isBusyOrStreaming: false,
            availableInterfaces: model.networkInterfaces,
            attemptedTokens: []
        ) != nil
    }

    // MARK: - 设备信息与同步

    private var infoAndSyncSection: some View {
        HStack(spacing: DFSpace.m) {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(DFPalette.warning.opacity(scheme == .dark ? 0.22 : 0.12))
                DFIcon(.clipboard, size: 14).foregroundStyle(DFPalette.warning)
            }
            .frame(width: 28, height: 28)
            Text("剪贴板同步已暂停")
                .font(DFType.body)
            Spacer()
            Button("恢复") { session.setClipboardSyncPaused(false) }
                .buttonStyle(.df(.secondary, compact: true))
        }
    }
}

// MARK: - 链路延迟信号格

/// Signal-strength style meter so link quality reads without parsing numbers.
private struct RouteLatencyBars: View {
    let level: Int
    let tint: Color
    @Environment(\.colorScheme) private var scheme

    static func level(rtt: UInt64?, unreachable: Bool) -> Int {
        guard !unreachable, let rtt else { return 0 }
        switch rtt {
        case ...2: return 4
        case ...6: return 3
        case ...20: return 2
        default: return 1
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { bar in
                Capsule()
                    .fill(bar <= level ? tint : DFPalette.tertiaryText(scheme).opacity(0.35))
                    .frame(width: 3, height: CGFloat(4 + bar * 3))
            }
        }
        .frame(width: 20, height: 16, alignment: .bottom)
        .accessibilityElement()
        .accessibilityLabel("链路质量 \(level)/4")
    }
}

private struct PeerUpdateSection: View {
    @ObservedObject var updates: NativeUpdateModel
    let peerID: String
    @ObservedObject var session: DevicesPeerSession
    @Environment(\.colorScheme) private var scheme

    private enum Flow { case push, pull, same, blocked, unknown }

    /// Three-tier liquid glass card layout:
    /// 1) Section title + status badge
    /// 2) Full-width version flow chips ([本机] → [对方])
    /// 3) Optional progress line + dedicated full-width action buttons (never truncated)
    var body: some View {
        let relation = updates.relation(for: peerID)
        let state = updates.peerStates[peerID]
        let pushMessage = updates.pushMessages[peerID]
        if relation != .none || session.updatesAvailable && updates.channel.allowsPeerSharing || pushMessage != nil {
            let (peerLabel, flow, blockedText): (String, Flow, String?) = {
                switch relation {
                case let .peerNewer(offer): return (offer.release.displayLabel, .pull, nil)
                case let .localNewer(offer): return (offer.release.displayLabel, .push, nil)
                case let .same(offer): return (offer.release.displayLabel, .same, nil)
                case let .incompatibleChannel(offer): return (offer.release.displayLabel, .blocked, "不同通道")
                case let .incompatibleArchitecture(offer): return (offer.release.displayLabel, .blocked, "不同架构")
                case .none: return ("未知", .unknown, nil)
                }
            }()
            let pushing = updates.isPushing(to: peerID)

            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    DFSectionLabel("局域网更新", icon: .download)
                    Spacer(minLength: DFSpace.xs)
                    statusBadge(flow: flow, pushing: pushing, blockedText: blockedText)
                }

                HStack(spacing: DFSpace.s) {
                    versionChip("本机", updates.currentVersionLabel, highlighted: flow == .push)
                    flowGlyph(flow)
                    versionChip("对方", peerLabel, highlighted: flow == .pull)
                }

                if let pushMessage {
                    HStack(spacing: DFSpace.xs + 2) {
                        Circle()
                            .fill(pushing ? DFPalette.systemAccent : DFPalette.secondaryText(scheme))
                            .frame(width: 6, height: 6)
                        Text(pushMessage)
                            .font(DFType.caption)
                            .dfSecondaryText()
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                actionRow(flow: flow, state: state != nil, blockedText: blockedText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func statusBadge(flow: Flow, pushing: Bool, blockedText: String?) -> some View {
        if pushing {
            DFGlassMicroBadge("推送中", tint: DFPalette.systemAccent)
        } else {
            switch flow {
            case .push:
                DFGlassMicroBadge("可推送", tint: DFPalette.systemAccent)
            case .pull:
                DFGlassMicroBadge("可更新", tint: DFPalette.success)
            case .same:
                DFGlassMicroBadge("版本一致", tint: DFPalette.success)
            case .blocked:
                DFGlassMicroBadge(blockedText ?? "不兼容", tint: DFPalette.warning)
            case .unknown:
                EmptyView()
            }
        }
    }

    private func versionChip(_ title: String, _ value: String, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DFType.tiny)
                .dfSecondaryText()
            Text(value)
                .font(DFType.monoStrong)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(highlighted ? DFPalette.systemAccent : Color.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DFSpace.s + 2)
        .padding(.vertical, DFSpace.xs + 2)
        .background(
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .fill(highlighted ? DFPalette.glassSelectionWash(scheme) : DFPalette.glassStagePillFill(scheme))
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(
                    highlighted ? DFPalette.systemAccent.opacity(0.28) : DFPalette.glassBlockBorder(scheme),
                    lineWidth: DFMetrics.hairline
                )
        }
    }

    @ViewBuilder
    private func flowGlyph(_ flow: Flow) -> some View {
        switch flow {
        case .push:
            DFIcon(.arrowRight, size: 13).foregroundStyle(DFPalette.systemAccent)
        case .pull:
            DFIcon(.arrowRight, size: 13).foregroundStyle(DFPalette.systemAccent).rotationEffect(.degrees(180))
        case .same:
            DFIcon(.check, size: 13).foregroundStyle(DFPalette.success)
        case .blocked:
            DFIcon(.alert, size: 13).foregroundStyle(DFPalette.warning)
        case .unknown:
            DFIcon(.arrowRight, size: 13).dfSecondaryText()
        }
    }

    @ViewBuilder
    private func actionRow(flow: Flow, state: Bool, blockedText: String?) -> some View {
        switch flow {
        case .push, .unknown:
            if flow == .push || updates.isPushing(to: peerID) || session.updatesAvailable && updates.channel.allowsPeerSharing {
                pushActionRow
            }
        case .pull:
            if state, updates.canAutoInstall {
                Button {
                    updates.installFromPeer(peerID: peerID, session: session)
                } label: {
                    Text("从对方更新")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy)
            } else if !updates.canAutoInstall {
                DFStatusPill(text: "需移入应用程序文件夹以自动更新", tone: .warning)
            } else if session.canRequestPeerOffer {
                let requesting = updates.isRequestingUpdate(from: peerID)
                Button {
                    updates.requestUpdate(fromPeer: peerID, session: session)
                } label: {
                    Text(requesting ? "正在请求更新…" : "请求对方更新")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(updates.isBusy || requesting)
            } else {
                DFStatusPill(text: "请在对端点击推送", tone: .neutral)
            }
        case .same:
            EmptyView()
        case .blocked:
            Text(
                blockedText == "不同通道"
                    ? "本机（\(updates.channel.displayTitle)）与对端更新通道不同，局域网更新需两端处于同一通道。"
                    : "两台设备架构不同，无法在局域网直接互传更新包。"
            )
            .font(DFType.caption)
            .dfSecondaryText()
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var pushActionRow: some View {
        let active = updates.isPushing(to: peerID)
        HStack(spacing: DFSpace.s) {
            if active {
                Button {
                    updates.cancelPush(peerID: peerID)
                } label: {
                    Text("取消")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.dfGlassSecondary(compact: true))
            }
            Button {
                updates.pushToPeer(peerID: peerID, session: session)
            } label: {
                Text(active ? "推送中…" : "推送本机版本")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.df(.primary, compact: true))
            .disabled(active)
        }
    }
}

// MARK: - 未建会话的已配对设备

private struct UnmanagedPeerDetailView: View {
    @ObservedObject var model: DevicesModel
    let peer: TrustedPeer
    let forget: () -> Void
    @State private var host = ""
    @State private var port = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            DFSectionLabel("开始连接", icon: .wifi)
            HStack(spacing: DFSpace.s) {
                Button("等待对方连接") {
                    Task { await model.waitForConnection(to: peer) }
                }
                .buttonStyle(.dfPrimary)
                Spacer()
                Button("解除配对…", role: .destructive, action: forget)
                    .buttonStyle(.df(.destructive, compact: true))
            }
            DFDisclosure("手动输入地址", icon: .sliders) {
                HStack(spacing: DFSpace.s) {
                    TextField("对端 IPv4 或主机名", text: $host)
                        .textFieldStyle(.roundedBorder)
                    TextField("端口", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 84)
                    Button("连接") {
                        Task { await model.connect(peer, host: host, port: port) }
                    }
                    .buttonStyle(.dfSecondary)
                }
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: 640, alignment: .leading)
        .dfCard()
        .frame(maxWidth: .infinity)
    }
}

/// Integrated stage footer bar: name + live status pill on the left,
/// primary disconnect/reconnect action on the right.
private struct PeerIdentityHeader: View {
    let peer: TrustedPeer
    @ObservedObject var session: DevicesPeerSession

    var body: some View {
        let active = session.mainActive
        let transport = session.mainSnapshot?.transport == .quic ? "QUIC" : "TCP"
        let iface = session.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let medium = DeviceLinkMedium.resolve(kind: session.activeRouteDisplayKind, interfaceName: iface, active: active)
        let pillText: String = {
            if active {
                if let rtt = session.controlRoundTripMilliseconds {
                    return "已连接 · \(transport) · \(medium.label) · \(rtt == 0 ? "<1 ms" : "\(rtt) ms")"
                }
                return "已连接 · \(transport) · \(medium.label)"
            }
            if session.reconnecting { return "正在恢复连接" }
            return "离线"
        }()

        HStack(spacing: DFSpace.s) {
            Text(peer.name)
                .font(DFType.title)
                .lineLimit(1)
            DFStatusPill(
                text: pillText,
                tone: active ? .success : (session.reconnecting ? .warning : .neutral)
            )
            Spacer(minLength: DFSpace.s)
            if active {
                Button("断开") { session.disconnect() }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    .fixedSize(horizontal: true, vertical: false)
            } else if session.canReconnect {
                Button("重新连接") { Task { await session.reconnect() } }
                    .buttonStyle(.df(.primary, compact: true))
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

// MARK: - 添加设备

struct AddDeviceSheet: View {
    @ObservedObject var model: DevicesModel
    @State private var repairing: TrustedPeer?
    @State private var confirmedRepair: TrustedPeer?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            HStack {
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    Text("添加电脑").font(DFType.pageTitle)
                    Text("在另一台 Mac 上打开 DeskFuse 即可发现。点「添加」后，在对端允许请求。")
                        .font(DFType.detail).dfSecondaryText()
                }
                Spacer()
                Button { dismiss() } label: { DFIcon(.x, size: 15) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("关闭")
            }

            HStack(spacing: DFSpace.s) {
                Circle()
                    .fill(pairingStatusColor)
                    .frame(width: 7, height: 7)
                Text(pairingStatusText)
                    .font(DFType.detail)
                Spacer()
                if model.snapshot?.phase == .closed {
                    Button("重新开启") {
                        Task {
                            await model.stopPairing()
                            await model.beginAccepting()
                        }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                } else if model.discovering && !model.discoveryReady && model.discoveryError == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Button("重新查找") { Task { await model.startDiscovery(restart: true) } }
                        .buttonStyle(.df(.plain, compact: true))
                }
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
            .dfControlSurface()

            if let request = model.pairingRequest {
                HStack(spacing: DFSpace.m) {
                    DFIcon(.shield, size: 18)
                        .foregroundStyle(DFPalette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("「\(request.name)」请求配对").font(DFType.bodyMedium)
                        Text("允许后将保存互信并建立连接。").font(DFType.caption).dfSecondaryText()
                    }
                    Spacer()
                    Button("拒绝") { model.rejectPairing(request) }
                        .buttonStyle(.df(.secondary, compact: true))
                    Button("允许") { model.approvePairing(request) }
                        .buttonStyle(.df(.primary, compact: true))
                }
                .padding(DFSpace.m)
                .background(DFPalette.accentFaint, in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.accent.opacity(0.28), lineWidth: DFMetrics.hairline)
                }
            }

            nearbyCard

            DFDisclosure("无法发现时，手动输入地址", icon: .sliders) {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    let addresses = model.pairingAddresses
                    ForEach(addresses.indices, id: \.self) { index in
                        let address = addresses[index]
                        HStack(spacing: DFSpace.s) {
                            Text(address.label).font(DFType.caption).dfSecondaryText()
                            Text(address.endpoint).font(DFType.monoStrong).textSelection(.enabled)
                            Button("复制") { DeskFuseSupport.copy(address.endpoint) }
                                .buttonStyle(.df(.plain, compact: true))
                        }
                    }
                    if addresses.isEmpty, let port = model.port {
                        HStack(spacing: DFSpace.s) {
                            Text("本机等待端口").font(DFType.caption).dfSecondaryText()
                            Text(String(port)).font(DFType.monoStrong).textSelection(.enabled)
                        }
                    }
                    HStack(spacing: DFSpace.s) {
                        TextField("对端 IPv4 或主机名", text: $model.host)
                            .textFieldStyle(.roundedBorder)
                        TextField("端口", text: $model.remotePort)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 96)
                        Button("连接") { Task { await model.beginConnecting() } }
                            .buttonStyle(.df(.secondary, compact: true))
                            .disabled(!model.canInitiatePairing)
                    }
                }
                .padding(.top, DFSpace.xs)
            }

            if let error = model.error ?? model.connectionError {
                DFNotice(tone: .warning, title: "配对没有完成", message: error,
                         actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
            } else if let discoveryError = model.discoveryError {
                DFNotice(tone: .warning, title: "局域网发现暂不可用", message: discoveryError,
                         actionTitle: "重新查找", action: { Task { await model.startDiscovery(restart: true) } })
            }

            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.dfPrimary)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 560)
        .background(DFPalette.canvas(scheme))
        .confirmationDialog(repairing.map { "移除本机与「" + $0.name + "」的旧配对记录？" } ?? "移除本机配对记录？", isPresented: Binding(
            get: { repairing != nil },
            set: { if !$0 { repairing = nil } }
        ), titleVisibility: .visible) {
            if let peer = repairing {
                Button("移除旧记录", role: .destructive) {
                    repairing = nil
                    confirmedRepair = peer
                }
            }
            Button("取消", role: .cancel) { repairing = nil }
        } message: {
            Text("仅在对端没有本机的配对记录时使用。此操作只移除本机记录；接下来点「添加」，并在对端允许请求。")
        }
        .task(id: confirmedRepair?.deviceID) {
            guard let peer = confirmedRepair else { return }
            await model.forgetAndResumePairing(peer)
            confirmedRepair = nil
        }
        .task {
            await model.startDiscovery()
            if model.snapshot?.phase == .closed {
                await model.stopPairing()
            }
            if !model.hasAttempt && !model.busy {
                await model.beginAccepting()
            }
        }
        .onDisappear {
            if model.pairingRequest == nil && (model.awaitingPeer || model.snapshot?.phase == .closed) {
                Task { await model.stopPairing() }
            }
        }
    }

    private var pairingStatusColor: Color {
        if model.awaitingPeer || model.localTrustCommitted { return DFPalette.success }
        if model.snapshot?.phase == .closed || model.discoveryError != nil { return DFPalette.warning }
        return DFPalette.accent
    }

    private var pairingStatusText: String {
        if model.awaitingPeer {
            return "本机「\(DevicesModel.localDeviceName())」已可被附近设备发现"
        }
        if model.snapshot?.phase == .closed {
            return "配对窗口已到期，点击右侧重新开启"
        }
        if model.hasAttempt, !model.status.isEmpty {
            return model.status
        }
        return "正在准备局域网发现…"
    }

    private var nearbyCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            if model.nearbyPairingDevices.isEmpty {
                let searching = model.discovering && !model.discoveryReady && model.discoveryError == nil
                DFEmptyState(icon: .wifi, title: searching ? "正在搜索附近的 Mac…" : "还没有发现电脑",
                             message: "确保两台 Mac 连接到同一局域网，并都打开了 DeskFuse。",
                             actionTitle: searching ? nil : "重新扫描",
                             action: { Task { await model.startDiscovery(restart: true) } })
                    .frame(minHeight: 180)
                    .transition(.opacity)
            } else {
                VStack(spacing: DFSpace.s) {
                    ForEach(model.nearbyPairingDevices) { device in
                        let peer = model.peers.first { $0.deviceID == device.advertisedIdentity }
                        let connected = peer.flatMap { model.session(for: $0) }?.mainActive == true
                        let name = peer?.name ?? device.name
                        HStack(spacing: DFSpace.m) {
                            DeviceProductIconView(displayName: name, size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(name).font(DFType.bodyMedium)
                                Text(connected ? "已连接" : peer == nil ? (device.purpose == .pairing ? "可配对" : "在线 · 可配对") : "本机已有配对记录")
                                    .font(DFType.tiny).dfSecondaryText()
                            }
                            Spacer()
                            if let peer {
                                if !connected {
                                    Button("重新配对…") { repairing = peer }
                                        .buttonStyle(.dfSecondary)
                                        .disabled(!model.canInitiatePairing)
                                }
                            } else {
                                Button("添加") {
                                    Task { await model.connectDiscovered(device) }
                                }
                                .buttonStyle(.dfPrimary)
                                .disabled(!model.canInitiatePairing)
                            }
                        }
                        .padding(DFSpace.m)
                        .dfControlSurface()
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                    }
                }
            }
        }
        .padding(DFSpace.l)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        .dfCard()
        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.snappy, value: model.nearbyPairingDevices.count)
    }
}

// MARK: - 独立设备窗口（自检与开发验收）

private struct DevicesPageStandaloneView: View {
    let model: DevicesModel
    @State private var selection = localSelectionID

    var body: some View { DevicesPageView(model: model, selection: $selection) }
}

@MainActor
final class DevicesWindowController: NSWindowController, NSWindowDelegate {
    let model: DevicesModel
    var didClose: (() -> Void)?

    init(model: DevicesModel) {
        self.model = model
        let root = DevicesPageStandaloneView(model: model)
            .frame(minWidth: 900, minHeight: 620)
            .modifier(PairingRequestAlert(devices: model))
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = "DeskFuse · 设备"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1000, height: 700))
        window.minSize = NSSize(width: 900, height: 620)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("Programmatic devices window") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelFromWindow()
        didClose?()
    }
}

// MARK: - 拓扑分页与三次贝塞尔拱桥几何规划（纯计算，便于回归单测）

struct DevicesTopologyPeerDescriptor: Equatable, Sendable {
    let id: String
    let medium: DeviceLinkMedium
    let badgeText: String?
    let reconnecting: Bool
}

struct DevicesTopologyLayout: Equatable, Sendable {
    let localCenter: CGPoint
    let addCenter: CGPoint
    let peerCenters: [CGPoint]
    let segments: [DeviceLinkSegment]
    let cardWidth: CGFloat
}

enum DevicesTopologyPlanner {
    static let pageSize = 4

    static func orderedPeers<T>(_ peers: [T], priority: (T) -> Int) -> [T] {
        peers.enumerated().sorted { lhs, rhs in
            let lPriority = priority(lhs.element)
            let rPriority = priority(rhs.element)
            if lPriority != rPriority { return lPriority < rPriority }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func pageCount(peerCount: Int) -> Int {
        max(1, (peerCount + pageSize - 1) / pageSize)
    }

    static func clampedPage(_ page: Int, peerCount: Int) -> Int {
        min(max(0, page), pageCount(peerCount: peerCount) - 1)
    }

    static func pageSlice<T>(_ peers: [T], page: Int) -> [T] {
        guard !peers.isEmpty else { return [] }
        let safePage = clampedPage(page, peerCount: peers.count)
        let start = safePage * pageSize
        let end = min(peers.count, start + pageSize)
        guard start < end else { return Array(peers.prefix(pageSize)) }
        return Array(peers[start..<end])
    }

    static func pageIndex(for fingerprint: String, in peers: [TrustedPeer]) -> Int? {
        guard let index = peers.firstIndex(where: { $0.deviceID.fingerprint == fingerprint }) else {
            return nil
        }
        return index / pageSize
    }

    static func layout(width: CGFloat, height: CGFloat, peers: [DevicesTopologyPeerDescriptor]) -> DevicesTopologyLayout {
        let safeWidth = max(320, width)
        let hubHalfW: CGFloat = 112
        let hubHalfH: CGFloat = 28
        let cardHalfH: CGFloat = 29

        // 0 台设备：左上本机中枢 → 右下添加卡片，优雅 S 拱线引导
        if peers.isEmpty {
            let cardWidth: CGFloat = min(226, max(188, safeWidth * 0.28))
            let cardHalfW = cardWidth * 0.5
            let localCenter = CGPoint(x: max(hubHalfW + 16, safeWidth * 0.32), y: 58)
            let addCenter = CGPoint(x: min(safeWidth - cardHalfW - 16, safeWidth * 0.68), y: 158)
            let from = CGPoint(x: localCenter.x + hubHalfW + 4, y: localCenter.y + 4)
            let to = CGPoint(x: addCenter.x, y: addCenter.y - cardHalfH - 4)
            let seg = DeviceLinkSegment(
                id: "add-hint",
                from: from,
                to: to,
                medium: .offline,
                control1: CGPoint(x: from.x + (to.x - from.x) * 0.62, y: from.y - 6),
                control2: CGPoint(x: to.x, y: from.y + (to.y - from.y) * 0.36)
            )
            return DevicesTopologyLayout(
                localCenter: localCenter,
                addCenter: addCenter,
                peerCenters: [],
                segments: [seg],
                cardWidth: cardWidth
            )
        }

        // 1 台设备：左上本机中枢 → 右下对端翼卡，舒展大弧度拱桥曲线
        if peers.count == 1 {
            let peer = peers[0]
            let cardWidth: CGFloat = min(232, max(196, safeWidth * 0.30))
            let cardHalfW = cardWidth * 0.5
            let localCenter = CGPoint(x: max(hubHalfW + 16, safeWidth * 0.31), y: 58)
            let peerCenter = CGPoint(x: min(safeWidth - cardHalfW - 16, safeWidth * 0.69), y: 160)
            let from = CGPoint(x: localCenter.x + hubHalfW + 4, y: localCenter.y + 4)
            let to = CGPoint(x: peerCenter.x, y: peerCenter.y - cardHalfH - 4)
            let seg = DeviceLinkSegment(
                id: peer.id,
                from: from,
                to: to,
                medium: peer.medium,
                badgeText: peer.badgeText,
                reconnecting: peer.reconnecting,
                control1: CGPoint(x: from.x + (to.x - from.x) * 0.62, y: from.y - 8),
                control2: CGPoint(x: to.x, y: from.y + (to.y - from.y) * 0.36),
                badgeT: 0.48,
                badgeOffset: CGSize(width: 8, height: -18)
            )
            return DevicesTopologyLayout(
                localCenter: localCenter,
                addCenter: .zero,
                peerCenters: [peerCenter],
                segments: [seg],
                cardWidth: cardWidth
            )
        }

        // 2 台设备：招牌「上中枢 · 下双翼」对称三次贝塞尔柔雾拱桥
        if peers.count == 2 {
            let cardWidth: CGFloat = min(226, max(188, safeWidth * 0.28))
            let cardHalfW = cardWidth * 0.5
            let localCenter = CGPoint(x: safeWidth * 0.5, y: 50)
            let maxOffset = max(cardHalfW + 44, safeWidth * 0.5 - cardHalfW - 18)
            let wingOffset = min(maxOffset, max(cardHalfW + 76, safeWidth * 0.31))
            let leftCenter = CGPoint(x: safeWidth * 0.5 - wingOffset, y: 162)
            let rightCenter = CGPoint(x: safeWidth * 0.5 + wingOffset, y: 162)

            let leftPeer = peers[0]
            let leftFrom = CGPoint(x: localCenter.x - hubHalfW - 4, y: localCenter.y + 4)
            let leftTo = CGPoint(x: leftCenter.x, y: leftCenter.y - cardHalfH - 4)
            let leftSeg = DeviceLinkSegment(
                id: leftPeer.id,
                from: leftFrom,
                to: leftTo,
                medium: leftPeer.medium,
                badgeText: leftPeer.badgeText,
                reconnecting: leftPeer.reconnecting,
                control1: CGPoint(x: leftFrom.x - (leftFrom.x - leftTo.x) * 0.58, y: leftFrom.y - 8),
                control2: CGPoint(x: leftTo.x, y: leftFrom.y + (leftTo.y - leftFrom.y) * 0.36),
                badgeT: 0.44,
                badgeOffset: CGSize(width: -8, height: -18)
            )

            let rightPeer = peers[1]
            let rightFrom = CGPoint(x: localCenter.x + hubHalfW + 4, y: localCenter.y + 4)
            let rightTo = CGPoint(x: rightCenter.x, y: rightCenter.y - cardHalfH - 4)
            let rightSeg = DeviceLinkSegment(
                id: rightPeer.id,
                from: rightFrom,
                to: rightTo,
                medium: rightPeer.medium,
                badgeText: rightPeer.badgeText,
                reconnecting: rightPeer.reconnecting,
                control1: CGPoint(x: rightFrom.x + (rightTo.x - rightFrom.x) * 0.58, y: rightFrom.y - 8),
                control2: CGPoint(x: rightTo.x, y: rightFrom.y + (rightTo.y - rightFrom.y) * 0.36),
                badgeT: 0.44,
                badgeOffset: CGSize(width: 8, height: -18)
            )

            return DevicesTopologyLayout(
                localCenter: localCenter,
                addCenter: .zero,
                peerCenters: [leftCenter, rightCenter],
                segments: [leftSeg, rightSeg],
                cardWidth: cardWidth
            )
        }

        // 3–4 台设备（以及 > 4 台设备时的每一分页）：上中枢 + 下方宽扇面无交叉拱桥
        let count = peers.count
        let localCenter = CGPoint(x: safeWidth * 0.5, y: 44)
        let horizontalGap: CGFloat = 14
        let cardWidth = min(194, max(144, (safeWidth - CGFloat(count + 1) * horizontalGap) / CGFloat(count)))
        let cardHalfW = cardWidth * 0.5
        let leftEdge = cardHalfW + horizontalGap
        let rightEdge = max(leftEdge, safeWidth - cardHalfW - horizontalGap)

        var centers: [CGPoint] = []
        var segments: [DeviceLinkSegment] = []

        for (index, peer) in peers.enumerated() {
            let ratio = count > 1 ? CGFloat(index) / CGFloat(count - 1) : 0.5
            let tSlot = ratio * 2 - 1 // -1 ... +1
            let x = leftEdge + (rightEdge - leftEdge) * ratio
            let isOuter = abs(tSlot) > 0.6
            let y: CGFloat = isOuter ? 156 : 186
            let center = CGPoint(x: x, y: y)
            centers.append(center)

            let to = CGPoint(x: center.x, y: center.y - cardHalfH - 4)
            if isOuter {
                let sign: CGFloat = tSlot < 0 ? -1 : 1
                let from = CGPoint(x: localCenter.x + sign * (hubHalfW + 4), y: localCenter.y + 6)
                let c1 = CGPoint(x: from.x + (to.x - from.x) * 0.58, y: from.y - 6)
                let c2 = CGPoint(x: to.x, y: from.y + (to.y - from.y) * 0.38)
                segments.append(DeviceLinkSegment(
                    id: peer.id,
                    from: from,
                    to: to,
                    medium: peer.medium,
                    badgeText: peer.badgeText,
                    reconnecting: peer.reconnecting,
                    control1: c1,
                    control2: c2,
                    badgeT: 0.42,
                    badgeOffset: CGSize(width: sign * 6, height: -17)
                ))
            } else {
                let from = CGPoint(x: localCenter.x + tSlot * 92, y: localCenter.y + hubHalfH + 3)
                let c1 = CGPoint(x: from.x, y: from.y + 34)
                let c2 = CGPoint(x: to.x, y: to.y - 44)
                segments.append(DeviceLinkSegment(
                    id: peer.id,
                    from: from,
                    to: to,
                    medium: peer.medium,
                    badgeText: peer.badgeText,
                    reconnecting: peer.reconnecting,
                    control1: c1,
                    control2: c2,
                    badgeT: 0.56,
                    badgeOffset: CGSize(width: tSlot * 8, height: 0)
                ))
            }
        }

        return DevicesTopologyLayout(
            localCenter: localCenter,
            addCenter: .zero,
            peerCenters: centers,
            segments: segments,
            cardWidth: cardWidth
        )
    }
}
