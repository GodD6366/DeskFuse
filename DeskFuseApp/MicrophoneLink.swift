import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network

enum MicrophoneRoute: String, CaseIterable {
    case automatic = "自动"
    case bluetooth = "仅蓝牙"
    case lan = "仅局域网"
}

/// A dedicated peer link keeps the microphone available without a main
/// connection. Only one authenticated transport can own the audio pipeline.
@MainActor
final class MicrophoneLink {
    struct Configuration: Equatable {
        let peer: DeviceID
        let provider: Bool
        let route: MicrophoneRoute
        let host: String
        let input: String
    }

    let config: Configuration
    private let probe: Bool
    private let identity: NativeIdentity
    private let changed: (String, Bool, Bool, Float) -> Void
    private var bluetooth: NativeBluetoothChannel?
    private var listener: NWListener?
    private var socket: NWConnection?
    private var pendingWrites = 0
    private var retry: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var wire: BluetoothMicWire?
    private var buffer = Data()
    private var pipeline: NativeAudioPipeline?
    private var streamID: AudioSessionID?
    private var receivedMedia = false
    private var retryMediaAt: ContinuousClock.Instant?
    private var mediaIssue: String?
    private var droppedPackets = 0
    private var transport: String { usingLAN ? "TCP" : "RFCOMM" }
    private var lastRead = ContinuousClock.now
    private var lastPing = ContinuousClock.now
    private var usingLAN = false
    private var demand = false
    private var muted = false
    private var stopped = false
    private var epoch = 0
    private enum Event { case message(Data), reconcile, tick }
    private var events: AsyncStream<Event>.Continuation?
    private typealias Failure = BluetoothMicWire.Failure

    init(config: Configuration, identity: NativeIdentity, probe: Bool = false,
         changed: @escaping (String, Bool, Bool, Float) -> Void) {
        self.config = config
        self.probe = probe
        self.identity = identity
        self.changed = changed
    }

    func start() {
        attempt(lan: !probe && config.route != .bluetooth && (config.provider || !config.host.isEmpty))
    }

    func setDemand(_ value: Bool) {
        guard value != demand else { return }
        demand = value
        enqueue(.reconcile)
    }

    func setMuted(_ value: Bool) {
        muted = value
        enqueue(.reconcile)
    }

    func stop() {
        stopped = true
        retire()
    }

    private func retire() {
        epoch += 1
        retry?.cancel()
        monitor?.cancel()
        deadline?.cancel()
        events?.finish()
        events = nil
        worker?.cancel()
        listener?.cancel()
        listener = nil
        socket?.cancel()
        socket = nil
        let old = bluetooth
        bluetooth = nil
        old?.stop()
        wire = nil
        buffer = Data()
        pendingWrites = 0
        retryMediaAt = nil
        mediaIssue = nil
        droppedPackets = 0
        streamID = nil
        if let pipeline { Task { await pipeline.close() } }
        pipeline = nil
    }

