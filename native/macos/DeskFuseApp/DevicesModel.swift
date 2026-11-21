import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network

@MainActor
final class DevicesModel: ObservableObject {
    @Published private(set) var localFingerprint = ""
    @Published private(set) var peers: [TrustedPeer] = []
    @Published private(set) var snapshot: PairingSnapshot?
    @Published private(set) var port: UInt16?
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var error: String?
    @Published var host = ""
    @Published var remotePort = ""
    @Published var fingerprintInput = ""
    @Published private(set) var mainSnapshot: MainConnectionSnapshot?
    @Published var mainHost = ""
    @Published var mainRemotePort = ""
    @Published private(set) var mainError: String?
    @Published private(set) var receiveClipboard = false
    @Published private(set) var clipboardItems: [IncomingClipboardItem] = []
    @Published private(set) var clipboardBusy = false
    @Published private(set) var clipboardStatus = ""
    @Published private(set) var clipboardError: String?
    private weak var runtime: AppRuntime?
    private var clipboard: ClipboardConnection?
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
    var peerFingerprint: String? { snapshot?.peer?.displayFingerprint }
    var localTrustCommitted: Bool { snapshot?.localTrustCommitted == true }
    var mainActive: Bool { main?.isActive == true }
    var hasMainAttempt: Bool { main != nil && main?.isStopped == false }
    var mainStatus: String {
        switch mainSnapshot?.phase {
        case .prepared: "正在准备连接…"
        case .waiting: "等待已配对设备连接"
        case .connecting: "正在连接已配对设备…"
        case .checkingTrust: "正在验证双方会话…"
        case .active: "已连接 · TCP"
        case .closed: "连接已断开"
        case nil: "尚未连接"
        }
    }

