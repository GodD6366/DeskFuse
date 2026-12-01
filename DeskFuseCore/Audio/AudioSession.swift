import Foundation

// MARK: - Session state and timers

public enum AudioSessionPhase: Equatable, Sendable {
    case negotiating
    case active
    case draining
    case closed
}

public enum AudioSessionFailure: Error, Equatable, Sendable {
    case negotiationTimeout
    case mediaStall
    case mediaNotActive
    case authorizationRevoked
    case codecUnavailable(String)
    case codecFailure(String)
    case clockRegressed
    case packetRejected(String)
    case remoteClosed
    case stopped
    case timestampExhausted
}

public enum AudioSessionTimers {
    public static let negotiationNanos: UInt64 = 3_000_000_000
    public static let mediaStallNanos: UInt64 = 1_500_000_000
    public static let drainNanos: UInt64 = 500_000_000
}

public struct AudioSessionState: Equatable, Sendable {
    public let grant: AudioSessionGrant
    public let codecIdentifier: String
    public let codecAvailability: AudioCodecAvailability
    public let integration: AudioIntegrationStatus
    public internal(set) var phase: AudioSessionPhase
    public internal(set) var failure: AudioSessionFailure?
    public internal(set) var startedAtNanos: UInt64
    public internal(set) var negotiatedAtNanos: UInt64?
    public internal(set) var lastActivityNanos: UInt64

    public var isActive: Bool { phase == .active }

    /// A session is end-to-end capable only when codec, capture HAL, render HAL
    /// and the virtual driver are all attached. In this phase it is false.
    public var isEndToEndCapable: Bool {
        integration.isEndToEndCapable && codecAvailability.isUsable
    }
}

public struct AudioSessionLifecycle: Equatable, Sendable {
    public let grant: AudioSessionGrant
    public private(set) var phase: AudioSessionPhase
    public private(set) var failure: AudioSessionFailure?
    public private(set) var startedAtNanos: UInt64
    public private(set) var negotiatedAtNanos: UInt64?
    public private(set) var lastActivityNanos: UInt64
    public private(set) var drainUntilNanos: UInt64?
    private var receiveClock = AudioClockGuard()
    private var controlClock = AudioClockGuard()

    public init(grant: AudioSessionGrant, nowNanos: UInt64) {
        self.grant = grant
        phase = .negotiating
        failure = nil
        startedAtNanos = nowNanos
        negotiatedAtNanos = nil
        lastActivityNanos = nowNanos
        drainUntilNanos = nil
    }

    public var isOpen: Bool { phase != .closed }

    public mutating func activate(nowNanos: UInt64) -> Bool {
        guard phase == .negotiating else { return false }
        guard controlClock.observe(nowNanos) else {
            fail(.clockRegressed)
            return false
        }
        guard nowNanos >= startedAtNanos,
              nowNanos - startedAtNanos < AudioSessionTimers.negotiationNanos else {
            fail(nowNanos < startedAtNanos ? .clockRegressed : .negotiationTimeout)
            return false
        }
        phase = .active
        negotiatedAtNanos = nowNanos
        lastActivityNanos = nowNanos
        return true
    }

    public mutating func touch(nowNanos: UInt64) -> AudioSessionFailure? {
        guard receiveClock.observe(nowNanos) else {
            fail(.clockRegressed)
            return failure
        }
        if let failure { return failure }
        lastActivityNanos = nowNanos
        return nil
    }

    public mutating func beginDrain(nowNanos: UInt64) {
        guard phase == .active else {
            phase = .closed
            return
        }
        guard controlClock.observe(nowNanos) else {
            fail(.clockRegressed)
            return
        }
        phase = .draining
        drainUntilNanos = AudioTime.saturatingAdd(nowNanos, AudioSessionTimers.drainNanos)
    }

    public mutating func tick(nowNanos: UInt64, stallTimeoutNanos: UInt64?) -> AudioSessionFailure? {
        guard phase != .closed else { return failure }
        guard controlClock.observe(nowNanos) else {
            fail(.clockRegressed)
            return failure
        }
        if phase == .negotiating,
           AudioTime.saturatingSubtract(nowNanos, startedAtNanos) >= AudioSessionTimers.negotiationNanos {
            fail(.negotiationTimeout)
            return failure
        }
        if phase == .active,
           let stallTimeoutNanos,
           AudioTime.saturatingSubtract(nowNanos, lastActivityNanos) >= stallTimeoutNanos {
            fail(.mediaStall)
            return failure
        }
        if phase == .draining,
           let drainUntilNanos,
           nowNanos >= drainUntilNanos {
            phase = .closed
            failure = .stopped
            return failure
        }
        return nil
    }

