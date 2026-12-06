import CryptoKit
import Foundation

public enum ClipboardCollectionSyncError: String, Error, Sendable {
    case malformed, tooLarge, unexpectedPage, timeout, unavailable, hashMismatch
}

public struct SyncedClipboardList: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var position: Int64
    public var createdAtMs: Int64
    public var updatedAtMs: Int64
    public var updatedBy: String
    public var deleted: Bool

    public init(
        id: String,
        name: String,
        position: Int64,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        updatedBy: String,
        deleted: Bool
    ) {
        self.id = id
        self.name = name
        self.position = position
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.updatedBy = updatedBy
        self.deleted = deleted
    }

    public func validate() throws {
        guard !id.isEmpty, id.utf8.count <= 128, !id.utf8.contains(0) else {
            throw ClipboardCollectionSyncError.malformed
        }
        if !deleted {
            guard !name.isEmpty else { throw ClipboardCollectionSyncError.malformed }
        }
        guard name.utf8.count <= 4096, !name.utf8.contains(0) else {
            throw ClipboardCollectionSyncError.malformed
        }
        guard position >= 0, createdAtMs >= 0, updatedAtMs >= 0 else {
            throw ClipboardCollectionSyncError.malformed
        }
        try ClipboardCollectionSyncCodec.validateActor(updatedBy)
    }
}

public struct SyncedClipboardMembership: Codable, Equatable, Sendable {
    public var listID: String
    public var present: Bool
    public var position: Int64
    public var updatedAtMs: Int64
    public var updatedBy: String

    public init(
        listID: String,
        present: Bool,
        position: Int64,
        updatedAtMs: Int64,
        updatedBy: String
    ) {
        self.listID = listID
        self.present = present
        self.position = position
        self.updatedAtMs = updatedAtMs
        self.updatedBy = updatedBy
    }

    public func validate() throws {
        guard !listID.isEmpty, listID.utf8.count <= 128, !listID.utf8.contains(0) else {
            throw ClipboardCollectionSyncError.malformed
        }
        guard position >= 0, updatedAtMs >= 0 else {
            throw ClipboardCollectionSyncError.malformed
        }
        try ClipboardCollectionSyncCodec.validateActor(updatedBy)
    }
}

public struct SyncedClipboardFormat: Codable, Equatable, Sendable {
    public var type: String
    public var byteCount: Int
    public var sha256: String

    public init(type: String, byteCount: Int, sha256: String) {
        self.type = type
        self.byteCount = byteCount
        self.sha256 = sha256
    }

    public func validate() throws {
        guard ClipboardCollectionSyncCodec.syncableTypes.contains(type) else {
            throw ClipboardCollectionSyncError.malformed
        }
        guard (0...ClipboardCollectionSyncMessage.maximumBlobBytes).contains(byteCount) else {
            throw ClipboardCollectionSyncError.tooLarge
        }
        try ClipboardCollectionSyncCodec.validateHex64(sha256)
    }
}

public struct SyncedClipboardEntry: Codable, Equatable, Sendable {
    public var contentHash: String
    public var title: String
    public var titleUpdatedAtMs: Int64
    public var titleUpdatedBy: String
    public var favorite: Bool
    public var favoriteUpdatedAtMs: Int64
    public var favoriteUpdatedBy: String
    public var deletedAtMs: Int64
    public var deletedBy: String
    public var lastUsedMs: Int64
    public var sourceAppID: String
    public var memberships: [SyncedClipboardMembership]
    public var formats: [SyncedClipboardFormat]
    public var inlinePayloads: [String: String]

    public init(
        contentHash: String,
        title: String = "",
        titleUpdatedAtMs: Int64 = 0,
        titleUpdatedBy: String = "",
        favorite: Bool = false,
        favoriteUpdatedAtMs: Int64 = 0,
        favoriteUpdatedBy: String = "",
        deletedAtMs: Int64 = 0,
        deletedBy: String = "",
        lastUsedMs: Int64 = 0,
        sourceAppID: String = "",
        memberships: [SyncedClipboardMembership] = [],
        formats: [SyncedClipboardFormat] = [],
        inlinePayloads: [String: String] = [:]
    ) {
        self.contentHash = contentHash
        self.title = title
        self.titleUpdatedAtMs = titleUpdatedAtMs
        self.titleUpdatedBy = titleUpdatedBy
        self.favorite = favorite
        self.favoriteUpdatedAtMs = favoriteUpdatedAtMs
        self.favoriteUpdatedBy = favoriteUpdatedBy
        self.deletedAtMs = deletedAtMs
        self.deletedBy = deletedBy
        self.lastUsedMs = lastUsedMs
        self.sourceAppID = sourceAppID
        self.memberships = memberships
        self.formats = formats
        self.inlinePayloads = inlinePayloads
    }

