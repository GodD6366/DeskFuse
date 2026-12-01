import Foundation

/// Which side of a file channel opened this main `.data` stream.
///
/// `send` means the opener is the file sender and will write Chunk records.
/// `receive` means the opener is the file receiver and will write Pull records.
/// Both roles use a bidirectional transport stream, so the peer can reply on
/// the same stream. Only the main connection initiator opens streams; this
/// keeps QUIC stream creation on the group that owns the client handle.
public enum MainDataStreamRole: UInt8, CaseIterable, Sendable {
    case send = 1
    case receive = 2
}

public enum MainDataStreamCloseReason: String, Sendable {
    case local
    case remote
    case reset
    case error
}

/// A bounded main `.data` stream. The header binds the stream to the current
/// authenticated main binding and to one transfer request; a stream cannot be
/// reused for another owner after it is closed.
public enum MainDataStreamEvent: Equatable, Sendable {
    case opened(id: UInt32, header: MainDataStreamHeader)
    case readable(id: UInt32)
    case closed(id: UInt32, reason: MainDataStreamCloseReason)

    public var streamID: UInt32 {
        switch self {
        case let .opened(id, _), let .readable(id), let .closed(id, _): return id
        }
    }
}

/// Fixed-size header carried in the OPEN record (TCP) or immediately after the
/// Data preface (QUIC). It is intentionally smaller than the 4 KiB TCP open
/// header limit and is validated against the current ControlSession binding.
public struct MainDataStreamHeader: Equatable, Sendable {
    public static let magic = Data("DF2DATA1".utf8)
    public static let encodedBytes = 102

    public let binding: ControlBinding
    public let transferID: UUID
    public let manifestHash: Data
    public let requestID: UUID
    public let fileIndex: UInt32
    public let role: MainDataStreamRole

    public init(binding: ControlBinding, transferID: UUID, manifestHash: Data,
                requestID: UUID, fileIndex: UInt32, role: MainDataStreamRole) {
        self.binding = binding
        self.transferID = transferID
        self.manifestHash = manifestHash
        self.requestID = requestID
        self.fileIndex = fileIndex
        self.role = role
    }

    public func encoded() throws -> Data {
        guard manifestHash.count == 32, binding.generation > 0, binding.generation < .max,
              fileIndex < TransferManifest.maximumEntries else {
            throw BulkProtocolError.bindingMismatch
        }
        var data = Self.magic
        data.append(1)
        data.append(role.rawValue)
        data.append(Self.bindingBytes(binding))
        data.append(Self.uuidBytes(transferID))
        data.append(manifestHash)
        data.append(Self.uuidBytes(requestID))
        data.append(fileIndex.littleEndianData)
        guard data.count == Self.encodedBytes else { throw BulkProtocolError.malformed }
        return data
    }

    public static func decode(_ input: Data) throws -> Self {
        let data = Data(input)
        guard data.count == encodedBytes, data.prefix(8) == magic, data[8] == 1,
              let role = MainDataStreamRole(rawValue: data[9]) else {
            throw BulkProtocolError.malformed
        }
        let binding = ControlBinding(sessionID: uuid(data, at: 10), generation: uint64(data, at: 26))
        guard binding.generation > 0, binding.generation < .max else { throw BulkProtocolError.bindingMismatch }
        let transferID = uuid(data, at: 34)
        let manifestHash = Data(data[50..<82])
        let requestID = uuid(data, at: 82)
        let fileIndex = uint32(data, at: 98)
        guard fileIndex < TransferManifest.maximumEntries else { throw BulkProtocolError.bindingMismatch }
        return Self(binding: binding, transferID: transferID, manifestHash: manifestHash,
                    requestID: requestID, fileIndex: fileIndex, role: role)
    }

    private static func uuidBytes(_ value: UUID) -> Data {
        var raw = value.uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }

    private static func bindingBytes(_ binding: ControlBinding) -> Data {
        uuidBytes(binding.sessionID) + Data((0..<8).map { UInt8(truncatingIfNeeded: binding.generation >> ($0 * 8)) })
    }

    private static func uuid(_ data: Data, at offset: Int) -> UUID {
        UUID(uuid: (data[offset], data[offset + 1], data[offset + 2], data[offset + 3],
                    data[offset + 4], data[offset + 5], data[offset + 6], data[offset + 7],
                    data[offset + 8], data[offset + 9], data[offset + 10], data[offset + 11],
                    data[offset + 12], data[offset + 13], data[offset + 14], data[offset + 15]))
    }

    private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }

    private static func uint64(_ data: Data, at offset: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(data[offset + $1]) << ($1 * 8) }
    }
}
