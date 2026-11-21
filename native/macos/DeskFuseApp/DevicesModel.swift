import AppKit
import Combine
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
    let directory: URL
    private let ephemeral: Bool
    private var identity: NativeIdentity?
    private var node: NativePairingNode?
    private var loading: Task<Void, Never>?
    private var preparing: Task<NativePairingNode, any Error>?
    private var generation = 0
    private var stopping = false
    private var diagnosticError: String?
    var awaitingPeer: Bool { node != nil && snapshot?.phase == .pairingWindow }
    var hasAttempt: Bool { node != nil }
    var peerFingerprint: String? { snapshot?.peer?.displayFingerprint }
    var localTrustCommitted: Bool { snapshot?.localTrustCommitted == true }

    init(directory: URL, ephemeral: Bool) { self.directory = directory; self.ephemeral = ephemeral }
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
        guard !busy, !stopping, node == nil, let identity else { return }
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
    func cancelFromWindow() { generation += 1; node?.stop(reason: "local-window-closed"); Task { await stopPairing() } }
    func forget(_ peer: TrustedPeer) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await stopPairing() // Currently the only live peer connections are pairing channels.
        do { peers = try await PeerTrustAdministration.forgetLocally(peer.deviceID, directory: directory) }
        catch { record(error) }
    }
    func close() async {
        stopping = true; generation += 1; node?.stop()
        await loading?.value
        if let preparing, let opened = try? await preparing.value { await opened.close() }
        await stopPairing()
    }
    func diagnostics() -> String {
        "DeskFuse Native Development\ncomponent=pairing\nphase=\(snapshot?.phase.rawValue ?? "idle")\nlocally_saved=\(localTrustCommitted)\nknown_peers=\(peers.count)\nerror=\(diagnosticError ?? "none")\n"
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
