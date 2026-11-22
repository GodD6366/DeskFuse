import COpus
import Foundation
import Synchronization

/// Opus application hint passed to the encoder.
public enum OpusApplication: Int32, Sendable {
    case voip = 2048
    case audio = 2049
    case lowDelay = 2051
}

/// Opus signal hint. `voice` prefers SILK for speech; `music` keeps more CELT.
public enum OpusSignal: Int32, Sendable {
    case voice = 3001
    case music = 3002
}

/// Static encoder configuration. Frame duration and channel count are fixed per
/// instance because both the encoder and decoder allocate their state at
/// creation.
public struct OpusCodecConfiguration: Equatable, Sendable {
    public var channels: Int
    public var frameDuration: AudioFrameDuration
    public var bitrate: Int
    public var complexity: Int
    public var packetLossPercent: Int
    public var application: OpusApplication
    public var signal: OpusSignal
    public var enableInbandFEC: Bool
    public var enableVBR: Bool

    public init(
        channels: Int,
        frameDuration: AudioFrameDuration,
        bitrate: Int,
        complexity: Int = 10,
        packetLossPercent: Int = 0,
        application: OpusApplication = .voip,
        signal: OpusSignal = .voice,
        enableInbandFEC: Bool = false,
        enableVBR: Bool = true
    ) {
        self.channels = channels
        self.frameDuration = frameDuration
        self.bitrate = bitrate
        self.complexity = complexity
        self.packetLossPercent = packetLossPercent
        self.application = application
        self.signal = signal
        self.enableInbandFEC = enableInbandFEC
        self.enableVBR = enableVBR
    }

    func validate() throws {
        guard (1 ... 2).contains(channels) else {
            throw AudioDomainError.invalidParameters("Opus 声道数必须在 1...2")
        }
        guard (6_000 ... 256_000).contains(bitrate) else {
            throw AudioDomainError.invalidParameters("Opus 码率超出 6...256 kbps")
        }
        guard (0 ... 10).contains(complexity) else {
            throw AudioDomainError.invalidParameters("Opus complexity 必须在 0...10")
        }
        guard (0 ... 100).contains(packetLossPercent) else {
            throw AudioDomainError.invalidParameters("Opus 丢包百分比必须在 0...100")
        }
    }
}

/// Builds one codec per audio session. Encoder and decoder objects carry
/// history (notably PLC), so two sessions must never share an instance.
public struct OpusCodecFactory: Sendable {
    public var complexity: Int
    public var packetLossPercent: Int
    public var application: OpusApplication
    public var signal: OpusSignal
    public var enableInbandFEC: Bool
    public var enableVBR: Bool
    public var bitrateOverride: Int?

    public init(
        complexity: Int = 10,
        packetLossPercent: Int = 0,
        application: OpusApplication = .voip,
        signal: OpusSignal = .voice,
        enableInbandFEC: Bool = false,
        enableVBR: Bool = true,
        bitrateOverride: Int? = nil
    ) {
        self.complexity = complexity
        self.packetLossPercent = packetLossPercent
        self.application = application
        self.signal = signal
        self.enableInbandFEC = enableInbandFEC
        self.enableVBR = enableVBR
        self.bitrateOverride = bitrateOverride
    }

    public func makeCodec(for parameters: AudioSessionParameters) throws -> OpusCodec {
        let configuration = OpusCodecConfiguration(
            channels: parameters.channels,
            frameDuration: parameters.frameDuration,
            bitrate: bitrateOverride ?? parameters.bitrate,
            complexity: complexity,
            packetLossPercent: packetLossPercent,
            application: application,
            signal: signal,
            enableInbandFEC: enableInbandFEC,
            enableVBR: enableVBR
        )
        return try OpusCodec(configuration: configuration)
    }
}

public struct OpusCodecStatistics: Equatable, Sendable {
    public internal(set) var encodedPackets = 0
    public internal(set) var encodedBytes = 0
    public internal(set) var decodedPackets = 0
    public internal(set) var concealedPackets = 0
    public internal(set) var encodeFailures = 0
    public internal(set) var decodeFailures = 0
    public internal(set) var lastEncodeBytes = 0

    public init() {}
}

/// Real 48 kHz Opus encode/decode/PLC over the vendored libopus build.
///
/// The C library is not internally synchronized, so every call takes a mutex.
/// Frame duration and channel count are fixed at creation; a mismatched call is
/// rejected before it reaches C. `close()` releases both codec objects
/// deterministically and turns later calls into errors. The instance is still
/// safe to call after `close()`; it does not dereference freed pointers.
public final class OpusCodec: AudioOpusCoding, @unchecked Sendable {
    private struct State {
        var encoder: OpaquePointer?
        var decoder: OpaquePointer?
        var statistics = OpusCodecStatistics()
        var lastBitrate: Int?
        var isClosed = false

        mutating func destroy() {
            if let encoder {
                df_opus_encoder_destroy(encoder)
            }
            if let decoder {
                df_opus_decoder_destroy(decoder)
            }
            encoder = nil
            decoder = nil
            isClosed = true
        }
    }

