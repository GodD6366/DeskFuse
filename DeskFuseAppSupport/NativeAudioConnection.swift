import DeskFuseCore
import Dispatch
import Foundation

public enum NativeAudioConnectionError: LocalizedError, Sendable {
    case unavailable, closed, permissionRequired, receivingDisabled, captureDisabled
    case playbackUnavailable, busy, rejected(AudioControlReason), timeout

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "音频通道暂不可用，请确认连接正常后重试。"
        case .closed:
            return "音频连接已关闭，请重新连接后再试。"
        case .permissionRequired:
            return "尚未获得本机麦克风权限，请在系统设置中允许 DeskFuse 访问麦克风。"
        case .receivingDisabled:
            return "本机已关闭麦克风共享功能。"
        case .captureDisabled:
            return "本机已关闭麦克风共享功能。"
        case .playbackUnavailable:
            return "本机虚拟麦克风驱动未就绪，请先安装虚拟麦克风或重启系统音频服务。"
        case .busy:
            return "麦克风共享已在运行中，请先停止当前会话。"
        case .timeout:
            return "等待对端响应超时，请确认对方在线后重试。"
        case let .rejected(reason):
            switch reason {
            case .featureDisabled:
                return "对端关闭了麦克风共享功能，请在对端设置中打开。"
            case .endpointNotPermitted:
                return "对端缺少麦克风权限或虚拟麦克风未就绪，请在对端检查权限和驱动。"
            case .directionBusy:
                return "对端麦克风当前正被其他设备占用。"
            case .codecUnavailable, .parametersUnsupported:
                return "两端音频参数不兼容，请确保两端均为最新版本。"
            case .peerNotTrusted:
                return "对端未信任当前设备。"
            case .authorizationRevoked:
                return "对端已撤销麦克风共享许可。"
            default:
                return "对端拒绝了音频请求（\(reason.rawValue)）。"
            }
        }
    }
}

public struct NativeAudioConnectionSnapshot: Sendable, Equatable {
    public let captureAllowed: Bool
    public let receivingAllowed: Bool
    public let capture: AudioSessionPhase?
    public let playback: AudioSessionPhase?
    public let muted: Bool
    public let error: String?
    public let captureLevel: Float
    public let playbackLevel: Float
    public let playbackReaderAttached: Bool

    public func differsOnlyInAudioLevels(from other: Self) -> Bool {
        captureAllowed == other.captureAllowed
            && receivingAllowed == other.receivingAllowed
            && capture == other.capture
            && playback == other.playback
            && muted == other.muted
            && error == other.error
            && playbackReaderAttached == other.playbackReaderAttached
    }

    public init(
        captureAllowed: Bool,
        receivingAllowed: Bool,
        capture: AudioSessionPhase?,
        playback: AudioSessionPhase?,
        muted: Bool,
        error: String?,
        captureLevel: Float = 0,
        playbackLevel: Float = 0,
        playbackReaderAttached: Bool = false
    ) {
        self.captureAllowed = captureAllowed
        self.receivingAllowed = receivingAllowed
        self.capture = capture
        self.playback = playback
        self.muted = muted
        self.error = error
        self.captureLevel = captureLevel
        self.playbackLevel = playbackLevel
        self.playbackReaderAttached = playbackReaderAttached
    }
}

