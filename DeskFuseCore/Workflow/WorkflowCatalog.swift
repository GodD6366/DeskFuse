import Foundation

/// Lamport-style logical revision. The author is a stable device identifier, so
/// two devices that produce the same counter still converge deterministically.
public struct WorkflowRevision: Codable, Equatable, Sendable, Comparable {
    public let counter: UInt64
    public let author: String

    public init(counter: UInt64, author: String) throws {
        guard counter > 0,
              counter <= UInt64.max - 1024,
              WorkflowIdentifierRules.isValid(author) else {
            throw WorkflowError.invalidRevision
        }
        self.counter = counter
        self.author = author
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            counter: container.decode(UInt64.self, forKey: .counter),
            author: container.decode(String.self, forKey: .author)
        )
    }

    public static func < (lhs: WorkflowRevision, rhs: WorkflowRevision) -> Bool {
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return WorkflowUTF8Order.less(lhs.author, rhs.author)
    }
}

/// A bounded vector clock over stable device identifiers. Missing entries mean
/// zero. Only the revision author's entry is required to equal the revision
/// counter; other entries record observed causal history.
public struct WorkflowVectorClock: Codable, Equatable, Sendable {
    public internal(set) var counters: [String: UInt64]

    public init() {
        counters = [:]
    }

    public init(_ counters: [String: UInt64]) throws {
        guard counters.count <= WorkflowLimits.maximumClockEntries else {
            throw WorkflowError.invalidVectorClock
        }
        for (author, counter) in counters {
            guard WorkflowIdentifierRules.isValid(author), counter > 0 else {
                throw WorkflowError.invalidVectorClock
            }
        }
        self.counters = counters
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode([String: UInt64].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(counters)
    }

    public subscript(author: String) -> UInt64 {
        counters[author] ?? 0
    }

    public var isEmpty: Bool {
        counters.isEmpty
    }

    public func dominates(_ other: WorkflowVectorClock) -> Bool {
        other.counters.allSatisfy { author, counter in
            (counters[author] ?? 0) >= counter
        }
    }

    public func merging(_ other: WorkflowVectorClock) -> WorkflowVectorClock {
        var merged = counters
        for (author, counter) in other.counters {
            merged[author] = max(merged[author] ?? 0, counter)
        }
        return WorkflowVectorClock(unchecked: merged)
    }

    private init(unchecked counters: [String: UInt64]) {
        self.counters = counters
    }
}

/// A versioned definition or a tombstone. Deletion is never represented by
/// absence: the record keeps its key, revision and clock so an offline device
/// cannot resurrect an older definition.
public struct WorkflowRecord: Codable, Equatable, Sendable {
    public let key: String
    public let revision: WorkflowRevision
    public let clock: WorkflowVectorClock
    public let definition: WorkflowDefinition?

    public var isTombstone: Bool {
        definition == nil
    }

    public init(
        key: String,
        revision: WorkflowRevision,
        clock: WorkflowVectorClock,
        definition: WorkflowDefinition?
    ) throws {
        self.key = key
        self.revision = revision
        self.clock = clock
        self.definition = definition
        try validate()
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            key: container.decode(String.self, forKey: .key),
            revision: container.decode(WorkflowRevision.self, forKey: .revision),
            clock: container.decode(WorkflowVectorClock.self, forKey: .clock),
            definition: container.decodeIfPresent(WorkflowDefinition.self, forKey: .definition)
        )
    }

    public static func key(for workflowID: String) throws -> String {
        guard WorkflowIdentifierRules.isValid(workflowID) else {
            throw WorkflowError.invalidIdentifier
        }
        return "workflow:\(workflowID)"
    }

    public static func workflowID(fromKey key: String) throws -> String {
        let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "workflow" else {
            throw WorkflowError.invalidRecord
        }
        let workflowID = String(parts[1])
        guard WorkflowIdentifierRules.isValid(workflowID) else {
            throw WorkflowError.invalidRecord
        }
        return workflowID
    }

    func validate() throws {
        let workflowID = try Self.workflowID(fromKey: key)
        guard !clock.isEmpty,
              clock.counters.count <= WorkflowLimits.maximumClockEntries,
              clock[revision.author] == revision.counter else {
            throw WorkflowError.invalidVectorClock
        }
        guard clock.counters.values.allSatisfy({ $0 > 0 && $0 <= revision.counter }) else {
            throw WorkflowError.invalidVectorClock
        }
        if let definition {
            try definition.validate()
            guard definition.id == workflowID, definition.version == WorkflowDefinition.currentVersion else {
                throw WorkflowError.invalidRecord
            }
        }
        guard WorkflowCanonical.recordBytes(self).count <= WorkflowLimits.maximumRecordBytes else {
            throw WorkflowError.recordTooLarge
        }
    }
}

/// A losing concurrent branch retained for explicit recovery. The identifier is
/// the canonical record digest, so every peer backs up the same branch under the
/// same key without relying on arrival order.
public struct WorkflowConflict: Codable, Equatable, Sendable {
    public let id: String
    public let record: WorkflowRecord

