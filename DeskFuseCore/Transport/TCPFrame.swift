import Foundation

public enum TCPChannel: UInt8, CaseIterable, Sendable {
    case control = 1, inputControl, motion, audio, data
}

public enum TCPOperation: UInt8, Sendable {
    case open = 1, data, fin, reset, windowUpdate
}

public enum TCPMuxError: String, Error, Sendable {
    case malformedFrame, frameTooLarge, truncatedFrame, closed, invalidStream, invalidState
    case invalidCredit, resourceLimit, backpressure, controlFlood, resetTimeout, clockRegression
    case criticalStreamClosed, identifierExhausted
    case streamOpenTimeout
}

/// Phase 0A candidate frame. This is deliberately not a frozen cross-stack schema.
public struct TCPFrame: Equatable, Sendable {
    public static let headerBytes = 12
    public static let maximumPayload = 32 * 1024
    public let channel: TCPChannel
    public let operation: TCPOperation
    public let streamID: UInt32
    public let payload: Data

    public init(channel: TCPChannel, operation: TCPOperation, streamID: UInt32, payload: Data = Data()) throws {
        guard streamID != 0 else { throw TCPMuxError.invalidStream }
        guard payload.count <= Self.maximumPayload else { throw TCPMuxError.frameTooLarge }
        self.channel = channel
        self.operation = operation
        self.streamID = streamID
        self.payload = payload
    }

    public var encoded: Data {
        var data = Data(capacity: Self.headerBytes + payload.count)
        data.append(channel.rawValue)
        data.append(operation.rawValue)
        data.append(0)
        data.append(0)
        var sid = streamID.littleEndian
        withUnsafeBytes(of: &sid) { data.append(contentsOf: $0) }
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

extension UInt32 {
    var littleEndianData: Data {
        Data([UInt8(self & 255), UInt8((self >> 8) & 255), UInt8((self >> 16) & 255), UInt8(self >> 24)])
    }
}

extension Data {
    func littleEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return UInt32(self[start]) | UInt32(self[start + 1]) << 8 |
            UInt32(self[start + 2]) << 16 | UInt32(self[start + 3]) << 24
    }
}

/// Buffers at most one partial frame. Feed bounded socket reads and process each
/// returned frame before accepting another read. Any parse failure poisons decoder.
public struct TCPFrameDecoder: Sendable {
    private var buffer = Data()
    public private(set) var isClosed = false
    public var bufferedBytes: Int { buffer.count }

    public init() {}

    public mutating func append(_ bytes: Data) throws -> [TCPFrame] {
        guard !isClosed else { throw TCPMuxError.closed }
        do {
            guard bytes.count <= 64 * 1024 else { throw TCPMuxError.resourceLimit }
            var cursor = 0
            var frames: [TCPFrame] = []
            while cursor < bytes.count {
                if buffer.count < TCPFrame.headerBytes {
                    let count = min(TCPFrame.headerBytes - buffer.count, bytes.count - cursor)
                    buffer.append(bytes[(bytes.startIndex + cursor)..<(bytes.startIndex + cursor + count)])
                    cursor += count
                    if buffer.count < TCPFrame.headerBytes { break }
                }
                guard let channel = TCPChannel(rawValue: buffer[0]), let operation = TCPOperation(rawValue: buffer[1]),
                      buffer[2] == 0, buffer[3] == 0, buffer.littleEndianUInt32(at: 4) != 0 else { throw TCPMuxError.malformedFrame }
                let length = Int(buffer.littleEndianUInt32(at: 8))
                guard length <= TCPFrame.maximumPayload else { throw TCPMuxError.frameTooLarge }
                let needed = TCPFrame.headerBytes + length - buffer.count
                let count = min(needed, bytes.count - cursor)
                if count > 0 {
                    buffer.append(bytes[(bytes.startIndex + cursor)..<(bytes.startIndex + cursor + count)])
                    cursor += count
                }
                if buffer.count < TCPFrame.headerBytes + length { break }
                frames.append(try TCPFrame(channel: channel, operation: operation, streamID: buffer.littleEndianUInt32(at: 4),
                                           payload: Data(buffer.dropFirst(TCPFrame.headerBytes))))
                buffer.removeAll(keepingCapacity: true)
            }
            return frames
        } catch { close(); throw error }
    }

    public mutating func endOfStream() throws {
        guard !isClosed else { throw TCPMuxError.closed }
        let truncated = !buffer.isEmpty
        close()
        if truncated { throw TCPMuxError.truncatedFrame }
    }

    public mutating func close() { isClosed = true; buffer = Data() }
}