/// One trusted main's audio owner. Local consent is per connection and defaults
/// off. No permission prompt, hardware open or shared memory operation happens
/// until an explicitly allowed direction has completed Control negotiation.
@MainActor
public final class NativeAudioConnection {
    private struct Run {
        let request: AudioControlMessage
        let locallyRequested: Bool
        let startedAt: UInt64
        var phase: AudioSessionPhase = .negotiating
        var prepared = false
        var receivedFirstPacket = false
    }
    public var onChanged: @MainActor (NativeAudioConnectionSnapshot) -> Void = { _ in } {
        didSet { lastPublishedSnapshot = nil }
    }
    private var lastPublishedSnapshot: NativeAudioConnectionSnapshot?
    private let main: NativeMainNode
    private let control: ControlBinding
    private let binding: AudioPeerSession
    private let transport: AudioTransportKind
    private let pipeline: NativeAudioPipeline
    private let playbackDevice: NativeAudioPlaybackDevice?
    private let capturePermission: @Sendable () -> NativeAudioPermission
    private var inputDeviceUID: String?
    private var tracker = AudioControlTracker()
    private var runs: [AudioDirection: Run] = [:]
    private var stopTasks: [AudioDirection: Task<Void, Never>] = [:]
    private var responses: [UInt32: (request: AudioControlMessage, response: AudioControlMessage)] = [:]
    private var controlQueue: [AudioControlMessage] = []
    private var controlWorker: Task<Void, Never>?
    private var mediaQueue: [(AudioPacket, UInt64)] = []
    private var mediaWorker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var environment: NativeAudioEnvironmentObserver?
    private var closeToken: UUID?
    private var stopped = false
    private var captureAllowed = false
    private var receivingAllowed = false
    private var muted = false
    private static let mediaClosedErrorMessage = "音频通道已关闭，可重新发起音频；主连接仍保留。"
    private var lastError: String?
    private var lastMediaClosedSessions: Set<AudioSessionID> = []
    private var captureLevel: Float = 0
    private var playbackLevel: Float = 0
    private var playbackReaderAttached = false

    public static func open(main: NativeMainNode, playbackDevice: NativeAudioPlaybackDevice? = nil,
                            inputDeviceUID: String? = nil) async throws -> NativeAudioConnection {
        try await open(main: main, playbackDevice: playbackDevice, inputDeviceUID: inputDeviceUID,
                       capturePermission: { NativeAudioCapture.microphonePermission },
                       makeCapture: { try NativeAudioCapture(configuration: $0) })
    }

    static func open(main: NativeMainNode, playbackDevice: NativeAudioPlaybackDevice? = nil,
                     inputDeviceUID: String? = nil,
                     capturePermission: @escaping @Sendable () -> NativeAudioPermission,
                     makeCapture: @escaping @Sendable (NativeAudioCaptureConfiguration) throws -> any NativeAudioCaptureDevice) async throws -> NativeAudioConnection {
        let owner = try NativeAudioConnection(main: main, playbackDevice: playbackDevice, inputDeviceUID: inputDeviceUID,
                                              capturePermission: capturePermission, makeCapture: makeCapture)
        do {
            try await owner.pipeline.bind(owner.binding)
            await owner.pipeline.setEnabled(true)
            await owner.pipeline.setPeerAllowed(owner.binding.peer, allowed: true)
            guard !owner.stopped, owner.current else { throw NativeAudioConnectionError.closed }
            try owner.start()
            return owner
        } catch { await owner.close(); throw error }
    }

    private init(main: NativeMainNode, playbackDevice: NativeAudioPlaybackDevice?, inputDeviceUID: String?,
                 capturePermission: @escaping @Sendable () -> NativeAudioPermission,
                 makeCapture: @escaping @Sendable (NativeAudioCaptureConfiguration) throws -> any NativeAudioCaptureDevice) throws {
        guard main.isActive, main.audioAvailable, let control = main.snapshot.binding,
              let transport = main.audioTransportKind else { throw NativeAudioConnectionError.unavailable }
        self.main = main; self.control = control; self.transport = transport
        binding = try AudioPeerSession(peer: AudioPeerID(deviceID: main.snapshot.peer), control: control)
        self.playbackDevice = playbackDevice; self.inputDeviceUID = inputDeviceUID
        self.capturePermission = capturePermission
        tracker.bind(control)
        pipeline = NativeAudioPipeline(makeCapture: makeCapture) { [weak main] transmission in
            try await MainActor.run {
                guard let main, main.isActive, main.snapshot.binding == control,
                      transmission.isAdmitted else { throw NativeAudioConnectionError.closed }
                guard main.audioMediaStatus.channelOpen else { return }
                try main.sendAudioPacket(transmission.packet.encoded(maximumPacketBytes: transmission.grant.parameters.maximumPacketBytes))
            }
        }
    }

    public var snapshot: NativeAudioConnectionSnapshot {
        .init(captureAllowed: captureAllowed, receivingAllowed: receivingAllowed,
              capture: runs[.capture]?.phase, playback: runs[.playback]?.phase,
              muted: muted, error: lastError, captureLevel: muted ? 0 : captureLevel,
              playbackLevel: playbackLevel, playbackReaderAttached: playbackReaderAttached)
    }
    private var current: Bool { main.isActive && main.snapshot.binding == control }
    private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private func changed() {
        let next = snapshot
        guard next != lastPublishedSnapshot else { return }
        lastPublishedSnapshot = next
        onChanged(next)
    }