    public init(id: String, record: WorkflowRecord) throws {
        guard id == WorkflowCanonical.recordDigest(record) else {
            throw WorkflowError.invalidRecord
        }
        self.id = id
        self.record = record
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(String.self, forKey: .id),
            record: container.decode(WorkflowRecord.self, forKey: .record)
        )
    }
}

public struct WorkflowCatalogDocument: Codable, Equatable, Sendable {
    public static let currentSchema: UInt32 = 1

    public var schema: UInt32
    public var localDeviceID: String
    public var counter: UInt64
    public var records: [String: WorkflowRecord]
    public var conflicts: [String: WorkflowConflict]

    public init(localDeviceID: String) {
        schema = Self.currentSchema
        self.localDeviceID = localDeviceID
        counter = 0
        records = [:]
        conflicts = [:]
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decodeIfPresent(UInt32.self, forKey: .schema) ?? Self.currentSchema
        localDeviceID = try container.decodeIfPresent(String.self, forKey: .localDeviceID) ?? ""
        counter = try container.decodeIfPresent(UInt64.self, forKey: .counter) ?? 0
        records = try container.decodeIfPresent([String: WorkflowRecord].self, forKey: .records) ?? [:]
        conflicts = try container.decodeIfPresent([String: WorkflowConflict].self, forKey: .conflicts) ?? [:]
    }

    func validate() throws {
        guard schema == Self.currentSchema,
              WorkflowIdentifierRules.isValid(localDeviceID),
              counter <= UInt64.max - 1024 else {
            throw WorkflowError.invalidDocument
        }
        guard records.count <= WorkflowLimits.maximumRecords,
              conflicts.count <= WorkflowLimits.maximumConflicts else {
            throw WorkflowError.capacityExceeded
        }
        var highestRevision: UInt64 = 0
        for (key, record) in records {
            guard key == record.key else { throw WorkflowError.invalidDocument }
            try record.validate()
            highestRevision = max(highestRevision, record.revision.counter)
        }
        for (id, conflict) in conflicts {
            guard id == conflict.id,
                  id == WorkflowCanonical.recordDigest(conflict.record) else {
                throw WorkflowError.invalidDocument
            }
            try conflict.record.validate()
            highestRevision = max(highestRevision, conflict.record.revision.counter)
        }
        guard counter >= highestRevision else { throw WorkflowError.invalidDocument }
    }
}

/// Value-semantic workflow catalog. Mutations are transactional from the
/// caller's perspective: a validation or capacity failure leaves the catalog
/// unchanged, so a host can persist only accepted state.
public struct WorkflowCatalog: Sendable {
    public private(set) var document: WorkflowCatalogDocument

    public init(localDeviceID: String) throws {
        guard WorkflowIdentifierRules.isValid(localDeviceID) else {
            throw WorkflowError.invalidIdentifier
        }
        document = WorkflowCatalogDocument(localDeviceID: localDeviceID)
        try document.validate()
    }

    public init(document: WorkflowCatalogDocument, localDeviceID: String) throws {
        guard WorkflowIdentifierRules.isValid(localDeviceID) else {
            throw WorkflowError.invalidIdentifier
        }
        var normalized = document
        normalized.localDeviceID = localDeviceID
        try normalized.validate()
        self.document = normalized
    }

    public var localDeviceID: String {
        document.localDeviceID
    }

    public var workflows: [WorkflowDefinition] {
        document.records.values
            .compactMap(\.definition)
            .sorted { WorkflowUTF8Order.less($0.id, $1.id) }
    }

    public var recordCount: Int {
        document.records.count
    }

    public var conflictCount: Int {
        document.conflicts.count
    }

    public func record(forWorkflowID workflowID: String) -> WorkflowRecord? {
        guard let key = try? WorkflowRecord.key(for: workflowID) else { return nil }
        return document.records[key]
    }

    public func conflicts(forWorkflowID workflowID: String) -> [WorkflowConflict] {
        guard let key = try? WorkflowRecord.key(for: workflowID) else { return [] }
        return document.conflicts.values
            .filter { $0.record.key == key }
            .sorted { WorkflowUTF8Order.less($0.id, $1.id) }
    }

    /// Digest covers sorted records only. Conflict backups are local recovery
    /// state and cannot make two peers report different synchronized content.
    public func digest() -> String {
        WorkflowCanonical.recordsDigest(document.records)
    }

    public func canonicalRecords() -> Data {
        WorkflowCanonical.recordsBytes(document.records)
    }

    public mutating func save(_ definition: WorkflowDefinition) throws {
        try definition.validate()
        let key = try WorkflowRecord.key(for: definition.id)
        var next = document
        try Self.putLocal(&next, key: key, definition: definition)
        try next.validate()
        document = next
    }

    public mutating func delete(workflowID: String) throws {
        guard WorkflowIdentifierRules.isValid(workflowID) else {
            throw WorkflowError.invalidIdentifier
        }
        let key = try WorkflowRecord.key(for: workflowID)
        var next = document
        try Self.putLocal(&next, key: key, definition: nil)
        try next.validate()
        document = next
    }

