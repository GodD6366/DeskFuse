import Foundation

/// One object at a time per request, over an already main-confirmed Bulk socket.
/// Metadata comes from the immutable, peer-authorized clipboard Offer. A chunk
/// receipt/pull is flow control; only committed acknowledges durable storage.
public enum ClipboardBulkMessage: Equatable, Sendable {
    public static let maximumChunkBytes = 16 * 1024
    public static let maximumBlobBytes: UInt64 = 1_073_741_824
    private static let magic = Data("DF2BLOB1".utf8)
    case pull(offerID: UUID, blobID: UUID, requestID: UUID, offset: UInt64)
    case chunk(requestID: UUID, offset: UInt64, bytes: Data, final: Bool)
    case committed(requestID: UUID)
    case cancel(requestID: UUID)
    case unavailable(requestID: UUID, status: ClipboardWireStatus)

    public func encoded() throws -> Data {
        var bytes = Self.magic
        switch self {
        case let .pull(offerID, blobID, requestID, offset):
            guard offset <= Self.maximumBlobBytes else { throw ClipboardWireError.tooLarge }
            bytes.append(1); bytes.append(offerID.blobBytes); bytes.append(blobID.blobBytes); bytes.append(requestID.blobBytes); bytes.append(offset.blobBytes)
        case let .chunk(requestID, offset, chunk, final):
            guard chunk.count <= Self.maximumChunkBytes, offset <= Self.maximumBlobBytes,
                  UInt64(chunk.count) <= Self.maximumBlobBytes - offset, final || !chunk.isEmpty else { throw ClipboardWireError.tooLarge }
            bytes.append(2); bytes.append(requestID.blobBytes); bytes.append(offset.blobBytes); bytes.append(final ? 1 : 0); bytes.append(chunk)
        case let .committed(requestID): bytes.append(3); bytes.append(requestID.blobBytes)
        case let .cancel(requestID): bytes.append(4); bytes.append(requestID.blobBytes)
        case let .unavailable(requestID, status):
            guard status != .accepted else { throw ClipboardWireError.malformed }
            bytes.append(5); bytes.append(requestID.blobBytes); bytes.append(status.rawValue)
        }
        guard bytes.count <= BulkMessage.maximumPayloadBytes else { throw ClipboardWireError.tooLarge }
        return bytes
    }
    public static func decode(_ input: Data) throws -> Self {
        let bytes = Data(input)
        guard (25...BulkMessage.maximumPayloadBytes).contains(bytes.count), Data(bytes.prefix(8)) == magic else { throw ClipboardWireError.malformed }
        let message: Self
        switch bytes[8] {
        case 1:
            guard bytes.count == 65 else { throw ClipboardWireError.malformed }
            message = .pull(offerID: bytes.blobUUID(9), blobID: bytes.blobUUID(25), requestID: bytes.blobUUID(41), offset: bytes.blobUInt64(57))
        case 2:
            guard (34...(34 + maximumChunkBytes)).contains(bytes.count), bytes[33] <= 1 else { throw ClipboardWireError.malformed }
            message = .chunk(requestID: bytes.blobUUID(9), offset: bytes.blobUInt64(25), bytes: Data(bytes.dropFirst(34)), final: bytes[33] == 1)
        case 3, 4:
            guard bytes.count == 25 else { throw ClipboardWireError.malformed }
            message = bytes[8] == 3 ? .committed(requestID: bytes.blobUUID(9)) : .cancel(requestID: bytes.blobUUID(9))
        case 5:
            guard bytes.count == 26, let status = ClipboardWireStatus(rawValue: bytes[25]), status != .accepted else { throw ClipboardWireError.malformed }
            message = .unavailable(requestID: bytes.blobUUID(9), status: status)
        default: throw ClipboardWireError.malformed
        }
        _ = try message.encoded() // Apply the same bounds to locally built and decoded values.
        return message
    }
}
private extension UUID { var blobBytes: Data { var raw = uuid; return withUnsafeBytes(of: &raw) { Data($0) } } }
private extension UInt64 { var blobBytes: Data { Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) }) } }
private extension Data {
    func blobUUID(_ i: Int) -> UUID { UUID(uuid: (self[i],self[i+1],self[i+2],self[i+3],self[i+4],self[i+5],self[i+6],self[i+7],self[i+8],self[i+9],self[i+10],self[i+11],self[i+12],self[i+13],self[i+14],self[i+15])) }
    func blobUInt64(_ i: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(self[i + $1]) << ($1 * 8) } }
}