    private func ensurePollTimer() {
        guard !stopped, !runs.isEmpty, timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped, !self.runs.isEmpty else {
                    self?.timer = nil
                    return
                }
                let interval = self.runs.values.contains(where: { $0.phase == .active }) ? 50 : 100
                do { try await Task.sleep(for: .milliseconds(interval)) } catch { return }
                guard !self.stopped else { return }
                await self.poll()
            }
        }
    }

    private func stopPollTimerIfIdle() {
        if runs.isEmpty {
            timer?.cancel()
            timer = nil
        }
    }

    private func start() throws {
        closeToken = try main.observeClose { [weak self] _ in self?.beginClose() }
        main.onAudioControl = { [weak self] message in self?.enqueue(message) }
        main.onAudioPacket = { [weak self] bytes, time in self?.receiveMedia(bytes, arrival: time) }
        main.onAudioMediaClosed = { [weak self] _ in
            guard let self, !self.runs.isEmpty else { return }
            if self.lastMediaClosedSessions.count >= 16 {
                self.lastMediaClosedSessions.removeAll()
            }
            self.lastMediaClosedSessions.formUnion(self.runs.values.map(\.request.mediaSessionID))
            self.stopAll(reason: .transportLost)
            self.lastError = Self.mediaClosedErrorMessage
            self.changed()
        }
        let observer = NativeAudioEnvironmentObserver { [weak self] _ in
            guard let self, !self.runs.isEmpty else { return }
            // Consent stays as the App policy set it; the receiver re-requests
            // while an app still reads the virtual microphone.
            self.stopAll(reason: .authorizationRevoked)
            self.lastError = "音频设备或系统状态变化，麦克风共享已暂停；应用再次使用麦克风时会自动恢复。"
            self.changed()
        }
        try observer.start(); environment = observer
    }

    private func updateAudioStandby() {
        if current { main.setAudioStandby(captureAllowed || receivingAllowed) }
    }

    /// Consent is not persisted or copied to another main session. Enabling
    /// capture permits an authenticated peer's receive request to start this
    /// microphone, so callers must label that effect explicitly.
    public func setCaptureAllowed(_ allowed: Bool) {
        guard !stopped else { return }
        captureAllowed = allowed
        updateAudioStandby()
        if !allowed { stop(.capture, reason: .authorizationRevoked) }
        changed()
    }
    public func setReceivingAllowed(_ allowed: Bool) {
        guard !stopped else { return }
        receivingAllowed = allowed
        updateAudioStandby()
        if !allowed { stop(.playback, reason: .authorizationRevoked) }
        changed()
    }
    public func setMuted(_ value: Bool) async {
        guard !stopped else { return }
        muted = value
        await pipeline.setMuted(value)
        if !stopped { changed() }
    }
    public func selectInputDevice(_ uid: String?) {
        guard !stopped else { return }
        stop(.capture, reason: .localStop)
        inputDeviceUID = uid
        changed()
    }

    public func request(_ direction: AudioDirection) async throws {
        guard !stopped, current else { throw NativeAudioConnectionError.closed }
        lastError = nil
        try requirePermission(direction)
        guard runs[direction] == nil else { throw NativeAudioConnectionError.busy }
        let parameters = try Self.parameters(for: transport)
        let request = try tracker.makeRequest(direction: direction, transport: transport,
            mediaSessionID: .systemRandom(), parameters: parameters, nowNanos: now())
        runs[direction] = Run(request: request, locallyRequested: true, startedAt: now())
        DFLog.info("audio", "requested direction=\(direction) transport=\(transport) channelOpen=\(main.audioMediaStatus.channelOpen)")
        ensurePollTimer()
        changed()
        do {
            try await prepare(direction, request: request)
            guard admitted(direction, request: request) else { throw NativeAudioConnectionError.closed }
            try await main.sendAudioControl(request) { self.admitted(direction, request: request) }
            guard admitted(direction, request: request) else { throw NativeAudioConnectionError.closed }
        } catch {
            if runs[direction]?.request.mediaSessionID == request.mediaSessionID {
                stop(direction, reason: .localStop); record(error)
            }
            throw error
        }
    }

    public func stop(_ direction: AudioDirection) { stop(direction, reason: .localStop); changed() }

    public func clearError() {
        guard lastError != nil else { return }
        lastError = nil
        changed()
    }

    private func requirePermission(_ direction: AudioDirection) throws {
        if direction == .capture {
            guard captureAllowed else { throw NativeAudioConnectionError.captureDisabled }
            guard capturePermission() == .authorized else { throw NativeAudioConnectionError.permissionRequired }
        } else {
            guard receivingAllowed else { throw NativeAudioConnectionError.receivingDisabled }
            guard playbackDevice != nil else { throw NativeAudioConnectionError.playbackUnavailable }
        }
    }
    private func admitted(_ direction: AudioDirection, request: AudioControlMessage) -> Bool {
        !stopped && current && runs[direction]?.request == request &&
        (direction == .capture ? captureAllowed : receivingAllowed)
    }

    private func prepare(_ direction: AudioDirection, request: AudioControlMessage) async throws {
        guard let parameters = request.parameters else { throw AudioControlError.invalidParameters }
        if let pendingStop = stopTasks[direction] {
            await pendingStop.value
            guard admitted(direction, request: request) else {
                throw NativeAudioConnectionError.closed
            }
        }
        do {
            if direction == .capture {
                _ = try await pipeline.prepareCapture(parameters: parameters, transport: transport,
                    sessionID: request.mediaSessionID, deviceUID: inputDeviceUID)
            } else {
                guard let playbackDevice else { throw NativeAudioConnectionError.playbackUnavailable }
                _ = try await pipeline.preparePlayback(parameters: parameters, transport: transport,
                    sessionID: request.mediaSessionID, device: playbackDevice)
            }
            guard admitted(direction, request: request) else {
                await pipeline.stop(direction: direction, sessionID: request.mediaSessionID)
                throw NativeAudioConnectionError.closed
            }
            runs[direction]?.prepared = true
            if direction == .capture { await pipeline.setMuted(muted) }
        } catch { throw error }
    }

    private func activate(_ direction: AudioDirection, request: AudioControlMessage) async throws {
        guard admitted(direction, request: request) else { throw NativeAudioConnectionError.closed }
        let state = await pipeline.snapshot()
        guard admitted(direction, request: request),
              let grant = (direction == .capture ? state.source : state.sink)?.grant,
              grant.audioSessionID == request.mediaSessionID else { throw NativeAudioConnectionError.closed }
        try main.armAudio(AudioMediaBinding(grant: grant, control: control))
        do {
            try await pipeline.activate(direction: direction, sessionID: request.mediaSessionID, mainSession: binding)
            guard admitted(direction, request: request) else {
                await pipeline.stop(direction: direction, sessionID: request.mediaSessionID)
                throw NativeAudioConnectionError.closed
            }
            if direction == .capture { await pipeline.setMuted(muted) }
            guard admitted(direction, request: request) else { throw NativeAudioConnectionError.closed }
            runs[direction]?.phase = .active; lastError = nil; changed()
            DFLog.info("audio", "active direction=\(direction) transport=\(transport)")
        } catch {
            if runs[direction]?.request == request { main.disarmAudio(direction: direction) }
            throw error
        }
    }

    private func enqueue(_ message: AudioControlMessage) {
        guard !stopped else { return }
        guard controlQueue.count < 16 else { stopAll(reason: .protocolViolation); record(AudioControlError.directionBusy); return }
        controlQueue.append(message)
        guard controlWorker == nil else { return }
        controlWorker = Task { [weak self] in
            guard let self else { return }
            defer { self.controlWorker = nil }
            while !self.stopped, !Task.isCancelled, !self.controlQueue.isEmpty {
                let next = self.controlQueue.removeFirst()
                do { try await self.receive(next) }
                catch { if !self.stopped { self.record(error) } }
            }
        }
    }

    private func receive(_ message: AudioControlMessage) async throws {
        guard !stopped, current else { return }
        switch try tracker.receive(message, nowNanos: now()) {
        case let .request(request):
            let direction: AudioDirection = request.direction == .capture ? .playback : .capture
            var accepted = false
            do {
                guard request.transport == transport, request.endpoint == .virtualMicrophone else { throw NativeAudioConnectionError.unavailable }
                try requirePermission(direction)
                guard runs[direction] == nil else { throw NativeAudioConnectionError.busy }
                runs[direction] = Run(request: request, locallyRequested: false, startedAt: now())
                ensurePollTimer()
                lastError = nil
                changed()
                try await prepare(direction, request: request)
                let response = try AudioControlMessage.accepting(request)
                remember(request, response: response)
                try await main.sendAudioControl(response) { self.admitted(direction, request: request) }
                accepted = true
                try await activate(direction, request: request)
            } catch {
                let reason = Self.failureReason(for: error)
                if runs[direction]?.request == request {
                    stop(direction, reason: accepted ? reason : .localStop, notify: accepted)
                }
                // Accepted is terminal. A later device failure is followed by
                // Stop, never a contradictory second response to this request.
                if accepted { throw error }
                let response = try AudioControlMessage.rejecting(request, reason: reason)
                remember(request, response: response)
                if !stopped, current { try await main.sendAudioControl(response) { !self.stopped && self.current } }
                throw error
            }
        case let .duplicateRequest(request):
            guard let cached = responses[request.requestID], cached.request == request else { return }
            // An accepted response for a stopped session cannot revive it.
            if cached.response.accepted, !runs.values.contains(where: { $0.request == request }) { return }
            try await main.sendAudioControl(cached.response) { !self.stopped && self.current }
        case let .response(response):
            let direction = response.direction
            guard let run = runs[direction], run.locallyRequested,
                  run.request.requestID == response.requestID,
                  run.request.mediaSessionID == response.mediaSessionID else { return }
            guard response.accepted else {
                stop(direction, reason: .remoteStop)
                throw NativeAudioConnectionError.rejected(response.reason)
            }
            do { try await activate(direction, request: run.request) }
            catch { stop(direction, reason: Self.failureReason(for: error)); throw error }
        case let .stop(message):
            var matched = false
            for direction in AudioDirection.allCases {
                guard let run = runs[direction], run.request.requestID == message.requestID,
                      run.request.direction == message.direction, run.request.transport == message.transport,
                      run.request.endpoint == message.endpoint, run.request.mediaSessionID == message.mediaSessionID else { continue }
                matched = true
                stop(direction, reason: .remoteStop, notify: false)
                if let remoteError = Self.remoteStopError(for: message.reason) {
                    lastError = remoteError
                }
            }
            if !matched, lastMediaClosedSessions.remove(message.mediaSessionID) != nil {
                if let remoteError = Self.remoteStopError(for: message.reason) {
                    lastError = remoteError
                } else if lastError == Self.mediaClosedErrorMessage {
                    lastError = nil
                }
            }
        case .duplicateState: break
        case .expiredResponse: throw NativeAudioConnectionError.timeout
        }
        changed()
    }

    private func remember(_ request: AudioControlMessage, response: AudioControlMessage) {
        if responses.count >= 16, responses[request.requestID] == nil { responses.removeAll() }
        responses[request.requestID] = (request, response)
    }

    private func receiveMedia(_ bytes: Data, arrival: UInt64) {
        guard !stopped, let run = runs[.playback], run.phase == .active,
              let parameters = run.request.parameters,
              let packet = try? AudioPacket.decode(bytes, parameters: parameters,
                                                   maximumPacketBytes: parameters.maximumPacketBytes),
              packet.sessionID == run.request.mediaSessionID else { return }
        if !run.receivedFirstPacket, arrival >= run.startedAt {
            runs[.playback]?.receivedFirstPacket = true
            DFLog.info("audio", "first packet requestToPacketMs=\((arrival - run.startedAt) / 1_000_000)")
        }
        if mediaQueue.count >= 64 { mediaQueue.removeFirst() }
        mediaQueue.append((packet, arrival))
        guard mediaWorker == nil else { return }
        mediaWorker = Task { [weak self] in
            guard let self else { return }
            defer { self.mediaWorker = nil }
            while !self.stopped, !Task.isCancelled, !self.mediaQueue.isEmpty {
                let (packet, arrival) = self.mediaQueue.removeFirst()
                guard let current = self.runs[.playback], current.request.mediaSessionID == packet.sessionID,
                      self.now() >= arrival, self.now() - arrival <= 250_000_000 else { continue }
                _ = await self.pipeline.receive(packet, mainSession: self.binding, arrivalNanos: arrival)
            }
        }
    }

    private func poll() async {
        guard !stopped, current else { beginClose(); return }
        guard !runs.isEmpty else { stopPollTimerIfIdle(); return }
        for timeout in tracker.tick(nowNanos: now()) {
            if runs[timeout.direction]?.request.mediaSessionID == timeout.mediaSessionID {
                stop(timeout.direction, reason: .timeout); lastError = "音频协商超时，请重试。"
            }
        }
        let observedRuns = runs
        let value = await pipeline.snapshot()
        guard !stopped else { return }
        for direction in AudioDirection.allCases {
            guard let run = observedRuns[direction], runs[direction]?.request == run.request else { continue }
            let state = direction == .capture ? value.source : value.sink
            if run.prepared && (state == nil || state?.phase == .closed) {
                stop(direction, reason: .mediaStalled)
                lastError = value.lastFailure ?? "音频已停止，请检查设备和连接后重试。"
            } else if now() - run.startedAt >= AudioControlTracker.requestTimeoutNanos && run.phase == .negotiating {
                stop(direction, reason: .timeout); lastError = "音频协商超时，请重试。"
            } else if run.phase == .active {
                if direction == .capture {
                    captureLevel = value.captureLevel
                } else {
                    playbackLevel = value.playbackLevel
                    playbackReaderAttached = value.playbackReaderAttached
                }
            }
        }
        changed()
        stopPollTimerIfIdle()
    }

    private func stop(_ direction: AudioDirection, reason: AudioControlReason, notify: Bool = true) {
        guard let run = runs.removeValue(forKey: direction) else { return }
        DFLog.info("audio", "stopped direction=\(direction) reason=\(reason) localRequest=\(run.locallyRequested)")
        stopPollTimerIfIdle()
        tracker.cancel(direction: direction)
        if direction == .playback {
            mediaQueue.removeAll()
            playbackLevel = 0
            playbackReaderAttached = false
        } else {
            captureLevel = 0
        }
        let previousStop = stopTasks[direction]
        let pipeline = self.pipeline
        let sessionID = run.request.mediaSessionID
        let stopMessage: AudioControlMessage? = (notify && !stopped && current)
            ? (try? AudioControlMessage.stop(requestID: run.request.requestID,
                direction: run.request.direction, transport: transport,
                mediaSessionID: run.request.mediaSessionID, reason: reason))
            : nil
        if stopMessage == nil {
            main.disarmAudio(direction: direction, reason: .manualStop)
        }
        stopTasks[direction] = Task { [weak self] in
            await previousStop?.value
            if let self, let stopMessage {
                if !self.stopped, self.current {
                    try? await self.main.sendAudioControl(stopMessage) { !self.stopped && self.current }
                }
                if self.runs[direction]?.phase != .active {
                    self.main.disarmAudio(direction: direction, reason: .manualStop)
                }
            }
            await pipeline.stop(direction: direction, sessionID: sessionID)
        }
    }

    private static func failureReason(for error: any Error) -> AudioControlReason {
        if let error = error as? NativeAudioConnectionError {
            switch error {
            case .captureDisabled, .receivingDisabled: return .featureDisabled
            case .busy: return .directionBusy
            case .permissionRequired, .playbackUnavailable: return .endpointNotPermitted
            default: return .parametersUnsupported
            }
        }
        if error is NativeAudioCaptureError || error is NativeVirtualMicrophoneError {
            return .endpointNotPermitted
        }
        if case .codecUnavailable = error as? AudioDomainError {
            return .codecUnavailable
        }
        if case .codecRejected = error as? AudioDomainError {
            return .codecUnavailable
        }
        return .mediaStalled
    }

    private static func remoteStopError(for reason: AudioControlReason) -> String? {
        switch reason {
        case .endpointNotPermitted:
            return "对端麦克风不可用或缺少权限，请在对端检查麦克风权限与输入设备。"
        case .featureDisabled:
            return "对端已关闭麦克风共享功能，请在对端设置中打开。"
        case .directionBusy:
            return "对端麦克风当前正被其他设备占用。"
        case .codecUnavailable, .parametersUnsupported:
            return "对端音频编解码或参数不可用，请确认两端均为最新版本。"
        case .mediaStalled:
            return "对端麦克风采集中断，请检查输入设备后重试。"
        case .transportLost:
            return "音频传输通道已断开，请重试。"
        case .authorizationRevoked:
            return "对端音频设备或状态变化，麦克风共享已暂停。"
        case .timeout:
            return "音频会话超时，请重试。"
        default:
            return nil
        }
    }
    private func stopAll(reason: AudioControlReason) {
        for direction in AudioDirection.allCases { stop(direction, reason: reason) }
    }
    private func record(_ error: any Error) {
        DFLog.warning("audio", "errorType=\(type(of: error)) reason=\(Self.failureReason(for: error))")
        lastError = String(error.localizedDescription.prefix(512))
        changed()
    }

    private func beginClose() {
        guard !stopped else { return }
        stopAll(reason: .mainSessionChanged)
        stopped = true; captureAllowed = false; receivingAllowed = false
        updateAudioStandby()
        environment?.stop(); environment = nil
        timer?.cancel(); timer = nil
        controlWorker?.cancel(); mediaWorker?.cancel()
        controlQueue.removeAll(); mediaQueue.removeAll(); responses.removeAll(); lastMediaClosedSessions.removeAll(); tracker.reset()
        main.onAudioControl = { _ in }; main.onAudioPacket = { _, _ in }; main.onAudioMediaClosed = { _ in }
        if let closeToken { main.removeCloseObserver(closeToken) }; closeToken = nil
        let pipeline = self.pipeline
        Task { await pipeline.close() }
        changed()
    }
    public func close() async {
        beginClose()
        for task in stopTasks.values {
            await task.value
        }
        stopTasks.removeAll()
        await pipeline.close()
    }

    public static func parameters(for transport: AudioTransportKind) throws -> AudioSessionParameters {
        let budget = AudioTransportBudget.standard(for: transport)
        return try AudioSessionParameters(channels: 1, frameDuration: budget.frameDuration,
            bitrate: 32_000, maximumPacketBytes: transport == .quic ? 1100 : 1400,
            minimumJitterDelayNanos: budget.minimumDelayNanos, initialJitterDelayNanos: budget.initialDelayNanos,
            maximumJitterDelayNanos: budget.maximumDelayNanos)
    }
}

