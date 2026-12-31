import Foundation

public struct ShelfAnchor: Equatable, Sendable {
    /// Normalized horizontal ratio in visual screen coordinates (0 = left, 1 = right).
    public let x: Double
    /// Normalized vertical ratio in visual screen coordinates (0 = top, 1 = bottom).
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = min(1, max(0, x.isFinite ? x : 0.5))
        self.y = min(1, max(0, y.isFinite ? y : 0.5))
    }

    public static let center = Self(x: 0.5, y: 0.5)
}

public enum TransferWireStatus: UInt8, Sendable { case accepted = 1, denied, unavailable, complete, cancelled, failed }
public enum TransferControlMessage: Equatable, Sendable {
    public static let maximumBodyBytes = TransferManifest.maximumEncodedBytes + 64
    case offer(TransferManifest)
    /// A one-shot request on a new, single-file transfer. Never inferred from a filename.
    case openOffer(TransferManifest)
    case clipboardOffer(TransferManifest)
    case clipboardAvailability(Bool)
    case receipt(transferID: UUID, manifestHash: Data, status: TransferWireStatus)
    case withdraw(transferID: UUID, manifestHash: Data)
    case dragBegin(FileDragSummary)
    case dragOffer(dragID: UUID, manifest: TransferManifest)
    case dragEnd(dragID: UUID, reason: FileDragEndReason)
    var requiresFileDrag: Bool {
        switch self {
        case .dragBegin, .dragOffer, .dragEnd: true
        default: false
        }
    }
    case shelfParticipation(Bool)
    case shelfShow(ShelfAnchor?)
    case shelfHide
    case shelfOffer(UUID, TransferManifest)
    case shelfConsumed(UUID)
    case shelfWithdraw(UUID)
    var requiresSharedShelf: Bool {
        switch self {
        case .shelfParticipation, .shelfShow, .shelfHide, .shelfOffer, .shelfConsumed, .shelfWithdraw: true
        default: false
        }
    }
    var requiresSharedShelfSync: Bool {
        switch self {
        case .shelfHide: true
        case let .shelfShow(anchor): anchor != nil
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
        case let .shelfParticipation(enabled): data.append(10); data.append(enabled ? 1 : 0)
        case let .shelfShow(anchor):
            data.append(6)
            if let anchor {
                guard anchor.x.isFinite, anchor.y.isFinite,
                      (0.0...1.0).contains(anchor.x), (0.0...1.0).contains(anchor.y) else {
                    throw TransferError.invalidManifest
                }
                data.append(anchor.x.bitPattern.transferBytes)
                data.append(anchor.y.bitPattern.transferBytes)
            }
        case .shelfHide: data.append(11)
        case let .shelfOffer(item, manifest):
            guard manifest.entries.lazy.filter({ !$0.path.contains("/") }).count == 1 else { throw TransferError.invalidManifest }
            data.append(7); data.append(item.transferBytes); data.append(try manifest.encoded())
        case let .shelfConsumed(item): data.append(8); data.append(item.transferBytes)
        case let .shelfWithdraw(item): data.append(9); data.append(item.transferBytes)
        case let .offer(manifest): data.append(1); data.append(try manifest.encoded())
        case let .openOffer(manifest):
            guard manifest.entries.count == 1, manifest.entries[0].kind == .file else { throw TransferError.invalidManifest }
            data.append(15); data.append(try manifest.encoded())
        case let .clipboardOffer(manifest): data.append(4); data.append(try manifest.encoded())
        case let .clipboardAvailability(enabled): data.append(5); data.append(enabled ? 1 : 0)
        case let .receipt(id, hash, status):
            guard hash.count == 32 else { throw TransferError.bindingMismatch }
            data.append(2); data.append(id.transferBytes); data.append(hash); data.append(status.rawValue)
        case let .withdraw(id, hash):
            guard hash.count == 32 else { throw TransferError.bindingMismatch }
            data.append(3); data.append(id.transferBytes); data.append(hash)
        case let .dragBegin(summary): data.append(12); data.append(try summary.encoded())
        case let .dragOffer(dragID, manifest): data.append(13); data.append(dragID.transferBytes); data.append(try manifest.encoded())
        case let .dragEnd(dragID, reason): data.append(14); data.append(dragID.transferBytes); data.append(reason.rawValue)
        }
        guard data.count <= Self.maximumBodyBytes else { throw TransferError.tooLarge }; return data
    }
    public static func decode(_ input: Data) throws -> Self {
        let data = Data(input)
        guard (9...maximumBodyBytes).contains(data.count), data.prefix(8) == Data("DF2XFER1".utf8) else { throw TransferError.invalidManifest }
        switch data[8] {
        case 10 where data.count == 10 && data[9] <= 1: return .shelfParticipation(data[9] == 1)
        case 6 where data.count == 9: return .shelfShow(nil)
        case 6 where data.count == 25:
            let x = Double(bitPattern: data.transferUInt64(9))
            let y = Double(bitPattern: data.transferUInt64(17))
            guard x.isFinite, y.isFinite, (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
                throw TransferError.invalidManifest
            }
            return .shelfShow(ShelfAnchor(x: x, y: y))
        case 11 where data.count == 9: return .shelfHide
        case 7 where data.count > 25:
            let manifest = try TransferManifest.decode(Data(data.dropFirst(25)))
            guard manifest.entries.lazy.filter({ !$0.path.contains("/") }).count == 1 else { throw TransferError.invalidManifest }
            return .shelfOffer(data.transferUUID(9), manifest)
        case 8 where data.count == 25: return .shelfConsumed(data.transferUUID(9))
        case 9 where data.count == 25: return .shelfWithdraw(data.transferUUID(9))
        case 1: return .offer(try TransferManifest.decode(Data(data.dropFirst(9))))
        case 15:
            let manifest = try TransferManifest.decode(Data(data.dropFirst(9)))
            guard manifest.entries.count == 1, manifest.entries[0].kind == .file else { throw TransferError.invalidManifest }
            return .openOffer(manifest)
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
        case 12: return .dragBegin(try FileDragSummary.decode(Data(data.dropFirst(9))))
        case 13:
            guard data.count > 25 else { throw TransferError.invalidManifest }
            return .dragOffer(dragID: data.transferUUID(9), manifest: try TransferManifest.decode(Data(data.dropFirst(25))))
        case 14:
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