    /// Merges one inbound record. Repeated delivery is idempotent, causal
    /// successors win, and concurrent branches resolve by revision then author.
    @discardableResult
    public mutating func merge(_ incoming: WorkflowRecord) throws -> Bool {
        var next = document
        let changed = try Self.mergeRecord(&next, incoming)
        try next.validate()
        document = next
        return changed
    }

    /// Batch merge is atomic. Records are ordered by key then revision so a
    /// batch containing concurrent branches produces the same conflict set
    /// regardless of transport order.
    @discardableResult
    public mutating func merge(_ incoming: [WorkflowRecord]) throws -> Set<String> {
        let ordered = incoming.sorted { left, right in
            if left.key != right.key { return WorkflowUTF8Order.less(left.key, right.key) }
            return left.revision < right.revision
        }
        var next = document
        var changed = Set<String>()
        for record in ordered {
            if try Self.mergeRecord(&next, record) { changed.insert(record.key) }
        }
        try next.validate()
        document = next
        return changed
    }

    /// Resolves a retained losing branch by creating a new local revision that
    /// observes every clock in the conflict, instead of replaying the old one.
    public mutating func restoreConflict(_ id: String) throws {
        guard let conflict = document.conflicts[id] else {
            throw WorkflowError.conflictNotFound
        }
        var next = document
        try Self.putLocal(&next, key: conflict.record.key, definition: conflict.record.definition)
        next.conflicts.removeValue(forKey: id)
        try next.validate()
        document = next
    }

    private static func putLocal(
        _ document: inout WorkflowCatalogDocument,
        key: String,
        definition: WorkflowDefinition?
    ) throws {
        if document.records[key] == nil && document.records.count >= WorkflowLimits.maximumRecords {
            throw WorkflowError.capacityExceeded
        }

        var clock = document.records[key]?.clock ?? WorkflowVectorClock()
        for conflict in document.conflicts.values where conflict.record.key == key {
            clock = clock.merging(conflict.record.clock)
        }
        if clock[document.localDeviceID] == 0,
           clock.counters.count >= WorkflowLimits.maximumClockEntries {
            throw WorkflowError.capacityExceeded
        }

        let base = max(document.counter, document.records[key]?.revision.counter ?? 0)
        guard base < UInt64.max - 1024 else { throw WorkflowError.revisionExhausted }
        let counter = base + 1
        clock.counters[document.localDeviceID] = counter
        document.counter = counter

        let revision = try WorkflowRevision(counter: counter, author: document.localDeviceID)
        let record = try WorkflowRecord(key: key, revision: revision, clock: clock, definition: definition)
        document.records[key] = record
    }

    private static func mergeRecord(
        _ document: inout WorkflowCatalogDocument,
        _ incoming: WorkflowRecord
    ) throws -> Bool {
        try incoming.validate()
        let previousCounter = document.counter
        document.counter = max(document.counter, incoming.revision.counter)
        var changed = document.counter != previousCounter

        guard let existing = document.records[incoming.key] else {
            guard document.records.count < WorkflowLimits.maximumRecords else {
                throw WorkflowError.capacityExceeded
            }
            document.records[incoming.key] = incoming
            return true
        }

        let incomingWins = incoming.clock.dominates(existing.clock)
        let existingWins = existing.clock.dominates(incoming.clock)
        if incomingWins && existingWins {
            guard WorkflowCanonical.encodedDefinition(incoming.definition)
                == WorkflowCanonical.encodedDefinition(existing.definition) else {
                throw WorkflowError.equalRevisionDifferentContent
            }
            // Equal clocks normally mean equal revisions. If a peer supplies a
            // different revision for identical content, converge on the larger
            // revision rather than preserving arrival-order divergence.
            if incoming.revision > existing.revision {
                document.records[incoming.key] = incoming
                return true
            }
            return changed
        }
        if existingWins { return changed }
        if incomingWins {
            document.records[incoming.key] = incoming
            return true
        }

        guard incoming.revision != existing.revision else {
            guard WorkflowCanonical.encodedDefinition(incoming.definition)
                == WorkflowCanonical.encodedDefinition(existing.definition) else {
                throw WorkflowError.equalRevisionDifferentContent
            }
            return changed
        }
        let (winner, loser) = incoming.revision > existing.revision
            ? (incoming, existing)
            : (existing, incoming)
        if WorkflowCanonical.encodedDefinition(winner.definition)
            != WorkflowCanonical.encodedDefinition(loser.definition) {
            try backupConflict(&document, loser)
            changed = true
        }
        if document.records[incoming.key]?.revision != winner.revision {
            document.records[incoming.key] = winner
            changed = true
        }
        return changed
    }

    private static func backupConflict(
        _ document: inout WorkflowCatalogDocument,
        _ record: WorkflowRecord
    ) throws {
        let id = WorkflowCanonical.recordDigest(record)
        guard document.conflicts[id] == nil else { return }
        guard document.conflicts.count < WorkflowLimits.maximumConflicts else {
            throw WorkflowError.capacityExceeded
        }
        document.conflicts[id] = try WorkflowConflict(id: id, record: record)
    }
}
