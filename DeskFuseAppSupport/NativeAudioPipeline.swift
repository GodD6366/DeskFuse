import DeskFuseCore
import Dispatch
import Foundation

protocol NativeAudioCaptureDevice: AudioCaptureSource {
    var permission: NativeAudioPermission { get }
    var isRunning: Bool { get }
    func start() throws
    func stop()
    func setMuted(_ muted: Bool)
}

extension NativeAudioCapture: NativeAudioCaptureDevice {}

/// A sink is opened only after the media grant is negotiated. The owner must
/// close the same sink when this direction ends, including failed startup.
public struct NativeAudioPlaybackDevice: Sendable {
    let open: @Sendable (AudioSessionGrant) throws -> any AudioRenderSink
    let close: @Sendable () -> Void

    public init(open: @escaping @Sendable (AudioSessionGrant) throws -> any AudioRenderSink,
                close: @escaping @Sendable () -> Void) {
        self.open = open
        self.close = close
    }
}

private final class AudioTransmissionGate: Sendable {
    let grant: AudioSessionGrant
    private let valid = Mutex(true)
    init(grant: AudioSessionGrant) { self.grant = grant }
    func invalidate() { valid.withLock { $0 = false } }
    var isValid: Bool { valid.withLock { $0 } }
}

/// The transport must recheck `isAdmitted` immediately before enqueueing the
/// media bytes, after any await for trust or stream setup. Capturing a grant
/// before that await does not authorize a later send after local revocation.
public struct NativeAudioTransmission: Sendable {
    public let packet: AudioPacket
    public let grant: AudioSessionGrant
    private let gate: AudioTransmissionGate
    private let expiresAtNanos: UInt64

    fileprivate init(packet: AudioPacket, gate: AudioTransmissionGate, nowNanos: UInt64) {
        self.packet = packet
        grant = gate.grant
        self.gate = gate
        expiresAtNanos = nowNanos + grant.budget.maximumDelayNanos
    }

    public var isAdmitted: Bool {
        gate.isValid && DispatchTime.now().uptimeNanoseconds < expiresAtNanos
    }
}

public struct NativeAudioPipelineSnapshot: Sendable {
    public let source: AudioSessionState?
    public let sink: AudioSessionState?
    public let lastFailure: String?
    public let queuedOutboundPackets: Int
    public let captureLevel: Float
    public let playbackLevel: Float
    public let playbackReaderAttached: Bool

    public init(
        source: AudioSessionState?,
        sink: AudioSessionState?,
        lastFailure: String?,
        queuedOutboundPackets: Int,
        captureLevel: Float = 0,
        playbackLevel: Float = 0,
        playbackReaderAttached: Bool = false
    ) {
        self.source = source
        self.sink = sink
        self.lastFailure = lastFailure
        self.queuedOutboundPackets = queuedOutboundPackets
        self.captureLevel = captureLevel
        self.playbackLevel = playbackLevel
        self.playbackReaderAttached = playbackReaderAttached
    }
}

public enum NativeAudioPipelineError: Error, Sendable {
    case closed, noMainSession, staleSession, alreadyRunning, negotiationExpired
    case start(AudioStartFailure)
}