    public func validate() throws {
        try ClipboardCollectionSyncCodec.validateHex64(contentHash)
        guard title.utf8.count <= 16 * 1024, !title.utf8.contains(0) else {
            throw ClipboardCollectionSyncError.malformed
        }
        guard titleUpdatedAtMs >= 0, favoriteUpdatedAtMs >= 0, deletedAtMs >= 0, lastUsedMs >= 0 else {
            throw ClipboardCollectionSyncError.malformed
        }
        try ClipboardCollectionSyncCodec.validateActor(titleUpdatedBy)
        try ClipboardCollectionSyncCodec.validateActor(favoriteUpdatedBy)
        try ClipboardCollectionSyncCodec.validateActor(deletedBy)
        guard sourceAppID.utf8.count <= 255, !sourceAppID.utf8.contains(0) else {
            throw ClipboardCollectionSyncError.malformed
        }
        guard memberships.count <= 256 else { throw ClipboardCollectionSyncError.tooLarge }
        var seenLists = Set<String>()
        for membership in memberships {
            try membership.validate()
            guard seenLists.insert(membership.listID).inserted else {
                throw ClipboardCollectionSyncError.malformed
            }
        }
        guard formats.count <= 8 else { throw ClipboardCollectionSyncError.malformed }
        var seenTypes = Set<String>()
        var formatsByType: [String: SyncedClipboardFormat] = [:]
        for format in formats {
            try format.validate()
            guard seenTypes.insert(format.type).inserted else {
                throw ClipboardCollectionSyncError.malformed
            }
            formatsByType[format.type] = format
        }
        var totalInline = 0
        for (type, b64) in inlinePayloads {
            guard let format = formatsByType[type],
                  let decoded = Data(base64Encoded: b64) else {
                throw ClipboardCollectionSyncError.malformed
            }
            guard decoded.count == format.byteCount else {
                throw ClipboardCollectionSyncError.malformed
            }
            let actualHex = ClipboardCollectionSyncCodec.hex(Data(SHA256.hash(data: decoded)))
            guard actualHex == format.sha256 else {
                throw ClipboardCollectionSyncError.hashMismatch
            }
            totalInline += decoded.count
            guard totalInline <= ClipboardCollectionSyncMessage.maximumInlineEntryBytes else {
                throw ClipboardCollectionSyncError.tooLarge
            }
        }
    }
}

public struct CollectionBlobTarget: Equatable, Hashable, Sendable {
    public let contentHash: String
    public let type: String
    public let byteCount: Int
    public let sha256: String

