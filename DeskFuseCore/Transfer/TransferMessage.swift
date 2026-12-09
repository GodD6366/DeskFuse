import Foundation

public enum TransferWireStatus: UInt8, Sendable { case accepted = 1, denied, unavailable, complete, cancelled, failed }
public enum TransferControlMessage: Equatable, Sendable {
    public static let maximumBodyBytes = TransferManifest.maximumEncodedBytes + 64
    case offer(TransferManifest)
    case clipboardOffer(TransferManifest)
    case clipboardAvailability(Bool)
    case receipt(transferID: UUID, manifestHash: Data, status: TransferWireStatus)
    case withdraw(transferID: UUID, manifestHash: Data)
    /// Source→target, right after the pointer crossed carrying a Finder drag: start the drag from names/sizes only.
    case dragBegin(FileDragSummary)
    /// Source→target once the snapshot for the drag is ready. Never auto-downloaded; the drop decides.
    case dragOffer(dragID: UUID, manifest: TransferManifest)
    /// Either direction; the first one received ends the drag session on both sides.
    case dragEnd(dragID: UUID, reason: FileDragEndReason)
    var requiresFileDrag: Bool {
        switch self {
        case .dragBegin, .dragOffer, .dragEnd: true
        default: false
        }
    }
    var requiresClipboardFiles: Bool {
        switch self {
        case .clipboardOffer, .clipboardAvailability: true
        default: false
        }
    }
    public func encoded() throws -> Data {
        var data = Data("DF2XFER1".utf8)
        switch self {
        case let .offer(manifest): data.append(1); data.append(try manifest.encoded())
        case let .clipboardOffer(manifest): data.append(4); data.append(try manifest.encoded())
        case let .clipboardAvailability(enabled): data.append(5); data.append(enabled ? 1 : 0)
        case let .receipt(id, hash, status):
            guard hash.count == 32 else { throw TransferError.bindingMismatch }
            data.append(2); data.append(id.transferBytes); data.append(hash); data.append(status.rawValue)
        case let .withdraw(id, hash):
            guard hash.count == 32 else { throw TransferError.bindingMismatch }
            data.append(3); data.append(id.transferBytes); data.append(hash)
        case let .dragBegin(summary): data.append(6); data.append(try summary.encoded())
        case let .dragOffer(dragID, manifest): data.append(7); data.append(dragID.transferBytes); data.append(try manifest.encoded())
        case let .dragEnd(dragID, reason): data.append(8); data.append(dragID.transferBytes); data.append(reason.rawValue)
        }
        guard data.count <= Self.maximumBodyBytes else { throw TransferError.tooLarge }; return data
    }
    public static func decode(_ input: Data) throws -> Self {
        let data = Data(input)
        guard (9...maximumBodyBytes).contains(data.count), data.prefix(8) == Data("DF2XFER1".utf8) else { throw TransferError.invalidManifest }
        switch data[8] {
        case 1: return .offer(try TransferManifest.decode(Data(data.dropFirst(9))))
        case 4: return .clipboardOffer(try TransferManifest.decode(Data(data.dropFirst(9))))
        case 5:
            guard data.count == 10, data[9] <= 1 else { throw TransferError.invalidManifest }
            return .clipboardAvailability(data[9] == 1)
        case 2:
            guard data.count == 58, let status = TransferWireStatus(rawValue: data[57]) else { throw TransferError.invalidManifest }
            return .receipt(transferID: data.transferUUID(9), manifestHash: Data(data[25..<57]), status: status)
        case 3:
            guard data.count == 57 else { throw TransferError.invalidManifest }
            return .withdraw(transferID: data.transferUUID(9), manifestHash: Data(data[25..<57]))
        case 6: return .dragBegin(try FileDragSummary.decode(Data(data.dropFirst(9))))
        case 7:
            guard data.count > 25 else { throw TransferError.invalidManifest }
            return .dragOffer(dragID: data.transferUUID(9), manifest: try TransferManifest.decode(Data(data.dropFirst(25))))
        case 8:
            guard data.count == 26, let reason = FileDragEndReason(rawValue: data[25]) else { throw TransferError.invalidManifest }
            return .dragEnd(dragID: data.transferUUID(9), reason: reason)
        default: throw TransferError.invalidManifest
        }
    }
}
/// Each request serves exactly one immutable file. Subsequent Pulls follow
/// durable receiver writes, providing stop-and-wait backpressure. Done releases
/// the final source handle only after the last block is persisted and verified.
public enum TransferBulkMessage: Equatable, Sendable {
    case pull(transferID: UUID, manifestHash: Data, requestID: UUID, fileIndex: UInt32, chunkIndex: UInt64)
    case chunk(requestID: UUID, chunkIndex: UInt64, bytes: Data)
    case done(requestID: UUID)
    case cancel(requestID: UUID)
    case unavailable(requestID: UUID)
    public static func matches(_ data: Data) -> Bool { data.prefix(8) == Data("DF2FILE1".utf8) }
    /// 一条 chunk 消息的上限（33 字节头 + 最大分块）；真实长度再由清单的 chunkLength 精确校验。
    public static let maximumEncodedBytes = 33 + TransferManifest.maximumChunkBytes
    public func encoded() throws -> Data {
        var data = Data("DF2FILE1".utf8)
        switch self {
        case let .pull(id, hash, request, file, chunk):
            guard hash.count == 32, file < TransferManifest.maximumEntries,
                  chunk <= TransferManifest.maximumTotalBytes / UInt64(TransferManifest.chunkBytes) else { throw TransferError.invalidChunk }
            data.append(1); data.append(id.transferBytes); data.append(hash); data.append(request.transferBytes)
            data.append(file.littleEndianData); data.append(chunk.transferBytes)
        case let .chunk(request, chunk, bytes):
            guard bytes.count <= TransferManifest.maximumChunkBytes, chunk <= TransferManifest.maximumTotalBytes / UInt64(TransferManifest.chunkBytes) else { throw TransferError.invalidChunk }
            data.append(2); data.append(request.transferBytes); data.append(chunk.transferBytes); data.append(bytes)
        case let .done(request): data.append(3); data.append(request.transferBytes)
        case let .cancel(request): data.append(4); data.append(request.transferBytes)
        case let .unavailable(request): data.append(5); data.append(request.transferBytes)
        }
        return data
    }
    public static func decode(_ input: Data) throws -> Self {
        let data = Data(input)
        guard matches(data), (25...maximumEncodedBytes).contains(data.count) else { throw TransferError.invalidChunk }
        let message: Self
        switch data[8] {
        case 1:
            guard data.count == 85 else { throw TransferError.invalidChunk }
            let file = (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[73 + $1]) << ($1 * 8) }
            message = .pull(transferID: data.transferUUID(9), manifestHash: Data(data[25..<57]), requestID: data.transferUUID(57), fileIndex: file, chunkIndex: data.transferUInt64(77))
        case 2:
            guard (33...maximumEncodedBytes).contains(data.count) else { throw TransferError.invalidChunk }
            message = .chunk(requestID: data.transferUUID(9), chunkIndex: data.transferUInt64(25), bytes: Data(data.dropFirst(33)))
        case 3, 4, 5:
            guard data.count == 25 else { throw TransferError.invalidChunk }
            message = data[8] == 3 ? .done(requestID: data.transferUUID(9)) : data[8] == 4 ? .cancel(requestID: data.transferUUID(9)) : .unavailable(requestID: data.transferUUID(9))
        default: throw TransferError.invalidChunk
        }
        return message
    }
}
private extension UUID { var transferBytes: Data { var raw = uuid; return withUnsafeBytes(of: &raw) { Data($0) } } }
private extension UInt64 { var transferBytes: Data { Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) }) } }
private extension Data {
    func transferUUID(_ i: Int) -> UUID { UUID(uuid: (self[i],self[i+1],self[i+2],self[i+3],self[i+4],self[i+5],self[i+6],self[i+7],self[i+8],self[i+9],self[i+10],self[i+11],self[i+12],self[i+13],self[i+14],self[i+15])) }
    func transferUInt64(_ i: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(self[i + $1]) << ($1 * 8) } }
}
