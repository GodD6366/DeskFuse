import Combine
import Foundation
import Network
import Security
import UIKit

/// Use a device-only key for DeskFuse's existing certificate and trust protocol.
private extension NativeIdentity {
    @concurrent static func mobile(in directory: URL) async throws -> sending NativeIdentity {
        var directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)

        let tag = Data("cc.godd.deskfuse.ios.identity.v2".utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        let key: SecKey
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() {
            key = item as! SecKey
        } else if status == errSecItemNotFound {
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256,
                kSecPrivateKeyAttrs as String: [
                    kSecAttrApplicationTag as String: tag,
                    kSecAttrIsPermanent as String: true,
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                ] as [String: Any],
            ]
            guard let created = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else {
                throw IdentityError.keyCreation
            }
            key = created
        } else {
            throw IdentityError.security(status)
        }
        return try NativeIdentity(key: key, now: Date(), lifetime: 30 * 86_400)
    }
}

/// A mobile device only initiates a connection. Quick-share URLs are never accepted here.
@MainActor
final class MobileController: ObservableObject {
    enum Phase { case offline, browsing, pairing, connecting, ready, requesting, controlling, releasing }

    @Published private(set) var phase = Phase.offline
    @Published private(set) var nearby: [DiscoveredDevice] = []
    @Published private(set) var saved: [TrustedPeer] = []
    @Published private(set) var displays: [InputDisplayDescriptor] = []
    @Published private(set) var desktop: MobileDesktop?
    @Published private(set) var name = ""
    @Published private(set) var notice: String?
    @Published var displayID = ""

    var connected: Bool { [.ready, .requesting, .controlling, .releasing].contains(phase) }
    var busy: Bool { phase == .pairing || phase == .connecting }
    private let directory = URL.applicationSupportDirectory.appending(path: "DeskFuse", directoryHint: .isDirectory)
    private var identity: NativeIdentity?
    private var browser: NativeDiscovery?
    private var pairing: NativePairingNode?
    private var main: NativeMainNode?
    private var input: NativeInputController?
    private var topology: UInt64 = 0
    private var operation = UUID()
    private var deadline: Task<Void, Never>?
    private var isForeground = true

    func loadSaved() async {
        let token = operation
        do {
            let peers = try await PeerTrustAdministration.list(directory: directory)
            if operation == token { saved = peers }
        } catch {
            if operation == token { notice = "读不到本机配对记录。请解锁设备并重试。" }
        }
    }

    func setForeground(_ active: Bool) {
        isForeground = active
        if !active && phase != .offline { disconnect() }
    }

    func discover() {
        guard isForeground, !busy, !connected else { return }
        disconnect()
        let token = operation
        phase = .browsing
        Task {
            do {
                let local = try await NativeIdentity.mobile(in: directory)
                let peers = try await PeerTrustAdministration.list(directory: directory)
                guard operation == token else { return }
                identity = local
                saved = peers
                let discovery = NativeDiscovery(local: local.deviceID, enableLanProbe: false, lanEnableSubnetSweep: false)
                browser = discovery
                discovery.onDevices = { [weak self, weak discovery] devices in
                    guard let self, let discovery, self.browser === discovery, self.phase == .browsing else { return }
                    self.nearby = devices.filter { device in
                        switch device.purpose {
                        case .presence: false
                        case .pairing: !self.saved.contains { $0.deviceID == device.advertisedIdentity }
                        case .main: self.saved.contains { $0.deviceID == device.advertisedIdentity }
                        }
                    }
                }
                discovery.onFailure = { [weak self, weak discovery] _ in
                    guard let self, let discovery, self.browser === discovery, self.phase == .browsing else { return }
                    self.disconnect("请在系统设置中允许本地网络访问，再重新查找。")
                }
                discovery.start()
            } catch {
                if operation == token { disconnect("无法加载设备身份，请解锁后重新查找。") }
            }
        }
    }

