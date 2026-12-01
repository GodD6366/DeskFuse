import Foundation

/// Candidate Phase 1 audio datagram layout:
///
/// ```text
/// [4B magic "DFA1"][1B version][1B kind][1B flags][1B reserved=0]
/// [8B audio_session_id LE][4B seq LE][8B timestamp_48k LE]
/// [2B opus_len LE][2B reserved=0][payload]
/// ```
///
/// The 32-byte header is fixed locally. It is not yet a frozen cross-stack
/// contract; sequence wraparound vectors still belong to Phase 0B.
public struct AudioPacket: Equatable, Sendable {
    public static let magic: [UInt8] = [0x44, 0x46, 0x41, 0x31] // "DFA1"
    public static let version: UInt8 = 1
    public static let headerBytes = 32
    public static let maximumTimestampSamples: UInt64 = 1 << 42

    public let sessionID: AudioSessionID
    public let sequence: UInt32
    /// Source monotonic sample clock at 48 kHz. It orders/diagnoses packets; it
    /// is never used as a cross-machine TTL.
    public let timestamp48k: UInt64
    public let kind: AudioPacketKind
    public let flags: AudioPacketFlags
    public let payload: Data

    /// Internal raw initializer used only after structural validation. Public
    /// callers must go through the Opus/silence/discontinuity initializers or
    /// the strict decoder, so arbitrary PCM cannot be relabeled as Opus.
    internal init(
        sessionID: AudioSessionID,
        sequence: UInt32,
        timestamp48k: UInt64,
        kind: AudioPacketKind,
        flags: AudioPacketFlags = [],
        payload: Data = Data()
    ) throws {
        guard timestamp48k <= Self.maximumTimestampSamples else {
            throw AudioDomainError.invalidPacket("音频时间戳超出会话上界")
        }
        guard flags.isSubset(of: .allowed) else {
            throw AudioDomainError.invalidPacket("音频包 flags 含未知位")
        }
        switch kind {
        case .opus:
            guard !payload.isEmpty else {
                throw AudioDomainError.opusPayloadMalformed("Opus 包不能为空")
            }
        case .silence, .discontinuity:
            guard payload.isEmpty else {
                throw AudioDomainError.invalidPacket("控制类音频包不允许带载荷")
            }
        }
        self.sessionID = sessionID
        self.sequence = sequence
        self.timestamp48k = timestamp48k
        self.kind = kind
        self.flags = flags
        self.payload = payload
    }

    /// Builds an Opus packet from an already validated payload. There is no
    /// initializer that accepts PCM here.
    public init(
        opus payload: AudioOpusPayload,
        sessionID: AudioSessionID,
        sequence: UInt32,
        timestamp48k: UInt64,
        flags: AudioPacketFlags = []
    ) throws {
        try self.init(
            sessionID: sessionID,
            sequence: sequence,
            timestamp48k: timestamp48k,
            kind: .opus,
            flags: flags,
            payload: payload.bytes
        )
    }

    public init(
        silence sessionID: AudioSessionID,
        sequence: UInt32,
        timestamp48k: UInt64,
        flags: AudioPacketFlags = []
    ) throws {
        try self.init(
            sessionID: sessionID,
            sequence: sequence,
            timestamp48k: timestamp48k,
            kind: .silence,
            flags: flags
        )
    }

    public init(
        discontinuity sessionID: AudioSessionID,
        sequence: UInt32,
        timestamp48k: UInt64,
        flags: AudioPacketFlags = []
    ) throws {
        try self.init(
            sessionID: sessionID,
            sequence: sequence,
            timestamp48k: timestamp48k,
            kind: .discontinuity,
            flags: flags
        )
    }

    public var opusByteCount: Int {
        kind == .opus ? payload.count : 0
    }

    public func encoded(maximumPacketBytes: Int) throws -> Data {
        let total = Self.headerBytes + payload.count
        guard maximumPacketBytes >= Self.headerBytes,
              maximumPacketBytes <= 1_400,
              total <= maximumPacketBytes
        else {
            throw AudioDomainError.packetTooLarge
        }
        guard payload.count <= Int(UInt16.max) else {
            throw AudioDomainError.packetTooLarge
        }

        var bytes = [UInt8]()
        bytes.reserveCapacity(total)
        bytes.append(contentsOf: Self.magic)
        bytes.append(Self.version)
        bytes.append(kind.rawValue)
        bytes.append(flags.rawValue)
        bytes.append(0)
        bytes.append(contentsOf: Self.littleEndian(sessionID.rawValue))
        bytes.append(contentsOf: Self.littleEndian(sequence))
        bytes.append(contentsOf: Self.littleEndian(timestamp48k))
        bytes.append(contentsOf: Self.littleEndian(UInt16(payload.count)))
        bytes.append(0)
        bytes.append(0)
        bytes.append(contentsOf: payload)
        return Data(bytes)
    }

