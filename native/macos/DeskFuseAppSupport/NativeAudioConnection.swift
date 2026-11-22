import DeskFuseCore
import Dispatch
import Foundation

public enum NativeAudioConnectionError: Error, Sendable {
    case unavailable, closed, permissionRequired, receivingDisabled, captureDisabled
    case playbackUnavailable, busy, rejected(AudioControlReason), timeout
}

public struct NativeAudioConnectionSnapshot: Sendable {
    public let captureAllowed: Bool
    public let receivingAllowed: Bool
    public let capture: AudioSessionPhase?
    public let playback: AudioSessionPhase?
    public let muted: Bool
    public let error: String?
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
    }
    public var onChanged: @MainActor (NativeAudioConnectionSnapshot) -> Void = { _ in }
    private let main: NativeMainNode
    private let control: ControlBinding
    private let binding: AudioPeerSession
    private let transport: AudioTransportKind
    private let pipeline: NativeAudioPipeline
    private let playbackDevice: NativeAudioPlaybackDevice?
    private var inputDeviceUID: String?
    private var tracker = AudioControlTracker()
    private var runs: [AudioDirection: Run] = [:]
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
    private var lastError: String?

    public static func open(main: NativeMainNode, playbackDevice: NativeAudioPlaybackDevice? = nil,
                            inputDeviceUID: String? = nil) async throws -> NativeAudioConnection {
        let owner = try NativeAudioConnection(main: main, playbackDevice: playbackDevice, inputDeviceUID: inputDeviceUID)
        do {
            try await owner.pipeline.bind(owner.binding)
            await owner.pipeline.setEnabled(true)
            await owner.pipeline.setPeerAllowed(owner.binding.peer, allowed: true)
            guard !owner.stopped, owner.current else { throw NativeAudioConnectionError.closed }
            try owner.start()
            return owner
        } catch { await owner.close(); throw error }
    }

    private init(main: NativeMainNode, playbackDevice: NativeAudioPlaybackDevice?, inputDeviceUID: String?) throws {
        guard main.isActive, main.audioAvailable, let control = main.snapshot.binding,
              let transport = main.audioTransportKind else { throw NativeAudioConnectionError.unavailable }
        self.main = main; self.control = control; self.transport = transport
        binding = try AudioPeerSession(peer: AudioPeerID(deviceID: main.snapshot.peer), control: control)
        self.playbackDevice = playbackDevice; self.inputDeviceUID = inputDeviceUID
        tracker.bind(control)
        pipeline = NativeAudioPipeline { [weak main] transmission in
            try await MainActor.run {
                guard let main, main.isActive, main.snapshot.binding == control,
                      transmission.isAdmitted else { throw NativeAudioConnectionError.closed }
                try main.sendAudioPacket(transmission.packet.encoded(maximumPacketBytes: transmission.grant.parameters.maximumPacketBytes))
            }
        }
    }

    public var snapshot: NativeAudioConnectionSnapshot {
        .init(captureAllowed: captureAllowed, receivingAllowed: receivingAllowed,
              capture: runs[.capture]?.phase, playback: runs[.playback]?.phase,
              muted: muted, error: lastError)
    }
    private var current: Bool { main.isActive && main.snapshot.binding == control }
    private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private func changed() { onChanged(snapshot) }

    private func start() throws {
        closeToken = try main.observeClose { [weak self] _ in self?.beginClose() }
        main.onAudioControl = { [weak self] message in self?.enqueue(message) }
        main.onAudioPacket = { [weak self] bytes, time in self?.receiveMedia(bytes, arrival: time) }
        main.onAudioMediaClosed = { [weak self] _ in
            guard let self else { return }
            self.stopAll(reason: .transportLost)
            self.lastError = "音频通道已关闭，可重新发起音频；主连接仍保留。"
            self.changed()
        }
        let observer = NativeAudioEnvironmentObserver { [weak self] _ in
            guard let self else { return }
            self.captureAllowed = false; self.receivingAllowed = false
            self.stopAll(reason: .authorizationRevoked)
            self.lastError = "音频环境已变化，已停止收发。重新检查设备和权限后可再次开启。"
            self.changed()
        }
        try observer.start(); environment = observer
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !self.stopped else { return }
                await self.poll()
            }
        }
    }

    /// Consent is not persisted or copied to another main session. Enabling
    /// capture permits an authenticated peer's receive request to start this
    /// microphone, so callers must label that effect explicitly.
    public func setCaptureAllowed(_ allowed: Bool) {
        guard !stopped else { return }
        captureAllowed = allowed
        if !allowed { stop(.capture, reason: .authorizationRevoked) }
        changed()
    }
    public func setReceivingAllowed(_ allowed: Bool) {
        guard !stopped else { return }
        receivingAllowed = allowed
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
        try requirePermission(direction)
        guard runs[direction] == nil else { throw NativeAudioConnectionError.busy }
        let parameters = try Self.parameters(for: transport)
        let request = try tracker.makeRequest(direction: direction, transport: transport,
            mediaSessionID: .systemRandom(), parameters: parameters, nowNanos: now())
        runs[direction] = Run(request: request, locallyRequested: true, startedAt: now())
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

    private func requirePermission(_ direction: AudioDirection) throws {
        if direction == .capture {
            guard captureAllowed else { throw NativeAudioConnectionError.captureDisabled }
            guard NativeAudioCapture.microphonePermission == .authorized else { throw NativeAudioConnectionError.permissionRequired }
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
                try await prepare(direction, request: request)
                let response = try AudioControlMessage.accepting(request)
                remember(request, response: response)
                try await main.sendAudioControl(response) { self.admitted(direction, request: request) }
                accepted = true
                try await activate(direction, request: request)
            } catch {
                if runs[direction]?.request == request { stop(direction, reason: .localStop) }
                // Accepted is terminal. A later device failure is followed by
                // Stop, never a contradictory second response to this request.
                if accepted { throw error }
                let reason: AudioControlReason
                if let error = error as? NativeAudioConnectionError {
                    switch error {
                    case .captureDisabled, .receivingDisabled: reason = .featureDisabled
                    case .busy: reason = .directionBusy
                    case .permissionRequired, .playbackUnavailable: reason = .endpointNotPermitted
                    default: reason = .parametersUnsupported
                    }
                } else { reason = .codecUnavailable }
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
            catch { stop(direction, reason: .localStop); throw error }
        case let .stop(message):
            for direction in AudioDirection.allCases {
                guard let run = runs[direction], run.request.requestID == message.requestID,
                      run.request.direction == message.direction, run.request.transport == message.transport,
                      run.request.endpoint == message.endpoint, run.request.mediaSessionID == message.mediaSessionID else { continue }
                stop(direction, reason: .remoteStop, notify: false)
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
            }
        }
        changed()
    }

    private func stop(_ direction: AudioDirection, reason: AudioControlReason, notify: Bool = true) {
        guard let run = runs.removeValue(forKey: direction) else { return }
        tracker.cancel(direction: direction)
        main.disarmAudio(direction: direction, reason: .manualStop)
        if direction == .playback { mediaQueue.removeAll() }
        let pipeline = self.pipeline
        Task { await pipeline.stop(direction: direction, sessionID: run.request.mediaSessionID) }
        if notify, !stopped, current,
           let message = try? AudioControlMessage.stop(requestID: run.request.requestID,
               direction: run.request.direction, transport: transport,
               mediaSessionID: run.request.mediaSessionID, reason: reason) {
            Task { [weak self] in
                guard let self, !self.stopped, self.current else { return }
                try? await self.main.sendAudioControl(message) { !self.stopped && self.current }
            }
        }
    }
    private func stopAll(reason: AudioControlReason) {
        for direction in AudioDirection.allCases { stop(direction, reason: reason) }
    }
    private func record(_ error: any Error) { lastError = String(String(describing: error).prefix(512)); changed() }

    private func beginClose() {
        guard !stopped else { return }
        stopAll(reason: .mainSessionChanged)
        stopped = true; captureAllowed = false; receivingAllowed = false
        environment?.stop(); environment = nil
        timer?.cancel(); timer = nil
        controlWorker?.cancel(); mediaWorker?.cancel()
        controlQueue.removeAll(); mediaQueue.removeAll(); responses.removeAll(); tracker.reset()
        main.onAudioControl = { _ in }; main.onAudioPacket = { _, _ in }; main.onAudioMediaClosed = { _ in }
        if let closeToken { main.removeCloseObserver(closeToken) }; closeToken = nil
        let pipeline = self.pipeline
        Task { await pipeline.close() }
        changed()
    }
    public func close() async { beginClose(); await pipeline.close() }

    public static func parameters(for transport: AudioTransportKind) throws -> AudioSessionParameters {
        let budget = AudioTransportBudget.standard(for: transport)
        return try AudioSessionParameters(channels: 1, frameDuration: budget.frameDuration,
            bitrate: 32_000, maximumPacketBytes: transport == .quic ? 1100 : 1400,
            minimumJitterDelayNanos: budget.minimumDelayNanos, initialJitterDelayNanos: budget.initialDelayNanos,
            maximumJitterDelayNanos: budget.maximumDelayNanos)
    }
}