    public mutating func fail(_ failure: AudioSessionFailure) {
        phase = .closed
        self.failure = failure
        drainUntilNanos = nil
    }

    public mutating func close() {
        phase = .closed
        drainUntilNanos = nil
    }
}

// MARK: - Source: capture, gate/fade, encode, bounded queue

public struct AudioSourceStatistics: Equatable, Sendable {
    public internal(set) var submittedFrames = 0
    public internal(set) var suppressedSilentFrames = 0
    public internal(set) var encodedFrames = 0
    public internal(set) var encodedBytes = 0
    public internal(set) var expiredPackets = 0
    public internal(set) var overflowDrops = 0
    public internal(set) var queuedPackets = 0
    public internal(set) var queuedBytes = 0

    public init() {}
}

public enum AudioSourcePublish: Equatable, Sendable {
    case queued(sequence: UInt32, bytes: Int)
    /// DTX: an explicit silence marker occupies this frame's timeline.
    case suppressed(sequence: UInt32)
    case failed(AudioSessionFailure)
}

/// Capture → gate/fade → injected Opus encoder → bounded outbound queue.
public struct AudioSourceSession {
    public let codecIdentifier: String
    public let codecAvailability: AudioCodecAvailability
    public let integration: AudioIntegrationStatus
    public private(set) var lifecycle: AudioSessionLifecycle
    public private(set) var statistics = AudioSourceStatistics()

    private struct QueuedPacket {
        let packet: AudioPacket
        let enqueuedAtNanos: UInt64
        let byteCount: Int
    }

    private let codec: any AudioOpusCoding
    private var processor: AudioCaptureProcessor
    private var queue: [QueuedPacket] = []
    private var queueBytes = 0
    private var nextSequence: UInt32 = 0
    private var nextTimestamp: UInt64 = 0
    private var lastPollNanos: UInt64 = 0
    private var lastSubmitNanos: UInt64 = 0

    public init(
        grant: AudioSessionGrant,
        codec: any AudioOpusCoding,
        integration: AudioIntegrationStatus = .phase1Unattached,
        processor: AudioCaptureProcessor = AudioSourceSession.defaultProcessor(),
        nowNanos: UInt64
    ) throws {
        guard grant.direction == .capture else {
            throw AudioDomainError.invalidParameters("capture 会话收到非 capture 授权")
        }
        self.codec = codec
        codecIdentifier = codec.identifier
        codecAvailability = codec.availability
        self.integration = integration
        self.processor = processor
        lifecycle = AudioSessionLifecycle(grant: grant, nowNanos: nowNanos)
    }

    public static func defaultProcessor() -> AudioCaptureProcessor {
        AudioCaptureProcessor(
            silence: AudioSilenceDetector(thresholdDBFS: -60, hangoverFrames: 3),
            gate: AudioNoiseGate(
                enabled: true,
                thresholdDBFS: -55,
                hysteresisDB: 6,
                attackMilliseconds: 5,
                releaseMilliseconds: 80
            ),
            fader: AudioFader(maximumFadeMilliseconds: 20, startsMuted: true)
        )
    }

    public var state: AudioSessionState {
        AudioSessionState(
            grant: lifecycle.grant,
            codecIdentifier: codecIdentifier,
            codecAvailability: codecAvailability,
            integration: integration,
            phase: lifecycle.phase,
            failure: lifecycle.failure,
            startedAtNanos: lifecycle.startedAtNanos,
            negotiatedAtNanos: lifecycle.negotiatedAtNanos,
            lastActivityNanos: lifecycle.lastActivityNanos
        )
    }

    public var isActive: Bool { lifecycle.phase == .active }

    @discardableResult
    public mutating func markNegotiated(nowNanos: UInt64) -> Bool {
        lifecycle.activate(nowNanos: nowNanos)
    }