    /// Strict decoder. Unknown versions/flags, truncated payloads, length
    /// mismatches, wrong audio structure and oversized datagrams are rejected
    /// before the packet can reach the jitter buffer.
    public static func decode(
        _ data: Data,
        parameters: AudioSessionParameters,
        maximumPacketBytes: Int? = nil
    ) throws -> AudioPacket {
        let limit = maximumPacketBytes ?? parameters.maximumPacketBytes
        guard limit >= headerBytes, limit <= 1_400 else {
            throw AudioDomainError.invalidPacket("音频包长上限无效")
        }
        guard data.count >= headerBytes, data.count <= limit else {
            throw data.count > limit ? AudioDomainError.packetTooLarge : AudioDomainError.invalidPacket("音频包头不完整")
        }

        let bytes = [UInt8](data)
        guard Array(bytes[0 ..< 4]) == magic else {
            throw AudioDomainError.invalidPacket("音频包 magic 不匹配")
        }
        guard bytes[4] == version else {
            throw AudioDomainError.invalidPacket("音频包版本不支持")
        }
        guard let kind = AudioPacketKind(rawValue: bytes[5]) else {
            throw AudioDomainError.invalidPacket("音频包 kind 无效")
        }
        let flags = AudioPacketFlags(rawValue: bytes[6])
        guard flags.isSubset(of: .allowed) else {
            throw AudioDomainError.invalidPacket("音频包 flags 含未知位")
        }
        guard bytes[7] == 0, bytes[30] == 0, bytes[31] == 0 else {
            throw AudioDomainError.invalidPacket("音频包保留字节非零")
        }

        let sessionRaw = littleEndianUInt64(bytes, at: 8)
        guard let sessionID = try? AudioSessionID(rawValue: sessionRaw) else {
            throw AudioDomainError.invalidSessionID
        }
        let sequence = littleEndianUInt32(bytes, at: 16)
        let timestamp = littleEndianUInt64(bytes, at: 20)
        guard timestamp <= maximumTimestampSamples else {
            throw AudioDomainError.invalidPacket("音频时间戳超出上界")
        }
        let declaredLength = Int(littleEndianUInt16(bytes, at: 28))
        guard declaredLength == data.count - headerBytes else {
            throw AudioDomainError.invalidPacket("Opus 长度字段与载荷不一致")
        }

        let payload = data.subdata(in: (data.startIndex + headerBytes) ..< data.endIndex)
        switch kind {
        case .opus:
            // Validate TOC/framing before buffering. This is structural
            // admission only; the real codec must still validate the bitstream.
            let validated = try AudioOpusPayload(
                bytes: payload,
                frameDuration: parameters.frameDuration,
                channelCount: parameters.channels
            )
            return try AudioPacket(
                opus: validated,
                sessionID: sessionID,
                sequence: sequence,
                timestamp48k: timestamp,
                flags: flags
            )
        case .silence, .discontinuity:
            guard payload.isEmpty else {
                throw AudioDomainError.invalidPacket("控制类音频包不允许带载荷")
            }
            return try AudioPacket(
                sessionID: sessionID,
                sequence: sequence,
                timestamp48k: timestamp,
                kind: kind,
                flags: flags
            )
        }
    }

    private static func littleEndian(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ]
    }

    private static func littleEndian(_ value: UInt64) -> [UInt8] {
        (0 ..< 8).map { UInt8((value >> ($0 * 8)) & 0xFF) }
    }

    private static func littleEndianUInt16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func littleEndianUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
            UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 |
            UInt32(bytes[offset + 3]) << 24
    }

    private static func littleEndianUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0 ..< 8).reversed() {
            value = value << 8 | UInt64(bytes[offset + index])
        }
        return value
    }
}

public enum AudioPacketKind: UInt8, Sendable {
    case opus = 1
    case silence = 2
    /// Sender-side playout discontinuity. The receiver discards queued frames
    /// and re-anchors on the next packet rather than playing stale speech.
    case discontinuity = 3
}

