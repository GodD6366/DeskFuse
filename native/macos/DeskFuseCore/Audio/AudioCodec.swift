import Foundation

public enum AudioCodecAvailability: Equatable, Sendable {
    /// A real Opus implementation is available. The version is diagnostic only.
    case linked(version: String)
    case notLinked
    case failed(String)

    public var isUsable: Bool {
        if case .linked = self { return true }
        return false
    }

    public var diagnostic: String {
        switch self {
        case let .linked(version):
            return "opus=linked(\(version))"
        case .notLinked:
            return "opus=not_linked"
        case let .failed(reason):
            return "opus=failed(\(reason))"
        }
    }
}

/// Injected Opus boundary. The audio core never links libopus itself and never
/// fabricates a codec: `AudioCodecUnavailable` is the default and every call
/// fails with `codecUnavailable` until a real implementation is injected.
///
/// A production implementation is expected to be a small wrapper over
/// `opus_encoder_create`/`opus_decode` with fixed 48 kHz, 5/10/20 ms frames and
/// bounded packet sizes. This Phase 1 module does not include that wrapper.
public protocol AudioOpusCoding: Sendable {
    var identifier: String { get }
    var availability: AudioCodecAvailability { get }

    func encode(
        pcm: AudioPCMFrame,
        duration: AudioFrameDuration,
        bitrate: Int
    ) throws -> AudioOpusPayload

    func decode(
        _ payload: AudioOpusPayload,
        targetChannelCount: Int
    ) throws -> AudioPCMFrame

    /// Native Opus PLC (for example `opus_decode` with a nil data pointer). If
    /// unavailable, callers use the bounded fade-out fallback instead.
    func conceal(
        duration: AudioFrameDuration,
        channelCount: Int
    ) throws -> AudioPCMFrame
}

public extension AudioOpusCoding {
    /// Encodes exactly one negotiated frame and rejects larger/partial buffers
    /// before reaching the C boundary.
    func encodeFrame(
        pcm: AudioPCMFrame,
        duration: AudioFrameDuration,
        bitrate: Int
    ) throws -> AudioOpusPayload {
        guard pcm.sampleRate == AudioSessionParameters.sampleRate,
              pcm.frameCount == duration.samples(at: AudioSessionParameters.sampleRate)
        else {
            throw AudioDomainError.invalidParameters("编码输入必须正好是一帧 48 kHz PCM")
        }
        return try encode(pcm: pcm, duration: duration, bitrate: bitrate)
    }
}

/// Default codec for this phase. It reports the missing dependency honestly
/// instead of treating PCM as an Opus bitstream.
public struct AudioCodecUnavailable: AudioOpusCoding {
    public let identifier = "unavailable"
    public let availability: AudioCodecAvailability

    public init(reason: String = "libopus 尚未接入") {
        availability = .notLinked
        self.reason = String(reason.prefix(256))
    }

    private let reason: String

    public func encode(
        pcm: AudioPCMFrame,
        duration: AudioFrameDuration,
        bitrate: Int
    ) throws -> AudioOpusPayload {
        throw AudioDomainError.codecUnavailable(reason)
    }

    public func decode(
        _ payload: AudioOpusPayload,
        targetChannelCount: Int
    ) throws -> AudioPCMFrame {
        throw AudioDomainError.codecUnavailable(reason)
    }

    public func conceal(
        duration: AudioFrameDuration,
        channelCount: Int
    ) throws -> AudioPCMFrame {
        throw AudioDomainError.codecUnavailable(reason)
    }
}

/// What is actually connected in this build. Kept separate from negotiated
/// capability so a green unit path cannot be reported as end-to-end audio.
public struct AudioIntegrationStatus: Equatable, Sendable {
    public var codec: AudioCodecAvailability
    public var captureHALAttached: Bool
    public var renderHALAttached: Bool
    public var virtualDriverAttached: Bool
    /// SystemOutput capability exists in the protocol but remains opt-in and
    /// unimplemented in this phase.
    public var systemOutputReserved: Bool

    public init(
        codec: AudioCodecAvailability = .notLinked,
        captureHALAttached: Bool = false,
        renderHALAttached: Bool = false,
        virtualDriverAttached: Bool = false,
        systemOutputReserved: Bool = true
    ) {
        self.codec = codec
        self.captureHALAttached = captureHALAttached
        self.renderHALAttached = renderHALAttached
        self.virtualDriverAttached = virtualDriverAttached
        self.systemOutputReserved = systemOutputReserved
    }

    public static let phase1Unattached = AudioIntegrationStatus()

    public var isEndToEndCapable: Bool {
        codec.isUsable && captureHALAttached && renderHALAttached && virtualDriverAttached
    }

    public var diagnostic: String {
        var parts = [codec.diagnostic]
        parts.append("capture_hal=\(captureHALAttached ? "attached" : "not_attached")")
        parts.append("render_hal=\(renderHALAttached ? "attached" : "not_attached")")
        parts.append("virtual_driver=\(virtualDriverAttached ? "attached" : "not_attached")")
        parts.append("system_output=\(systemOutputReserved ? "reserved" : "unavailable")")
        return parts.joined(separator: " ")
    }
}

/// Hardware boundaries are protocols so the core can be wired later without
/// importing CoreAudio here. No implementation is shipped in this phase.
public protocol AudioCaptureSource: Sendable {
    var integration: AudioIntegrationStatus { get }
    func read(nowNanos: UInt64) throws -> AudioPCMFrame?
}

public protocol AudioRenderSink: Sendable {
    var integration: AudioIntegrationStatus { get }
    func render(_ frame: AudioPCMFrame, nowNanos: UInt64) throws
}
