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
    @State private var topologyPage = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let openRemote: ((NativePage) -> Void)?

    init(model: DevicesModel, selection: Binding<String>, openRemote: ((NativePage) -> Void)? = nil) {
        self.model = model
        self.openRemote = openRemote
        self._selection = selection
    }

    private var onlineCount: Int {
        model.peers.filter { model.session(for: $0)?.mainActive == true }.count
    }

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    networkWell
                        .frame(minHeight: networkWellMinHeight)
                    selectionStrip
                        .fixedSize(horizontal: false, vertical: true)
                        .id(selection)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.m)
                .padding(.bottom, DFMetrics.pageBottomInset)
                .frame(minHeight: viewport.size.height, alignment: .top)
                .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.page, value: selection)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.clear)
        .onChange(of: selection) { _, newValue in
            syncTopologyPage(for: newValue)
        }
        .onChange(of: model.peers.count) { _, _ in
            clampTopologyPage()
        }
        .onDisappear { model.stopDiscovery() }
        .sheet(isPresented: $showingAdd) {
            AddDeviceSheet(model: model)
        }
        .confirmationDialog("解除本机与「\(forgetting?.name ?? "这台设备")」的配对？", isPresented: Binding(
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
            Text("本机将移除信任记录并关闭当前会话，且不会再自动重新加入这台设备。若需彻底断开，请在对端单独移除。")
        }
    }

    // MARK: - 设备网络图（本机居中，对端环绕）

    /// 7–8 个节点或需要分页时环要更圆，避免左右节点压到本机名称。
    private var networkWellMinHeight: CGFloat {
        visibleTopologyPeers.count > 6 || topologyPageCount > 1 ? 420 : 340
    }

    private var networkWell: some View {
        let pagePeers = visibleTopologyPeers
        let focused = selectedPeer?.deviceID.fingerprint

        return DFGlassCanvasWell {
        HStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                ZStack(alignment: .topLeading) {
                    networkMap(peers: pagePeers, focused: focused)
                    wellControls
                        .padding(.top, DFSpace.m + 2)
                        .padding(.leading, DFSpace.l)
                }
                VStack(alignment: .leading, spacing: DFSpace.xs + 2) {
                    if topologyPageCount > 1 {
                        topologyPaginationBar
                    }
                    mapLegend(peers: pagePeers)
                }
                .padding(.bottom, DFSpace.m + 2)
                .padding(.leading, DFSpace.l + 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            inspector
                .frame(width: 248)
                .padding(DFSpace.m)
        }
        }
    }

    private func networkMap(peers: [TrustedPeer], focused: String?) -> some View {
        GeometryReader { geometry in
            let layout = computeTopologyLayout(size: geometry.size, peers: peers, focused: focused)

            ZStack(alignment: .topLeading) {
                DeviceLinkCanvasView(segments: layout.segments, showsBadges: false)
                    .frame(width: geometry.size.width, height: geometry.size.height)

                ForEach(layout.nodes) { node in
                    if let text = node.segment.badgeText {
                        DeviceLinkBadge(
                            text: text,
                            icon: node.segment.medium == .offline ? nil : node.segment.medium.icon,
                            tint: node.segment.tint,
                            active: node.segment.medium.isActive,
                            emphasized: node.segment.highlighted,
                            highlighted: node.segment.highlighted,
                            backdrop: DFPalette.glassCanvasWell(scheme)
                        )
                        .position(node.badgeCenter)
                        .allowsHitTesting(false)
                    }
                }

                hubLabel
                    .position(layout.hubLabelCenter)

                hubNode(selected: focused == nil)
                    .position(layout.hubCenter)

                if peers.isEmpty {
                    addNode
                        .position(layout.nodes[0].center)
                } else {
                    ForEach(Array(zip(peers, layout.nodes)), id: \.0.deviceID.fingerprint) { peer, node in
                        peerNode(peer, node: node, focused: focused)
                            .position(node.center)
                    }
                }
            }
            .animation(reduceMotion ? nil : DFMotion.settle, value: layout)
        }
    }

    private var hubLabel: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text("本机")
                .font(DFType.tiny)
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Text(DevicesModel.localDeviceName())
                .font(DFType.detail.weight(.semibold))
                .lineLimit(1)
        }
        .frame(width: DevicesTopologyPlanner.hubLabelWidth, alignment: .trailing)
    }

    private func hubNode(selected: Bool) -> some View {
        Button {
            withMotion(DFMotion.snappy) { selection = localSelectionID }
        } label: {
            DeviceProductIconView(
                displayName: DevicesModel.localDeviceName(),
                modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                size: DevicesTopologyPlanner.hubSize
            )
            .frame(width: 96, height: 96)
            .contentShape(Circle())
        }
        .buttonStyle(.dfPressScale)
        .accessibilityLabel("本机")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func peerNode(_ peer: TrustedPeer, node: DevicesTopologyNode, focused: String?) -> some View {
        let active = model.session(for: peer)?.mainActive == true
        let selected = focused == node.id
        let tile = selected ? DevicesTopologyPlanner.selectedTileSize : DevicesTopologyPlanner.tileSize
        let name = Text(peer.name)
            .font(DFType.caption.weight(.semibold))
            .foregroundStyle(active ? Color.primary : DFPalette.secondaryText(scheme))
            .lineLimit(1)

        return Button {
            withMotion(DFMotion.snappy) { selection = node.id }
            if model.session(for: peer) == nil { _ = model.createSession(peer) }
        } label: {
            VStack(spacing: 6) {
                if node.labelAbove { name }
                DeviceProductIconView(
                    displayName: peer.name,
                    size: tile,
                    statusTint: active ? DFPalette.success : nil
                )
                if !node.labelAbove { name }
            }
            .frame(width: DevicesTopologyPlanner.nodeWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.dfPressScale)
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Empty network: a dashed node on the ring that opens the pairing sheet.
    private var addNode: some View {
        Button {
            showingAdd = true
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .fill(DFPalette.glassStagePillFill(scheme))
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    DFIcon(.plus, size: 20, lineWidth: 1.8)
                        .foregroundStyle(DFPalette.accent)
                }
                .frame(width: DevicesTopologyPlanner.tileSize, height: DevicesTopologyPlanner.tileSize)
                Text("添加电脑")
                    .font(DFType.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(width: DevicesTopologyPlanner.nodeWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.dfPressScale)
    }

    private var wellControls: some View {
        HStack(spacing: DFSpace.s) {
            HStack(spacing: 5) {
                Circle()
                    .fill(model.peers.isEmpty ? DFPalette.tertiaryText(scheme) : (onlineCount > 0 ? DFPalette.success : DFPalette.warning))
                    .frame(width: 7, height: 7)
                if model.peers.isEmpty {
                    Text("尚无配对设备")
                        .font(DFType.caption.weight(.medium))
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                } else {
                    Text("\(onlineCount)")
                        .font(DFType.caption.weight(.semibold))
                        .monospacedDigit()
                    Text("/ \(model.peers.count) 在线")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(DFPalette.glassStageTrackFill(scheme), in: Capsule())
            .overlay {
                Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
            }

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
    }

    private func mapLegend(peers: [TrustedPeer]) -> some View {
        let infos = peers.map { linkInfo(for: $0) }
        // One swatch per latency tier on screen (4 and 3 bars share green), then offline.
        let tiers: [(level: Int, label: String)] = [(3, "≤ 6 ms"), (2, "≤ 20 ms"), (1, "> 20 ms")].filter { tier in
            infos.contains { $0.medium.isActive && min(3, LinkLatency.level(rtt: $0.rtt)) == tier.level }
        }
        let showsOffline = infos.contains { !$0.medium.isActive }

        return HStack(spacing: DFSpace.m) {
            ForEach(tiers, id: \.level) { tier in
                HStack(spacing: 5) {
                    Capsule()
                        .fill(LinkLatency.tint(level: tier.level))
                        .frame(width: 14, height: 3)
                    Text(tier.label)
                        .font(DFType.tiny)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
            }
            if showsOffline {
                HStack(spacing: 5) {
                    Capsule()
                        .strokeBorder(DFPalette.tertiaryText(scheme), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                        .frame(width: 14, height: 3)
                    Text("离线")
                        .font(DFType.tiny)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var topologyPaginationBar: some View {
        let total = topologyPageCount
        let page = currentTopologyPage
        let totalPeers = orderedTopologyPeers.count

        return DFGlassCapsuleTrack(padding: 3, luminous: true) {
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

    // MARK: - 右侧检查器

    private var inspector: some View {
        VStack(spacing: 0) {
            if let peer = selectedPeer {
                peerInspector(peer)
            } else {
                localInspector
            }
        }
        .padding(DFSpace.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .dfCard(radius: DFRadius.panel)
    }

    private func peerInspector(_ peer: TrustedPeer) -> some View {
        let session = model.session(for: peer)
        let active = session?.mainActive == true
        let link = linkInfo(for: peer)
        let pending = session?.busy == true || session?.hasMainAttempt == true || link.reconnecting
        let status = active ? "已连接" : (pending ? link.badge ?? "连接中" : "已配对 · 未连接")
        return VStack(spacing: 0) {
            DeviceProductIconView(displayName: peer.name, size: 104)
            Text(peer.name)
                .font(DFType.title)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.top, DFSpace.s)
            DFStatusPill(text: status, tone: active ? .success : (pending ? .accent : .neutral))
                .padding(.top, DFSpace.xs)

            DFGlassDivider()
                .padding(.vertical, DFSpace.m)

            if active {
                let rtt = link.rtt
                Text("延迟")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .bottom) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(rtt.map { $0 == 0 ? "<1" : "\($0)" } ?? "—")
                            .font(rtt == nil ? DFType.metricSmall : DFType.heroMetric)
                        if rtt != nil {
                            Text("ms")
                                .font(DFType.metricSmall)
                                .foregroundStyle(DFPalette.secondaryText(scheme))
                        }
                    }
                    Spacer(minLength: DFSpace.s)
                    RouteLatencyBars(level: RouteLatencyBars.level(rtt: rtt, unreachable: false), scale: 1.6)
                }
                let transport = session?.mainSnapshot?.transport == .quic ? "QUIC" : "TCP"
                Text("\(link.medium.label) · \(transport)")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, DFSpace.xs)
            } else {
                Text(connectionHint(session))
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: DFSpace.m)

            VStack(spacing: DFSpace.s) {
                if active, let openRemote {
                    Button { openRemote(.remoteControl) } label: {
                        Label("远程控制", systemImage: "display")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    .frame(maxWidth: .infinity)
                }
                if let session, active {
                    Button("断开连接") { session.disconnect() }
                        .buttonStyle(.dfGlassSecondary(compact: true))
                        .frame(maxWidth: .infinity)
                } else if let session, session.canReconnect {
                    Button("重新连接") { Task { await session.reconnect() } }
                        .buttonStyle(.df(.primary, compact: true))
                        .frame(maxWidth: .infinity)
                } else if !pending {
                    Button("等待对方连接") { Task { await model.waitForConnection(to: peer) } }
                        .buttonStyle(.df(.primary, compact: true))
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func connectionHint(_ session: DevicesPeerSession?) -> String {
        guard let session else { return "可等待对方连接，也可以在下方手动输入对方的地址。" }
        if session.hasMainAttempt, session.mainSnapshot?.phase == .waiting {
            return "请在对方的设备页选中这台电脑，发起连接。"
        }
        if session.reconnecting { return session.mainStatus }
        if session.hasMainAttempt {
            return session.mainSnapshot?.phase == .checkingTrust ? "正在验证双方会话…" : "正在连接对方，请稍候。"
        }
        if session.busy { return "正在准备连接…" }
        return "请确认对方已打开 DeskFuse。地址有变时，可在下方「链路」中重新发现或更改地址。"
    }

    private var localInspector: some View {
        VStack(spacing: 0) {
            DeviceProductIconView(
                displayName: DevicesModel.localDeviceName(),
                modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                size: 104
            )
            Text(DevicesModel.localDeviceName())
                .font(DFType.title)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.top, DFSpace.s)
            Text(model.identityReady ? "本机 · \(friendlyOSVersion)" : "正在读取身份…")
                .font(DFType.caption.weight(.medium))
                .foregroundStyle(model.identityReady ? DFPalette.success : DFPalette.warning)
                .padding(.top, 2)

            DFGlassDivider()
                .padding(.vertical, DFSpace.m)

            VStack(alignment: .leading, spacing: 2) {
                Text("键鼠协同")
                    .font(DFType.caption)
                    .dfSecondaryText()
                Text(localInputHeadline)
                    .font(DFType.bodyMedium)
                    .lineLimit(1)
                Text(localInputDetail)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            DFGlassDivider()
                .padding(.vertical, DFSpace.m)

            VStack(alignment: .leading, spacing: 2) {
                Text("局域网发现")
                    .font(DFType.caption)
                    .dfSecondaryText()
                Text(discoveryHeadline)
                    .font(DFType.bodyMedium)
                    .lineLimit(1)
                Text("在「添加电脑」中查找附近设备")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 选中设备下方的详情条

    @ViewBuilder
    private var selectionStrip: some View {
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

    // MARK: - 拓扑分页与连线状态

    /// 固定按配对记录（设备指纹）排序：节点位置不随连接、重连或断线跳动。
    private var orderedTopologyPeers: [TrustedPeer] { model.peers }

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

    private func linkInfo(for peer: TrustedPeer) -> (medium: DeviceLinkMedium, badge: String?, reconnecting: Bool, rtt: UInt64?) {
        let session = model.session(for: peer)
        let active = session?.mainActive == true
        let iface = session?.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let medium = DeviceLinkMedium.resolve(kind: session?.activeRouteDisplayKind, interfaceName: iface, active: active)
        let badge: String?
        if active {
            if let rtt = session?.controlRoundTripMilliseconds {
                badge = rtt == 0 ? "<1 ms" : "\(rtt) ms"
            } else {
                badge = medium.label
            }
        } else if session?.hasMainAttempt == true && session?.mainSnapshot?.phase == .waiting {
            badge = "等待接入"
        } else if session?.reconnecting == true {
            badge = "重连中"
        } else if session?.hasMainAttempt == true || session?.busy == true {
            badge = "连接中"
        } else {
            badge = "未连接"
        }
        return (medium, badge, session?.reconnecting == true, active ? session?.controlRoundTripMilliseconds : nil)
    }

    private func computeTopologyLayout(size: CGSize, peers: [TrustedPeer], focused: String?) -> DevicesTopologyLayout {
        let descriptors = peers.map { peer -> DevicesTopologyPeerDescriptor in
            let info = linkInfo(for: peer)
            return DevicesTopologyPeerDescriptor(
                id: peer.deviceID.fingerprint,
                medium: info.medium,
                badgeText: info.badge,
                reconnecting: info.reconnecting,
                rttMilliseconds: info.rtt
            )
        }
        var layout = DevicesTopologyPlanner.layout(
            size: size,
            peers: descriptors,
            bottomInset: topologyPageCount > 1 ? 72 : 40
        )
        for index in layout.nodes.indices {
            layout.nodes[index].segment.highlighted = layout.nodes[index].id == focused
        }
        return layout
    }

    // MARK: - 本机详情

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

    private var localBentoGrid: some View {
        let onlineCount = onlineCount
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
                    Text("在「添加电脑」中查找附近设备")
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
            return "正在监听局域网"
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

    private var trustProvenanceLabel: String {
        let date = peer.trustedAt.formatted(date: .abbreviated, time: .omitted)
        if let introducerID = peer.introducedBy {
            if let introducerName = model.peers.first(where: { $0.deviceID == introducerID })?.name {
                return "经由「\(introducerName)」自动加入 · \(date)"
            }
            return "自动加入网络 · \(date)"
        }
        return "配对于 \(date)"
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

            DFAdaptiveColumns(sideWidth: 300, mainMinWidth: 400, spacing: DFSpace.m, equalHeight: true) {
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
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                if session.canChangeClipboardSync {
                    clipboardMenu
                    settingDivider
                }
                PeerSoundRow(sound: session.systemSound, available: session.soundAvailable, online: session.mainActive)
                settingDivider
                PeerSettingButton(
                    title: "锁屏与唤醒", symbol: "lock",
                    value: screenLinkValue,
                    available: session.screenLinkAvailable || session.screenLinkEnabled
                ) {
                    PeerScreenLinkControls(session: session)
                }
                settingDivider
                if let updates = model.runtime?.updates {
                    PeerUpdateSection(updates: updates, peerID: peer.deviceID.fingerprint, session: session)
                } else {
                    PeerSettingLabel(title: "局域网更新", symbol: "arrow.down.circle", value: "不可用", available: false)
                }
            }
            .padding(.horizontal, DFSpace.s)
            .padding(.vertical, DFSpace.xs)

            Spacer(minLength: 0)
            DFGlassDivider()
            HStack(spacing: DFSpace.s) {
                Text(trustProvenanceLabel)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(2)
                Spacer(minLength: DFSpace.xs)
                Button(role: .destructive, action: forget) {
                    Text("解除配对…")
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.danger)
                        .frame(minHeight: DFMetrics.compactControlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .padding(.vertical, DFSpace.s)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dfCard(radius: DFRadius.glassInner)
    }

    private var screenLinkValue: String {
        if session.screenLinkEnabled { return "已开启" }
        if session.screenLinkAvailable { return "关闭" }
        return session.mainActive ? "暂不可用" : "—"
    }

    private var settingDivider: some View {
        // Align the hairline with the text after DFSettingRow’s icon and gap.
        DFGlassDivider(inset: 22 + DFSpace.m)
            .padding(.horizontal, DFSpace.s)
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
        // 自动模式的首选：雷电 > 有线 > Wi-Fi，同类介质再比延迟。
        let lowestReachableIface = session.probedRoutes
            .filter { $0.reachable && $0.rttMilliseconds != nil && !NativeNetworkInterfaces.isSystemVirtualInterface($0.interfaceName) }
            .sorted { ($0.rank, $0.rttMilliseconds ?? UInt64.max, $0.interfaceName) < ($1.rank, $1.rttMilliseconds ?? UInt64.max, $1.interfaceName) }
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
                        return ipv4.name == lowestReachableIface ? "首选" : "可用"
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
            let lRank = model.networkInterfaces.first(where: { $0.name == lhs.interfaceName })?.rank ?? 3
            let rRank = model.networkInterfaces.first(where: { $0.name == rhs.interfaceName })?.rank ?? 3
            if lRank != rRank { return lRank < rRank }
            let lRTT = lhs.rttMs ?? UInt64.max
            let rRTT = rhs.rttMs ?? UInt64.max
            return (lRTT, lhs.endpoint) < (rRTT, rhs.endpoint)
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
            (value: "", title: "自动 · 雷电优先")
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

            Spacer(minLength: 0)

            if collapseUnreachable {
                DFGlassDivider()
                unreachableRoutesStrip(unreachableItems)
            }

            DFGlassDivider()
            linkActions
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

    private var linkActions: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                if !session.mainActive {
                    Group {
                        Button("更改地址") {
                            if !editingAddress {
                                host = session.manualAddress?.host ?? ""
                                port = session.manualAddress?.port ?? ""
                            }
                            withMotion(DFMotion.snappy) { editingAddress.toggle() }
                        }
                        Button("重新发现") { Task { await session.rediscoverAddress() } }
                    }
                    .disabled(session.busy)
                }
                Spacer(minLength: DFSpace.xs)
                LinkTrendView(history: session.linkTrend, available: session.canShareRTT, sessions: model.sessions)
            }
            if !session.mainActive && editingAddress {
                HStack(spacing: DFSpace.s) {
                    TextField("对端 IPv4 或主机名", text: $host).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $port).textFieldStyle(.roundedBorder).frame(width: 84)
                    Button("连接") { Task { await model.connect(peer, host: host, port: port, replacingAddress: true) } }
                }
                .disabled(session.busy)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .buttonStyle(.df(.secondary, compact: true))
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
        let tint: Color = unreachable ? DFPalette.tertiaryText(scheme) : DFPalette.secondaryText(scheme)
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
                    routeBadge("首选", tint: DFPalette.success)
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
                        .foregroundStyle(RouteLatencyBars.tint(level: RouteLatencyBars.level(rtt: rtt, unreachable: false)))
                } else {
                    Text(unreachable ? "不可达" : "—")
                        .foregroundStyle(unreachable ? DFPalette.warning : DFPalette.tertiaryText(scheme))
                }
            }
            .font(DFType.detail.monospacedDigit())
            .frame(minWidth: 44, alignment: .trailing)

            RouteLatencyBars(level: RouteLatencyBars.level(rtt: item.rttMs, unreachable: unreachable))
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

    private var clipboardMenu: some View {
        let choices: [(direction: ClipboardSyncDirection, title: String)] = [
            (.both, "双向"), (.sendOnly, "仅发送"), (.receiveOnly, "仅接收"), (.paused, "关闭")
        ]
        let current = choices.first { $0.direction == session.clipboardDirection }?.title ?? "关闭"
        return Menu {
            ForEach(choices, id: \.direction) { choice in
                Button {
                    session.setClipboardDirection(choice.direction)
                } label: {
                    if choice.direction == session.clipboardDirection {
                        Label(choice.title, systemImage: "checkmark")
                    } else {
                        Text(choice.title)
                    }
                }
            }
            Divider()
            Text("以本机为准，收藏列表仅在双向模式下同步。")
        } label: {
            PeerSettingLabel(title: "剪贴板同步", symbol: "doc.on.clipboard", value: current, isMenu: true)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("剪贴板同步")
        .accessibilityValue(current)
    }
}

private struct PeerSettingLabel: View {
    let title: String
    let symbol: String
    let value: String
    var available = true
    var isMenu = false
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        DFSettingRow(title: title, symbol: symbol) {
            HStack(spacing: DFSpace.s) {
                Text(value).font(DFType.detail).dfSecondaryText()
                Image(systemName: isMenu ? "chevron.up.chevron.down" : "chevron.right")
                    .font(DFType.icon(.micro, weight: .semibold))
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                    .frame(width: DFSpace.m)
                    .opacity(available ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
        .lineLimit(1)
        .foregroundStyle(available ? Color.primary : DFPalette.secondaryText(scheme))
        .padding(.horizontal, DFSpace.s)
        .background(hovering && available ? DFPalette.hover : Color.clear,
                    in: RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct PeerSettingButton<Detail: View>: View {
    let title: String
    let symbol: String
    let value: String
    var available = true
    @ViewBuilder let detail: () -> Detail
    @State private var showing = false

    var body: some View {
        let label = PeerSettingLabel(title: title, symbol: symbol, value: value, available: available)
        if available {
            Button { showing.toggle() } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(value)
                .popover(isPresented: $showing) {
                    detail()
                        .frame(width: 300, alignment: .leading)
                        .padding(DFMetrics.cardPadding)
                }
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue(value == "—" ? "连接后可用" : value)
                .onAppear { showing = false }
        }
    }
}

private struct PeerSoundRow: View {
    @ObservedObject var sound: PeerSystemSound
    let available: Bool
    let online: Bool

    private var value: String {
        switch sound.mode {
        case .share: "共享本机声音"
        case .listen: sound.volume == 0 ? "播放 · 静音" : "播放 · \(Int((sound.volume * 100).rounded()))%"
        case .off:
            if !sound.status.isEmpty { "检查设置" }
            else if available { "关闭" }
            else { online ? "暂不可用" : "—" }
        }
    }

    var body: some View {
        PeerSettingButton(
            title: "系统声音", symbol: "speaker.wave.2", value: value,
            available: available || sound.mode != .off || !sound.status.isEmpty
        ) {
            PeerSystemSoundControls(sound: sound, available: available)
        }
    }
}

// MARK: - 链路延迟信号格

/// Signal-strength style meter so link quality reads without parsing numbers.
private struct RouteLatencyBars: View {
    let level: Int
    var scale: CGFloat = 1
    @Environment(\.colorScheme) private var scheme

    static func level(rtt: UInt64?, unreachable: Bool) -> Int {
        unreachable ? 0 : LinkLatency.level(rtt: rtt)
    }

    static func tint(level: Int) -> Color { LinkLatency.tint(level: level) }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { bar in
                Capsule()
                    .fill(bar <= level ? Self.tint(level: level) : DFPalette.tertiaryText(scheme).opacity(0.35))
                    .frame(width: 3 * scale, height: CGFloat(4 + bar * 3) * scale)
            }
        }
        .frame(width: 20 * scale, height: 16 * scale, alignment: .bottom)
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

    var body: some View {
        let state = updates.peerStates[peerID]
        let pushMessage = updates.pushMessages[peerID]
        let pushing = updates.isPushing(to: peerID)
        let (peerLabel, flow, blockedText) = versionInfo
        let ready = session.mainActive && session.updatesAvailable && updates.channel.allowsPeerSharing
        let status = statusLabel(flow: flow, pushing: pushing, blockedText: blockedText)

        PeerSettingButton(
            title: "局域网更新", symbol: "arrow.down.circle",
            value: status.text,
            available: ready || flow != .unknown || pushMessage != nil
        ) {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    DFSectionLabel("局域网更新", icon: .download)
                    Spacer(minLength: DFSpace.xs)
                    DFGlassMicroBadge(status.text, tint: status.tint)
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
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                actionRow(flow: flow, state: state != nil, blockedText: blockedText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var versionInfo: (String, Flow, String?) {
        switch updates.relation(for: peerID) {
        case let .peerNewer(offer): (offer.release.displayLabel, .pull, nil)
        case let .localNewer(offer): (offer.release.displayLabel, .push, nil)
        case let .same(offer): (offer.release.displayLabel, .same, nil)
        case let .incompatibleChannel(offer): (offer.release.displayLabel, .blocked, "不同通道")
        case let .incompatibleArchitecture(offer): (offer.release.displayLabel, .blocked, "不同架构")
        case .none: ("未知", .unknown, nil)
        }
    }

    private func statusLabel(flow: Flow, pushing: Bool, blockedText: String?) -> (text: String, tint: Color?) {
        if pushing { return ("推送中", DFPalette.systemAccent) }
        if updates.isRequestingUpdate(from: peerID) { return ("请求中", DFPalette.systemAccent) }
        switch flow {
        case .push: return ("可推送", DFPalette.systemAccent)
        case .pull: return ("可更新", DFPalette.success)
        case .same: return ("版本一致", DFPalette.success)
        case .blocked: return (blockedText ?? "不兼容", DFPalette.warning)
        case .unknown:
            if !session.mainActive { return ("等待连接", nil) }
            if !updates.channel.allowsPeerSharing { return ("当前通道不可用", nil) }
            return (session.updatesAvailable ? "等待版本信息" : "暂不可用", nil)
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
            HStack(spacing: DFSpace.s) {
                DFSectionLabel("连接地址", icon: .wifi)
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
                    Text(model.newPairingPaused
                         ? "请前往「设置 → 通用」关闭「暂停新配对」后再添加电脑。"
                         : "在另一台 Mac 上打开 DeskFuse 即可发现。加入同一网络后，已配对的电脑会自动互联，无需逐一配对。")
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
                        Text("「\(request.name)」请求加入网络").font(DFType.bodyMedium)
                        Text("允许后将保存互信，并与网内已配对设备自动互联。").font(DFType.caption).dfSecondaryText()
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
            guard !model.newPairingPaused else { return }
            await model.startDiscovery(restart: true)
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
        if model.newPairingPaused { return "已暂停新配对" }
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

    /// Connected peers need no action here; paired but offline ones stay for 重新配对.
    private var addableNearby: [DiscoveredDevice] {
        model.nearbyPairingDevices.filter { device in
            guard let peer = model.peers.first(where: { $0.deviceID == device.advertisedIdentity }) else { return true }
            return model.session(for: peer)?.mainActive != true
        }
    }

    private var nearbyCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            if addableNearby.isEmpty {
                let searching = model.discovering && !model.discoveryReady && model.discoveryError == nil
                DFEmptyState(icon: .wifi, title: searching ? "正在搜索附近的 Mac…" : "还没有发现电脑",
                             message: "确保两台 Mac 连接到同一局域网，并都打开了 DeskFuse。",
                             actionTitle: searching ? nil : "重新扫描",
                             action: { Task { await model.startDiscovery(restart: true) } })
                    .frame(minHeight: 180)
                    .transition(.opacity)
            } else {
                VStack(spacing: DFSpace.s) {
                    ForEach(addableNearby) { device in
                        let peer = model.peers.first { $0.deviceID == device.advertisedIdentity }
                        let name = peer?.name ?? device.name
                        HStack(spacing: DFSpace.m) {
                            DeviceProductIconView(displayName: name, size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(name).font(DFType.bodyMedium)
                                Text(peer == nil ? (device.purpose == .pairing ? "可配对" : "在线 · 可配对") : "本机已有配对记录")
                                    .font(DFType.tiny).dfSecondaryText()
                            }
                            Spacer()
                            if let peer {
                                Button("重新配对…") { repairing = peer }
                                    .buttonStyle(.dfSecondary)
                                    .disabled(!model.canInitiatePairing)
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
        .animation(reduceMotion ? .easeOut(duration: 0.14) : DFMotion.snappy, value: addableNearby.count)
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
// MARK: - 设备网络图几何规划（纯计算，便于回归单测）

struct DevicesTopologyPeerDescriptor: Equatable, Sendable {
    let id: String
    let medium: DeviceLinkMedium
    let badgeText: String?
    let reconnecting: Bool
    var rttMilliseconds: UInt64? = nil
}

struct DevicesTopologyNode: Identifiable, Equatable, Sendable {
    let id: String
    /// 节点图标中心。
    let center: CGPoint
    /// 名称放在图标上方（位于本机上方的节点），避免连线穿过文字。
    let labelAbove: Bool
    let badgeCenter: CGPoint
    var segment: DeviceLinkSegment
}

struct DevicesTopologyLayout: Equatable, Sendable {
    let hubCenter: CGPoint
    let hubLabelCenter: CGPoint
    var nodes: [DevicesTopologyNode]
    var segments: [DeviceLinkSegment]
}

enum DevicesTopologyPlanner {
    /// 单页环绕上限：再多就分页，避免节点互相挤压。
    static let pageSize = 8
    static let nodeWidth: CGFloat = 120
    static let tileSize: CGFloat = 48
    static let selectedTileSize: CGFloat = 56
    static let hubSize: CGFloat = 84
    static let hubLabelWidth: CGFloat = 132
    static let hubLabelHeight: CGFloat = 30
    /// 没有已配对设备时，环上唯一的「添加电脑」节点。
    static let addNodeID = "__add__"

    /// 左上角状态与操作区。
    private static let topInset: CGFloat = 52
    /// 节点整体（图标 + 名称）相对图标中心的纵向半径。
    private static let nodeReach: CGFloat = 46
    /// 连线止于图标边缘外 5pt。
    private static let tileClearance: CGFloat = 5
    private static let badgeT: CGFloat = 0.55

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

    /// 环绕角度（弧度，屏幕坐标，-π/2 为正上）。本机名称固定在左侧，所以最宽的空隙朝左。
    static func ringAngles(count: Int) -> [CGFloat] {
        switch count {
        case 0, 1: return [0]
        case 2: return [-.pi / 2, .pi / 2]
        default:
            let step = 2 * .pi / CGFloat(count)
            return (0..<count).map { .pi + step / 2 + CGFloat($0) * step }
        }
    }

    static func layout(
        size: CGSize,
        peers: [DevicesTopologyPeerDescriptor],
        bottomInset: CGFloat = 40
    ) -> DevicesTopologyLayout {
        let width = max(320, size.width)
        let height = max(300, size.height)
        let hub = CGPoint(x: width * 0.5, y: topInset + (height - topInset - bottomInset) * 0.5)
        let radiusX = max(60, width * 0.5 - nodeWidth * 0.5 - 8)
        let radiusY = max(60, (height - topInset - bottomInset) * 0.5 - nodeReach)
        let hubLabelCenter = CGPoint(x: hub.x - hubSize * 0.5 - 12 - hubLabelWidth * 0.5, y: hub.y)

        var nodes: [DevicesTopologyNode] = []
        for (peer, angle) in zip(peers, ringAngles(count: peers.count)) {
            let center = CGPoint(x: hub.x + radiusX * cos(angle), y: hub.y + radiusY * sin(angle))
            let dx = center.x - hub.x
            let dy = center.y - hub.y
            let length = max(1, hypot(dx, dy))
            let ux = dx / length
            let uy = dy / length
            let to = CGPoint(
                x: center.x - ux * (tileSize * 0.5 + tileClearance),
                y: center.y - uy * (tileSize * 0.5 + tileClearance)
            )
            // 向远离水平轴的方向微弯，贴近本机名称的连线不会压到文字。
            var px = -uy
            var py = ux
            if py * uy < 0 {
                px = -px
                py = -py
            }
            let bend = length * 0.07
            let control = CGPoint(
                x: (hub.x + to.x) * 0.5 + px * bend,
                y: (hub.y + to.y) * 0.5 + py * bend
            )
            let t = badgeT
            let u = 1 - t
            let badgeCenter = CGPoint(
                x: u * u * u * hub.x + 3 * u * t * control.x + t * t * t * to.x,
                y: u * u * u * hub.y + 3 * u * t * control.y + t * t * t * to.y
            )
            nodes.append(DevicesTopologyNode(
                id: peer.id,
                center: center,
                labelAbove: center.y < hub.y - 0.5,
                badgeCenter: badgeCenter,
                segment: DeviceLinkSegment(
                    id: peer.id,
                    from: hub,
                    to: to,
                    medium: peer.medium,
                    badgeText: peer.badgeText,
                    reconnecting: peer.reconnecting,
                    control1: control,
                    control2: control,
                    rttMilliseconds: peer.rttMilliseconds
                )
            ))
        }

        if peers.isEmpty {
            let center = CGPoint(x: hub.x + radiusX, y: hub.y)
            nodes.append(DevicesTopologyNode(
                id: addNodeID,
                center: center,
                labelAbove: false,
                badgeCenter: center,
                segment: DeviceLinkSegment(
                    id: addNodeID,
                    from: hub,
                    to: CGPoint(x: center.x - tileSize * 0.5 - tileClearance, y: center.y),
                    medium: .offline
                )
            ))
        }

        return DevicesTopologyLayout(
            hubCenter: hub,
            hubLabelCenter: hubLabelCenter,
            nodes: nodes,
            segments: nodes.map(\.segment)
        )
    }
}