public struct AudioPacketFlags: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let endOfBurst = AudioPacketFlags(rawValue: 1 << 0)
    public static let allowed: AudioPacketFlags = [.endOfBurst]
}

/// 32-bit sequence arithmetic with half-range wraparound. Equality and
/// half-range distances are treated as "not newer" so a stalled receiver
/// cannot mistake an old packet for fresh audio.
public enum AudioSequence {
    public static func isNewer(_ candidate: UInt32, than reference: UInt32) -> Bool {
        let distance = candidate &- reference
        return distance != 0 && distance < 0x8000_0000
    }

    public static func forwardDistance(from reference: UInt32, to candidate: UInt32) -> Int? {
        let distance = candidate &- reference
        guard distance != 0, distance < 0x8000_0000 else { return nil }
        return Int(distance)
    }

    public static func advanced(_ value: UInt32, by count: Int) -> UInt32 {
        value &+ UInt32(truncatingIfNeeded: count)
    }
}

public enum AudioTimestamp {
    /// Positive forward delta, or nil for regression/jumps beyond `maximum`.
    public static func forwardDelta(
        newer: UInt64,
        older: UInt64,
        maximum: UInt64
    ) -> UInt64? {
        guard newer >= older else { return nil }
        let delta = newer - older
        guard delta <= maximum else { return nil }
        return delta
    }
}

/// One or more Opus frames from a single packet. The initializer parses the
/// RFC 6716 TOC and frame table so only structurally valid Opus can be built.
public struct AudioOpusPayload: Equatable, Sendable {
    public static let maximumBytes = 8_192
    public static let maximumBytesPerFrame = 1_275
    public static let maximumDurationMilliseconds = 120

    public let bytes: Data
    public let frameDuration: AudioFrameDuration
    public let channelCount: Int
    public let frameCount: Int

    public init(bytes: Data, frameDuration: AudioFrameDuration, channelCount: Int) throws {
        guard !bytes.isEmpty,
              bytes.count <= Self.maximumBytes,
              (1 ... 2).contains(channelCount)
        else {
            throw AudioDomainError.opusPayloadMalformed("Opus 载荷长度或声道无效")
        }
        let layout = try AudioOpusTOC.parse(bytes: [UInt8](bytes))
        guard layout.channelCount <= channelCount else {
            throw AudioDomainError.opusPayloadMalformed("Opus 立体声位与协商声道冲突")
        }
        let negotiatedUnits = frameDuration.rawValue * 2 / 5 // 2.5 ms units
        let packetUnits = layout.frameCount * layout.durationUnitsPerFrame
        guard packetUnits == negotiatedUnits else {
            throw AudioDomainError.opusPayloadMalformed("Opus 包时长与协商帧长不一致")
        }
        self.bytes = bytes
        self.frameDuration = frameDuration
        self.channelCount = layout.channelCount
        self.frameCount = layout.frameCount
    }

    /// Sender-side payload has no session identity; the packet adds it.
    public func payloadBytes() -> [UInt8] {
        [UInt8](bytes)
    }
}

/// Strict, allocation-bounded Opus packet table parser.
enum AudioOpusTOC {
    struct Layout: Equatable {
        let frameCount: Int
        let durationUnitsPerFrame: Int
        let channelCount: Int
    }

    private static let durationUnits: [Int] = [
        4, 8, 16, 24, // SILK NB: 10/20/40/60 ms
        4, 8, 16, 24, // SILK MB
        4, 8, 16, 24, // SILK WB
        4, 8, // Hybrid SWB 10/20
        4, 8, // Hybrid FB 10/20
        1, 2, 4, 8, // CELT NB 2.5/5/10/20
        1, 2, 4, 8, // CELT WB
        1, 2, 4, 8, // CELT SWB
        1, 2, 4, 8, // CELT FB
    ]