    func select(_ device: DiscoveredDevice) {
        guard isForeground, phase == .browsing, let identity,
              nearby.contains(where: { $0.id == device.id && $0.advertisedIdentity == device.advertisedIdentity })
        else { return }
        let expected = device.advertisedIdentity
        let token = operation
        stopDiscovery()
        name = device.name
        notice = nil
        if device.purpose == .main, let trusted = saved.first(where: { $0.deviceID == expected }) {
            connect(trusted, endpoint: device.endpoint)
            return
        }
        guard device.purpose == .pairing else { disconnect(); return }
        phase = .pairing
        let deviceName = UIDevice.current.userInterfaceIdiom == .pad ? "DeskFuse iPad" : "DeskFuse iPhone"
        Task {
            do {
                let node = try await NativePairingNode.open(identity: identity, role: .initiator,
                    directory: directory, localName: deviceName)
                guard operation == token else { await node.close(); return }
                pairing = node
                node.onSnapshot = { [weak self, weak node] snapshot in
                    guard let self, let node, self.pairing === node else { return }
                    if let peer = snapshot.peer, peer != expected {
                        self.disconnect("电脑身份与所选设备不符，请重新查找。")
                    } else if snapshot.phase == .closed && self.phase == .pairing {
                        self.disconnect("配对已结束。请在电脑上重新开启添加设备。")
                    }
                }
                node.onLocalTrustCommitted = { [weak self, weak node] record in
                    guard let self, let node, self.pairing === node, record.deviceID == expected else { return }
                    self.saved.removeAll { $0.deviceID == expected }
                    self.saved.append(record)
                    self.notice = "配对已保存，正在等待电脑开放连接。"
                    self.waitForConnection(in: .pairing, failure: "配对已保存，请重新查找并连接已配对的电脑。")
                }
                node.onMainEndpoint = { [weak self, weak node] host, port in
                    guard let self, let node, self.pairing === node, self.phase == .pairing,
                          let remote = NWEndpoint.Port(rawValue: port), node.snapshot.localTrustCommitted,
                          let peer = self.saved.first(where: { $0.deviceID == expected }) else { return }
                    self.connect(peer, endpoint: .hostPort(host: host, port: remote))
                }
                try node.connect(endpoint: device.endpoint)
            } catch {
                if operation == token { disconnect("配对失败，请重新查找设备并在电脑上允许配对。") }
            }
        }
    }

