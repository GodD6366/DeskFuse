import Foundation

/// Why a cross-screen file drag ended. Both directions use it: the source reports
/// `.cancelled`/`.timeout`; the target reports what became of the drop.
public enum FileDragEndReason: UInt8, Sendable, CaseIterable {
    /// Esc, pointer returned to the source, or the source gave up before any drop.
    case cancelled = 1
    /// Target app accepted the file promise and the files were written to the drop location.
    case dropped
    /// Pull or write failed; nothing (or only part) was delivered.
    case failed
    /// No progress for too long.
    case timeout
}

public struct FileDragItem: Equatable, Sendable {
    public let name: String
    public let byteCount: UInt64
    public let isDirectory: Bool
    public init(name: String, byteCount: UInt64, isDirectory: Bool) throws {
        try TransferPath.validate(name)
        guard name.utf8.count <= 255, !name.contains("/") else { throw TransferError.invalidPath }
        self.name = name; self.byteCount = byteCount; self.isDirectory = isDirectory
    }
}

/// What the target needs to start the drag before the (slower) snapshot is ready:
/// names for the drag image and the sizes for the progress. Never file authorization.
public struct FileDragSummary: Equatable, Sendable {
    public static let maximumItems = 16
    public let dragID: UUID
    public let items: [FileDragItem]
    public var totalBytes: UInt64 { items.reduce(0) { $0 &+ $1.byteCount } }
    public init(dragID: UUID = UUID(), items: [FileDragItem]) throws {
        guard (1...Self.maximumItems).contains(items.count) else { throw TransferError.tooLarge }
        guard Set(items.map(\.name)).count == items.count else { throw TransferError.invalidManifest }
        self.dragID = dragID; self.items = items
    }
    func encoded() throws -> Data {
        var data = Data()
        var id = dragID.uuid
        data.append(withUnsafeBytes(of: &id) { Data($0) })
        data.append(UInt8(items.count))
        for item in items {
            let name = Data(item.name.utf8)
            guard name.count <= 255 else { throw TransferError.invalidPath }
            data.append(item.isDirectory ? 1 : 0)
            data.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: item.byteCount >> ($0 * 8)) })
            data.append(UInt8(name.count)); data.append(name)
        }
        return data
    }
    static func decode(_ data: Data) throws -> Self {
        var cursor = data.startIndex
        func take(_ count: Int) throws -> Data {
            guard count >= 0, data.endIndex - cursor >= count else { throw TransferError.invalidManifest }
            defer { cursor += count }
            return data.subdata(in: cursor..<(cursor + count))
        }
        let id = try take(16)
        let dragID = UUID(uuid: (id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7], id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]))
        let count = Int(try take(1)[0])
        guard (1...maximumItems).contains(count) else { throw TransferError.invalidManifest }
        var items: [FileDragItem] = []
        for _ in 0..<count {
            let flag = try take(1)[0]
            guard flag <= 1 else { throw TransferError.invalidManifest }
            let size = try take(8).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (UInt64($1.offset) * 8) }
            let length = Int(try take(1)[0])
            guard length > 0, let name = String(data: try take(length), encoding: .utf8) else { throw TransferError.invalidManifest }
            items.append(try FileDragItem(name: name, byteCount: size, isDirectory: flag == 1))
        }
        guard cursor == data.endIndex else { throw TransferError.invalidManifest }
        return try Self(dragID: dragID, items: items)
    }
}