    public mutating func submit(_ frame: AudioPCMFrame, nowNanos: UInt64) -> AudioSourcePublish {
        guard lifecycle.phase == .active else {
            return .failed(lifecycle.failure ?? .mediaNotActive)
        }
        guard nowNanos >= lastSubmitNanos else {
            let failure = AudioSessionFailure.clockRegressed
            lifecycle.fail(failure)
            return .failed(failure)
        }
        lastSubmitNanos = nowNanos
        guard frame.sampleRate == AudioSessionParameters.sampleRate,
              frame.channelCount == lifecycle.grant.parameters.channels,
              frame.frameCount == lifecycle.grant.parameters.samplesPerFrame
        else {
            return .failed(.packetRejected("采集帧不是协商的固定帧长"))
        }
        guard codecAvailability.isUsable else {
            let failure = AudioSessionFailure.codecUnavailable(codec.availability.diagnostic)
            lifecycle.fail(failure)
            return .failed(failure)
        }
        guard nextTimestamp < AudioPacket.maximumTimestampSamples else {
            let failure = AudioSessionFailure.timestampExhausted
            lifecycle.fail(failure)
            return .failed(failure)
        }
        statistics.submittedFrames = min(statistics.submittedFrames + 1, Int.max - 1)

        let sequence = nextSequence
        let timestamp = nextTimestamp
        nextSequence = nextSequence &+ 1
        nextTimestamp = AudioTime.saturatingAdd(
            nextTimestamp,
            UInt64(lifecycle.grant.parameters.samplesPerFrame)
        )

        guard let processed = processor.process(frame) else {
            statistics.suppressedSilentFrames += 1
            guard enqueueSilence(sequence: sequence, timestamp: timestamp, nowNanos: nowNanos) else {
                return .failed(lifecycle.failure ?? .mediaStall)
            }
            statistics.queuedPackets = queue.count
            statistics.queuedBytes = queueBytes
            return .suppressed(sequence: sequence)
        }

        do {
            let payload = try codec.encodeFrame(
                pcm: processed,
                duration: lifecycle.grant.parameters.frameDuration,
                bitrate: lifecycle.grant.parameters.bitrate
            )
            guard payload.bytes.count + AudioPacket.headerBytes <= lifecycle.grant.parameters.maximumPacketBytes else {
                throw AudioDomainError.packetTooLarge
            }
            let packet = try AudioPacket(
                opus: payload,
                sessionID: lifecycle.grant.audioSessionID,
                sequence: sequence,
                timestamp48k: timestamp
            )
            guard enqueue(packet, nowNanos: nowNanos) else {
                return .failed(lifecycle.failure ?? .mediaStall)
            }
            statistics.encodedFrames += 1
            statistics.encodedBytes = min(statistics.encodedBytes + payload.bytes.count, Int.max - 1)
            statistics.queuedPackets = queue.count
            statistics.queuedBytes = queueBytes
            return .queued(sequence: sequence, bytes: payload.bytes.count)
        } catch let error as AudioDomainError {
            let failure = AudioSessionFailure.codecFailure(String(describing: error))
            lifecycle.fail(failure)
            return .failed(failure)
        } catch {
            let failure = AudioSessionFailure.codecFailure("编码失败")
            lifecycle.fail(failure)
            return .failed(failure)
        }
    }

    /// Drops packets older than the transport delay budget. Returning at most
    /// one budget's worth of packets keeps a stalled socket from flushing an
    /// unbounded burst.
    public mutating func pollOutbound(nowNanos: UInt64) -> [AudioPacket] {
        guard lifecycle.phase == .active || lifecycle.phase == .draining else { return [] }
        guard nowNanos >= lastPollNanos else { return [] }
        lastPollNanos = nowNanos
        let deadline = lifecycle.grant.budget.maximumDelayNanos
        var output: [AudioPacket] = []
        while !queue.isEmpty {
            let queued = queue[0]
            let age = AudioTime.saturatingSubtract(nowNanos, queued.enqueuedAtNanos)
            if age > deadline {
                queue.removeFirst()
                queueBytes -= queued.byteCount
                statistics.expiredPackets += 1
                continue
            }
            if output.count >= lifecycle.grant.budget.maximumOutboundPackets { break }
            queue.removeFirst()
            queueBytes -= queued.byteCount
            output.append(queued.packet)
        }
        statistics.queuedPackets = queue.count
        statistics.queuedBytes = max(queueBytes, 0)
        return output
    }

    public mutating func tick(nowNanos: UInt64) -> AudioSessionFailure? {
        lifecycle.tick(nowNanos: nowNanos, stallTimeoutNanos: nil)
    }

    public mutating func close(reason: AudioClosureReason, failure: AudioSessionFailure? = nil) {
        _ = reason
        lifecycle.close()
        if let failure { lifecycle.fail(failure) }
        queue.removeAll(keepingCapacity: true)
        queueBytes = 0
        processor.reset()
    }

    private mutating func enqueue(_ packet: AudioPacket, nowNanos: UInt64) -> Bool {
        let byteCount = AudioPacket.headerBytes + packet.payload.count
        let maximumBytes = lifecycle.grant.budget.maximumOutboundBytes
        guard byteCount <= maximumBytes else {
            lifecycle.fail(.packetRejected("单包超过发送队列预算"))
            return false
        }
        while !queue.isEmpty,
              queue.count >= lifecycle.grant.budget.maximumOutboundPackets ||
              queueBytes + byteCount > maximumBytes {
            let dropped = queue.removeFirst()
            queueBytes -= dropped.byteCount
            statistics.overflowDrops += 1
        }
        queue.append(QueuedPacket(packet: packet, enqueuedAtNanos: nowNanos, byteCount: byteCount))
        queueBytes += byteCount
        return true
    }

