import Foundation

public enum AudioMediaError: String, Error, Equatable, Sendable {
    case notActive
    case notNegotiated
    case bindingMismatch
    case directionBusy
    case duplicateSession
    case transportMismatch
    case payloadTooLarge
    case wrongSession
    case channelUnavailable
    case queueBackpressure
    case closed
}

/// Local, non-authoritative media counters for diagnostics. Nothing here is
/// sent to the peer or treated as delivery proof.
public struct AudioMediaStatus: Equatable, Sendable {
    public var channelOpen = false
    public var sendArmed = false
    public var receiveArmed = false
    public var queuedPackets = 0
    public var queuedBytes = 0
    public var sentPackets = 0
    public var receivedPackets = 0
    public var droppedPackets = 0
    public var malformedFrames = 0
    public var droppedControlMessages = 0
    public var framingFailures = 0
    public var lastError: String?

    public init() {}
}

/// Structural admission for one media payload before it reaches the audio
/// module. The audio module still performs the full Opus TOC/framing check.
enum AudioMediaWire {
    static let headerBytes = AudioPacket.headerBytes
    static let maximumPacketBytes = 1_400
    static let magic: [UInt8] = [0x44, 0x46, 0x41, 0x31] // "DFA1"

    struct Inspection: Equatable {
        let sessionID: AudioSessionID
        let byteCount: Int
    }

    static func inspect(_ data: Data, maximum: Int) -> Inspection? {
        let limit = min(maximum, maximumPacketBytes)
        guard data.count >= headerBytes, data.count <= limit else { return nil }
        let start = data.startIndex
        guard data[start] == magic[0], data[start + 1] == magic[1],
              data[start + 2] == magic[2], data[start + 3] == magic[3] else { return nil }
        guard data[start + 4] == 1 else { return nil }
        guard let kind = AudioPacketKind(rawValue: data[start + 5]) else { return nil }
        guard data[start + 6] & ~UInt8(0x01) == 0 else { return nil }
        guard data[start + 7] == 0, data[start + 30] == 0, data[start + 31] == 0 else { return nil }
        let sessionRaw = read64(data, at: 8)
        guard sessionRaw != 0, let sessionID = try? AudioSessionID(rawValue: sessionRaw) else { return nil }
        guard read64(data, at: 20) <= AudioPacket.maximumTimestampSamples else { return nil }
        let declared = Int(read16(data, at: 28))
        let payloadBytes = data.count - headerBytes
        guard declared == payloadBytes else { return nil }
        guard kind == .opus ? payloadBytes > 0 : payloadBytes == 0 else { return nil }
        return Inspection(sessionID: sessionID, byteCount: data.count)
    }

    private static func read16(_ data: Data, at offset: Int) -> UInt16 {
        let start = data.startIndex + offset
        return UInt16(data[start]) | UInt16(data[start + 1]) << 8
    }

    private static func read64(_ data: Data, at offset: Int) -> UInt64 {
        let start = data.startIndex + offset
        var value: UInt64 = 0
        for index in (0 ..< 8).reversed() {
            value = value << 8 | UInt64(data[start + index])
        }
        return value
    }
}

/// TCP Audio is a byte stream, so every packet carries a 4-byte little-endian
/// length. Datagram transports carry the packet without this prefix. A
/// malformed length poisons only this audio channel; the mux stays usable.
public enum AudioStreamFramerError: String, Error, Equatable, Sendable {
    case invalidLength
    case bufferOverflow
    case poisoned
}

struct AudioStreamFramer {
    static let headerBytes = 4
    static let maximumBodyBytes = AudioMediaWire.maximumPacketBytes
    private static let maximumBufferedBytes = 64 * 1024

    private var buffer = Data()
    private var poisoned = false

    var bufferedBytes: Int { buffer.count }
    var isPoisoned: Bool { poisoned }

    mutating func reset() {
        buffer = Data()
        poisoned = false
    }

    /// Once a length is invalid the byte stream can no longer be resynchronised
    /// safely: consuming the remaining bytes as a new frame would reinterpret
    /// a truncated frame. Throw so the caller closes only the audio channel.
    mutating func append(_ bytes: Data) throws -> [Data] {
        guard !poisoned else { throw AudioStreamFramerError.poisoned }
        guard !bytes.isEmpty else { return [] }
        guard bytes.count <= Self.maximumBufferedBytes,
              buffer.count + bytes.count <= Self.maximumBufferedBytes else {
            poison()
            throw AudioStreamFramerError.bufferOverflow
        }
        buffer.append(bytes)
        var frames: [Data] = []
        while buffer.count >= Self.headerBytes {
            let length = Int(read32(buffer, at: 0))
            guard length > 0, length <= Self.maximumBodyBytes else {
                poison()
                throw AudioStreamFramerError.invalidLength
            }
            guard buffer.count >= Self.headerBytes + length else { break }
            let start = buffer.startIndex + Self.headerBytes
            frames.append(Data(buffer[start ..< (start + length)]))
            buffer.removeFirst(Self.headerBytes + length)
        }
        if buffer.count > Self.maximumBufferedBytes {
            poison()
            throw AudioStreamFramerError.bufferOverflow
        }
        return frames
    }

    private mutating func poison() {
        poisoned = true
        buffer = Data()
    }

    private func read32(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return UInt32(data[start]) | UInt32(data[start + 1]) << 8 |
            UInt32(data[start + 2]) << 16 | UInt32(data[start + 3]) << 24
    }
}