/// Owns the non-realtime capture/codec/jitter/render pump. Construction performs
/// no I/O. Explicit prepare + activate calls are separate from OS permission
/// requests, which remain the application's user-initiated responsibility.
public actor NativeAudioPipeline {
    private struct Capture {
        let device: any NativeAudioCaptureDevice
        let codec: OpusCodec
        let gate: AudioTransmissionGate
    }
    private struct Playback {
        let device: NativeAudioPlaybackDevice
        let codec: OpusCodec
        var sink: (any AudioRenderSink)?
    }
    private var coordinator = AudioCoordinator()
    private var binding: AudioPeerSession?
    private var capture: Capture?
    private var playback: Playback?
    private var pump: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var outbound: [NativeAudioTransmission] = []
    private var outboundBytes = 0
    private var nextRenderNanos: UInt64 = 0
    private var lastCaptureNanos: UInt64 = 0
    private var lastPermissionCheckNanos: UInt64 = 0
    private var cachedPermission: NativeAudioPermission = .authorized
    private var closed = false
    private var lastFailure: String?
    private var muted = false
    private var captureLevel: Float = 0
    private var playbackLevel: Float = 0
    private let makeCapture: @Sendable (NativeAudioCaptureConfiguration) throws -> any NativeAudioCaptureDevice
    private let transmit: @Sendable (NativeAudioTransmission) async throws -> Void

    public init(transmit: @escaping @Sendable (NativeAudioTransmission) async throws -> Void) {
        self.init(makeCapture: { try NativeAudioCapture(configuration: $0) }, transmit: transmit)
    }

    init(makeCapture: @escaping @Sendable (NativeAudioCaptureConfiguration) throws -> any NativeAudioCaptureDevice,
         transmit: @escaping @Sendable (NativeAudioTransmission) async throws -> Void) {
        self.makeCapture = makeCapture
        self.transmit = transmit
    }

    public func snapshot() -> NativeAudioPipelineSnapshot {
        .init(source: coordinator.sourceState, sink: coordinator.sinkState,
              lastFailure: lastFailure, queuedOutboundPackets: outbound.count,
              captureLevel: muted ? 0 : captureLevel, playbackLevel: playbackLevel,
              playbackReaderAttached: playback?.sink?.integration.virtualDriverAttached == true)
    }

    public func bind(_ session: AudioPeerSession) throws {
        try ensureOpen()
        apply(coordinator.bindMainSession(session))
        binding = session
    }

    public func setEnabled(_ enabled: Bool) {
        guard !closed else { return }
        apply(coordinator.setFeatureEnabled(enabled))
    }

    /// A trusted mTLS peer still requires this explicit local audio policy.
    public func setPeerAllowed(_ peer: AudioPeerID, allowed: Bool) {
        guard !closed else { return }
        apply(coordinator.setPeerTrusted(peer, trusted: allowed))
    }

    public func prepareCapture(parameters: AudioSessionParameters, transport: AudioTransportKind,
                               sessionID: AudioSessionID, deviceUID: String? = nil) throws -> AudioSessionState {
        try ensureOpen()
        guard let binding else { throw NativeAudioPipelineError.noMainSession }
        guard capture == nil else { throw NativeAudioPipelineError.alreadyRunning }
        let codec = try OpusCodecFactory().makeCodec(for: parameters)
        do {
            let device = try makeCapture(.init(
                channelCount: parameters.channels, frameDuration: parameters.frameDuration,
                maximumQueuedFrames: 8, deviceUID: deviceUID, muted: muted))
            let result = coordinator.startSource(peer: binding.peer, parameters: parameters,
                transport: transport, sessionID: sessionID, codec: codec, nowNanos: now())
            switch result {
            case let .failure(error): throw NativeAudioPipelineError.start(error)
            case let .success(state):
                capture = Capture(device: device, codec: codec, gate: .init(grant: state.grant))
                ensurePump()
                return state
            }
        } catch {
            codec.close()
            throw error
        }
    }

    public func preparePlayback(parameters: AudioSessionParameters, transport: AudioTransportKind,
                                sessionID: AudioSessionID, device: NativeAudioPlaybackDevice) throws -> AudioSessionState {
        try ensureOpen()
        guard let binding else { throw NativeAudioPipelineError.noMainSession }
        guard playback == nil else { throw NativeAudioPipelineError.alreadyRunning }
        let codec = try OpusCodecFactory().makeCodec(for: parameters)
        switch coordinator.startSink(peer: binding.peer, parameters: parameters, transport: transport,
                                    sessionID: sessionID, codec: codec, nowNanos: now()) {
        case let .failure(error):
            codec.close()
            throw NativeAudioPipelineError.start(error)
        case let .success(state):
            playback = Playback(device: device, codec: codec)
            ensurePump()
            return state
        }
    }

    /// Called only after both endpoints have accepted the matching media ID.
    public func activate(direction: AudioDirection, sessionID: AudioSessionID,
                         mainSession: AudioPeerSession) throws {
        try ensureOpen()
        guard binding == mainSession, let state = state(for: direction),
              state.grant.audioSessionID == sessionID else { throw NativeAudioPipelineError.staleSession }
        guard state.phase == .negotiating else { throw NativeAudioPipelineError.alreadyRunning }
        let time = now()
        guard time >= state.startedAtNanos,
              time - state.startedAtNanos < AudioSessionTimers.negotiationNanos else {
            stop(direction: direction, fade: false)
            throw NativeAudioPipelineError.negotiationExpired
        }
        do {
            switch direction {
            case .capture:
                guard let capture else { throw NativeAudioPipelineError.staleSession }
                try capture.device.start()
                lastCaptureNanos = time
            case .playback:
                guard var playback else { throw NativeAudioPipelineError.staleSession }
                playback.sink = try playback.device.open(state.grant)
                self.playback = playback
                nextRenderNanos = time
            }
            guard coordinator.markNegotiated(direction: direction, nowNanos: now())?.isActive == true else {
                throw NativeAudioPipelineError.negotiationExpired
            }
        } catch {
            lastFailure = String(String(describing: error).prefix(512))
            stop(direction: direction, fade: false)
            throw error
        }
    }

    @discardableResult
    public func receive(_ packet: AudioPacket, mainSession: AudioPeerSession,
                        arrivalNanos: UInt64? = nil) -> AudioReceiveResult {
        guard !closed, binding == mainSession else { return .staleSession }
        return coordinator.receive(packet, arrivalNanos: arrivalNanos ?? now())
    }

    public func setMuted(_ muted: Bool) {
        self.muted = muted
        capture?.device.setMuted(muted)
        if muted { outbound.removeAll(); outboundBytes = 0; captureLevel = 0 }
    }

    public func stop(direction: AudioDirection, fade: Bool = true) {
        if let closure = coordinator.stop(direction: direction, nowNanos: now(), fade: fade) {
            apply([closure])
        }
    }

    /// Cleanup for a suspended caller. An obsolete operation must never stop
    /// the new session that has since occupied this direction.
    public func stop(direction: AudioDirection, sessionID: AudioSessionID, fade: Bool = false) {
        guard state(for: direction)?.grant.audioSessionID == sessionID else { return }
        stop(direction: direction, fade: fade)
    }

    /// Sleep, lock, permission/device changes and main loss all use immediate
    /// shutdown. Resuming never silently reopens a previously active microphone.
    public func suspend() {
        apply(coordinator.unbindMainSession())
        binding = nil
    }

    public func close() {
        guard !closed else { return }
        closed = true
        apply(coordinator.revokeAll())
        binding = nil
        pump?.cancel(); pump = nil
        sender?.cancel(); sender = nil
        outbound.removeAll(); outboundBytes = 0
    }

    private func ensureOpen() throws {
        guard !closed else { throw NativeAudioPipelineError.closed }
    }
    private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private func state(for direction: AudioDirection) -> AudioSessionState? {
        direction == .capture ? coordinator.sourceState : coordinator.sinkState
    }

    private func ensurePump() {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let sleepMs = await self.pumpOnceAndNextIntervalMs()
                guard sleepMs > 0 else { return }
                do { try await Task.sleep(for: .milliseconds(sleepMs)) } catch { return }
            }
        }
    }

    private func pumpOnceAndNextIntervalMs() -> Int {
        guard pumpOnce() else { return 0 }
        let frameNanos = coordinator.sourceState?.grant.parameters.frameDuration.nanoseconds
            ?? coordinator.sinkState?.grant.parameters.frameDuration.nanoseconds
            ?? 20_000_000
        return frameNanos <= 10_000_000 ? 2 : 5
    }

    private func pumpOnce() -> Bool {
        guard !closed else { pump = nil; return false }
        let time = now()
        apply(coordinator.tick(nowNanos: time))
        if let capture, let state = coordinator.sourceState, state.isActive {
            do {
                // Bound catch-up after scheduler delay. Capture itself has an
                // eight-frame ring, so a stalled codec cannot grow memory.
                for _ in 0..<4 {
                    guard let frame = try capture.device.read(nowNanos: time) else { break }
                    lastCaptureNanos = time
                    captureLevel = Self.smoothLevel(current: captureLevel, frame: frame)
                    if case let .failed(error) = coordinator.submitCapture(frame, nowNanos: time) {
                        throw error
                    }
                }
                if lastPermissionCheckNanos == 0 || time >= lastPermissionCheckNanos + 100_000_000 {
                    cachedPermission = capture.device.permission
                    lastPermissionCheckNanos = time
                }
                guard cachedPermission == .authorized, capture.device.isRunning,
                      time >= lastCaptureNanos, time - lastCaptureNanos < AudioSessionTimers.mediaStallNanos else {
                    throw AudioSessionFailure.mediaStall
                }
                for packet in coordinator.pollOutbound(nowNanos: time) {
                    enqueue(.init(packet: packet, gate: capture.gate, nowNanos: time))
                }
            } catch { fail(direction: .capture, error: error) }
        }
        if let state = coordinator.sinkState, state.phase == .active || state.phase == .draining,
           time >= nextRenderNanos, let sink = playback?.sink {
            // One frame per wake: never flush accumulated stale PCM after a
            // scheduler pause. The jitter scheduler handles dropping/resync.
            let duration = state.grant.parameters.frameDuration.nanoseconds
            nextRenderNanos += duration
            if time >= nextRenderNanos + duration { nextRenderNanos = time + duration }
            do {
                switch coordinator.render(nowNanos: time) {
                case let .samples(frame), let .conceal(frame, _):
                    playbackLevel = Self.smoothLevel(current: playbackLevel, frame: frame)
                    try sink.render(frame, nowNanos: time)
                case let .wait(until):
                    playbackLevel *= 0.85
                    nextRenderNanos = max(until, time + 1_000_000)
                case let .failed(error): throw error
                case .silence, .resync:
                    playbackLevel *= 0.82
                    let frame = try AudioPCMFrame.silence(frames: state.grant.parameters.samplesPerFrame,
                                                        channelCount: state.grant.parameters.channels)
                    try sink.render(frame, nowNanos: time)
                case .closed: stop(direction: .playback, fade: false)
                }
            } catch { fail(direction: .playback, error: error) }
        }
        guard capture != nil || playback != nil else { pump = nil; return false }
        return true
    }

    private func enqueue(_ item: NativeAudioTransmission) {
        let budget = item.grant.budget
        let size = item.packet.payload.count + AudioPacket.headerBytes
        while !outbound.isEmpty && (outbound.count >= budget.maximumOutboundPackets ||
                                    outboundBytes + size > budget.maximumOutboundBytes) {
            outboundBytes -= outbound.removeFirst().packet.payload.count + AudioPacket.headerBytes
        }
        guard size <= budget.maximumOutboundBytes else { return }
        outbound.append(item); outboundBytes += size
        guard sender == nil else { return }
        sender = Task { [weak self] in
            guard let self else { return }
            await self.sendQueued()
        }
    }

    private func sendQueued() async {
        defer { sender = nil }
        while !closed, !Task.isCancelled, !outbound.isEmpty {
            let item = outbound.removeFirst()
            outboundBytes -= item.packet.payload.count + AudioPacket.headerBytes
            guard item.isAdmitted else { continue }
            do { try await transmit(item) }
            catch {
                // An old suspended send may finish after another media start.
                if coordinator.sourceState?.grant == item.grant {
                    fail(direction: .capture, error: error)
                }
            }
        }
    }

    private func fail(direction: AudioDirection, error: any Error) {
        lastFailure = String(String(describing: error).prefix(512))
        stop(direction: direction, fade: false)
    }

    private func apply(_ closures: [AudioSessionClosure]) {
        for closure in closures {
            switch closure.direction {
            case .capture:
                guard capture?.gate.grant == closure.grant else { continue }
                capture?.gate.invalidate()
                capture?.device.stop()
                capture?.codec.close()
                capture = nil
                captureLevel = 0
                outbound.removeAll(); outboundBytes = 0
            case .playback:
                playback?.device.close()
                playback?.codec.close()
                playback = nil
                playbackLevel = 0
            }
        }
    }

    private static func smoothLevel(current: Float, frame: AudioPCMFrame) -> Float {
        var sumSquares: Double = 0
        for sample in frame.samples where sample.isFinite {
            let value = Double(sample)
            sumSquares += value * value
        }
        let rms = sqrt(sumSquares / Double(max(1, frame.samples.count)))
        let normalized = Float(min(1.0, max(0.0, pow(rms * 3.8, 0.65))))
        return normalized > current
            ? current * 0.45 + normalized * 0.55
            : current * 0.80 + normalized * 0.20
    }
}
