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

    @Published private(set) var mainSnapshot: MainConnectionSnapshot?
    @Published private(set) var busy = false
    @Published private(set) var mainError: String?
    @Published private(set) var recoveryMessage: String?
    @Published private(set) var restoreOnLaunch = false
    @Published private(set) var automaticReconnect: Bool
    @Published private(set) var reconnecting = false
    @Published private(set) var port: UInt16?
    @Published private(set) var receiveClipboard = false
    @Published private(set) var transferItems: [IncomingTransfer] = []
    @Published private(set) var outgoingFiles: [TransferManifest] = []
    @Published private(set) var receiveFiles = false
    @Published private(set) var transferBusy = false
    @Published private(set) var transferError: String?
    @Published private(set) var transferStatus = ""
    @Published private(set) var clipboardItems: [IncomingClipboardItem] = []
    @Published private(set) var clipboardBusy = false
    @Published private(set) var automaticClipboardSync = false
    @Published private(set) var clipboardStatus = ""
    @Published private(set) var clipboardError: String?
    @Published private(set) var workflowSyncStatus = ""
    @Published private(set) var remoteWorkflowSnapshot: NativeWorkflowRemoteConnection.Snapshot?
    @Published var remoteWorkflowRuleID = ""
    @Published private(set) var remoteWorkflowBusy = false
    @Published private(set) var remoteWorkflowStatus = ""
    @Published private(set) var audioSnapshot: NativeAudioConnectionSnapshot?
    @Published private(set) var audioError: String?
    @Published private(set) var inputReceiving = false
    @Published private(set) var inputRemoteDisplays: [InputDisplayDescriptor] = []
    @Published private(set) var inputRemoteTopology: UInt64 = 0
    @Published private(set) var inputError: String?
    @Published var inputRemoteDisplayID = "" { didSet { persistScreenLayout() } }
    @Published var remoteScreenSide = ScreenSide.right { didSet { persistScreenLayout() } }

    var mainActive: Bool { main?.isActive == true }
    var hasMainAttempt: Bool { main != nil && main?.isStopped == false }
    var canReconnect: Bool {
        coordinator?.connectionBlocksAreEmpty == true && reconnectPlan != nil && !hasMainAttempt && !busy && !reconnecting
    }
    var mainStatus: String {
        if reconnecting, !mainActive { return "正在恢复连接（\(reconnectAttempts)/3）…" }
        return switch mainSnapshot?.phase {
        case .prepared: "正在准备连接…"
        case .waiting: "等待这台设备连接"
        case .connecting: "正在连接…"
        case .checkingTrust: "正在验证双方会话…"
        case .active: "已连接 · \(mainSnapshot?.transport == .quic ? "QUIC" : "TCP")"
        case .closed: "连接已断开"
        case nil: "尚未连接"
        }
    }
    var inputAvailable: Bool { mainActive && inputTarget != nil }
    var inputCanDeliverMouseIntent: Bool {
        mainActive && inputTarget != nil && inputSource?.canCapture == true
    }
    var clipboardAvailable: Bool { mainActive && clipboard?.isStopped == false }
    var filesAvailable: Bool { mainActive && transfer?.isStopped == false }
    var audioAvailable: Bool { mainActive && main?.audioAvailable == true }
    var remoteWorkflowAvailable: Bool { main?.workflowRemoteAvailable == true }
    var remoteWorkflowEnabled: Bool { remoteWorkflowSnapshot?.receivingEnabled == true }
    var remoteWorkflowRules: [WorkflowRemoteRuleDescriptor] { remoteWorkflowSnapshot?.remoteRules ?? [] }
    var remoteWorkflowLocalRules: [WorkflowRemoteRuleDescriptor] { remoteWorkflowSnapshot?.localGrantedRules ?? [] }
    var remoteWorkflowLocalResultFiles: [URL] { remoteWorkflowSnapshot?.localResultFiles ?? [] }
    var remoteWorkflowResult: WorkflowRemoteResult? { remoteWorkflowSnapshot?.lastResult }
    var controlPhase: InputControllerPhase { inputSource?.phase ?? .idle }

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
    private var mainPreparing: Task<NativeMainNode, any Error>?
    private var main: NativeMainNode?
    private var mainGeneration = 0
    private var stopping = false
    private func notifyCoordinator() {
        coordinator?.objectWillChange.send()
    }

    private var transfer: TransferConnection?
    private var transferCleanup: Task<Void, Never>?
    private var clipboard: ClipboardConnection?
    private var clipboardBulk: ClipboardBulkTransport?
    private var clipboardCleanup: Task<Void, Never>?
    private var syncEpoch: UInt64 = 0
    private struct AutomaticIncoming { let offer: UUID; let generation: Int; let epoch: UInt64 }
    private var automaticIncoming: AutomaticIncoming?
    private var automaticReceiver: Task<Void, Never>?
    private(set) var mouseProfiles: MouseProfileConnection?
    private var mouseForeground: MouseForegroundObserver?
    private var workflowSync: WorkflowSyncConnection?
    private var remoteWorkflows: NativeWorkflowRemoteConnection?
    private var audio: NativeAudioConnection?
    private var audioOpening: Task<Void, Never>?
    private var audioCleanup: Task<Void, Never>?
    private var inputTarget: NativeInputTarget?
    private(set) var inputSource: NativeInputController?
    private var inputCleanup: Task<Void, Never>?
    private var restoringScreenLayout = false

    init(peer: TrustedPeer, identity: NativeIdentity, directory: URL, runtime: AppRuntime?, automaticReconnect: Bool, savedConnection: NativePeerConnectionPreference? = nil) {
        self.id = peer.deviceID
        self.peer = peer
        self.identity = identity
        self.directory = directory
        self.runtime = runtime
        self.automaticReconnect = savedConnection?.automaticReconnect ?? automaticReconnect
        self.reconnectArmed = self.automaticReconnect
        if let savedConnection {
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
            self.reconnectPlan = ReconnectPlan(peer: peer, accepting: accepting, bindHost: bindHost,
                endpoint: endpoint, mode: savedConnection.transport, interfaceBinding: nil, port: port)
        }
    }

    func update(peer: TrustedPeer) {
        guard peer.deviceID == id else { return }
        self.peer = peer
    }

    func begin(accepting: Bool, bindHost: NWEndpoint.Host?, endpoint: NWEndpoint?, mode: MainTransportMode,
               listenPort: UInt16? = nil, isRecovery: Bool = false,
               interfaceBinding: NativeInterfaceBinding? = nil) async {
        await coordinator?.environmentSettled()
        guard coordinator?.connectionBlocksAreEmpty == true else {
            mainError = "请解锁并恢复当前用户会话后再连接。"
            return
        }
        guard !busy, !stopping, !hasMainAttempt else { return }
        if !isRecovery {
            cancelReconnect(); reconnectAttempts = 0; reconnectArmed = automaticReconnect
            recoveryMessage = nil
        }
        busy = true; mainError = nil
        mainGeneration += 1
        let operation = mainGeneration
        defer { busy = false; mainPreparing = nil }
        do {
            let binding = try isRecovery ? interfaceBinding : (interfaceBinding ?? coordinator?.connectionBinding())
            try binding?.validate()
            let exchange = try await runtime?.session?.clipboardExchange(local: identity.deviceID, peer: peer.deviceID)
            guard operation == mainGeneration, !stopping else { await exchange?.close(); return }
            var capabilities: ControlCapabilities = exchange == nil ? [.heartbeat] : [.heartbeat, .clipboard, .input, .bulk, .transfer, .inputReceipts, .mouseProfiles]
            if runtime?.workflows != nil { capabilities.insert([.workflows, .workflowRemote]) }
            capabilities.insert(.audio)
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
            mainSnapshot = opened.snapshot
            reconnectPlan = ReconnectPlan(peer: peer, accepting: accepting, bindHost: bindHost,
                                          endpoint: accepting ? nil : endpoint, mode: mode,
                                          interfaceBinding: binding, port: listenPort)
            mainReadyAt = nil
            if let exchange { attachClipboard(exchange, to: opened, bindHost: bindHost) }
            opened.onSnapshot = { [weak self, weak opened] snapshot in
                guard let self, let opened, self.main === opened else { return }
                self.mainSnapshot = snapshot
                self.stateChanged()
                if let port = snapshot.listeningPort { self.reconnectPlan?.port = port; self.port = port; self.persistConnection() }
                if snapshot.phase == .closed {
                    if let ready = self.mainReadyAt, NativePairingClock.milliseconds - ready >= 30_000 {
                        self.reconnectAttempts = 0
                    }
                    self.mainReadyAt = nil
                    self.coordinator?.sessionWillCloseInput(self)
                    self.stopBusinessOwners()
                    self.coordinator?.sessionDidCloseMain(self)
                    self.scheduleReconnect(reason: snapshot.reason ?? "")
                }
                if snapshot.phase == .active {
                    self.persistConnection()
                    self.mainReadyAt = NativePairingClock.milliseconds
                    if isRecovery {
                        self.recoveryMessage = "连接已恢复。请重新开启需要的接收或控制；文件可从保存进度继续。"
                    }
                    self.coordinator?.sessionDidActivate(self)
                    if self.runtime != nil {
                        do {
                            try self.attachInput(to: opened)
                            try self.attachWorkflowSync(to: opened)
                            self.attachRemoteWorkflows(to: opened)
                            self.attachAudio(to: opened)
                        } catch {
                            self.recordInput(error)
                            opened.close(reason: "business-setup-failed:\(error)")
                        }
                    }
                    self.coordinator?.remoteTopologyChanged(self)
                }
                if let reason = snapshot.reason, snapshot.phase == .closed,
                   !reason.hasPrefix("environment:"),
                   !["local-disconnected", "waiting-window-closed", "local-unpaired", "app-exit"].contains(reason) {
                    self.recordMain(reason)
                }
            }
            if accepting {
                let value = try await opened.startAccepting(bindHost: bindHost, port: listenPort)
                if operation == mainGeneration { reconnectPlan?.port = value; port = value; persistConnection() }
            } else if let endpoint {
                try opened.connect(endpoint: endpoint)
            } else {
                throw PairingError.invalidState
            }
            guard operation == mainGeneration, !stopping else { opened.close(); return }
        } catch {
            if operation == mainGeneration {
                if error as? PairingError == .incomplete || error is NetworkInterfaceError {
                    reconnectArmed = false
                }
                main?.close(); recordMain(String(describing: error))
                if error is NetworkInterfaceError {
                    mainError = "所选网络接口已不可用。请重新选择网卡或改为自动，再重新连接。"
                }
            }
        }
    }

    func disconnect(reason: String = "local-disconnected") {
        reconnectArmed = false; recoveryMessage = nil; cancelReconnect()
        mainGeneration += 1
        coordinator?.sessionWillCloseInput(self)
        main?.close(reason: reason)
        stopBusinessOwners()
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
                guard type == NativeDiscovery.serviceType else { return nil }
                endpoint = .bonjour(name: name, domain: domain)
            default: return nil
            }
        }
        let value = NativePeerConnectionPreference(endpoint: endpoint, transport: plan.mode,
            automaticReconnect: automaticReconnect, restoreOnLaunch: restoreOnLaunch)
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
        let binding: NativeInterfaceBinding?
        do { binding = try coordinator?.connectionBinding() }
        catch {
            reportMainError("所选网络接口已不可用。请重新选择网卡或改为自动，再重新连接。")
            return
        }
        cancelReconnect(); reconnectAttempts = 0; reconnectArmed = automaticReconnect
        await begin(
            accepting: plan.accepting,
            bindHost: plan.bindHost,
            endpoint: plan.endpoint,
            mode: plan.mode,
            listenPort: plan.port,
            isRecovery: true,
            interfaceBinding: binding
        )
    }

    func suspend() {
        cancelReconnect()
        mainGeneration += 1
        coordinator?.sessionWillCloseInput(self)
        main?.close(reason: "environment:suspended")
        stopBusinessOwners()
    }

    func resumeReconnectIfArmed() {
        guard automaticReconnect, reconnectArmed, reconnectPlan != nil, !hasMainAttempt,
              coordinator?.connectionBlocksAreEmpty == true else { return }
        scheduleReconnect(reason: "transport:environment-resumed")
    }

    func environmentResumed() {
        recoveryMessage = automaticReconnect && reconnectArmed
            ? "环境已恢复，正在重新验证连接；接收和控制需要重新开启。"
            : "环境已恢复。请重新连接，并重新开启需要的接收或控制。"
    }

    private func stateChanged() {
        notifyCoordinator()
    }

    func retire(reason: String = "local-unpaired") async {
        stopping = true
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
            let previous = reconnectCleanup
            reconnectCleanup = Task { await previous?.value; await task.value }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard coordinator?.connectionBlocksAreEmpty == true, automaticReconnect, reconnectArmed, !stopping,
              reconnectTask == nil, let plan = reconnectPlan,
              reason.hasPrefix("transport:"),
              !["malformed", "binding", "protocol", "identity", "unexpected", "unsupported", "trust"]
                .contains(where: { reason.localizedCaseInsensitiveContains($0) }) else { return }
        guard reconnectAttempts < 3 else {
            recoveryMessage = "自动恢复已尝试三次。请检查网络和对端，再点击重新连接。"
            return
        }
        reconnectAttempts += 1; reconnecting = true
        reconnectGeneration += 1
        let token = reconnectGeneration
        let delay = 1 << (reconnectAttempts - 1)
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
                let binding: NativeInterfaceBinding?
                do { binding = try self.coordinator?.connectionBinding() }
                catch { return }
                await self.begin(
                    accepting: plan.accepting,
                    bindHost: plan.bindHost,
                    endpoint: plan.endpoint,
                    mode: plan.mode,
                    listenPort: plan.port,
                    isRecovery: true,
                    interfaceBinding: binding
                )
            } catch { }
        }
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
                self.coordinator?.recordDiagnostic(error)
                self.transferError = error == TransferConnection.recovery(TransferError.insufficientDiskSpace)
                    ? error
                    : "文件传输未完成。已保存的进度会保留，请重试；仍失败时复制诊断并反馈。"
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
            self.clipboardError = "剪贴板会话未能保持，连接已关闭。内容没有自动覆盖本机剪贴板；请重连后重试，仍失败时复制诊断并反馈。"
            self.disconnect(reason: "clipboard-failed")
        }
        bridge.onUpdate = { [weak self, weak bridge] items, effects in
            guard let self, self.clipboard === bridge else { return }
            self.clipboardItems = items
            if self.automaticClipboardSync, self.receiveClipboard, let runtime = self.runtime {
                for effect in effects {
                    if case let .send(.receipt(offerID, .accepted)) = effect,
                       effects.contains(where: { if case let .received(_, receivedID, _) = $0 { return receivedID == offerID }; return false }),
                       items.contains(where: { $0.offerID == offerID }) {
                        self.automaticIncoming = AutomaticIncoming(
                            offer: offerID,
                            generation: runtime.board.changeCount,
                            epoch: self.syncEpoch
                        )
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
        automaticIncoming = nil
        automaticReceiver?.cancel()
        automaticReceiver = nil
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
        guard !transferBusy, let runtime else { return }
        transferBusy = true; transferError = nil
        defer { transferBusy = false }
        do { try await runtime.copyFiles(item.manifest, source: peer.deviceID); transferStatus = "已复制本地文件，可粘贴到 Finder" }
        catch { recordFile(error) }
    }

    private func recordFile(_ error: any Error) {
        coordinator?.recordDiagnostic(error)
        if error as? TransferError == .insufficientDiskSpace { transferError = TransferConnection.recovery(error); return }
        transferError = (error as? AppActionError).map {
            if case .clipboardChanged = $0 { true } else { false }
        } == true ? "准备文件时剪贴板已改变，请重新复制。" : "文件未能准备完成。请重试；仍失败时复制诊断并反馈。"
    }

    func setAutomaticClipboardSync(_ enabled: Bool) async {
        syncEpoch += 1; automaticClipboardSync = false
        let operation = syncEpoch
        automaticIncoming = nil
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

    // The coordinator captures each local generation once for all peers.
    func handleLocalClipboardChange(_ generation: Int) -> UInt64? {
        guard automaticClipboardSync, let bridge = clipboard, !bridge.isStopped else { return nil }
        syncEpoch += 1; automaticIncoming = nil
        return syncEpoch
    }

    func shareAutomaticCapture(_ id: UUID, generation: Int, epoch: UInt64) async {
        guard automaticClipboardSync, syncEpoch == epoch,
              let runtime, runtime.board.changeCount == generation,
              let bridge = clipboard, !bridge.isStopped, !Task.isCancelled else { return }
        do { try await bridge.share(id) }
        catch { recordAutomaticCaptureFailure(error, epoch: epoch) }
    }

    func recordAutomaticCaptureFailure(_ error: any Error, epoch: UInt64) {
        guard automaticClipboardSync, syncEpoch == epoch, !Task.isCancelled else { return }
        if let capture = error as? ClipboardCaptureError,
           [.empty, .sensitive, .ownPublication, .multipleItems, .fileTransferRequired, .unsupported, .changedDuringRead].contains(capture) {
            return
        }
        recordClipboard(error)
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
                        self.automaticClipboardSync && self.syncEpoch == candidate.epoch
                            && self.automaticIncoming == nil && self.clipboard === bridge && self.receiveClipboard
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
        if !enabled {
            automaticClipboardSync = false; syncEpoch += 1
            automaticIncoming = nil
        }
        guard clipboardAvailable, let bridge = clipboard else { return }
        do {
            try await bridge.setReceiveAllowed(enabled)
            if clipboard === bridge { receiveClipboard = bridge.receiveAllowed }
        } catch { recordClipboard(error) }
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
            } else {
                try await bridge.prepare(item.offerID)
            }
        } catch { recordClipboard(error) }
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
            default: clipboardError = "这份内容尚未准备完成。请重试；仍失败时复制诊断并反馈。"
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
        case .unavailable, .failed: "对端内容不可用或下载超时。请让对端重新发送；仍失败时复制诊断并反馈。"
        }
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
            case .synchronized: self.workflowSyncStatus = "工作流：两端目录已确认一致"
            case .unavailable: self.workflowSyncStatus = "工作流：暂不可用，稍后重试"
            case let .failed(reason):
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
                self.audioSnapshot = connection.snapshot
                self.audioError = nil
                connection.onChanged = { [weak self, weak connection] state in
                    guard let self, self.audio === connection else { return }
                    self.audioSnapshot = state
                    self.coordinator?.audioStateChanged(self)
                }
            } catch {
                if !Task.isCancelled, self.main === opened {
                    self.audioError = "音频初始化失败：\(error)"
                }
            }
        }
    }

    func setAudioCaptureAllowed(_ value: Bool) { audio?.setCaptureAllowed(value) }

    func setAudioReceivingAllowed(_ value: Bool) {
        guard let audio else { return }
        if !value {
            audio.setReceivingAllowed(false)
            coordinator?.releaseAudioPlayback(self)
            return
        }
        audio.setReceivingAllowed(value)
    }

    func requestAudio(_ direction: AudioDirection) async {
        guard coordinator?.reserveAudioPlayback(self, enabling: direction == .playback) == true else { return }
        guard let audio else { audioError = "音频尚未就绪，请重新连接。"; return }
        do { try await audio.request(direction); audioError = nil }
        catch {
            audioError = "音频未启动：\(error)"
            if direction == .playback { coordinator?.releaseAudioPlayback(self) }
        }
    }

    func stopAudio(_ direction: AudioDirection) {
        audio?.stop(direction)
        if direction == .playback { coordinator?.releaseAudioPlayback(self) }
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

    private func attachInput(to opened: NativeMainNode) throws {
        guard inputTarget == nil, opened.isActive, let coordinator else { return }
        if opened.mouseProfilesAvailable {
            let profiles = try MouseProfileConnection(main: opened)
            profiles.onFailure = { [weak opened] _ in opened?.close(reason: "mouse-profile-sync-failed") }
            mouseProfiles = profiles
            mouseForeground = MouseForegroundObserver(context: profiles.context)
            coordinator.attachMouseProfiles(self)
        }
        let displays = coordinator.inputLocalDisplays
        guard !displays.isEmpty else {
            throw InputTargetError.unavailable
        }
        guard displays.count <= 16 else { throw InputTargetError.capacity }
        var sinks: [String: InputSinkFactory] = [:]
        let mouseContext = mouseProfiles?.context
        for display in displays {
            let bounds = display.bounds
            sinks[display.id] = {
                let sink = try MacCGEventSink(
                    bounds: CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height),
                    initialLocation: CGPoint(x: bounds.center.x, y: bounds.center.y)
                )
                if let mouseContext { return MouseIntentBatchSink(sink: sink, context: mouseContext) }
                return sink
            }
        }
        let target = try NativeInputTarget(
            main: opened,
            local: opened.localDeviceID,
            displaySinks: sinks,
            topologyGeneration: coordinator.inputTopologyGeneration
        )
        let profiles = mouseProfiles
        target.onMouseIntent = { [weak profiles] event in
            guard let profiles else { throw ControlProtocolError.unsupportedCapability }
            if event.phase == .down, profiles.context.snapshot(for: event).profile == nil {
                try profiles.requestVersion(for: event)
            }
        }
        inputTarget = target
        inputReceiving = false
        inputError = nil
        opened.onInputLease = { [weak self, weak target, weak opened] message in
            guard let self, let target, self.inputTarget === target, self.main === opened else {
                throw InputTargetError.unavailable
            }
            switch message {
            case let .targets(generation, displays):
                guard generation > self.inputRemoteTopology else { throw InputTargetError.protocolViolation }
                guard self.coordinator?.controlSession !== self else { throw InputTargetError.protocolViolation }
                self.inputRemoteTopology = generation
                self.inputRemoteDisplays = displays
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
            case .request:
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
        target.onChanged = { [weak self, weak target] in
            guard let self, let target, self.inputTarget === target else { return }
            self.inputReceiving = target.allowed
            if let failure = target.failure {
                self.coordinator?.recordDiagnostic(failure)
                self.inputError = "本机输入执行未能完成，连接已关闭。请检查辅助功能权限；仍失败时复制诊断并反馈。"
            }
            self.coordinator?.inputTargetChanged(self)
            self.stateChanged()
        }
        let topology = coordinator.inputTopologyGeneration
        Task { [weak self, weak opened] in
            guard let self, let opened, self.main === opened else { return }
            do {
                try await opened.sendInputLease(.targets(topologyGeneration: topology, displays: displays))
            } catch {
                if self.main === opened, opened.isActive {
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

    func stopControlSource() {
        inputSource?.stop()
        inputSource = nil
    }

    func discardControlSource() {
        inputSource = nil
    }

    func reportAudio(_ message: String) {
        audioError = message
    }

    func reportMainError(_ message: String) {
        mainError = message
        stateChanged()
    }

    func refreshInputTopology() async {
        guard !stopping else { return }
        let remoteDisplays = inputRemoteDisplays
        let remoteTopology = inputRemoteTopology
        stopInputOwners()
        inputRemoteDisplays = remoteDisplays
        inputRemoteTopology = remoteTopology
        await inputCleanup?.value
        guard let main, main.isActive else { return }
        do {
            try attachInput(to: main)
            coordinator?.remoteTopologyChanged(self)
        } catch {
            recordInput(error)
        }
    }

    func setInputTargetAllowed(_ allowed: Bool) throws {
        try inputTarget?.setAllowed(allowed)
    }

    func revokeInputTarget() {
        try? inputTarget?.setAllowed(false)
    }
    var inputReleasePending: Bool { inputTarget?.hasPendingRelease == true }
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

    private func stopBusinessOwners() {
        stopAudioConnection()
        workflowSync?.close(); workflowSync = nil; workflowSyncStatus = ""
        stopRemoteWorkflows()
        mouseForeground?.close(); mouseForeground = nil
        coordinator?.detachMouseProfiles(self)
        mouseProfiles?.close(); mouseProfiles = nil
        stopClipboard()
        stopInputOwners()
    }

    private func stopInputOwners() {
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
        inputRemoteTopology = 0
    }

    private func persistScreenLayout() {
        guard !restoringScreenLayout, !inputRemoteDisplayID.isEmpty else { return }
        coordinator?.persistLegacyScreenLayout(self)
    }

    private func recordInput(_ error: any Error) {
        coordinator?.recordDiagnostic(error)
        if let stack = error as? NativeInputStackError {
            switch stack {
            case .legacyRunning:
                inputError = "旧版 DeskFuse 仍在运行。请先退出旧版，再开启原生版键鼠；本次未捕获或注入输入。"
            case .unsafeLock, .io:
                inputError = "无法取得键鼠独占锁。请断开连接后重试；仍失败时复制诊断反馈。"
            }
        } else if let capture = error as? MacCaptureError {
            switch capture {
            case .permissionDenied:
                inputError = "请在系统设置允许 DeskFuse Native Dev 的辅助功能和输入监控权限，再开始控制。"
            case .keysHeld:
                inputError = "请先松开本机所有按键和鼠标按钮，再重新开始控制。"
            case .secureInput:
                inputError = "系统正在使用安全输入，暂时无法开始控制。结束安全输入后重试。"
            default:
                inputError = "系统输入捕获无法开启，已停止控制。检查权限后重试；仍失败时复制诊断并反馈。"
            }
        } else {
            inputError = "键鼠操作未完成。检查对端允许控制、连接和显示器仍可用；仍失败时复制诊断并反馈。"
        }
    }

    private func recordMain(_ value: String) {
        coordinator?.recordDiagnostic(value)
        if value.contains("network-path-changed") || value.contains("network-unavailable") {
            mainError = "网络路径已变化或不可用，旧会话已关闭，控制和传输已停止。"
        } else if value.contains("trust") || value.contains("incomplete") {
            mainError = "本机配对记录已变化，连接已关闭。请在两端核对记录，需要时重新配对。"
        } else {
            mainError = "连接未能保持。检查对端已配对、正在等待且地址与端口正确，然后重新连接；仍失败时复制诊断并反馈。"
        }
    }
}
