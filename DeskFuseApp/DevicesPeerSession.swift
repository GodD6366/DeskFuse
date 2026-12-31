import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network

@MainActor
final class DevicesPeerSession: ObservableObject, Identifiable {
    let id: DeviceID
    private(set) var peer: TrustedPeer
    private let identity: NativeIdentity
    private let directory: URL
    private weak var runtime: AppRuntime?
    weak var coordinator: DevicesModel?
    private var coordinatorObservation: AnyCancellable?

    @Published private(set) var mainSnapshot: MainConnectionSnapshot? {
        didSet { logMainTransition(from: oldValue, to: mainSnapshot) }
    }
    @Published private(set) var busy = false
    @Published private(set) var mainError: String? {
        didSet { DFLog.change("peer", "\(logTag) mainError", from: oldValue, to: mainError, level: .warning) }
    }
    @Published private(set) var recoveryMessage: String? {
        didSet { DFLog.change("peer", "\(logTag) recoveryMessage", from: oldValue, to: recoveryMessage, level: .info) }
    }
    @Published private(set) var restoreOnLaunch = true
    @Published private(set) var automaticReconnect: Bool
    @Published private(set) var reconnecting = false
    /// Kind of the interface the current attempt is bound to (雷电/有线/Wi-Fi), nil when the system picks.
    @Published private(set) var routeKind: String?
    /// Interface the current connection was bound to; nil when the system picked the route.
    @Published private(set) var routeInterface: String?
    /// Only the dialing side chooses the outgoing interface.
    var canSwitchRoute: Bool { mainActive && reconnectPlan?.accepting == false }
    var activeInterfaceNames: [String] {
        guard mainActive else { return [] }
        return routeInterface.map { [$0] } ?? main?.connectionRoute?.interfaceNames ?? []
    }
    var inputPeerLinkLocality: PeerLinkLocality {
        guard mainActive else { return .unknown }
        let cachedIPv4s = coordinator?.ipv4Interfaces ?? []
        let localIPv4s = cachedIPv4s.isEmpty
            ? NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: coordinator?.networkInterfaces ?? [])
            : cachedIPv4s
        return Self.resolveInputPeerLinkLocality(
            activeInterfaceNames: activeInterfaceNames,
            probedRoutes: probedRoutes,
            remoteEndpoint: main?.connectionRoute?.remoteEndpoint,
            hasConnectionRoute: main?.connectionRoute != nil,
            routeInterface: routeInterface,
            localIPv4Interfaces: localIPv4s
        )
    }
    nonisolated static func isPhysicalThunderboltBridge(_ name: String) -> Bool {
        guard name.hasPrefix("bridge"),
              let number = Int(name.dropFirst("bridge".count)) else { return false }
        return (0..<100).contains(number)
    }
    nonisolated static func extractIPv4Host(from raw: String?) -> String? {
        guard var candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty else { return nil }
        guard !NativeConnectionRoute.isIPv6Address(candidate) else { return nil }
        if let hash = candidate.lastIndex(of: "#") {
            candidate = String(candidate[..<hash])
        } else if let colon = candidate.lastIndex(of: ":") {
            candidate = String(candidate[..<colon])
        }
        if let scope = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<scope])
        }
        guard !candidate.isEmpty, LanDiscoveryNetworking.parseIPv4(candidate) != nil else { return nil }
        return candidate
    }
    nonisolated static func resolveInputPeerLinkLocality(
        activeInterfaceNames: [String],
        probedRoutes: [PeerRouteProbeResult],
        remoteEndpoint: String?,
        hasConnectionRoute: Bool,
        routeInterface: String?,
        localIPv4Interfaces: [NativeIPv4Interface]
    ) -> PeerLinkLocality {
        if activeInterfaceNames.contains(where: { isPhysicalThunderboltBridge($0) })
            || probedRoutes.contains(where: { $0.reachable && isPhysicalThunderboltBridge($0.interfaceName) }) {
            return .thunderboltDirect
        }
        guard hasConnectionRoute || routeInterface != nil else {
            return .unknown
        }
        let remoteHost = extractIPv4Host(from: remoteEndpoint)
        if let remoteHost, remoteHost.hasPrefix("127.") {
            return .sameLan
        }
        let physicalActiveNames = activeInterfaceNames.filter {
            !NativeNetworkInterfaces.isSystemVirtualInterface($0)
        }
        if !activeInterfaceNames.isEmpty && physicalActiveNames.isEmpty {
            return hasConnectionRoute ? .remoteTunnel : .unknown
        }
        if let remoteHost {
            let candidates: [NativeIPv4Interface] = physicalActiveNames.isEmpty
                ? localIPv4Interfaces
                : localIPv4Interfaces.filter { physicalActiveNames.contains($0.name) }
            let searchPool = candidates.isEmpty ? localIPv4Interfaces : candidates
            if searchPool.contains(where: {
                !NativeNetworkInterfaces.isSystemVirtualInterface($0.name)
                    && NativeNetworkInterfaces.ipv4SubnetMatches($0.address, netmask: $0.netmask, remoteHost)
            }) {
                return .sameLan
            }
            if hasConnectionRoute {
                return .remoteTunnel
            }
        }
        return .unknown
    }
    var activeRouteDisplayKind: String? {
        guard mainActive else { return nil }
        if let routeKind { return routeKind }
        if let name = activeInterfaceNames.first, let kind = coordinator?.interfaceKind(name) {
            return kind
        }
        if let type = main?.connectionRoute?.interfaceTypes.first {
            switch type {
            case "wired": return "有线"
            case "wifi": return "Wi-Fi"
            case "cellular": return "蜂窝网络"
            default: break
            }
        }
        return nil
    }
    var activeRemoteEndpoint: String? {
        guard mainActive else { return nil }
        if let raw = main?.connectionRoute?.remoteEndpoint, !raw.isEmpty,
           let formatted = Self.formatRouteEndpoint(raw) {
            return formatted
        }
        if let manual = manualAddress {
            return "\(manual.host):\(manual.port)"
        }
        return nil
    }
    var controlRoundTripMilliseconds: UInt64? {
        guard mainActive else { return nil }
        return main?.controlRoundTripMilliseconds
    }
    private static func formatRouteEndpoint(_ raw: String) -> String? {
        guard let split = raw.lastIndex(of: "#") else {
            return NativeConnectionRoute.isIPv6Address(raw) ? nil : raw
        }
        let host = String(raw[..<split])
        let port = String(raw[raw.index(after: split)...])
        guard !NativeConnectionRoute.isIPv6Address(host) else { return nil }
        return "\(host):\(port)"
    }
    @Published private(set) var port: UInt16?
    @Published private(set) var receiveClipboard = false
    @Published private(set) var transferItems: [IncomingTransfer] = []
    @Published private(set) var outgoingFiles: [TransferManifest] = []
    weak var trackedTransfers: AITransferStore?
    @Published private(set) var outgoingFileStatus: [UUID: OutgoingTransferState] = [:] {
        didSet { trackedTransfers?.observe(peer: id.fingerprint, previous: oldValue, current: outgoingFileStatus) }
    }
    @Published private(set) var receiveFiles = false
    @Published private(set) var transferBusy = false
    @Published private(set) var transferError: String? {
        didSet { DFLog.change("peer", "\(logTag) transferError", from: oldValue, to: transferError, level: .warning) }
    }
    @Published private(set) var transferStatus = ""
    @Published private(set) var clipboardItems: [IncomingClipboardItem] = []
    @Published private(set) var clipboardBusy = false
    @Published private(set) var automaticClipboardSync = false
    @Published private(set) var clipboardStatus = ""
    @Published private(set) var clipboardError: String? {
        didSet { DFLog.change("peer", "\(logTag) clipboardError", from: oldValue, to: clipboardError, level: .warning) }
    }
    @Published private(set) var workflowSyncStatus = ""
    @Published private(set) var remoteWorkflowSnapshot: NativeWorkflowRemoteConnection.Snapshot?
    @Published var remoteWorkflowRuleID = ""
    @Published private(set) var remoteWorkflowBusy = false
    @Published private(set) var remoteWorkflowStatus = ""
    @Published private(set) var audioSnapshot: NativeAudioConnectionSnapshot?
    @Published private(set) var audioError: String? {
        didSet { DFLog.change("peer", "\(logTag) audioError", from: oldValue, to: audioError, level: .warning) }
    }
    @Published private(set) var updatesAvailable = false
    @Published private(set) var peerRouteAdvertisement: PeerRouteAdvertisement?
    @Published private(set) var probedRoutes: [PeerRouteProbeResult] = []
    @Published private(set) var probingRoutes = false
    @Published private(set) var inputReceiving = false
    @Published private(set) var inputRemoteDisplays: [InputDisplayDescriptor] = []
    @Published private(set) var inputRemoteWallpapers: [String: NSImage] = [:]
    @Published private(set) var inputRemoteTopology: UInt64 = 0
    @Published private(set) var inputError: String? {
        didSet { DFLog.change("peer", "\(logTag) inputError", from: oldValue, to: inputError, level: .warning) }
    }
    @Published var inputRemoteDisplayID = "" { didSet { persistScreenLayout() } }
    @Published var remoteScreenSide = ScreenSide.right { didSet { persistScreenLayout() } }

    var mainActive: Bool { main?.isActive == true }
    var hasMainAttempt: Bool { main != nil && main?.isStopped == false }
    var canReconnect: Bool {
        coordinator?.connectionBlocksAreEmpty == true && reconnectPlan != nil && !hasMainAttempt && !busy && !reconnecting
    }
    var mainStatus: String {
        if reconnecting, !mainActive { return "正在恢复连接（第 \(reconnectAttempts) 次）…" }
        return switch mainSnapshot?.phase {
        case .prepared: "正在准备连接…"
        case .waiting: "等待这台设备连接"
        case .connecting: "正在连接…"
        case .checkingTrust: "正在验证双方会话…"
        case .active: "已连接 · \(mainSnapshot?.transport == .quic ? "QUIC" : "TCP")\(activeRouteDisplayKind.map { " · \($0)" } ?? "")"
        case .closed: "连接已断开"
        case nil: "尚未连接"
        }
    }
    var inputAvailable: Bool { mainActive && inputTarget != nil }
    var inputAppleFnAvailable: Bool { main?.inputAppleFnAvailable == true }
    var inputMacAuxAvailable: Bool { main?.inputMacAuxAvailable == true }
    var windowsRdpPort: UInt16? { main?.windowsRdpPort }
    var inputTrackpadAvailable: Bool { main?.inputTrackpadAvailable == true }
    var inputCanDeliverMouseIntent: Bool {
        mainActive && inputTarget != nil && inputSource?.canCapture == true
    }
    var clipboardAvailable: Bool {
        runtime?.preferences.isFeatureEnabled(.clipboard) == true && main?.clipboardAvailable == true && clipboard?.isStopped == false
    }
    var clipboardConcealedAvailable: Bool {
        clipboardAvailable && main?.clipboardConcealedAvailable == true
    }
    var clipboardSyncPaused: Bool { runtime?.preferences.isClipboardSyncPaused(for: id) == true }
    var clipboardDirection: ClipboardSyncDirection { runtime?.preferences.clipboardDirection(for: id) ?? .paused }
    var clipboardSyncActive: Bool { clipboardAvailable && !clipboardSyncPaused && automaticClipboardSync }
    private var clipboardSending: Bool { clipboardSyncActive && clipboardDirection.canSend }
    private var clipboardReceiving: Bool { clipboardSyncActive && clipboardDirection.canReceive && receiveClipboard }
    // A legacy automatic pause still permits a deliberate manual share. An explicit direction always applies.
    var canSendClipboard: Bool { clipboardAvailable && runtime?.preferences.clipboardDirections[id.fingerprint]?.canSend != false }
    private var clipboardFileSyncActive: Bool { clipboardSyncActive && main?.clipboardFilesAvailable == true && receiveFiles }
    private var canReceiveClipboardFiles: Bool { clipboardFileSyncActive && clipboardReceiving }
    var canShareClipboardFiles: Bool { clipboardFileSyncActive && clipboardSending && transfer?.peerAllowsClipboardFiles == true }
    var transferManifestChunkBytes: Int { transfer?.manifestChunkBytes ?? TransferManifest.chunkBytes }
    var canChangeClipboardSync: Bool { runtime?.preferencesLoaded == true && runtime?.preferences.isFeatureEnabled(.clipboard) == true }
    var clipboardSyncStatus: String {
        if clipboardSyncActive { return "同步中" }
        if canChangeClipboardSync, clipboardSyncPaused { return "已暂停" }
        return "不可用"
    }
    var sharedShelfAvailable: Bool { main?.sharedShelfAvailable == true && filesAvailable }
    private func shelfConnection() throws -> TransferConnection {
        guard sharedShelfAvailable, let transfer else { throw TransferError.closed }
        return transfer
    }
    func sendShelfParticipation(_ enabled: Bool) async throws { try await shelfConnection().sendShelfParticipation(enabled) }
    func showSharedShelf(anchor: ShelfAnchor? = nil) async throws { try await shelfConnection().showSharedShelf(anchor: anchor) }
    func hideSharedShelf() async throws { try await shelfConnection().hideSharedShelf() }
    func offerSharedShelf(itemID: UUID, url: URL) async throws { try await shelfConnection().offerSharedShelf(itemID: itemID, url: url) }
    func consumeSharedShelf(itemID: UUID) async throws { try await shelfConnection().consumeSharedShelf(itemID: itemID) }
    func withdrawSharedShelf(itemID: UUID) async throws { try await shelfConnection().withdrawSharedShelf(itemID: itemID) }
    var filesAvailable: Bool { main?.fileTransferAvailable == true && transfer?.isStopped == false }

    var fileSendUnavailableReason: String? {
        guard mainActive else { return reconnecting ? "正在重新连接" : "设备未连接" }
        if isLockScreenConnection {
            return coordinator?.connectionBlocksAreEmpty == true ? "请先将指针移回键鼠所在的电脑，重新连接后再发送" : "请先解锁设备"
        }
        if runtime?.transfers == nil { return "本机文件缓存不可用" }
        if transfer == nil { return "本机文件通道尚未就绪，请重新连接" }
        if main?.fileTransferAvailable != true { return "文件传输未协商成功，请检查对端并重连" }
        if transfer?.isStopped == true { return "文件通道已停止，请重新连接" }
        return transferBusy ? "正在传输，请稍后重试" : nil
    }

    // Hello capabilities are fixed for the lifetime of a connection. Only a
    // pre-rebuild session without a local transfer owner needs automatic renewal.
    var needsFileReconnect: Bool {
        mainActive && !isLockScreenConnection && runtime?.transfers != nil && !filesAvailable
    }

    func reconnectForFiles(automatic: Bool) async {
        guard !filesAvailable else { return }
        guard !stopping, !busy, !reconnecting, reconnectPlan != nil,
              coordinator?.connectionBlocksAreEmpty == true, runtime?.transfers != nil,
              !isLockScreenConnection, mainActive || (automatic && mainSnapshot?.phase == .waiting) else {
            if !automatic { transferError = "当前无法重连，请在设备页检查连接状态后重试。" }
            return
        }
        if automatic {
            guard automaticReconnect, reconnectArmed, clipboard != nil, transfer == nil else { return }
        }
        guard !inputLeaseActive, controlPhase == .idle || controlPhase == .closed,
              !updateActivityInProgress, !remoteWorkflowBusy, clipboardBulk?.isActive != true,
              remoteComputer?.hasActiveStreams != true, updateConnection?.isTransferring != true else {
            if !automatic { transferError = "设备正在使用中，请在当前操作结束后重新连接。" }
            return
        }
        transferError = nil
        let started = await restartMain(reason: "file-transfer-reconnect")
        if !started || !hasMainAttempt {
            transferError = mainError ?? "未能重新连接，请在设备页重试。"
        }
    }

    var audioAvailable: Bool { mainActive && main?.audioAvailable == true }
    var audioReady: Bool { audioAvailable && audio != nil }
    var remoteWorkflowAvailable: Bool { remoteWorkflows != nil && main?.workflowRemoteAvailable == true }
    var remoteWorkflowEnabled: Bool { remoteWorkflowSnapshot?.receivingEnabled == true }
    var remoteWorkflowRules: [WorkflowRemoteRuleDescriptor] { remoteWorkflowSnapshot?.remoteRules ?? [] }
    var remoteWorkflowLocalRules: [WorkflowRemoteRuleDescriptor] { remoteWorkflowSnapshot?.localGrantedRules ?? [] }
    var remoteWorkflowLocalResultFiles: [URL] { remoteWorkflowSnapshot?.localResultFiles ?? [] }
    var remoteWorkflowResult: WorkflowRemoteResult? { remoteWorkflowSnapshot?.lastResult }
    var controlPhase: InputControllerPhase { inputSource?.phase ?? .idle }

    private struct ReconnectPlan {
        let accepting: Bool
        let bindHost: NWEndpoint.Host?
        let endpoint: NWEndpoint?
        let mode: MainTransportMode
        var port: UInt16?
        let automaticAddress: Bool
    }
    private var reconnectPlan: ReconnectPlan?
    private var reconnectArmed = false
    private var reconnectAttempts = 0
    /// Start of the current run of failed automatic reconnects.
    private var reconnectFailingSince: UInt64?
    private var reconnectGeneration = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectCleanup: Task<Void, Never>?
    /// Automatic upgrade attempts keyed by `name:index` with the attempt time (ms).
    /// Entries expire after `MainRouteUpgradePolicy.attemptCooldownMilliseconds`, and a
    /// confirmed landing on the target removes the entry immediately.
    private var attemptedAutoUpgradeRoutes: [String: UInt64] = [:]
    private var pendingAutoUpgradeTarget: String?
    private var routeReevaluationTask: Task<Void, Never>?
    private var suppressedAutoUpgradeTokens: Set<String> {
        MainRouteUpgradePolicy.suppressedTokens(attemptedAutoUpgradeRoutes, now: NativePairingClock.milliseconds)
    }
    private var autoRouteUpgradeTask: Task<Void, Never>?
    private var routeProbeServer: NativeRouteProbeServer?
    private var routeProbeTask: Task<Void, Never>?
    private var preferredNextInterface: String?
    /// Probe-verified direct dial target for an explicit route switch: the peer address
    /// that answered the route probe on that interface plus the peer's main port. Dialing
    /// it with the interface binding avoids Bonjour re-resolution silently landing on the
    /// system default route (seen as "auto-upgrade to bridge0 landed on en0").
    private struct DirectRoute { let interfaceName: String; let host: String; let port: UInt16 }
    private var preferredDirectRoute: DirectRoute?
    private var mainReadyAt: UInt64?
    private var loggedMainActiveSince: UInt64?
    private var mainPreparing: Task<NativeMainNode, any Error>?
    let linkTrend = LinkTrend()
    var canShareRTT: Bool { main?.rttAvailable == true }
    let systemSound = PeerSystemSound()
    var soundAvailable: Bool { main?.soundAvailable == true }
    private var main: NativeMainNode?
    // Scoped to this paired peer for this app run. Forgetting it destroys the session.
    @Published var screenLinkEnabled = false {
        didSet {
            if !screenLinkEnabled {
                screenRequest = nil
                requestedUnlock = nil
                pendingUnlockReceipt = nil
                screenLinkStatus = ""
            }
        }
    }
    @Published private(set) var screenLinkStatus = ""
    private var screenRequest: PeerScreenAction?
    private var requestedUnlock: UUID?
    private var pendingUnlockReceipt: (id: UUID, deadline: UInt64)?
    private var lastReceiptAt: UInt64 = 0
    private var nextScreenActionAt: UInt64 = 0
    private var nextEntryWakeAt: UInt64 = 0
    var screenLinkAvailable: Bool { main?.screenActionsAvailable == true }
    @Published private(set) var remoteComputer: RemoteComputerSession?
    private var mainGeneration = 0
    private var stopping = false
    var deferredNetworkMembership: NetworkMembershipMessage?
    private var lastSentNetworkMembership: NetworkMembershipMessage?
    private var meshHintAddresses: [String] = []
    private var lastDialWakeAt: UInt64 = 0
    private var suppressCoordinatorNotification = false
    private func notifyCoordinator() {
        guard !suppressCoordinatorNotification else { return }
        coordinator?.objectWillChange.send()
    }

    private var transfer: TransferConnection?
    /// Target side of cross-screen file drags from this peer (created with the transfer connection).
    private var fileDragTarget: FileDragTargetCoordinator?
    /// Keep released batches alive on this connection while a new pointer drag starts.
    private var fileDragSources: [UUID: FileDragSourceCoordinator] = [:]
    private var transferCleanup: Task<Void, Never>?
    private var clipboard: ClipboardConnection?
    private var clipboardBulk: ClipboardBulkTransport?
    private var clipboardCollectionSync: ClipboardCollectionSyncConnection?
    private var clipboardCleanup: Task<Void, Never>?
    private var clipboardConfiguration = 0
    private var clipboardSyncBaseline: Int?
    private var syncEpoch: UInt64 = 0
    private struct AutomaticIncoming { let offer: UUID; let generation: Int; let epoch: UInt64 }
    private var automaticIncoming: AutomaticIncoming?
    private var pendingConcealedGenerations: [UUID: Int] = [:]
    private var concealedReceiverTask: Task<Void, Never>?
    private var clipboardFileReceiver: Task<Void, Never>?
    private var automaticReceiver: Task<Void, Never>?
    private(set) var mouseProfiles: MouseProfileConnection?
    private var mouseForeground: MouseForegroundObserver?
    private var workflowSync: WorkflowSyncConnection?
    private var remoteWorkflows: NativeWorkflowRemoteConnection?
    private var audio: NativeAudioConnection?
    private var audioOpening: Task<Void, Never>?
    private var audioCleanup: Task<Void, Never>?
    private var updateConnection: NativeUpdateConnection?
    private var inputTarget: NativeInputTarget?
    private(set) var inputSource: NativeInputController?
    private var inputCleanup: Task<Void, Never>?
    private var wallpaperAnnounceTask: Task<Void, Never>?
    private var restoringScreenLayout = false

    init(peer: TrustedPeer, identity: NativeIdentity, directory: URL, runtime: AppRuntime?, automaticReconnect: Bool, savedConnection: NativePeerConnectionPreference? = nil) {
        self.id = peer.deviceID
        self.peer = peer
        self.identity = identity
        self.directory = directory
        self.runtime = runtime
        self.automaticReconnect = savedConnection?.automaticReconnect ?? automaticReconnect
        self.reconnectArmed = self.automaticReconnect
        if let savedConnection, (try? savedConnection.validate()) != nil {
            self.restoreOnLaunch = savedConnection.restoreOnLaunch
            let accepting: Bool
            let bindHost: NWEndpoint.Host?
            let endpoint: NWEndpoint?
            let port: UInt16?
            switch savedConnection.endpoint {
            case let .listener(host, value):
                accepting = true; bindHost = host.map { NWEndpoint.Host($0) }; endpoint = nil; port = value
            case let .hostPort(host, value):
                accepting = false; bindHost = nil
                endpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: value)!)
                port = nil
            case let .bonjour(name, domain):
                accepting = false; bindHost = nil
                endpoint = .service(name: name, type: NativeDiscovery.serviceType, domain: domain, interface: nil)
                port = nil
            }
            let restoredMode: MainTransportMode
            if case .bonjour = savedConnection.endpoint, savedConnection.transport == .tcp,
               let defaultMode = runtime?.preferences.defaultMainTransport, defaultMode != .tcp {
                restoredMode = defaultMode
            } else {
                restoredMode = savedConnection.transport
            }
            self.reconnectPlan = ReconnectPlan(accepting: accepting, bindHost: bindHost,
                endpoint: endpoint, mode: restoredMode, port: port, automaticAddress: savedConnection.automaticAddress == true)
        }
        coordinatorObservation = objectWillChange.sink { [weak self] in self?.notifyCoordinator() }
    }

    var networkMembershipAvailable: Bool {
        mainActive && main?.networkMembershipAvailable == true
    }

    var knownHintAddresses: [String] {
        var candidates: [String] = []
        if let advertised = peerRouteAdvertisement?.addresses {
            candidates.append(contentsOf: advertised)
        }
        if let host = main?.bulkConnectHost, case .ipv4 = host {
            candidates.append(NativeConnectionRoute.nwEndpointHostString(host))
        }
        if let raw = activeRemoteEndpoint, let split = raw.lastIndex(of: ":") {
            candidates.append(String(raw[..<split]))
        }
        if !meshHintAddresses.isEmpty {
            candidates.append(contentsOf: meshHintAddresses)
        }
        return NetworkMeshPlanner.sanitizeHintAddresses(candidates)
    }

    func updateMeshHintAddresses(_ addresses: [String]) {
        let sanitized = NetworkMeshPlanner.sanitizeHintAddresses(addresses)
        if !sanitized.isEmpty {
            meshHintAddresses = sanitized
        }
    }

    func sendNetworkMembershipIfNeeded(_ message: NetworkMembershipMessage) {
        guard !stopping, let main, main.isActive, main.networkMembershipAvailable else { return }
        guard lastSentNetworkMembership != message else { return }
        lastSentNetworkMembership = message
        Task { @MainActor [weak self, weak main] in
            guard let self, let main, self.main === main else { return }
            do {
                try await main.sendNetworkMembership(message)
            } catch {
                if self.main === main, self.lastSentNetworkMembership == message {
                    self.lastSentNetworkMembership = nil
                }
            }
        }
    }

    func wakeDialerIfIdle(hintAddresses: [String] = []) {
        updateMeshHintAddresses(hintAddresses)
        guard !stopping, !mainActive, !busy, !hasMainAttempt,
              automaticReconnect, reconnectArmed,
              let plan = reconnectPlan, !plan.accepting else { return }
        let now = NativePairingClock.milliseconds
        guard lastDialWakeAt == 0 || now &- lastDialWakeAt >= 1_000 else { return }
        lastDialWakeAt = now
        retryReconnectNow()
    }

    func update(peer: TrustedPeer) {
        guard peer.deviceID == id else { return }
        self.peer = peer
    }

    func begin(accepting: Bool, bindHost: NWEndpoint.Host?, endpoint: NWEndpoint?, mode: MainTransportMode,
               listenPort: UInt16? = nil, isRecovery: Bool = false,
               interfaceBinding: NativeInterfaceBinding? = nil, discoverOnly: Bool = false,
               discoverFirst: Bool = false, persistInitialPlan: Bool = false, automaticAddress: Bool = false) async {
        await coordinator?.environmentSettled()
        guard coordinator?.connectionBlocksAreEmpty == true else {
            mainError = "请解锁并恢复当前用户会话后再连接。"
            return
        }
        guard !busy, !stopping, !hasMainAttempt else { return }
        if !isRecovery {
            cancelReconnect(); reconnectAttempts = 0; reconnectFailingSince = nil; reconnectArmed = automaticReconnect
            recoveryMessage = nil
        }
        busy = true; mainError = nil
        mainGeneration += 1
        let operation = mainGeneration
        DFLog.info("peer", "\(logTag) main start generation=\(operation) mode=\(mode.rawValue) "
            + "accepting=\(accepting) recovery=\(isRecovery) attempt=\(reconnectAttempts)")
        defer { busy = false; mainPreparing = nil; stateChanged() }
        do {
            var binding = try interfaceBinding ?? coordinator?.connectionBinding()
            try binding?.validate()
            let hasSavedHost: Bool
            if case .hostPort? = endpoint { hasSavedHost = true } else { hasSavedHost = false }
            let found = !accepting && (isRecovery || discoverOnly || discoverFirst)
                ? await coordinator?.rediscoverEndpoint(
                    for: id, hintHosts: meshHintAddresses,
                    hasFallback: !discoverOnly && (preferredDirectRoute != nil || hasSavedHost)
                ) : nil
            let discovered = found?.endpoint
            guard operation == mainGeneration, !stopping, !Task.isCancelled else { return }
            routeInterface = binding?.name
            routeKind = binding.flatMap { coordinator?.interfaceKind($0.name) }
            if binding == nil, !accepting, let coordinator, let direct = preferredDirectRoute,
               let directBinding = try? coordinator.interfaceInventory.binding(named: direct.interfaceName) {
                binding = directBinding
                routeKind = coordinator.interfaceKind(direct.interfaceName)
                routeInterface = directBinding.name
                preferredNextInterface = nil
            } else if binding == nil, !accepting, let coordinator, case .service? = discovered ?? endpoint {
                preferredDirectRoute = nil
                if let target = preferredNextInterface,
                   let direct = try? coordinator.interfaceInventory.binding(named: target) {
                    binding = direct
                    routeKind = coordinator.interfaceKind(target)
                    routeInterface = direct.name
                    preferredNextInterface = nil
                } else {
                    preferredNextInterface = nil
                    let preferredNames = probedRoutes
                        .filter { $0.reachable && $0.rttMilliseconds != nil }
                        .sorted { ($0.rank, $0.rttMilliseconds ?? UInt64.max) < ($1.rank, $1.rttMilliseconds ?? UInt64.max) }
                        .map(\.interfaceName)
                    if let route = coordinator.automaticRoute(
                        seenOn: found?.interfaces ?? coordinator.interfacesSeen(for: id),
                        attempt: max(0, reconnectAttempts - 1),
                        preferredInterfaces: preferredNames
                    ) {
                        binding = route.binding; routeKind = route.kind; routeInterface = route.binding.name
                    }
                }
            }
            if discoverOnly, discovered == nil {
                mainError = "未发现这台已配对的设备。请在对端开启等待连接，或手动更改地址。"
                return
            }
            let planEndpoint: NWEndpoint? = {
                if case .service? = endpoint { return endpoint }
                return discovered ?? endpoint
            }()
            let resolvedEndpoint: NWEndpoint? = switch discovered ?? endpoint {
            case let .service(name, type, domain, _): NWEndpoint.service(name: name, type: type, domain: domain, interface: binding?.interface)
            case let other: other
            }
            // The direct probe-verified address is used for this dial only; the reconnect
            // plan keeps the Bonjour identity so later recoveries stay automatic.
            let dialEndpoint: NWEndpoint? = preferredDirectRoute.flatMap { direct -> NWEndpoint? in
                guard direct.interfaceName == binding?.name, let port = NWEndpoint.Port(rawValue: direct.port) else { return nil }
                return NWEndpoint.hostPort(host: NWEndpoint.Host(direct.host), port: port)
            } ?? resolvedEndpoint
            preferredDirectRoute = nil
            DFLog.info("peer", "\(logTag) route generation=\(operation) interface=\(routeInterface ?? "system-route") "
                + "discovered=\(discovered != nil) endpointAvailable=\(dialEndpoint != nil)")
            let exchange = try await runtime?.session?.clipboardExchange(local: identity.deviceID, peer: peer.deviceID)
            guard operation == mainGeneration, !stopping else { await exchange?.close(); return }
            var capabilities: ControlCapabilities = exchange == nil ? [.heartbeat] : [.heartbeat, .clipboard, .clipboardConcealed, .input, .inputAppleFn, .inputMacAux, .inputTrackpad, .bulk, .inputReceipts, .mouseProfiles, .screenLayoutSync, .wallpaperPull, .inputEnvironment]
            let transferLibrary = runtime?.transfers
            if exchange != nil, transferLibrary != nil { capabilities.insert([.transfer, .clipboardFiles, .sharedShelf, .sharedShelfSync]) }
            if exchange != nil { capabilities.insert(.clipboardCollections) }
            if runtime?.workflows != nil { capabilities.insert([.workflows, .workflowRemote]) }
            capabilities.insert(.audio)
            capabilities.insert([.updates, .updateVersion, .updatePull])
            capabilities.insert(.routeProbe)
            capabilities.insert(.networkMembership)
            if runtime != nil { capabilities.insert(.remoteView) }
            let options = ControlSessionOptions(capabilities: capabilities, receiveMaximum: 2 * 1024 * 1024)
            let preparation = Task {
                try await NativeMainNode.open(
                    identity: identity,
                    peer: peer.deviceID,
                    directory: directory,
                    options: options,
                    transport: mode == .tcp ? .tcp : .quic,
                    tcpFallback: mode == .automatic,
                    interfaceBinding: binding
                )
            }
            mainPreparing = preparation
            let opened = try await preparation.value
            guard operation == mainGeneration, !stopping else { opened.close(); return }
            main = opened
            pendingUnlockReceipt = nil
            requestedUnlock = nil
            screenRequest = nil
            screenLinkStatus = ""
            linkTrend.bind(opened)
            systemSound.bind(opened)
            opened.onGroupPause = { [weak self, weak opened] in
                guard let self, let opened, self.main === opened, opened.groupPauseAvailable else { return }
                self.coordinator?.pauseInputGroup(from: self)
            }
            opened.onScreenAction = { [weak self, weak opened] action in
                guard let self, let opened, self.main === opened, !self.stopping else { return }
                self.receiveScreenAction(action, on: opened)
            }
            lastSentNetworkMembership = nil
            mainSnapshot = opened.snapshot
            reconnectPlan = ReconnectPlan(accepting: accepting, bindHost: bindHost,
                                          endpoint: accepting ? nil : planEndpoint, mode: mode, port: listenPort,
                                          automaticAddress: automaticAddress || discoverOnly ||
                                              (isRecovery && reconnectPlan?.automaticAddress == true))
            if persistInitialPlan { persistConnection() }
            mainReadyAt = nil
            opened.onNetworkMembership = { [weak self, weak opened] message in
                guard let self, self.main === opened else { return }
                self.coordinator?.receiveNetworkMembership(message, from: self)
            }
            if let exchange {
                attachClipboard(exchange, to: opened, bindHost: bindHost, library: transferLibrary)
                await setAutomaticClipboardSync(runtime?.preferences.allowsClipboardSync(for: id) == true)
                guard operation == mainGeneration, !stopping, !Task.isCancelled else { opened.close(); return }
            }
            opened.onSnapshot = { [weak self, weak opened] snapshot in
                guard let self, let opened, self.main === opened else { return }
                if snapshot.phase == .active, self.mainSnapshot?.phase != .active {
                    if isRecovery {
                        let elapsed = self.reconnectFailingSince.map { NativePairingClock.milliseconds - $0 }
                        DFLog.info("peer", "\(self.logTag) reconnect succeeded generation=\(operation) attempt=\(self.reconnectAttempts) "
                            + "retryWindowMs=\(elapsed.map { String($0) } ?? "manual")")
                    }
                    self.clipboardSyncBaseline = self.runtime?.board.changeCount
                }
                self.mainSnapshot = snapshot
                self.stateChanged()
                if let port = snapshot.listeningPort { self.reconnectPlan?.port = port; self.port = port; self.persistConnection() }
                if snapshot.phase == .closed {
                    let restoreListener = accepting && self.mainReadyAt != nil
                    if let ready = self.mainReadyAt, NativePairingClock.milliseconds - ready >= 30_000 {
                        self.reconnectAttempts = 0
                    }
                    self.mainReadyAt = nil
                    self.coordinator?.sessionWillCloseInput(self)
                    self.stopBusinessOwners()
                    self.coordinator?.sessionDidCloseMain(self)
                    self.scheduleReconnect(reason: snapshot.reason ?? "", immediate: restoreListener)
                }
                if snapshot.phase == .active {
                    Task { await self.updateClipboardFileAvailability() }
                    self.persistConnection()
                    self.mainReadyAt = NativePairingClock.milliseconds
                    self.reconnectFailingSince = nil
                    if isRecovery {
                        self.recoveryMessage = "连接已恢复。剪贴板按原设置同步，文件可从保存进度继续。"
                    }
                    if self.runtime != nil {
                        do {
                            try self.attachInput(to: opened)
                            self.attachWorkflows(to: opened)
                            self.syncClipboardCollectionAttachment()
                            self.attachAudio(to: opened)
                            self.attachUpdates(to: opened)
                        } catch {
                            self.recordInput(error)
                            opened.close(reason: "business-setup-failed:\(error)")
                            return
                        }
                    }
                    self.coordinator?.sessionDidActivate(self)
                    self.coordinator?.remoteTopologyChanged(self)
                    self.attachRouteProbing(to: opened)
                    if opened.supportsRemoteView {
                        let remoteEnabled = self.runtime?.preferences.isFeatureEnabled(.remoteControl) ?? true
                        self.remoteComputer = RemoteComputerSession(
                            peerID: self.peer.deviceID,
                            peerName: self.peer.name,
                            main: opened,
                            featureEnabled: remoteEnabled
                        )
                        do { try opened.prepareView() } catch { self.remoteComputer?.disconnect(); self.remoteComputer = nil }
                    }
                    self.confirmAutoUpgradeLanding()
                    self.scheduleAutoRouteUpgradeIfNeeded(interfaces: self.coordinator?.networkInterfaces ?? [])
                }
                if let reason = snapshot.reason, snapshot.phase == .closed,
                   !reason.hasPrefix("environment:"),
                   !["local-disconnected", "route-changed", "file-transfer-reconnect", "waiting-window-closed", "local-unpaired", "app-exit"].contains(reason) {
                    self.recordMain(reason)
                }
            }
            if accepting {
                let value = try await opened.startAccepting(bindHost: bindHost, port: listenPort)
                if operation == mainGeneration { reconnectPlan?.port = value; port = value; persistConnection() }
            } else if let dialEndpoint {
                try opened.connect(endpoint: dialEndpoint)
            } else {
                throw PairingError.invalidState
            }
            guard operation == mainGeneration, !stopping else { opened.close(); return }
        } catch {
            if operation == mainGeneration {
                DFLog.warning("peer", "\(logTag) main start failed generation=\(operation) recovery=\(isRecovery) "
                    + "attempt=\(reconnectAttempts) errorType=\(type(of: error))")
                if error as? PairingError == .incomplete {
                    reconnectArmed = false
                }
                main?.close(); recordMain(String(describing: error))
                if error is NetworkInterfaceError {
                    mainError = DevicesModel.interfaceUnavailableMessage
                }
            }
        }
    }

    func disconnect(reason: String = "local-disconnected") {
        DFLog.info("peer", "\(logTag) disconnect requested generation=\(mainGeneration) "
            + "control=\(controlPhase.rawValue) receiving=\(inputLeaseActive) reconnecting=\(reconnecting)")
        autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
        if reason == "local-disconnected" { attemptedAutoUpgradeRoutes.removeAll() }
        reconnectArmed = false; recoveryMessage = nil; cancelReconnect()
        mainGeneration += 1
        coordinator?.sessionWillCloseInput(self)
        main?.close(reason: reason)
        stopBusinessOwners()
    }

    /// Reconnects so the saved interface choice takes effect. Only the dialing side can
    /// pick the outgoing route; returns false when this side cannot reconnect.
    func reconnectOnSelectedRoute(manual: Bool = true, targetInterface: String? = nil) async -> Bool {
        guard mainActive, !busy, let plan = reconnectPlan, !plan.accepting else { return false }
        if manual {
            autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
            attemptedAutoUpgradeRoutes.removeAll()
            pendingAutoUpgradeTarget = nil
        }
        preferredNextInterface = targetInterface
        preferredDirectRoute = targetInterface.flatMap { name -> DirectRoute? in
            guard let probe = probedRoutes.first(where: { $0.interfaceName == name && $0.reachable }),
                  let host = probe.remoteAddress,
                  let raw = activeRemoteEndpoint,
                  let portText = raw.split(separator: ":").last,
                  let port = UInt16(portText), port > 0 else { return nil }
            return DirectRoute(interfaceName: name, host: host, port: port)
        }
        return await restartMain(reason: "route-changed")
    }

    private func restartMain(reason: String) async -> Bool {
        disconnect(reason: reason)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !canReconnect, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        guard canReconnect else { mainError = "暂时无法重新连接，请稍后在设备页点“重新连接”。"; return false }
        await reconnect()
        return true
    }

    func switchToInterface(_ interfaceName: String) async -> Bool {
        await reconnectOnSelectedRoute(manual: true, targetInterface: interfaceName)
    }

    func setAutomaticReconnect(_ enabled: Bool) {
        automaticReconnect = enabled; reconnectArmed = enabled
        persistConnection()
        stateChanged()
        if !enabled { cancelReconnect() }
        else if main?.isStopped == true { scheduleReconnect(reason: mainSnapshot?.reason ?? "") }
    }

    var canRememberConnection: Bool { connectionPreference() != nil }

    func setRestoreOnLaunch(_ enabled: Bool) {
        guard !enabled || canRememberConnection else { return }
        restoreOnLaunch = enabled
        persistConnection()
        stateChanged()
    }

    private func connectionPreference() -> NativePeerConnectionPreference? {
        guard let plan = reconnectPlan else { return nil }
        let endpoint: NativePeerConnectionPreference.Endpoint
        if plan.accepting {
            guard let port = plan.port, port > 0 else { return nil }
            endpoint = .listener(host: plan.bindHost.map { String(describing: $0) }, port: port)
        } else {
            switch plan.endpoint {
            case let .hostPort(host, port): endpoint = .hostPort(host: String(describing: host), port: port.rawValue)
            case let .service(name, type, domain, _):
                guard type == NativeDiscovery.serviceType || type == NativeDiscovery.serviceType + "." else { return nil }
                endpoint = .bonjour(name: name, domain: domain)
            default: return nil
            }
        }
        var value = NativePeerConnectionPreference(endpoint: endpoint, transport: plan.mode,
            automaticReconnect: automaticReconnect, restoreOnLaunch: restoreOnLaunch)
        if plan.automaticAddress, case .hostPort = endpoint { value.automaticAddress = true }
        guard (try? value.validate()) != nil else { return nil }
        return value
    }

    private func persistConnection() {
        guard !stopping, let runtime, let value = connectionPreference() else { return }
        var next = runtime.preferences
        guard next.peerConnections[id.fingerprint] != value else { return }
        next.peerConnections[id.fingerprint] = value
        runtime.updatePreferences(next)
    }

    func reconnect() async {
        guard canReconnect, let plan = reconnectPlan else { return }
        cancelReconnect(); reconnectAttempts = 0; reconnectFailingSince = nil; reconnectArmed = automaticReconnect
        let mainBeforeAttempt = main
        await begin(
            accepting: plan.accepting,
            bindHost: plan.bindHost,
            endpoint: plan.endpoint,
            mode: plan.mode,
            listenPort: plan.port,
            isRecovery: true
        )
        guard !stopping, !hasMainAttempt, reconnectArmed, reconnectTask == nil else { return }
        if let currentMain = main, currentMain !== mainBeforeAttempt, currentMain.isStopped {
            scheduleReconnect(reason: mainSnapshot?.reason ?? "")
        } else {
            scheduleReconnect(reason: "transport:reconnect-failed")
        }
    }

    var manualAddress: (host: String, port: String)? {
        guard reconnectPlan?.automaticAddress != true,
              case let .hostPort(host, port) = reconnectPlan?.endpoint else { return nil }
        return (String(describing: host), String(port.rawValue))
    }

    func changeAddress(to endpoint: NWEndpoint, defaultMode: MainTransportMode) async {
        guard !mainActive, !busy else { return }
        if hasMainAttempt { disconnect() }
        await begin(accepting: false, bindHost: nil, endpoint: endpoint, mode: reconnectPlan?.mode ?? defaultMode)
    }

    func rediscoverAddress() async {
        guard !mainActive, !busy else { return }
        if hasMainAttempt { disconnect() }
        let mode = reconnectPlan?.mode ?? coordinator?.mainTransport ?? .automatic
        await begin(accepting: false, bindHost: nil, endpoint: nil, mode: mode, discoverOnly: true)
    }

    var isLockScreenConnection: Bool { mainActive && main?.isInputOnly == true }

    func prepareForScreenLockChange() -> Bool {
        guard let coordinator, coordinator.receiveOwner === self,
              coordinator.inputStackOwner == .receive(id), coordinator.controlSession == nil,
              coordinator.shouldAllowIncomingInput(from: self) else { return false }
        return inputTarget?.prepareForScreenLockChange() == true
    }

    func retainScreenWakeOnly() {
        guard let main, main.screenActionsAvailable else { suspend(); return }
        autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
        cancelReconnect()
        systemSound.disconnect()
        main.restrictToIncomingInput(wakeOnly: true)
        stopBusinessOwners()
    }

    /// An edge entry is only a wake hint. Never wait for the receipt or
    /// relax the independent input lease checks.
    func requestWakeOnEntry() {
        let now = NativePairingClock.milliseconds
        guard screenLinkEnabled, screenLinkAvailable, screenRequest == nil, now >= nextEntryWakeAt else { return }
        nextEntryWakeAt = now + 8_000
        requestScreenAction(.wakeForAuthentication)
    }

    func requestScreenAction(_ kind: PeerScreenAction.Kind) {
        guard screenLinkEnabled, let main, screenLinkAvailable else {
            screenLinkStatus = "对方未连接或版本不支持联动"
            return
        }
        let request = PeerScreenAction(kind)
        do {
            try main.sendScreenAction(request)
            requestedUnlock = nil
            screenRequest = request
            screenLinkStatus = "正在等待对方回应…"
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, self.screenRequest == request else { return }
                self.screenRequest = nil
                self.screenLinkStatus = "未收到回执，请在对方设备确认状态"
            }
        } catch { screenLinkStatus = "未能发送，请检查连接" }
    }

    func notifyAuthenticated() {
        guard let receipt = pendingUnlockReceipt else { return }
        pendingUnlockReceipt = nil
        guard screenLinkEnabled, let main, main.screenActionsAvailable,
              NativePairingClock.milliseconds < receipt.deadline else { return }
        try? main.sendScreenAction(PeerScreenAction(.unlocked, requestID: receipt.id))
        lastReceiptAt = NativePairingClock.milliseconds
    }

    private func receiveScreenAction(_ action: PeerScreenAction, on node: NativeMainNode) {
        guard let coordinator else { return }
        let now = NativePairingClock.milliseconds
        let response: PeerScreenAction.Kind
        switch action.kind {
        case .lock, .wakeForAuthentication:
            if !screenLinkEnabled {
                response = .denied
            } else if now < nextScreenActionAt {
                response = .unavailable
            } else if action.kind == .lock {
                if !coordinator.connectionBlocksAreEmpty || node.isInputOnly {
                    response = .unavailable
                } else if PeerScreenLink.requestLock() {
                    coordinator.suppressScreenLockBroadcastUntil = now + 5_000
                    nextScreenActionAt = now + 1_000
                    response = .lockRequested
                } else { response = .unavailable }
            } else if coordinator.connectionBlocks == [.lockedScreen], node.isInputOnly {
                nextScreenActionAt = now + 2_000
                if PeerScreenLink.requestAuthentication() {
                    pendingUnlockReceipt = (action.requestID, now + 30_000)
                    coordinator.suppressNextWakeBroadcast = true
                    response = .wakeRequested
                } else { response = .unavailable }
            } else { response = coordinator.connectionBlocksAreEmpty ? .alreadyActive : .unavailable }
            try? node.sendScreenAction(PeerScreenAction(response, requestID: action.requestID))
        default:
            if action.kind == .unlocked, action.requestID == requestedUnlock, screenLinkEnabled {
                requestedUnlock = nil
                screenLinkStatus = "对方系统已确认会话解锁"
                return
            }
            guard let pending = screenRequest, pending.requestID == action.requestID else { return }
            switch action.kind {
            case .lockRequested where pending.kind == .lock: screenLinkStatus = "对方已请求系统锁屏，结果以设备为准"
            case .wakeRequested where pending.kind == .wakeForAuthentication:
                screenLinkStatus = "已请求唤醒，等待对方系统验证身份"
                requestedUnlock = action.requestID
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(30))
                    guard let self, self.requestedUnlock == action.requestID else { return }
                    self.requestedUnlock = nil
                    self.screenLinkStatus = "未收到系统解锁确认，请检查对端"
                }
            case .alreadyActive where pending.kind == .wakeForAuthentication: screenLinkStatus = "对方已处于活动会话"
            case .denied: screenLinkStatus = "对方未允许联动，请在对方设备页开启"
            case .unavailable: screenLinkStatus = "对方系统不可用或请求过于频繁"
            default: return
            }
            screenRequest = nil
        }
    }

    func retainLockScreenInput() {
        guard let main, main.isActive, let inputTarget else { suspend(); return }
        autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
        cancelReconnect()
        wallpaperAnnounceTask?.cancel()
        systemSound.disconnect()
        main.restrictToIncomingInput()
        stopBusinessOwners(keepingInput: true)
        try? inputTarget.setAllowed(true)
    }

    func suspend() {
        autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
        cancelReconnect()
        mainGeneration += 1
        coordinator?.sessionWillCloseInput(self)
        main?.close(reason: "environment:suspended")
        stopBusinessOwners()
    }

    func environmentResumed(awaitWake: Bool = true) {
        // Preserve the live receiver across unlock, without upgrading the input-only binding.
        if isLockScreenConnection, prepareForScreenLockChange(),
           let target = inputTarget, let leaseID = target.lease?.id {
            recoveryMessage = "正在使用另一台电脑的键鼠。将指针移回后会按原设置恢复连接。"
            target.onLeaseReleased = { [weak self, weak target] releasedID in
                guard let self, let target, self.inputTarget === target, releasedID == leaseID,
                      !self.stopping, self.coordinator?.connectionBlocksAreEmpty == true,
                      self.isLockScreenConnection, !self.inputLeaseActive else { return }
                self.finishEnvironmentResume()
            }
            return
        }
        // Leave the restricted binding up briefly for the wake request and its
        // receipt. Do not enable any business owner on that old connection.
        if awaitWake, let main, isLockScreenConnection,
           screenRequest?.kind == .wakeForAuthentication || NativePairingClock.milliseconds < lastReceiptAt + 300 {
            let request = screenRequest
            Task { [weak self, weak main] in
                for _ in 0..<15 {
                    try? await Task.sleep(for: .milliseconds(60))
                    if self?.screenRequest != request || (request == nil && NativePairingClock.milliseconds >= (self?.lastReceiptAt ?? 0) + 300) { break }
                }
                guard let self, let main, self.main === main, !self.stopping,
                      self.coordinator?.connectionBlocksAreEmpty == true else { return }
                self.environmentResumed(awaitWake: false)
            }
            return
        }
        finishEnvironmentResume()
    }

    private func finishEnvironmentResume() {
        if isLockScreenConnection { suspend() }
        recoveryMessage = automaticReconnect && reconnectArmed
            ? "正在恢复连接。剪贴板会按原设置同步。"
            : "请重新连接。剪贴板会按原设置同步。"
        guard automaticReconnect, reconnectArmed, reconnectPlan != nil, !hasMainAttempt,
              coordinator?.connectionBlocksAreEmpty == true else { return }
        restartReconnectWindow()
        scheduleReconnect(reason: "transport:environment-resumed", immediate: true)
    }

    private func stateChanged() {
        notifyCoordinator()
        coordinator?.clipboardSyncStateChanged()
        coordinator?.syncLanBeaconAdvertisements()
    }

    func retire(reason: String = "local-unpaired") async {
        stopping = true
        autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
        disconnect(reason: reason)
        if let mainPreparing, let opened = try? await mainPreparing.value {
            opened.close(reason: reason)
        }
        await automaticReceiver?.value
        automaticReceiver = nil
        await clipboardCleanup?.value
        await transferCleanup?.value
        await inputCleanup?.value
        await audioCleanup?.value
        await reconnectCleanup?.value
    }

    private func cancelReconnect() {
        reconnectGeneration += 1; reconnecting = false
        if let task = reconnectTask {
            reconnectTask = nil; task.cancel()
            DFLog.info("peer", "\(logTag) reconnect cancelled attempt=\(reconnectAttempts)")
            let previous = reconnectCleanup
            reconnectCleanup = Task { await previous?.value; await task.value }
        }
    }

    private var isBusyForAutoRouteUpgrade: Bool {
        if busy || transferBusy { return true }
        if transferItems.contains(where: \.active) { return true }
        if outgoingFileStatus.values.contains(where: {
            $0 == .awaitingReceipt || $0 == .transferring || $0 == .receipt(.accepted)
        }) { return true }
        if [audioSnapshot?.capture, audioSnapshot?.playback].contains(where: { $0 != nil && $0 != .closed }) {
            return true
        }
        if inputReceiving || controlPhase == .controlling || controlPhase == .requesting || controlPhase == .granted {
            return true
        }
        return false
    }

    func networkInterfacesDidChange(_ interfaces: [NativeNetworkInterface],
                                    lostInterfaces: Set<String> = [], networkRestored: Bool = false) {
        // Discard only a pending dial on a vanished route, never a live session or a listener.
        if automaticReconnect, reconnectArmed, reconnectPlan?.accepting == false,
           main?.snapshot.phase == .connecting,
           networkRestored || (routeInterface.map(lostInterfaces.contains) ?? !lostInterfaces.isEmpty) {
            main?.close(reason: "transport:network-changed")
        }
        attemptedAutoUpgradeRoutes = MainRouteUpgradePolicy.pruneAttemptedTokens(
            attemptedAutoUpgradeRoutes,
            availableInterfaces: interfaces
        )
        retryReconnectNow()
        if mainActive {
            advertiseLocalRouteEndpoints()
            probeAllIPv4Routes(autoUpgrade: true)
        } else {
            scheduleAutoRouteUpgradeIfNeeded(interfaces: interfaces)
        }
    }

    private func attachRouteProbing(to opened: NativeMainNode) {
        opened.onRouteEndpoints = { [weak self] advertisement in
            guard let self, self.main === opened else { return }
            self.peerRouteAdvertisement = advertisement
            self.probeAllIPv4Routes(autoUpgrade: true)
            self.coordinator?.broadcastNetworkMembership()
        }
        if opened.routeProbeAvailable, let sessionID = opened.snapshot.binding?.sessionID {
            let server = routeProbeServer ?? NativeRouteProbeServer(sessionID: sessionID)
            routeProbeServer = server
            Task { @MainActor [weak self, weak opened] in
                guard let self, let opened, self.main === opened else { return }
                if let port = try? await server.start(), port > 0, self.main === opened {
                    self.advertiseLocalRouteEndpoints()
                }
            }
        }
        probeAllIPv4Routes(autoUpgrade: true)
    }

    private func advertiseLocalRouteEndpoints() {
        guard let main, main.isActive, main.routeProbeAvailable, let port = routeProbeServer?.port, port > 0 else { return }
        let localIPs = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: coordinator?.networkInterfaces ?? [])
            .map(\.address)
        guard !localIPs.isEmpty else { return }
        let ad = PeerRouteAdvertisement(probePort: port, addresses: localIPs)
        Task { @MainActor [weak main] in
            try? await main?.sendRouteEndpoints(ad)
        }
    }

    func probeAllIPv4Routes(autoUpgrade: Bool = true) {
        routeProbeTask?.cancel()
        routeProbeTask = nil
        guard let coordinator, mainActive else {
            probedRoutes = []
            probingRoutes = false
            return
        }
        let localIPv4s = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: coordinator.networkInterfaces)
        let activeIface = activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let activeEndpointIP = activeRemoteEndpoint?.split(separator: ":").first.map(String.init)
        let activeRTT = controlRoundTripMilliseconds

        guard let advertisement = peerRouteAdvertisement,
              advertisement.probePort > 0,
              let sessionID = main?.snapshot.binding?.sessionID else {
            probedRoutes = localIPv4s.map { iface in
                let isCurrent = iface.name == activeIface
                return PeerRouteProbeResult(
                    interfaceName: iface.name,
                    interfaceIndex: iface.index,
                    kind: iface.kind,
                    rank: iface.rank,
                    localAddress: iface.address,
                    remoteAddress: isCurrent ? activeEndpointIP : nil,
                    rttMilliseconds: isCurrent ? activeRTT : nil,
                    reachable: isCurrent
                )
            }
            probingRoutes = false
            if autoUpgrade {
                scheduleAutoRouteUpgradeIfNeeded(interfaces: coordinator.networkInterfaces)
            }
            return
        }

        probingRoutes = true
        let probePort = advertisement.probePort
        let peerAddresses = advertisement.addresses
        var bindings: [String: NativeInterfaceBinding] = [:]
        for iface in localIPv4s {
            if let binding = try? coordinator.interfaceInventory.binding(named: iface.name) {
                bindings[iface.name] = binding
            }
        }

        routeProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.probingRoutes = false }
            let results = await withTaskGroup(of: PeerRouteProbeResult.self) { group in
                for iface in localIPv4s {
                    let remoteIP = peerAddresses.first {
                        NativeNetworkInterfaces.ipv4SubnetMatches(iface.address, netmask: iface.netmask, $0)
                    }
                    let binding = bindings[iface.name]
                    group.addTask {
                        if let remoteIP, let binding {
                            let rtt = await NativeRouteProber.probe(
                                sessionID: sessionID,
                                remoteAddress: remoteIP,
                                remotePort: probePort,
                                binding: binding
                            )
                            return PeerRouteProbeResult(
                                interfaceName: iface.name,
                                interfaceIndex: iface.index,
                                kind: iface.kind,
                                rank: iface.rank,
                                localAddress: iface.address,
                                remoteAddress: remoteIP,
                                rttMilliseconds: rtt,
                                reachable: rtt != nil
                            )
                        }
                        return PeerRouteProbeResult(
                            interfaceName: iface.name,
                            interfaceIndex: iface.index,
                            kind: iface.kind,
                            rank: iface.rank,
                            localAddress: iface.address,
                            remoteAddress: remoteIP,
                            rttMilliseconds: nil,
                            reachable: false
                        )
                    }
                }
                var collected: [PeerRouteProbeResult] = []
                for await result in group {
                    collected.append(result)
                }
                return collected
            }
            guard !Task.isCancelled, self.mainActive else { return }
            let previousLocality = self.inputPeerLinkLocality
            self.probedRoutes = results.sorted {
                ($0.reachable ? 0 : 1, $0.rank, $0.rttMilliseconds ?? UInt64.max, $0.interfaceName)
                < ($1.reachable ? 0 : 1, $1.rank, $1.rttMilliseconds ?? UInt64.max, $1.interfaceName)
            }
            DFLog.info("peer", "\(self.logTag) route probe active=\(self.activeInterfaceNames.first ?? "none") "
                + self.probedRoutes.map { "\($0.interfaceName)=\($0.rttMilliseconds.map { "\($0)ms" } ?? "unreachable")" }.joined(separator: " "))
            if self.inputPeerLinkLocality != previousLocality {
                self.coordinator?.tickInputEnvironment(broadcastNow: false)
            }
            if autoUpgrade {
                self.scheduleAutoRouteUpgradeIfNeeded(interfaces: self.coordinator?.networkInterfaces ?? [])
            }
        }
    }

    private func scheduleAutoRouteUpgradeIfNeeded(interfaces: [NativeNetworkInterface]) {
        let activeName = activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let hasProbedReachable = probedRoutes.contains(where: { $0.reachable && $0.rttMilliseconds != nil })
        let targetInterfaceName: String? = {
            if hasProbedReachable {
                return MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
                    activeInterfaceName: activeName,
                    activeRTTMilliseconds: controlRoundTripMilliseconds,
                    selectedInterfaceName: coordinator?.selectedNetworkInterface ?? "",
                    canSwitchRoute: canSwitchRoute,
                    isManualEndpoint: manualAddress != nil,
                    isBusyOrStreaming: isBusyForAutoRouteUpgrade,
                    probedRoutes: probedRoutes,
                    availableInterfaces: interfaces,
                    attemptedTokens: suppressedAutoUpgradeTokens
                )?.interfaceName
            }
            // A live session is only torn down for a route the probe proved reachable;
            // rank alone dropped healthy sessions for routes that then failed to dial.
            guard !mainActive else { return nil }
            return MainRouteUpgradePolicy.preferredUpgradeCandidate(
                activeInterfaceName: activeName,
                selectedInterfaceName: coordinator?.selectedNetworkInterface ?? "",
                canSwitchRoute: canSwitchRoute,
                isManualEndpoint: manualAddress != nil,
                isBusyOrStreaming: isBusyForAutoRouteUpgrade,
                availableInterfaces: interfaces,
                attemptedTokens: suppressedAutoUpgradeTokens
            )?.name
        }()
        guard targetInterfaceName != nil else {
            autoRouteUpgradeTask?.cancel(); autoRouteUpgradeTask = nil
            scheduleRouteReevaluationAfterCooldown()
            return
        }
        guard autoRouteUpgradeTask == nil else { return }
        autoRouteUpgradeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            // disconnect() cancels pending upgrade timers. Detach this fired timer before
            // it starts the dial so it cannot cancel its own rediscovery.
            self.autoRouteUpgradeTask = nil
            guard !self.stopping, let coordinator = self.coordinator else { return }
            let latestActive = self.activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
            let hasProbed = self.probedRoutes.contains(where: { $0.reachable && $0.rttMilliseconds != nil })
            let target: (name: String, index: Int, kind: String)? = {
                if hasProbed,
                   let lowest = MainRouteUpgradePolicy.preferredLowestLatencyCandidate(
                       activeInterfaceName: latestActive,
                       activeRTTMilliseconds: self.controlRoundTripMilliseconds,
                       selectedInterfaceName: coordinator.selectedNetworkInterface,
                       canSwitchRoute: self.canSwitchRoute,
                       isManualEndpoint: self.manualAddress != nil,
                       isBusyOrStreaming: self.isBusyForAutoRouteUpgrade,
                       probedRoutes: self.probedRoutes,
                       availableInterfaces: coordinator.networkInterfaces,
                       attemptedTokens: self.suppressedAutoUpgradeTokens
                   ) {
                    return (lowest.interfaceName, lowest.interfaceIndex, lowest.kind)
                }
                if !hasProbed, !self.mainActive,
                   let fallback = MainRouteUpgradePolicy.preferredUpgradeCandidate(
                       activeInterfaceName: latestActive,
                       selectedInterfaceName: coordinator.selectedNetworkInterface,
                       canSwitchRoute: self.canSwitchRoute,
                       isManualEndpoint: self.manualAddress != nil,
                       isBusyOrStreaming: self.isBusyForAutoRouteUpgrade,
                       availableInterfaces: coordinator.networkInterfaces,
                       attemptedTokens: self.suppressedAutoUpgradeTokens
                   ) {
                    return (fallback.name, fallback.index, fallback.kind)
                }
                return nil
            }()
            guard let target else {
                self.scheduleRouteReevaluationAfterCooldown()
                return
            }
            let token = "\(target.name):\(target.index)"
            self.attemptedAutoUpgradeRoutes[token] = NativePairingClock.milliseconds
            self.pendingAutoUpgradeTarget = token
            DFLog.info("peer", "\(self.logTag) auto-upgrading route from \(latestActive ?? "unknown") to \(target.name) (\(target.kind))")
            _ = await self.reconnectOnSelectedRoute(manual: false, targetInterface: target.name)
        }
    }

    /// After an automatic upgrade reconnects, record whether the new session really
    /// landed on the target. Success clears the suppression; a miss keeps it for the
    /// cooldown so a failing route cannot cause reconnect loops.
    private func confirmAutoUpgradeLanding() {
        guard let pending = pendingAutoUpgradeTarget else { return }
        pendingAutoUpgradeTarget = nil
        let active = activeInterfaceNames.first(where: { !NativeNetworkInterfaces.isSystemVirtualInterface($0) })
        let activeToken = active.flatMap { name in
            coordinator?.networkInterfaces.first(where: { $0.name == name }).map(MainRouteUpgradePolicy.attemptToken(for:))
        }
        if activeToken == pending {
            attemptedAutoUpgradeRoutes.removeValue(forKey: pending)
            DFLog.info("peer", "\(logTag) auto-upgrade landed on \(pending)")
        } else {
            DFLog.warning("peer", "\(logTag) auto-upgrade to \(pending) landed on \(active ?? "system-route"); retry after cooldown")
        }
    }

    /// Re-probe once the earliest suppressed route leaves its cooldown, so a route that
    /// recovers is picked up without waiting for an interface change or manual refresh.
    private func scheduleRouteReevaluationAfterCooldown() {
        routeReevaluationTask?.cancel(); routeReevaluationTask = nil
        guard mainActive, canSwitchRoute,
              let delay = MainRouteUpgradePolicy.reevaluationDelay(
                  attemptedAutoUpgradeRoutes, now: NativePairingClock.milliseconds, isBusy: isBusyForAutoRouteUpgrade)
        else { return }
        routeReevaluationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay) + 250))
            guard !Task.isCancelled, let self, !self.stopping, self.mainActive else { return }
            self.routeReevaluationTask = nil
            self.probeAllIPv4Routes(autoUpgrade: true)
        }
    }

    /// A network path change (cable plugged, Wi-Fi back) is the best moment to retry; skip the backoff wait.
    func retryReconnectNow() {
        if main?.snapshot.phase == .waiting, main?.hasInvalidInterfaceBinding == true {
            main?.close(reason: "transport:interface-binding-invalidated")
            return
        }
        guard !busy, !hasMainAttempt, automaticReconnect, reconnectArmed,
              coordinator?.connectionBlocksAreEmpty == true else { return }
        cancelReconnect()
        restartReconnectWindow()
        scheduleReconnect(reason: "transport:network-changed", immediate: true)
    }

    private func restartReconnectWindow() {
        if reconnectFailingSince != nil { reconnectAttempts = 0 }
        reconnectFailingSince = nil
    }

    private func scheduleReconnect(reason: String, immediate: Bool = false) {
        let retryable = MainReconnectPolicy.shouldReconnect(forReason: reason)
        guard coordinator?.connectionBlocksAreEmpty == true, automaticReconnect, reconnectArmed, !stopping,
              reconnectTask == nil, let plan = reconnectPlan, retryable else {
            DFLog.info("peer", "\(logTag) reconnect skipped automatic=\(automaticReconnect) armed=\(reconnectArmed) "
                + "stopping=\(stopping) pending=\(reconnectTask != nil) hasPlan=\(reconnectPlan != nil) "
                + "environmentReady=\(coordinator?.connectionBlocksAreEmpty == true) retryable=\(retryable)")
            return
        }
        let now = NativePairingClock.milliseconds
        let failingSince = reconnectFailingSince ?? now
        reconnectFailingSince = failingSince
        if MainReconnectPolicy.shouldPause(failingSince: failingSince, now: now) {
            reconnecting = false
            recoveryMessage = "10 分钟内都没连上对方，已暂停自动重连。网络变化后会自动再试，也可以手动重新连接。"
            DFLog.warning("peer", "\(logTag) reconnect paused after \((now - failingSince) / 1000)s attempts=\(reconnectAttempts) reason=\(reason)")
            return
        }
        reconnectAttempts += 1; reconnecting = true
        if reconnectAttempts > 3 { recoveryMessage = "暂时连不上对方，会在网络恢复或每 30 秒自动再试。" }
        reconnectGeneration += 1
        let token = reconnectGeneration
        let delay = MainReconnectPolicy.delaySeconds(forAttempt: reconnectAttempts, immediate: immediate)
        let listenPort: UInt16? = MainReconnectPolicy.shouldFallbackToEphemeralPort(
            accepting: plan.accepting,
            bindHostPresent: plan.bindHost != nil,
            attempts: reconnectAttempts,
            lastReason: reason
        ) ? nil : plan.port
        let trigger = switch reason {
        case "transport:network-changed", "transport:environment-resumed", "transport:retry-failed", "transport:reconnect-failed": reason
        default: "main-closed"
        }
        DFLog.info("peer", "\(logTag) reconnect scheduled trigger=\(trigger) attempt=\(reconnectAttempts) delaySeconds=\(delay) "
            + "retryWindowMs=\(now - failingSince) accepting=\(plan.accepting) ephemeralPort=\(plan.accepting && listenPort == nil)")
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var mainBeforeAttempt: NativeMainNode?
            defer {
                if token == self.reconnectGeneration {
                    self.reconnectTask = nil; self.reconnecting = false
                    if !self.stopping, !self.hasMainAttempt, self.reconnectArmed {
                        let retryReason: String
                        if let currentMain = self.main, currentMain !== mainBeforeAttempt, currentMain.isStopped {
                            retryReason = self.mainSnapshot?.reason ?? ""
                        } else {
                            retryReason = "transport:retry-failed"
                        }
                        self.scheduleReconnect(reason: retryReason)
                    }
                }
            }
            do {
                try await Task.sleep(for: .seconds(delay))
                for _ in 0..<50 {
                    guard token == self.reconnectGeneration, !self.stopping else { return }
                    if !self.busy { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard token == self.reconnectGeneration, !self.stopping, !self.busy, !self.hasMainAttempt else { return }
                mainBeforeAttempt = self.main
                await self.begin(
                    accepting: plan.accepting,
                    bindHost: plan.bindHost,
                    endpoint: plan.endpoint,
                    mode: plan.mode,
                    listenPort: listenPort,
                    isRecovery: true
                )
            } catch { }
        }
    }

    private func attachClipboard(_ exchange: ClipboardExchange, to opened: NativeMainNode, bindHost: NWEndpoint.Host?, library: TransferLibrary?) {
        let bulk = ClipboardBulkTransport(main: opened, bindHost: bindHost)
        clipboardBulk = bulk
        if let runtime, let library {
            let files = TransferConnection(main: opened, bulk: bulk, library: library, downloadsDirectory: runtime.downloadsDirectory)
            transfer = files; transferItems = []; transferError = nil; transferStatus = ""
            files.shelfAdmitted = { [weak self, weak files] in
                guard let self, self.transfer === files, self.sharedShelfAvailable else { return false }
                return self.coordinator?.allowIncomingShelf(self) == true
            }
            files.onShelfEvent = { [weak self, weak files] event in
                guard let self, self.transfer === files else { return }
                switch event {
                case .participation, .closed: break
                default: guard self.coordinator?.allowIncomingShelf(self) == true else { return }
                }
                self.coordinator?.receiveShelf(event, from: self)
            }
            try? files.setReceiveAllowed(true)
            receiveFiles = files.receiveAllowed
            files.onRevealDownloads = { [weak self, weak files] roots in
                guard let self, let files, self.transfer === files, files.receiveAllowed,
                      self.main?.downloadRevealAvailable == true,
                      let runtime = self.runtime, runtime.isReady, !runtime.ephemeral,
                      runtime.preferences.isFeatureEnabled(.files),
                      self.coordinator?.connectionBlocks.isEmpty == true,
                      self.coordinator?.peers.contains(where: { $0.deviceID == self.id }) == true else { return }
                NSWorkspace.shared.activateFileViewerSelecting(roots)
            }
            files.onUpdate = { [weak self, weak files] items in
                guard let self, self.transfer === files else { return }; self.transferItems = items
            }
            files.clipboardSendingAllowed = { [weak self] in self?.canShareClipboardFiles == true }
            files.clipboardGeneration = { [weak self, weak files] in
                guard let self, self.transfer === files, self.canReceiveClipboardFiles else { return nil }
                return self.runtime?.remoteClipboardPaste.incomingGeneration
            }
            files.onClipboardOffer = { [weak self, weak files] item, generation in
                guard let self, let files, self.transfer === files, self.canReceiveClipboardFiles else { return }
                self.receiveClipboardFile(item, using: files, expectedGeneration: generation)
            }
            let dragTarget = FileDragTargetCoordinator()
            dragTarget.attach(files)
            dragTarget.onDismiss = { [weak self] leaseID in self?.inputTarget?.cancelUnreleasedDrag(leaseID: leaseID) }
            dragTarget.onDestinationAccess = { [weak self, weak files] granted in
                guard let self, self.transfer === files, let coordinator = self.coordinator else { return }
                if !granted { coordinator.fileDragAccessIssue = .write }
                else if coordinator.fileDragAccessIssue == .write { coordinator.fileDragAccessIssue = nil }
            }
            dragTarget.admissionFailure = { [weak self, weak files] acceptedDrop in
                guard let self, self.transfer === files, let coordinator = self.coordinator else { return "stale-connection" }
                guard !coordinator.inputEmergencyPaused else { return "emergency-pause" }
                if coordinator.gameActive && !acceptedDrop { return "game-active" }
                guard coordinator.connectionBlocks.isEmpty else { return "connection-blocked" }
                if let issue = self.fileDragAvailabilityIssue { return issue }
                guard self.receiveFiles else { return "file-reception-off" }
                if self.inputReceiving { return nil }
                // Switching to the local mouse after Finder accepted a drop
                // revokes the input role, but not this drag's pending file offer.
                guard acceptedDrop else { return "not-receiving-input" }
                guard coordinator.freeHandoffEnabled, case .activeController = coordinator.inputRoleState else { return "input-role" }
                guard coordinator.inputEnvironment?.receiverPausedByUser == false else { return "receiver-paused" }
                guard self.runtime?.preferences.isFeatureEnabled(.input) == true else { return "input-off" }
                return coordinator.isPeerIncludedInScreenLayout(self.id.fingerprint) ? nil : "out-of-layout"
            }
            // `dragEnd` means "the other side is done" in both directions: route by which role this drag has here.
            files.onDragEnd = { [weak self, weak files] dragID, reason in
                guard let self, self.transfer === files else { return }
                if let source = self.fileDragSources[dragID] { source.remoteEnded(dragID: dragID, reason: reason) }
                else { self.fileDragTarget?.remoteEnded(dragID: dragID, reason: reason) }
            }
            fileDragTarget = dragTarget
            files.dragSourceAdmitted = { [weak self, weak files] dragID in
                guard let self, self.transfer === files, self.fileDragAvailable else { return false }
                return self.fileDragSources[dragID] != nil
            }
            files.onDragRejected = { [weak self, weak files] dragID in
                guard let self, self.transfer === files else { return }
                self.fileDragSources[dragID]?.snapshotRejected(dragID: dragID)
            }
            files.onDragReceived = { [weak self, weak files] dragID in
                guard let self, self.transfer === files else { return }
                self.fileDragSources[dragID]?.snapshotReceived(dragID: dragID)
            }
            files.onVerifiedClipboardFiles = { [weak self, weak runtime, id] manifest in
                guard self?.canReceiveClipboardFiles == true, let runtime, let session = runtime.session, let transfers = runtime.transfers else { return }
                do {
                    let historyID = try await session.recordRemoteFiles(manifest, source: id)
                    try await transfers.receiver.retainForHistory(transferID: manifest.transferID, source: id, manifestHash: manifest.sha256, historyID: historyID)
                    runtime.historyChanged()
                } catch { runtime.recordFailure(error) }
            }
            files.onOutgoing = { [weak self, weak files] manifests in
                guard let self, self.transfer === files else { return }; self.outgoingFiles = manifests
            }
            files.onOutgoingStatus = { [weak self, weak files] status in
                guard let self, self.transfer === files else { return }; self.outgoingFileStatus = status
            }
            files.onError = { [weak self, weak files] error in
                guard let self, self.transfer === files else { return }
                self.coordinator?.recordDiagnostic(error)
                self.transferError = error
            }
        }
        let bridge = ClipboardConnection(exchange: exchange, sendBulk: { [weak self, weak bulk] message in
            guard let bulk else { throw BulkProtocolError.closed }
            if case let .chunk(request, _, _, _) = message, self?.canSendClipboard != true {
                try await bulk.send(.unavailable(requestID: request, status: .permissionDenied))
                return
            }
            try await bulk.send(message)
        }, sendCheckingAdmission: { [weak self, weak opened] message, admitted in
            guard let opened else { throw ControlProtocolError.notReady }
            switch message {
            case .offer, .chunk:
                try await opened.sendClipboard(message) { [weak self] in self?.canSendClipboard == true && admitted() }
            default:
                try await opened.sendClipboard(message, admitted: admitted)
            }
        })
        bulk.onPayload = { [weak bridge] message in
            guard let bridge else { throw ClipboardWireError.notAllowed }
            try bridge.receiveBulk(message)
        }
        bulk.onClosed = { [weak self, weak bridge] in
            if let bridge, !bridge.isStopped { try? bridge.bulkClosed() }
            if let files = self?.transfer, !files.isStopped { try? files.bulkClosed() }
        }
        bridge.onBulkFailure = { [weak self, weak bridge] failure in
            guard let self, self.clipboard === bridge else { return }
            self.coordinator?.recordDiagnostic(String(String(describing: failure).prefix(1024)))
            self.clipboardError = "大对象传输中断，未完成的内容没有标为可用。请重新下载；主连接与键鼠控制仍可使用。"
        }
        clipboard = bridge; receiveClipboard = false; clipboardItems = []; clipboardStatus = ""; clipboardError = nil
        opened.onClipboard = { [weak bridge] message in
            guard let bridge else { throw ClipboardWireError.notAllowed }
            try bridge.receive(message)
        }
        bridge.onFailure = { [weak self, weak bridge] failure in
            guard let self, self.clipboard === bridge else { return }
            self.coordinator?.recordDiagnostic(String(String(describing: failure).prefix(1024)))
            self.receiveClipboard = false
            self.automaticClipboardSync = false
            self.clipboardStatus = "剪贴板同步已暂停"
            self.clipboardError = "剪贴板同步异常已暂停，本机剪贴板没有被覆盖；主连接与键鼠控制仍可正常使用。"
            self.stateChanged()
        }
        bridge.onUpdate = { [weak self, weak bridge] items, effects in
            guard let self, self.clipboard === bridge else { return }
            self.clipboardItems = items
            if let runtime = self.runtime,
               let activeOfferID = runtime.remoteClipboardPaste.activeOfferID,
               let progressItem = items.first(where: { $0.offerID == activeOfferID }) {
                runtime.remoteClipboardPaste.updateProgress(
                    offerID: activeOfferID,
                    receivedBytes: progressItem.receivedBytes,
                    totalBytes: progressItem.byteCount
                )
            }
            if self.clipboardReceiving, let runtime = self.runtime {
                for effect in effects {
                    if case let .send(.receipt(offerID, .accepted)) = effect,
                       effects.contains(where: { if case let .received(_, receivedID, _) = $0 { return receivedID == offerID }; return false }),
                       let item = items.first(where: { $0.offerID == offerID }) {
                        // A committed HUD transfer owns the pipeline until it ends; a newer offer only stays in history.
                        guard !runtime.remoteClipboardPaste.active else { continue }
                        let expectedGeneration: Int
                        if !item.locallyAvailable {
                            let incomingBase = runtime.remoteClipboardPaste.incomingGeneration
                            let placeholderGeneration = runtime.remoteClipboardPaste.publish(
                                .init(
                                    offerID: item.offerID,
                                    historyID: item.historyID,
                                    title: item.title,
                                    sourceName: self.peer.name,
                                    totalBytes: item.byteCount,
                                    online: { [weak self, weak bridge] in
                                        guard let self, let bridge else { return false }
                                        return self.clipboard === bridge && !bridge.isStopped && self.clipboardReceiving
                                            && self.clipboardItems.contains(where: { $0.offerID == item.offerID && !$0.expired })
                                    },
                                    ensureDownload: { [weak self] in
                                        self?.startAutomaticReceiver()
                                    },
                                    cancelDownload: { [weak self, weak bridge] in
                                        guard let self, let bridge, self.clipboard === bridge, !bridge.isStopped else { return }
                                        self.cancelledClipboardOffer = item.offerID
                                        try? await bridge.cancelDownload(offerID: item.offerID)
                                    }
                                ),
                                expectedGeneration: incomingBase
                            )
                            runtime.monitorOwnership()
                            expectedGeneration = placeholderGeneration ?? incomingBase
                        } else {
                            expectedGeneration = runtime.board.changeCount
                        }
                        self.automaticIncoming = AutomaticIncoming(
                            offer: offerID,
                            generation: expectedGeneration,
                            epoch: self.syncEpoch
                        )
                    } else if case let .receivedConcealedPending(offerID, _) = effect {
                        guard !runtime.remoteClipboardPaste.active else { continue }
                        let expectedGeneration = runtime.board.changeCount
                        let epoch = self.syncEpoch
                        self.pendingConcealedGenerations[offerID] = expectedGeneration
                        self.concealedReceiverTask?.cancel()
                        self.concealedReceiverTask = Task { [weak self, weak bridge] in
                            guard let self, let bridge, self.clipboard === bridge,
                                  self.clipboardReceiving, self.syncEpoch == epoch,
                                  !bridge.isStopped, !Task.isCancelled else { return }
                            do {
                                try await bridge.cancelDownload(excludingOfferID: offerID)
                                guard self.clipboard === bridge, self.clipboardReceiving,
                                      self.syncEpoch == epoch, !Task.isCancelled else { return }
                                try await bridge.prepare(offerID, usingBulk: false)
                            } catch {
                                self.pendingConcealedGenerations.removeValue(forKey: offerID)
                            }
                        }
                    } else if case let .receivedConcealed(offerID, clipboard) = effect {
                        guard !runtime.remoteClipboardPaste.active else {
                            self.pendingConcealedGenerations.removeValue(forKey: offerID)
                            continue
                        }
                        let expectedGeneration = self.pendingConcealedGenerations.removeValue(forKey: offerID)
                            ?? runtime.board.changeCount
                        let epoch = self.syncEpoch
                        self.concealedReceiverTask?.cancel()
                        self.concealedReceiverTask = Task { [weak self, weak bridge, weak runtime] in
                            guard let self, let bridge, let runtime,
                                  self.clipboard === bridge, self.clipboardReceiving,
                                  self.syncEpoch == epoch,
                                  !Task.isCancelled else { return }
                            do {
                                try await runtime.copyConcealed(
                                    clipboard,
                                    expectedGeneration: expectedGeneration
                                ) {
                                    self.clipboardReceiving && self.syncEpoch == epoch
                                        && self.clipboard === bridge
                                        && !runtime.remoteClipboardPaste.active
                                }
                                self.clipboardStatus = "已自动同步到本机剪贴板"
                                self.clipboardError = nil
                            } catch AppActionError.clipboardChanged {
                                // A newer local copy won the clipboard; keep it intact without storing the concealed payload.
                            } catch {
                                if self.clipboardReceiving, !Task.isCancelled {
                                    self.recordClipboard(error)
                                }
                            }
                        }
                    }
                }
                self.startAutomaticReceiver()
            }
            for effect in effects {
                switch effect {
                case let .received(_, offerID, available):
                    DFLog.info("clipboard", "\(self.logTag) received offer=\(DFLog.tag(offerID.uuidString)) available=\(available)")
                    self.runtime?.historyChanged()
                case let .receivedConcealed(offerID, _):
                    DFLog.info("clipboard", "\(self.logTag) received concealed offer=\(DFLog.tag(offerID.uuidString))")
                case let .receivedConcealedPending(offerID, _):
                    DFLog.info("clipboard", "\(self.logTag) received concealed pending offer=\(DFLog.tag(offerID.uuidString))")
                case let .receipt(offerID, status):
                    DFLog.info("clipboard", "\(self.logTag) receipt offer=\(DFLog.tag(offerID.uuidString)) status=\(status)")
                    self.clipboardStatus = status == .accepted ? "对端已接收内容引用" : "对端未接收：\(Self.clipboardRecovery(status))"
                case let .failed(offerID, status):
                    self.pendingConcealedGenerations.removeValue(forKey: offerID)
                    DFLog.warning("clipboard", "\(self.logTag) failed offer=\(DFLog.tag(offerID.uuidString)) status=\(status)")
                    self.failedClipboardOffer = offerID
                    let message = Self.clipboardRecovery(status)
                    self.clipboardError = message
                    self.runtime?.remoteClipboardPaste.didFail(offerID: offerID, message: message)
                case let .rejected(offerID, reason):
                    self.pendingConcealedGenerations.removeValue(forKey: offerID)
                    DFLog.warning("clipboard", "\(self.logTag) rejected offer=\(DFLog.tag(offerID.uuidString)) reason=\(reason)")
                    self.failedClipboardOffer = offerID
                    let message = switch reason {
                    case .unsupportedFormat: "这条内容的格式不支持同步。请复制为普通文本或图片后重试。"
                    case .storage: "本机未能保存这条内容。请检查磁盘空间，或在剪贴板页删除不再需要的记录后重试。"
                    }
                    self.clipboardError = message
                    self.runtime?.remoteClipboardPaste.didFail(offerID: offerID, message: message)
                case .send, .sendBulk: break
                }
            }
        }
    }

    private func stopClipboard() {
        clipboardConfiguration += 1
        automaticClipboardSync = false; syncEpoch += 1
        automaticIncoming = nil
        pendingConcealedGenerations.removeAll()
        concealedReceiverTask?.cancel()
        concealedReceiverTask = nil
        clipboardFileReceiver?.cancel()
        automaticReceiver?.cancel()
        automaticReceiver = nil
        if let activeOfferID = runtime?.remoteClipboardPaste.activeOfferID,
           clipboardItems.contains(where: { $0.offerID == activeOfferID }) {
            runtime?.remoteClipboardPaste.clearIfOwned(offerID: activeOfferID)
        }
        fileDragTarget?.disconnected(); fileDragTarget = nil
        for source in Array(fileDragSources.values) { source.retireSource() }
        if let files = transfer {
            files.stop(); transfer = nil; receiveFiles = false; transferItems = []; outgoingFiles = []
            outgoingFileStatus = [:]
            let previous = transferCleanup
            transferCleanup = Task { await previous?.value; await files.close() }
        }
        clipboardBulk?.stop(); clipboardBulk = nil
        guard let bridge = clipboard else { return }
        clipboard = nil; bridge.stop(); receiveClipboard = false; clipboardItems = []
        let previous = clipboardCleanup
        clipboardCleanup = Task { await previous?.value; await bridge.close() }
    }

    // MARK: Cross-screen file drag (source side)

    /// Both ends negotiated the file-drag capability and the transfer connection is up.
    var groupPauseAvailable: Bool { main?.groupPauseAvailable == true }
    func sendGroupPause() { try? main?.sendGroupPause() }
    func cancelIncomingDragForPause() { fileDragTarget?.cancelForEmergencyPause() }

    var isReceivingFileDrag: Bool { fileDragTarget?.isActive == true }
    var fileDragAvailable: Bool { fileDragAvailabilityIssue == nil }
    var fileDragAvailabilityIssue: String? {
        guard main?.fileDragAvailable == true else { return "not-negotiated" }
        guard transfer?.isStopped == false else { return "transfer-off" }
        guard mainActive else { return "main-inactive" }
        guard inputPeerLinkLocality != .remoteTunnel else { return "remote-tunnel" }
        guard coordinator?.inputEnvironment?.sameDeskPeers.contains(id.fingerprint) == true else { return "not-same-desk" }
        return nil
    }

    var fileDragPendingCount: Int { fileDragSources.count }

    func logFileDragSnapshot(index: Int) {
        DFLog.fileDrag(.local, nil, "peer-state",
                       "slot=\(index) availability=\(fileDragAvailabilityIssue ?? "ready") receiveFiles=\(receiveFiles) " +
                       "inputReceiving=\(inputReceiving) lease=\(inputLeaseActive) held=\(hasHeldFileDrag) " +
                       "sending=\(fileDragPendingCount) receiving=\(fileDragTarget?.pendingCount ?? 0) " +
                       "targetBusy=\(isReceivingFileDrag) inLayout=\(coordinator?.isPeerIncludedInScreenLayout(id.fingerprint) == true)")
    }

    var hasHeldFileDrag: Bool { fileDragSources.values.contains { !$0.hasReleased } }
    var canStartFileDrag: Bool { fileDragSources.count < 4 && !hasHeldFileDrag }
    func cancelOutgoingDragsForPause() {
        for source in Array(fileDragSources.values) { source.aborted() }
    }

    /// Register before the first await: the peer may refuse before beginDrag returns.
    func announceFileDrag(_ summary: FileDragSummary, source: FileDragSourceCoordinator) async throws {
        guard fileDragAvailable, let transfer else { throw ControlProtocolError.unsupportedCapability }
        guard canStartFileDrag, fileDragSources[summary.dragID] == nil else { throw TransferError.tooLarge }
        fileDragSources[summary.dragID] = source
        try await transfer.beginDrag(summary)
    }
    func offerFileDragSnapshot(dragID: UUID, urls: [URL]) async throws {
        guard let transfer, fileDragSources[dragID] != nil else { throw TransferError.closed }
        try await transfer.offerDrag(dragID: dragID, urls: urls)
    }
    func sendFileDragEnd(dragID: UUID, source: FileDragSourceCoordinator, reason: FileDragEndReason) {
        guard fileDragSources[dragID] === source, let transfer else { return }
        Task { try? await transfer.endDrag(dragID: dragID, reason: reason) }
    }
    /// Retire the permission synchronously and bind queued cleanup to the original connection.
    func releaseFileDrag(dragID: UUID, source: FileDragSourceCoordinator) {
        guard fileDragSources[dragID] === source else { return }
        fileDragSources.removeValue(forKey: dragID)
        if let transfer { Task { try? await transfer.releaseDrag(dragID: dragID) } }
    }
    func isServingFileDrag(_ dragID: UUID, allowQueued: Bool) -> Bool {
        guard let transfer else { return false }
        return allowQueued ? transfer.isServingDrag : transfer.isServingDrag(dragID)
    }

    func setFileReceiving(_ allowed: Bool) {
        do { try transfer?.setReceiveAllowed(allowed); receiveFiles = transfer?.receiveAllowed ?? false }
        catch { recordFile(error) }
        Task { await updateClipboardFileAvailability() }
    }

    func chooseFiles() async {
        guard filesAvailable, !transferBusy, transfer != nil else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.allowsMultipleSelection = true; panel.prompt = "发送"
        guard await panel.begin() == .OK else { return }
        await shareFiles(panel.urls)
    }

    /// Start each load during the drop, then submit one batch in Finder order.
    func shareDroppedFiles(_ providers: [NSItemProvider]) {
        var urls = [URL?](repeating: nil, count: providers.count)
        var remaining = providers.count
        let loaded: @MainActor (Int, URL?) async -> Void = { [weak self] index, url in
            urls[index] = url
            remaining -= 1
            guard remaining == 0, let self else { return }
            let missing = urls.indices.filter { urls[$0]?.isFileURL != true }
            if !missing.isEmpty {
                let positions = missing.prefix(5).map { String($0 + 1) }.joined(separator: "、")
                let items = missing.count > 5 ? "第 \(positions) 项等共 \(missing.count) 项" : "第 \(positions) 项"
                self.transferError = "\(items)无法读取，整批未发送。请在访达中重新选择文件。"
                return
            }
            await self.shareFiles(urls.compactMap { $0 })
        }
        for (index, provider) in providers.enumerated() {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in await loaded(index, url) }
            }
        }
    }

    private func shareFiles(_ urls: [URL]) async {
        if let reason = fileSendUnavailableReason {
            transferError = reason
            return
        }
        // Only the Files page accepts a full manifest of explicitly picked or dropped roots.
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        do {
            try await sendFiles(urls, revealInDownloads: false, rootLimit: TransferManifest.maximumEntries)
        } catch { recordFile(error) }
    }

    func sendFiles(_ urls: [URL]) async throws {
        try await sendFiles(urls, revealInDownloads: false)
    }

    func sendFiles(_ urls: [URL], revealInDownloads: Bool,
                   rootLimit: Int = TransferSourceStore.defaultRootLimit,
                   admitted: @escaping @MainActor () -> Bool = { true },
                   beforeOffer: (@MainActor (UUID) async throws -> Void)? = nil) async throws {
        guard filesAvailable, let files = transfer else { throw TransferError.closed }
        guard !transferBusy else { throw TransferError.inUse }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        try await files.share(urls, revealInDownloads: revealInDownloads && main?.downloadRevealAvailable == true,
                              rootLimit: rootLimit, admitted: admitted, beforeOffer: beforeOffer)
        guard transfer === files else { throw TransferError.closed }
        transferStatus = "已发送文件任务"
    }

    func cancelTrackedTransfer(_ transferID: UUID) async throws {
        guard filesAvailable, let files = transfer else { throw TransferError.closed }
        try await files.cancelOutgoing(transferID)
    }

    func announceFiles(_ manifest: TransferManifest) async {
        guard !transferBusy, let files = transfer else { return }
        transferBusy = true; transferError = nil; defer { transferBusy = false }
        do { try await files.announce(manifest.transferID); transferStatus = "已重新发送文件引用，可从已保存进度继续下载" }
        catch { recordFile(error) }
    }

    func removeSourceFiles(_ manifest: TransferManifest) async {
        guard !transferBusy, let files = transfer else { return }
        transferBusy = true; defer { transferBusy = false }
        do { try await files.removeSource(manifest.transferID) } catch { recordFile(error) }
    }

    func removeReceivedFiles(_ item: IncomingTransfer) async {
        guard !transferBusy, let files = transfer else { return }
        transferBusy = true; defer { transferBusy = false }
        do { try await files.removeReceived(item.id) } catch { recordFile(error) }
    }

    func downloadFiles(_ item: IncomingTransfer) async {
        guard !transferBusy, let files = transfer else { return }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        do { try await files.download(item.id) } catch { recordFile(error) }
    }

    func cancelFiles(_ item: IncomingTransfer) { do { try transfer?.cancel(item.id) } catch { recordFile(error) } }

    func copyFiles(_ item: IncomingTransfer) async {
        guard !transferBusy, let runtime else { return }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        do { try await runtime.copyFiles(item.manifest, source: peer.deviceID); transferStatus = "已复制本地文件，可粘贴到 Finder" }
        catch { recordFile(error) }
    }

    private func recordFile(_ error: any Error) {
        coordinator?.recordDiagnostic(error)
        transferError = (error as? AppActionError).map {
            if case .clipboardChanged = $0 { true } else { false }
        } == true ? "准备文件时剪贴板已改变，请重新复制。" : TransferConnection.recovery(error)
    }

    func setAutomaticClipboardSync(_ enabled: Bool) async {
        await configureClipboard(receiving: enabled && clipboardDirection.canReceive, automatically: enabled)
    }

    func setClipboardDirection(_ direction: ClipboardSyncDirection) {
        runtime?.updatePreferences { $0.setClipboardDirection(direction, for: id) }
    }

    func setClipboardSyncPaused(_ paused: Bool) {
        runtime?.updatePreferences { $0.setClipboardSyncPaused(paused, for: id) }
    }

    func refreshClipboardSyncPreference() {
        objectWillChange.send()
        syncClipboardCollectionAttachment()
        Task { [weak self] in
            guard let self else { return }
            await self.setAutomaticClipboardSync(self.runtime?.preferences.allowsClipboardSync(for: self.id) == true)
        }
    }

    private func configureClipboard(receiving: Bool, automatically: Bool) async {
        guard let bridge = clipboard, !bridge.isStopped else { return }
        clipboardConfiguration += 1
        let configuration = clipboardConfiguration
        syncEpoch += 1; automaticClipboardSync = false
        automaticIncoming = nil
        pendingConcealedGenerations.removeAll()
        concealedReceiverTask?.cancel()
        concealedReceiverTask = nil
        if !receiving { receiveClipboard = false }
        defer {
            stateChanged()
            syncClipboardCollectionAttachment()
            Task { await updateClipboardFileAvailability() }
        }
        do {
            try await bridge.setReceiveAllowed(receiving)
            guard clipboard === bridge, clipboardConfiguration == configuration else { return }
            receiveClipboard = bridge.receiveAllowed
            automaticClipboardSync = automatically && (receiveClipboard || clipboardDirection == .sendOnly)
            DFLog.info("clipboard", "\(logTag) receiving=\(receiveClipboard) automatic=\(automaticClipboardSync)")
            if automaticClipboardSync {
                clipboardSyncBaseline = runtime?.board.changeCount
                clipboardError = nil
            }
        } catch {
            guard clipboard === bridge, clipboardConfiguration == configuration else { return }
            recordClipboard(error)
        }
    }

    // The coordinator captures each local generation once for all peers.
    func handleLocalClipboardChange(_ generation: Int) -> UInt64? {
        guard clipboardSending, generation != clipboardSyncBaseline else { return nil }
        // A committed HUD transfer must survive newer local copies, so the epoch that would cancel it stays.
        guard runtime?.remoteClipboardPaste.active != true else { return syncEpoch }
        syncEpoch += 1; automaticIncoming = nil
        pendingConcealedGenerations.removeAll()
        concealedReceiverTask?.cancel()
        concealedReceiverTask = nil
        return syncEpoch
    }

    func shareAutomaticCapture(_ id: UUID, generation: Int, epoch: UInt64) async {
        guard clipboardSending, syncEpoch == epoch,
              let runtime, runtime.board.changeCount == generation,
              let bridge = clipboard, !bridge.isStopped, !Task.isCancelled else { return }
        do {
            try await bridge.share(id, admitted: { [weak self, weak runtime] in
                self?.clipboardSending == true && self?.syncEpoch == epoch && runtime?.board.changeCount == generation
            })
            if clipboard === bridge, clipboardSending, syncEpoch == epoch, runtime.board.changeCount == generation {
                clipboardError = nil
            }
        }
        catch { recordAutomaticCaptureFailure(error, epoch: epoch) }
    }

    func shareAutomaticConcealed(_ snapshot: MaterializedClipboard, generation: Int, epoch: UInt64) async {
        guard clipboardSending, clipboardConcealedAvailable, syncEpoch == epoch,
              let runtime, runtime.board.changeCount == generation,
              let bridge = clipboard, !bridge.isStopped, !Task.isCancelled else { return }
        do {
            try await bridge.shareConcealed(snapshot, admitted: { [weak self, weak runtime] in
                self?.clipboardSending == true && self?.clipboardConcealedAvailable == true
                    && self?.syncEpoch == epoch && runtime?.board.changeCount == generation
            })
            if clipboard === bridge, clipboardSending, syncEpoch == epoch, runtime.board.changeCount == generation {
                clipboardError = nil
            }
        }
        catch { recordAutomaticCaptureFailure(error, epoch: epoch) }
    }

    private func updateClipboardFileAvailability() async {
        guard main?.clipboardFilesAvailable == true, let transfer else { return }
        try? await transfer.setClipboardAvailability(clipboardFileSyncActive)
    }

    func shareClipboardFiles(_ manifest: TransferManifest, generation: Int, epoch: UInt64) async {
        guard canShareClipboardFiles, syncEpoch == epoch, runtime?.board.changeCount == generation, let transfer else { return }
        do {
            try await transfer.announceClipboard(manifest, admitted: { [weak self, weak transfer] in
                guard let self else { return false }
                return self.transfer === transfer && self.canShareClipboardFiles && self.syncEpoch == epoch
                    && self.runtime?.board.changeCount == generation
            })
        } catch { recordClipboardFileFailure(error, epoch: epoch) }
    }

    func recordClipboardFileFailure(_ error: any Error, epoch: UInt64) {
        guard clipboardSyncActive, syncEpoch == epoch, !Task.isCancelled else { return }
        if let capture = error as? ClipboardCaptureError, [.empty, .sensitive, .universalClipboard, .ownPublication, .unsupported, .changedDuringRead, .timeout].contains(capture) { return }
        clipboardError = FinderPasteFailure.message(error)
    }

    private func receiveClipboardFile(_ item: IncomingTransfer, using files: TransferConnection, expectedGeneration: Int) {
        guard let runtime else { return }
        let paste = runtime.remoteClipboardPaste
        let total = Int(item.manifest.totalBytes)
        let title = item.manifest.entries.filter { !$0.path.contains("/") }.prefix(3).map(\.path).joined(separator: "、")
        guard let generation = paste.publish(.init(offerID: item.id, historyID: item.id, title: title,
            sourceName: peer.name, totalBytes: total, online: { [weak self, weak files] in
                guard let self, let files else { return false }
                return self.transfer === files && !files.isStopped && self.canReceiveClipboardFiles
            }, ensureDownload: {}, cancelDownload: { [weak self] in self?.clipboardFileReceiver?.cancel() }),
            expectedGeneration: expectedGeneration) else { return }
        let previous = clipboardFileReceiver
        previous?.cancel()
        clipboardFileReceiver = Task {
            await previous?.value
            do {
                try Task.checkCancellation()
                // 子通道中断时进度已落盘，在同一个弹窗里续传，保留用户按 ⌘V 时记下的粘贴目标。
                var resumes = 0
                while true {
                    do {
                        try await downloadClipboardFile(item.id, using: files) { fraction in
                            paste.updateProgress(offerID: item.id, receivedBytes: Int(fraction * Double(total)), totalBytes: total)
                        }
                        break
                    } catch FinderPasteFailure.transfer(let reason)
                        where resumes < 3 && TransferConnection.isResumableInterruption(reason) && !files.isStopped {
                        resumes += 1
                        DFLog.info("peer", "\(logTag) clipboard file resume attempt=\(resumes) reason=\(reason)")
                        try await Task.sleep(for: .milliseconds(300 * resumes))
                    }
                }
                try Task.checkCancellation()
                guard paste.activeOfferID == item.id, canReceiveClipboardFiles else { return }
                try await runtime.copyFiles(item.manifest, source: id, expectedGeneration: generation)
                paste.didPublish(offerID: item.id, copiedGeneration: runtime.board.changeCount)
            } catch {
                guard paste.activeOfferID == item.id else { return }
                // The download finished, but a newer local copy owns the clipboard: keep it and report completion.
                if case AppActionError.clipboardChanged = error {
                    paste.didFinishWithoutPaste(offerID: item.id)
                    return
                }
                let message = FinderPasteFailure.message(error)
                if !Task.isCancelled && runtime.board.changeCount == generation { clipboardError = message }
                paste.didFail(offerID: item.id, message: message)
            }
        }
        runtime.monitorOwnership()
    }

    private func downloadClipboardFile(_ id: UUID, using files: TransferConnection,
                                       report: @MainActor (Double) -> Void) async throws {
        guard canReceiveClipboardFiles, transfer === files else { throw FinderPasteFailure.offline }
        while transferBusy || files.items.contains(where: \.active) {
            try Task.checkCancellation()
            guard canReceiveClipboardFiles, transfer === files else { throw FinderPasteFailure.offline }
            try await Task.sleep(for: .milliseconds(100))
        }
        transferBusy = true
        defer {
            if Task.isCancelled, files.items.contains(where: { $0.id == id && $0.active }) { try? files.cancel(id) }
            transferBusy = false
        }
        do { try await files.download(id) }
        catch {
            guard canReceiveClipboardFiles, transfer === files, !files.isStopped else { throw FinderPasteFailure.offline }
            throw error
        }
        while true {
            try Task.checkCancellation()
            guard canReceiveClipboardFiles, transfer === files, !files.isStopped else { throw FinderPasteFailure.offline }
            guard let item = files.items.first(where: { $0.id == id }) else { throw FinderPasteFailure.withdrawn }
            if let failure = item.failure { throw FinderPasteFailure.transfer(failure) }
            if item.progress?.phase == .verified {
                if item.clipboardHistoryProcessed { return }
                try await Task.sleep(for: .milliseconds(100)); continue
            }
            if let progress = item.progress, progress.totalBytes > 0 {
                report(Double(progress.receivedBytes) / Double(progress.totalBytes))
            }
            guard item.active else { throw FinderPasteFailure.withdrawn }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func recordAutomaticCaptureFailure(_ error: any Error, epoch: UInt64) {
        guard clipboardSyncActive, syncEpoch == epoch, !Task.isCancelled else { return }
        if let capture = error as? ClipboardCaptureError,
           [.empty, .sensitive, .universalClipboard, .ownPublication, .multipleItems, .fileTransferRequired, .unsupported, .changedDuringRead, .timeout].contains(capture) {
            // A background read timeout is a local, transient capture miss (already in
            // diagnostics); it is not a device problem and the next copy retries.
            return
        }
        recordClipboard(error)
    }

    private var failedClipboardOffer: UUID?
    private var cancelledClipboardOffer: UUID?
    private var activeClipboardDownloadOffer: UUID?

    private func startAutomaticReceiver() {
        guard automaticReceiver == nil, automaticIncoming != nil else { return }
        automaticReceiver = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticReceiver = nil }
            while self.clipboardReceiving, !Task.isCancelled, let candidate = self.automaticIncoming,
                  let runtime = self.runtime, let bridge = self.clipboard, !bridge.isStopped {
                self.automaticIncoming = nil
                self.failedClipboardOffer = nil
                if self.cancelledClipboardOffer == candidate.offer {
                    self.cancelledClipboardOffer = nil
                    continue
                }
                guard let item = self.clipboardItems.first(where: { $0.offerID == candidate.offer }), !item.expired else {
                    runtime.remoteClipboardPaste.didFail(offerID: candidate.offer, message: "远端剪贴板内容已过期，请在对端重新复制。")
                    continue
                }
                do {
                    if !item.locallyAvailable {
                        var attempt = 0
                        while attempt < 2 {
                            try await bridge.cancelDownload(excludingOfferID: item.offerID)
                            guard self.automaticClipboardSync, self.syncEpoch == candidate.epoch,
                                  self.cancelledClipboardOffer != candidate.offer else { break }
                            if item.requiresBulk {
                                guard let bulk = self.clipboardBulk else { throw ClipboardWireError.requiresBulk }
                                try await bulk.ensureActive()
                                guard self.syncEpoch == candidate.epoch, self.automaticClipboardSync,
                                      self.cancelledClipboardOffer != candidate.offer else { break }
                            }
                            self.activeClipboardDownloadOffer = item.offerID
                            defer {
                                if self.activeClipboardDownloadOffer == item.offerID {
                                    self.activeClipboardDownloadOffer = nil
                                }
                            }
                            try await bridge.prepare(item.offerID, usingBulk: item.requiresBulk)
                            let seconds = min(570, 15 + (item.byteCount + 262_143) / 262_144)
                            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                            while !Task.isCancelled, self.clipboard === bridge, self.automaticClipboardSync,
                                  self.syncEpoch == candidate.epoch, self.automaticIncoming == nil,
                                  self.failedClipboardOffer != candidate.offer, self.cancelledClipboardOffer != candidate.offer,
                                  self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == false,
                                  ContinuousClock.now < deadline {
                                try await Task.sleep(for: .milliseconds(20))
                            }
                            if self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == true {
                                break
                            }
                            // Retry once if an idle-closing or transient Bulk child dropped mid-transfer while main stayed alive.
                            if attempt == 0, item.requiresBulk, self.mainActive, self.clipboard === bridge,
                               self.syncEpoch == candidate.epoch, self.automaticIncoming == nil,
                               self.cancelledClipboardOffer != candidate.offer,
                               self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.expired == false,
                               self.failedClipboardOffer == candidate.offer {
                                self.failedClipboardOffer = nil
                                self.clipboardError = nil
                                attempt += 1
                                continue
                            }
                            if self.clipboard === bridge, self.syncEpoch == candidate.epoch,
                               self.failedClipboardOffer != candidate.offer, self.cancelledClipboardOffer != candidate.offer,
                               self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == false {
                                try await bridge.cancelDownload(offerID: candidate.offer)
                                if self.automaticIncoming == nil, ContinuousClock.now >= deadline {
                                    throw ClipboardWireError.expired
                                }
                            }
                            break
                        }
                    }
                    guard self.clipboardReceiving, self.syncEpoch == candidate.epoch, self.automaticIncoming == nil,
                          self.cancelledClipboardOffer != candidate.offer,
                          self.clipboard === bridge, self.receiveClipboard, !Task.isCancelled,
                          self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == true else { continue }
                    try await runtime.copy(
                        item.historyID,
                        expectedGeneration: candidate.generation,
                        isUserInitiated: false
                    ) {
                        self.clipboardReceiving && self.syncEpoch == candidate.epoch
                            && self.automaticIncoming == nil && self.cancelledClipboardOffer != candidate.offer
                            && self.clipboard === bridge && self.receiveClipboard
                    }
                    runtime.remoteClipboardPaste.didPublish(offerID: candidate.offer, copiedGeneration: runtime.board.changeCount)
                    self.clipboardStatus = "已自动同步到本机剪贴板"
                    self.clipboardError = nil
                } catch {
                    if case AppActionError.clipboardChanged = error {
                        // Drops an uncommitted placeholder; a committed one already finished without pasting.
                        runtime.remoteClipboardPaste.refresh()
                        runtime.remoteClipboardPaste.didFinishWithoutPaste(offerID: candidate.offer)
                        continue
                    }
                    guard self.automaticClipboardSync, !Task.isCancelled else {
                        runtime.remoteClipboardPaste.clearIfOwned(offerID: candidate.offer)
                        return
                    }
                    self.recordClipboard(error)
                    runtime.remoteClipboardPaste.didFail(
                        offerID: candidate.offer,
                        message: self.clipboardError ?? "未能完成跨设备剪贴板传输，请在对端重新复制。"
                    )
                }
            }
        }
    }

    func setClipboardReceiving(_ enabled: Bool) async {
        await configureClipboard(receiving: enabled && runtime?.preferences.clipboardDirections[id.fingerprint]?.canReceive != false, automatically: false)
    }

    func sendCurrentClipboard() async {
        guard !clipboardBusy, canSendClipboard, let bridge = clipboard, let runtime else { return }
        clipboardBusy = true; clipboardError = nil; clipboardStatus = ""
        defer { clipboardBusy = false }
        do {
            do {
                let id = try await runtime.captureForSharing()
                runtime.historyChanged()
                guard clipboard === bridge, canSendClipboard else { throw ClipboardWireError.notAllowed }
                try await bridge.share(id)
            } catch ClipboardCaptureError.sensitive where clipboardConcealedAvailable {
                let snapshot = try await runtime.captureConcealed()
                guard clipboard === bridge, canSendClipboard, clipboardConcealedAvailable else { throw ClipboardWireError.notAllowed }
                try await bridge.shareConcealed(snapshot)
            }
            if clipboard === bridge, clipboardStatus.isEmpty { clipboardStatus = "内容引用已发送，等待对端确认" }
        } catch { recordClipboard(error) }
    }

    func sendClipboardHistory(_ historyID: UUID) async throws {
        guard !clipboardBusy, canSendClipboard, let bridge = clipboard else {
            throw ClipboardWireError.notAllowed
        }
        clipboardBusy = true; clipboardError = nil; clipboardStatus = ""
        defer { clipboardBusy = false }
        do {
            guard clipboard === bridge, canSendClipboard else { throw ClipboardWireError.notAllowed }
            try await bridge.share(historyID)
            if clipboard === bridge, clipboardStatus.isEmpty {
                clipboardStatus = "内容引用已发送，等待对端确认"
            }
        } catch {
            recordClipboard(error)
            throw error
        }
    }

    func prepareClipboard(_ item: IncomingClipboardItem) async {
        guard !clipboardBusy, clipboardAvailable, let bridge = clipboard else { return }
        clipboardBusy = true; clipboardError = nil
        defer { clipboardBusy = false }
        do {
            if item.requiresBulk {
                guard let bulk = clipboardBulk else { throw ClipboardWireError.requiresBulk }
                try await bulk.ensureActive()
                guard clipboard === bridge, clipboardAvailable else { throw ClipboardWireError.notAllowed }
                try await bridge.prepare(item.offerID, usingBulk: true)
            } else {
                try await bridge.prepare(item.offerID)
            }
        } catch { recordClipboard(error) }
    }

    /// Downloads a received reference so it can be pasted. nil: this peer did not send it.
    func fetchClipboard(historyID: UUID, allowPreempt: Bool = true) async -> Bool? {
        guard let item = clipboardItems.first(where: { $0.historyID == historyID }) else { return nil }
        if item.locallyAvailable { return true }
        guard !item.expired, clipboardAvailable, let bridge = clipboard else { return false }
        let offer = item.offerID
        if !allowPreempt {
            if let active = activeClipboardDownloadOffer, active != offer { return false }
            if let pending = automaticIncoming?.offer, pending != offer { return false }
        }
        if failedClipboardOffer == offer { failedClipboardOffer = nil }
        for attempt in 0..<2 {
            do {
                // Coalesce with an in-flight download of the SAME offer; only cancel a different offer.
                try await bridge.cancelDownload(excludingOfferID: offer)
                if item.requiresBulk {
                    guard let bulk = clipboardBulk else { throw ClipboardWireError.requiresBulk }
                    try await bulk.ensureActive()
                }
                guard clipboard === bridge else { return false }
                activeClipboardDownloadOffer = offer
                try await bridge.prepare(offer, usingBulk: item.requiresBulk)
            } catch {
                if activeClipboardDownloadOffer == offer { activeClipboardDownloadOffer = nil }
                recordClipboard(error); return false
            }
            defer {
                if activeClipboardDownloadOffer == offer { activeClipboardDownloadOffer = nil }
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(min(570, 15 + (item.byteCount + 262_143) / 262_144)))
            while !Task.isCancelled, ContinuousClock.now < deadline, clipboard === bridge, failedClipboardOffer != offer,
                  activeClipboardDownloadOffer == offer,
                  let current = clipboardItems.first(where: { $0.offerID == offer }), !current.expired {
                if current.locallyAvailable { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if clipboardItems.first(where: { $0.offerID == offer })?.locallyAvailable == true { return true }
            if attempt == 0, item.requiresBulk, mainActive, clipboard === bridge, !Task.isCancelled,
               failedClipboardOffer == offer,
               clipboardItems.first(where: { $0.offerID == offer })?.expired == false {
                failedClipboardOffer = nil
                clipboardError = nil
                continue
            }
            if Task.isCancelled || ContinuousClock.now >= deadline {
                try? await bridge.cancelDownload(offerID: offer)
            }
            break
        }
        return clipboardItems.first(where: { $0.offerID == offer })?.locallyAvailable == true
    }

    func copyClipboard(_ item: IncomingClipboardItem) async {
        guard !clipboardBusy, item.locallyAvailable, let runtime else { return }
        clipboardBusy = true; clipboardError = nil
        defer { clipboardBusy = false }
        do { try await runtime.copy(item.historyID); clipboardStatus = "已复制到本机剪贴板" }
        catch { recordClipboard(error) }
    }

    private func recordClipboard(_ value: any Error) {
        coordinator?.recordDiagnostic(value)
        if let wire = value as? ClipboardWireError {
            switch wire {
            case .requiresBulk: clipboardError = Self.clipboardRecovery(.requiresBulk)
            case .expired: clipboardError = Self.clipboardRecovery(.expired)
            case .notAllowed: clipboardError = "当前连接未允许接收，或连接已关闭。请先连接并在本机开启接收。"
            case .tooLarge: clipboardError = "本次连接的内容数量或排队预算已满。请重连后再发送。"
            default: clipboardError = "这份内容尚未准备完成，请重试。"
            }
        } else if let action = value as? AppActionError, case .clipboardChanged = action {
            clipboardError = "准备内容时剪贴板发生变化，未覆盖新复制。请再按一次复制。"
        } else {
            clipboardError = HistoryPresentation.recovery(value)
        }
    }

    private static func clipboardRecovery(_ status: ClipboardWireStatus) -> String {
        switch status {
        case .accepted: "已接收引用"
        case .permissionDenied: "请在对端开启剪贴板接收，再重新发送。"
        case .requiresBulk: "本次连接未能使用大对象通道。请确认两端版本支持后重连，再重新发送。"
        case .expired: "对端保留期已到，请让对端重新发送。"
        case .unavailable: "对端内容不可用、格式不受支持或下载超时。请让对端重新发送。"
        case .failed: "对端保存失败。请检查对端的剪贴板历史占用和磁盘空间，再重新发送。"
        }
    }

    func notifyClipboardCollectionsChanged() {
        clipboardCollectionSync?.triggerSync()
    }

    private func syncClipboardCollectionAttachment() {
        let allowed = mainActive
            && runtime?.preferences.allowsClipboardSync(for: id) == true
            && clipboardDirection == .both
            && main?.clipboardCollectionsAvailable == true
        guard allowed, let opened = main, let session = runtime?.session else {
            clipboardCollectionSync?.close()
            clipboardCollectionSync = nil
            return
        }
        guard clipboardCollectionSync == nil else { return }
        do {
            let connection = try ClipboardCollectionSyncConnection(
                main: opened,
                peerDeviceID: id,
                session: session
            )
            connection.onLibraryUpdated = { [weak self] in
                self?.runtime?.historyChanged()
            }
            connection.onChanged = { [weak self, weak connection] state in
                guard let self, self.clipboardCollectionSync === connection else { return }
                switch state {
                case .synchronized: DFLog.info("collections", "\(self.logTag) synchronized")
                case .unavailable: DFLog.warning("collections", "\(self.logTag) unavailable")
                case .checking, .closed, .synchronizing: break
                case let .failed(reason):
                    DFLog.warning("collections", "\(self.logTag) sync failed")
                    self.coordinator?.recordDiagnostic("clipboard-collections: \(reason)")
                }
            }
            clipboardCollectionSync = connection
        } catch {
            coordinator?.recordDiagnostic("clipboard-collections-attach: \(error)")
        }
    }

    private func attachWorkflows(to opened: NativeMainNode) {
        guard runtime?.workflowReady == true else {
            // A connection negotiated before the switch changed can still receive late frames.
            opened.onWorkflow = { _ in }
            return
        }
        do {
            try attachWorkflowSync(to: opened)
        } catch {
            opened.onWorkflow = { _ in }
            workflowSyncStatus = "工作流同步未完成，请重连后重试"
            coordinator?.recordDiagnostic("workflow-attach: \(error)")
        }
        attachRemoteWorkflows(to: opened)
    }

    private func attachWorkflowSync(to opened: NativeMainNode) throws {
        guard workflowSync == nil, opened.workflowsAvailable, let session = runtime?.workflows else { return }
        let connection = try WorkflowSyncConnection(
            main: opened,
            export: { try await session.syncCatalog() },
            merge: { try await session.mergeRemoteRecords($0) }
        )
        workflowSync = connection
        workflowSyncStatus = "工作流：正在核对"
        connection.onChanged = { [weak self, weak connection] state in
            guard let self, self.workflowSync === connection else { return }
            switch state {
            case .checking: self.workflowSyncStatus = "工作流：正在核对"
            case .synchronizing: self.workflowSyncStatus = "工作流：正在同步"
            case .synchronized:
                DFLog.info("workflows", "\(self.logTag) catalog synchronized")
                self.workflowSyncStatus = "工作流：两端目录已确认一致"
            case .unavailable: self.workflowSyncStatus = "工作流：暂不可用，稍后重试"
            case let .failed(reason):
                DFLog.warning("workflows", "\(self.logTag) catalog sync failed")
                self.workflowSyncStatus = "工作流同步未完成，请重连后重试"
                self.coordinator?.recordDiagnostic(reason)
            case .closed: self.workflowSyncStatus = ""
            }
        }
    }

    private func attachRemoteWorkflows(to opened: NativeMainNode) {
        guard remoteWorkflows == nil, opened.workflowRemoteAvailable, let runtime else { return }
        do {
            let connection = try NativeWorkflowRemoteConnection(
                main: opened,
                resultsDirectory: runtime.directory.appendingPathComponent("Workflows/RemoteResults", isDirectory: true),
                controller: { [weak self] in self?.runtime?.automationController },
                manualRunActive: { [weak self] in self?.runtime?.manualWorkflowRunActive ?? false }
            )
            remoteWorkflows = connection
            remoteWorkflowSnapshot = connection.snapshot
            remoteWorkflowStatus = ""
            connection.onSnapshot = { [weak self, weak connection] snapshot in
                guard let self, self.remoteWorkflows === connection else { return }
                self.remoteWorkflowSnapshot = snapshot
                if let error = snapshot.error, !error.isEmpty {
                    self.remoteWorkflowStatus = error
                } else if let status = Self.remoteWorkflowSenderStatus(snapshot.sender) {
                    self.remoteWorkflowStatus = status
                }
                if !snapshot.remoteRules.contains(where: { $0.id == self.remoteWorkflowRuleID }) {
                    self.remoteWorkflowRuleID = snapshot.remoteRules.first?.id ?? ""
                }
            }
            Task { [weak connection] in
                guard let connection else { return }
                await connection.start()
            }
        } catch {
            remoteWorkflowStatus = "远端工作流不可用：\(String(describing: error))"
        }
    }

    private static func remoteWorkflowSenderStatus(_ state: NativeWorkflowRemoteSender.State) -> String? {
        switch state {
        case .idle: return nil
        case .sending: return "已发送触发请求，等待对端确认。"
        case let .unknown(_, detail): return "对端未在 3 秒内确认准入：\(detail)。结果未知，不会自动重试。"
        case .accepted: return "对端已接受，正在执行。"
        case .cancelling: return "已请求取消，等待对端确认。"
        case .result: return "已收到对端结果。"
        case .cancelled: return "对端已取消这次运行。"
        case let .failed(_, code, detail): return "对端未执行：\(detail)（\(String(describing: code))）"
        case let .unavailable(message): return message
        }
    }

    func setRemoteWorkflowEnabled(_ enabled: Bool) async {
        guard let connection = remoteWorkflows, !remoteWorkflowBusy else { return }
        remoteWorkflowBusy = true
        defer { remoteWorkflowBusy = false }
        do {
            try await connection.setReceivingEnabled(enabled)
            remoteWorkflowStatus = enabled
                ? "已允许这台设备触发本机 \(connection.snapshot.localGrantedRules.count) 条规则；断开后自动撤销。"
                : "已撤销这台设备的远端触发授权。"
        } catch NativeWorkflowRemoteAuthorization.AuthorizationError.noEnabledRules {
            remoteWorkflowStatus = "本机没有已启用的“远端授权”规则。请先在工作流自动化里创建并启用。"
        } catch {
            remoteWorkflowStatus = "远端授权未生效：\(String(describing: error))"
        }
    }

    func triggerRemoteWorkflow() async {
        guard let connection = remoteWorkflows, !remoteWorkflowBusy, !remoteWorkflowRuleID.isEmpty else { return }
        guard connection.trigger(ruleID: remoteWorkflowRuleID) else {
            remoteWorkflowStatus = "已有请求在等待结果，或当前连接不支持远端工作流。"
            return
        }
        remoteWorkflowStatus = "已发送触发请求，等待对端确认。"
    }

    func cancelRemoteWorkflow() {
        remoteWorkflows?.cancelOutgoing()
        remoteWorkflowStatus = "已请求取消；等待对端确认。"
    }

    func shareRemoteWorkflowResultFiles() async {
        guard let files = remoteWorkflows?.shareableResultFiles(), !files.isEmpty else {
            remoteWorkflowStatus = "本机没有可发送的结果文件。"
            return
        }
        guard let transfer, !transfer.isStopped else {
            remoteWorkflowStatus = "文件传输通道尚未就绪，请重连后再发送。"
            return
        }
        do {
            try await transfer.share(files)
            remoteWorkflowStatus = "已把结果文件加入文件传输，等待对端下载。"
        } catch {
            remoteWorkflowStatus = "结果文件未能发送：\(String(describing: error))"
        }
    }

    func stopWorkflows() {
        workflowSync?.close(); workflowSync = nil; workflowSyncStatus = ""
        remoteWorkflows?.close()
        remoteWorkflows = nil
        remoteWorkflowSnapshot = nil
        remoteWorkflowRuleID = ""
        remoteWorkflowStatus = ""
        remoteWorkflowBusy = false
    }

    private func attachAudio(to opened: NativeMainNode) {
        guard audio == nil, audioOpening == nil, opened.audioAvailable else { return }
        let uid = coordinator?.audioDeviceUID ?? ""
        audioOpening = Task { [weak self, weak opened] in
            guard let self, let opened else { return }
            defer { self.audioOpening = nil }
            do {
                let publisher = NativeVirtualMicrophonePublisher()
                let device = NativeAudioPlaybackDevice(open: { grant in
                    let endpoint = try NativeVirtualMicrophoneEndpoint(
                        peer: grant.peer,
                        mainSessionID: grant.mainSession.mainSessionID,
                        mainGeneration: grant.mainSession.generation,
                        audioSessionID: grant.audioSessionID
                    )
                    if publisher.isOpen {
                        publisher.close()
                    }
                    try publisher.open(endpoint: endpoint, configuration: .init(channelCount: grant.parameters.channels))
                    return try NativeVirtualMicrophoneRenderSink(
                        publisher: publisher,
                        binding: endpoint,
                        codecAvailability: OpusCodec.linkedAvailability
                    )
                }, close: { publisher.close() })
                let connection = try await NativeAudioConnection.open(
                    main: opened,
                    playbackDevice: device,
                    inputDeviceUID: uid.isEmpty ? nil : uid
                )
                guard !Task.isCancelled, !self.stopping, self.main === opened, opened.isActive else {
                    await connection.close(); return
                }
                self.audio = connection
                self.applyAudioPolicy(to: connection)
                self.audioSnapshot = connection.snapshot
                self.audioError = nil
                connection.onChanged = { [weak self, weak connection] state in
                    guard let self, self.audio === connection else { return }
                    guard self.audioSnapshot != state else { return }
                    let levelOnly = self.audioSnapshot.map { state.differsOnlyInAudioLevels(from: $0) } ?? false
                    if levelOnly {
                        self.suppressCoordinatorNotification = true
                        self.audioSnapshot = state
                        self.suppressCoordinatorNotification = false
                    } else {
                        self.audioSnapshot = state
                        if state.capture == .active || state.playback == .active {
                            self.audioError = nil
                        }
                        self.coordinator?.audioStateChanged(self)
                    }
                }
                self.coordinator?.microphoneDemandChanged()
            } catch {
                if !Task.isCancelled, self.main === opened {
                    self.audioError = "音频初始化失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// No manual start on either side: a trusted peer's request is accepted
    /// whenever the feature is on, and the
    /// receiver requests only while an app reads the virtual microphone.
    func applyRemoteControlPolicy() {
        let enabled = runtime?.preferences.isFeatureEnabled(.remoteControl) ?? true
        if !enabled {
            RemoteWindowManager.shared.closeWindows(for: id)
        }
        remoteComputer?.setFeatureEnabled(enabled)
    }

    func applyAudioPolicy(to target: NativeAudioConnection? = nil) {
        guard let connection = target ?? audio else { return }
        // Mic permission is checked live per request (rejected as endpointNotPermitted).
        let enabled = runtime?.preferences.isFeatureEnabled(.microphone) ?? true
        if connection.snapshot.captureAllowed != enabled { connection.setCaptureAllowed(enabled) }
        if connection.snapshot.receivingAllowed != enabled { connection.setReceivingAllowed(enabled) }
    }

    func requestAudio(_ direction: AudioDirection) async {
        guard let audio else { audioError = "音频尚未就绪，请重新连接。"; return }
        guard coordinator?.reserveAudioPlayback(self, enabling: direction == .playback) == true else { return }
        do { try await audio.request(direction); audioError = nil }
        catch {
            if case NativeAudioConnectionError.rejected(.featureDisabled) = error {
                audioError = "\(peer.name) 关闭了麦克风共享功能，请在那台 Mac 的设置中打开。"
            } else {
                audioError = error.localizedDescription
            }
            if direction == .playback { coordinator?.releaseAudioPlayback(self) }
        }
    }

    func stopAudio(_ direction: AudioDirection) {
        audio?.stop(direction)
        if direction == .playback { coordinator?.releaseAudioPlayback(self) }
    }

    func clearAudioError() {
        audioError = nil
        audio?.clearError()
    }

    func setAudioMuted(_ value: Bool) async { await audio?.setMuted(value) }
    func selectAudioInput(_ uid: String?) { audio?.selectInputDevice(uid) }

    private func stopAudioConnection() {
        let opening = audioOpening; opening?.cancel()
        let owner = audio; audio = nil; audioSnapshot = nil; audioError = nil
        coordinator?.releaseAudioPlayback(self)
        let prior = audioCleanup
        audioCleanup = Task {
            await prior?.value
            await opening?.value
            await owner?.close()
        }
    }

    private func attachUpdates(to opened: NativeMainNode) {
        guard updateConnection == nil, opened.updatesAvailable else { return }
        let connection = NativeUpdateConnection(
            main: opened,
            localPackageProvider: { [weak self] in self?.runtime?.updates.localPackage }
        )
        let peerID = id.fingerprint
        connection.onPeerOffer = { [weak self] offer in
            guard let self else { return }
            self.runtime?.updates.registerPeerOffer(offer, peerID: peerID, peerName: self.peer.name)
        }
        connection.onPeerVersion = { [weak self] info in
            self?.runtime?.updates.registerPeerVersion(info, peerID: peerID)
        }
        connection.onServingError = { [weak self] releaseID, message in
            self?.runtime?.updates.recordServingError(peerID: peerID, releaseID: releaseID, message: message)
        }
        connection.onServingProgress = { [weak self] releaseID, sent, total in
            self?.runtime?.updates.recordServingProgress(peerID: peerID, releaseID: releaseID, sent: sent, total: total)
        }
        connection.onTriggerReceived = { [weak self] releaseID in
            guard let self, let runtime = self.runtime else {
                return (false, "本机暂未就绪")
            }
            return await runtime.updates.handleIncomingTrigger(
                peerID: peerID,
                peerName: self.peer.name,
                releaseID: releaseID,
                session: self
            )
        }
        connection.onTriggerAck = { [weak self] releaseID, accepted, message in
            guard let self else { return }
            self.runtime?.updates.recordTriggerAck(
                peerID: peerID,
                releaseID: releaseID,
                accepted: accepted,
                message: message
            )
        }
        connection.onOfferRequested = { [weak self] in
            guard let self else { return }
            self.runtime?.updates.servePullRequest(peerID: peerID, session: self)
        }
        updateConnection = connection
        updatesAvailable = true
        if let updates = runtime?.updates, let release = updates.currentRelease {
            let info = PeerUpdateVersion(channel: updates.channel, release: release, architecture: updates.architecture)
            Task { [weak self, weak connection] in
                do { try await connection?.announceVersion(info) }
                catch { self?.coordinator?.recordDiagnostic(error.localizedDescription) }
            }
        }
    }

    private func stopUpdateConnection() {
        updateConnection?.stop()
        updateConnection = nil
        updatesAvailable = false
        runtime?.updates.removePeer(peerID: id.fingerprint)
    }

    func downloadPeerUpdate(
        offer: PeerUpdateOffer,
        destination: URL,
        onProgress: @escaping @MainActor (UInt64, UInt64) -> Void
    ) async throws -> URL {
        guard let updateConnection else {
            throw NativeUpdateError.message("对端更新通道未就绪")
        }
        return try await updateConnection.download(offer: offer, destination: destination, onProgress: onProgress)
    }

    func cancelPeerUpdateDownload() {
        updateConnection?.cancelDownload()
    }

    func pushUpdate(
        prepare: @MainActor () async throws -> NativeUpdateConnection.LocalPackage,
        sending: @MainActor (PeerUpdateOffer) -> Void,
        awaitingAck: @MainActor () -> Void
    ) async throws {
        guard let updateConnection else {
            throw NativeUpdateError.message("对端更新通道未就绪")
        }
        try await updateConnection.push(prepare: prepare, sending: sending, awaitingAck: awaitingAck)
    }

    var canRequestPeerOffer: Bool { updateConnection?.canRequestOffer == true }

    func requestPeerOffer() async throws {
        guard let updateConnection else { throw NativeUpdateError.message("对端更新通道未就绪") }
        try await updateConnection.requestOffer()
    }

    func announcePeerUpdate(_ local: NativeUpdateConnection.LocalPackage) async throws {
        guard let updateConnection else { throw NativeUpdateError.message("对端更新通道未就绪") }
        try await updateConnection.announce(local)
    }

    func cancelPushedUpdate(releaseID: UUID) {
        reportPeerUpdateFailure(releaseID: releaseID, message: "对方已取消推送更新")
    }

    func reportPeerUpdateFailure(releaseID: UUID, message: String) {
        updateConnection?.notifyPeerOfTransferFailure(releaseID: releaseID, reason: message)
    }

    var updateActivityInProgress: Bool {
        transferBusy || clipboardBusy || transferItems.contains(where: \.active) ||
            outgoingFileStatus.values.contains(.transferring) || audioOpening != nil ||
            [audioSnapshot?.capture, audioSnapshot?.playback].contains { $0 != nil && $0 != .closed }
    }

    private func attachInput(to opened: NativeMainNode) throws {
        guard inputTarget == nil, opened.isActive, let coordinator else { return }
        if opened.mouseProfilesAvailable {
            let profiles = try MouseProfileConnection(main: opened)
            profiles.onFailure = { [weak opened] _ in opened?.close(reason: "mouse-profile-sync-failed") }
            mouseProfiles = profiles
            mouseForeground = MouseForegroundObserver(context: profiles.context)
            coordinator.attachMouseProfiles(self)
        }
        var displays = coordinator.inputLocalDisplays
        if displays.isEmpty, let refreshed = try? DevicesModel.localInputDisplays(), !refreshed.isEmpty {
            coordinator.inputLocalDisplays = refreshed
            if coordinator.inputLocalDisplayID.isEmpty || !refreshed.contains(where: { $0.id == coordinator.inputLocalDisplayID }) {
                coordinator.inputLocalDisplayID = refreshed.first?.id ?? ""
            }
            displays = refreshed
        }
        let target = try NativeInputTarget(
            main: opened,
            local: opened.localDeviceID,
            displaySinks: displaySinks(for: displays),
            topologyGeneration: coordinator.inputTopologyGeneration
        )
        let profiles = mouseProfiles
        target.onMouseIntent = { [weak profiles] event in
            guard let profiles else { throw ControlProtocolError.unsupportedCapability }
            if event.phase == .down, profiles.context.snapshot(for: event).profile == nil {
                try profiles.requestVersion(for: event)
            }
        }
        target.admitGrant = { [weak self] in
            guard let self, let coordinator = self.coordinator else { return false }
            return coordinator.admitInputReceive(self)
        }
        inputTarget = target
        try? target.setAllowed(coordinator.shouldAllowIncomingInput(from: self))
        inputReceiving = target.allowed
        inputError = nil
        opened.onInputLease = { [weak self, weak target, weak opened] message in
            guard let self, let target, self.inputTarget === target, self.main === opened else {
                throw InputTargetError.unavailable
            }
            switch message {
            case let .targets(generation, displays):
                guard generation > self.inputRemoteTopology else { throw InputTargetError.protocolViolation }
                if self.coordinator?.controlSession === self {
                    self.coordinator?.endInputControl()
                    self.coordinator?.inputError = DevicesModel.screenLayoutChangedMessage
                }
                self.inputRemoteTopology = generation
                self.inputRemoteDisplays = displays
                self.resetScreenLayoutOffer()
                DFLog.info("input", "\(self.logTag) received topology displays=\(displays.count)")
                self.restoringScreenLayout = true
                if let saved = self.runtime?.preferences.screenLayouts[self.peer.deviceID.fingerprint] {
                    if displays.contains(where: { $0.id == saved.remoteDisplayID }) {
                        self.inputRemoteDisplayID = saved.remoteDisplayID
                    } else {
                        self.inputRemoteDisplayID = displays.first?.id ?? ""
                    }
                    self.remoteScreenSide = saved.side
                } else {
                    self.inputRemoteDisplayID = displays.first?.id ?? ""
                }
                self.restoringScreenLayout = false
                self.coordinator?.remoteTopologyChanged(self)
            case let .layoutSync(revision, payload):
                self.coordinator?.receiveRemoteScreenLayout(payload, revision: revision, from: self)
            case let .layoutPreview(topology, payload):
                guard let model = self.coordinator, model.inputTopologyGeneration == topology else { return }
                model.layoutPreview.receive(payload, from: self, in: model)
            case let .displayWallpaper(displayID, jpeg):
                if jpeg.isEmpty {
                    self.inputRemoteWallpapers.removeValue(forKey: displayID)
                } else if let image = NSImage(data: jpeg) {
                    self.inputRemoteWallpapers[displayID] = image
                }
            case .requestWallpapers:
                if let displays = self.coordinator?.inputLocalDisplays, !displays.isEmpty, let opened = self.main {
                    self.announceLocalWallpapers(displays, on: opened, forceRefresh: true)
                }
            case .controllerPresence, .controllerSelection, .forgetControllerEnvironment:
                self.coordinator?.receiveInputEnvironment(message, from: self)
            case .request:
                self.coordinator?.gameMonitor?.refresh()
                try target.receiveLease(message)
            case .renew, .release:
                try target.receiveLease(message)
            default:
                try self.inputSource?.receive(message)
            }
        }
        opened.onInputEnvelope = { [weak target] in
            guard let target else { throw InputTargetError.unavailable }
            try target.receive($0)
        }
        target.onInputLeasePrepared = { [weak self, weak target] lease in
            guard let self, let target, self.inputTarget === target else { return false }
            guard let drag = self.fileDragTarget else { return true }
            let ready = await drag.prepare(for: lease)
            return ready && self.inputTarget === target && self.fileDragTarget === drag
        }
        target.admitInputEntry = { [weak self, weak target] lease, dragAnchor in
            guard let self, self.inputTarget === target else { return false }
            return self.fileDragTarget?.admitEntry(lease: lease, dragAnchor: dragAnchor) ?? (dragAnchor == nil)
        }
        target.onDragWillRelease = { [weak self, weak target] leaseID in
            guard let self, let target, self.inputTarget === target else { return }
            self.fileDragTarget?.willRelease(leaseID: leaseID)
        }
        target.onChanged = { [weak self, weak target] in
            guard let self, let target, self.inputTarget === target else { return }
            self.inputReceiving = target.allowed
            if target.lease == nil { self.fileDragTarget?.leaseEnded() }
            if let failure = target.failure {
                self.coordinator?.recordDiagnostic(failure)
                self.inputError = "本机输入执行未能完成，连接已关闭。请检查辅助功能权限后重试。"
            }
            self.coordinator?.inputTargetChanged(self)
            self.stateChanged()
        }
        announceInputDisplays(displays, topology: coordinator.inputTopologyGeneration, on: opened)
        if !opened.wallpaperPullAvailable {
            announceLocalWallpapers(displays, on: opened)
        }
        coordinator.sendCurrentInputEnvironment(to: self)
    }

    var screenLayoutSyncAvailable: Bool { main?.screenLayoutSyncAvailable == true }
    var layoutPreviewAvailable: Bool { main?.layoutPreviewAvailable == true && inputRemoteTopology > 0 }
    var wallpaperPullAvailable: Bool { main?.wallpaperPullAvailable == true }
    var inputEnvironmentAvailable: Bool { main?.inputEnvironmentAvailable == true }

    // A physical handoff can dispatch selection, presence and a lease in the same
    // event. Serialize those announcements before the lease or file-drag preflight.
    private(set) var inputEnvironmentDelivery: Task<Void, Never>?

    func sendInputEnvironment(_ message: InputLeaseWireMessage) {
        guard let opened = main, opened.isActive, opened.inputEnvironmentAvailable else { return }
        let previous = inputEnvironmentDelivery
        inputEnvironmentDelivery = Task { [weak self, weak opened] in
            await previous?.value
            guard let self, let opened, self.main === opened, opened.isActive else { return }
            let outgoing: InputLeaseWireMessage
            if self.coordinator?.inputSharingPaused == true,
               case let .controllerPresence(isController, ssid, preferred, claimed, _) = message {
                outgoing = .controllerPresence(isController: isController, ssid: ssid, preferredController: preferred,
                                               claimedAtMs: claimed, receiverPaused: true)
            } else {
                outgoing = message
            }
            try? await opened.sendInputLease(outgoing) {
                self.main === opened && opened.isActive
            }
        }
    }

    // End and update frames share the same ordered sender. Don't replay a
    // preview after reconnect or let a slow peer accumulate drag samples.
    private var previewDelivery: Task<Void, Never>?
    private var pendingPreview: (scene: InputSceneKey, topology: UInt64, data: Data)?

    func sendLayoutPreview(_ data: Data, scene: InputSceneKey) {
        guard layoutPreviewAvailable, let opened = main else { return }
        pendingPreview = (scene, inputRemoteTopology, data)
        guard previewDelivery == nil else { return }
        previewDelivery = Task { [weak self, weak opened] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.previewDelivery = nil } }
            guard let opened, self.main === opened else { return }
            while let next = self.pendingPreview, !Task.isCancelled {
                self.pendingPreview = nil
                let frame = InputLeaseWireMessage.layoutPreview(topologyGeneration: next.topology, payload: next.data)
                // A click or the last sample before release may have no further
                // updates. Give it a short retry window, yielding to any newer frame.
                for attempt in 0...3 {
                    guard self.pendingPreview == nil, !Task.isCancelled else { break }
                    do {
                        try await opened.sendInputLease(frame) {
                            guard self.main === opened, opened.layoutPreviewAvailable,
                                  self.inputRemoteTopology == next.topology else { return false }
                            return next.data.isEmpty || (self.coordinator?.currentInputSceneKey == next.scene &&
                                self.coordinator?.canSendLayoutPreview(to: self) == true)
                        }
                        break
                    } catch ControlProtocolError.backpressure where attempt < 3 {
                        try? await Task.sleep(for: .milliseconds(50))
                    } catch {
                        break
                    }
                }
            }
        }
    }

    // Keep only the newest geometry while a lease, topology refresh or local edit is in flight.
    var pendingScreenLayout: (scene: InputSceneKey, layout: ScreenLayout)?
    // An actual input grant, scoped to this connection and desk, can resolve
    // an ambiguous membership list from before local removals were tracked.
    var receivedInputScene: InputSceneKey?
    private var offeredScreenLayout: (scene: InputSceneKey, layout: ScreenLayout)?
    private var firstLayoutRetry: (scene: InputSceneKey, after: UInt64)?
    private var answeredScreenLayout: (scene: InputSceneKey, revision: UInt64)?

    func resetScreenLayoutOffer() {
        offeredScreenLayout = nil
        firstLayoutRetry = nil
        answeredScreenLayout = nil
    }

    // A previous send may have arrived while sharing was paused on the other end.
    func allowScreenLayoutReply(scene: InputSceneKey, revision: UInt64) {
        guard offeredScreenLayout?.scene == scene, offeredScreenLayout?.layout.revision == revision,
              answeredScreenLayout?.scene != scene || answeredScreenLayout?.revision != revision else { return }
        answeredScreenLayout = (scene, revision)
        offeredScreenLayout = nil
    }

    func sendScreenLayout(_ layout: ScreenLayout, scene: InputSceneKey, alreadyReceived: Bool = false) {
        // A wired Mac may still be adopting the sender's Wi-Fi scene when the
        // first announcement arrives. Retry just once after its debounce window.
        let now = NativePairingClock.milliseconds
        if firstLayoutRetry?.scene != scene {
            firstLayoutRetry = (scene, now + InputSharingEnvironmentRules.ssidDebounceMs * 2 + 1_000)
        }
        if alreadyReceived {
            offeredScreenLayout = (scene, layout)
            firstLayoutRetry = (scene, .max)
            return
        }
        let retry = now >= (firstLayoutRetry?.after ?? .max)
        guard let opened = main, opened.isActive, opened.screenLayoutSyncAvailable,
              retry || offeredScreenLayout?.scene != scene || offeredScreenLayout?.layout != layout,
              let payload = try? ScreenLayoutStore.encode(layout),
              payload.count <= InputLeaseWireMessage.maximumLayoutPayloadBytes else { return }
        if retry { firstLayoutRetry = (scene, .max) }
        offeredScreenLayout = (scene, layout)
        let presence = inputEnvironmentDelivery
        Task { [weak self, weak opened] in
            await presence?.value
            guard let self, let opened, self.main === opened, opened.isActive else { return }
            do {
                try await opened.sendInputLease(.layoutSync(revision: layout.revision, payload: payload)) {
                    self.main === opened && opened.isActive && self.offeredScreenLayout?.scene == scene &&
                        self.offeredScreenLayout?.layout == layout && self.coordinator?.currentInputSceneKey == scene &&
                        self.coordinator?.canSendScreenLayout(to: self) == true
                }
            } catch {
                // A full control queue can retry the current revision on the next environment tick.
                if self.main === opened, self.offeredScreenLayout?.scene == scene, self.offeredScreenLayout?.layout == layout {
                    self.offeredScreenLayout = nil
                }
            }
        }
    }

    func requestRemoteWallpapers() {
        guard let opened = main, opened.isActive, opened.wallpaperPullAvailable else { return }
        Task { [weak self, weak opened] in
            guard let self, let opened, self.main === opened, opened.isActive else { return }
            try? await opened.sendInputLease(.requestWallpapers) {
                self.main === opened && opened.isActive
            }
        }
    }

    func reannounceWallpapers() {
        guard let main, let coordinator else { return }
        announceLocalWallpapers(coordinator.inputLocalDisplays, on: main)
    }

    func announceLocalWallpapers(_ displays: [InputDisplayDescriptor], on opened: NativeMainNode, forceRefresh: Bool = false) {
        guard opened.isActive, opened.screenLayoutSyncAvailable, !displays.isEmpty else { return }
        wallpaperAnnounceTask?.cancel()
        wallpaperAnnounceTask = Task { [weak self, weak opened] in
            if forceRefresh || displays.contains(where: { ScreenWallpaper.shared.previews[$0.id] == nil }) {
                await ScreenWallpaper.shared.refresh()
            }
            var missingDisplays: [InputDisplayDescriptor] = []
            for display in displays {
                guard !Task.isCancelled, let self, let opened, self.main === opened, opened.isActive else { return }
                guard let jpeg = ScreenWallpaper.shared.previews[display.id]?.jpeg else {
                    missingDisplays.append(display)
                    continue
                }
                await self.sendWallpaperWithBackpressureRetry(displayID: display.id, jpeg: jpeg, on: opened)
            }
            // Retry once after a short delay if any display missed transiently (e.g. just woke/unlocked).
            guard !missingDisplays.isEmpty, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            await ScreenWallpaper.shared.refresh()
            for display in missingDisplays {
                guard !Task.isCancelled, let self, let opened, self.main === opened, opened.isActive else { return }
                guard let jpeg = ScreenWallpaper.shared.previews[display.id]?.jpeg else { continue }
                await self.sendWallpaperWithBackpressureRetry(displayID: display.id, jpeg: jpeg, on: opened)
            }
        }
    }

    private func sendWallpaperWithBackpressureRetry(displayID: String, jpeg: Data, on opened: NativeMainNode) async {
        let delaysMs: [UInt64] = [200, 500, 1_000]
        for attempt in 0...delaysMs.count {
            guard !Task.isCancelled, self.main === opened, opened.isActive else { return }
            do {
                try await opened.sendInputLease(.displayWallpaper(displayID: displayID, jpeg: jpeg)) {
                    self.main === opened && opened.isActive
                }
                return
            } catch ControlProtocolError.backpressure {
                guard attempt < delaysMs.count else { return }
                try? await Task.sleep(for: .milliseconds(delaysMs[attempt]))
            } catch {
                return
            }
        }
    }

    private func displaySinks(for displays: [InputDisplayDescriptor]) -> [String: InputSinkFactory] {
        let mouseContext = mouseProfiles?.context
        return Dictionary(uniqueKeysWithValues: displays.map { display -> (String, InputSinkFactory) in
            let bounds = display.bounds
            return (display.id, {
                let sink = try MacCGEventSink(
                    bounds: CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height),
                    initialLocation: CGPoint(x: bounds.center.x, y: bounds.center.y),
                    displayID: CGDirectDisplayID(display.id)
                )
                if let mouseContext { return MouseIntentBatchSink(sink: sink, context: mouseContext) }
                return sink
            })
        })
    }

    private func announceInputDisplays(_ displays: [InputDisplayDescriptor], topology: UInt64, on opened: NativeMainNode) {
        Task { [weak self, weak opened] in
            guard let self, let opened, self.main === opened else { return }
            do {
                try await opened.sendInputLease(.targets(topologyGeneration: topology, displays: displays)) {
                    self.coordinator?.inputTopologyGeneration == topology
                }
            } catch {
                if self.main === opened, opened.isActive, self.coordinator?.inputTopologyGeneration == topology {
                    self.recordInput(error)
                    opened.close(reason: "input-topology-failed")
                }
            }
        }
    }

    func prepareControlSource() throws -> NativeInputController {
        if let source = inputSource, !source.isStopped { return source }
        guard let main, main.isActive else { throw InputControllerError.unavailable }
        let source = try NativeInputController(main: main)
        let profiles = mouseProfiles
        source.admitMouseIntent = { [weak profiles] event in
            guard let profiles else { throw MouseProfileError.notAcknowledged }
            try profiles.admitOutgoing(event)
        }
        source.onChanged = { [weak self, weak source] in
            guard let self, let source, self.inputSource === source else { return }
            self.coordinator?.controlSourceChanged(self, source: source)
        }
        inputSource = source
        return source
    }

    func reportAudio(_ message: String) {
        audioError = message
    }

    func reportMainError(_ message: String) {
        mainError = message
        stateChanged()
    }

    func refreshInputTopology() async {
        guard !stopping, let main, main.isActive, let coordinator else { return }
        do {
            if let inputTarget {
                let displays = coordinator.inputLocalDisplays
                let revision = coordinator.inputTopologyGeneration
                try inputTarget.updateDisplays(displaySinks(for: displays), topologyGeneration: revision)
                if !displays.isEmpty {
                    announceInputDisplays(displays, topology: revision, on: main)
                    if !main.wallpaperPullAvailable {
                        announceLocalWallpapers(displays, on: main)
                    }
                }
            } else {
                try attachInput(to: main)
            }
        } catch {
            recordInput(error)
        }
    }

    func setInputTargetAllowed(_ allowed: Bool) throws {
        try inputTarget?.setAllowed(allowed, revocation: coordinator?.gameActive == true ? .leave : .permissionRevoked)
    }

    func revokeInputTarget() {
        try? inputTarget?.setAllowed(false)
    }
    var inputReleasePending: Bool { inputTarget?.hasPendingRelease == true }
    var canYieldToLocalInput: Bool { inputTarget?.canYieldToLocalInput == true }
    var inputLeaseActive: Bool { inputTarget?.lease != nil }
    func waitForInputRelease() async {
        try? await inputTarget?.waitForRelease()
        await inputCleanup?.value
    }

    func checkInputDeniedWithoutCapture() async throws -> Bool {
        guard let target = inputTarget, let display = inputRemoteDisplays.first else {
            throw InputControllerError.unavailable
        }
        _ = target
        let source = try prepareControlSource()
        defer {
            if source.phase == .idle {
                if inputSource === source { inputSource = nil }
            } else {
                source.stop()
                if inputSource === source { inputSource = nil }
            }
        }
        try await source.request(
            displayID: display.id,
            topologyGeneration: inputRemoteTopology,
            bounds: display.bounds
        )
        let timeout = ContinuousClock.now.advanced(by: .seconds(2))
        while source.phase == .requesting, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        return source.phase == .idle && source.denial == .permissionDenied
            && coordinator?.inputCaptureActive == false
    }

    private func stopBusinessOwners(keepingInput: Bool = false) {
        deferredNetworkMembership = nil
        linkTrend.disconnect()
        systemSound.disconnect()
        lastSentNetworkMembership = nil
        RemoteWindowManager.shared.closeWindows(for: id)
        remoteComputer?.disconnect(); remoteComputer = nil
        routeReevaluationTask?.cancel(); routeReevaluationTask = nil
        routeProbeTask?.cancel(); routeProbeTask = nil
        routeProbeServer?.stop(); routeProbeServer = nil
        peerRouteAdvertisement = nil
        probedRoutes = []
        probingRoutes = false
        stopUpdateConnection()
        stopAudioConnection()
        clipboardCollectionSync?.close(); clipboardCollectionSync = nil
        stopWorkflows()
        mouseForeground?.close(); mouseForeground = nil
        coordinator?.detachMouseProfiles(self)
        mouseProfiles?.close(); mouseProfiles = nil
        stopClipboard()
        if !keepingInput { stopInputOwners() }
    }

    private func stopInputOwners() {
        coordinator?.layoutPreview.disconnected(self)
        previewDelivery?.cancel()
        previewDelivery = nil
        pendingPreview = nil
        wallpaperAnnounceTask?.cancel()
        wallpaperAnnounceTask = nil
        let source = inputSource; inputSource = nil
        source?.stop()
        let target = inputTarget; inputTarget = nil
        target?.stop()
        let previous = inputCleanup
        if let target {
            inputCleanup = Task {
                await previous?.value
                await target.close()
            }
        }
        inputReceiving = false
        inputRemoteDisplays = []
        inputRemoteWallpapers = [:]
        inputRemoteTopology = 0
        pendingScreenLayout = nil
        receivedInputScene = nil
        resetScreenLayoutOffer()
    }

    private func persistScreenLayout() {
        guard !restoringScreenLayout, !inputRemoteDisplayID.isEmpty else { return }
        coordinator?.persistLegacyScreenLayout(self)
    }

    private func recordInput(_ error: any Error) {
        coordinator?.recordDiagnostic(error)
        inputError = DevicesModel.inputFailureMessage(error)
    }

    private func recordMain(_ value: String) {
        DFLog.warning("peer", "\(logTag) main session failure: \(value)")
        coordinator?.recordDiagnostic(value)
        if value.contains("network-path-changed") || value.contains("network-unavailable") {
            mainError = "网络路径已变化或不可用，旧会话已关闭，控制和传输已停止。"
        } else if value.contains("trust") || value.contains("incomplete") {
            mainError = "本机配对记录已变化，连接已关闭。请在两端核对记录，需要时重新配对。"
        } else {
            mainError = "连接未能保持。请确认对端正在等待连接，然后重新连接、更改地址或重新发现。"
        }
    }

    /// Non-reversible short peer tag used in logs instead of the fingerprint.
    var logTag: String { "peer#" + DFLog.tag(id.spkiSHA256) }

    private func logMainTransition(from old: MainConnectionSnapshot?, to new: MainConnectionSnapshot?) {
        guard old?.phase != new?.phase || old?.transport != new?.transport || old?.reason != new?.reason else { return }
        if new?.phase == .active, old?.phase != .active {
            loggedMainActiveSince = NativePairingClock.milliseconds
        } else if new == nil || new?.phase == .prepared {
            loggedMainActiveSince = nil
        }
        guard let new else {
            if old != nil { DFLog.info("peer", "\(logTag) main session released") }
            return
        }
        var message = "\(logTag) main \(old?.phase.rawValue ?? "none")→\(new.phase.rawValue) transport=\(new.transport.rawValue)"
        if new.phase == .closed {
            let uptime = loggedMainActiveSince.map { NativePairingClock.milliseconds - $0 } ?? 0
            message += " uptimeMs=\(uptime) control=\(controlPhase.rawValue) receiving=\(inputLeaseActive) reconnectArmed=\(reconnectArmed)"
        }
        if let port = new.listeningPort { message += " port=\(port)" }
        if let reason = new.reason { message += " reason=\(reason)" }
        let level: DiagnosticLevel = new.phase == .closed && new.reason != nil ? .warning : .info
        DiagnosticLog.shared.log(level, "peer", message)
    }
}
