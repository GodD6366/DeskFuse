import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

private let localSelectionID = "__local__"

struct DevicesPageView: View {
    @ObservedObject var model: DevicesModel
    @Binding var selection: String
    @State private var search = ""
    @State private var showingAdd = false
    @State private var forgetting: TrustedPeer?
    @Environment(\.colorScheme) private var scheme

    init(model: DevicesModel, selection: Binding<String>) {
        self.model = model
        self._selection = selection
    }

    var body: some View {
        HStack(spacing: 0) {
            deviceList
                .frame(width: 296)
                .frame(maxHeight: .infinity)
            DFVerticalDivider()
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DFPalette.canvas(scheme))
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

    // MARK: - 设备列表 (匹配 DevicesPage.vue)

    private var deviceList: some View {
        VStack(spacing: 0) {
            HStack(spacing: DFSpace.s) {
                Text("设备列表").font(DFType.bodyMedium)
                Spacer()
                Button { showingAdd = true } label: { DFIcon(.plus, size: 15) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("添加电脑")
                Button { Task { await refresh() } } label: { DFIcon(.refreshCw, size: 14) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("刷新设备")
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .frame(height: 46)

            DFSearchField(placeholder: "搜索设备名称或地址", text: $search)
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.bottom, DFSpace.m)

            DFDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    if localMatches {
                        groupTitle("本机")
                        localRow
                    }

                    if !filteredPeers.isEmpty {
                        groupTitle("已配对（\(filteredPeers.count)）")
                        ForEach(filteredPeers, id: \.deviceID.fingerprint) { peer in
                            peerRow(peer)
                        }
                    }

                    let hasSearchQuery = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if (!hasSearchQuery && model.discovering) || !filteredNearbyDevices.isEmpty {
                        nearbySection
                    }

                    if filteredPeers.isEmpty && filteredNearbyDevices.isEmpty {
                        Text(hasSearchQuery
                             ? "没有匹配的设备"
                             : "还没有发现或配对其他设备")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .padding(.horizontal, DFSpace.s)
                            .padding(.top, DFSpace.m)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, DFSpace.m)
            }
            .scrollIndicators(.never)
        }
        .background(DFPalette.canvas(scheme))
    }

    private func groupTitle(_ text: String) -> some View {
        Text(text)
            .font(DFType.caption.weight(.medium))
            .dfSecondaryText()
            .padding(.horizontal, DFSpace.s)
            .padding(.top, DFSpace.s)
            .padding(.bottom, 2)
    }

    private var localMatches: Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return DevicesModel.localDeviceName().localizedCaseInsensitiveContains(query)
    }

    private var filteredPeers: [TrustedPeer] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.peers }
        return model.peers.filter {
            $0.name.localizedCaseInsensitiveContains(query)
            || $0.deviceID.fingerprint.localizedCaseInsensitiveContains(query)
        }
    }

    private var filteredNearbyDevices: [DiscoveredDevice] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let devices = model.nearbyAddableDevices
        guard !query.isEmpty else { return devices }
        return devices.filter {
            $0.name.localizedCaseInsensitiveContains(query)
            || $0.advertisedIdentity.fingerprint.localizedCaseInsensitiveContains(query)
        }
    }

    private var localRow: some View {
        let selected = selection == localSelectionID
        return Button {
            selection = localSelectionID
        } label: {
            HStack(spacing: DFSpace.m) {
                DeviceProductIconView(
                    displayName: DevicesModel.localDeviceName(),
                    modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                    size: 42
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(DevicesModel.localDeviceName())
                        .font(DFType.bodyMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.identityReady ? DFPalette.success : DFPalette.warning)
                            .frame(width: 6, height: 6)
                        Text(model.identityReady ? "运行中" : "正在读取身份…")
                            .font(DFType.caption)
                            .dfSecondaryText()
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(selected ? DFPalette.surface(scheme) : .clear)
                    .shadow(color: selected ? Color.black.opacity(scheme == .dark ? 0.22 : 0.06) : .clear, radius: 3, y: 1)
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func peerRow(_ peer: TrustedPeer) -> some View {
        let session = model.session(for: peer)
        let selected = selection == peer.deviceID.fingerprint
        let active = session?.mainActive == true
        return Button {
            selection = peer.deviceID.fingerprint
            if session == nil { _ = model.createSession(peer) }
        } label: {
            HStack(spacing: DFSpace.m) {
                DeviceProductIconView(displayName: peer.name, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name)
                        .font(DFType.bodyMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        if session?.reconnecting == true {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle()
                                .fill(active ? DFPalette.success : DFPalette.tertiaryText(scheme))
                                .frame(width: 6, height: 6)
                        }
                        Text(peerSubtitle(session))
                            .font(DFType.caption)
                            .dfSecondaryText()
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(selected ? DFPalette.surface(scheme) : .clear)
                    .shadow(color: selected ? Color.black.opacity(scheme == .dark ? 0.22 : 0.06) : .clear, radius: 3, y: 1)
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func peerSubtitle(_ session: DevicesPeerSession?) -> String {
        guard let session else { return "离线 · 尚未建立会话" }
        if session.mainActive {
            return "\(session.mainSnapshot?.transport.rawValue.uppercased() ?? "已连接") · 在线"
        }
        if session.reconnecting { return "正在恢复连接" }
        if session.hasMainAttempt { return "正在连接" }
        return "离线 · 可重新连接"
    }

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            HStack(spacing: DFSpace.xs) {
                groupTitle("附近可添加")
                Spacer()
                if model.discovering && !model.discoveryReady && model.discoveryError == nil {
                    ProgressView().controlSize(.mini)
                        .padding(.trailing, DFSpace.xs)
                } else if model.discoveryReady {
                    Button {
                        Task { await model.startDiscovery(restart: true) }
                    } label: {
                        HStack(spacing: 4) {
                            DFIcon(.refreshCw, size: 11)
                            Text("重新扫描")
                        }
                    }
                    .buttonStyle(.df(.plain, compact: true))
                }
            }
            if filteredNearbyDevices.isEmpty {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.wifi, size: 13)
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                    Text(model.discovering && !model.discoveryReady ? "正在同一网络中查找…" : "暂未发现新的电脑")
                        .font(DFType.caption)
                        .dfSecondaryText()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(
                    DFPalette.control(scheme).opacity(0.55),
                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
            } else {
                ForEach(filteredNearbyDevices) { device in
                    HStack(spacing: DFSpace.m) {
                        DeviceProductIconView(displayName: device.name, size: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.name).font(DFType.body).lineLimit(1)
                            Text("同一网络 · 附近设备")
                                .font(DFType.tiny).dfSecondaryText()
                        }
                        Spacer()
                        Button("添加") {
                            Task { await model.connectDiscovered(device) }
                        }
                        .buttonStyle(.df(.secondary, compact: true))
                        .disabled(model.busy || model.hasAttempt)
                    }
                    .padding(DFSpace.m)
                    .dfCard(radius: DFRadius.control)
                }
            }
        }
    }

    // MARK: - 详情面板

    @ViewBuilder private var detailPane: some View {
        if let peer = selectedPeer {
            if let session = model.session(for: peer) {
                PeerDetailView(model: model, peer: peer, session: session,
                               forget: { forgetting = peer })
            } else {
                UnmanagedPeerDetailView(model: model, peer: peer, forget: { forgetting = peer })
            }
        } else {
            localDetailPane
        }
    }

    private var selectedPeer: TrustedPeer? {
        guard selection != localSelectionID else { return nil }
        return model.peers.first { $0.deviceID.fingerprint == selection }
    }

    private var localDetailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                if let error = model.connectionError {
                    DFNotice(tone: .warning, title: "连接未建立", message: error)
                }
                if let error = model.discoveryError {
                    DFNotice(tone: .warning, title: "设备发现暂不可用", message: error,
                             actionTitle: "重新扫描", action: { Task { await model.startDiscovery(restart: true) } })
                }
                // Head card (matches DevicesPage.vue head-card)
                HStack(spacing: DFSpace.l) {
                    DeviceProductIconView(
                        displayName: DevicesModel.localDeviceName(),
                        modelIdentifier: DeviceProductIconResolver.localModelIdentifier,
                        size: 58
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text(DevicesModel.localDeviceName())
                            .font(DFType.title)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(model.identityReady ? DFPalette.success : DFPalette.warning)
                                .frame(width: 7, height: 7)
                            Text(model.identityReady ? "运行中" : "正在读取身份…")
                                .font(DFType.detail)
                                .foregroundStyle(model.identityReady ? DFPalette.success : DFPalette.warning)
                        }
                    }
                    Spacer()
                    Button {
                        showingAdd = true
                    } label: {
                        HStack(spacing: 5) {
                            DFIcon(.plus, size: 12, lineWidth: 2.1)
                            Text("添加电脑")
                        }
                    }
                    .buttonStyle(.dfPrimary)
                }
                .padding(DFMetrics.cardPadding)
                .dfCard()

                // Info card (matches DevicesPage.vue info)
                VStack(spacing: 0) {
                    localInfoRow(icon: .power, label: "运行状态",
                                 value: model.identityReady ? "运行中" : "正在读取身份…")
                    DFDivider()
                    localInfoRow(icon: .mouse, label: "键鼠",
                                 value: localInputSummary)
                    DFDivider()
                    localInfoRow(icon: .laptop, label: "系统",
                                 value: ProcessInfo.processInfo.operatingSystemVersionString)
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .dfCard()

                if model.peers.isEmpty {
                    HStack(spacing: DFSpace.m) {
                        DFIcon(.laptop, size: 18)
                            .foregroundStyle(DFPalette.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("添加另一台电脑")
                                .font(DFType.bodyMedium)
                            Text("配对后即可同步剪贴板、共享键鼠、传输文件和麦克风。")
                                .font(DFType.detail)
                                .dfSecondaryText()
                        }
                        Spacer()
                        Button("添加电脑") { showingAdd = true }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                    .padding(DFMetrics.cardPadding)
                    .dfCard()
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DFMetrics.pageInset)
        }
        .scrollIndicators(.never)
        .background(DFPalette.canvas(scheme))
    }

    private var localInputSummary: String {
        if let owner = model.controlSession { return "正在控制 \(owner.peer.name)" }
        if let owner = model.receiveOwner { return "正在接收 \(owner.peer.name) 的键鼠" }
        return model.screenCrossing ? "键鼠在本机 · 自动跨屏已开启" : "键鼠在本机"
    }

    private func localInfoRow(icon: DFLucideIcon, label: String, value: String, mono: Bool = false) -> some View {
        HStack(spacing: DFSpace.m) {
            DFIcon(icon, size: 16)
                .dfSecondaryText()
                .frame(width: 18)
            Text(label)
                .font(DFType.body)
                .foregroundStyle(.primary)
            Spacer(minLength: DFSpace.m)
            Text(value)
                .font(mono ? DFType.mono : DFType.detail)
                .dfSecondaryText()
                .textSelection(.enabled)
                .lineLimit(1)
        }
        .frame(minHeight: 44)
    }

    private func refresh() async {
        model.refreshSessions()
        if !model.identityReady { await model.start() }
    }
}

private struct PeerDetailView: View {
    @ObservedObject var model: DevicesModel
    let peer: TrustedPeer
    @ObservedObject var session: DevicesPeerSession
    let forget: () -> Void
    @State private var editingAddress = false
    @State private var host = ""
    @State private var port = ""
    @Environment(\.colorScheme) private var scheme

    private var activeIssueMessage: String? {
        if let featureError = session.inputError ?? session.clipboardError ?? session.transferError ?? session.audioError {
            return featureError
        }
        // When auto-reconnect is actively retrying, the header and connection status row
        // already show the recovery state; avoid stacking a redundant warning banner.
        if session.reconnecting { return nil }
        return session.mainError
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                header
                if let error = activeIssueMessage {
                    DFNotice(
                        tone: .warning,
                        title: "设备遇到问题",
                        message: error,
                        actionTitle: !session.mainActive && session.canReconnect ? "重新连接" : nil,
                        action: !session.mainActive && session.canReconnect ? { Task { await session.reconnect() } } : nil
                    )
                }
                infoCard
                routeCard
                capabilityCard
                if let updates = model.runtime?.updates,
                   (session.mainActive && session.updatesAvailable || updates.pushMessages[peer.deviceID.fingerprint] != nil) {
                    PeerUpdateCard(
                        updates: updates,
                        peerID: peer.deviceID.fingerprint,
                        session: session
                    )
                }
                HStack {
                    Button("解除配对…", role: .destructive, action: forget)
                        .buttonStyle(.df(.destructive, compact: true))
                    Spacer()
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DFMetrics.pageInset)
        }
        .scrollIndicators(.never)
        .background(DFPalette.canvas(scheme))
    }

    private var inlineRecoveryActions: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                Button("更改地址") {
                    if !editingAddress {
                        host = session.manualAddress?.host ?? ""
                        port = session.manualAddress?.port ?? ""
                    }
                    editingAddress.toggle()
                }
                Button("重新发现") { Task { await session.rediscoverAddress() } }
            }
            if editingAddress {
                HStack(spacing: DFSpace.s) {
                    TextField("对端 IPv4 或主机名", text: $host).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $port).textFieldStyle(.roundedBorder).frame(width: 84)
                    Button("连接") { Task { await model.connect(peer, host: host, port: port, replacingAddress: true) } }
                }
            }
        }
        .buttonStyle(.df(.secondary, compact: true))
        .disabled(session.busy)
    }

    private var header: some View {
        HStack(spacing: DFSpace.l) {
            DeviceProductIconView(
                displayName: peer.name,
                size: 58,
                statusTint: session.mainActive ? DFPalette.success : nil
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(peer.name).font(DFType.title)
                HStack(spacing: 6) {
                    Circle()
                        .fill(session.mainActive ? DFPalette.success : DFPalette.tertiaryText(scheme))
                        .frame(width: 7, height: 7)
                    Text(session.mainActive ? "已连接" : "离线")
                        .font(DFType.detail)
                        .foregroundStyle(session.mainActive ? Color.primary : DFPalette.secondaryText(scheme))
                }
                if let message = session.recoveryMessage, !session.mainActive {
                    Text(message)
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            }
            Spacer()
            if session.mainActive {
                Button("断开") { session.disconnect() }
                    .buttonStyle(.df(.secondary, compact: true))
            } else if session.canReconnect {
                Button("重新连接") { Task { await session.reconnect() } }
                    .buttonStyle(.dfPrimary)
            }
        }
        .padding(DFMetrics.cardPadding)
        .dfCard()
    }

    private var infoCard: some View {
        VStack(spacing: 0) {
            DFValueRow(title: "连接状态", value: session.mainStatus)
            DFDivider()
            DFValueRow(title: "配对时间", value: peer.trustedAt.formatted(date: .abbreviated, time: .shortened))
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .padding(.vertical, DFSpace.xs)
        .dfCard()
    }

    private struct RouteRowItem: Identifiable {
        let id: String
        let active: Bool
        let endpoint: String
        let source: String
        let path: String
        let status: String
        let rttMs: UInt64?
    }

    private var routeItems: [RouteRowItem] {
        var items: [RouteRowItem] = []
        let activeInterfaces = session.activeInterfaceNames.filter { !NativeNetworkInterfaces.isSystemVirtualInterface($0) }
        var activeEndpointText: String?

        if session.mainActive {
            let transport = session.mainSnapshot?.transport == .quic ? "QUIC" : "TCP"
            let ifaceLabel: String = {
                if let name = activeInterfaces.first {
                    if let kind = model.interfaceKind(name) { return "\(kind) · \(name)" }
                    return name
                }
                return session.activeRouteDisplayKind ?? ""
            }()
            let endpoint = session.activeRemoteEndpoint
                ?? (ifaceLabel.isEmpty ? "局域网直连" : ifaceLabel)
            activeEndpointText = endpoint
            let source = session.manualAddress != nil ? "手动地址 · \(transport)" : "局域网 · \(transport)"
            items.append(RouteRowItem(
                id: "active",
                active: true,
                endpoint: endpoint,
                source: source,
                path: endpoint == ifaceLabel ? "" : ifaceLabel,
                status: "当前连接",
                rttMs: session.controlRoundTripMilliseconds
            ))
        }

        let activeSet = Set(activeInterfaces)
        let seenInterfaces = model.interfacesSeen(for: peer.deviceID)
            .filter { !activeSet.contains($0) && !NativeNetworkInterfaces.isSystemVirtualInterface($0) }
            .sorted { lhs, rhs in
                let lr = model.networkInterfaces.first(where: { $0.name == lhs })?.rank ?? (lhs.hasPrefix("bridge") ? 0 : 3)
                let rr = model.networkInterfaces.first(where: { $0.name == rhs })?.rank ?? (rhs.hasPrefix("bridge") ? 0 : 3)
                return (lr, lhs) < (rr, rhs)
            }
        for name in seenInterfaces {
            let kind = model.interfaceKind(name) ?? "局域网"
            items.append(RouteRowItem(
                id: "seen-\(name)",
                active: false,
                endpoint: "\(kind) · \(name)",
                source: "局域网发现",
                path: "",
                status: "可用",
                rttMs: nil
            ))
        }

        if let manual = session.manualAddress {
            let manualEndpoint = "\(manual.host):\(manual.port)"
            if manualEndpoint != activeEndpointText {
                items.append(RouteRowItem(
                    id: "manual-\(manualEndpoint)",
                    active: false,
                    endpoint: manualEndpoint,
                    source: "手动配置",
                    path: "",
                    status: session.mainActive ? "备用" : "待连接",
                    rttMs: nil
                ))
            }
        }
        return items
    }

    private var routeCard: some View {
        let items = routeItems
        let interfaces = model.networkInterfaces.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
        return VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFSectionLabel("连接与路由", icon: .arrowUpDown)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(DFType.caption)
                        .monospacedDigit()
                        .dfSecondaryText()
                }
                Spacer()
                Button {
                    Task { await model.startDiscovery(restart: true) }
                } label: {
                    HStack(spacing: 4) {
                        DFIcon(.refreshCw, size: 12)
                        Text("刷新")
                    }
                }
                .buttonStyle(.df(.plain, compact: true))
            }

            if items.isEmpty {
                Text("暂未发现连接地址。请确认对方应用正在运行后刷新，或通过更改地址手动连接。")
                    .font(DFType.detail)
                    .dfSecondaryText()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { DFDivider() }
                        routeRow(item)
                    }
                }
            }

            DFDivider()

            HStack(spacing: DFSpace.m) {
                Text("优先链路")
                    .font(DFType.detail)
                    .dfSecondaryText()
                Spacer()
                Picker("优先链路", selection: Binding(get: { model.selectedNetworkInterface },
                                                  set: { model.selectNetworkInterface($0) })) {
                    Text("自动（雷电 > 有线 > Wi-Fi）").tag("")
                    ForEach(interfaces) { interface in Text("仅 \(interface.title)").tag(interface.name) }
                    if !model.selectedNetworkInterface.isEmpty,
                       !interfaces.contains(where: { $0.name == model.selectedNetworkInterface }) {
                        Text("\(model.selectedNetworkInterface)（当前不可用）").tag(model.selectedNetworkInterface)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(model.busy || model.hasAttempt)
            }

            if session.canSwitchRoute, routeMismatch {
                Button("按所选链路重新连接") { Task { _ = await session.reconnectOnSelectedRoute() } }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(session.busy)
            }

            Text(model.selectedNetworkInterface.isEmpty
                 ? "自动模式优先选择雷电、有线、Wi-Fi 链路；刷新会重新发现候选链路，不会中断当前连接。"
                 : "已锁定优先链路；重连时将仅通过所选网卡建立连接。")
                .font(DFType.caption)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)

            if !session.mainActive {
                DFDivider()
                inlineRecoveryActions
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    private func routeRow(_ item: RouteRowItem) -> some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            Circle()
                .fill(item.active ? DFPalette.accent : Color.clear)
                .overlay(
                    Circle()
                        .strokeBorder(item.active ? DFPalette.accent : DFPalette.tertiaryText(scheme), lineWidth: 1.5)
                )
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.endpoint)
                    .font(DFType.mono)
                    .textSelection(.enabled)
                    .lineLimit(1)
                HStack(spacing: DFSpace.s) {
                    Text(item.source)
                    if !item.path.isEmpty {
                        Text("·")
                        Text(item.path)
                    }
                }
                .font(DFType.caption)
                .dfSecondaryText()
            }

            Spacer(minLength: DFSpace.m)

            VStack(alignment: .trailing, spacing: 2) {
                Text(item.status)
                    .font(DFType.caption)
                    .foregroundStyle(item.active ? DFPalette.success : DFPalette.secondaryText(scheme))
                if let rtt = item.rttMs {
                    Text(rtt == 0 ? "<1 ms" : "\(rtt) ms")
                        .font(DFType.caption)
                        .monospacedDigit()
                        .dfSecondaryText()
                }
            }
        }
        .padding(.vertical, DFSpace.s)
    }

    private var routeMismatch: Bool {
        let selected = model.selectedNetworkInterface
        if !selected.isEmpty {
            return session.routeInterface != selected
        }
        guard let active = session.activeInterfaceNames.first else { return false }
        let activeRank = model.networkInterfaces.first(where: { $0.name == active })?.rank
            ?? (active.hasPrefix("bridge") ? 0 : 3)
        let seen = model.interfacesSeen(for: peer.deviceID)
        return seen.contains { name in
            guard !NativeNetworkInterfaces.isSystemVirtualInterface(name) else { return false }
            let rank = model.networkInterfaces.first(where: { $0.name == name })?.rank
                ?? (name.hasPrefix("bridge") ? 0 : 3)
            return rank < activeRank
        }
    }

    private var capabilityCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            DFSectionLabel("已就绪功能", icon: .stack)
            HStack(spacing: DFSpace.s) {
                clipboardCapability
                capability("键鼠", icon: .keyboard, enabled: session.inputAvailable)
                capability("文件", icon: .arrowUpDown, enabled: session.filesAvailable)
                capability("麦克风", icon: .mic, enabled: session.audioAvailable)
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    private var clipboardCapability: some View {
        VStack(spacing: DFSpace.xs) {
            HStack(spacing: DFSpace.xs) {
                DFIcon(.clipboard, size: 17)
                Text("剪贴板").font(DFType.caption)
            }
            Text(session.clipboardSyncStatus)
                .font(DFType.tiny)
                .foregroundStyle(session.clipboardSyncActive ? DFPalette.success : DFPalette.tertiaryText(scheme))
            Toggle("同步剪贴板", isOn: Binding(
                get: { !session.clipboardSyncPaused },
                set: { session.setClipboardSyncPaused(!$0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(!session.canChangeClipboardSync)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DFSpace.s)
        .background(session.clipboardSyncActive ? DFPalette.accentFaint : DFPalette.control(scheme),
                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
    }

    private func capability(_ title: String, icon: DFLucideIcon, enabled: Bool) -> some View {
        VStack(spacing: DFSpace.xs) {
            DFIcon(icon, size: 17)
                .foregroundStyle(enabled ? DFPalette.accent : DFPalette.secondaryText(scheme))
            Text(title).font(DFType.caption).foregroundStyle(enabled ? Color.primary : Color.secondary)
            Text(enabled ? "可用" : "等待连接")
                .font(DFType.tiny)
                .foregroundStyle(enabled ? DFPalette.success : DFPalette.tertiaryText(scheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DFSpace.m)
        .background(enabled ? DFPalette.accentFaint : DFPalette.control(scheme),
                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
    }
}

private struct PeerUpdateCard: View {
    @ObservedObject var updates: NativeUpdateModel
    let peerID: String
    @ObservedObject var session: DevicesPeerSession

    var body: some View {
        let relation = updates.relation(for: peerID)
        let state = updates.peerStates[peerID]
        let pushMessage = updates.pushMessages[peerID]
        if relation != .none || session.updatesAvailable && updates.channel.allowsPeerSharing || pushMessage != nil {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                DFSectionLabel("局域网更新", icon: .refreshCw)
                switch relation {
                case let .peerNewer(offer):
                    DFSettingRow(
                        title: "对方版本较新：\(offer.release.displayLabel)",
                        detail: pushMessage ?? offer.channel.displayTitle
                    ) {
                        if state != nil, updates.canAutoInstall {
                            Button("从该设备更新") {
                                updates.installFromPeer(peerID: peerID, session: session)
                            }
                            .buttonStyle(.df(.primary, compact: true))
                            .disabled(updates.isBusy)
                        } else if !updates.canAutoInstall {
                            DFStatusPill(text: "需先移入应用程序目录", tone: .warning)
                        } else if session.canRequestPeerOffer {
                            let requesting = updates.isRequestingUpdate(from: peerID)
                            Button(requesting ? "请求中…" : "从该设备更新") {
                                updates.requestUpdate(fromPeer: peerID, session: session)
                            }
                            .buttonStyle(.df(.primary, compact: true))
                            .disabled(updates.isBusy || requesting)
                        } else {
                            DFStatusPill(text: "请从对方设备推送", tone: .neutral)
                        }
                    }
                case let .localNewer(offer):
                    DFSettingRow(
                        title: "对方版本：\(offer.release.displayLabel)",
                        detail: pushMessage ?? "本机版本（\(updates.currentVersionLabel)）更新，可推送给对方安装。"
                    ) {
                        pushAction
                    }
                case let .same(offer):
                    DFSettingRow(
                        title: "对方版本：\(offer.release.displayLabel)",
                        detail: pushMessage ?? "\(offer.channel.displayTitle) · 与本机版本一致"
                    ) {
                        DFStatusPill(text: "版本一致", tone: .success)
                    }
                case let .incompatibleChannel(offer):
                    DFSettingRow(
                        title: "对方版本：\(offer.release.displayLabel)",
                        detail: "对方为\(offer.channel.displayTitle)，与本机通道（\(updates.channel.displayTitle)）不同，不互相替换。"
                    ) {
                        DFStatusPill(text: "不同通道", tone: .neutral)
                    }
                case let .incompatibleArchitecture(offer):
                    DFSettingRow(
                        title: "对方版本：\(offer.release.displayLabel)",
                        detail: "对方架构为 \(offer.architecture.rawValue)，与本机（\(updates.architecture.rawValue)）不同。"
                    ) {
                        DFStatusPill(text: "不同架构", tone: .neutral)
                    }
                case .none:
                    DFSettingRow(title: "本机版本：\(updates.currentVersionLabel)",
                                 detail: pushMessage ?? "对方未报告应用版本；如对方版本较旧，可以推送本机版本。") {
                        if updates.isPushing(to: peerID) || session.updatesAvailable && updates.channel.allowsPeerSharing {
                            pushAction
                        }
                    }
                }
            }
            .padding(DFMetrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dfCard()
        }
    }

    @ViewBuilder
    private var pushAction: some View {
        let active = updates.isPushing(to: peerID)
        HStack(spacing: DFSpace.s) {
            if active {
                Button("取消") { updates.cancelPush(peerID: peerID) }
                    .buttonStyle(.df(.secondary, compact: true))
            }
            Button(active ? "推送中…" : "推送更新") { updates.pushToPeer(peerID: peerID, session: session) }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(active)
        }
    }
}

private struct UnmanagedPeerDetailView: View {
    @ObservedObject var model: DevicesModel
    let peer: TrustedPeer
    let forget: () -> Void
    @State private var host = ""
    @State private var port = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                HStack(spacing: DFSpace.l) {
                    DeviceProductIconView(displayName: peer.name, size: 58)
                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        Text(peer.name).font(DFType.title)
                        Text("已配对 · 尚未建立会话").font(DFType.detail).dfSecondaryText()
                    }
                    Spacer()
                }
                .padding(DFMetrics.cardPadding)
                .dfCard()

                VStack(alignment: .leading, spacing: DFSpace.m) {
                    DFSectionLabel("开始连接", icon: .wifi)
                    HStack(spacing: DFSpace.s) {
                        Button("等待对方连接") {
                            Task { await model.waitForConnection(to: peer) }
                        }
                        .buttonStyle(.dfPrimary)
                        Spacer()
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
                .dfCard()

                Button("解除配对…", role: .destructive, action: forget)
                    .buttonStyle(.df(.destructive, compact: true))
            }
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DFMetrics.pageInset)
        }
        .background(DFPalette.canvas(scheme))
    }
}

// MARK: - 添加设备

struct AddDeviceSheet: View {
    @ObservedObject var model: DevicesModel
    @State private var repairing: TrustedPeer?
    @State private var confirmedRepair: TrustedPeer?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            HStack {
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    Text("添加电脑").font(DFType.pageTitle)
                    Text("在另一台 Mac 上也打开「添加电脑」。点「添加」后，在对端允许请求。")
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
                                Text(connected ? "已连接" : peer == nil ? "可配对" : "本机已有配对记录")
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
                    }
                }
            }
        }
        .padding(DFSpace.l)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        .dfCard()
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