    private mutating func enqueueSilence(sequence: UInt32, timestamp: UInt64, nowNanos: UInt64) -> Bool {
        guard let packet = try? AudioPacket(
            silence: lifecycle.grant.audioSessionID,
            sequence: sequence,
            timestamp48k: timestamp
        ) else {
            lifecycle.fail(.packetRejected("静音标记编码失败"))
            return false
        }
        return enqueue(packet, nowNanos: nowNanos)
    }

}

// MARK: - Sink: jitter/PLC, decode, drift, render

public struct AudioSinkStatistics: Equatable, Sendable {
    public internal(set) var decodedFrames = 0
    public internal(set) var concealedFrames = 0
    public internal(set) var decodeFailures = 0
    public internal(set) var resyncs = 0
    public internal(set) var lastDriftPPM = 0
    public internal(set) var jitter = AudioJitterStatistics()

    public init() {}
}

public enum AudioRenderResult: Equatable, Sendable {
    case wait(untilNanos: UInt64)
    case samples(AudioPCMFrame)
    case conceal(AudioPCMFrame, consecutive: Int)
    case silence
    case resync(dropped: Int)
    case failed(AudioSessionFailure)
    case closed
}

public enum AudioReceiveResult: Equatable, Sendable {
    case accepted(AudioIngressAcceptance)
    case duplicate
    case late
    case staleSession
    case notActive
    case malformed(String)
    case failed(AudioSessionFailure)
}

/// Datagram → session check → jitter/PLC scheduler → injected Opus decoder →
/// drift compensation → sanitize/gate/fade → PCM for the HAL.
public struct AudioSinkSession {
    public let codecIdentifier: String
    public let codecAvailability: AudioCodecAvailability
    public let integration: AudioIntegrationStatus
    public private(set) var lifecycle: AudioSessionLifecycle
    public private(set) var statistics = AudioSinkStatistics()

    private let codec: any AudioOpusCoding
    private var jitter: AudioJitterBuffer
    private var drift: AudioDriftCompensator
    private var processor: AudioRenderProcessor
    private var consecutiveDecodeFailures = 0

    public init(
        grant: AudioSessionGrant,
        codec: any AudioOpusCoding,
        integration: AudioIntegrationStatus = .phase1Unattached,
        processor: AudioRenderProcessor = AudioSinkSession.defaultProcessor(),
        nowNanos: UInt64
    ) throws {
        guard grant.direction == .playback else {
            throw AudioDomainError.invalidParameters("playback 会话收到非 playback 授权")
        }
        let configuration = try AudioJitterConfiguration(
            parameters: grant.parameters,
            budget: grant.budget
        )
        self.codec = codec
        codecIdentifier = codec.identifier
        codecAvailability = codec.availability
        self.integration = integration
        jitter = AudioJitterBuffer(configuration: configuration)
        drift = try AudioDriftCompensator(channelCount: grant.parameters.channels)
        self.processor = processor
        lifecycle = AudioSessionLifecycle(grant: grant, nowNanos: nowNanos)
    }

    public static func defaultProcessor() -> AudioRenderProcessor {
        AudioRenderProcessor(
            gate: AudioNoiseGate(
                enabled: true,
                thresholdDBFS: -58,
                hysteresisDB: 6,
                attackMilliseconds: 5,
                releaseMilliseconds: 80
            ),
            fader: AudioFader(maximumFadeMilliseconds: 20, startsMuted: true),
            concealer: AudioPacketLossConcealer(maximumFrames: 6, decay: 0.85)
        )
    }

    public var state: AudioSessionState {
        AudioSessionState(
            grant: lifecycle.grant,
            codecIdentifier: codecIdentifier,
            codecAvailability: codecAvailability,
            integration: integration,
            phase: lifecycle.phase,
            failure: lifecycle.failure,
            startedAtNanos: lifecycle.startedAtNanos,
            negotiatedAtNanos: lifecycle.negotiatedAtNanos,
            lastActivityNanos: lifecycle.lastActivityNanos
        )
    }

    public var isActive: Bool { lifecycle.phase == .active }

    @discardableResult
    public mutating func markNegotiated(nowNanos: UInt64) -> Bool {
        lifecycle.activate(nowNanos: nowNanos)
    }

