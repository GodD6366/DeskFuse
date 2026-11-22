import AppKit
import ApplicationServices
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network

struct PairingRequest: Identifiable {
    let contextID: Data
    let name: String
    var id: Data { contextID }
}

@MainActor
final class DevicesModel: ObservableObject {
    let mouseHardware = MouseHardwareModel()
    let mouseProfilesModel: MouseProfilesModel
    @Published private(set) var localFingerprint = ""
    @Published private(set) var peers: [TrustedPeer] = []
    @Published private(set) var discoveredDevices: [DiscoveredDevice] = []
    @Published private(set) var discovering = false
    @Published private(set) var discoveryError: String?
    private var discovery: NativeDiscovery?
    @Published private(set) var networkInterfaces: [NativeNetworkInterface] = []
    @Published private(set) var selectedNetworkInterface = ""
    private let interfaceInventory = NativeNetworkInterfaces()
    private var connectionEnvironment: NativeConnectionEnvironmentObserver?
    private var environmentCleanup: Task<Void, Never>?
    private var connectionBlocks: Set<NativeConnectionEnvironmentObserver.Block> = []
    @Published private(set) var snapshot: PairingSnapshot?
    @Published private(set) var port: UInt16?
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var error: String?
    @Published var host = ""
    @Published var remotePort = ""
    @Published private(set) var pairingRequest: PairingRequest?
    private var pairingRole: PairingRole?
    private var decidedPairingContext: Data?
    @Published private(set) var mainSnapshot: MainConnectionSnapshot?
    @Published var mainHost = ""
    @Published var mainRemotePort = ""
    @Published var mainTransport: MainTransportMode = .automatic
    @Published private(set) var mainError: String?
    @Published private(set) var automaticReconnect = false
    @Published private(set) var reconnecting = false
    @Published private(set) var recoveryMessage: String?
    private struct ReconnectPlan {
        let peer: TrustedPeer
        let accepting: Bool
        let bindHost: NWEndpoint.Host?
        let endpoint: NWEndpoint?
        let mode: MainTransportMode
        let interfaceBinding: NativeInterfaceBinding?
        var port: UInt16?
    }
    private var reconnectPlan: ReconnectPlan?
    private var reconnectArmed = false
    private var reconnectAttempts = 0
    private var reconnectGeneration = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectCleanup: Task<Void, Never>?
    private var mainReadyAt: UInt64?
    @Published private(set) var receiveClipboard = false
    @Published private(set) var transferItems: [IncomingTransfer] = []
    @Published private(set) var outgoingFiles: [TransferManifest] = []
    @Published private(set) var receiveFiles = false
    @Published private(set) var transferBusy = false
    @Published private(set) var transferError: String?
    @Published private(set) var transferStatus = ""
    private var transfer: TransferConnection?
    private var transferCleanup: Task<Void, Never>?
    @Published private(set) var clipboardItems: [IncomingClipboardItem] = []
    @Published private(set) var clipboardBusy = false
    @Published private(set) var automaticClipboardSync = false
    private var syncEpoch: UInt64 = 0
    private var automaticSendGeneration: Int?
    private var automaticSender: Task<Void, Never>?
    private struct AutomaticIncoming { let offer: UUID; let generation: Int; let epoch: UInt64 }
    private var automaticIncoming: AutomaticIncoming?
    private var automaticReceiver: Task<Void, Never>?
    @Published private(set) var clipboardStatus = ""
    @Published private(set) var clipboardError: String?
    @Published var inputLocalDisplayID = "" { didSet { persistScreenLayout() } }
    @Published var inputRemoteDisplayID = "" { didSet { persistScreenLayout() } }
    @Published private(set) var inputLocalDisplays: [InputDisplayDescriptor] = []
    @Published private(set) var inputRemoteDisplays: [InputDisplayDescriptor] = []
    @Published private(set) var inputReceiving = false
    @Published private(set) var screenCrossing = false
    @Published private(set) var usesArbitraryScreenLayout = false
    @Published var remoteScreenSide = ScreenSide.right { didSet { persistScreenLayout() } }
    private var restoringScreenLayout = false
    private var boundaryMonitor: Task<Void, Never>?
    private var boundaryPoint: InputAnchor?
    private var activeBoundary: ScreenBoundary?
    private var boundaryReturn: InputAnchor?
    private var boundaryCooldown: UInt64 = 0
    private var boundaryEnteredAt: UInt64 = 0
    private var routingLayout: ScreenLayout?
    private var activeLayoutDisplay: ScreenLayoutDisplayKey?
    private var layoutCaptureScale = InputAnchor(x: 1, y: 1)
    private var layoutController: ScreenLayoutWindowController?
    private var layoutLoad: Task<Void, Never>?
    @Published private(set) var inputPhase: InputControllerPhase = .idle
    @Published private(set) var inputStatus = ""
    @Published private(set) var inputError: String?
    private var inputTarget: NativeInputTarget?
    private var inputStackLease: NativeInputStackLease?
    private var mouseProfiles: MouseProfileConnection?
    private var mouseForeground: MouseForegroundObserver?
    private var workflowSync: WorkflowSyncConnection?
    @Published private(set) var workflowSyncStatus = ""
    private var remoteWorkflows: NativeWorkflowRemoteConnection?
    @Published private(set) var remoteWorkflowSnapshot: NativeWorkflowRemoteConnection.Snapshot?
    @Published var remoteWorkflowRuleID = ""
    @Published private(set) var remoteWorkflowBusy = false
    @Published private(set) var remoteWorkflowStatus = ""
    private var audio: NativeAudioConnection?
    private var audioOpening: Task<Void, Never>?
    private var audioCleanup: Task<Void, Never>?
    @Published private(set) var audioSnapshot: NativeAudioConnectionSnapshot?
    @Published private(set) var audioError: String?
    @Published private(set) var audioDevices: [NativeAudioInputDevice] = []
    @Published var audioDeviceUID = ""
    var audioAvailable: Bool { main?.audioAvailable == true }
    private var inputSource: NativeInputController?
    private var inputCapture: MacInputCapture?
    private var inputCleanup: Task<Void, Never>?
    private var inputMonitor: Task<Void, Never>?
    private var inputTopology: UInt64 = 1
    private var inputRemoteTopology: UInt64 = 0
    private var inputGeneration = 0
    private var startingInput = false
    private weak var runtime: AppRuntime?
    private var clipboard: ClipboardConnection?
    private var clipboardBulk: ClipboardBulkTransport?
    private var clipboardCleanup: Task<Void, Never>?
    let directory: URL
    private let ephemeral: Bool
    private var identity: NativeIdentity?
    private var node: NativePairingNode?
    private var loading: Task<Void, Never>?
    private var preparing: Task<NativePairingNode, any Error>?
    private var mainPreparing: Task<NativeMainNode, any Error>?
    private var main: NativeMainNode?
    private var mainGeneration = 0
    private var generation = 0
    private var stopping = false
    private var diagnosticError: String?
    var awaitingPeer: Bool { node != nil && snapshot?.phase == .pairingWindow }
    var hasAttempt: Bool { node != nil }
    var identityReady: Bool { identity != nil }
    var peerName: String { snapshot?.peerName ?? "Mac" }
    var localTrustCommitted: Bool { snapshot?.localTrustCommitted == true }
    var mainActive: Bool { main?.isActive == true }
    var hasMainAttempt: Bool { main != nil && main?.isStopped == false }
    var canReconnect: Bool { connectionBlocks.isEmpty && reconnectPlan != nil && !hasMainAttempt && !busy && !reconnecting }
    var mainStatus: String {
        if reconnecting, !mainActive { return "正在恢复连接（\(reconnectAttempts)/3）…" }
        return switch mainSnapshot?.phase {
        case .prepared: "正在准备连接…"
        case .waiting: "等待已配对设备连接"
        case .connecting: "正在连接已配对设备…"
        case .checkingTrust: "正在验证双方会话…"
        case .active: "已连接 · \(mainSnapshot?.transport == .quic ? "QUIC" : "TCP")"
        case .closed: "连接已断开"
        case nil: "尚未连接"
        }
    }