    public init(contentHash: String, type: String, byteCount: Int, sha256: String) {
        self.contentHash = contentHash
        self.type = type
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public struct CollectionBlobChunkData: Equatable, Sendable {
    public let contentHash: String
    public let type: String
    public let offset: UInt32
    public let totalBytes: Int
    public let sha256: String
    public let data: Data
    public let final: Bool

    public init(
        contentHash: String,
        type: String,
        offset: UInt32,
        totalBytes: Int,
        sha256: String,
        data: Data,
        final: Bool
    ) {
        self.contentHash = contentHash
        self.type = type
        self.offset = offset
        self.totalBytes = totalBytes
        self.sha256 = sha256
        self.data = data
        self.final = final
    }
}

public enum ClipboardCollectionSyncMessage: Equatable, Sendable {
    public static let maximumBodyBytes = 512 * 1024
    public static let maximumPageEncodedBytes = 384 * 1024
    public static let maximumEntriesPerPage = 16
    public static let maximumInlineEntryBytes = 64 * 1024
    public static let maximumChunkBytes = 64 * 1024
    public static let maximumBlobBytes = 16 * 1024 * 1024
    public static let maximumLists = 256
    public static let maximumEntries = 4096
    private static let magic = Data("DF2COL01".utf8)

    case summary(digest: String)
    case ack(digest: String)
    case request(round: String, cursor: Int)
    case page(
        round: String,
        cursor: Int,
        nextCursor: Int,
        digest: String,
        more: Bool,
        lists: [SyncedClipboardList],
        entries: [SyncedClipboardEntry]
    )
    case unavailable(round: String)
    case blobRequest(contentHash: String, type: String, offset: UInt32)
    case blobChunk(CollectionBlobChunkData)
    case blobUnavailable(contentHash: String, type: String)

    public func encoded() throws -> Data {
        try validate()
        let dto = WireDTO(self)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Self.magic + (try encoder.encode(dto))
        guard payload.count <= Self.maximumBodyBytes else {
            throw ClipboardCollectionSyncError.tooLarge
        }
        return payload
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBodyBytes else { throw ClipboardCollectionSyncError.tooLarge }
        guard data.starts(with: magic) else { throw ClipboardCollectionSyncError.malformed }
        let dto = try JSONDecoder().decode(WireDTO.self, from: data.dropFirst(magic.count))
        let message = try dto.toMessage()
        try message.validate()
        return message
    }

    public func validate() throws {
        switch self {
        case let .summary(digest), let .ack(digest):
            try ClipboardCollectionSyncCodec.validateHex64(digest)
        case let .request(round, cursor):
            try ClipboardCollectionSyncCodec.validateRound(round)
            guard cursor >= 0, cursor <= Self.maximumEntries else {
                throw ClipboardCollectionSyncError.malformed
            }
        case let .page(round, cursor, nextCursor, digest, more, lists, entries):
            try ClipboardCollectionSyncCodec.validateRound(round)
            try ClipboardCollectionSyncCodec.validateHex64(digest)
            guard cursor >= 0, nextCursor >= cursor, nextCursor <= Self.maximumEntries else {
                throw ClipboardCollectionSyncError.malformed
            }
            guard lists.count <= Self.maximumLists, entries.count <= Self.maximumEntriesPerPage else {
                throw ClipboardCollectionSyncError.tooLarge
            }
            if more {
                guard !entries.isEmpty, nextCursor > cursor else {
                    throw ClipboardCollectionSyncError.malformed
                }
            }
            for list in lists { try list.validate() }
            for entry in entries { try entry.validate() }
        case let .unavailable(round):
            try ClipboardCollectionSyncCodec.validateRound(round)
        case let .blobRequest(contentHash, type, offset):
            try ClipboardCollectionSyncCodec.validateHex64(contentHash)
            guard ClipboardCollectionSyncCodec.syncableTypes.contains(type),
                  Int(offset) <= Self.maximumBlobBytes else {
                throw ClipboardCollectionSyncError.malformed
            }
        case let .blobChunk(chunk):
            try ClipboardCollectionSyncCodec.validateHex64(chunk.contentHash)
            guard ClipboardCollectionSyncCodec.syncableTypes.contains(chunk.type) else {
                throw ClipboardCollectionSyncError.malformed
            }
            try ClipboardCollectionSyncCodec.validateHex64(chunk.sha256)
            guard (0...Self.maximumBlobBytes).contains(chunk.totalBytes),
                  chunk.data.count <= Self.maximumChunkBytes,
                  Int(chunk.offset) <= chunk.totalBytes,
                  Int(chunk.offset) + chunk.data.count <= chunk.totalBytes else {
                throw ClipboardCollectionSyncError.tooLarge
            }
            if !chunk.final {
                guard !chunk.data.isEmpty else { throw ClipboardCollectionSyncError.malformed }
            }
        case let .blobUnavailable(contentHash, type):
            try ClipboardCollectionSyncCodec.validateHex64(contentHash)
            guard ClipboardCollectionSyncCodec.syncableTypes.contains(type) else {
                throw ClipboardCollectionSyncError.malformed
            }
        }
    }

    private struct WireDTO: Codable {
        var kind: String
        var digest: String?
        var round: String?
        var cursor: Int?
        var nextCursor: Int?
        var more: Bool?
        var lists: [SyncedClipboardList]?
        var entries: [SyncedClipboardEntry]?
        var contentHash: String?
        var type: String?
        var offset: UInt32?
        var totalBytes: Int?
        var sha256: String?
        var data: String?
        var final: Bool?

        init(_ message: ClipboardCollectionSyncMessage) {
            switch message {
            case let .summary(digest):
                kind = "summary"
                self.digest = digest
            case let .ack(digest):
                kind = "ack"
                self.digest = digest
            case let .request(round, cursor):
                kind = "request"
                self.round = round
                self.cursor = cursor
            case let .page(round, cursor, nextCursor, digest, more, lists, entries):
                kind = "page"
                self.round = round
                self.cursor = cursor
                self.nextCursor = nextCursor
                self.digest = digest
                self.more = more
                self.lists = lists
                self.entries = entries
            case let .unavailable(round):
                kind = "unavailable"
                self.round = round
            case let .blobRequest(contentHash, type, offset):
                kind = "blobRequest"
                self.contentHash = contentHash
                self.type = type
                self.offset = offset
            case let .blobChunk(chunk):
                kind = "blobChunk"
                self.contentHash = chunk.contentHash
                self.type = chunk.type
                self.offset = chunk.offset
                self.totalBytes = chunk.totalBytes
                self.sha256 = chunk.sha256
                self.data = chunk.data.base64EncodedString()
                self.final = chunk.final
            case let .blobUnavailable(contentHash, type):
                kind = "blobUnavailable"
                self.contentHash = contentHash
                self.type = type
            }
        }

        func toMessage() throws -> ClipboardCollectionSyncMessage {
            switch kind {
            case "summary":
                guard let digest else { throw ClipboardCollectionSyncError.malformed }
                return .summary(digest: digest)
            case "ack":
                guard let digest else { throw ClipboardCollectionSyncError.malformed }
                return .ack(digest: digest)
            case "request":
                guard let round, let cursor else { throw ClipboardCollectionSyncError.malformed }
                return .request(round: round, cursor: cursor)
            case "page":
                guard let round, let cursor, let nextCursor, let digest, let more else {
                    throw ClipboardCollectionSyncError.malformed
                }
                return .page(
                    round: round,
                    cursor: cursor,
                    nextCursor: nextCursor,
                    digest: digest,
                    more: more,
                    lists: lists ?? [],
                    entries: entries ?? []
                )
            case "unavailable":
                guard let round else { throw ClipboardCollectionSyncError.malformed }
                return .unavailable(round: round)
            case "blobRequest":
                guard let contentHash, let type, let offset else {
                    throw ClipboardCollectionSyncError.malformed
                }
                return .blobRequest(contentHash: contentHash, type: type, offset: offset)
            case "blobChunk":
                guard let contentHash, let type, let offset, let totalBytes, let sha256,
                      let data, let decoded = Data(base64Encoded: data), let final else {
                    throw ClipboardCollectionSyncError.malformed
                }
                return .blobChunk(CollectionBlobChunkData(
                    contentHash: contentHash,
                    type: type,
                    offset: offset,
                    totalBytes: totalBytes,
                    sha256: sha256,
                    data: decoded,
                    final: final
                ))
            case "blobUnavailable":
                guard let contentHash, let type else {
                    throw ClipboardCollectionSyncError.malformed
                }
                return .blobUnavailable(contentHash: contentHash, type: type)
            default:
                throw ClipboardCollectionSyncError.malformed
            }
        }
    }
}

public enum ClipboardCollectionSyncCodec {
    public static let syncableTypes: Set<String> = Set(ClipboardCaptureWire.supportedTypes)

    public static func actorID(for deviceID: DeviceID) -> String {
        hex(Data(deviceID.spkiSHA256))
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func utf8Less(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    /// Strict total order LWW comparison shared with Windows C++.
    public static func isNewer(
        candidateMs: Int64,
        candidateBy: String,
        than existingMs: Int64,
        existingBy: String
    ) -> Bool {
        if candidateMs != existingMs { return candidateMs > existingMs }
        return utf8Less(existingBy, candidateBy)
    }

    /// Deterministic SHA-256 digest of logical collection state (lists + entries + memberships),
    /// byte-for-byte identical between Swift and C++.
    public static func digest(lists: [SyncedClipboardList], entries: [SyncedClipboardEntry]) -> String {
        let sortedLists = lists.sorted { utf8Less($0.id, $1.id) }
        let sortedEntries = entries.sorted { utf8Less($0.contentHash, $1.contentHash) }

        var canonical = Data("DeskFuse/v2/clipboard-collections-digest\0".utf8)
        appendLE32(&canonical, UInt32(sortedLists.count))
        for list in sortedLists {
            canonical.append(0x4C) // 'L'
            appendLengthPrefixed(&canonical, list.id)
            canonical.append(list.deleted ? 1 : 0)
            appendLengthPrefixed(&canonical, list.name)
            appendLE64(&canonical, UInt64(bitPattern: list.position))
            appendLE64(&canonical, UInt64(bitPattern: list.updatedAtMs))
            appendLengthPrefixed(&canonical, list.updatedBy)
        }
        appendLE32(&canonical, UInt32(sortedEntries.count))
        for entry in sortedEntries {
            canonical.append(0x45) // 'E'
            appendLengthPrefixed(&canonical, entry.contentHash)
            canonical.append(entry.favorite ? 1 : 0)
            appendLE64(&canonical, UInt64(bitPattern: entry.favoriteUpdatedAtMs))
            appendLengthPrefixed(&canonical, entry.favoriteUpdatedBy)
            appendLengthPrefixed(&canonical, entry.title)
            appendLE64(&canonical, UInt64(bitPattern: entry.titleUpdatedAtMs))
            appendLengthPrefixed(&canonical, entry.titleUpdatedBy)
            appendLE64(&canonical, UInt64(bitPattern: entry.deletedAtMs))
            appendLengthPrefixed(&canonical, entry.deletedBy)
            let sortedMemberships = entry.memberships.sorted { utf8Less($0.listID, $1.listID) }
            appendLE32(&canonical, UInt32(sortedMemberships.count))
            for membership in sortedMemberships {
                canonical.append(0x4D) // 'M'
                appendLengthPrefixed(&canonical, membership.listID)
                canonical.append(membership.present ? 1 : 0)
                appendLE64(&canonical, UInt64(bitPattern: membership.position))
                appendLE64(&canonical, UInt64(bitPattern: membership.updatedAtMs))
                appendLengthPrefixed(&canonical, membership.updatedBy)
            }
        }
        return hex(Data(SHA256.hash(data: canonical)))
    }

    static func validateHex64(_ value: String) throws {
        guard value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ClipboardCollectionSyncError.malformed
        }
    }

    static func validateActor(_ value: String) throws {
        guard value.utf8.count <= 128,
              value.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else {
            throw ClipboardCollectionSyncError.malformed
        }
    }

    static func validateRound(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 64,
              value.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw ClipboardCollectionSyncError.malformed
        }
    }

    private static func appendLE32(_ out: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    private static func appendLE64(_ out: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    private static func appendLengthPrefixed(_ out: inout Data, _ string: String) {
        let utf8 = Data(string.utf8)
        appendLE32(&out, UInt32(utf8.count))
        out.append(utf8)
    }
}

public struct ClipboardCollectionSyncSnapshot: Sendable {
    public let digest: String
    public let lists: [SyncedClipboardList]
    public let entries: [SyncedClipboardEntry]

    public init(lists: [SyncedClipboardList], entries: [SyncedClipboardEntry]) {
        self.lists = lists.sorted { ClipboardCollectionSyncCodec.utf8Less($0.id, $1.id) }
        self.entries = entries.sorted { ClipboardCollectionSyncCodec.utf8Less($0.contentHash, $1.contentHash) }
        self.digest = ClipboardCollectionSyncCodec.digest(lists: self.lists, entries: self.entries)
    }

    public func page(round: String, cursor: Int) throws -> ClipboardCollectionSyncMessage {
        guard cursor >= 0, cursor <= entries.count else {
            throw ClipboardCollectionSyncError.unexpectedPage
        }
        let pageLists = cursor == 0 ? lists : []
        let remaining = Array(entries.dropFirst(cursor))
        if remaining.isEmpty {
            return .page(
                round: round,
                cursor: cursor,
                nextCursor: cursor,
                digest: digest,
                more: false,
                lists: pageLists,
                entries: []
            )
        }
        var batch: [SyncedClipboardEntry] = []
        let limit = min(remaining.count, ClipboardCollectionSyncMessage.maximumEntriesPerPage)
        for index in 0..<limit {
            var candidateEntry = remaining[index]
            let nextCount = batch.count + 1
            let more = (cursor + nextCount) < entries.count
            let candidate = ClipboardCollectionSyncMessage.page(
                round: round,
                cursor: cursor,
                nextCursor: cursor + nextCount,
                digest: digest,
                more: more,
                lists: pageLists,
                entries: batch + [candidateEntry]
            )
            if let bytes = try? candidate.encoded(),
               bytes.count <= ClipboardCollectionSyncMessage.maximumPageEncodedBytes {
                batch.append(candidateEntry)
            } else {
                if batch.isEmpty {
                    // Drop inline payloads so this single entry always fits and falls back to blobRequest.
                    candidateEntry.inlinePayloads = [:]
                    batch.append(candidateEntry)
                }
                break
            }
        }
        let nextCursor = cursor + batch.count
        return .page(
            round: round,
            cursor: cursor,
            nextCursor: nextCursor,
            digest: digest,
            more: nextCursor < entries.count,
            lists: pageLists,
            entries: batch
        )
    }
}

public struct ClipboardCollectionMergeResult: Equatable, Sendable {
    public let changed: Bool
    public let missingBlobs: [CollectionBlobTarget]

    public init(changed: Bool, missingBlobs: [CollectionBlobTarget]) {
        self.changed = changed
        self.missingBlobs = missingBlobs
    }
}
