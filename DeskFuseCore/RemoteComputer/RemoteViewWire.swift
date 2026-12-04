import Foundation

public enum RemoteViewKind: String, Codable, Sendable { case desktop, application }

public struct RemoteViewTarget: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public init(id: UUID, title: String) { self.id = id; self.title = title }
}

public enum RemoteViewPacket: Codable, Sendable {
    case list(UUID, RemoteViewKind), targets(UUID, [RemoteViewTarget]), frame(UUID, UUID), image(UUID, UUID, Data), failure(UUID, String), end(UUID)

    public static let limit = 1024 * 1024
    static let magic = Data("DF2VIEW1".utf8)

    static func header(_ binding: ControlBinding) -> Data {
        var uuid = binding.sessionID.uuid
        var generation = binding.generation.littleEndian
        let prefix = magic + withUnsafeBytes(of: &uuid) { Data($0) } + withUnsafeBytes(of: &generation) { Data($0) }
        return prefix + Data(repeating: 0, count: MainDataStreamHeader.encodedBytes - prefix.count)
    }

    public func framed() throws -> Data {
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= Self.limit else { throw ControlProtocolError.tooLarge }
        return UInt32(bytes.count).littleEndianData + bytes
    }
}

public struct RemoteViewDecoder: Sendable {
    private var buffer = Data()
    public init() {}
    public mutating func append(_ bytes: Data) throws -> [RemoteViewPacket] {
        guard bytes.count <= TCPFrame.maximumPayload else { throw ControlProtocolError.tooLarge }
        buffer.append(bytes)
        var packets: [RemoteViewPacket] = []
        while buffer.count >= 4 {
            let size = Int(buffer.littleEndianUInt32(at: 0))
            guard size > 0, size <= RemoteViewPacket.limit else { throw ControlProtocolError.tooLarge }
            guard buffer.count >= 4 + size else { break }
            guard packets.count < 64 else { throw ControlProtocolError.messageFlood }
            packets.append(try JSONDecoder().decode(RemoteViewPacket.self, from: buffer.subdata(in: 4..<4 + size)))
            buffer = Data(buffer.dropFirst(4 + size))
        }
        return packets
    }
}
