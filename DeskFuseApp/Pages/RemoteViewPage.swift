import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

enum RemoteAppCategoryFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case running = "运行中"
    case productivity = "效率"
    case developer = "开发"
    case social = "社交"
    case creativity = "创意"
    case utilities = "工具"
    case other = "其他"

    var id: Self { self }

    static func category(for app: RemoteAppInfo) -> Self {
        let raw = app.category ?? ""
        if raw.contains("developer") { return .developer }
        if ["business", "productivity", "finance"].contains(where: raw.contains) { return .productivity }
        if raw.contains("utilities") { return .utilities }
        if raw.contains("social") { return .social }
        if ["graphics", "design", "photography", "video"].contains(where: raw.contains) { return .creativity }
        return .other
    }
}

/// 融合后的「远程控制」主页面：顶部切换目标电脑，上方呈现该电脑的屏幕预览与远程桌面操作，
/// 下方直接列出同一电脑运行中及已安装的远程应用。
struct RemoteViewPage: View {
    @ObservedObject var model: DevicesModel
    @Binding var selection: String
    let openDevices: () -> Void
    @StateObject private var observer = RemoteSessionsObserver()
    @AppStorage("deskfuse.remote.peerOrder") private var peerOrderRaw = ""
    @State private var draggingPeer: String?
    @ObservedObject private var windows = RemoteWindowManager.shared
    @Environment(\.colorScheme) private var scheme

    private var syncKey: [ObjectIdentifier] {
        model.sessions.map(ObjectIdentifier.init)
            + model.sessions.compactMap(\.remoteComputer).map(ObjectIdentifier.init)
    }

    private var peers: [TrustedPeer] {
        ManualOrder.apply(model.peers, saved: peerOrderRaw.split(separator: ",").map(String.init)) { $0.deviceID.fingerprint }
    }

    private var selectedPeer: TrustedPeer? {
        peers.first { $0.deviceID.fingerprint == selection } ?? peers.first
    }

    private var selectedSession: DevicesPeerSession? {
        selectedPeer.flatMap { model.session(for: $0) }
    }

    private var selectedRemoteLink: RemoteComputerSession? {
        guard let session = selectedSession, session.mainActive else { return nil }
        return session.remoteComputer
    }

