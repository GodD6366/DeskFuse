import Dispatch
import Foundation

/// Phase 1 audio core errors. These are local validation/state errors, not
/// frozen wire error codes; negotiated audio errors still belong to Control.
public enum AudioDomainError: Error, Equatable, Sendable {
    case invalidParameters(String)
    case invalidPeer
    case invalidSessionID
    case invalidPacket(String)
    case packetTooLarge
    case opusPayloadMalformed(String)
    case codecUnavailable(String)
    case codecRejected(String)
    case clockRegressed
    case sessionClosed
    case sessionNotNegotiated
    case staleSession
    case bufferOverflow
    case transportBudgetExceeded
    case unsupportedTransport
}

/// Opaque audio peer identity. Audio never reuses the discovery cache: the
/// coordinator receives the hash from the current trusted PeerSession.
public struct AudioPeerID: Hashable, Sendable {
    public static let byteCount = 32

    public let publicKeyHash: [UInt8]

    public init(publicKeyHash: [UInt8]) throws {
        guard publicKeyHash.count == Self.byteCount else {
            throw AudioDomainError.invalidPeer
        }
        self.publicKeyHash = publicKeyHash
    }
}

/// Random per media session identifier. Restarting audio always allocates a new
/// value; packets from an earlier value are dropped without touching playout.
public struct AudioSessionID: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue != 0 else { throw AudioDomainError.invalidSessionID }
        self.rawValue = rawValue
    }

    public static func random<R: RandomNumberGenerator>(using generator: inout R) -> AudioSessionID {
        for _ in 0 ..< 8 {
            let value = UInt64.random(in: .min ... .max, using: &generator)
            if value != 0 {
                return AudioSessionID(unchecked: value)
            }
        }
        // A pathological generator must not make session creation unbounded.
        return AudioSessionID(unchecked: 1)
    }

    public static func systemRandom() -> AudioSessionID {
        var generator = SystemRandomNumberGenerator()
        return random(using: &generator)
    }

    init(unchecked rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// The two directions own independent sessions, budgets and authorization.
public enum AudioDirection: UInt8, CaseIterable, Sendable {
    /// Capture the physical microphone on this Mac and publish it to the peer's
    /// virtual microphone.
    case capture = 1
    /// Receive the peer's captured audio and render it locally.
    case playback = 2
}

public enum AudioEndpoint: UInt8, CaseIterable, Sendable {
    case virtualMicrophone = 1
    /// Reserved capability. It is never enabled by default and requires an
    /// explicit policy opt-in.
    case systemOutput = 2
}

public enum AudioTransportKind: UInt8, CaseIterable, Sendable {
    case quic = 1
    case tcp = 2
}

public enum AudioFrameDuration: Int, CaseIterable, Sendable {
    case ms5 = 5
    case ms10 = 10
    case ms20 = 20

    public var nanoseconds: UInt64 {
        UInt64(rawValue) * 1_000_000
    }

    public func samples(at sampleRate: Int) -> Int {
        sampleRate * rawValue / 1000
    }
}

/// Per-transport limits. QUIC and TCP are deliberately different budgets:
/// TCP keeps 20 ms frames and a larger delay allowance because head-of-line
/// blocking is expected. These values are provisional candidate budgets until
/// Phase 0A/0B measures real hardware and freezes numbers.
public struct AudioTransportBudget: Equatable, Sendable {
    public let transport: AudioTransportKind
    public let frameDuration: AudioFrameDuration
    public let minimumDelayNanos: UInt64
    public let initialDelayNanos: UInt64
    public let maximumDelayNanos: UInt64
    public let lateWindowNanos: UInt64
    public let maximumOutboundPackets: Int
    public let maximumOutboundBytes: Int
    public let maximumInboundPackets: Int
    public let maximumPacketsPerPull: Int

    public init(
        transport: AudioTransportKind,
        frameDuration: AudioFrameDuration,
        minimumDelayNanos: UInt64,
        initialDelayNanos: UInt64,
        maximumDelayNanos: UInt64,
        lateWindowNanos: UInt64,
        maximumOutboundPackets: Int,
        maximumOutboundBytes: Int,
        maximumInboundPackets: Int,
        maximumPacketsPerPull: Int = 2
    ) throws {
        guard transport != .tcp || frameDuration == .ms20 else {
            throw AudioDomainError.invalidParameters("TCP 音频固定 20ms 帧")
        }
        guard minimumDelayNanos >= 1_000_000,
              minimumDelayNanos <= initialDelayNanos,
              initialDelayNanos <= maximumDelayNanos,
              maximumDelayNanos <= 500_000_000,
              lateWindowNanos >= maximumDelayNanos,
              lateWindowNanos <= 2_000_000_000
        else {
            throw AudioDomainError.invalidParameters("音频延迟预算无效")
        }
        guard (1 ... 128).contains(maximumOutboundPackets),
              (128 ... 8 * 1024 * 1024).contains(maximumOutboundBytes),
              (4 ... 256).contains(maximumInboundPackets),
              (1 ... 8).contains(maximumPacketsPerPull)
        else {
            throw AudioDomainError.invalidParameters("音频队列预算无效")
        }
        self.transport = transport
        self.frameDuration = frameDuration
        self.minimumDelayNanos = minimumDelayNanos
        self.initialDelayNanos = initialDelayNanos
        self.maximumDelayNanos = maximumDelayNanos
        self.lateWindowNanos = lateWindowNanos
        self.maximumOutboundPackets = maximumOutboundPackets
        self.maximumOutboundBytes = maximumOutboundBytes
        self.maximumInboundPackets = maximumInboundPackets
        self.maximumPacketsPerPull = maximumPacketsPerPull
    }

    public static let quic = try! AudioTransportBudget(
        transport: .quic,
        frameDuration: .ms5,
        minimumDelayNanos: 3_000_000,
        initialDelayNanos: 10_000_000,
        maximumDelayNanos: 40_000_000,
        lateWindowNanos: 250_000_000,
        maximumOutboundPackets: 64,
        maximumOutboundBytes: 64_000,
        maximumInboundPackets: 64
    )

    /// TCP has its own budget: 20 ms frames, a larger target/maximum delay and
    /// fewer queued packets (no attempt to hide head-of-line blocking).
    public static let tcp = try! AudioTransportBudget(
        transport: .tcp,
        frameDuration: .ms20,
        minimumDelayNanos: 30_000_000,
        // Start with two 20 ms frames. The jitter buffer still adapts up to 250 ms.
        initialDelayNanos: 40_000_000,
        maximumDelayNanos: 250_000_000,
        lateWindowNanos: 500_000_000,
        maximumOutboundPackets: 32,
        maximumOutboundBytes: 32_000,
        maximumInboundPackets: 48
    )

    public static func standard(for transport: AudioTransportKind) -> AudioTransportBudget {
        switch transport {
        case .quic: .quic
        case .tcp: .tcp
        }
    }
}

/// Negotiated media parameters. This is the local Phase 1 model, not a frozen
/// Control schema. Only 48 kHz is accepted now because the packet timestamp is
/// defined in 48 kHz sample units.
public struct AudioSessionParameters: Equatable, Sendable {
    public static let sampleRate = 48_000

    public let channels: Int
    public let frameDuration: AudioFrameDuration
    public let bitrate: Int
    public let maximumPacketBytes: Int
    public let minimumJitterDelayNanos: UInt64
    public let initialJitterDelayNanos: UInt64
    public let maximumJitterDelayNanos: UInt64
    public let maximumConcealedFrames: Int

    public init(
        channels: Int = 1,
        frameDuration: AudioFrameDuration = .ms5,
        bitrate: Int = 32_000,
        maximumPacketBytes: Int = 1200,
        minimumJitterDelayNanos: UInt64 = 3_000_000,
        initialJitterDelayNanos: UInt64 = 10_000_000,
        maximumJitterDelayNanos: UInt64 = 500_000_000,
        maximumConcealedFrames: Int = 6
    ) throws {
        guard (1 ... 2).contains(channels) else {
            throw AudioDomainError.invalidParameters("声道数必须在 1...2")
        }
        guard (6_000 ... 256_000).contains(bitrate) else {
            throw AudioDomainError.invalidParameters("Opus 码率超出 6...256 kbps")
        }
        guard (AudioPacket.headerBytes ... 1_400).contains(maximumPacketBytes) else {
            throw AudioDomainError.invalidParameters("音频包长上限必须在包头到 1400B")
        }
        guard minimumJitterDelayNanos >= 1_000_000,
              initialJitterDelayNanos >= minimumJitterDelayNanos,
              maximumJitterDelayNanos >= initialJitterDelayNanos,
              maximumJitterDelayNanos <= 500_000_000
        else {
            throw AudioDomainError.invalidParameters("抖动缓冲范围无效")
        }
        guard (0 ... 12).contains(maximumConcealedFrames) else {
            throw AudioDomainError.invalidParameters("PLC 帧数上限无效")
        }
        self.channels = channels
        self.frameDuration = frameDuration
        self.bitrate = bitrate
        self.maximumPacketBytes = maximumPacketBytes
        self.minimumJitterDelayNanos = minimumJitterDelayNanos
        self.initialJitterDelayNanos = initialJitterDelayNanos
        self.maximumJitterDelayNanos = maximumJitterDelayNanos
        self.maximumConcealedFrames = maximumConcealedFrames
    }

    public var sampleRate: Int { Self.sampleRate }

    public var samplesPerFrame: Int {
        frameDuration.samples(at: Self.sampleRate)
    }

    public var maximumSamplesPerBuffer: Int {
        samplesPerFrame * channels
    }
}

/// Interleaved PCM after decode/capture. A PCM buffer is intentionally a
/// different type from an Opus payload: nothing can silently relabel PCM as
/// Opus on the wire.
public struct AudioPCMFrame: Equatable, Sendable {
    public static let maximumSamples = 8_192

    public let sampleRate: Int
    public let channelCount: Int
    public let samples: [Float]

    public init(sampleRate: Int, channelCount: Int, samples: [Float]) throws {
        guard sampleRate == AudioSessionParameters.sampleRate else {
            throw AudioDomainError.invalidParameters("PCM 采样率必须为 48 kHz")
        }
        guard (1 ... 2).contains(channelCount) else {
            throw AudioDomainError.invalidParameters("PCM 声道数必须在 1...2")
        }
        guard !samples.isEmpty,
              samples.count <= Self.maximumSamples,
              samples.count % channelCount == 0
        else {
            throw AudioDomainError.invalidParameters("PCM 样本数量无效")
        }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.samples = samples
    }

    public static func silence(
        frames: Int,
        channelCount: Int,
        sampleRate: Int = AudioSessionParameters.sampleRate
    ) throws -> AudioPCMFrame {
        guard frames > 0,
              (1 ... 2).contains(channelCount),
              frames <= Self.maximumSamples / channelCount
        else {
            throw AudioDomainError.invalidParameters("静音 PCM 长度无效")
        }
        return try AudioPCMFrame(
            sampleRate: sampleRate,
            channelCount: channelCount,
            samples: [Float](repeating: 0, count: frames * channelCount)
        )
    }

    public var frameCount: Int { samples.count / channelCount }
}

public enum AudioTime {
    public static let sampleRate: UInt64 = 48_000

    public static func samplesToNanos(_ samples: UInt64) -> UInt64 {
        let seconds = samples / sampleRate
        let remainder = samples % sampleRate
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return .max }
        let fraction = remainder * 1_000_000_000 / sampleRate
        return saturatingAdd(whole, fraction)
    }

    public static func nanosToSamples(_ nanos: UInt64) -> UInt64 {
        let seconds = nanos / 1_000_000_000
        let remainder = nanos % 1_000_000_000
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: sampleRate)
        if overflow { return .max }
        let fraction = remainder * sampleRate / 1_000_000_000
        return saturatingAdd(whole, fraction)
    }

    public static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : value
    }

    public static func saturatingSubtract(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        lhs >= rhs ? lhs - rhs : 0
    }
}

public enum AudioMonotonicClock {
    public static func nowNanos() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

/// Monotonic local clock guard shared by session, jitter buffer and drift code.
public struct AudioClockGuard: Equatable, Sendable {
    public private(set) var lastNanos: UInt64?
    public private(set) var regressionCount: Int

    public init() {
        lastNanos = nil
        regressionCount = 0
    }

    public mutating func observe(_ nowNanos: UInt64) -> Bool {
        if let lastNanos, nowNanos < lastNanos {
            regressionCount = min(regressionCount + 1, 1_000_000)
            return false
        }
        lastNanos = nowNanos
        return true
    }

    public mutating func reset() {
        lastNanos = nil
    }
}