    public mutating func receive(_ packet: AudioPacket, arrivalNanos: UInt64) -> AudioReceiveResult {
        guard lifecycle.phase == .active || lifecycle.phase == .draining else {
            return .notActive
        }
        guard packet.sessionID == lifecycle.grant.audioSessionID else {
            return .staleSession
        }
        switch jitter.receive(packet, arrivalNanos: arrivalNanos) {
        case .clockRegressed:
            lifecycle.fail(.clockRegressed)
            return .failed(.clockRegressed)
        case .timestampRegression:
            return .malformed("源时间戳回退")
        case .late:
            statistics.jitter = jitter.currentStatistics
            return .late
        case .duplicate:
            statistics.jitter = jitter.currentStatistics
            return .duplicate
        case .overflow:
            statistics.jitter = jitter.currentStatistics
            return .late
        case let .accepted(acceptance):
            if let failure = lifecycle.touch(nowNanos: arrivalNanos) {
                return .failed(failure)
            }
            if packet.kind == .opus || packet.kind == .silence {
                let estimate = drift.observe(
                    sourceSample: packet.timestamp48k,
                    localNanos: arrivalNanos
                )
                statistics.lastDriftPPM = estimate.ppm
            }
            statistics.jitter = jitter.currentStatistics
            return .accepted(acceptance)
        }
    }

    public mutating func pull(nowNanos: UInt64) -> AudioRenderResult {
        if lifecycle.phase == .closed {
            return .closed
        }
        if lifecycle.phase == .draining {
            let frames = lifecycle.grant.parameters.samplesPerFrame
            if let silence = try? AudioPCMFrame.silence(
                frames: frames,
                channelCount: lifecycle.grant.parameters.channels
            ) {
                let faded = processor.process(silence)
                _ = lifecycle.tick(
                    nowNanos: nowNanos,
                    stallTimeoutNanos: nil
                )
                if lifecycle.phase == .closed { return .closed }
                return .samples(faded)
            }
            return .silence
        }
        guard lifecycle.phase == .active else { return .silence }

        switch jitter.pull(nowNanos: nowNanos) {
        case let .wait(until):
            statistics.jitter = jitter.currentStatistics
            return .wait(untilNanos: until)
        case let .frame(packet):
            return renderFrame(packet, nowNanos: nowNanos)
        case let .conceal(timestamp, consecutive):
            return renderConcealment(timestamp: timestamp, consecutive: consecutive, nowNanos: nowNanos)
        case .silence:
            statistics.jitter = jitter.currentStatistics
            return .silence
        case let .resync(dropped):
            statistics.resyncs += 1
            statistics.jitter = jitter.currentStatistics
            drift.reset()
            processor.resetConcealer()
            return .resync(dropped: dropped)
        case .clockRegressed:
            lifecycle.fail(.clockRegressed)
            return .failed(.clockRegressed)
        case .timestampRegression:
            lifecycle.fail(.packetRejected("源时间戳回退"))
            return .failed(lifecycle.failure ?? .packetRejected("源时间戳回退"))
        }
    }

    public mutating func tick(nowNanos: UInt64) -> AudioSessionFailure? {
        lifecycle.tick(
            nowNanos: nowNanos,
            stallTimeoutNanos: AudioSessionTimers.mediaStallNanos
        )
    }

    public mutating func beginDrain(nowNanos: UInt64) {
        lifecycle.beginDrain(nowNanos: nowNanos)
        _ = processor.beginClose(sampleRate: AudioSessionParameters.sampleRate)
    }

    public mutating func close(reason: AudioClosureReason, failure: AudioSessionFailure? = nil) {
        _ = reason
        lifecycle.close()
        if let failure { lifecycle.fail(failure) }
        let previousJitter = jitter.currentStatistics
        jitter.reset()
        drift.reset()
        processor.reset()
        statistics.jitter = previousJitter
    }

    private mutating func renderFrame(_ packet: AudioPacket, nowNanos: UInt64) -> AudioRenderResult {
        guard codecAvailability.isUsable else {
            let failure = AudioSessionFailure.codecUnavailable(codec.availability.diagnostic)
            lifecycle.fail(failure)
            return .failed(failure)
        }
        let parameters = lifecycle.grant.parameters
        if packet.kind == .silence {
            guard let silence = try? AudioPCMFrame.silence(
                frames: parameters.samplesPerFrame,
                channelCount: parameters.channels
            ) else {
                return .silence
            }
            let output = processor.process(silence)
            statistics.jitter = jitter.currentStatistics
            return .samples(output)
        }
        do {
            let payload = try AudioOpusPayload(
                bytes: packet.payload,
                frameDuration: parameters.frameDuration,
                channelCount: parameters.channels
            )
            let decoded = try codec.decode(payload, targetChannelCount: parameters.channels)
            guard decoded.frameCount == parameters.samplesPerFrame,
                  decoded.channelCount == parameters.channels
            else {
                throw AudioDomainError.codecRejected("解码帧长与协商不一致")
            }
            consecutiveDecodeFailures = 0
            statistics.decodedFrames += 1
            guard let compensated = drift.process(decoded) else {
                // The resampler needs one frame of lookahead after start or a
                // resync. Emit a bounded silence frame instead of duplicating
                // the decoded frame while it primes.
                statistics.jitter = jitter.currentStatistics
                return .silence
            }
            let output = processor.process(compensated)
            statistics.jitter = jitter.currentStatistics
            return .samples(output)
        } catch {
            consecutiveDecodeFailures += 1
            statistics.decodeFailures += 1
            if consecutiveDecodeFailures >= 3 {
                let failure = AudioSessionFailure.codecFailure("连续解码失败")
                lifecycle.fail(failure)
                return .failed(failure)
            }
            return concealFallback(consecutive: 1, nowNanos: nowNanos)
        }
    }