    private var sharingLinks: [RemoteComputerSession] {
        model.peers.compactMap { peer in
            guard let session = model.session(for: peer),
                  session.mainActive,
                  let remote = session.remoteComputer,
                  remote.sharing || remote.sharingPaused else {
                return nil
            }
            return remote
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s + 2) {
            if model.peers.isEmpty {
                DFEmptyState(
                    icon: .monitor,
                    title: "先配对另一台电脑",
                    message: "连接后，选择对方的屏幕或应用，在本机打开远程窗口。",
                    actionTitle: "前往设备页配对",
                    action: openDevices
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                peerToolbar

                let sharing = sharingLinks
                if !sharing.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: DFSpace.m) {
                            ForEach(sharing, id: \.peerID) { link in
                                RemoteHostSharingControls(link: link)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let remote = selectedRemoteLink {
                    RemotePeerWorkspaceView(link: remote)
                        .id(ObjectIdentifier(remote))
                } else if let session = selectedSession, let port = session.windowsRdpPort {
                    WindowsRDPView(session: session, port: port).id(selection)
                } else if let peer = selectedPeer {
                    RemotePeerUnavailableView(
                        peer: peer,
                        session: selectedSession,
                        openDevices: openDevices
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, DFMetrics.pageInset)
        .padding(.top, DFSpace.xs)
        .padding(.bottom, DFMetrics.pageInset)
        .onAppear {
            observer.sync(sessions: model.sessions)
            ensureValidSelection()
        }
        .onChange(of: syncKey) { _, _ in
            observer.sync(sessions: model.sessions)
            ensureValidSelection()
        }
        .task(id: model.peers.map { $0.deviceID.fingerprint }) {
            ensureValidSelection()
        }
    }

    private var peerToolbar: some View {
        HStack(spacing: DFSpace.s + 2) {
            DFScrollableGlassCapsuleTrack(padding: 3, luminous: true, alignment: .leading, activeScrollTarget: selection) {
                HStack(spacing: 2) {
                    ForEach(peers, id: \.deviceID.fingerprint) { peer in
                        peerTabButton(peer)
                            .id(peer.deviceID.fingerprint)
                            .onDrag {
                                draggingPeer = peer.deviceID.fingerprint
                                return NSItemProvider(object: peer.deviceID.fingerprint as NSString)
                            }
                            .onDrop(of: [.text], delegate: PeerTabDropDelegate(
                                target: peer.deviceID.fingerprint,
                                dragging: $draggingPeer,
                                reorder: movePeer
                            ))
                    }
                }
            }

            if let link = selectedRemoteLink {
                let busy = link.loadingDisplays || link.loadingApplications
                Button {
                    link.refreshDisplays()
                    link.refreshApplications()
                } label: {
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        DFIcon(.refreshCw, size: 13.5)
                    }
                }
                .buttonStyle(.dfGlassIcon(size: 30))
                .background(DFPalette.glassStageTrackFill(scheme), in: Circle())
                .overlay {
                    Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
                .disabled(busy)
                .accessibilityLabel("刷新屏幕与应用")
            }
        }
        .frame(height: 34)
    }

    private func peerTabButton(_ peer: TrustedPeer) -> some View {
        let isSelected = selectedPeer?.deviceID == peer.deviceID
        let session = model.session(for: peer)
        let online = session?.mainActive == true
        let reconnecting = session?.reconnecting == true
        let openCount = openWindowCount(for: peer.deviceID)
        let dotColor: Color = online
            ? DFPalette.success
            : (reconnecting ? DFPalette.warning : DFPalette.tertiaryText(scheme))

        return Button {
            withMotion(DFMotion.snappy) {
                selection = peer.deviceID.fingerprint
            }
        } label: {
            HStack(spacing: DFSpace.xs + 2) {
                DeviceProductIconView(displayName: peer.name, size: 16)
                Circle()
                    .fill(dotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(peer.name)
                    .font(isSelected ? DFType.detail.weight(.semibold) : DFType.detail.weight(.medium))
                    .foregroundStyle(isSelected ? Color.primary : DFPalette.secondaryText(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180)
                if !online {
                    Text(reconnecting ? "重连中" : "离线")
                        .font(DFType.tiny)
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                } else if model.peers.count == 1, let rtt = session?.controlRoundTripMilliseconds {
                    Text(rtt == 0 ? "<1 ms" : "\(rtt) ms")
                        .font(DFType.tiny)
                        .monospacedDigit()
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                }
                if openCount > 0 {
                    DFGlassMicroBadge("\(openCount)", tint: DFPalette.systemAccent)
                }
            }
            .padding(.horizontal, DFSpace.s + 3)
            .frame(height: 28)
            .background {
                if isSelected {
                    Capsule()
                        .fill(DFPalette.glassActivePill(scheme))
                        .overlay {
                            Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3, y: 1)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func movePeer(_ moving: String, to target: String) {
        let keys = peers.map(\.deviceID.fingerprint)
        let next = ManualOrder.move(moving, to: target, in: keys)
        guard next != keys else { return }
        withMotion(DFMotion.snappy) { peerOrderRaw = next.joined(separator: ",") }
    }

    private func openWindowCount(for peerID: DeviceID) -> Int {
        let desktops = windows.openDesktopDisplaysByPeer[peerID]?.count ?? 0
        let virtual = windows.hasVirtualDesktopOpen(for: peerID) ? 1 : 0
        let apps = windows.openAppKeysByPeer[peerID]?.count ?? 0
        return desktops + virtual + apps
    }

    private func ensureValidSelection() {
        if model.peers.contains(where: { $0.deviceID.fingerprint == selection }) {
            return
        }
        if let online = model.peers.first(where: { model.session(for: $0)?.mainActive == true }) {
            selection = online.deviceID.fingerprint
        } else if let first = peers.first {
            selection = first.deviceID.fingerprint
        }
    }
}

/// 拖拽经过其他电脑标签时即时换位，松手即结束；顺序已在换位时写入。
private struct PeerTabDropDelegate: DropDelegate {
    let target: String
    @Binding var dragging: String?
    let reorder: (String, String) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        reorder(dragging, target)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

/// Bridges nested `DevicesPeerSession` & `RemoteComputerSession` objectWillChange signals
/// into a single flat observer so peer online state and remote catalogs stay in sync.
@MainActor
private final class RemoteSessionsObserver: ObservableObject {
    private var cancellables: [AnyCancellable] = []
    private var observedIDs: [ObjectIdentifier] = []

    func sync(sessions: [DevicesPeerSession]) {
        let remotes = sessions.compactMap(\.remoteComputer)
        let ids = sessions.map(ObjectIdentifier.init) + remotes.map(ObjectIdentifier.init)
        guard ids != observedIDs else { return }
        observedIDs = ids
        cancellables.removeAll()

        for peerSession in sessions {
            peerSession.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
        for remote in remotes {
            remote.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }
}

private struct RemotePeerUnavailableView: View {
    let peer: TrustedPeer
    let session: DevicesPeerSession?
    let openDevices: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let unsupported = session?.mainActive == true && session?.remoteComputer == nil
        let reconnecting = !unsupported && session?.reconnecting == true

        DFGlassCanvasWell {
            VStack(spacing: DFSpace.m) {
                DeviceProductIconView(displayName: peer.name, size: 68)
                VStack(spacing: DFSpace.xs) {
                    Text(unsupported ? "对方尚不支持新版远程控制" : reconnecting ? "正在重新连接「\(peer.name)」" : "「\(peer.name)」当前未连接")
                        .font(DFType.title)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.center)
                    Text(
                        unsupported
                            ? "请在两台设备上升级到同一版本的 DeskFuse 并重新连接。"
                            : "连接这台电脑后，可在这里预览远程桌面，也可以单独打开支持的应用窗口。"
                    )
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
                }
                HStack(spacing: DFSpace.s) {
                    if reconnecting {
                        ProgressView().controlSize(.small)
                        Button("打开设备页", action: openDevices)
                            .buttonStyle(.dfGlassSecondary)
                    } else if !unsupported, let session, session.canReconnect {
                        Button("重新连接") {
                            Task { await session.reconnect() }
                        }
                        .buttonStyle(.df(.primary))
                        Button("打开设备页", action: openDevices)
                            .buttonStyle(.dfGlassSecondary)
                    } else {
                        Button("打开设备页", action: openDevices)
                            .buttonStyle(.df(.primary))
                    }
                }
            }
            .padding(DFSpace.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WindowsRDPView: View {
    @ObservedObject var session: DevicesPeerSession
    let port: UInt16
    @State private var notice: String?

    var body: some View {
        ContentUnavailableView {
            Label("Windows 远程桌面", systemImage: "desktopcomputer")
        } description: {
            Text(notice ?? (port == 0 ? "请在 Windows 设置 → 系统 → 远程桌面中启用远程桌面，然后重新连接 DeskFuse。Windows 家庭版不支持作为 RDP 主机。" : "使用 Mac 上的 RDP 客户端登录这台电脑。连接后，Windows 本机屏幕可能会锁定。"))
        } actions: {
            if port != 0 {
                Button("打开远程桌面") { Task { await openDesktop() } }.buttonStyle(.df(.primary))
            }
        }
    }

    private func openDesktop() async {
        guard let host = DevicesPeerSession.extractIPv4Host(from: session.activeRemoteEndpoint), !host.hasPrefix("127.") else {
            notice = "未找到可直连的 Windows 地址，请通过局域网重新连接这台设备。"; return
        }
        let workspace = NSWorkspace.shared
        let client = workspace.urlForApplication(withBundleIdentifier: "com.microsoft.rdc.macos")
            ?? URL(string: "rdp://").flatMap { workspace.urlForApplication(toOpen: $0) }
        guard let client else {
            notice = "请在 Mac 安装 Windows App 或其他支持 RDP 的客户端，再点一次打开。"; return
        }
        do {
            let directory = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("DeskFuse/RDP", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("\(host)-\(port).rdp")
            let settings = "full address:s:\(host):\(port)\r\nprompt for credentials:i:1\r\nauthentication level:i:2\r\n"
            try settings.write(to: file, atomically: true, encoding: .utf16)
            _ = try await workspace.open([file], withApplicationAt: client, configuration: NSWorkspace.OpenConfiguration())
            notice = nil
            DFLog.info("rdp", "已将远程桌面交给本机 RDP 客户端")
        } catch {
            notice = "无法打开远程桌面，请检查本机缓存目录和 RDP 客户端后重试。"
            DFLog.warning("rdp", "打开 RDP 连接文件失败")
        }
    }
}

// MARK: - 单台远程电脑融合工作台：上方远程桌面，下方远程应用

private struct RemotePeerWorkspaceView: View {
    @ObservedObject var link: RemoteComputerSession
    @ObservedObject private var windows = RemoteWindowManager.shared
    @State private var selectedDisplayID: String?
    @State private var query = ""
    @State private var category: RemoteAppCategoryFilter = .all

    private var displayEntries: [RemoteDisplayStageEntry] {
        let groupID = link.peerID.fingerprint
        if !link.displays.isEmpty {
            return link.displays.map { display in
                RemoteDisplayStageEntry(
                    id: "display:\(groupID):\(display.displayID)",
                    groupID: groupID,
                    peerName: link.peerName,
                    kind: .display(display, isOpen: windows.isDesktopOpen(displayID: display.displayID, peerID: link.peerID))
                )
            }
        }
        if link.loadingDisplays {
            return [RemoteDisplayStageEntry(id: "loading:\(groupID)", groupID: groupID, peerName: link.peerName, kind: .loading)]
        }
        if let notice = link.displaysNotice {
            return [RemoteDisplayStageEntry(
                id: "error:\(groupID)",
                groupID: groupID,
                peerName: link.peerName,
                kind: .error(notice, supportsVirtualDisplay: link.supportsVirtualDisplay)
            )]
        }
        return [
            RemoteDisplayStageEntry(
                id: "headless:\(groupID)",
                groupID: groupID,
                peerName: link.peerName,
                kind: .headless(
                    virtualDesktopOpen: windows.hasVirtualDesktopOpen(for: link.peerID),
                    supportsVirtualDisplay: link.supportsVirtualDisplay
                )
            ),
        ]
    }

    private var filteredApps: [RemoteAppInfo] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return link.applications.filter { app in
            if category == .running, !app.isRunning { return false }
            if category != .all && category != .running && RemoteAppCategoryFilter.category(for: app) != category {
                return false
            }
            if trimmed.isEmpty { return true }
            return app.name.localizedCaseInsensitiveContains(trimmed)
                || (app.bundleIdentifier?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    private var categoryCounts: [RemoteAppCategoryFilter: Int] {
        var counts: [RemoteAppCategoryFilter: Int] = [.all: link.applications.count]
        for app in link.applications {
            if app.isRunning {
                counts[.running, default: 0] += 1
            }
            counts[RemoteAppCategoryFilter.category(for: app), default: 0] += 1
        }
        return counts
    }

    var body: some View {
        RemoteUnifiedWorkspace(
            peerName: link.peerName,
            supportsVirtualDisplay: link.supportsVirtualDisplay,
            supportsApplications: !link.isWindowsHost || !link.applications.isEmpty || link.loadingApplications || link.applicationsNotice != nil,
            displayEntries: displayEntries,
            selectedDisplayID: $selectedDisplayID,
            virtualDesktopOpen: windows.hasVirtualDesktopOpen(for: link.peerID),
            openDisplayWindow: { openDisplay(id: $0, fullScreen: false) },
            openDisplayFullScreen: { openDisplay(id: $0, fullScreen: true) },
            openVirtualDesktop: { windows.openVirtualDesktop(session: link, startInFullScreen: false) },
            refreshDisplays: { link.refreshDisplays() },
            runningApps: filteredApps.filter(\.isRunning),
            installedApps: filteredApps.filter { !$0.isRunning },
            totalAppCount: link.applications.count,
            runningAppCount: categoryCounts[.running] ?? 0,
            loadingApps: link.loadingApplications,
            appsNotice: link.applicationsNotice,
            query: $query,
            category: $category,
            categoryCounts: categoryCounts,
            refreshApps: { link.refreshApplications() },
            isAppOpen: { windows.isApplicationOpen($0, peerID: link.peerID) },
            openApp: { windows.openApplication($0, session: link) }
        )
        .onAppear { keepDisplaySelectionValid() }
        .onChange(of: displayEntries.map(\.id)) { _, _ in keepDisplaySelectionValid() }
        .task(id: ObjectIdentifier(link)) {
            requestInitialCatalogIfNeeded()
        }
    }

    private func keepDisplaySelectionValid() {
        let ids = displayEntries.map(\.id)
        if let selectedDisplayID, ids.contains(selectedDisplayID) { return }
        selectedDisplayID = displayEntries.first(where: { $0.display != nil })?.id ?? ids.first
    }

    private func openDisplay(id: String, fullScreen: Bool) {
        guard let entry = displayEntries.first(where: { $0.id == id }),
              let display = entry.display else {
            return
        }
        windows.openDesktop(
            display: display,
            allDisplays: link.displays,
            session: link,
            startInFullScreen: fullScreen
        )
    }

    private func requestInitialCatalogIfNeeded() {
        if link.displays.isEmpty {
            if !link.loadingDisplays && link.displaysNotice == nil {
                link.refreshDisplays()
            }
        } else if !link.loadingDisplays {
            let stale = link.lastDisplaysUpdatedAt.map { Date().timeIntervalSince($0) > 20 } ?? true
            if stale {
                link.refreshDisplays()
            }
        }
        if link.applications.isEmpty && !link.loadingApplications && link.applicationsNotice == nil {
            link.refreshApplications()
        }
    }
}

/// 纯视图容器（方便单测和视觉快照直接渲染完整融合工作台）。
struct RemoteUnifiedWorkspace: View {
    let peerName: String
    var supportsVirtualDisplay: Bool = true
    var supportsApplications: Bool = true
    let displayEntries: [RemoteDisplayStageEntry]
    @Binding var selectedDisplayID: String?
    let virtualDesktopOpen: Bool
    let openDisplayWindow: (String) -> Void
    let openDisplayFullScreen: (String) -> Void
    let openVirtualDesktop: () -> Void
    let refreshDisplays: () -> Void

    let runningApps: [RemoteAppInfo]
    let installedApps: [RemoteAppInfo]
    let totalAppCount: Int
    let runningAppCount: Int
    let loadingApps: Bool
    let appsNotice: String?
    @Binding var query: String
    @Binding var category: RemoteAppCategoryFilter
    let categoryCounts: [RemoteAppCategoryFilter: Int]
    let refreshApps: () -> Void
    let isAppOpen: (RemoteAppInfo) -> Bool
    let openApp: (RemoteAppInfo) -> Void
    @Environment(\.colorScheme) private var scheme

    private static let desktopWellHeight: CGFloat = 286

    private var displayCount: Int {
        displayEntries.reduce(0) { count, entry in
            entry.display != nil ? count + 1 : count
        }
    }

    var body: some View {
        if supportsApplications {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    DFGlassCanvasWell {
                        RemoteDisplaysStage(
                            entries: displayEntries,
                            selection: $selectedDisplayID,
                            compact: true,
                            openWindow: openDisplayWindow,
                            openFullScreen: openDisplayFullScreen,
                            statusPrimary: { runDisplayStatusAction(id: $0, primary: true) },
                            statusSecondary: { runDisplayStatusAction(id: $0, primary: false) },
                            controls: { desktopStageControls }
                        )
                    }
                    .frame(height: Self.desktopWellHeight)

                    DFGlassCanvasWell {
                        RemoteApplicationsCatalog(
                            peerName: peerName,
                            running: runningApps,
                            installed: installedApps,
                            totalCount: totalAppCount,
                            runningCount: runningAppCount,
                            isLoading: loadingApps,
                            notice: appsNotice,
                            embedded: true,
                            query: $query,
                            category: $category,
                            counts: categoryCounts,
                            refresh: refreshApps,
                            isOpen: isAppOpen,
                            open: openApp
                        )
                    }
                    .frame(minHeight: 320, alignment: .topLeading)
                }
                .padding(.bottom, DFSpace.xs)
            }
            .scrollIndicators(.never)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            DFGlassCanvasWell {
                RemoteDisplaysStage(
                    entries: displayEntries,
                    selection: $selectedDisplayID,
                    compact: false,
                    openWindow: openDisplayWindow,
                    openFullScreen: openDisplayFullScreen,
                    statusPrimary: { runDisplayStatusAction(id: $0, primary: true) },
                    statusSecondary: { runDisplayStatusAction(id: $0, primary: false) },
                    controls: { desktopStageControls }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var desktopStageControls: some View {
        HStack(spacing: DFSpace.s) {
            HStack(spacing: 5) {
                Circle()
                    .fill(displayCount > 0 ? DFPalette.success : DFPalette.warning)
                    .frame(width: 7, height: 7)
                Text("远程桌面")
                    .font(DFType.caption.weight(.semibold))
                Text("·")
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                if displayCount > 0 {
                    Text("\(displayCount)")
                        .font(DFType.caption.weight(.semibold))
                        .monospacedDigit()
                    Text("台显示器")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                } else {
                    Text(displayEntries.first?.statusShort ?? "等待画面")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(DFPalette.glassStageTrackFill(scheme), in: Capsule())
            .overlay {
                Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
            }

            if supportsVirtualDisplay {
                Button(action: openVirtualDesktop) {
                    HStack(spacing: 4) {
                        DFIcon(.plus, size: 11.5, lineWidth: 2.1)
                        Text(virtualDesktopOpen ? "切到虚拟显示器" : "新建虚拟显示器")
                    }
                }
                .buttonStyle(.dfGlassSecondary(compact: true))
            }

            Spacer(minLength: DFSpace.s)

            if supportsApplications, displayCount > 0 {
                Text("点选查看，再点打开")
                    .font(DFType.tiny)
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                    .lineLimit(1)
            }
        }
    }

    private func runDisplayStatusAction(id: String, primary: Bool) {
        guard let entry = displayEntries.first(where: { $0.id == id }) else { return }
        switch entry.kind {
        case .display, .loading:
            return
        case .headless:
            if supportsVirtualDisplay {
                if primary { openVirtualDesktop() } else { refreshDisplays() }
            } else {
                refreshDisplays()
            }
        case .error:
            if primary { refreshDisplays() } else if supportsVirtualDisplay { openVirtualDesktop() }
        }
    }
}

// MARK: - 远程桌面舞台：精准屏幕排布 + 右侧检查器

/// 画布上的一台屏幕，或对端暂时没有屏幕时的状态占位。
struct RemoteDisplayStageEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case display(RemoteDisplayInfo, isOpen: Bool)
        case loading
        case headless(virtualDesktopOpen: Bool, supportsVirtualDisplay: Bool = true)
        case error(String, supportsVirtualDisplay: Bool = true)
    }

    let id: String
    let groupID: String
    let peerName: String
    let kind: Kind

    init(id: String, groupID: String = "", peerName: String, kind: Kind) {
        self.id = id
        self.groupID = groupID.isEmpty ? peerName : groupID
        self.peerName = peerName
        self.kind = kind
    }

    var display: RemoteDisplayInfo? {
        if case let .display(info, _) = kind { return info }
        return nil
    }

    var isOpen: Bool {
        if case let .display(_, open) = kind { return open }
        return false
    }

    var statusShort: String {
        switch kind {
        case .display: "在线"
        case .loading: "获取中…"
        case .headless: "无物理显示器"
        case .error: "读取失败"
        }
    }

    var statusTitle: String? {
        switch kind {
        case .display: nil
        case .loading: "正在获取屏幕预览…"
        case .headless: "未检测到物理显示器"
        case .error: "暂时无法获取屏幕"
        }
    }

    var statusDetail: String? {
        switch kind {
        case .display: nil
        case .loading: "正在读取「\(peerName)」的在线显示器画面"
        case let .headless(_, supportsVirtualDisplay):
            supportsVirtualDisplay
                ? "对方可能处于无显示器或合盖状态，可直接新建虚拟显示器。"
                : "未检测到活跃的物理显示器，请确认对端已解锁桌面后刷新。"
        case let .error(message, _): message
        }
    }

    var primaryLabel: String? {
        switch kind {
        case .display, .loading: nil
        case let .headless(virtualDesktopOpen, supportsVirtualDisplay):
            supportsVirtualDisplay ? (virtualDesktopOpen ? "切到虚拟显示器" : "新建虚拟显示器") : "刷新"
        case .error: "重试"
        }
    }

    var secondaryLabel: String? {
        switch kind {
        case .display, .loading: nil
        case let .headless(_, supportsVirtualDisplay): supportsVirtualDisplay ? "刷新" : nil
        case let .error(_, supportsVirtualDisplay): supportsVirtualDisplay ? "新建虚拟显示器" : nil
        }
    }
}

/// 屏幕按对方桌面上的真实排布等比摆在画布上；右侧检查器显示选中屏幕的参数与操作。
struct RemoteDisplaysStage<Controls: View>: View {
    let entries: [RemoteDisplayStageEntry]
    @Binding var selection: String?
    var compact: Bool = false
    let openWindow: (String) -> Void
    let openFullScreen: (String) -> Void
    let statusPrimary: (String) -> Void
    let statusSecondary: (String) -> Void
    @ViewBuilder let controls: () -> Controls
    @Environment(\.colorScheme) private var scheme

    private var topInset: CGFloat { compact ? 46 : 52 }
    private var bottomInset: CGFloat { compact ? 8 : 40 }

    private var screens: [(entry: RemoteDisplayStageEntry, display: RemoteDisplayInfo)] {
        entries.compactMap { entry in entry.display.map { (entry, $0) } }
    }

    private var selectedScreen: (entry: RemoteDisplayStageEntry, display: RemoteDisplayInfo)? {
        screens.first { $0.entry.id == selection }
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                ZStack(alignment: .topLeading) {
                    canvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    controls()
                        .padding(.top, DFSpace.m)
                        .padding(.horizontal, DFSpace.l)
                }
                if !compact, !screens.isEmpty {
                    Text("点选屏幕查看参数，再点一次直接打开远程桌面")
                        .font(DFType.tiny)
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                        .padding(.leading, DFSpace.l + 2)
                        .padding(.bottom, DFSpace.m + 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let selectedScreen {
                RemoteDisplayInspector(
                    peerName: selectedScreen.entry.peerName,
                    display: selectedScreen.display,
                    isOpen: selectedScreen.entry.isOpen,
                    compact: compact,
                    openWindow: { openWindow(selectedScreen.entry.id) },
                    openFullScreen: { openFullScreen(selectedScreen.entry.id) }
                )
                .frame(width: 248)
                .padding(DFSpace.m)
            }
        }
    }

    @ViewBuilder
    private var canvas: some View {
        if screens.isEmpty {
            VStack(spacing: DFSpace.l) {
                ForEach(entries) { entry in
                    RemoteDesktopStatusTile(
                        entry: entry,
                        compact: compact,
                        primary: { statusPrimary(entry.id) },
                        secondary: { statusSecondary(entry.id) }
                    )
                }
            }
            .padding(.top, topInset)
            .padding(.bottom, DFSpace.m)
            .padding(.horizontal, DFSpace.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geometry in
                let stageSize = CGSize(
                    width: max(120, geometry.size.width),
                    height: max(110, geometry.size.height - topInset - bottomInset)
                )
                let items = screens.map { screen in
                    RemoteDisplayStageItem(
                        id: screen.entry.id,
                        groupID: screen.entry.groupID,
                        width: Double(screen.display.width),
                        height: Double(screen.display.height),
                        originX: screen.display.originX,
                        originY: screen.display.originY
                    )
                }
                let frames = RemoteDisplayStagePlanner.frames(for: items, in: stageSize)
                let boxWidth = frames.map(\.maxX).max() ?? 0
                let boxHeight = (frames.map(\.maxY).max() ?? 0) + RemoteDisplayStagePlanner.captionHeight
                let singleScreen = screens.count == 1

                ZStack(alignment: .topLeading) {
                    ForEach(Array(zip(screens, frames)), id: \.0.entry.id) { screen, frame in
                        RemoteDisplayScreen(
                            peerName: screen.entry.peerName,
                            display: screen.display,
                            isOpen: screen.entry.isOpen,
                            isSelected: selection == screen.entry.id,
                            size: CGSize(width: frame.width, height: frame.height),
                            captionWidth: singleScreen ? max(frame.width, 240) : frame.width,
                            select: { selection = screen.entry.id },
                            open: { openWindow(screen.entry.id) },
                            openFullScreen: { openFullScreen(screen.entry.id) }
                        )
                        .frame(width: frame.width, alignment: .top)
                        .offset(x: frame.x, y: frame.y)
                        .zIndex(selection == screen.entry.id ? 2 : 1)
                    }
                }
                .frame(width: boxWidth, height: boxHeight, alignment: .topLeading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
            }
        }
    }
}

struct RemoteDisplayScreen: View {
    let peerName: String
    let display: RemoteDisplayInfo
    let isOpen: Bool
    let isSelected: Bool
    let size: CGSize
    let captionWidth: CGFloat
    let select: () -> Void
    let open: () -> Void
    let openFullScreen: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previewImage: NSImage?
    @State private var hovering = false

    init(
        peerName: String,
        display: RemoteDisplayInfo,
        isOpen: Bool,
        isSelected: Bool,
        size: CGSize,
        captionWidth: CGFloat? = nil,
        select: @escaping () -> Void,
        open: @escaping () -> Void,
        openFullScreen: @escaping () -> Void = {}
    ) {
        self.peerName = peerName
        self.display = display
        self.isOpen = isOpen
        self.isSelected = isSelected
        self.size = size
        self.captionWidth = captionWidth ?? size.width
        self.select = select
        self.open = open
        self.openFullScreen = openFullScreen
        _previewImage = State(initialValue: RemotePreviewImageCache.shared.image(for: display.previewJPEG, key: "disp-\(display.displayID)"))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)

        Button {
            if isSelected {
                open()
            } else {
                withMotion(DFMotion.snappy) {
                    select()
                }
            }
        } label: {
            VStack(spacing: DFSpace.xs + 2) {
                ZStack {
                    shape.fill(DFPalette.remoteScreenPlaceholderTop(scheme))
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: size.width, height: size.height)
                            .clipped()
                    } else {
                        placeholder
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Color.white.opacity(scheme == .dark ? 0.14 : 0.22), lineWidth: DFMetrics.hairline)
                }
                .overlay {
                    shape.strokeBorder(
                        isSelected
                            ? DFPalette.glassSelectionBorder(scheme)
                            : (hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme)),
                        lineWidth: isSelected ? 2 : 0.75
                    )
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DFRadius.control + 6, style: .continuous)
                            .strokeBorder(DFPalette.glassSelectionWash(scheme), lineWidth: 6)
                            .padding(-6)
                    }
                }
                .shadow(
                    color: isSelected
                        ? DFPalette.glassSelectionShadow(scheme)
                        : Color.black.opacity(scheme == .dark ? 0.34 : 0.14),
                    radius: isSelected ? 12 : (hovering ? 12 : 9),
                    y: isSelected ? 5 : 4
                )

                VStack(spacing: 1) {
                    HStack(spacing: DFSpace.xs) {
                        Text(display.name)
                            .font(DFType.detail.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if display.isVirtual {
                            DFBadge(text: "虚拟屏", tone: .accent)
                                .fixedSize()
                        } else if display.isMain {
                            DFBadge(text: "主屏", tone: .accent)
                                .fixedSize()
                        }
                        if isOpen {
                            DFBadge(text: "已打开", tone: .success)
                                .fixedSize()
                        }
                    }
                    Text(subtitle)
                        .font(DFType.tiny)
                        .monospacedDigit()
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: captionWidth, alignment: .center)
            }
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .contextMenu {
            Button(isOpen ? "切到远程桌面窗口" : "打开远程桌面", action: open)
            Button("全屏打开", action: openFullScreen)
        }
        .accessibilityLabel("\(peerName) \(display.name)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onChange(of: display.previewJPEG) { _, newData in
            previewImage = RemotePreviewImageCache.shared.image(for: newData, key: "disp-\(display.displayID)")
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: DFPalette.remoteScreenPlaceholderTop(scheme), location: 0),
                    .init(color: DFPalette.remoteScreenPlaceholderMid(scheme), location: 0.55),
                    .init(color: DFPalette.remoteScreenPlaceholderBottom(scheme), location: 1),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            // 顶部极淡菜单栏轮廓，无实时截图时依然清晰传达“显示器桌面”视觉语境。
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(height: max(5, min(10, size.height * 0.06)))
                Spacer(minLength: 0)
            }
            VStack(spacing: DFSpace.xs + 2) {
                Image(systemName: "display")
                    .font(DFType.icon(size.height >= 120 ? .large : .medium, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.86))
                Text("\(display.pixelWidth.formatted()) × \(display.pixelHeight.formatted())")
                    .font(DFType.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
            }
            .padding(.horizontal, DFSpace.s)
        }
    }

    private var subtitle: String {
        let scaleText = Self.formatScaleFactor(display.scaleFactor)
        return "\(display.pixelWidth.formatted()) × \(display.pixelHeight.formatted()) · \(scaleText) · \(Int(display.refreshHz.rounded())) Hz"
    }

    private static func formatScaleFactor(_ scale: Double) -> String {
        guard scale > 1.05 else { return "1×" }
        let rounded = scale.rounded()
        if abs(scale - rounded) < 0.05 {
            return String(format: "%.0f×", rounded)
        }
        return "\(Int((scale * 100).rounded()))%"
    }
}

struct RemoteDisplayInspector: View {
    let peerName: String
    let display: RemoteDisplayInfo
    let isOpen: Bool
    var compact: Bool = false
    let openWindow: () -> Void
    let openFullScreen: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if compact {
                HStack(spacing: DFSpace.s + 2) {
                    ZStack {
                        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                            .fill(DFPalette.accentSoft)
                        Image(systemName: "display")
                            .font(DFType.icon(.medium, weight: .medium))
                            .foregroundStyle(DFPalette.accent)
                    }
                    .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(display.name)
                            .font(DFType.title)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(DFType.caption)
                            .foregroundStyle(DFPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .fill(DFPalette.accentSoft)
                    Image(systemName: "display")
                        .font(DFType.icon(.large, weight: .medium))
                        .foregroundStyle(DFPalette.accent)
                }
                .frame(width: 44, height: 44)

                Text(display.name)
                    .font(DFType.title)
                    .lineLimit(2)
                    .padding(.top, DFSpace.s + 2)
                Text(subtitle)
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .padding(.top, 2)
            }

            DFGlassDivider()
                .padding(.vertical, compact ? DFSpace.s + 2 : DFSpace.m)

            if compact {
                row("分辨率", "\(display.pixelWidth.formatted()) × \(display.pixelHeight.formatted()) px", height: 22)
                row("缩放 · 刷新", "\(scaleLabel) · \(Int(display.refreshHz.rounded())) Hz", height: 22)
                row("类型", display.isVirtual ? "虚拟显示器" : "物理显示器", height: 22)
            } else {
                row("分辨率", "\(display.pixelWidth.formatted()) × \(display.pixelHeight.formatted()) px", height: 26)
                row("缩放", scaleLabel, height: 26)
                row("刷新率", "\(Int(display.refreshHz.rounded())) Hz", height: 26)
                row("类型", display.isVirtual ? "虚拟显示器" : "物理显示器", height: 26)
            }

            Spacer(minLength: DFSpace.s)

            VStack(spacing: DFSpace.s + 2) {
                Button(action: openWindow) {
                    Text(isOpen ? "切到窗口" : "打开远程桌面")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.df(.primary))

                Button(action: openFullScreen) {
                    Text("全屏打开")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.dfGlassSecondary)
            }
        }
        .padding(compact ? DFSpace.m + 2 : DFSpace.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dfCard(radius: DFRadius.panel)
    }

    private var scaleLabel: String {
        let scale = display.scaleFactor
        guard scale > 1.05 else { return "1×" }
        let rounded = scale.rounded()
        if abs(scale - rounded) < 0.05 {
            return String(format: "%.0f×", rounded)
        }
        return "\(Int((scale * 100).rounded()))%"
    }

    private var subtitle: String {
        var parts = [peerName]
        if display.isVirtual {
            parts.append("虚拟屏")
        } else if display.isMain {
            parts.append("主屏")
        }
        if isOpen {
            parts.append("已打开")
        }
        return parts.joined(separator: " · ")
    }

    private func row(_ label: String, _ value: String, height: CGFloat) -> some View {
        HStack(spacing: DFSpace.s) {
            Text(label)
                .font(DFType.detail)
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Spacer(minLength: DFSpace.s)
            Text(value)
                .font(DFType.detail)
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(minHeight: height)
    }
}

struct RemoteDesktopStatusTile: View {
    let entry: RemoteDisplayStageEntry
    var compact: Bool = false
    let primary: () -> Void
    let secondary: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
        if compact {
            HStack(spacing: DFSpace.l) {
                ZStack {
                    shape.fill(DFPalette.glassStagePillFill(scheme))
                    shape.strokeBorder(DFPalette.glassBlockBorder(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    if case .loading = entry.kind {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "display")
                            .font(DFType.icon(.hero, weight: .medium))
                            .foregroundStyle(DFPalette.secondaryText(scheme))
                    }
                }
                .frame(width: 156, height: 96)

                VStack(alignment: .leading, spacing: DFSpace.xs + 2) {
                    Text(entry.statusTitle ?? "")
                        .font(DFType.title)
                    Text(entry.statusDetail ?? "")
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 380, alignment: .leading)

                    if entry.primaryLabel != nil || entry.secondaryLabel != nil {
                        HStack(spacing: DFSpace.s) {
                            if let label = entry.primaryLabel {
                                Button(label, action: primary)
                                    .buttonStyle(.df(.primary, compact: true))
                            }
                            if let label = entry.secondaryLabel {
                                Button(label, action: secondary)
                                    .buttonStyle(.dfGlassSecondary(compact: true))
                            }
                        }
                        .padding(.top, DFSpace.xs)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        } else {
            VStack(spacing: DFSpace.m) {
                ZStack {
                    shape.fill(DFPalette.glassStagePillFill(scheme))
                    shape.strokeBorder(DFPalette.glassBlockBorder(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    VStack(spacing: DFSpace.s) {
                        if case .loading = entry.kind {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "display")
                                .font(DFType.icon(.large, weight: .medium))
                                .foregroundStyle(DFPalette.secondaryText(scheme))
                        }
                        Text(entry.statusTitle ?? "")
                            .font(DFType.detail.weight(.medium))
                    }
                }
                .frame(width: 320, height: 180)

                VStack(spacing: 2) {
                    HStack(spacing: DFSpace.xs + 2) {
                        Circle()
                            .fill(DFPalette.success)
                            .frame(width: 7, height: 7)
                        Text(entry.peerName)
                            .font(DFType.bodyMedium)
                            .lineLimit(1)
                    }
                    Text(entry.statusDetail ?? "")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }

                if entry.primaryLabel != nil || entry.secondaryLabel != nil {
                    HStack(spacing: DFSpace.s) {
                        if let label = entry.primaryLabel {
                            Button(label, action: primary)
                                .buttonStyle(.df(.primary, compact: true))
                        }
                        if let label = entry.secondaryLabel {
                            Button(label, action: secondary)
                                .buttonStyle(.df(.secondary, compact: true))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 远程应用区：运行中窗口卡片 + 已安装应用图标网格

struct RemoteApplicationsCatalog: View {
    let peerName: String
    let running: [RemoteAppInfo]
    let installed: [RemoteAppInfo]
    /// 未筛选前的应用总数，用来区分「还没有应用」和「筛选后没有结果」。
    let totalCount: Int
    var runningCount: Int = 0
    let isLoading: Bool
    var notice: String? = nil
    /// 嵌入融合页外层 ScrollView 时关闭内层嵌套滚动，避免滚动冲突。
    var embedded: Bool = false
    @Binding var query: String
    @Binding var category: RemoteAppCategoryFilter
    let counts: [RemoteAppCategoryFilter: Int]
    let refresh: () -> Void
    let isOpen: (RemoteAppInfo) -> Bool
    let open: (RemoteAppInfo) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if totalCount > 0 { topBand }
            if let notice, totalCount > 0 {
                RemoteNoticeBannerView(text: notice, retry: refresh)
                    .padding(.horizontal, DFSpace.l)
                    .padding(.bottom, DFSpace.s)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var topBand: some View {
        let filtering = category != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matches = running.count + installed.count
        return VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.s) {
                if embedded {
                    DFIcon(.grid, size: 14)
                        .foregroundStyle(DFPalette.accent)
                    Text("远程应用")
                        .font(DFType.title)
                }
                Text(filtering ? "匹配 \(matches) / \(totalCount)" : "\(totalCount) 个应用 · \(runningCount) 个运行中")
                    .font(DFType.detail)
                    .monospacedDigit()
                    .dfSecondaryText()
                if filtering && matches > 0 {
                    Button("清除筛选", action: clearFilters)
                        .buttonStyle(.dfGlassSecondary(compact: true))
                }
                Spacer(minLength: DFSpace.s)
                DFGlassSearchField(placeholder: "搜索应用名称或标识符", text: $query, shortcut: nil, height: 30)
                    .frame(width: 216)
                if !embedded {
                    Button(action: refresh) {
                        if isLoading {
                            ProgressView().controlSize(.mini)
                        } else {
                            DFIcon(.refreshCw, size: 13.5)
                        }
                    }
                    .buttonStyle(.dfGlassIcon(size: 30))
                    .disabled(isLoading)
                    .accessibilityLabel("刷新应用")
                }
            }
            DFScrollableGlassCapsuleTrack(luminous: true, activeScrollTarget: category.id) {
                HStack(spacing: 2) {
                    ForEach(RemoteAppCategoryFilter.allCases) { item in
                        categoryChip(item, count: counts[item] ?? 0)
                            .id(item.id)
                    }
                }
            }
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.top, DFSpace.m + 2)
        .padding(.bottom, DFSpace.s)
    }

    private func clearFilters() {
        query = ""
        category = .all
    }

    private func categoryChip(_ item: RemoteAppCategoryFilter, count: Int) -> some View {
        let selected = category == item
        return Button {
            withMotion(DFMotion.snappy) {
                category = item
            }
        } label: {
            HStack(spacing: 4) {
                Text(item.rawValue)
                    .font(selected ? DFType.caption.weight(.semibold) : DFType.caption)
                Text("\(count)")
                    .font(DFType.tiny.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(selected ? DFPalette.accent : DFPalette.tertiaryText(scheme))
            }
            .foregroundStyle(selected ? Color.primary : DFPalette.secondaryText(scheme))
            .padding(.horizontal, DFSpace.s + 1)
            .frame(height: 24)
            .background {
                if selected {
                    Capsule()
                        .fill(DFPalette.glassActivePill(scheme))
                        .overlay {
                            Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && totalCount == 0 {
            VStack(spacing: DFSpace.s) {
                ProgressView()
                Text("正在读取「\(peerName)」的应用列表…")
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
            }
            .frame(maxWidth: .infinity, minHeight: embedded ? 220 : nil, maxHeight: embedded ? nil : .infinity)
        } else if totalCount == 0 {
            DFEmptyState(
                icon: .grid,
                title: notice == nil ? "暂无可打开的远程应用" : "暂时无法读取应用列表",
                message: notice ?? "在对方电脑上打开应用，再刷新列表。",
                actionTitle: "刷新应用",
                action: refresh
            )
        } else if running.isEmpty && installed.isEmpty {
            DFEmptyState(
                icon: .search,
                title: "没有匹配的应用",
                message: "试试其他名称或分类，或清除筛选查看全部应用。",
                actionTitle: "清除筛选",
                action: clearFilters
            )
        } else if embedded {
            appsGridBody
        } else {
            ScrollView {
                appsGridBody
            }
            .scrollIndicators(.never)
        }
    }

    private var appsGridBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !running.isEmpty {
                sectionLabel("正在运行", count: running.count)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 156, maximum: 250), spacing: DFSpace.m)],
                    spacing: DFSpace.m
                ) {
                    ForEach(running) { app in
                        RemoteRunningAppCard(app: app, isOpen: isOpen(app)) { open(app) }
                    }
                }
            }
            if !installed.isEmpty {
                sectionLabel("已安装应用", count: installed.count)
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 92, maximum: 122), spacing: DFSpace.xxs)],
                    spacing: DFSpace.xs
                ) {
                    ForEach(installed) { app in
                        RemoteAppTile(app: app, isOpen: isOpen(app)) { open(app) }
                    }
                }
            }
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.bottom, DFSpace.l)
    }

    private func sectionLabel(_ title: String, count: Int) -> some View {
        HStack(spacing: DFSpace.xs + 2) {
            Text(title)
                .font(DFType.section)
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Text("\(count)")
                .font(DFType.tiny.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(DFPalette.tertiaryText(scheme))
        }
        .frame(height: 24)
        .padding(.top, DFSpace.s)
        .padding(.bottom, DFSpace.s)
        .padding(.leading, 2)
    }
}

/// 运行中的应用：带标题栏的小窗口，已在本机打开的加选中光圈。
struct RemoteRunningAppCard: View {
    let app: RemoteAppInfo
    let isOpen: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var iconImage: NSImage?

    init(app: RemoteAppInfo, isOpen: Bool, action: @escaping () -> Void) {
        self.app = app
        self.isOpen = isOpen
        self.action = action
        _iconImage = State(initialValue: RemotePreviewImageCache.shared.image(for: app.iconPNG, key: "app-\(app.id.uuidString)"))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)

        Button(action: action) {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .fill(DFPalette.tertiaryText(scheme).opacity(0.38))
                            .frame(width: 7, height: 7)
                    }
                    Spacer(minLength: 0)
                    DFGlassMicroBadge(isOpen ? "已打开" : "运行中", tint: isOpen ? DFPalette.systemAccent : DFPalette.success)
                }
                .padding(.horizontal, DFSpace.s + 2)
                .frame(height: 24)
                .overlay(alignment: .bottom) {
                    DFGlassDivider()
                }

                VStack(spacing: 7) {
                    if let iconImage {
                        Image(nsImage: iconImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 50, height: 50)
                    } else {
                        Image(systemName: "app.fill")
                            .resizable()
                            .scaledToFit()
                            .foregroundStyle(DFPalette.secondaryText(scheme))
                            .padding(DFSpace.xs)
                            .frame(width: 50, height: 50)
                    }
                    Text(app.name)
                        .font(DFType.detail.weight(.semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 112)
            .background(shape.fill(DFPalette.glassStagePillFill(scheme)))
            .overlay {
                if isOpen {
                    RoundedRectangle(cornerRadius: DFRadius.card + 6, style: .continuous)
                        .strokeBorder(DFPalette.glassSelectionWash(scheme), lineWidth: 6)
                        .padding(-6)
                }
            }
            .overlay {
                shape.strokeBorder(
                    isOpen ? DFPalette.glassSelectionBorder(scheme) : DFPalette.glassBlockBorder(scheme),
                    lineWidth: isOpen ? 1.75 : 0.75
                )
            }
            .shadow(
                color: isOpen ? DFPalette.glassSelectionShadow(scheme) : DFPalette.glassAmbientShadow(scheme),
                radius: isOpen ? 10 : 5,
                y: isOpen ? 3 : 2
            )
            .contentShape(shape)
        }
        .buttonStyle(.dfPressScale)
        .focusEffectDisabled()
        .onChange(of: app.iconPNG) { _, newData in
            iconImage = RemotePreviewImageCache.shared.image(for: newData, key: "app-\(app.id.uuidString)")
        }
    }
}

struct RemoteAppTile: View {
    let app: RemoteAppInfo
    let isOpen: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var iconImage: NSImage?

    init(app: RemoteAppInfo, isOpen: Bool, action: @escaping () -> Void) {
        self.app = app
        self.isOpen = isOpen
        self.action = action
        _iconImage = State(initialValue: RemotePreviewImageCache.shared.image(for: app.iconPNG, key: "app-\(app.id.uuidString)"))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)

        Button(action: action) {
            VStack(spacing: 6) {
                if let iconImage {
                    Image(nsImage: iconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 46, height: 46)
                } else {
                    Image(systemName: "app.fill")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .padding(DFSpace.xs)
                        .frame(width: 46, height: 46)
                }
                Text(app.name)
                    .font(DFType.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, DFSpace.xs)
            .frame(maxWidth: .infinity)
            .frame(height: 78)
            .background(
                isOpen
                    ? DFPalette.glassSelectionWash(scheme)
                    : (hovering ? DFPalette.glassSidebarHover(scheme) : Color.clear),
                in: shape
            )
            .overlay {
                if isOpen {
                    shape.strokeBorder(DFPalette.glassSelectionBorder(scheme), lineWidth: 1.25)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.dfPressScale)
        .onHover { hovering = $0 }
        .onChange(of: app.iconPNG) { _, newData in
            iconImage = RemotePreviewImageCache.shared.image(for: newData, key: "app-\(app.id.uuidString)")
        }
    }
}

@MainActor
private final class RemotePreviewImageCache {
    static let shared = RemotePreviewImageCache()
    private let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 256
        store.totalCostLimit = 24 * 1024 * 1024
        return store
    }()

    func image(for data: Data?, key: String) -> NSImage? {
        guard let data, !data.isEmpty else { return nil }
        let sample = data.prefix(24).hashValue ^ data.suffix(24).hashValue
        let cacheKey = "\(key)-\(data.count)-\(sample)" as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit
        }
        guard let decoded = NSImage(data: data) else { return nil }
        cache.setObject(decoded, forKey: cacheKey, cost: data.count)
        return decoded
    }
}

// MARK: - Shared Host Sharing Controls & Notice Banner

private struct RemoteHostSharingControls: View {
    @ObservedObject var link: RemoteComputerSession

    var body: some View {
        HStack(spacing: DFSpace.s) {
            DFIcon(.monitor, size: 14)
                .foregroundStyle(link.sharingPaused ? DFPalette.warning : DFPalette.accent)
            Text(link.sharingPaused ? "已暂停共享给" : "本机正在共享给")
                .font(DFType.detail)
                .dfSecondaryText()
            Text(link.peerName)
                .font(DFType.bodyMedium)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180)
            if link.sharing {
                Button("停止共享（\(link.sharingCount)）") { link.stopSharing() }
                    .buttonStyle(.df(.destructive, compact: true))
                    .accessibilityLabel("停止向\(link.peerName)共享本机，共 \(link.sharingCount) 个会话")
            }
            if link.sharingPaused {
                Button("允许重新连接") { link.allowSharing() }
                    .buttonStyle(.dfGlassSecondary(compact: true))
                    .accessibilityLabel("允许\(link.peerName)重新连接本机")
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.xs)
        .dfGlassBlock(cornerRadius: DFRadius.card)
    }
}

private struct RemoteNoticeBannerView: View {
    let text: String
    let retry: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DFSpace.s) {
            Image(systemName: "info.circle")
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Text(text)
                .font(DFType.detail)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .textSelection(.enabled)
            Spacer(minLength: DFSpace.s)
            Button("重试", action: retry)
                .buttonStyle(.df(.secondary, compact: true))
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .dfControlSurface()
    }
}
