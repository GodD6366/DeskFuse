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
    @Namespace private var deviceListNS
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: DevicesModel, selection: Binding<String>) {
        self.model = model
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
            ScrollView(.horizontal) {
                HStack(spacing: DFSpace.xs) {
                    switcherPill(
                        id: localSelectionID,
                        title: DevicesModel.localDeviceName(),
                        modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                        dotColor: model.identityReady ? DFPalette.success : DFPalette.warning,
                        reconnecting: false
                    ) {
                        selection = localSelectionID
                    }

                    ForEach(model.peers, id: \.deviceID.fingerprint) { peer in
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
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.never)

            Spacer(minLength: DFSpace.s)

            Button { Task { await refresh() } } label: {
                DFIcon(.refreshCw, size: 14)
            }
            .buttonStyle(.dfIcon(size: 28))
            .accessibilityLabel("刷新设备")

            Button { showingAdd = true } label: {
                HStack(spacing: 5) {
                    DFIcon(.plus, size: 12, lineWidth: 2.1)
                    Text("添加电脑")
                }
            }
            .buttonStyle(.df(model.peers.isEmpty ? .primary : .secondary, compact: true))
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
                    size: 20
                )
                Text(title)
                    .font(selected ? DFType.bodyMedium : DFType.body)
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
            .padding(.horizontal, DFSpace.s + 2)
            .frame(height: 30)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .fill(DFPalette.sidebarSelection(scheme))
                        .matchedGeometryEffect(id: "device-switcher-pill", in: deviceListNS)
                } else if hovering {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .fill(DFPalette.sidebarHover(scheme))
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme).opacity(0.45), lineWidth: DFMetrics.hairline)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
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
                    .padding(.vertical, DFSpace.xs + 2)
                    .background(DFPalette.accentFaint, in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                            .strokeBorder(DFPalette.accent.opacity(0.22), lineWidth: DFMetrics.hairline)
                    }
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
                    .frame(maxWidth: DFMetrics.focusMaxWidth)
                    .frame(maxWidth: .infinity)

                ZStack(alignment: .top) {
                    selectionContent
                        .id(selection)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: selection)
            }
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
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
        .frame(maxWidth: DFMetrics.focusMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var localHeroStage: some View {
        let topologyPeers = Array(model.peers.prefix(6))
        let stageHeight: CGFloat = topologyPeers.count >= 3 ? 248 : 168
        let focused = selectedPeer?.deviceID.fingerprint
        return VStack(spacing: DFSpace.m) {
            GeometryReader { geometry in
                let w = geometry.size.width
                let h = geometry.size.height
                let layout = computeTopologyLayout(width: w, height: h, peers: topologyPeers)
                let segments = layout.segments.map { segment in
                    var copy = segment
                    copy.dimmed = focused != nil && segment.id != focused
                    return copy
                }

                ZStack(alignment: .topLeading) {
                    DeviceLinkCanvasView(segments: segments)
                        .frame(width: w, height: h)
                        .animation(reduceMotion ? nil : DFMotion.snappy, value: focused)

                    // 本机中心节点
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        DFPalette.accent.opacity(scheme == .dark ? 0.14 : 0.08),
                                        Color.clear,
                                    ],
                                    center: .center,
                                    startRadius: 12,
                                    endRadius: 88
                                )
                            )
                            .frame(width: 168, height: 168)
                        DeviceProductIconView(
                            displayName: DevicesModel.localDeviceName(),
                            modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                            size: topologyPeers.count >= 3 ? 92 : 104
                        )
                    }
                    .contentShape(Circle())
                    .onTapGesture { withMotion(DFMotion.snappy) { selection = localSelectionID } }
                    .opacity(focused == nil ? 1 : 0.82)
                    .position(layout.localCenter)

                    if topologyPeers.isEmpty {
                        addSatelliteCard
                            .position(layout.addCenter)
                    } else {
                        ForEach(Array(zip(topologyPeers, layout.peerCenters)), id: \.0.deviceID.fingerprint) { peer, center in
                            satellitePeerCard(peer, focused: focused)
                                .position(center)
                        }
                    }
                }
            }
            .frame(height: stageHeight)
            .frame(maxWidth: .infinity)

            selectionIdentity
                .frame(minHeight: 58)
                .animation(reduceMotion ? nil : DFMotion.snappy, value: selection)
        }
        .padding(.vertical, DFSpace.xs)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var selectionIdentity: some View {
        if let peer = selectedPeer {
            if let session = model.session(for: peer) {
                PeerIdentityHeader(peer: peer, session: session)
            } else {
                VStack(spacing: DFSpace.xs) {
                    Text(peer.name).font(DFType.pageTitle).lineLimit(1)
                    DFStatusPill(text: "已配对 · 尚未建立会话", tone: .neutral)
                }
            }
        } else {
            localIdentity
        }
    }

    private var localIdentity: some View {
            VStack(spacing: DFSpace.xs) {
                Text(DevicesModel.localDeviceName())
                    .font(DFType.pageTitle)
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.identityReady ? DFPalette.success : DFPalette.warning)
                        .frame(width: 7, height: 7)
                    Text(model.identityReady ? "运行中" : "正在读取身份…")
                        .font(DFType.detail)
                        .foregroundStyle(model.identityReady ? DFPalette.success : DFPalette.warning)
                    Text("·")
                        .font(DFType.detail)
                        .dfSecondaryText()
                    Text(friendlyOSVersion)
                        .font(DFType.detail)
                        .dfSecondaryText()
                }
            }
    }

    private struct TopologyLayout {
        let localCenter: CGPoint
        let addCenter: CGPoint
        let peerCenters: [CGPoint]
        let segments: [DeviceLinkSegment]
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

    private func computeTopologyLayout(width: CGFloat, height: CGFloat, peers: [TrustedPeer]) -> TopologyLayout {
        let midY = height * 0.5
        let cardHalfW: CGFloat = 86
        let localHalf: CGFloat = peers.count >= 3 ? 52 : 60

        if peers.isEmpty {
            let offset = min(145, max(108, width * 0.22))
            let localCenter = CGPoint(x: width * 0.5 - offset, y: midY)
            let addCenter = CGPoint(x: width * 0.5 + offset, y: midY)
            let seg = DeviceLinkSegment(
                id: "add-hint",
                from: CGPoint(x: localCenter.x + localHalf, y: midY),
                to: CGPoint(x: addCenter.x - cardHalfW - 6, y: midY),
                medium: .offline
            )
            return TopologyLayout(localCenter: localCenter, addCenter: addCenter, peerCenters: [], segments: [seg])
        }

        if peers.count == 1 {
            let peer = peers[0]
            let offset = min(170, max(125, width * 0.24))
            let localCenter = CGPoint(x: width * 0.5 - offset, y: midY)
            let peerCenter = CGPoint(x: width * 0.5 + offset, y: midY)
            let info = linkInfo(for: peer)
            let seg = DeviceLinkSegment(
                id: peer.deviceID.fingerprint,
                from: CGPoint(x: localCenter.x + localHalf, y: midY),
                to: CGPoint(x: peerCenter.x - cardHalfW - 6, y: midY),
                medium: info.medium,
                badgeText: info.badge,
                reconnecting: info.reconnecting
            )
            return TopologyLayout(localCenter: localCenter, addCenter: .zero, peerCenters: [peerCenter], segments: [seg])
        }

        if peers.count == 2 {
            let localCenter = CGPoint(x: width * 0.5, y: midY)
            let offset = min(255, max(185, width * 0.33))
            let leftCenter = CGPoint(x: max(cardHalfW + 8, width * 0.5 - offset), y: midY)
            let rightCenter = CGPoint(x: min(width - cardHalfW - 8, width * 0.5 + offset), y: midY)
            let centers = [leftCenter, rightCenter]
            let segments: [DeviceLinkSegment] = [
                {
                    let info = linkInfo(for: peers[0])
                    return DeviceLinkSegment(
                        id: peers[0].deviceID.fingerprint,
                        from: CGPoint(x: localCenter.x - localHalf, y: midY),
                        to: CGPoint(x: leftCenter.x + cardHalfW + 6, y: midY),
                        medium: info.medium,
                        badgeText: info.badge,
                        reconnecting: info.reconnecting
                    )
                }(),
                {
                    let info = linkInfo(for: peers[1])
                    return DeviceLinkSegment(
                        id: peers[1].deviceID.fingerprint,
                        from: CGPoint(x: localCenter.x + localHalf, y: midY),
                        to: CGPoint(x: rightCenter.x - cardHalfW - 6, y: midY),
                        medium: info.medium,
                        badgeText: info.badge,
                        reconnecting: info.reconnecting
                    )
                }(),
            ]
            return TopologyLayout(localCenter: localCenter, addCenter: .zero, peerCenters: centers, segments: segments)
        }

        // 3–6 台设备：围绕中心本机呈椭圆环形拓扑
        let localCenter = CGPoint(x: width * 0.5, y: midY)
        let rx = min(max(185, width * 0.34), 275)
        let ry: CGFloat = 84
        let startAngle: CGFloat = peers.count == 4 ? (.pi / 4) : (-.pi / 2)
        var centers: [CGPoint] = []
        var segments: [DeviceLinkSegment] = []

        for (index, peer) in peers.enumerated() {
            let angle = startAngle + CGFloat(index) * (2 * .pi / CGFloat(peers.count))
            let rawX = localCenter.x + cos(angle) * rx
            let rawY = localCenter.y + sin(angle) * ry
            let clampedCenter = CGPoint(
                x: min(max(cardHalfW + 8, rawX), width - cardHalfW - 8),
                y: min(max(32, rawY), height - 32)
            )
            centers.append(clampedCenter)

            let dx = clampedCenter.x - localCenter.x
            let dy = clampedCenter.y - localCenter.y
            let dist = max(1, hypot(dx, dy))
            let ux = dx / dist
            let uy = dy / dist
            let startPt = CGPoint(x: localCenter.x + ux * 54, y: localCenter.y + uy * 48)
            let endPt = CGPoint(x: clampedCenter.x - ux * 68, y: clampedCenter.y - uy * 28)

            let info = linkInfo(for: peer)
            segments.append(DeviceLinkSegment(
                id: peer.deviceID.fingerprint,
                from: startPt,
                to: endPt,
                medium: info.medium,
                badgeText: info.badge,
                reconnecting: info.reconnecting,
                curveSign: index.isMultiple(of: 2) ? 1 : -1
            ))
        }
        return TopologyLayout(localCenter: localCenter, addCenter: .zero, peerCenters: centers, segments: segments)
    }

    private var addSatelliteCard: some View {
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
            .frame(width: 172)
            .background(DFPalette.control(scheme).opacity(0.45),
                        in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .strokeBorder(DFPalette.line(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        }
        .buttonStyle(.dfPressScale)
    }

    private func satellitePeerCard(_ peer: TrustedPeer, focused: String?) -> some View {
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
                    size: 32,
                    statusTint: active ? DFPalette.success : nil
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name)
                        .font(DFType.detail.weight(.medium))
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
            .frame(width: 172)
            .background(isFocused ? DFPalette.accent.opacity(scheme == .dark ? 0.16 : 0.08) : DFPalette.control(scheme).opacity(0.45),
                        in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .strokeBorder(
                        isFocused ? DFPalette.accent : (active ? DFPalette.success.opacity(0.35) : DFPalette.line(scheme)),
                        style: isFocused ? StrokeStyle(lineWidth: 1.5) : StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        }
        .buttonStyle(.dfPressScale)
        .opacity(dimmed ? 0.55 : 1)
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
                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        ForEach(Array(model.peers.prefix(2)), id: \.deviceID.fingerprint) { peer in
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
                            Text(iface.title)
                                .font(DFType.tiny.weight(.medium))
                                .dfSecondaryText()
                                .padding(.horizontal, DFSpace.s)
                                .padding(.vertical, 3)
                                .background(DFPalette.control(scheme), in: Capsule())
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

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DFSpace.m) {
                    routeCard
                        .frame(minWidth: 440, maxWidth: .infinity)
                    sideColumn
                        .frame(minWidth: 300, idealWidth: 340, maxWidth: 360)
                }
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    routeCard
                    sideColumn
                }
            }
        }
    }

    // MARK: - 两栏卡片（左：连接与路由；右：信息与同步 + 局域网更新 + 解绑）

    private var routeCard: some View {
        routeSection
            .padding(DFMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dfCard()
    }

    private var sideColumn: some View {
        let updates = model.runtime?.updates
        let showUpdates = updates != nil && (
            (session.mainActive && session.updatesAvailable && updates?.channel.allowsPeerSharing == true)
            || updates?.relation(for: peer.deviceID.fingerprint) != .none
            || updates?.pushMessages[peer.deviceID.fingerprint] != nil
        )

        return VStack(alignment: .leading, spacing: 0) {
            // Clipboard always syncs; only a legacy per-peer pause gets a resume row.
            if session.clipboardSyncPaused, session.canChangeClipboardSync {
                infoAndSyncSection
                    .padding(DFMetrics.cardPadding)
                DFDivider()
            }

            if let updates, showUpdates {
                PeerUpdateSection(
                    updates: updates,
                    peerID: peer.deviceID.fingerprint,
                    session: session
                )
                .padding(DFMetrics.cardPadding)
            }

            DFDivider()

            HStack(spacing: DFSpace.s) {
                Text("配对于 \(peer.trustedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(DFType.caption)
                    .dfSecondaryText()
                Spacer()
                Button("解除配对…", role: .destructive, action: forget)
                    .buttonStyle(.df(.destructive, compact: true))
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .padding(.vertical, DFSpace.m)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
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

        return VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                DFSectionLabel("链路", icon: .arrowUpDown)
                Spacer()
                DFMenuPicker(
                    accessibilityLabel: "优先链路",
                    options: pickerOptions,
                    selection: Binding(
                        get: { model.selectedNetworkInterface },
                        set: { model.selectNetworkInterface($0) }
                    ),
                    width: 168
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
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .dfSecondaryText()
                .accessibilityLabel("刷新链路")
            }

            if items.isEmpty {
                Text("暂未发现连接地址")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .padding(.vertical, DFSpace.s)
            } else {
                VStack(spacing: 4) {
                    ForEach(items) { item in
                        routeRow(item)
                    }
                }
            }

            if session.canSwitchRoute, routeMismatch {
                Button("按所选链路重新连接") { Task { _ = await session.reconnectOnSelectedRoute() } }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(session.busy)
            }

            if !session.mainActive {
                DFDivider()
                inlineRecoveryActions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                .buttonStyle(.df(.plain, compact: true))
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
                .fill(item.active ? DFPalette.accent.opacity(scheme == .dark ? 0.14 : 0.07) : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
    }

    private func routeBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(DFType.tiny.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(scheme == .dark ? 0.2 : 0.12)))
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

    /// Visual version compare: [本机 chip] → [对方 chip], arrow shows which way an
    /// update would flow; one trailing action or status pill, no paragraphs.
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

            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(spacing: DFSpace.s) {
                    versionChip("本机", updates.currentVersionLabel, highlighted: flow == .push)
                    flowGlyph(flow)
                    versionChip("对方", peerLabel, highlighted: flow == .pull)
                    Spacer(minLength: DFSpace.xs)
                    trailing(flow: flow, state: state != nil, blockedText: blockedText)
                }
                if let pushMessage {
                    Text(pushMessage)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func versionChip(_ title: String, _ value: String, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(DFType.tiny)
                .dfSecondaryText()
            Text(value)
                .font(DFType.monoStrong)
                .lineLimit(1)
                .foregroundStyle(highlighted ? DFPalette.accent : Color.primary)
        }
        .padding(.horizontal, DFSpace.s)
        .padding(.vertical, DFSpace.xs)
        .background(
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .fill(highlighted ? DFPalette.accent.opacity(scheme == .dark ? 0.18 : 0.10) : DFPalette.tertiaryText(scheme).opacity(0.12))
        )
    }

    @ViewBuilder
    private func flowGlyph(_ flow: Flow) -> some View {
        switch flow {
        case .push:
            DFIcon(.arrowRight, size: 13).foregroundStyle(DFPalette.accent)
        case .pull:
            DFIcon(.arrowRight, size: 13).foregroundStyle(DFPalette.accent).rotationEffect(.degrees(180))
        case .same:
            DFIcon(.check, size: 13).foregroundStyle(DFPalette.success)
        case .blocked:
            DFIcon(.unlink, size: 13).dfSecondaryText()
        case .unknown:
            DFIcon(.arrowRight, size: 13).dfSecondaryText()
        }
    }

    @ViewBuilder
    private func trailing(flow: Flow, state: Bool, blockedText: String?) -> some View {
        switch flow {
        case .push, .unknown:
            if flow == .push || updates.isPushing(to: peerID) || session.updatesAvailable && updates.channel.allowsPeerSharing {
                pushAction
            }
        case .pull:
            if state, updates.canAutoInstall {
                Button("更新") { updates.installFromPeer(peerID: peerID, session: session) }
                    .buttonStyle(.df(.primary, compact: true))
                    .disabled(updates.isBusy)
            } else if !updates.canAutoInstall {
                DFStatusPill(text: "需移入应用程序", tone: .warning)
            } else if session.canRequestPeerOffer {
                let requesting = updates.isRequestingUpdate(from: peerID)
                Button(requesting ? "请求中…" : "更新") { updates.requestUpdate(fromPeer: peerID, session: session) }
                    .buttonStyle(.df(.primary, compact: true))
                    .disabled(updates.isBusy || requesting)
            } else {
                DFStatusPill(text: "请对方推送", tone: .neutral)
            }
        case .same:
            DFStatusPill(text: "一致", tone: .success)
        case .blocked:
            DFStatusPill(text: blockedText ?? "不兼容", tone: .neutral)
        }
    }

    @ViewBuilder
    private var pushAction: some View {
        let active = updates.isPushing(to: peerID)
        HStack(spacing: DFSpace.xs) {
            if active {
                Button("取消") { updates.cancelPush(peerID: peerID) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            Button(active ? "推送中…" : "推送") { updates.pushToPeer(peerID: peerID, session: session) }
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

/// Name + live status + primary action for the focused peer, shown under the
/// persistent topology stage.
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

        VStack(spacing: DFSpace.xs) {
            Text(peer.name)
                .font(DFType.pageTitle)
                .lineLimit(1)
            HStack(spacing: DFSpace.s) {
                DFStatusPill(
                    text: pillText,
                    tone: active ? .success : (session.reconnecting ? .warning : .neutral)
                )
                if active {
                    Button("断开") { session.disconnect() }
                        .buttonStyle(.df(.secondary, compact: true))
                } else if session.canReconnect {
                    Button("重新连接") { Task { await session.reconnect() } }
                        .buttonStyle(.df(.primary, compact: true))
                }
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