    private mutating func renderConcealment(
        timestamp: UInt64,
        consecutive: Int,
        nowNanos: UInt64
    ) -> AudioRenderResult {
        _ = timestamp
        let parameters = lifecycle.grant.parameters
        if codecAvailability.isUsable,
           let concealed = try? codec.conceal(
               duration: parameters.frameDuration,
               channelCount: parameters.channels
           ),
           concealed.frameCount == parameters.samplesPerFrame
        {
            statistics.concealedFrames += 1
            // Concealment is synthetic; keep it on the local timeline and do
            // not feed it through the drift resampler.
            let output = processor.process(concealed)
            statistics.jitter = jitter.currentStatistics
            return .conceal(output, consecutive: consecutive)
        }
        return concealFallback(consecutive: consecutive, nowNanos: nowNanos)
    }

    private mutating func concealFallback(consecutive: Int, nowNanos: UInt64) -> AudioRenderResult {
        let parameters = lifecycle.grant.parameters
        let frame = try? processor.conceal(
            frameCount: parameters.samplesPerFrame,
            channelCount: parameters.channels,
            sampleRate: AudioSessionParameters.sampleRate
        )
        // Synthetic PLC is not received media activity. Refreshing the receive
        // timer here would keep a disconnected peer alive indefinitely.
        _ = nowNanos
        statistics.concealedFrames += 1
        statistics.jitter = jitter.currentStatistics
        guard let frame else { return .silence }
        return .conceal(frame, consecutive: consecutive)
    }
}

// MARK: - Coordinator: authorization, binding and independent directions

public enum AudioStartFailure: Error, Equatable, Sendable {
    case authorization(AudioAuthorizationDenial)
    case alreadyRunning
    case invalidDirection
    case invalidParameters(String)
}

public struct AudioSessionClosure: Equatable, Sendable {
    public let direction: AudioDirection
    public let grant: AudioSessionGrant
    public let reason: AudioClosureReason
    public let failure: AudioSessionFailure?
}

/// Owns the independent source/sink sessions plus shared authorization/binding.
/// It performs no I/O and never starts a microphone, driver or hardware device.
public struct AudioCoordinator {
    public private(set) var authorization: AudioAuthorization
    public private(set) var integration: AudioIntegrationStatus
    public private(set) var source: AudioSourceSession?
    public private(set) var sink: AudioSinkSession?
    private var clock = AudioClockGuard()

    public init(
        policy: AudioAuthorizationPolicy = .disabled,
        integration: AudioIntegrationStatus = .phase1Unattached
    ) {
        authorization = AudioAuthorization(policy: policy)
        self.integration = integration
    }

    public var sourceState: AudioSessionState? { source?.state }
    public var sinkState: AudioSessionState? { sink?.state }

    public var diagnostic: String {
        var parts = [integration.diagnostic]
        parts.append("audio_enabled=\(authorization.isEnabled ? 1 : 0)")
        if let state = sourceState {
            parts.append("source=\(state.phase)")
        }
        if let state = sinkState {
            parts.append("sink=\(state.phase)")
        }
        return parts.joined(separator: " ")
    }

    public mutating func setIntegrationStatus(_ status: AudioIntegrationStatus) {
        integration = status
    }

    @discardableResult
    public mutating func setFeatureEnabled(_ enabled: Bool) -> [AudioSessionClosure] {
        apply(authorization.setFeatureEnabled(enabled))
    }

    @discardableResult
    public mutating func setPeerTrusted(
        _ peer: AudioPeerID,
        trusted: Bool
    ) -> [AudioSessionClosure] {
        apply(authorization.setPeerTrusted(peer, trusted))
    }

    @discardableResult
    public mutating func setSystemOutputAllowed(_ allowed: Bool) -> [AudioSessionClosure] {
        apply(authorization.setSystemOutputAllowed(allowed))
    }

    @discardableResult
    public mutating func bindMainSession(_ session: AudioPeerSession) -> [AudioSessionClosure] {
        apply(authorization.bindMainSession(session))
    }

