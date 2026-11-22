import Foundation

public enum WorkflowSyncError: String, Error, Sendable { case malformed, tooLarge, unexpectedPage, timeout, unavailable }

/// Definitions and tombstones only. Native shortcut IDs, local grants, drafts
/// and active runs never enter replication. This dialect is not yet frozen.
public enum WorkflowSyncMessage: Codable, Equatable, Sendable {
    public static let maximumBodyBytes = 1024 * 1024
    private static let magic = Data("DF2WFS01".utf8)
    case summary(digest: String)
    case request(round: UUID, after: String?)
    case page(round: UUID, after: String?, digest: String, records: [WorkflowRecord], more: Bool)
    case acknowledged(digest: String)
    case unavailable(round: UUID)

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = Self.magic + (try encoder.encode(self))
        guard data.count <= Self.maximumBodyBytes else { throw WorkflowSyncError.tooLarge }
        return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBodyBytes else { throw WorkflowSyncError.tooLarge }
        guard data.starts(with: magic) else { throw WorkflowSyncError.malformed }
        let value = try JSONDecoder().decode(Self.self, from: data.dropFirst(magic.count))
        try value.validate(); return value
    }
    private func validate() throws {
        switch self {
        case let .summary(digest), let .acknowledged(digest): try Self.digest(digest)
        case let .request(_, after): try Self.cursor(after)
        case let .page(_, after, digest, records, more):
            try Self.digest(digest); try Self.cursor(after)
            guard records.count <= 4, !more || !records.isEmpty else { throw WorkflowSyncError.malformed }
            var previous = after
            for record in records {
                try record.validate()
                if let previous, !WorkflowUTF8Order.less(previous, record.key) { throw WorkflowSyncError.malformed }
                previous = record.key
            }
        case .unavailable: break
        }
    }
    private static func digest(_ value: String) throws {
        guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw WorkflowSyncError.malformed }
    }
    private static func cursor(_ value: String?) throws {
        if let value { _ = try WorkflowRecord.workflowID(fromKey: value) }
    }
}

/// Frozen value snapshot for one pagination round. Concurrent local edits are
/// sent in the next round, without changing the content under an existing ID.
public struct WorkflowSyncSnapshot: Sendable {
    public let digest: String
    private let records: [WorkflowRecord]
    public init(catalog: WorkflowCatalog) {
        digest = catalog.digest()
        records = catalog.document.records.values.sorted { WorkflowUTF8Order.less($0.key, $1.key) }
    }
    public func page(round: UUID, after: String?) throws -> WorkflowSyncMessage {
        let remaining = records.drop { record in
            if let after { return !WorkflowUTF8Order.less(after, record.key) }
            return false
        }
        var result: [WorkflowRecord] = []
        for record in remaining.prefix(4) {
            let candidate = WorkflowSyncMessage.page(round: round, after: after, digest: digest, records: result + [record], more: remaining.count > result.count + 1)
            do { _ = try candidate.encoded(); result.append(record) }
            catch WorkflowSyncError.tooLarge {
                guard !result.isEmpty else { throw WorkflowSyncError.tooLarge }; break
            }
        }
        return .page(round: round, after: after, digest: digest, records: result, more: remaining.count > result.count)
    }
}