    private func waitForConnection(in phase: Phase, failure: String) {
        deadline?.cancel()
        let token = operation
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, !Task.isCancelled, self.operation == token, self.phase == phase else { return }
            self.disconnect(failure)
        }
    }

    private func connect(_ peer: TrustedPeer, endpoint: NWEndpoint) {
        guard let identity else { disconnect(); return }
        phase = .connecting
        name = peer.name
        notice = nil
        let token = operation
        waitForConnection(in: .connecting, failure: "连接超时，请检查电脑的键鼠共享和网络状态。")
        Task {
            do {
                let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .inputReceipts, .remoteView],
                                                    required: [.heartbeat])
                let node = try await NativeMainNode.open(identity: identity, peer: peer.deviceID,
                    directory: directory, options: options, transport: .quic, tcpFallback: true)
                guard operation == token else { node.close(); return }
                main = node
                node.onSnapshot = { [weak self, weak node] snapshot in
                    guard let self, let node, self.main === node else { return }
                    switch snapshot.phase {
                    case .active:
                        guard self.phase == .connecting else { return }
                        self.deadline?.cancel()
                        self.pairing?.stop()
                        self.pairing = nil
                        if node.supportsRemoteView { self.desktop = MobileDesktop(main: node) }
                        self.phase = .ready
                    case .closed:
                        self.disconnect("电脑已断开。请检查键鼠共享和配对状态后重新连接。")
                    default: break
                    }
                }
                node.onInputLease = { [weak self, weak node] message in
                    guard let self, let node, self.main === node else { return }
                    switch message {
                    case let .targets(generation, displays):
                        guard generation > self.topology else { return }
                        if self.phase != .ready {
                            self.disconnect("电脑显示器已变更，请重新连接。")
                            return
                        }
                        self.topology = generation
                        self.displays = displays
                        self.displayID = displays.first?.id ?? ""
                    case let .request(id, _, _, _):
                        // A phone never acts as an input target.
                        Task { try? await node.sendInputLease(.denied(requestID: id, reason: .permissionDenied)) }
                    case .grant, .denied, .renewed, .revoked, .applied:
                        try self.input?.receive(message)
                    default: break
                    }
                }
                try node.connect(endpoint: endpoint)
            } catch {
                if operation == token { disconnect("连接失败，请确认电脑在线并开启键鼠共享。") }
            }
        }
    }

    func takeControl() {
        guard isForeground, phase == .ready, let main, main.isActive,
              let target = displays.first(where: { $0.id == displayID }) else { return }
        guard main.inputChannelsReady else { notice = "键鼠通道尚未就绪，请稍后重试。"; return }
        do {
            let source = try input ?? NativeInputController(main: main)
            input = source
            notice = nil
            source.motionRateLimit = 125
            source.onChanged = { [weak self, weak source] in
                guard let self, let source, self.input === source else { return }
                switch source.phase {
                case .requesting: self.phase = .requesting
                case .granted:
                    guard self.phase == .requesting, self.isForeground else { source.release(); return }
                    do { try source.begin(anchor: target.bounds.center) }
                    catch { self.disconnect("无法启动控制，请重新连接。") }
                case .controlling: self.phase = .controlling
                case .releasing: self.phase = .releasing
                case .idle:
                    self.phase = .ready
                    if source.denial != nil {
                        self.notice = "电脑未允许控制。请解锁电脑，检查是否已暂停接收或已有主控。Mac 还需允许辅助功能。"
                    } else if source.failure != nil {
                        self.notice = "控制已过期，请重新开始。"
                    }
                case .closed: self.disconnect("控制已中断，请重新连接。")
                }
            }
            phase = .requesting
            Task {
                guard self.input === source, phase == .requesting else { return }
                do { try await source.request(displayID: target.id, topologyGeneration: topology, bounds: target.bounds) }
                catch {
                    if self.input === source { disconnect("无法获得控制权限，请在电脑上检查键鼠共享。") }
                }
            }
        } catch { disconnect("键鼠通道不可用，请重新连接。") }
    }

    func endControl() {
        if phase == .requesting { disconnect(); return }
        if phase == .controlling { input?.release() }
    }

    func tap(_ control: InputControl) {
        guard isForeground, phase == .controlling, let input, input.canCapture else { return }
        do {
            try input.send(.press(control))
            try input.send(.release(control))
        } catch { disconnect("发送失败，控制已停止。") }
    }

    func move(_ delta: CGPoint, scroll: Bool) {
        guard isForeground, phase == .controlling, let input, input.canCapture else { return }
        do {
            if scroll { try input.move(scrollX: delta.x, scrollY: delta.y) }
            else { try input.move(dx: delta.x * 1.6, dy: delta.y * 1.6) }
        } catch { disconnect("连接已中断，控制已停止。") }
    }

    func forget(_ peer: TrustedPeer) {
        guard phase == .offline || phase == .browsing else { return }
        disconnect()
        let token = operation
        Task {
            do {
                let remaining = try await PeerTrustAdministration.forgetLocally(peer.deviceID, directory: directory)
                if operation == token { saved = remaining }
            } catch {
                if operation == token { notice = "暂时无法解除配对，请稍后重试。" }
            }
        }
    }

    private func stopDiscovery() {
        browser?.stop()
        browser = nil
        nearby = []
    }

    func disconnect(_ reason: String? = nil) {
        operation = UUID()
        deadline?.cancel()
        deadline = nil
        stopDiscovery()
        desktop?.disconnect()
        desktop = nil
        let oldInput = input
        let oldMain = main
        let oldPairing = pairing
        input = nil
        main = nil
        pairing = nil
        oldInput?.stop()
        oldMain?.close()
        oldPairing?.stop()
        identity = nil
        name = ""
        displays = []
        displayID = ""
        topology = 0
        phase = .offline
        notice = reason
    }
}