    @discardableResult
    public mutating func unbindMainSession() -> [AudioSessionClosure] {
        apply(authorization.unbindMainSession())
    }

    @discardableResult
    public mutating func revoke(peer: AudioPeerID) -> [AudioSessionClosure] {
        apply(authorization.revoke(peer: peer))
    }

    @discardableResult
    public mutating func revokeAll() -> [AudioSessionClosure] {
        apply(authorization.revokeAll())
    }

    public mutating func startSource(
        peer: AudioPeerID,
        parameters: AudioSessionParameters,
        transport: AudioTransportKind,
        sessionID: AudioSessionID,
        codec: any AudioOpusCoding,
        nowNanos: UInt64
    ) -> Result<AudioSessionState, AudioStartFailure> {
        guard source == nil else { return .failure(.alreadyRunning) }
        switch authorization.request(
            direction: .capture,
            endpoint: .virtualMicrophone,
            peer: peer,
            parameters: parameters,
            transport: transport,
            audioSessionID: sessionID,
            nowNanos: nowNanos
        ) {
        case let .failure(denial):
            return .failure(.authorization(denial))
        case let .success(grant):
            do {
                let session = try AudioSourceSession(
                    grant: grant,
                    codec: codec,
                    integration: integration,
                    nowNanos: nowNanos
                )
                source = session
                return .success(session.state)
            } catch {
                _ = authorization.release(direction: .capture)
                return .failure(.invalidParameters(String(describing: error)))
            }
        }
    }

    public mutating func startSink(
        peer: AudioPeerID,
        endpoint: AudioEndpoint = .virtualMicrophone,
        parameters: AudioSessionParameters,
        transport: AudioTransportKind,
        sessionID: AudioSessionID,
        codec: any AudioOpusCoding,
        nowNanos: UInt64
    ) -> Result<AudioSessionState, AudioStartFailure> {
        guard sink == nil else { return .failure(.alreadyRunning) }
        switch authorization.request(
            direction: .playback,
            endpoint: endpoint,
            peer: peer,
            parameters: parameters,
            transport: transport,
            audioSessionID: sessionID,
            nowNanos: nowNanos
        ) {
        case let .failure(denial):
            return .failure(.authorization(denial))
        case let .success(grant):
            do {
                let session = try AudioSinkSession(
                    grant: grant,
                    codec: codec,
                    integration: integration,
                    nowNanos: nowNanos
                )
                sink = session
                return .success(session.state)
            } catch {
                _ = authorization.release(direction: .playback)
                return .failure(.invalidParameters(String(describing: error)))
            }
        }
    }

    @discardableResult
    public mutating func markNegotiated(direction: AudioDirection, nowNanos: UInt64) -> AudioSessionState? {
        switch direction {
        case .capture:
            guard var session = source else { return nil }
            _ = session.markNegotiated(nowNanos: nowNanos)
            source = session
            return session.state
        case .playback:
            guard var session = sink else { return nil }
            _ = session.markNegotiated(nowNanos: nowNanos)
            sink = session
            return session.state
        }
    }

    public mutating func submitCapture(
        _ frame: AudioPCMFrame,
        nowNanos: UInt64
    ) -> AudioSourcePublish {
        guard var session = source else { return .failed(.mediaNotActive) }
        let result = session.submit(frame, nowNanos: nowNanos)
        source = session
        return result
    }

    public mutating func pollOutbound(nowNanos: UInt64) -> [AudioPacket] {
        guard var session = source else { return [] }
        let packets = session.pollOutbound(nowNanos: nowNanos)
        source = session
        return packets
    }

    public mutating func receive(
        _ packet: AudioPacket,
        direction: AudioDirection = .playback,
        arrivalNanos: UInt64
    ) -> AudioReceiveResult {
        guard direction == .playback else {
            return .malformed("capture 方向不接受远端音频包")
        }
        guard let grant = authorization.activeGrant(for: .playback) else {
            return .notActive
        }
        guard authorization.accepts(
            direction: .playback,
            peer: grant.peer,
            audioSessionID: packet.sessionID,
            nowNanos: arrivalNanos
        ) else {
            return .staleSession
        }
        guard var session = sink else { return .notActive }
        let result = session.receive(packet, arrivalNanos: arrivalNanos)
        sink = session
        return result
    }

    public mutating func receiveDatagram(
        _ data: Data,
        arrivalNanos: UInt64
    ) -> AudioReceiveResult {
        guard let grant = authorization.activeGrant(for: .playback) else {
            return .notActive
        }
        do {
            let packet = try AudioPacket.decode(
                data,
                parameters: grant.parameters,
                maximumPacketBytes: grant.parameters.maximumPacketBytes
            )
            return receive(packet, direction: .playback, arrivalNanos: arrivalNanos)
        } catch {
            return .malformed(String(describing: error))
        }
    }