    init(directory: URL, ephemeral: Bool, runtime: AppRuntime? = nil) {
        mouseProfilesModel = MouseProfilesModel(directory: directory.appendingPathComponent("MouseProfiles", isDirectory: true))
        self.directory = directory; self.ephemeral = ephemeral; self.runtime = runtime
        selectedNetworkInterface = runtime?.preferences.networkInterfaceName ?? ""
        mouseHardware.acknowledgedProfile = { [weak self] in
            guard let self,
                  let connection = self.mouseProfiles,
                  !connection.isStopped,
                  let selected = self.mouseProfilesModel.selected,
                  connection.isAcknowledged(selected)
            else { return nil }
            return selected
        }
        mouseHardware.deliverIntent = { [weak self] event in
            guard let self else { throw InputControllerError.unavailable }
            try self.deliverMouseIntent(event)
        }
        mouseHardware.canDeliverIntents = { [weak self] in
            self?.inputCanDeliverMouseIntent == true
        }
    }
    var inputAvailable: Bool { mainActive && inputTarget != nil && inputSource?.isStopped == false }
    var inputCanDeliverMouseIntent: Bool {
        mainActive && inputTarget != nil && inputSource?.canCapture == true
    }
    var inputControlling: Bool { inputPhase == .controlling || inputPhase == .requesting || inputPhase == .granted || inputPhase == .releasing }
    var clipboardAvailable: Bool { mainActive && clipboard?.isStopped == false }
    @concurrent private static func loadIdentity(ephemeral: Bool) async throws -> sending NativeIdentity {
        try ephemeral ? NativeIdentity.ephemeral() : NativeIdentity.loadOrCreate(keychainTag: "cc.godd.deskfuse.v2.development.identity")
    }
    func start() async {
        guard !stopping else { return }
        observeConnectionEnvironment()
        interfaceInventory.onInterfaces = { [weak self] in self?.networkInterfaces = $0 }
        interfaceInventory.start()
        if let loading { await loading.value; return }
        guard identity == nil, !stopping else { return }
        busy = true
        loading = Task {
            defer { busy = false }
            do {
                let loaded = try await Self.loadIdentity(ephemeral: ephemeral)
                guard !stopping else { return }
                identity = loaded
                localFingerprint = loaded.deviceID.displayFingerprint
                peers = try await PeerTrustAdministration.list(directory: directory)
                inputLocalDisplays = try Self.localInputDisplays()
                if inputLocalDisplayID.isEmpty { inputLocalDisplayID = inputLocalDisplays.first?.id ?? "" }
            } catch { record(error) }
        }
        await loading?.value
        loading = nil
    }
    private func observeConnectionEnvironment() {
        guard connectionEnvironment == nil else { return }
        let observer = NativeConnectionEnvironmentObserver { [weak self] blocks in
            self?.connectionEnvironmentChanged(blocks)
        }
        connectionEnvironment = observer
        observer.start()
    }
    private func connectionEnvironmentChanged(_ blocks: Set<NativeConnectionEnvironmentObserver.Block>) {
        guard !stopping else { return }
        let wasBlocked = !connectionBlocks.isEmpty
        connectionBlocks = blocks
        if !blocks.isEmpty {
            cancelReconnect()
            generation += 1
            mainGeneration += 1
            // Retire business owners before closing the transport. Input stop
            // releases locally held keys; all new owners start without grants.
            stopInput()
            stopClipboard()
            let pairing = node
            pairing?.stop(reason: "environment:suspended")
            let previous = environmentCleanup
            environmentCleanup = Task { [weak self] in
                await previous?.value
                await pairing?.close()
                guard let self, self.node === pairing else { return }
                self.node = nil; self.snapshot = nil; self.port = nil
                self.pairingRequest = nil; self.pairingRole = nil
                self.decidedPairingContext = nil
            }
            main?.close(reason: "environment:suspended")
            recoveryMessage = "睡眠、锁屏或用户切换已关闭连接与控制。恢复后会建立新会话。"
        } else if wasBlocked {
            reconnectAttempts = 0
            recoveryMessage = automaticReconnect && reconnectArmed
                ? "环境已恢复，正在重新验证连接；接收和控制需要重新开启。"
                : "环境已恢复。请重新连接，并重新开启需要的接收或控制。"
            scheduleReconnect(reason: "transport:environment-resumed")
        }
    }
    func startDiscovery() async {
        await start()
        guard !stopping, let identity, discovery?.isRunning != true else { return }
        discovery?.stop(); discovery = nil
        let browser = NativeDiscovery(local: identity.deviceID); discovery = browser
        browser.onDevices = { [weak self, weak browser] devices in
            guard let self, self.discovery === browser else { return }; self.discoveredDevices = devices
        }
        browser.onFailure = { [weak self, weak browser] error in
            guard let self, self.discovery === browser else { return }
            self.diagnosticError = error
            self.discoveryError = "局域网发现暂不可用，请检查本地网络权限；也可以手动输入地址连接。"
            self.discovering = browser?.isRunning ?? false
        }
        discoveryError = nil; discovering = true; browser.start()
    }
    func stopDiscovery() {
        discovery?.stop(); discovery = nil; discovering = false; discoveredDevices = []
    }
    func selectNetworkInterface(_ name: String) {
        guard !busy, !hasAttempt, !hasMainAttempt, name != selectedNetworkInterface else { return }
        guard name.isEmpty || networkInterfaces.contains(where: { $0.name == name }) else { return }
        cancelReconnect(); reconnectArmed = false
        selectedNetworkInterface = name
        if let runtime {
            var next = runtime.preferences; next.networkInterfaceName = name.isEmpty ? nil : name
            runtime.updatePreferences(next)
        }
    }
    func connectDiscovered(_ device: DiscoveredDevice) async {
        guard !busy, !hasAttempt, !hasMainAttempt,
              let current = discoveredDevices.first(where: { $0.id == device.id }),
              current.advertisedIdentity == device.advertisedIdentity, current.purpose == device.purpose else { return }
        switch current.purpose {
        case .pairing:
            await begin(role: .initiator, bindHost: nil, duration: 120_000, endpoint: current.endpoint)
        case .main:
            guard let peer = peers.first(where: { $0.deviceID == current.advertisedIdentity }) else {
                discoveryError = "这台设备尚未配对，请先在对端开启配对。"; return
            }
            await beginMain(for: peer, accepting: false, bindHost: nil, endpoint: current.endpoint, mode: .tcp)
        }
    }
    func beginAccepting(bindHost: NWEndpoint.Host? = nil, duration: UInt64 = 120_000) async {
        await begin(role: .acceptor, bindHost: bindHost, duration: duration)
    }
    func beginConnecting() async {
        await begin(role: .initiator, bindHost: nil, duration: 120_000)
    }
    private func begin(role: PairingRole, bindHost: NWEndpoint.Host?, duration: UInt64, endpoint: NWEndpoint? = nil) async {
        await environmentCleanup?.value
        guard connectionBlocks.isEmpty else { error = "请解锁并恢复当前用户会话后再配对。"; return }
        guard !busy, !stopping, node == nil, !hasMainAttempt, let identity else { return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPort = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines))
        if role == .initiator, endpoint == nil {
            guard !address.isEmpty, address.utf8.count <= 253, !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
                  let targetPort, targetPort > 0 else { error = "请输入对端的主机地址和 1–65535 端口，不包含网址前缀。"; return }
        }
        busy = true; error = nil; diagnosticError = nil; pairingRequest = nil; decidedPairingContext = nil; pairingRole = role
        generation += 1
        let operation = generation
        defer { busy = false; preparing = nil }
        do {
            let binding = try interfaceInventory.binding(named: selectedNetworkInterface)
            let preparation = Task { try await NativePairingNode.open(identity: identity, role: role, directory: directory, bindHost: bindHost, duration: duration, localName: Self.localDeviceName(), interfaceBinding: binding) }
            preparing = preparation
            let opened = try await preparation.value
            guard operation == generation, !stopping else { await opened.close(); return }
            node = opened; snapshot = opened.snapshot
            status = role == .acceptor ? "正在开启配对窗口…" : "正在连接对端…"
            opened.onSnapshot = { [weak self, weak opened] value in
                guard let self, self.node === opened else { return }
                self.snapshot = value
                if value.phase == .closed || value.localVerified || value.localTrustCommitted { self.pairingRequest = nil }
                if self.pairingRole == .acceptor, value.phase == .peerObserved, value.peerConfirmed,
                   let context = value.contextID, let name = value.peerName, self.decidedPairingContext != context {
                    self.pairingRequest = PairingRequest(contextID: context, name: name)
                    NSApp.activate(ignoringOtherApps: true)
                }
                if value.phase != .pairingWindow { self.port = nil }
                if let failure = value.failure { self.recordPairing(failure) }
                else { self.error = nil }
                switch value.phase {
                case .pairingWindow: break
                case .peerObserved: self.status = role == .acceptor ? "收到配对请求，请选择允许或拒绝" : "等待对端允许配对"
                case .localVerified: self.status = role == .initiator ? "已发送请求，等待对端允许" : "已允许，正在保存配对"
                case .pendingPin, .pinnedReconnect: self.status = "正在完成双向配对…"
                case .locallyCommitted: self.status = "配对已保存在本机"
                case .closed:
                    self.status = opened?.stopReason == "expired" ? "配对窗口已到期" : "配对已结束"
                    self.port = nil
                }
            }
            opened.onLocalTrustCommitted = { [weak self, weak opened] record in
                guard let self, self.node === opened else { return }
                if !self.peers.contains(where: { $0.deviceID == record.deviceID }) { self.peers.append(record) }
                if role == .acceptor {
                    Task { [weak self, weak opened] in
                        guard let self, self.node === opened, let opened, !opened.isStopped else { return }
                        await self.beginMain(for: record, accepting: true, bindHost: bindHost, keepPairing: true, mode: .automatic)
                        guard self.node === opened, let port = self.mainSnapshot?.listeningPort else { return }
                        opened.announceMainListener(port: port)
                    }
                }
            }
            opened.onMainEndpoint = { [weak self, weak opened] host, port in
                guard let self, self.node === opened, let peer = self.peers.first(where: { $0.deviceID == opened?.snapshot.peer }) else { return }
                Task { [weak self, weak opened] in
                    guard let self, self.node === opened else { return }
                    await self.beginMain(for: peer, accepting: false, bindHost: nil, endpoint: .hostPort(host: host, port: NWEndpoint.Port(rawValue: port)!), keepPairing: true, mode: .automatic)
                }
            }
            if role == .acceptor {
                let listeningPort = try await opened.startAccepting()
                guard operation == generation, !stopping else { await opened.close(); return }
                port = listeningPort; status = "等待对端连接，配对窗口最多开放 2 分钟"
            } else if let endpoint { try opened.connect(endpoint: endpoint) }
            else if let targetPort { try opened.connect(host: NWEndpoint.Host(address), port: targetPort) }
            else { throw PairingError.invalidState }
        } catch {
            if operation == generation {
                record(error); node?.stop(); node = nil; port = nil
                if error is NetworkInterfaceError { self.error = "所选网络接口已不可用。请重新选择网卡或改为自动，再发起配对。" }
            }
        }
    }
    func approvePairing(_ request: PairingRequest) {
        guard let node, !node.isStopped, snapshot?.contextID == request.contextID,
              pairingRequest?.contextID == request.contextID, !localTrustCommitted else { return }
        decidedPairingContext = request.contextID; pairingRequest = nil
        node.approveLocally(contextID: request.contextID)
    }
    func rejectPairing(_ request: PairingRequest) {
        guard let node, !node.isStopped, snapshot?.contextID == request.contextID,
              pairingRequest?.contextID == request.contextID else { return }
        decidedPairingContext = request.contextID; pairingRequest = nil
        node.cancelLocally()
    }
    private static func localDeviceName() -> String {
        let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        var name = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 128 { name.removeLast() }
        return PairingMessage.validDeviceName(name) ? name : "Mac"
    }
    /// Closing the UI stops listeners synchronously before its asynchronous
    /// actor cleanup. A later begin waits for the same directory lease release.
    func stopPairing() async {
        generation += 1
        let old = node
        old?.stop(reason: "local-window-closed")
        await old?.close()
        if node === old { node = nil; snapshot = nil; port = nil; status = ""; pairingRequest = nil; pairingRole = nil; decidedPairingContext = nil; error = nil }
    }
    func cancelFromWindow() {
        mouseHardware.stop()
        stopDiscovery()
        interfaceInventory.stop()
        generation += 1; node?.stop(reason: "local-window-closed")
        if !mainActive { disconnectMain(reason: "waiting-window-closed") }
        Task { await stopPairing() }
    }
    func beginMainWaiting(for peer: TrustedPeer, bindHost: NWEndpoint.Host? = nil) async {
        await beginMain(for: peer, accepting: true, bindHost: bindHost)
    }
    func beginMainConnecting(to peer: TrustedPeer) async {
        await beginMain(for: peer, accepting: false, bindHost: nil)
    }
    private func beginMain(for peer: TrustedPeer, accepting: Bool, bindHost: NWEndpoint.Host?, endpoint: NWEndpoint? = nil, keepPairing: Bool = false, mode: MainTransportMode? = nil, listenPort: UInt16? = nil, isRecovery: Bool = false, interfaceBinding: NativeInterfaceBinding? = nil) async {
        await environmentCleanup?.value
        guard connectionBlocks.isEmpty else { mainError = "请解锁并恢复当前用户会话后再连接。"; return }
        guard !busy, !stopping, !hasMainAttempt, let identity else { return }
        let address = mainHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(mainRemotePort.trimmingCharacters(in: .whitespacesAndNewlines))
        if !accepting, endpoint == nil {
            guard !address.isEmpty, address.utf8.count <= 253, !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
                  let port, port > 0 else { mainError = "请输入对端的主机地址和等待连接端口，不包含网址前缀。"; return }
        }
        if !isRecovery { cancelReconnect(); reconnectAttempts = 0; reconnectArmed = automaticReconnect; recoveryMessage = nil }
        busy = true; mainError = nil
        mainGeneration += 1
        let operation = mainGeneration
        defer { busy = false; mainPreparing = nil }
        if !keepPairing { await stopPairing() }
        await automaticSender?.value; await automaticReceiver?.value
        automaticSender = nil; automaticReceiver = nil
        await clipboardCleanup?.value
        await transferCleanup?.value
        await inputCleanup?.value
        await audioCleanup?.value
        guard operation == mainGeneration, !stopping else { return }
        do {
            let binding = try isRecovery ? interfaceBinding : interfaceInventory.binding(named: selectedNetworkInterface)
            try binding?.validate()
            let exchange = try await runtime?.session?.clipboardExchange(local: identity.deviceID, peer: peer.deviceID)
            guard operation == mainGeneration, !stopping else { await exchange?.close(); return }
            var capabilities: ControlCapabilities = exchange == nil ? [.heartbeat] : [.heartbeat, .clipboard, .input, .bulk, .transfer, .inputReceipts, .mouseProfiles]
            if runtime?.workflows != nil { capabilities.insert([.workflows, .workflowRemote]) }
            capabilities.insert(.audio)
            let options = ControlSessionOptions(capabilities: capabilities, receiveMaximum: 2 * 1024 * 1024)
            let selectedMode = mode ?? mainTransport
            let preparation = Task { try await NativeMainNode.open(identity: identity, peer: peer.deviceID, directory: directory, options: options, transport: selectedMode == .tcp ? .tcp : .quic, tcpFallback: selectedMode == .automatic, interfaceBinding: binding) }
            mainPreparing = preparation
            let opened = try await preparation.value
            guard operation == mainGeneration, !stopping else { opened.close(); return }
            main = opened; mainSnapshot = opened.snapshot
            let destination = endpoint ?? port.flatMap { NWEndpoint.Port(rawValue: $0) }.map { NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: $0) }
            reconnectPlan = ReconnectPlan(peer: peer, accepting: accepting, bindHost: bindHost, endpoint: accepting ? nil : destination, mode: selectedMode, interfaceBinding: binding, port: listenPort)
            mainReadyAt = nil
            if let exchange { attachClipboard(exchange, to: opened, bindHost: bindHost) }
            opened.onSnapshot = { [weak self, weak opened] snapshot in
                guard let self, self.main === opened else { return }
                self.mainSnapshot = snapshot
                if let port = snapshot.listeningPort { self.reconnectPlan?.port = port }
                if snapshot.phase == .closed {
                    if let ready = self.mainReadyAt, NativePairingClock.milliseconds - ready >= 30_000 { self.reconnectAttempts = 0 }
                    self.mainReadyAt = nil
                    self.stopInput(); self.stopClipboard()
                    self.scheduleReconnect(reason: snapshot.reason ?? "")
                }
                if snapshot.phase == .active {
                    self.mainReadyAt = NativePairingClock.milliseconds
                    if isRecovery { self.recoveryMessage = "连接已恢复。请重新开启需要的接收或控制；文件可从保存进度继续。" }
                }
                if snapshot.phase == .active, self.node != nil { Task { [weak self] in await self?.stopPairing() } }
                if snapshot.phase == .active, self.runtime != nil, let opened {
                    do {
                        try self.attachInput(to: opened)
                        try self.attachWorkflowSync(to: opened)
                        self.attachRemoteWorkflows(to: opened)
                        self.attachAudio(to: opened)
                    } catch { self.recordInput(error); opened.close(reason: "business-setup-failed:\(error)") }
                }
                if let reason = snapshot.reason, snapshot.phase == .closed, !reason.hasPrefix("environment:"), !["local-disconnected", "waiting-window-closed", "local-unpaired", "app-exit"].contains(reason) {
                    self.recordMain(reason)
                }
            }
            if accepting {
                let port = try await opened.startAccepting(bindHost: bindHost, port: listenPort)
                if operation == mainGeneration { reconnectPlan?.port = port }
            }
            else if let endpoint { try opened.connect(endpoint: endpoint) }
            else if let port { try opened.connect(host: NWEndpoint.Host(address), port: port) }
            guard operation == mainGeneration, !stopping else { opened.close(); return }
        } catch {
            if operation == mainGeneration {
                if error as? PairingError == .incomplete || error is NetworkInterfaceError { reconnectArmed = false }
                main?.close(); recordMain(String(describing: error))
                if error is NetworkInterfaceError { mainError = "所选网络接口已不可用。请重新选择网卡或改为自动，再重新连接。" }
            }
        }
    }
    func disconnectMain(reason: String = "local-disconnected") {
        reconnectArmed = false; recoveryMessage = nil; cancelReconnect()
        mainGeneration += 1
        main?.close(reason: reason)
        stopInput(); stopClipboard()
    }
    func setAutomaticReconnect(_ enabled: Bool) {
        automaticReconnect = enabled; reconnectArmed = enabled
        if !enabled { cancelReconnect() }
        else if main?.isStopped == true { scheduleReconnect(reason: mainSnapshot?.reason ?? "") }
    }
    func reconnectMain() async {
        guard canReconnect, let plan = reconnectPlan else { return }
        cancelReconnect(); reconnectAttempts = 0; reconnectArmed = automaticReconnect
        do {
            let binding = try interfaceInventory.binding(named: selectedNetworkInterface)
            await beginMain(for: plan.peer, accepting: plan.accepting, bindHost: plan.bindHost, endpoint: plan.endpoint, mode: plan.mode, listenPort: plan.port, isRecovery: true, interfaceBinding: binding)
        } catch { recordMain(String(describing: error)); mainError = "所选网络接口已不可用。请重新选择网卡或改为自动，再重新连接。" }
    }
    private func cancelReconnect() {
        reconnectGeneration += 1; reconnecting = false
        if let task = reconnectTask {
            reconnectTask = nil; task.cancel()
            let previous = reconnectCleanup
            reconnectCleanup = Task { await previous?.value; await task.value }
        }
    }
    private func scheduleReconnect(reason: String) {
        guard connectionBlocks.isEmpty, automaticReconnect, reconnectArmed, !stopping, reconnectTask == nil, let plan = reconnectPlan,
              reason.hasPrefix("transport:"), !["malformed", "binding", "protocol", "identity", "unexpected", "unsupported", "trust"].contains(where: { reason.localizedCaseInsensitiveContains($0) }) else { return }
        guard reconnectAttempts < 3 else { recoveryMessage = "自动恢复已尝试三次。请检查网络和对端，再点击重新连接。"; return }
        reconnectAttempts += 1; reconnecting = true; reconnectGeneration += 1
        let token = reconnectGeneration, delay = 1 << (reconnectAttempts - 1)
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if token == self.reconnectGeneration {
                    self.reconnectTask = nil; self.reconnecting = false
                    if self.main?.isStopped == true { self.scheduleReconnect(reason: self.mainSnapshot?.reason ?? "") }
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
                await self.beginMain(for: plan.peer, accepting: plan.accepting, bindHost: plan.bindHost, endpoint: plan.endpoint, mode: plan.mode, listenPort: plan.port, isRecovery: true, interfaceBinding: plan.interfaceBinding)
            } catch { }
        }
    }
    func forget(_ peer: TrustedPeer) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if reconnectPlan?.peer.deviceID == peer.deviceID { reconnectPlan = nil }
        if mainSnapshot?.peer == peer.deviceID { disconnectMain(reason: "local-unpaired"); await clipboardCleanup?.value; await inputCleanup?.value; await audioCleanup?.value }
        await stopPairing()
        do { peers = try await PeerTrustAdministration.forgetLocally(peer.deviceID, directory: directory) }
        catch { record(error) }
    }
    func close() async {
        connectionEnvironment?.stop(); connectionEnvironment = nil
        connectionBlocks.removeAll()
        await mouseHardware.stopAndWait()
        stopDiscovery()
        interfaceInventory.stop()
        stopping = true; generation += 1; node?.stop()
        disconnectMain(reason: "app-exit")
        await loading?.value
        if let preparing, let opened = try? await preparing.value { await opened.close() }
        if let mainPreparing, let opened = try? await mainPreparing.value { opened.close(reason: "app-exit") }
        await stopPairing()
        await automaticSender?.value; await automaticReceiver?.value
        automaticSender = nil; automaticReceiver = nil
        await clipboardCleanup?.value
        await transferCleanup?.value
        await inputCleanup?.value
        await audioCleanup?.value
        await reconnectCleanup?.value
        await environmentCleanup?.value
        environmentCleanup = nil
        await mouseProfilesModel.close()
    }
    private func attachClipboard(_ exchange: ClipboardExchange, to opened: NativeMainNode, bindHost: NWEndpoint.Host?) {
        let bulk = ClipboardBulkTransport(main: opened, bindHost: bindHost)
        clipboardBulk = bulk
        if let library = runtime?.transfers {
            let files = TransferConnection(main: opened, bulk: bulk, library: library)
            transfer = files; receiveFiles = false; transferItems = []; transferError = nil; transferStatus = ""
            files.onUpdate = { [weak self, weak files] items in
                guard let self, self.transfer === files else { return }; self.transferItems = items
            }
            files.onOutgoing = { [weak self, weak files] manifests in
                guard let self, self.transfer === files else { return }; self.outgoingFiles = manifests
            }
            files.onError = { [weak self, weak files] error in
                guard let self, self.transfer === files else { return }
                self.diagnosticError = error
                self.transferError = error == TransferConnection.recovery(TransferError.insufficientDiskSpace) ? error : "文件传输未完成。已保存的进度会保留，请重试；仍失败时复制诊断并反馈。"
            }
        }
        let bridge = ClipboardConnection(exchange: exchange, sendBulk: { [weak bulk] message in
            guard let bulk else { throw BulkProtocolError.closed }
            try await bulk.send(message)
        }) { [weak opened] message in
            guard let opened else { throw ControlProtocolError.notReady }
            try await opened.sendClipboard(message)
        }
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
            self.diagnosticError = String(String(describing: failure).prefix(1024))
            self.clipboardError = "大对象传输中断，未完成的内容没有标为可用。请重新下载；主连接与键鼠控制仍可使用。"
        }
        clipboard = bridge; receiveClipboard = false; clipboardItems = []; clipboardStatus = ""; clipboardError = nil
        opened.onClipboard = { [weak bridge] message in
            guard let bridge else { throw ClipboardWireError.notAllowed }
            try bridge.receive(message)
        }
        bridge.onFailure = { [weak self, weak bridge] failure in
            guard let self, self.clipboard === bridge else { return }
            self.diagnosticError = String(String(describing: failure).prefix(1024))
            self.clipboardError = "剪贴板会话未能保持，连接已关闭。内容没有自动覆盖本机剪贴板；请重连后重试，仍失败时复制诊断并反馈。"
            self.disconnectMain(reason: "clipboard-failed")
        }
        runtime?.onLocalClipboardChange = { [weak self, weak bridge] generation in
            guard let self, self.clipboard === bridge, self.automaticClipboardSync else { return }
            self.syncEpoch += 1; self.automaticIncoming = nil
            self.automaticSendGeneration = generation
            self.startAutomaticSender()
        }
        bridge.onUpdate = { [weak self, weak bridge] items, effects in
            guard let self, self.clipboard === bridge else { return }
            self.clipboardItems = items
            if self.automaticClipboardSync, self.receiveClipboard, let runtime = self.runtime {
                // Receipt is emitted only for a newly accepted Offer. A later
                // download-complete effect must not resurrect an older candidate.
                for effect in effects {
                    if case let .send(.receipt(offerID, .accepted)) = effect,
                       effects.contains(where: { if case let .received(_, receivedID, _) = $0 { return receivedID == offerID }; return false }),
                       items.contains(where: { $0.offerID == offerID }) {
                        self.automaticIncoming = AutomaticIncoming(offer: offerID, generation: runtime.board.changeCount, epoch: self.syncEpoch)
                    }
                }
                self.startAutomaticReceiver()
            }
            for effect in effects {
                switch effect {
                case .received: self.runtime?.historyChanged()
                case let .receipt(_, status):
                    self.clipboardStatus = status == .accepted ? "对端已接收内容引用" : "对端未接收：\(Self.clipboardRecovery(status))"
                case let .failed(_, status): self.clipboardError = Self.clipboardRecovery(status)
                case .send, .sendBulk: break
                }
            }
        }
    }
    private func stopClipboard() {
        automaticClipboardSync = false; syncEpoch += 1
        automaticIncoming = nil; automaticSendGeneration = nil
        automaticSender?.cancel(); automaticReceiver?.cancel()
        runtime?.onLocalClipboardChange = nil
        if let files = transfer {
            transfer = nil; files.stop(); receiveFiles = false; transferItems = []; outgoingFiles = []
            let previous = transferCleanup
            transferCleanup = Task { await previous?.value; await files.close() }
        }
        clipboardBulk?.stop(); clipboardBulk = nil
        guard let bridge = clipboard else { return }
        clipboard = nil; bridge.stop(); receiveClipboard = false; clipboardItems = []
        let previous = clipboardCleanup
        clipboardCleanup = Task { await previous?.value; await bridge.close() }
    }
    var filesAvailable: Bool { mainActive && transfer?.isStopped == false }
    func setFileReceiving(_ allowed: Bool) {
        do { try transfer?.setReceiveAllowed(allowed); receiveFiles = transfer?.receiveAllowed ?? false }
        catch { recordFile(error) }
    }
    func chooseFiles() async {
        guard filesAvailable, !transferBusy, let files = transfer else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.allowsMultipleSelection = true; panel.prompt = "发送"
        guard await panel.begin() == .OK else { return }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        do {
            guard transfer === files else { throw TransferError.closed }
            try await files.share(panel.urls)
            if transfer === files { transferStatus = "文件快照已发送，等待对端下载" }
        } catch { recordFile(error) }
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
        guard !transferBusy, let runtime, let peer = mainSnapshot?.peer else { return }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        do { try await runtime.copyFiles(item.manifest, source: peer); transferStatus = "已复制本地文件，可粘贴到 Finder" }
        catch { recordFile(error) }
    }
    private func recordFile(_ error: any Error) {
        diagnosticError = String(String(describing: error).prefix(1024))
        if error as? TransferError == .insufficientDiskSpace { transferError = TransferConnection.recovery(error); return }
        transferError = (error as? AppActionError).map { if case .clipboardChanged = $0 { true } else { false } } == true ? "准备文件时剪贴板已改变，请重新复制。" : "文件未能准备完成。请重试；仍失败时复制诊断并反馈。"
    }
    func setAutomaticClipboardSync(_ enabled: Bool) async {
        syncEpoch += 1; automaticClipboardSync = false
        let operation = syncEpoch
        automaticIncoming = nil; automaticSendGeneration = nil
        if enabled {
            await setClipboardReceiving(true)
            guard receiveClipboard, clipboardAvailable, syncEpoch == operation else { return }
            automaticClipboardSync = true
            clipboardStatus = "自动同步已开启，下一次复制起生效"
        } else {
            try? await clipboard?.cancelDownload()
            clipboardStatus = "自动同步已关闭，仍可手动发送"
        }
    }
    private func startAutomaticSender() {
        guard automaticSender == nil else { return }
        automaticSender = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticSender = nil }
            while self.automaticClipboardSync, !Task.isCancelled, let generation = self.automaticSendGeneration,
                  let runtime = self.runtime, let bridge = self.clipboard, !bridge.isStopped {
                self.automaticSendGeneration = nil
                guard runtime.board.changeCount == generation else { continue }
                do {
                    let id = try await runtime.capture()
                    runtime.historyChanged()
                    guard self.automaticClipboardSync, self.clipboard === bridge,
                          runtime.board.changeCount == generation, !Task.isCancelled else { continue }
                    try await bridge.share(id)
                } catch {
                    // Unsupported/sensitive content is skipped without turning
                    // every system copy into an error notification.
                    if let capture = error as? ClipboardCaptureError,
                       [.empty,.sensitive,.ownPublication,.multipleItems,.fileTransferRequired,.unsupported,.changedDuringRead].contains(capture) { continue }
                    guard self.automaticClipboardSync, !Task.isCancelled else { return }
                    self.recordClipboard(error)
                }
            }
        }
    }
    private func startAutomaticReceiver() {
        guard automaticReceiver == nil, automaticIncoming != nil else { return }
        automaticReceiver = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticReceiver = nil }
            while self.automaticClipboardSync, !Task.isCancelled, let candidate = self.automaticIncoming,
                  let runtime = self.runtime, let bridge = self.clipboard, !bridge.isStopped {
                self.automaticIncoming = nil
                guard let item = self.clipboardItems.first(where: { $0.offerID == candidate.offer }), !item.expired else { continue }
                do {
                    if !item.locallyAvailable {
                        try await bridge.cancelDownload()
                        guard self.automaticClipboardSync, self.syncEpoch == candidate.epoch else { continue }
                        if item.requiresBulk {
                            guard let bulk = self.clipboardBulk else { throw ClipboardWireError.requiresBulk }
                            try await bulk.ensureActive()
                            guard self.syncEpoch == candidate.epoch, self.automaticClipboardSync else { continue }
                        }
                        try await bridge.prepare(item.offerID, usingBulk: item.requiresBulk)
                        // Allow large objects to complete under the input-aware
                        // Bulk rate limit, still bounded by the Offer lifetime.
                        let seconds = min(570, 15 + (item.byteCount + 262_143) / 262_144)
                        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
                        while !Task.isCancelled, self.clipboard === bridge, self.automaticClipboardSync,
                              self.syncEpoch == candidate.epoch, self.automaticIncoming == nil,
                              self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == false,
                              ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        if self.clipboard === bridge, self.syncEpoch == candidate.epoch,
                           self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == false {
                            try await bridge.cancelDownload(offerID: candidate.offer)
                            if self.automaticIncoming == nil, ContinuousClock.now >= deadline {
                                throw ClipboardWireError.expired
                            }
                        }
                    }
                    guard self.automaticClipboardSync, self.syncEpoch == candidate.epoch, self.automaticIncoming == nil,
                          self.clipboard === bridge, self.receiveClipboard, !Task.isCancelled,
                          self.clipboardItems.first(where: { $0.offerID == candidate.offer })?.locallyAvailable == true else { continue }
                    try await runtime.copy(item.historyID, expectedGeneration: candidate.generation) {
                        self.automaticClipboardSync && self.syncEpoch == candidate.epoch && self.automaticIncoming == nil && self.clipboard === bridge && self.receiveClipboard
                    }
                    self.clipboardStatus = "已自动同步到本机剪贴板"
                } catch {
                    if case AppActionError.clipboardChanged = error { continue }
                    guard self.automaticClipboardSync, !Task.isCancelled else { return }
                    self.recordClipboard(error)
                }
            }
        }
    }
    func setClipboardReceiving(_ enabled: Bool) async {
        if !enabled { automaticClipboardSync = false; syncEpoch += 1; automaticIncoming = nil; automaticSendGeneration = nil }
        guard clipboardAvailable, let bridge = clipboard else { return }
        do { try await bridge.setReceiveAllowed(enabled); if clipboard === bridge { receiveClipboard = bridge.receiveAllowed } }
        catch { recordClipboard(error) }
    }
    func sendCurrentClipboard() async {
        guard !clipboardBusy, clipboardAvailable, let bridge = clipboard, let runtime else { return }
        clipboardBusy = true; clipboardError = nil; clipboardStatus = ""
        defer { clipboardBusy = false }
        do {
            let id = try await runtime.captureForSharing()
            runtime.historyChanged()
            guard clipboard === bridge, clipboardAvailable else { throw ClipboardWireError.notAllowed }
            try await bridge.share(id)
            if clipboard === bridge, clipboardStatus.isEmpty { clipboardStatus = "内容引用已发送，等待对端确认" }
        } catch { recordClipboard(error) }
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
            } else { try await bridge.prepare(item.offerID) }
        }
        catch { recordClipboard(error) }
    }
    func copyClipboard(_ item: IncomingClipboardItem) async {
        guard !clipboardBusy, item.locallyAvailable, let runtime else { return }
        clipboardBusy = true; clipboardError = nil
        defer { clipboardBusy = false }
        do { try await runtime.copy(item.historyID); clipboardStatus = "已复制到本机剪贴板" }
        catch { recordClipboard(error) }
    }
    private func recordClipboard(_ value: any Error) {
        diagnosticError = String(String(describing: value).prefix(1024))
        if let wire = value as? ClipboardWireError {
            switch wire {
            case .requiresBulk: clipboardError = Self.clipboardRecovery(.requiresBulk)
            case .expired: clipboardError = Self.clipboardRecovery(.expired)
            case .notAllowed: clipboardError = "当前连接未允许接收，或连接已关闭。请先连接并在本机开启接收。"
            case .tooLarge: clipboardError = "本次连接的内容数量或排队预算已满。请重连后再发送。"
            default: clipboardError = "这份内容尚未准备完成。请重试；仍失败时复制诊断并反馈。"
            }
        } else if let action = value as? AppActionError, case .clipboardChanged = action {
            clipboardError = "准备内容时剪贴板发生变化，未覆盖新复制。请再按一次复制。"
        } else { clipboardError = HistoryPresentation.recovery(value) }
    }
    private static func clipboardRecovery(_ status: ClipboardWireStatus) -> String {
        switch status {
        case .accepted: "已接收引用"
        case .permissionDenied: "请在对端开启剪贴板接收，再重新发送。"
        case .requiresBulk: "本次连接未能使用大对象通道。请确认两端版本支持后重连，再重新发送。"
        case .expired: "对端保留期已到，请让对端重新发送。"
        case .unavailable, .failed: "对端内容不可用或下载超时。请让对端重新发送；仍失败时复制诊断并反馈。"
        }
    }
    private static func localInputDisplays() throws -> [InputDisplayDescriptor] {
        try NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(number.uint32Value), bounds = CGDisplayBounds(id)
            var name = screen.localizedName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined()
            while name.utf8.count > 128 { name.removeLast() }
            if name.isEmpty { name = "显示器" }
            return try InputDisplayDescriptor(id: String(id), name: name, bounds: .init(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        }
    }
    private func attachWorkflowSync(to opened: NativeMainNode) throws {
        guard workflowSync == nil, opened.workflowsAvailable, let session = runtime?.workflows else { return }
        let connection = try WorkflowSyncConnection(main: opened, export: { try await session.syncCatalog() }, merge: { try await session.mergeRemoteRecords($0) })
        workflowSync = connection
        workflowSyncStatus = "工作流：正在核对"
        connection.onChanged = { [weak self, weak connection] state in
            guard let self, self.workflowSync === connection else { return }
            switch state {
            case .checking: self.workflowSyncStatus = "工作流：正在核对"
            case .synchronizing: self.workflowSyncStatus = "工作流：正在同步"
            case .synchronized: self.workflowSyncStatus = "工作流：两端目录已确认一致"
            case .unavailable: self.workflowSyncStatus = "工作流：暂不可用，稍后重试"
            case let .failed(reason):
                self.workflowSyncStatus = "工作流同步未完成，请重连后重试"
                self.diagnosticError = reason
            case .closed: self.workflowSyncStatus = ""
            }
        }
    }
    /// Remote workflow trigger stays off until a person allows it for this
    /// connection. The grant is bound to the authenticated peer, session and
    /// generation, and is revoked when the connection closes.
    private func attachRemoteWorkflows(to opened: NativeMainNode) {
        guard remoteWorkflows == nil, opened.workflowRemoteAvailable else { return }
        guard let runtime else { return }
        do {
            let connection = try NativeWorkflowRemoteConnection(
                main: opened,
                resultsDirectory: runtime.directory.appendingPathComponent(
                    "Workflows/RemoteResults",
                    isDirectory: true
                ),
                controller: { [weak self] in self?.runtime?.automationController },
                manualRunActive: { [weak self] in
                    self?.runtime?.manualWorkflowRunActive ?? false
                }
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

    var remoteWorkflowAvailable: Bool { main?.workflowRemoteAvailable == true }
    var remoteWorkflowEnabled: Bool { remoteWorkflowSnapshot?.receivingEnabled == true }
    var remoteWorkflowRules: [WorkflowRemoteRuleDescriptor] {
        remoteWorkflowSnapshot?.remoteRules ?? []
    }
    var remoteWorkflowLocalRules: [WorkflowRemoteRuleDescriptor] {
        remoteWorkflowSnapshot?.localGrantedRules ?? []
    }
    var remoteWorkflowLocalResultFiles: [URL] {
        remoteWorkflowSnapshot?.localResultFiles ?? []
    }
    var remoteWorkflowResult: WorkflowRemoteResult? { remoteWorkflowSnapshot?.lastResult }

    private static func remoteWorkflowSenderStatus(
        _ state: NativeWorkflowRemoteSender.State
    ) -> String? {
        switch state {
        case .idle:
            return nil
        case .sending:
            return "已发送触发请求，等待对端确认。"
        case let .unknown(_, detail):
            return "对端未在 3 秒内确认准入：\(detail)。结果未知，不会自动重试。"
        case .accepted:
            return "对端已接受，正在执行。"
        case .cancelling:
            return "已请求取消，等待对端确认。"
        case .result:
            return "已收到对端结果。"
        case .cancelled:
            return "对端已取消这次运行。"
        case let .failed(_, code, detail):
            return "对端未执行：\(detail)（\(String(describing: code))）"
        case let .unavailable(message):
            return message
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
        guard let connection = remoteWorkflows, !remoteWorkflowBusy, !remoteWorkflowRuleID.isEmpty else {
            return
        }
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

    /// Sends the durable result files produced by a remote-triggered run on
    /// this Mac. This is an explicit transfer action; nothing is uploaded
    /// implicitly.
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

    private func stopRemoteWorkflows() {
        remoteWorkflows?.close()
        remoteWorkflows = nil
        remoteWorkflowSnapshot = nil
        remoteWorkflowRuleID = ""
        remoteWorkflowStatus = ""
        remoteWorkflowBusy = false
    }

    private func attachAudio(to opened: NativeMainNode) {
        guard audio == nil, audioOpening == nil, opened.audioAvailable else { return }
        audioOpening = Task { [weak self, weak opened] in
            guard let self, let opened else { return }
            defer { self.audioOpening = nil }
            do {
                let publisher = NativeVirtualMicrophonePublisher()
                let device = NativeAudioPlaybackDevice(open: { grant in
                    let endpoint = try NativeVirtualMicrophoneEndpoint(peer: grant.peer,
                        mainSessionID: grant.mainSession.mainSessionID, mainGeneration: grant.mainSession.generation,
                        audioSessionID: grant.audioSessionID)
                    try publisher.open(endpoint: endpoint, configuration: .init(channelCount: grant.parameters.channels))
                    return try NativeVirtualMicrophoneRenderSink(publisher: publisher, binding: endpoint,
                                                                 codecAvailability: OpusCodec.linkedAvailability)
                }, close: { publisher.close() })
                let connection = try await NativeAudioConnection.open(main: opened, playbackDevice: device,
                    inputDeviceUID: self.audioDeviceUID.isEmpty ? nil : self.audioDeviceUID)
                guard !Task.isCancelled, !self.stopping, self.main === opened, opened.isActive else {
                    await connection.close(); return
                }
                self.audio = connection; self.audioSnapshot = connection.snapshot; self.audioError = nil
                connection.onChanged = { [weak self, weak connection] state in
                    guard let self, self.audio === connection else { return }
                    self.audioSnapshot = state
                }
            } catch {
                if !Task.isCancelled, self.main === opened { self.audioError = "音频初始化失败：\(error)" }
            }
        }
    }
    func setAudioCaptureAllowed(_ value: Bool) { audio?.setCaptureAllowed(value) }
    func setAudioReceivingAllowed(_ value: Bool) { audio?.setReceivingAllowed(value) }
    func refreshAudioDevices() { audioDevices = NativeAudioCapture.inputDevices() }
    func selectAudioInput() { audio?.selectInputDevice(audioDeviceUID.isEmpty ? nil : audioDeviceUID) }
    func requestMicrophonePermission() async {
        _ = await NativeAudioCapture.requestMicrophonePermission()
        audioError = NativeAudioCapture.microphonePermission == .authorized ? nil : "麦克风权限未授予，请在系统设置中检查。"
    }
    func requestAudio(_ direction: AudioDirection) async {
        guard let audio else { audioError = "音频尚未就绪，请重新连接。"; return }
        do { try await audio.request(direction); audioError = nil }
        catch { audioError = "音频未启动：\(error)" }
    }
    func stopAudio(_ direction: AudioDirection) { audio?.stop(direction) }
    func setAudioMuted(_ value: Bool) async { await audio?.setMuted(value) }
    private func stopAudioConnection() {
        let opening = audioOpening; opening?.cancel()
        let owner = audio; audio = nil; audioSnapshot = nil; audioError = nil
        let prior = audioCleanup
        audioCleanup = Task {
            await prior?.value
            await opening?.value
            await owner?.close()
        }
    }
    private func attachInput(to opened: NativeMainNode) throws {
        guard inputTarget == nil, opened.isActive else { return }
        if opened.mouseProfilesAvailable {
            let profiles = try MouseProfileConnection(main: opened)
            profiles.onFailure = { [weak opened] _ in opened?.close(reason: "mouse-profile-sync-failed") }
            mouseProfiles = profiles
            mouseProfilesModel.attach(profiles)
            mouseForeground = MouseForegroundObserver(context: profiles.context)
        }
        let displays = try Self.localInputDisplays()
        guard let display = displays.first(where: { $0.id == inputLocalDisplayID }) ?? displays.first else { throw InputTargetError.unavailable }
        inputLocalDisplays = displays; inputLocalDisplayID = display.id
        inputTopology += 1
        guard displays.count <= 16 else { throw InputTargetError.capacity }
        var sinks: [String: InputSinkFactory] = [:]
        let mouseContext = mouseProfiles?.context
        for display in displays {
            let bounds = display.bounds
            sinks[display.id] = {
                let sink = try MacCGEventSink(bounds: CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height), initialLocation: CGPoint(x: bounds.center.x, y: bounds.center.y))
                if let mouseContext { return MouseIntentBatchSink(sink: sink, context: mouseContext) }
                return sink
            }
        }
        let target = try NativeInputTarget(main: opened, local: opened.localDeviceID, displaySinks: sinks, topologyGeneration: inputTopology)
        let source = try NativeInputController(main: opened)
        let profiles = mouseProfiles
        source.admitMouseIntent = { [weak profiles] event in
            guard let profiles else { throw MouseProfileError.notAcknowledged }
            try profiles.admitOutgoing(event)
        }
        target.onMouseIntent = { [weak profiles] event in
            guard let profiles else { throw ControlProtocolError.unsupportedCapability }
            if event.phase == .down, profiles.context.snapshot(for: event).profile == nil { try profiles.requestVersion(for: event) }
        }
        inputTarget = target; inputSource = source; inputReceiving = false; inputPhase = .idle; inputError = nil
        opened.onInputLease = { [weak self, weak target, weak source, weak opened] message in
            guard let self, self.main === opened, target === self.inputTarget, source === self.inputSource else { throw InputTargetError.unavailable }
            switch message {
            case let .targets(generation, displays):
                guard generation > self.inputRemoteTopology else { throw InputTargetError.protocolViolation }
                guard !self.inputControlling else { throw InputTargetError.protocolViolation }
                self.inputRemoteTopology = generation; self.inputRemoteDisplays = displays
                self.restoringScreenLayout = true
                if let peer = self.mainSnapshot?.peer, let saved = self.runtime?.preferences.screenLayouts[peer.fingerprint] {
                    if self.inputLocalDisplays.contains(where: { $0.id == saved.localDisplayID }) { self.inputLocalDisplayID = saved.localDisplayID }
                    self.remoteScreenSide = saved.side
                    self.inputRemoteDisplayID = displays.contains(where: { $0.id == saved.remoteDisplayID }) ? saved.remoteDisplayID : displays.first?.id ?? ""
                } else { self.inputRemoteDisplayID = displays.first?.id ?? "" }
                self.restoringScreenLayout = false
                self.loadScreenLayout()
            case .request:
                // Receiving permission is mutually exclusive with source mode.
                // A simultaneous peer request is denied by the bounded target
                // owner, instead of tearing down an otherwise healthy main.
                try target?.receiveLease(message)
            case .renew, .release:
                try target?.receiveLease(message)
            default: try source?.receive(message)
            }
        }
        opened.onInputEnvelope = { [weak target] in guard let target else { throw InputTargetError.unavailable }; try target.receive($0) }
        source.onChanged = { [weak self, weak source] in
            guard let self, self.inputSource === source, let source else { return }
            self.inputPhase = source.phase
            switch source.phase {
            case .releasing, .idle, .closed:
                self.mouseHardware.stopInputDiversion()
            case .requesting, .granted, .controlling:
                break
            }
            switch source.phase {
            case .requesting: self.inputStatus = "正在请求对端允许控制…"
            case .granted: self.inputStatus = "对端已授予控制，正在准备本机捕获…"
            case .releasing: self.inputStatus = "已停止捕获，正在等待对端释放确认"
            case .idle:
                if source.denial == nil { self.inputStatus = "已返回本机" }
                self.completeBoundaryReturn()
                self.boundaryCooldown = NativePairingClock.milliseconds + 750

            case .closed: self.inputStatus = "控制已停止"
            case .controlling: break
            }
            if let deadline = source.captureDeadline { self.inputCapture?.buffer.updateDeadline(deadline, now: NativePairingClock.milliseconds) }
            else { self.inputCapture?.stop() }
            if let failure = source.failure { self.diagnosticError = failure; self.inputError = "键鼠控制已停止。请检查连接和对端授权，再重新连接；仍失败时复制诊断并反馈。" }
            else if let denied = source.denial {
                self.inputError = denied == .permissionDenied ? "对端尚未允许控制。请先在对端开启接收，再重试。" : "对端当前无法授予控制。确认显示器仍可用，且没有其它控制会话后重试。"
            }
        }
        target.onChanged = { [weak self, weak target] in
            guard let self, self.inputTarget === target, let target else { return }
            self.inputReceiving = target.allowed
            if let failure = target.failure { self.diagnosticError = failure; self.inputError = "本机输入执行未能完成，连接已关闭。请检查辅助功能权限；仍失败时复制诊断并反馈。" }
        }
        let topology = inputTopology
        Task { [weak self, weak opened] in
            guard let self, let opened, self.main === opened else { return }
            do { try await opened.sendInputLease(.targets(topologyGeneration: topology, displays: displays)) }
            catch { if self.main === opened, opened.isActive { self.recordInput(error); opened.close(reason: "input-topology-failed") } }
        }
        startBoundaryMonitor()
        inputMonitor = Task { [weak self, weak opened] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.main === opened, opened?.isActive == true else { return }
                if (try? Self.localInputDisplays()) != displays {
                    self.inputError = "显示器布局发生变化，已停止控制。请确认布局后重新连接。"
                    self.disconnectMain(reason: "input-display-changed"); return
                }
                if self.inputReceiving, !CGPreflightPostEventAccess() {
                    try? self.inputTarget?.setAllowed(false)
                    self.inputError = "本机辅助功能权限不可用，已停止接收键鼠。请在系统设置恢复权限后重新开启。"
                }
            }
        }
    }
    private func persistScreenLayout() {
        guard !restoringScreenLayout, let peer = mainSnapshot?.peer, !inputLocalDisplayID.isEmpty, !inputRemoteDisplayID.isEmpty else { return }
        runtime?.saveScreenLayout(peer: peer, layout: PeerScreenLayout(localDisplayID: inputLocalDisplayID, remoteDisplayID: inputRemoteDisplayID, side: remoteScreenSide))
        if !inputControlling, !startingInput, activeLayoutDisplay == nil, activeBoundary == nil {
            loadScreenLayout()
        }
    }
    private var arbitraryLayoutStore: ScreenLayoutStore {
        NativeScreenLayout.store(directory: directory.appendingPathComponent("ScreenLayouts", isDirectory: true))
    }
    private func loadScreenLayout(present: Bool = false) {
        layoutLoad?.cancel()
        guard let opened = main, opened.isActive, let peer = mainSnapshot?.peer else { return }
        let topology = inputRemoteTopology
        let store = arbitraryLayoutStore
        layoutLoad = Task { [weak self, weak opened] in
            do {
                let saved = try await store.load()
                guard !Task.isCancelled, let self, let opened, self.main === opened,
                      self.inputRemoteTopology == topology else { return }
                let layout = try NativeScreenLayout.compose(
                    localDevice: opened.localDeviceID, localDisplays: self.inputLocalDisplays,
                    peerDevice: peer, peerDisplays: self.inputRemoteDisplays,
                    saved: saved, legacy: self.runtime?.preferences.screenLayouts[peer.fingerprint]
                )
                self.routingLayout = layout
                self.usesArbitraryScreenLayout = saved != nil
                if present {
                    self.setScreenCrossing(false)
                    let controller = ScreenLayoutWindowController(store: store, layout: layout)
                    controller.model.didSave = { [weak self, weak opened] saved in
                        guard let self, self.main === opened,
                              self.inputRemoteTopology == topology else { return }
                        self.routingLayout = saved
                        self.usesArbitraryScreenLayout = true
                        self.activeLayoutDisplay = nil
                        self.boundaryPoint = nil
                    }
                    self.layoutController?.close()
                    self.layoutController = controller
                    controller.present()
                }
            } catch {
                guard !Task.isCancelled, let self, self.main === opened else { return }
                self.routingLayout = nil
                self.setScreenCrossing(false)
                self.inputError = NativeScreenLayout.message(for: error)
            }
        }
    }
    func showScreenLayout() { loadScreenLayout(present: true) }
    private func unavailableLayoutDisplays(_ layout: ScreenLayout) -> Set<ScreenLayoutDisplayKey> {
        let available = Set(inputRemoteDisplays.map(\.id))
        return Set(layout.remoteDisplays.filter {
            $0.deviceFingerprint != mainSnapshot?.peer.fingerprint || !available.contains($0.key.displayID)
        }.map(\.key))
    }
    func setScreenCrossing(_ enabled: Bool) {
        if enabled {
            guard inputAvailable, !inputReceiving, !inputControlling,
                  AXIsProcessTrusted(), CGPreflightListenEventAccess(), !inputRemoteDisplays.isEmpty else {
                inputError = "请先连接、关闭本机接收控制，并允许辅助功能和输入监控，再开启跨屏。"; return
            }
        }
        if enabled {
            do { try reserveInputStack() } catch { recordInput(error); return }
        }
        screenCrossing = enabled; boundaryPoint = nil
        if !enabled, activeBoundary != nil || activeLayoutDisplay != nil { endInputControl() }
    }
    private func startBoundaryMonitor() {
        boundaryMonitor?.cancel()
        boundaryMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                guard self.screenCrossing, self.inputAvailable, !self.inputReceiving, !self.inputControlling, !self.startingInput,
                      NativePairingClock.milliseconds >= self.boundaryCooldown else { self.boundaryPoint = nil; continue }
                guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else {
                    self.screenCrossing = false; self.inputError = "输入权限已撤回，已关闭自动跨屏。"; continue
                }
                guard let location = CGEvent(source: nil)?.location,
                      let local = self.inputLocalDisplays.first(where: { $0.id == self.inputLocalDisplayID }),
                      let remote = self.inputRemoteDisplays.first(where: { $0.id == self.inputRemoteDisplayID }) else { continue }
                let current = InputAnchor(x: location.x, y: location.y), previous = self.boundaryPoint
                self.boundaryPoint = current
                if let layout = self.routingLayout {
                    guard let previous, let localDisplay = layout.localDisplay(containing: current),
                          case let .cross(crossing) = layout.decision(
                            active: localDisplay.key, previous: previous, current: current,
                            pointerIsClamped: true, unavailable: self.unavailableLayoutDisplays(layout)
                          ), crossing.intent == .enterRemote,
                          crossing.target.deviceFingerprint == self.mainSnapshot?.peer.fingerprint,
                          !MacHIDKeyMap.usageToVirtualKey.values.contains(where: { $0 != MacHIDKeyMap.capsLockVirtualKey && CGEventSource.keyState(.hidSystemState, key: $0) }),
                          !(0..<32).contains(where: { CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: UInt32($0))!) }) else { continue }
                    self.activeLayoutDisplay = crossing.target.key
                    self.layoutCaptureScale = InputAnchor(x: localDisplay.scaleX, y: localDisplay.scaleY)
                    self.inputRemoteDisplayID = crossing.target.key.displayID
                    self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                    await self.beginInputControl(entry: crossing.entry)
                    if !self.inputControlling { self.activeLayoutDisplay = nil }
                    continue
                }
                let boundary = ScreenBoundary(local: local.bounds, remote: remote.bounds, side: self.remoteScreenSide)
                let others = self.inputLocalDisplays.filter { $0.id != local.id }.map(\.bounds)
                guard let previous, boundary.shouldEnter(previous: previous, current: current, otherLocalDisplays: others) else { continue }
                // Initial crossing while a physical key/button is down would
                // split its release across machines. Wait for a clean entry.
                guard !MacHIDKeyMap.usageToVirtualKey.values.contains(where: { $0 != MacHIDKeyMap.capsLockVirtualKey && CGEventSource.keyState(.hidSystemState, key: $0) }),
                      !(0..<32).contains(where: { CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: UInt32($0))!) }) else { continue }
                self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
                await self.beginInputControl(entry: boundary.remoteEntry(from: current), boundary: boundary)
            }
        }
    }
    private func completeBoundaryReturn() {
        activeBoundary = nil
        activeLayoutDisplay = nil
        guard let point = boundaryReturn else { return }
        boundaryReturn = nil
        let operation = inputGeneration, capture = inputCapture
        Task { [weak self] in
            await capture?.close()
            guard let self, self.inputGeneration == operation, self.inputSource?.phase == .idle else { return }
            if self.inputCapture === capture { self.inputCapture = nil }
            guard AXIsProcessTrusted() else { return }
            if CGWarpMouseCursorPosition(CGPoint(x: point.x, y: point.y)) != .success { self.inputError = "已返回本机，但光标复位未完成。" }
        }
    }
    func setInputReceiving(_ allowed: Bool) {
        guard inputAvailable, !inputControlling, let target = inputTarget else { return }
        inputError = nil
        if allowed { screenCrossing = false; boundaryPoint = nil }
        if allowed, !CGPreflightPostEventAccess() { inputError = "请在系统设置的辅助功能中允许 DeskFuse Native Dev，再开启接收。"; return }
        do {
            if allowed { try reserveInputStack() }
            try target.setAllowed(allowed)
        } catch { recordInput(error) }
    }
    func beginInputControl(entry: InputAnchor? = nil, boundary: ScreenBoundary? = nil) async {
        guard !startingInput, inputAvailable, !inputReceiving, !inputControlling, let source = inputSource,
              let display = inputRemoteDisplays.first(where: { $0.id == inputRemoteDisplayID }) else { return }
        startingInput = true; inputError = nil
        inputGeneration += 1; let operation = inputGeneration
        defer { startingInput = false }
        do {
            guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else { throw MacCaptureError.permissionDenied }
            try reserveInputStack()
            try await source.request(displayID: display.id, topologyGeneration: inputRemoteTopology, bounds: display.bounds)
            let timeout = ContinuousClock.now.advanced(by: .seconds(2))
            while source.phase == .requesting, operation == inputGeneration, ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
            guard operation == inputGeneration, inputSource === source, source.phase == .granted else { return }
            try source.begin(anchor: entry ?? display.bounds.center)
            activeBoundary = boundary; boundaryEnteredAt = NativePairingClock.milliseconds
            guard let deadline = source.captureDeadline else { throw InputControllerError.expired }
            let capture = MacInputCapture(deadline: deadline) { [weak self] in
                Task { @MainActor in self?.drainInputCapture() }
            }
            if let old = inputCapture { old.stop(); await old.close() }
            inputCapture = capture
            try await capture.start()
            guard operation == inputGeneration, inputSource === source, source.canCapture else { await capture.close(); return }
            inputStatus = "正在控制对端 · 按 Control+Option+Command+Esc 返回本机"
        } catch {
            inputCapture?.stop(); source.release(); recordInput(error)
        }
    }
    func endInputControl() {
        mouseHardware.stopInputDiversion()
        inputGeneration += 1; inputCapture?.stop()
        if inputSource?.phase == .requesting { inputSource?.stop() } else { inputSource?.release() }
        inputStatus = "已停止捕获，正在等待对端释放确认"
    }
    private func drainInputCapture() {
        guard let capture = inputCapture, let source = inputSource else { return }
        let batch = capture.buffer.drain()
        if let reason = batch.stopped {
            if source.canCapture { source.release() }
            inputStatus = reason == .emergency ? "已返回本机" : "捕获已停止"
            if ![.localStop, .emergency].contains(reason) { inputError = "系统输入捕获已中断，已停止远端控制。检查输入监控、辅助功能或安全输入状态后重试。" }
            return
        }
        guard source.canCapture else { capture.stop(); return }
        do {
            for event in batch.events {
                switch event {
                case let .motion(totals):
                    let activeDisplay = activeLayoutDisplay.flatMap { routingLayout?.display($0) }
                    let dx = totals.dx * (activeDisplay.map { layoutCaptureScale.x / $0.scaleX } ?? 1)
                    let dy = totals.dy * (activeDisplay.map { layoutCaptureScale.y / $0.scaleY } ?? 1)
                    if let layout = routingLayout, let active = activeLayoutDisplay,
                       !source.hasHeldControls, NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       case let .cross(crossing) = layout.decision(
                        active: active, previous: source.currentAnchor,
                        current: InputAnchor(x: source.currentAnchor.x + dx, y: source.currentAnchor.y + dy),
                        pointerIsClamped: false, unavailable: unavailableLayoutDisplays(layout)
                       ) {
                        if crossing.intent == .returnLocal {
                            boundaryReturn = crossing.entry
                            endInputControl(); return
                        }
                        if crossing.intent == .switchRemote,
                           crossing.target.deviceFingerprint == mainSnapshot?.peer.fingerprint {
                            switchRemoteDisplay(crossing)
                            return
                        }
                    }
                    if let boundary = activeBoundary, !source.hasHeldControls,
                       NativePairingClock.milliseconds - boundaryEnteredAt >= 300,
                       boundary.shouldReturn(anchor: source.currentAnchor, dx: dx, dy: dy) {
                        boundaryReturn = boundary.localReturn(from: source.currentAnchor)
                        endInputControl(); return
                    }
                    try source.move(dx: dx, dy: dy, scrollX: totals.scrollX, scrollY: totals.scrollY)
                case let .semantic(event): try source.send(event)
                }
            }
        } catch { capture.stop(); source.stop(); recordInput(error) }
    }
    private func reserveInputStack() throws {
        if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
    }
    private func switchRemoteDisplay(_ crossing: ScreenLayoutCrossing) {
        endInputControl()
        let operation = inputGeneration
        Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while let self, self.inputGeneration == operation,
                  self.inputSource?.phase == .releasing, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
            guard let self, self.inputGeneration == operation, self.screenCrossing,
                  self.inputSource?.phase == .idle else { return }
            self.activeLayoutDisplay = crossing.target.key
            self.inputRemoteDisplayID = crossing.target.key.displayID
            await self.beginInputControl(entry: crossing.entry)
            if !self.inputControlling { self.activeLayoutDisplay = nil }
        }
    }
    private func stopInput() {
        mouseHardware.stopInputDiversion()
        stopAudioConnection()
        workflowSync?.close(); workflowSync = nil; workflowSyncStatus = ""
        stopRemoteWorkflows()
        mouseForeground?.close(); mouseForeground = nil
        mouseProfilesModel.attach(nil)
        mouseProfiles?.close(); mouseProfiles = nil
        inputGeneration += 1; inputMonitor?.cancel(); inputMonitor = nil
        boundaryMonitor?.cancel(); boundaryMonitor = nil; screenCrossing = false
        layoutLoad?.cancel(); layoutLoad = nil
        layoutController?.close(); layoutController = nil
        routingLayout = nil; activeLayoutDisplay = nil
        usesArbitraryScreenLayout = false
        activeBoundary = nil; boundaryReturn = nil; boundaryPoint = nil
        let capture = inputCapture, target = inputTarget, source = inputSource
        let stackLease = inputStackLease; inputStackLease = nil
        inputCapture = nil; inputTarget = nil; inputSource = nil
        capture?.stop(); target?.stop()
        source?.stop()
        inputReceiving = false; inputPhase = .idle; inputRemoteDisplays = []; inputRemoteTopology = 0
        let previous = inputCleanup
        inputCleanup = Task {
            await previous?.value; await capture?.close(); await target?.close()
            await mouseHardware.stopAndWait()
            // A stop timeout is not proof that the hardware owner exited.
            // Keep the v1 input exclusion lock and reconnect barrier until it
            // really exits; never allow another input stack into this window.
            while mouseHardware.helperRunning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            stackLease?.close()
        }
    }
    private func deliverMouseIntent(_ event: MouseIntentEvent) throws {
        guard inputCanDeliverMouseIntent, let source = inputSource else {
            throw InputControllerError.unavailable
        }
        try source.send(.mouseIntent(event))
    }
    func checkInputDeniedWithoutCapture() async throws -> Bool {
        guard CommandLine.arguments.contains("--pairing-ui-check"), let source = inputSource,
              let display = inputRemoteDisplays.first else { throw InputControllerError.unavailable }
        try await source.request(displayID: display.id, topologyGeneration: inputRemoteTopology, bounds: display.bounds)
        let timeout = ContinuousClock.now.advanced(by: .seconds(2))
        while source.phase == .requesting, ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        return source.phase == .idle && source.denial == .permissionDenied && inputCapture == nil
    }
    private func recordInput(_ error: any Error) {
        diagnosticError = String(String(describing: error).prefix(1_024))
        if let stack = error as? NativeInputStackError {
            switch stack {
            case .legacyRunning: inputError = "旧版 DeskFuse 仍在运行。请先退出旧版，再开启原生版键鼠；本次未捕获或注入输入。"
            case .unsafeLock, .io: inputError = "无法取得键鼠独占锁。请断开连接后重试；仍失败时复制诊断反馈。"
            }
        } else if let capture = error as? MacCaptureError {
            switch capture {
            case .permissionDenied: inputError = "请在系统设置允许 DeskFuse Native Dev 的辅助功能和输入监控权限，再开始控制。"
            case .keysHeld: inputError = "请先松开本机所有按键和鼠标按钮，再重新开始控制。"
            case .secureInput: inputError = "系统正在使用安全输入，暂时无法开始控制。结束安全输入后重试。"
            default: inputError = "系统输入捕获无法开启，已停止控制。检查权限后重试；仍失败时复制诊断并反馈。"
            }
        } else { inputError = "键鼠操作未完成。检查对端允许控制、连接和显示器仍可用；仍失败时复制诊断并反馈。" }
    }
    static func openInputPermissions(monitoring: Bool = false) {
        let pane = monitoring ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
    func diagnostics() -> String {
        let route = main?.connectionRoute
        return """
        DeskFuse Native Development
        component=devices
        phase=\(snapshot?.phase.rawValue ?? "idle")
        main_phase=\(mainSnapshot?.phase.rawValue ?? "idle")
        main_transport=\(mainSnapshot?.transport.rawValue ?? "none")
        selected_interface=\(selectedNetworkInterface.isEmpty ? "automatic" : selectedNetworkInterface)
        bound_interface=\(main?.boundInterfaceName ?? "automatic")
        route_local=\(route?.localEndpoint ?? "unknown")
        route_remote=\(route?.remoteEndpoint ?? "unknown")
        route_interfaces=\(route?.interfaceNames.joined(separator: ",") ?? "unknown")
        route_types=\(route?.interfaceTypes.joined(separator: ",") ?? "unknown")
        control_rtt_ms=\(main?.controlRoundTripMilliseconds.map { String($0) } ?? "unknown")
        bulk_limit_bytes_per_second=\(main?.bulkBytesPerSecond ?? 0)
        input_sink_round_trip_ms=\(inputSource?.inputRoundTripMilliseconds.map { String($0) } ?? "unknown")
        input_sink_round_trip_max_ms=\(inputSource?.inputRoundTripMaximumMilliseconds ?? 0)
        input_receipt_samples=\(inputSource?.inputReceiptSamples ?? 0)
        locally_saved=\(localTrustCommitted)
        known_peers=\(peers.count)
        clipboard_receive=\(receiveClipboard)
        clipboard_items=\(clipboardItems.count)
        error=\(diagnosticError ?? "none")

        """
    }
    private func recordMain(_ value: String) {
        diagnosticError = String(value.prefix(1024))
        if value.contains("network-path-changed") || value.contains("network-unavailable") {
            mainError = "网络路径已变化或不可用，旧会话已关闭，控制和传输已停止。"
        } else if value.contains("trust") || value.contains("incomplete") {
            mainError = "本机配对记录已变化，连接已关闭。请在两端核对记录，需要时重新配对。"
        } else {
            mainError = "连接未能保持。检查对端已配对、正在等待且地址与端口正确，然后重新连接；仍失败时复制诊断并反馈。"
        }
    }
    private func record(_ value: any Error) { recordPairing(String(describing: value)) }
    private func recordPairing(_ value: String) {
        diagnosticError = String(value.prefix(1024))
        if value.contains("alreadyKnown") { error = "这台设备已有配对记录。请先查看已保存设备；需要重配时使用明确的“解除配对”。" }
        else if value.contains("trustStoreBusy") { error = "另一个配对窗口正在使用设备记录。结束该窗口后再试。" }
        else if value.contains("expired") { error = "配对窗口已到期。重新发起请求后，在对端允许即可。" }
        else { error = "配对未能完成。检查对端仍在等待、地址和端口正确；仍失败时复制诊断并反馈。" }
    }
}