    private func failed(_ status: String = "连接中断，正在重试") {
        guard !stopped else { return }
        DFLog.warning("audio", "link closed transport=\(transport) provider=\(config.provider) probe=\(probe) authenticated=\(wire?.authenticated == true) media=\(streamID != nil) reason=\(status)")
        let fallback = usingLAN && !config.provider && config.route == .automatic
        retire()
        changed(status, false, false, 0)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: fallback ? .milliseconds(150) : .seconds(2)) }
            catch { return }
            if fallback { self?.attempt(lan: false) } else { self?.start() }
        }
    }

    private func attempt(lan: Bool) {
        guard !stopped else { return }
        usingLAN = lan
        changed(config.provider ? "等待对方连接" : (lan ? "正在连接局域网" : "正在连接蓝牙"), false, false, 0)
        if lan {
            let parameters = NWParameters.tcp
            (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
            if config.provider {
                do {
                    let server = try NWListener(using: parameters, on: 49873)
                    listener = server
                    server.newConnectionHandler = { [weak self, weak server] connection in
                        MainActor.assumeIsolated {
                            guard let self, let server, self.listener === server, self.socket == nil,
                                  self.wire == nil else { connection.cancel(); return }
                            self.connect(connection)
                        }
                    }
                    server.stateUpdateHandler = { [weak self, weak server] state in
                        MainActor.assumeIsolated {
                            guard let self, let server, self.listener === server, case .failed = state else { return }
                            self.listener = nil
                            if self.bluetooth == nil && self.socket == nil { self.failed("局域网端口不可用") }
                        }
                    }
                    server.start(queue: .main)
                } catch {
                    if config.route == .lan { failed("局域网端口不可用"); return }
                }
            } else {
                connect(NWConnection(host: NWEndpoint.Host(config.host), port: 49873, using: parameters))
                return
            }
        }
        guard config.route != .lan else {
            if !lan { changed("请填写提供端的局域网地址", false, false, 0) }
            return
        }
        listenBluetooth()
    }

    private func listenBluetooth() {
        let channel = NativeBluetoothChannel(probe: probe)
        bluetooth = channel
        channel.start(provider: config.provider, onOpen: { [weak self, weak channel] in
            guard let self, let channel, self.bluetooth === channel else { return }
            self.socket?.cancel()
            self.socket = nil
            if self.probe { self.changed("蓝牙已连接，正在验证对方身份…", false, false, 0) }
            self.opened(lan: false)
        }, onData: { [weak self, weak channel] data in
            guard let self, let channel, self.bluetooth === channel else { return }
            self.receive(data)
        }, onClose: { [weak self, weak channel] in
            guard let self, let channel, self.bluetooth === channel else { return }
            if self.listener != nil && self.wire == nil {
                self.bluetooth = nil
                self.retry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if self?.listener != nil { self?.listenBluetooth() }
                }
            } else {
                self.failed(self.probe && !self.config.provider
                    ? "未找到测试服务，正在重试。请先在共享端开始测试。"
                    : "蓝牙已断开，请检查系统配对和权限")
            }
        })
    }

    private func timeout() {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.failed("连接超时，正在重试")
        }
    }

    private func connect(_ connection: NWConnection) {
        socket = connection
        timeout()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.socket === connection else { return }
                switch state {
                case .ready:
                    self.opened(lan: true)
                    self.read(connection)
                case .failed, .cancelled: self.failed()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak connection] data, _, end, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.socket === connection else { return }
                if let data { self.receive(data) }
                guard self.socket === connection else { return }
                if end || error != nil { self.failed() } else { self.read(connection) }
            }
        }
    }

    private func opened(lan: Bool) {
        usingLAN = lan
        listener?.cancel()
        listener = nil
        retry?.cancel()
        if lan {
            let old = bluetooth
            bluetooth = nil
            old?.stop()
        }
        timeout()
        do {
            let exchange = try BluetoothMicWire(identity: identity, peer: config.peer, provider: config.provider)
            wire = exchange
            try write(exchange.hello)
        } catch { failed() }
    }

    private func write(_ bytes: Data) throws {
        guard (1...2048).contains(bytes.count) else { throw Failure.invalidFrame }
        var size = UInt16(bytes.count).littleEndian
        let frame = withUnsafeBytes(of: &size) { Data($0) } + bytes
        if let socket {
            guard pendingWrites < 8 else { throw Failure.disconnected }
            pendingWrites += 1
            socket.send(content: frame, completion: .contentProcessed { [weak self, weak socket] error in
                MainActor.assumeIsolated {
                    guard let self, let socket, self.socket === socket else { return }
                    self.pendingWrites -= 1
                    if error != nil { self.failed() }
                }
            })
        } else if bluetooth?.send(frame) != true { throw Failure.disconnected }
    }

    private func send(_ message: Data) throws {
        guard let wire else { throw Failure.disconnected }
        try write(wire.seal(message))
    }

    private func receive(_ data: Data) {
        guard !stopped, let wire else { return }
        buffer.append(data)
        do {
            while buffer.count >= 2 {
                let count = buffer.prefix(2).withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self))) }
                guard (1...2048).contains(count) else { throw Failure.invalidFrame }
                guard buffer.count >= count + 2 else { return }
                let bytes = Data(buffer.dropFirst(2).prefix(count))
                buffer.removeFirst(count + 2)
                if wire.authenticated {
                    let message = try wire.open(bytes)
                    if probe {
                        guard message == Data([0]) else { throw Failure.invalidFrame }
                        // Allow the final asynchronous RFCOMM write to reach the peer.
                        stopped = true
                        deadline?.cancel()
                        changed("蓝牙测试通过，已验证对方身份并交换加密心跳。", true, false, 0)
                        return
                    }
                    lastRead = .now
                    if message != Data([0]) { enqueue(.message(message)) }
                    guard self.wire === wire else { return }
                } else if let proof = try wire.handshake(bytes) {
                    try write(proof)
                } else {
                    if probe {
                        try send(Data([0]))
                    } else {
                        try ready()
                    }
                }
            }
        } catch { failed("连接校验失败，请确认双方选择了彼此") }
    }

    private func recordDrop() {
        droppedPackets += 1
        if droppedPackets == 1 || droppedPackets.isMultiple(of: 100) {
            DFLog.warning("audio", "link backlog transport=\(transport) dropped=\(droppedPackets)")
        }
    }

    private func enqueue(_ event: Event) {
        guard let events, case .dropped = events.yield(event) else { return }
        switch event {
        case .tick: break
        case .message(let bytes) where !config.provider && bytes.first == 3: recordDrop()
        default: failed("控制消息积压，正在重连")
        }
    }

    private func ready() throws {
        deadline?.cancel()
        let session = try AudioPeerSession(peer: AudioPeerID(publicKeyHash: config.peer.spkiSHA256),
            mainSessionID: AudioSessionID.systemRandom().rawValue, generation: UInt64(epoch + 1), controlSessionID: UUID())
        DFLog.info("audio", "link ready transport=\(transport) provider=\(config.provider)")
        lastRead = .now
        lastPing = .now
        let current = epoch
        let audio = NativeAudioPipeline { [weak self] item in
            try await self?.transmit(item, epoch: current)
        }
        pipeline = audio
        let (stream, queue) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingOldest(12))
        events = queue
        worker = Task { [weak self] in
            do {
                try await audio.bind(session)
                await audio.setEnabled(true)
                await audio.setPeerAllowed(session.peer, allowed: true)
                for await event in stream {
                    guard let self, current == self.epoch else { return }
                    do {
                        try await self.process(event, audio: audio, session: session)
                    } catch let failure as Failure {
                        throw failure
                    } catch {
                        try Task.checkCancellation()
                        try await self.recoverMedia(audio, error: error)
                    }
                }
            } catch {
                if let self, current == self.epoch {
                    self.failed("通道读写或协议异常，正在重连")
                }
            }
        }
        enqueue(.reconcile)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, current == self.epoch else { return }
                if self.lastRead.duration(to: .now) > .seconds(7) {
                    self.failed("超过 7 秒未收到对端消息，正在重连")
                    return
                }
                // Heartbeats must not queue behind HAL startup or codec work.
                if self.lastPing.duration(to: .now) >= .seconds(2) {
                    do { try self.send(Data([0])) }
                    catch { self.failed("心跳发送失败，正在重连"); return }
                    self.lastPing = .now
                }
                self.enqueue(.tick)
            }
        }
    }

    private func transmit(_ item: NativeAudioTransmission, epoch: Int) throws {
        guard epoch == self.epoch, item.packet.sessionID == streamID, item.isAdmitted else { return }
        guard usingLAN ? pendingWrites < 6 : bluetooth?.canQueueAudio == true else {
            recordDrop()
            return
        }
        do { try send(Data([3]) + item.packet.encoded(maximumPacketBytes: 1400)) }
        catch { failed(); throw error }
    }

    private enum MediaIssue: Error { case remoteUnavailable, stalled }

    /// A capture, driver or render failure ends only this stream. The peer
    /// can request a fresh ID on the existing authenticated connection.
    private func recoverMedia(_ audio: NativeAudioPipeline, error: any Error) async throws {
        let wasStreaming = streamID != nil
        streamID = nil
        receivedMedia = false
        DFLog.warning("audio", "media reset transport=\(transport) provider=\(config.provider) error=\(type(of: error))")
        if config.provider {
            try send(Data([4]))
            mediaIssue = "请检查本机麦克风及权限"
        } else {
            if wasStreaming { try send(Data([2])) }
            mediaIssue = (error as? MediaIssue) == .remoteUnavailable ? "对方麦克风不可用" : "请检查虚拟麦克风及音频输入"
            retryMediaAt = .now + .seconds(5)
        }
        await audio.stop(direction: config.provider ? .capture : .playback, fade: false)
    }

    private func process(_ event: Event, audio: NativeAudioPipeline, session: AudioPeerSession) async throws {
        let parameters = try NativeAudioConnection.parameters(for: .tcp)
        switch event {
        case .tick:
            if let retryMediaAt, retryMediaAt <= .now {
                self.retryMediaAt = nil
                enqueue(.reconcile)
            }
        case .reconcile:
            if config.provider {
                await audio.setMuted(muted)
            } else if demand && streamID == nil && retryMediaAt == nil {
                mediaIssue = nil
                let id = AudioSessionID.systemRandom()
                _ = try await audio.preparePlayback(parameters: parameters, transport: .tcp,
                    sessionID: id, device: .virtualMicrophone())
                try Task.checkCancellation()
                try await audio.activate(direction: .playback, sessionID: id, mainSession: session)
                try Task.checkCancellation()
                guard demand else { await audio.stop(direction: .playback, fade: false); return }
                streamID = id
                receivedMedia = false
                var value = id.rawValue.littleEndian
                try send(Data([1]) + withUnsafeBytes(of: &value) { Data($0) })
            } else if !demand {
                retryMediaAt = nil
                mediaIssue = nil
                guard streamID != nil else { return }
                streamID = nil
                try send(Data([2]))
                await audio.stop(direction: .playback, fade: false)
            }
        case .message(let bytes):
            switch (config.provider, bytes.first) {
            case (true, 1) where bytes.count == 9 && streamID == nil:
                let raw = bytes.dropFirst().withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                let id = try AudioSessionID(rawValue: UInt64(littleEndian: raw))
                streamID = id
                mediaIssue = nil
                _ = try await audio.prepareCapture(parameters: parameters, transport: .tcp,
                    sessionID: id, deviceUID: config.input.isEmpty ? nil : config.input)
                try Task.checkCancellation()
                try await audio.activate(direction: .capture, sessionID: id, mainSession: session)
            case (true, 2) where bytes.count == 1:
                streamID = nil
                await audio.stop(direction: .capture, fade: false)
            case (false, 3):
                let packet = try AudioPacket.decode(Data(bytes.dropFirst()), parameters: parameters)
                if packet.sessionID == streamID && demand {
                    await audio.receive(packet, mainSession: session)
                    receivedMedia = true
                }
                return
            case (false, 4) where bytes.count == 1:
                guard streamID != nil else { return }
                throw MediaIssue.remoteUnavailable
            default: throw Failure.invalidFrame
            }
        }
        let snapshot = await audio.snapshot()
        try Task.checkCancellation()
        let state = config.provider ? snapshot.source : snapshot.sink
        guard streamID == nil || state?.phase == .active else { throw MediaIssue.stalled }
        let active = streamID != nil && (config.provider || receivedMedia)
        let label = usingLAN ? "局域网" : "蓝牙"
        let phase = active ? (config.provider ? "正在发送声音" : "正在接收声音")
            : (streamID == nil ? "已连接，待命中" : "正在请求远端麦克风")
        changed(label + " · " + (mediaIssue ?? phase), true, active, config.provider ? snapshot.captureLevel : snapshot.playbackLevel)
    }
}

extension NativeAudioPlaybackDevice {
    static func virtualMicrophone() -> Self {
        let publisher = NativeVirtualMicrophonePublisher()
        return NativeAudioPlaybackDevice(open: { grant in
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
    }
}