    public mutating func render(nowNanos: UInt64) -> AudioRenderResult {
        guard var session = sink else { return .closed }
        let result = session.pull(nowNanos: nowNanos)
        sink = session
        return result
    }

    /// Advances negotiation, stall and drain timers for both directions. A
    /// failure closes only that direction; the opposite direction keeps running.
    public mutating func tick(nowNanos: UInt64) -> [AudioSessionClosure] {
        guard clock.observe(nowNanos) else {
            var closures: [AudioSessionClosure] = []
            if let closure = closeSource(.clockRegressed) {
                closures.append(closure)
            }
            if let closure = closeSink(.clockRegressed) {
                closures.append(closure)
            }
            return closures
        }
        var closures: [AudioSessionClosure] = []
        if var session = source {
            if let failure = session.tick(nowNanos: nowNanos) {
                source = session
                if let closure = closeSource(failure) {
                    closures.append(closure)
                }
            } else {
                source = session
            }
        }
        if var session = sink {
            if let failure = session.tick(nowNanos: nowNanos) {
                sink = session
                if failure == .stopped {
                    if let closure = closeSink(nil) {
                        closures.append(closure)
                    }
                } else {
                    if let closure = closeSink(failure) {
                        closures.append(closure)
                    }
                }
            } else {
                sink = session
            }
        }
        return closures
    }

    @discardableResult
    /// Stops one direction. Playback with `fade == true` first enters draining
    /// (500 ms); keep calling `render`/`tick` and use the closure returned by
    /// `tick` to release the grant. Capture stops immediately.
    public mutating func stop(
        direction: AudioDirection,
        nowNanos: UInt64,
        fade: Bool = true
    ) -> AudioSessionClosure? {
        switch direction {
        case .capture:
            guard source != nil else { return nil }
            return closeSource(.stopped)
        case .playback:
            guard var session = sink else { return nil }
            if fade, session.isActive {
                session.beginDrain(nowNanos: nowNanos)
                sink = session
                return nil
            }
            return closeSink(.stopped)
        }
    }

    private mutating func apply(_ effects: [AudioAuthorizationEffect]) -> [AudioSessionClosure] {
        var closures: [AudioSessionClosure] = []
        for effect in effects {
            switch effect.grant.direction {
            case .capture:
                if let closure = closeSource(mapped(effect.reason)) {
                    closures.append(closure)
                }
            case .playback:
                if let closure = closeSink(mapped(effect.reason)) {
                    closures.append(closure)
                }
            }
        }
        return closures
    }

    private func mapped(_ reason: AudioClosureReason) -> AudioSessionFailure {
        switch reason {
        case .manualStop:
            return .stopped
        case .featureDisabled, .mainSessionChanged, .authorizationRevoked, .peerRevoked, .replaced:
            return .authorizationRevoked
        case .transportLost:
            return .mediaStall
        case .codecUnavailable:
            return .codecUnavailable("codec unavailable")
        case .clockRegressed:
            return .clockRegressed
        case .protocolViolation:
            return .packetRejected("协议错误")
        }
    }

    private mutating func closeSource(
        _ failure: AudioSessionFailure?
    ) -> AudioSessionClosure? {
        guard var session = source else { return nil }
        let grant = session.lifecycle.grant
        session.close(reason: closureReason(failure), failure: failure)
        source = nil
        _ = authorization.release(direction: .capture)
        return AudioSessionClosure(
            direction: .capture,
            grant: grant,
            reason: closureReason(failure),
            failure: failure
        )
    }

    private mutating func closeSink(
        _ failure: AudioSessionFailure?
    ) -> AudioSessionClosure? {
        guard var session = sink else { return nil }
        let grant = session.lifecycle.grant
        session.close(reason: closureReason(failure), failure: failure)
        sink = nil
        _ = authorization.release(direction: .playback)
        return AudioSessionClosure(
            direction: .playback,
            grant: grant,
            reason: closureReason(failure),
            failure: failure
        )
    }

    private func closureReason(_ failure: AudioSessionFailure?) -> AudioClosureReason {
        switch failure {
        case .authorizationRevoked:
            return .authorizationRevoked
        case .mediaStall:
            return .transportLost
        case .codecUnavailable, .codecFailure:
            return .codecUnavailable
        case .clockRegressed:
            return .clockRegressed
        case .packetRejected:
            return .protocolViolation
        case .stopped, .mediaNotActive, .negotiationTimeout, .remoteClosed, .timestampExhausted, .none:
            return .manualStop
        }
    }

}