    public static let version = String(cString: df_opus_version_string())

    public static var linkedAvailability: AudioCodecAvailability {
        .linked(version: version)
    }

    public let configuration: OpusCodecConfiguration
    public let identifier: String
    public let availability: AudioCodecAvailability

    private let state: Mutex<State>

    public init(configuration: OpusCodecConfiguration) throws {
        try configuration.validate()

        var encoderError: Int32 = 0
        let encoder = df_opus_encoder_create(
            Int32(AudioSessionParameters.sampleRate),
            Int32(configuration.channels),
            configuration.application.rawValue,
            &encoderError
        )
        guard let encoder else {
            throw AudioDomainError.codecUnavailable(Self.describe(encoderError))
        }

        var decoderError: Int32 = 0
        let decoder = df_opus_decoder_create(
            Int32(AudioSessionParameters.sampleRate),
            Int32(configuration.channels),
            &decoderError
        )
        guard let decoder else {
            df_opus_encoder_destroy(encoder)
            throw AudioDomainError.codecUnavailable(Self.describe(decoderError))
        }

        var setupFailure: AudioDomainError?
        func require(_ code: Int32) {
            if code < 0, setupFailure == nil {
                setupFailure = .codecUnavailable(Self.describe(code))
            }
        }
        require(df_opus_encoder_set_bitrate(encoder, Int32(configuration.bitrate)))
        require(df_opus_encoder_set_complexity(encoder, Int32(configuration.complexity)))
        require(df_opus_encoder_set_vbr(encoder, configuration.enableVBR ? 1 : 0))
        // DTX is owned by AudioSourceSession, which emits explicit silence
        // packets. Enabling libopus DTX as well would produce packets that the
        // core's frame-table validation treats as malformed.
        require(df_opus_encoder_set_dtx(encoder, 0))
        require(df_opus_encoder_set_inband_fec(encoder, configuration.enableInbandFEC ? 1 : 0))
        require(df_opus_encoder_set_packet_loss_percent(encoder, Int32(configuration.packetLossPercent)))
        require(df_opus_encoder_set_signal(encoder, configuration.signal.rawValue))
        require(df_opus_encoder_set_expert_frame_duration(encoder, Int32(configuration.frameDuration.rawValue)))

        if let setupFailure {
            df_opus_encoder_destroy(encoder)
            df_opus_decoder_destroy(decoder)
            throw setupFailure
        }

        self.configuration = configuration
        identifier = "libopus-\(Self.version.replacingOccurrences(of: "libopus ", with: ""))"
        availability = .linked(version: Self.version)
        state = Mutex(
            State(
                encoder: encoder,
                decoder: decoder,
                lastBitrate: configuration.bitrate
            )
        )
    }

    deinit {
        state.withLock { $0.destroy() }
    }

    public var isClosed: Bool {
        state.withLock { $0.isClosed }
    }

    public var statistics: OpusCodecStatistics {
        state.withLock { $0.statistics }
    }

    /// Releases both libopus objects. Safe to call more than once.
    public func close() {
        state.withLock { $0.destroy() }
    }

    public func encode(
        pcm: AudioPCMFrame,
        duration: AudioFrameDuration,
        bitrate: Int
    ) throws -> AudioOpusPayload {
        guard duration == configuration.frameDuration else {
            throw AudioDomainError.invalidParameters("Opus 编解码器帧长与协商不一致")
        }
        guard pcm.sampleRate == AudioSessionParameters.sampleRate,
              pcm.channelCount == configuration.channels,
              pcm.frameCount == duration.samples(at: AudioSessionParameters.sampleRate)
        else {
            throw AudioDomainError.invalidParameters("Opus 编码输入不是配置的 48 kHz 固定帧")
        }
        guard (6_000 ... 256_000).contains(bitrate) else {
            throw AudioDomainError.invalidParameters("Opus 码率超出 6...256 kbps")
        }

        let frameCount = pcm.frameCount
        let sampleCount = pcm.samples.count
        var input = [Float](repeating: 0, count: sampleCount)
        for index in 0 ..< sampleCount {
            let value = pcm.samples[index]
            input[index] = value.isFinite ? min(max(value, -1), 1) : 0
        }
        var output = [UInt8](repeating: 0, count: Int(DF_OPUS_MAX_PACKET_BYTES))

        return try state.withLock { state in
            guard !state.isClosed, let encoder = state.encoder else {
                throw AudioDomainError.codecRejected("Opus 编码器已关闭")
            }
            if state.lastBitrate != bitrate {
                let code = df_opus_encoder_set_bitrate(encoder, Int32(bitrate))
                guard code >= 0 else {
                    state.statistics.encodeFailures += 1
                    throw AudioDomainError.codecRejected(Self.describe(code))
                }
                state.lastBitrate = bitrate
            }

            let result = input.withUnsafeBufferPointer { source in
                output.withUnsafeMutableBufferPointer { destination in
                    df_opus_encode_float(
                        encoder,
                        source.baseAddress,
                        Int32(frameCount),
                        destination.baseAddress,
                        Int32(destination.count)
                    )
                }
            }
            guard result > 0, Int(result) <= output.count else {
                state.statistics.encodeFailures += 1
                throw AudioDomainError.codecRejected(
                    result < 0 ? Self.describe(result) : "Opus 编码包长超出上限"
                )
            }
            let payload: AudioOpusPayload
            do {
                payload = try AudioOpusPayload(
                    bytes: Data(output[0 ..< Int(result)]),
                    frameDuration: duration,
                    channelCount: configuration.channels
                )
            } catch {
                state.statistics.encodeFailures += 1
                throw AudioDomainError.codecRejected("Opus 编码输出未通过帧表校验")
            }
            state.statistics.encodedPackets += 1
            state.statistics.lastEncodeBytes = Int(result)
            state.statistics.encodedBytes = min(
                state.statistics.encodedBytes + Int(result),
                Int.max - 1
            )
            return payload
        }
    }