    static func parse(bytes: [UInt8]) throws -> Layout {
        guard let toc = bytes.first else {
            throw AudioDomainError.opusPayloadMalformed("缺少 TOC")
        }
        let config = Int(toc >> 3)
        let stereo = (toc & 0x04) != 0
        let code = Int(toc & 0x03)
        let units = durationUnits[config]
        let channelCount = stereo ? 2 : 1
        let body = Array(bytes.dropFirst())

        let frames: [Int]
        switch code {
        case 0:
            guard !body.isEmpty else {
                throw AudioDomainError.opusPayloadMalformed("单帧 Opus 载荷为空")
            }
            frames = [body.count]
        case 1:
            guard body.count >= 2, body.count % 2 == 0 else {
                throw AudioDomainError.opusPayloadMalformed("双帧 CBR 长度无效")
            }
            let size = body.count / 2
            frames = [size, size]
        case 2:
            guard body.count >= 3 else {
                throw AudioDomainError.opusPayloadMalformed("双帧 VBR 长度不足")
            }
            let first = Int(body[0])
            let second = body.count - 1 - first
            guard first > 0, second > 0 else {
                throw AudioDomainError.opusPayloadMalformed("双帧 VBR 帧长为零")
            }
            frames = [first, second]
        case 3:
            frames = try parseArbitraryFrames(body)
        default:
            throw AudioDomainError.opusPayloadMalformed("Opus code 无效")
        }

        guard (1 ... 48).contains(frames.count),
              frames.allSatisfy({ $0 > 0 && $0 <= AudioOpusPayload.maximumBytesPerFrame })
        else {
            throw AudioDomainError.opusPayloadMalformed("Opus 帧数量或单帧长度无效")
        }
        guard frames.count * units * 5 / 2 <= AudioOpusPayload.maximumDurationMilliseconds else {
            throw AudioDomainError.opusPayloadMalformed("Opus 包超过 120 ms")
        }
        return Layout(
            frameCount: frames.count,
            durationUnitsPerFrame: units,
            channelCount: channelCount
        )
    }

    private static func parseArbitraryFrames(_ body: [UInt8]) throws -> [Int] {
        guard let descriptor = body.first else {
            throw AudioDomainError.opusPayloadMalformed("缺少帧表")
        }
        let isVBR = (descriptor & 0x80) != 0
        let hasPadding = (descriptor & 0x40) != 0
        let count = Int(descriptor & 0x3F)
        guard (1 ... 48).contains(count) else {
            throw AudioDomainError.opusPayloadMalformed("Opus 帧数量无效")
        }

        var index = 1
        var paddingBytes = 0
        if hasPadding {
            var paddingLength = 0
            var paddingHeaderBytes = 0
            while index < body.count {
                let value = Int(body[index])
                index += 1
                paddingHeaderBytes += 1
                guard paddingHeaderBytes <= 255 else {
                    throw AudioDomainError.opusPayloadMalformed("Opus padding 头过长")
                }
                paddingLength += value
                guard paddingLength <= body.count else {
                    throw AudioDomainError.opusPayloadMalformed("Opus padding 超出载荷")
                }
                if value != 255 { break }
            }
            paddingBytes = paddingLength
        }

        let dataEnd = body.count - paddingBytes
        guard index <= dataEnd else {
            throw AudioDomainError.opusPayloadMalformed("Opus padding 覆盖帧数据")
        }
        let remaining = dataEnd - index
        if count == 1 {
            guard remaining > 0 else {
                throw AudioDomainError.opusPayloadMalformed("单帧 Opus 载荷为空")
            }
            return [remaining]
        }
        if count == 2 {
            guard remaining >= 3 else {
                throw AudioDomainError.opusPayloadMalformed("双帧长度不足")
            }
            let first = Int(body[index])
            let second = remaining - 1 - first
            guard first > 0, second > 0 else {
                throw AudioDomainError.opusPayloadMalformed("双帧帧长为零")
            }
            return [first, second]
        }

        if isVBR {
            guard remaining >= count - 1 else {
                throw AudioDomainError.opusPayloadMalformed("VBR 帧表不完整")
            }
            var sizes: [Int] = []
            var lengths = 0
            for _ in 0 ..< count - 1 {
                let value = Int(body[index])
                index += 1
                sizes.append(value)
                lengths += value
                guard lengths <= remaining - (count - 1) else {
                    throw AudioDomainError.opusPayloadMalformed("VBR 帧长总和超界")
                }
            }
            let last = remaining - (count - 1) - lengths
            guard last > 0 else {
                throw AudioDomainError.opusPayloadMalformed("VBR 末帧长度无效")
            }
            sizes.append(last)
            return sizes
        }

        guard remaining % count == 0 else {
            throw AudioDomainError.opusPayloadMalformed("CBR 帧长不能整除")
        }
        let size = remaining / count
        guard size > 0 else {
            throw AudioDomainError.opusPayloadMalformed("CBR 帧长为零")
        }
        return Array(repeating: size, count: count)
    }
}