/// Orders online peers so offline devices are never shown, and when multiple
/// peers are online, surfaces the currently active peer followed by the most
/// recently used online peer.
public enum OnlinePeerRecencySelector {
    public struct Spotlight: Equatable, Sendable {
        public let orderedOnlineIDs: [String]
        public let activeID: String?
        public let recentID: String?

        public var featuredIDs: [String] {
            Array(orderedOnlineIDs.prefix(2))
        }
    }

    public static func order(
        onlineIDs: [String],
        activeID: String? = nil,
        preferredID: String? = nil,
        recentIDs: [String] = []
    ) -> [String] {
        let onlineSet = Set(onlineIDs)
        var ordered: [String] = []
        var seen = Set<String>()

        func appendIfOnline(_ candidate: String?) {
            guard let candidate, !candidate.isEmpty,
                  onlineSet.contains(candidate),
                  seen.insert(candidate).inserted else { return }
            ordered.append(candidate)
        }

        appendIfOnline(activeID)
        appendIfOnline(preferredID)
        for recent in recentIDs {
            appendIfOnline(recent)
        }
        for id in onlineIDs {
            appendIfOnline(id)
        }
        return ordered
    }

    public static func spotlight(
        onlineIDs: [String],
        activeID: String? = nil,
        preferredID: String? = nil,
        recentIDs: [String] = []
    ) -> Spotlight {
        let ordered = order(
            onlineIDs: onlineIDs,
            activeID: activeID,
            preferredID: preferredID,
            recentIDs: recentIDs
        )
        let resolvedActive: String? = {
            if let activeID, !activeID.isEmpty, ordered.contains(activeID) {
                return activeID
            }
            return ordered.first
        }()
        let resolvedRecent = ordered.first { $0 != resolvedActive }
        return Spotlight(
            orderedOnlineIDs: ordered,
            activeID: resolvedActive,
            recentID: resolvedRecent
        )
    }
}