    public func decode(
        _ payload: AudioOpusPayload,
        targetChannelCount: Int
    ) throws -> AudioPCMFrame {
        guard payload.frameDuration == configuration.frameDuration else {
            throw AudioDomainError.invalidParameters("Opus 载荷帧长与配置不一致")
        }
        guard targetChannelCount == configuration.channels else {
            throw AudioDomainError.invalidParameters("Opus 解码声道与配置不一致")
        }
        guard payload.bytes.count <= Int(DF_OPUS_MAX_PACKET_BYTES) else {
            throw AudioDomainError.codecRejected("Opus 载荷超过单包上限")
        }

        let frameCount = payload.frameDuration.samples(at: AudioSessionParameters.sampleRate)
        let sampleCount = frameCount * configuration.channels
        var pcm = [Float](repeating: 0, count: sampleCount)

        try state.withLock { state in
            guard !state.isClosed, let decoder = state.decoder else {
                throw AudioDomainError.codecRejected("Opus 解码器已关闭")
            }
            let result = payload.bytes.withUnsafeBytes { raw in
                pcm.withUnsafeMutableBufferPointer { destination in
                    df_opus_decode_float(
                        decoder,
                        raw.bindMemory(to: UInt8.self).baseAddress,
                        Int32(payload.bytes.count),
                        destination.baseAddress,
                        Int32(frameCount),
                        0
                    )
                }
            }
            guard result >= 0, Int(result) * configuration.channels == sampleCount else {
                state.statistics.decodeFailures += 1
                throw AudioDomainError.codecRejected(
                    result < 0 ? Self.describe(result) : "Opus 解码帧数与协商不一致"
                )
            }
            state.statistics.decodedPackets += 1
        }
        return try makeFrame(pcm, frameCount: frameCount)
    }

    public func conceal(
        duration: AudioFrameDuration,
        channelCount: Int
    ) throws -> AudioPCMFrame {
        guard duration == configuration.frameDuration,
              channelCount == configuration.channels
        else {
            throw AudioDomainError.invalidParameters("Opus PLC 参数与配置不一致")
        }

        let frameCount = duration.samples(at: AudioSessionParameters.sampleRate)
        let sampleCount = frameCount * channelCount
        var pcm = [Float](repeating: 0, count: sampleCount)

        try state.withLock { state in
            guard !state.isClosed, let decoder = state.decoder else {
                throw AudioDomainError.codecRejected("Opus 解码器已关闭")
            }
            let result = pcm.withUnsafeMutableBufferPointer { destination in
                df_opus_conceal_float(
                    decoder,
                    destination.baseAddress,
                    Int32(frameCount)
                )
            }
            guard result >= 0, Int(result) * channelCount == sampleCount else {
                state.statistics.decodeFailures += 1
                throw AudioDomainError.codecRejected(
                    result < 0 ? Self.describe(result) : "Opus PLC 帧数与协商不一致"
                )
            }
            state.statistics.concealedPackets += 1
        }
        return try makeFrame(pcm, frameCount: frameCount)
    }

    private func makeFrame(_ samples: [Float], frameCount: Int) throws -> AudioPCMFrame {
        var sanitized = samples
        for index in sanitized.indices {
            let value = sanitized[index]
            if !value.isFinite {
                sanitized[index] = 0
            } else if value > 1 {
                sanitized[index] = 1
            } else if value < -1 {
                sanitized[index] = -1
            }
        }
        guard sanitized.count == frameCount * configuration.channels else {
            throw AudioDomainError.codecRejected("Opus 解码样本数异常")
        }
        return try AudioPCMFrame(
            sampleRate: AudioSessionParameters.sampleRate,
            channelCount: configuration.channels,
            samples: sanitized
        )
    }

    private static func describe(_ code: Int32) -> String {
        let message = String(cString: df_opus_strerror(code))
        return "opus \(code): \(message)"
    }
}