    init(directory: URL, ephemeral: Bool, runtime: AppRuntime? = nil) {
        self.directory = directory; self.ephemeral = ephemeral; self.runtime = runtime
    }
    var clipboardAvailable: Bool { mainActive && clipboard?.isStopped == false }
    @concurrent private static func loadIdentity(ephemeral: Bool) async throws -> sending NativeIdentity {
        try ephemeral ? NativeIdentity.ephemeral() : NativeIdentity.loadOrCreate(keychainTag: "cc.godd.deskfuse.v2.development.identity")
    }
    func start() async {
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
            } catch { record(error) }
        }
        await loading?.value
        loading = nil
    }
    func beginAccepting(bindHost: NWEndpoint.Host? = nil, duration: UInt64 = 120_000) async {
        await begin(role: .acceptor, bindHost: bindHost, duration: duration)
    }
    func beginConnecting() async {
        await begin(role: .initiator, bindHost: nil, duration: 120_000)
    }
    private func begin(role: PairingRole, bindHost: NWEndpoint.Host?, duration: UInt64) async {
        guard !busy, !stopping, node == nil, !hasMainAttempt, let identity else { return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPort = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines))
        if role == .initiator {
            guard !address.isEmpty, address.utf8.count <= 253, !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
                  let targetPort, targetPort > 0 else { error = "请输入对端的主机地址和 1–65535 端口，不包含网址前缀。"; return }
        }
        busy = true; error = nil; diagnosticError = nil; fingerprintInput = ""
        generation += 1
        let operation = generation
        defer { busy = false; preparing = nil }
        do {
            let preparation = Task { try await NativePairingNode.open(identity: identity, role: role, directory: directory, bindHost: bindHost, duration: duration) }
            preparing = preparation
            let opened = try await preparation.value
            guard operation == generation, !stopping else { await opened.close(); return }
            node = opened; snapshot = opened.snapshot
            status = role == .acceptor ? "正在开启配对窗口…" : "正在连接对端…"
            opened.onSnapshot = { [weak self, weak opened] value in
                guard let self, self.node === opened else { return }
                self.snapshot = value
                if value.phase != .pairingWindow { self.port = nil }
                if let failure = value.failure { self.recordPairing(failure) }
                else { self.error = nil }
                switch value.phase {
                case .pairingWindow: break
                case .peerObserved: self.status = "核对对端完整指纹"
                case .localVerified: self.status = "本机已确认，等待对端确认"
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
            }
            if role == .acceptor {
                let listeningPort = try await opened.startAccepting()
                guard operation == generation, !stopping else { await opened.close(); return }
                port = listeningPort; status = "等待对端连接，配对窗口最多开放 2 分钟"
            } else {
                try opened.connect(host: NWEndpoint.Host(address), port: targetPort!)
            }
        } catch {
            if operation == generation { record(error); node?.stop(); node = nil; port = nil }
        }
    }
    func verifyLocally() {
        guard let node, !node.isStopped, !localTrustCommitted else { return }
        node.verifyLocally(fullFingerprint: fingerprintInput)
    }
    /// Closing the UI stops listeners synchronously before its asynchronous
    /// actor cleanup. A later begin waits for the same directory lease release.
    func stopPairing() async {
        generation += 1
        let old = node
        old?.stop(reason: "local-window-closed")
        await old?.close()
        if node === old { node = nil; snapshot = nil; port = nil; status = ""; fingerprintInput = ""; error = nil }
    }
    func cancelFromWindow() {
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
    private func beginMain(for peer: TrustedPeer, accepting: Bool, bindHost: NWEndpoint.Host?) async {
        guard !busy, !stopping, !hasMainAttempt, let identity else { return }
        let address = mainHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(mainRemotePort.trimmingCharacters(in: .whitespacesAndNewlines))
        if !accepting {
            guard !address.isEmpty, address.utf8.count <= 253, !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
                  let port, port > 0 else { mainError = "请输入对端的主机地址和等待连接端口，不包含网址前缀。"; return }
        }
        busy = true; mainError = nil
        mainGeneration += 1
        let operation = mainGeneration
        defer { busy = false; mainPreparing = nil }
        await stopPairing()
        await clipboardCleanup?.value
        guard operation == mainGeneration, !stopping else { return }
        do {
            let exchange = try await runtime?.session?.clipboardExchange(local: identity.deviceID, peer: peer.deviceID)
            guard operation == mainGeneration, !stopping else { await exchange?.close(); return }
            let options = ControlSessionOptions(capabilities: exchange == nil ? [.heartbeat] : [.heartbeat, .clipboard])
            let preparation = Task { try await NativeMainNode.open(identity: identity, peer: peer.deviceID, directory: directory, options: options) }
            mainPreparing = preparation
            let opened = try await preparation.value
            guard operation == mainGeneration, !stopping else { opened.close(); return }
            main = opened; mainSnapshot = opened.snapshot
            if let exchange { attachClipboard(exchange, to: opened) }
            opened.onSnapshot = { [weak self, weak opened] snapshot in
                guard let self, self.main === opened else { return }
                self.mainSnapshot = snapshot
                if snapshot.phase == .closed { self.stopClipboard() }
                if let reason = snapshot.reason, snapshot.phase == .closed, !["local-disconnected", "waiting-window-closed", "local-unpaired", "app-exit"].contains(reason) {
                    self.recordMain(reason)
                }
            }
            if accepting { _ = try await opened.startAccepting(bindHost: bindHost) }
            else if let port { try opened.connect(host: NWEndpoint.Host(address), port: port) }
            guard operation == mainGeneration, !stopping else { opened.close(); return }
        } catch {
            if operation == mainGeneration { main?.close(); recordMain(String(describing: error)) }
        }
    }
    func disconnectMain(reason: String = "local-disconnected") {
        mainGeneration += 1
        main?.close(reason: reason)
        stopClipboard()
    }
    func forget(_ peer: TrustedPeer) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if mainSnapshot?.peer == peer.deviceID { disconnectMain(reason: "local-unpaired"); await clipboardCleanup?.value }
        await stopPairing()
        do { peers = try await PeerTrustAdministration.forgetLocally(peer.deviceID, directory: directory) }
        catch { record(error) }
    }
    func close() async {
        stopping = true; generation += 1; node?.stop()
        disconnectMain(reason: "app-exit")
        await loading?.value
        if let preparing, let opened = try? await preparing.value { await opened.close() }
        if let mainPreparing, let opened = try? await mainPreparing.value { opened.close(reason: "app-exit") }
        await stopPairing()
        await clipboardCleanup?.value
    }
    private func attachClipboard(_ exchange: ClipboardExchange, to opened: NativeMainNode) {
        let bridge = ClipboardConnection(exchange: exchange) { [weak opened] message in
            guard let opened else { throw ControlProtocolError.notReady }
            try await opened.sendClipboard(message)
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
        bridge.onUpdate = { [weak self, weak bridge] items, effects in
            guard let self, self.clipboard === bridge else { return }
            self.clipboardItems = items
            for effect in effects {
                switch effect {
                case .received: self.runtime?.historyChanged()
                case let .receipt(_, status):
                    self.clipboardStatus = status == .accepted ? "对端已接收内容引用" : "对端未接收：\(Self.clipboardRecovery(status))"
                case let .failed(_, status): self.clipboardError = Self.clipboardRecovery(status)
                case .send: break
                }
            }
        }
    }
    private func stopClipboard() {
        guard let bridge = clipboard else { return }
        clipboard = nil; bridge.stop(); receiveClipboard = false; clipboardItems = []
        let previous = clipboardCleanup
        clipboardCleanup = Task { await previous?.value; await bridge.close() }
    }
    func setClipboardReceiving(_ enabled: Bool) async {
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
        do { try await bridge.prepare(item.offerID) }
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
        case .requiresBulk: "内容超过当前主连接 1MiB 下载上限。大对象通道尚未接通，请缩小内容后重新发送。"
        case .expired: "对端保留期已到，请让对端重新发送。"
        case .unavailable, .failed: "对端内容不可用或下载超时。请让对端重新发送；仍失败时复制诊断并反馈。"
        }
    }
    func diagnostics() -> String {
        "DeskFuse Native Development\ncomponent=devices\nphase=\(snapshot?.phase.rawValue ?? "idle")\nmain_phase=\(mainSnapshot?.phase.rawValue ?? "idle")\nlocally_saved=\(localTrustCommitted)\nknown_peers=\(peers.count)\nclipboard_receive=\(receiveClipboard)\nclipboard_items=\(clipboardItems.count)\nerror=\(diagnosticError ?? "none")\n"
    }
    private func recordMain(_ value: String) {
        diagnosticError = String(value.prefix(1024))
        if value.contains("trust") || value.contains("incomplete") {
            mainError = "本机配对记录已变化，连接已关闭。请在两端核对记录，需要时重新配对。"
        } else {
            mainError = "连接未能保持。检查对端已配对、正在等待且地址与端口正确，然后重新连接；仍失败时复制诊断并反馈。"
        }
    }
    private func record(_ value: any Error) { recordPairing(String(describing: value)) }
    private func recordPairing(_ value: String) {
        diagnosticError = String(value.prefix(1024))
        if value.contains("fingerprintMismatch") || value.contains("invalidFingerprint") { error = "指纹不一致或不完整。请在对端屏幕核对全部 64 个十六进制字符，不要只核对首尾。" }
        else if value.contains("alreadyKnown") { error = "这台设备已有配对记录。请先在两端核对记录；需要重配时使用明确的“解除配对”。" }
        else if value.contains("trustStoreBusy") { error = "另一个配对窗口正在使用设备记录。结束该窗口后再试。" }
        else if value.contains("expired") { error = "配对窗口已到期。重新开启后，需要在两端重新核验。" }
        else { error = "配对未能完成。检查对端仍在等待、地址和端口正确；仍失败时复制诊断并反馈。" }
    }
}
