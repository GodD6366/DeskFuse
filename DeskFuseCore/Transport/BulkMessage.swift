import Foundation

public enum BulkProtocolError: String, Error, Sendable { case malformed, bindingMismatch, notReady, unexpected, tooLarge, timeout, backpressure, closed }
public enum BulkControlMessage: Equatable, Sendable {
    case offer(ticket: UUID, port: UInt16)
    case confirmed(ticket: UUID)
    public func encoded() throws -> Data {
        switch self {
        case let .offer(ticket, port):
            guard port > 0 else { throw BulkProtocolError.malformed }
            return Data([1]) + ticket.bulkBytes + Data([UInt8(truncatingIfNeeded: port), UInt8(truncatingIfNeeded: port >> 8)])
        case let .confirmed(ticket): return Data([2]) + ticket.bulkBytes
        }
    }
    public static func decode(_ bytes: Data) throws -> Self {
        let bytes = Data(bytes)
        guard let tag = bytes.first, tag == 1 ? bytes.count == 19 : tag == 2 && bytes.count == 17 else { throw BulkProtocolError.malformed }
        let ticket = bytes.bulkUUID(at: 1)
        if tag == 2 { return .confirmed(ticket: ticket) }
        let port = UInt16(bytes[17]) | UInt16(bytes[18]) << 8
        guard port > 0 else { throw BulkProtocolError.malformed }
        return .offer(ticket: ticket, port: port)
    }
}
public enum BulkMessage: Equatable, Sendable {
    /// 剪贴板 Blob 与旧版文件回退的单条上限。
    public static let maximumPayloadBytes = 32 * 1024
    /// 协商 `.transferLink` 后文件分块整条走 Bulk（最大一个 256 KiB 分块消息）；只放宽接收上限，发送端按清单分块决定。
    public static let maximumLinkPayloadBytes = TransferBulkMessage.maximumEncodedBytes
    public static let maximumBodyBytes = maximumLinkPayloadBytes + 49
    private static let magic = Data("DF2BULK1".utf8)
    case hello(ControlBinding, ticket: UUID)
    case ready(ControlBinding, ticket: UUID)
    case payload(Data)
    public func framed() throws -> Data {
        var body: Data
        switch self {
        case let .hello(binding, ticket): body = Data([1]) + Self.magic + binding.sessionID.bulkBytes + binding.generation.bulkBytes + ticket.bulkBytes
        case let .ready(binding, ticket): body = Data([2]) + Self.magic + binding.sessionID.bulkBytes + binding.generation.bulkBytes + ticket.bulkBytes
        case let .payload(bytes):
            guard !bytes.isEmpty, bytes.count <= Self.maximumLinkPayloadBytes else { throw BulkProtocolError.tooLarge }
            body = Data([3]) + bytes
        }
        return UInt32(body.count).littleEndianData + body
    }
    public static func decode(_ bytes: Data) throws -> Self {
        let bytes = Data(bytes)
        guard let tag = bytes.first else { throw BulkProtocolError.malformed }
        if tag == 3 {
            guard (2...(1 + maximumLinkPayloadBytes)).contains(bytes.count) else { throw BulkProtocolError.tooLarge }
            return .payload(Data(bytes.dropFirst()))
        }
        guard (tag == 1 || tag == 2), bytes.count == 49, Data(bytes[1..<9]) == magic else { throw BulkProtocolError.malformed }
        let generation = bytes.bulkUInt64(at: 25)
        guard generation > 0, generation < .max else { throw BulkProtocolError.bindingMismatch }
        let binding = ControlBinding(sessionID: bytes.bulkUUID(at: 9), generation: generation), ticket = bytes.bulkUUID(at: 33)
        return tag == 1 ? .hello(binding, ticket: ticket) : .ready(binding, ticket: ticket)
    }
}
private extension UUID { var bulkBytes: Data { var raw = uuid; return withUnsafeBytes(of: &raw) { Data($0) } } }
private extension UInt64 { var bulkBytes: Data { Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) }) } }
private extension Data {
    func bulkUUID(at i: Int) -> UUID { UUID(uuid: (self[i],self[i+1],self[i+2],self[i+3],self[i+4],self[i+5],self[i+6],self[i+7],self[i+8],self[i+9],self[i+10],self[i+11],self[i+12],self[i+13],self[i+14],self[i+15])) }
    func bulkUInt64(at i: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(self[i + $1]) << ($1 * 8) } }
}
