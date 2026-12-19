import CryptoKit
import Darwin
import Foundation

public struct HistoryClock: Sendable {
    public let wallMilliseconds: Int64
    public let uptimeMilliseconds: UInt64
    public init(wallMilliseconds: Int64, uptimeMilliseconds: UInt64) {
        self.wallMilliseconds = wallMilliseconds
        self.uptimeMilliseconds = uptimeMilliseconds
    }
    public static var now: Self {
        Self(wallMilliseconds: Int64(Date().timeIntervalSince1970 * 1000), uptimeMilliseconds: DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
}

public struct HistoryLimits: Sendable {
    public static let defaultSyncBufferBytes = 1_073_741_824
    public let entries: Int
    public let unlimitedEntries: Bool
    /// Logical Blob payload ceiling. NativePreferences keeps writing this value
    /// as `historyPayloadBytes`, so existing explicit configuration is unchanged.
    public let bytes: Int
    public let unlimitedBytes: Bool
    /// Maximum logical bytes kept protected by unexpired auto-sync offers.
    /// Older offers beyond this ring are withdrawn (local history stays intact).
    public let syncBufferBytes: Int
    public let unlimitedSyncBuffer: Bool
    /// Physical ceiling for this history directory, including SQLite/WAL/FTS,
    /// OCR/catalog metadata and staging files.
    public let disk: HistoryDiskBudget
    public let collections: HistoryCollectionLimits
    public init(
        entries: Int = 5000,
        unlimitedEntries: Bool = false,
        bytes: Int = HistoryDiskBudget.defaultPayloadBytes,
        unlimitedBytes: Bool = false,
        syncBufferBytes: Int = HistoryLimits.defaultSyncBufferBytes,
        unlimitedSyncBuffer: Bool = false,
        collections: HistoryCollectionLimits = .standard,
        disk: HistoryDiskBudget? = nil
    ) throws {
        guard entries > 0, entries <= 100_000, bytes > 0, bytes <= HistoryDiskBudget.maximumPayloadBytes,
              syncBufferBytes >= 1_048_576, syncBufferBytes <= HistoryDiskBudget.maximumPayloadBytes else { throw HistoryError.invalidData }
        let resolved = try disk ?? HistoryDiskBudget(payloadBytes: bytes, isUnlimited: unlimitedBytes)
        guard resolved.payloadBytes == bytes else { throw HistoryError.invalidData }
        self.entries = entries
        self.unlimitedEntries = unlimitedEntries
        self.bytes = bytes
        self.unlimitedBytes = unlimitedBytes || resolved.isUnlimited
        self.syncBufferBytes = syncBufferBytes
        self.unlimitedSyncBuffer = unlimitedSyncBuffer
        self.collections = collections
        self.disk = resolved
    }
}

public enum HistoryAvailability: String, Sendable { case local, partial, referenceOnly }
public enum HistoryFavorite: Sendable { case none, reference, offline }
/// Clipboard presentation kinds. They are derived from immutable formats and
/// never change copy, retention or network semantics.
public enum HistoryKind: String, CaseIterable, Sendable {
    case text, image, rich, link, file

    public var title: String {
        switch self {
        case .text: "文字"
        case .image: "图片"
        case .rich: "富文本"
        case .link: "链接"
        case .file: "文件"
        }
    }
}

public enum FinderHistoryReference: Codable, Equatable, Sendable {
    case local([URL])
    case remote(transferID: UUID, source: Data, manifestHash: Data)

    public static let format = "public.file-url"
}

public struct HistoryKindCounts: Sendable, Equatable {
    public let total: Int
    public let values: [HistoryKind: Int]

    public init(total: Int, values: [HistoryKind: Int]) {
        self.total = total
        self.values = values
    }

    public func count(_ kind: HistoryKind) -> Int { values[kind] ?? 0 }
}

public struct HistoryEntry: Sendable {
    public let id: UUID
    public let preview: String
    public let title: String
    public let favorite: Bool
    public let offlineFavorite: Bool
    public let availability: HistoryAvailability
    public let lastUsedMilliseconds: Int64
    public let formats: [String]
    public let recognizedPreview: String?
    public let sourceAppID: String?
    public let sourceDeviceFingerprint: String?
    public let byteCount: Int
    public let textByteCount: Int
    public let listIDs: [String]
    public let ocrMatched: Bool

    public init(
        id: UUID,
        preview: String,
        title: String,
        favorite: Bool,
        offlineFavorite: Bool,
        availability: HistoryAvailability,
        lastUsedMilliseconds: Int64,
        formats: [String],
        recognizedPreview: String?,
        sourceAppID: String? = nil,
        sourceDeviceFingerprint: String? = nil,
        byteCount: Int = 0,
        textByteCount: Int = 0,
        listIDs: [String] = [],
        ocrMatched: Bool = false
    ) {
        self.id = id
        self.preview = preview
        self.title = title
        self.favorite = favorite
        self.offlineFavorite = offlineFavorite
        self.availability = availability
        self.lastUsedMilliseconds = lastUsedMilliseconds
        self.formats = formats
        self.recognizedPreview = recognizedPreview
        self.sourceAppID = sourceAppID
        self.sourceDeviceFingerprint = sourceDeviceFingerprint
        self.byteCount = byteCount
        self.textByteCount = textByteCount
        self.listIDs = listIDs
        self.ocrMatched = ocrMatched
    }

    /// Whether this entry is protected by user organization (favorite, custom title, or custom list membership).
    public var isCollectionProtected: Bool { favorite || !title.isEmpty || !listIDs.isEmpty }
}

public struct HistoryRemovalOptions: OptionSet, Sendable, Equatable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Withdraw active offers and cancel in-flight readers/writers for the removed entries.
    public static let withdrawActiveOffers = HistoryRemovalOptions(rawValue: 1 << 0)
    /// Release durable current-clipboard protection pins on the removed entries.
    public static let releaseCurrentPin = HistoryRemovalOptions(rawValue: 1 << 1)
    /// Allow deleting entries that are favorited, custom-titled, or belong to custom lists.
    public static let includeProtectedCollections = HistoryRemovalOptions(rawValue: 1 << 2)

    /// Explicitly deleting a visible card also removes its folded plain-text copy.
    public static let includeFoldedText = HistoryRemovalOptions(rawValue: 1 << 3)

    /// Explicit deletion for regular history entries (non-favorite and not in any custom list).
    public static let explicitUnprotected: HistoryRemovalOptions = [.withdrawActiveOffers, .releaseCurrentPin]
    /// Explicit confirmed deletion for any selected entries, including favorites and custom lists.
    public static let explicitForce: HistoryRemovalOptions = [.withdrawActiveOffers, .releaseCurrentPin, .includeProtectedCollections]
}

public struct HistoryRemovalResult: Sendable, Equatable {
    public let removedIDs: [UUID]
    public let skippedProtectedIDs: [UUID]
    public let missingIDs: [UUID]

    public init(removedIDs: [UUID], skippedProtectedIDs: [UUID], missingIDs: [UUID]) {
        self.removedIDs = removedIDs
        self.skippedProtectedIDs = skippedProtectedIDs
        self.missingIDs = missingIDs
    }
}
public struct HistoryStatistics: Codable, Sendable {
    public let entries: Int
    public let offers: Int
    public let blobs: Int
    /// Logical Blob payload, kept for existing diagnostics.
    public let localBytes: Int
    public let protectedReferences: Int
    /// Physical bytes of SQLite, WAL/SHM/journal, Blobs and staging files.
    public let physicalBytes: Int
    public let walBytes: Int
    public let stagingBytes: Int
    public let diskBudgetBytes: Int
    private enum CodingKeys: String, CodingKey {
        case entries, offers, blobs, localBytes, protectedReferences
        case physicalBytes, walBytes, stagingBytes, diskBudgetBytes
    }
    public init(
        entries: Int,
        offers: Int,
        blobs: Int,
        localBytes: Int,
        protectedReferences: Int,
        physicalBytes: Int = 0,
        walBytes: Int = 0,
        stagingBytes: Int = 0,
        diskBudgetBytes: Int = 0
    ) {
        self.entries = entries
        self.offers = offers
        self.blobs = blobs
        self.localBytes = localBytes
        self.protectedReferences = protectedReferences
        self.physicalBytes = physicalBytes
        self.walBytes = walBytes
        self.stagingBytes = stagingBytes
        self.diskBudgetBytes = diskBudgetBytes
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        entries = try values.decode(Int.self, forKey: .entries)
        offers = try values.decode(Int.self, forKey: .offers)
        blobs = try values.decode(Int.self, forKey: .blobs)
        localBytes = try values.decode(Int.self, forKey: .localBytes)
        protectedReferences = try values.decode(Int.self, forKey: .protectedReferences)
        physicalBytes = try values.decodeIfPresent(Int.self, forKey: .physicalBytes) ?? 0
        walBytes = try values.decodeIfPresent(Int.self, forKey: .walBytes) ?? 0
        stagingBytes = try values.decodeIfPresent(Int.self, forKey: .stagingBytes) ?? 0
        diskBudgetBytes = try values.decodeIfPresent(Int.self, forKey: .diskBudgetBytes) ?? 0
    }
}
public struct HistoryRecognizedText: Equatable, Sendable {
    public static let maximumUTF8Bytes = 64 * 1024
    public let imageSHA256: Data
    public let text: String
    public let truncated: Bool
    public init(imageSHA256: Data, text: String, truncated: Bool) {
        self.imageSHA256 = imageSHA256; self.text = text; self.truncated = truncated
    }
}
public struct HistoryDiagnostics: Codable, Sendable {
    public let sqliteVersion: String
    public let journalMode: String
    public let foreignKeysEnabled: Bool
    public let schemaVersion: Int
}

public enum HistoryImageSource: Sendable {
    case file(url: URL, sha256: String, expectedSize: Int64)
    case inline(data: Data, sha256: String)

    public var sha256: String {
        switch self {
        case let .file(_, sha256, _), let .inline(_, sha256): sha256
        }
    }
}

/// Single-writer SQLite WAL/FTS5 store in a dedicated v2 directory. Offers retain
/// immutable IDs separately from deduplicated history rows. No v1 migration or
/// general pasteboard access occurs here. Heavy disk/hash work stays off MainActor.
public actor ClipboardHistoryStore {
    private let directoryLease: HistoryDirectoryLease
    private let rootDirectory: URL
    private let databaseURL: URL
    let db: HistorySQLite
    let blobDirectory: URL
    var limits: HistoryLimits
    private let clock: @Sendable () -> HistoryClock
    var syncActorID: String = "local"
    var deadlines: [UUID: UInt64] = [:]
    private var streamWriters: [UUID: HistoryBlobWriter] = [:]
    private var streamReaders: [UUID: HistoryBlobReader] = [:]
    public static let maximumStreamReaders = 4
    public static let maximumStreamWriters = 4
    public static let maximumStreamChunkBytes = 64 * 1024
    public static let streamWriterIdleMilliseconds: UInt64 = 10_000
    var readers: [UUID: UUID] = [:] // token -> immutable offer ID
    private var lastUptime: UInt64
    private var cachedDiskUsage: HistoryDiskUsage?
    var collectionSyncBackfilled = false
    var cachedCollectionDigest: String?
    var cachedMissingBlobs: [CollectionBlobTarget]?
    private var cachedKindCounts: HistoryKindCounts?
    private var textPairsRevision: Int64?
    private var shortSearch = HistoryHanIndex()
    private var indexingShortText = false
    private var pendingOCRDirty = true
    private var cachedPendingOCREmpty = false
    public private(set) var maintenanceFailure: String?
    public static let inlineLimit = 64 * 1024

    public func setSyncDeviceID(_ deviceID: DeviceID) {
        syncActorID = ClipboardCollectionSyncCodec.actorID(for: deviceID)
    }

    public init(directory: URL, limits: HistoryLimits = try! HistoryLimits(), clock: @escaping @Sendable () -> HistoryClock = { .now }) throws {
        try Self.privateDirectory(directory)
        directoryLease = try HistoryDirectoryLease(directory: directory)
        rootDirectory = directory
        blobDirectory = directory.appendingPathComponent("blobs", isDirectory: true)
        try Self.privateDirectory(blobDirectory)
        let database = directory.appendingPathComponent("history.sqlite")
        databaseURL = database
        if Self.fileExistsNoFollow(database) {
            guard Self.isRegularFileNoFollow(database) else { throw HistoryError.unsafeDirectory }
        }
        db = try HistorySQLite(database.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path)
        self.limits = limits
        self.clock = clock
        let now = clock()
        lastUptime = now.uptimeMilliseconds
        try Self.prepareDiskReclamation(db)
        try Self.schema(db)
        try db.execute("CREATE TEMP TABLE text_pairs(plain_id TEXT PRIMARY KEY, rich_id TEXT UNIQUE NOT NULL, last_used INTEGER NOT NULL)")
        // No old process can still own a live read token in this single-owner
        // store. Current-clipboard/favorite protections intentionally survive.
        try db.execute("DELETE FROM protections WHERE kind IN ('read','write')")
        for row in try db.rows("SELECT id,retention FROM offers WHERE withdrawn=0") {
            guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)), let retention = row["retention"]?.int,
                  retention > 0, retention <= 600_000, now.uptimeMilliseconds <= UInt64.max - UInt64(retention) else { throw HistoryError.invalidData }
            // After restart, conservatively grant the full promised retention
            // again. Wall-clock jumps cannot expire an already promised object.
            deadlines[id] = now.uptimeMilliseconds + UInt64(retention)
        }
        if !limits.unlimitedSyncBuffer {
            try Self.enforceSyncBufferLimit(
                db: db, limitBytes: limits.syncBufferBytes, deadlines: deadlines,
                activeOfferIDs: [], excludingHistoryID: nil, now: now.uptimeMilliseconds
            )
        }
        let liveOffers = Set(try db.rows("SELECT id FROM offers WHERE withdrawn=0").compactMap { $0["id"]?.text.flatMap(UUID.init(uuidString:)) })
        deadlines = deadlines.filter { liveOffers.contains($0.key) }
        guard try db.rows("PRAGMA quick_check").first?.values.first?.text == "ok" else { throw HistoryError.integrityFailure }
        try Self.sweepFiles(db: db, directory: blobDirectory)
        cachedDiskUsage = try? HistoryDiskAccounting.measure(directory: rootDirectory, databaseURL: databaseURL, blobDirectory: blobDirectory)
    }

    /// Atomically admit metadata/cache and trim only unprotected history. On
    /// capacity failure the transaction rolls back; new on-disk files are harmless
    /// orphans collected here or on restart, never a published half-written Blob.
    @discardableResult
    public func store(_ prepared: PreparedClipboard, sourceAppID: String? = nil) throws -> UUID {
        try store(offer: prepared.offer, cachedBytes: prepared.cachedBytes, sourceAppID: sourceAppID)
    }
    @discardableResult
    public func storeMaterialized(_ snapshot: MaterializedClipboard, sourceAppID: String? = nil) throws -> UUID {
        try store(offer: snapshot.offer, cachedBytes: snapshot.bytes, sourceAppID: sourceAppID)
    }
    private func store(offer: ClipboardOffer, cachedBytes: [String: Data], sourceAppID: String?) throws -> UUID {
        let normalizedSourceAppID = Self.normalizeSourceAppID(sourceAppID)
        let now = try instant()
        var uniqueSizes: [Data: Int] = [:]
        for representation in offer.representations where cachedBytes[representation.type] != nil {
            uniqueSizes[representation.sha256] = representation.byteCount
        }
        guard limits.unlimitedBytes || uniqueSizes.values.reduce(0, +) <= limits.bytes else { throw HistoryError.protectedCapacity }
        guard now.uptimeMilliseconds <= UInt64.max - offer.retentionMilliseconds else { throw HistoryError.invalidData }
        if try db.scalar("SELECT COUNT(*) FROM offers WHERE id=?", [.text(offer.entryID.uuidString)]) > 0 {
            guard try loadOffer(offer.entryID) == offer else { throw HistoryError.immutableConflict }
        }
        let oldDeadline = deadlines[offer.entryID]
        // Protect the incoming promise during eviction, including deduped content.
        deadlines[offer.entryID] = oldDeadline ?? (now.uptimeMilliseconds + offer.retentionMilliseconds)
        var requiresReconcile = false
        do {
            for representation in offer.representations {
                let old = try db.rows(
                    "SELECT type,hash,size FROM representations WHERE blob_id=? LIMIT 1",
                    [.text(representation.blobID.uuidString)]
                ).first
                if let old {
                    guard old["type"]?.text == representation.type,
                          old["hash"]?.text == representation.sha256.hex,
                          old["size"]?.int == Int64(representation.byteCount) else {
                        throw HistoryError.immutableConflict
                    }
                }
            }
            let existingHistoryID = try db.rows(
                "SELECT id FROM history WHERE content_hash=?", [.text(offer.contentHash.hex)]
            ).first?["id"]?.text
            let growth = try estimateAdmissionGrowth(
                offer: offer, cachedBytes: cachedBytes, existingHistoryID: existingHistoryID
            )
            let usage = try diskUsage()
            let historyID = try db.transaction {
                requiresReconcile = try ensurePhysicalHeadroom(
                    additionalExternalBytes: growth.external, additionalDatabaseBytes: growth.database,
                    usage: usage, evicting: (existingHistoryID, now.uptimeMilliseconds)
                )
                let hash = offer.contentHash.hex
                let existing = try db.rows("SELECT id FROM history WHERE content_hash=?", [.text(hash)]).first?["id"]?.text
                let id = existing ?? UUID().uuidString
                let plainTextBytes = cachedBytes["public.utf8-plain-text"]
                let initialText = plainTextBytes.map { String(decoding: $0.prefix(HistoryDiskEstimate.maximumIndexedTextBytes), as: UTF8.self) }
                let initialPreview = initialText.map { String($0.prefix(16_384)) } ?? ""
                if existing == nil {
                    try db.execute("INSERT INTO history(id,content_hash,last_used,preview,favorite,offline_favorite,source_app_id) VALUES(?,?,?,?,0,0,?)",
                                   [.text(id), .text(hash), .integer(now.wallMilliseconds), .text(initialPreview), .text(normalizedSourceAppID)])
                    let rowid = try db.scalar("SELECT last_insert_rowid()")
                    if let initialText, !initialText.isEmpty {
                        try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [.integer(rowid), .text(id), .text(initialText)])
                        invalidateShortSearch(rowid)
                    }
                } else if !normalizedSourceAppID.isEmpty {
                    try db.execute("UPDATE history SET last_used=?,source_app_id=? WHERE id=?",
                                   [.integer(now.wallMilliseconds), .text(normalizedSourceAppID), .text(id)])
                } else {
                    try db.execute("UPDATE history SET last_used=? WHERE id=?", [.integer(now.wallMilliseconds), .text(id)])
                }
                let alreadyOffered = try db.scalar("SELECT COUNT(*) FROM offers WHERE id=?", [.text(offer.entryID.uuidString)]) > 0
                if !alreadyOffered {
                    if !limits.unlimitedEntries {
                        if try db.scalar("SELECT COUNT(*) FROM offers") >= Int64(limits.entries * 4) {
                            try pruneExpiredAliases(now: now.uptimeMilliseconds)
                            try dropOrphanBlobs()
                            requiresReconcile = true
                        }
                        guard try db.scalar("SELECT COUNT(*) FROM offers") < Int64(limits.entries * 4) else { throw HistoryError.protectedCapacity }
                    } else {
                        let offerCount = try db.scalar("SELECT COUNT(*) FROM offers")
                        let historyCount = try db.scalar("SELECT COUNT(*) FROM history")
                        if offerCount >= max(Int64(limits.entries * 4), historyCount * 4 + 1024) {
                            try pruneExpiredAliases(now: now.uptimeMilliseconds)
                            try dropOrphanBlobs()
                            requiresReconcile = true
                        }
                    }
                    try db.execute("INSERT INTO offers(id,history_id,source,retention,withdrawn) VALUES(?,?,?,?,0)",
                                   [.text(offer.entryID.uuidString), .text(id), .blob(Data(offer.source.spkiSHA256)), .integer(Int64(offer.retentionMilliseconds))])
                    for representation in offer.representations {
                        try db.execute("INSERT INTO representations(offer_id,type,blob_id,hash,size,inline_offer) VALUES(?,?,?,?,?,?)", [
                            .text(offer.entryID.uuidString), .text(representation.type), .text(representation.blobID.uuidString),
                            .text(representation.sha256.hex), .integer(Int64(representation.byteCount)), representation.inlineBytes.map(SQLiteValue.blob) ?? .null,
                        ])
                    }
                }
                for representation in offer.representations {
                    if let bytes = cachedBytes[representation.type] { try saveBlob(representation, bytes: bytes) }
                }
                if existing != nil, let bytes = plainTextBytes {
                    try indexText(bytes, for: id)
                }
                if offer.representations.contains(where: { $0.type == "public.png" || $0.type == "public.tiff" }) {
                    pendingOCRDirty = true
                    cachedPendingOCREmpty = false
                }
                cachedKindCounts = nil
                cachedMissingBlobs = nil
                if try enforceSyncBufferLimit(excluding: id, now: now.uptimeMilliseconds) {
                    requiresReconcile = true
                }
                requiresReconcile = try trim(excluding: id, now: now.uptimeMilliseconds) || requiresReconcile
                guard let uuid = UUID(uuidString: id) else { throw HistoryError.invalidData }
                return uuid
            }
            // The DB commit is already durable. A later orphan cleanup failure
            // must not report a rolled-back admission or revoke its promise.
            do {
                if requiresReconcile {
                    try reconcileDeadlines()
                    try sweepFiles()
                }
                try finishWriteMaintenance()
                maintenanceFailure = nil
            } catch { maintenanceFailure = String(describing: error) }
            return historyID
        } catch {
            deadlines[offer.entryID] = oldDeadline
            try? sweepFiles()
            throw error
        }
    }

    // A display pair is not a new offer. Keep both immutable hashes for sync,
    // retention and in-flight reads. Only fold an unannotated plain-only row
    // into a fully available rich row with exactly the same UTF-8 payload.
    private func refreshTextPairs() throws {
        guard try db.scalar("SELECT total_changes()") != textPairsRevision else { return }
        textPairsRevision = nil
        cachedKindCounts = nil
        try db.execute("DELETE FROM text_pairs")
        try db.execute("""
            INSERT INTO text_pairs(plain_id,rich_id,last_used)
            SELECT plain_id,rich_id,used FROM (
                SELECT p.id AS plain_id, h.id AS rich_id, MAX(p.last_used,h.last_used) AS used,
                       ROW_NUMBER() OVER (PARTITION BY p.id ORDER BY h.last_used DESC,h.id) AS preference
                FROM representations fmt
                JOIN offers ro ON ro.id=fmt.offer_id
                JOIN history h ON h.id=ro.history_id
                JOIN representations rt ON rt.offer_id=ro.id AND rt.type='public.utf8-plain-text' AND rt.size>0
                JOIN representations pt ON pt.hash=rt.hash AND pt.size=rt.size AND pt.type=rt.type
                JOIN offers po ON po.id=pt.offer_id
                JOIN history p ON p.id=po.history_id
                WHERE fmt.type IN ('public.rtf','public.html') AND fmt.size>0
                  AND ro.rowid=(SELECT MAX(rowid) FROM offers WHERE history_id=h.id)
                  AND po.rowid=(SELECT MAX(rowid) FROM offers WHERE history_id=p.id)
                  AND NOT EXISTS (SELECT 1 FROM representations WHERE offer_id=po.id AND type<>pt.type)
                  AND NOT EXISTS (SELECT 1 FROM representations r LEFT JOIN blobs b ON b.hash=r.hash
                                  WHERE r.offer_id=ro.id AND (b.hash IS NULL OR r.type NOT IN ('public.utf8-plain-text','public.rtf','public.html')))
                  AND p.favorite=0 AND p.offline_favorite=0 AND p.title=''
                  AND NOT EXISTS (SELECT 1 FROM history_list_members WHERE history_id=p.id)
            ) WHERE preference=1
            """)
        textPairsRevision = try db.scalar("SELECT total_changes()")
    }

    // Re-read committed FTS rows on the store actor. A rolled-back edit just
    // causes a redundant refresh; a pending row always participates in search.
    private func invalidateShortSearch(_ rowid: Int64) {
        guard shortSearch.ready else { return }
        shortSearch.pending.insert(rowid)
        scheduleShortSearchIndex()
    }

    private func shortSearchCandidates(_ query: String) -> String? {
        guard let key = HistoryHanIndex.key(for: query) else { return nil }
        // Avoid reading the whole history at startup for users who never search in Han.
        if !shortSearch.ready || !shortSearch.pending.isEmpty { scheduleShortSearchIndex() }
        return shortSearch.candidates(for: key)
    }

    private func scheduleShortSearchIndex() {
        guard !indexingShortText else { return }
        indexingShortText = true
        Task.detached(priority: .utility) { [weak self] in
            while await self?.refreshShortSearchBatch() == true { await Task.yield() }
        }
    }

    private func refreshShortSearchBatch() -> Bool {
        if !db.isClosed, (try? shortSearch.refresh(db)) != nil, !shortSearch.pending.isEmpty { return true }
        indexingShortText = false
        return false
    }

    private func searchFilter(_ query: String, favoritesOnly: Bool, listID: String?,
                              kind: HistoryKind?) throws -> (join: String, whereClause: String, arguments: [SQLiteValue]) {
        guard query.utf8.count <= 4096 else { throw HistoryError.invalidData }
        try refreshTextPairs()
        var predicates = ["h.id NOT IN (SELECT plain_id FROM text_pairs)"]
        var arguments: [SQLiteValue] = []
        if favoritesOnly { predicates.append("h.favorite=1") }
        if let kind { predicates.append(Self.kindPredicate(kind)) }
        var membershipJoin = ""
        if let listID {
            let valid = try HistoryCollectionValidation.listID(listID, limits: limits.collections)
            guard try db.rows("SELECT id FROM history_lists WHERE id=?", [.text(valid)]).first != nil else { throw HistoryError.invalidData }
            membershipJoin = " JOIN history_list_members m ON m.history_id=h.id"
            predicates.append("m.list_id=?")
            arguments.append(.text(valid))
        }
        if !query.isEmpty {
            if query.unicodeScalars.count >= 3 && !query.contains("\0") {
                let phrase = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                predicates.append("h.rowid IN (SELECT rowid FROM history_fts WHERE history_fts MATCH ? UNION SELECT rowid FROM history_title_fts WHERE history_title_fts MATCH ? UNION SELECT rowid FROM history_ocr_fts WHERE history_ocr_fts MATCH ?)")
                arguments += [.text(phrase), .text(phrase), .text(phrase)]
            } else if let candidates = shortSearchCandidates(query) {
                predicates.append("""
                    h.rowid IN (SELECT value FROM json_each(?) AS candidate WHERE
                        history_contains((SELECT text FROM history_fts WHERE rowid=candidate.value), ?) OR
                        history_contains((SELECT title FROM history_title_fts WHERE rowid=candidate.value), ?) OR
                        history_contains((SELECT text FROM history_ocr_fts WHERE rowid=candidate.value), ?))
                    """)
                arguments.append(.text(candidates))
                arguments += Array(repeating: .text(query), count: 3)
            } else {
                predicates.append("h.rowid IN (SELECT rowid FROM history_fts WHERE history_contains(text, ?) UNION SELECT rowid FROM history_title_fts WHERE history_contains(title, ?) UNION SELECT rowid FROM history_ocr_fts WHERE history_contains(text, ?))")
                arguments += Array(repeating: .text(query), count: 3)
            }
        }
        let filter = " WHERE " + predicates.joined(separator: " AND ")
        return (membershipJoin, filter, arguments)
    }

    public func searchCount(_ query: String = "", favoritesOnly: Bool = false,
                            listID: String? = nil, kind: HistoryKind? = nil) throws -> Int {
        let clause = try searchFilter(query, favoritesOnly: favoritesOnly, listID: listID, kind: kind)
        return Int(try db.scalar("SELECT COUNT(*) FROM history h\(clause.join)\(clause.whereClause)", clause.arguments))
    }

    public func search(_ query: String = "", limit: Int = 100, offset: Int = 0,
                       favoritesOnly: Bool = false, listID: String? = nil,
                       kind: HistoryKind? = nil, manualOrder: Bool = false) throws -> [HistoryEntry] {
        guard (1...200).contains(limit), (0...200_000).contains(offset) else { throw HistoryError.invalidData }
        let clause = try searchFilter(query, favoritesOnly: favoritesOnly, listID: listID, kind: kind)
        let membershipJoin = clause.join
        let filter = clause.whereClause
        var arguments = clause.arguments
        // Preserve the recency index when there is nothing to fold.
        let paired = try db.scalar("SELECT EXISTS(SELECT 1 FROM text_pairs)") != 0
        let pairJoin = paired ? " LEFT JOIN text_pairs pair ON pair.rich_id=h.id" : ""
        let used = paired ? "COALESCE(pair.last_used,h.last_used)" : "h.last_used"
        var order = "display_used DESC,h.id"
        var position = ""
        var pageOrder = "page.display_used DESC,page.id"
        var orderJoin = ""
        if listID != nil {
            order = "m.position,h.id"
            position = ",m.position AS sort_position"
            pageOrder = "page.sort_position,page.id"
        } else if manualOrder, try db.scalar("SELECT EXISTS(SELECT 1 FROM history_display_order)") != 0 {
            orderJoin = Self.displayOrderJoin(used: used)
            position = ",COALESCE(d.slot_time,\(used)) AS slot_time,COALESCE(d.slot_id,h.id) AS slot_id"
            order = "slot_time DESC,slot_id,h.id"
            pageOrder = "page.slot_time DESC,page.slot_id,page.id"
        }
        arguments += [.integer(Int64(limit)), .integer(Int64(offset))]
        let ocrHitColumn = query.isEmpty ? "0 AS ocr_hit" : "CASE WHEN ocr.text IS NOT NULL AND history_contains(ocr.text, ?) THEN 1 ELSE 0 END AS ocr_hit"
        let outerArguments: [SQLiteValue] = query.isEmpty ? arguments : [.text(query)] + arguments
        let rows = try db.rows("""
            SELECT page.*,f.local AS finder_local,f.source AS finder_source,substr(ocr.text,1,120) AS ocr_preview,\(ocrHitColumn) FROM (
                SELECT h.*\(position),\(used) AS display_used
                FROM history h\(membershipJoin)\(pairJoin)\(orderJoin)
                \(filter) ORDER BY \(order) LIMIT ? OFFSET ?
            ) page LEFT JOIN history_ocr ocr ON ocr.history_id=page.id LEFT JOIN finder_history f ON f.history_id=page.id
            ORDER BY \(pageOrder)
            """, outerArguments)
        guard !rows.isEmpty else { return [] }
        let ids = try rows.map { row in
            guard let id = row["id"]?.text else { throw HistoryError.invalidData }
            return SQLiteValue.text(id)
        }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let metadata = try db.rows("""
            SELECT o.history_id,r.type,MAX(r.size) AS byte_count,MIN(b.hash IS NOT NULL) AS local,MAX(b.hash IS NOT NULL) AS any_local
            FROM offers o JOIN representations r ON r.offer_id=o.id LEFT JOIN blobs b ON b.hash=r.hash
            WHERE o.history_id IN (\(placeholders)) GROUP BY o.history_id,r.type ORDER BY r.type
            """, ids)
        let formats = Dictionary(grouping: metadata) { $0["history_id"]?.text ?? "" }
        let offerSources = try db.rows("""
            SELECT history_id,source FROM offers WHERE history_id IN (\(placeholders)) ORDER BY rowid DESC
            """, ids)
        var sourceFingerprints: [String: String] = [:]
        for offerRow in offerSources {
            guard let historyID = offerRow["history_id"]?.text, sourceFingerprints[historyID] == nil,
                  let sourceBytes = offerRow["source"]?.bytes, !sourceBytes.isEmpty else { continue }
            sourceFingerprints[historyID] = (try? DeviceID(spkiSHA256: Array(sourceBytes)).fingerprint)
                ?? sourceBytes.hex.uppercased()
        }
        let memberRows = try db.rows("""
            SELECT history_id,list_id FROM history_list_members WHERE history_id IN (\(placeholders)) ORDER BY list_id
            """, ids)
        let memberships = Dictionary(grouping: memberRows) { $0["history_id"]?.text ?? "" }
        return try rows.map { row in
            guard let text = row["id"]?.text, let id = UUID(uuidString: text) else { throw HistoryError.invalidData }
            let rawSourceApp = row["source_app_id"]?.text ?? ""
            let types = formats[text] ?? []
            let availability: HistoryAvailability = !types.contains(where: { $0["any_local"]?.int == 1 })
                ? .referenceOnly : types.allSatisfy { $0["local"]?.int == 1 } ? .local : .partial
            let textBytes = Int(types.first(where: { $0["type"]?.text == "public.utf8-plain-text" })?["byte_count"]?.int ?? 0)
            let imageBytes = Int((types.first(where: { $0["type"]?.text == "public.png" })
                ?? types.first(where: { $0["type"]?.text == "public.tiff" }))?["byte_count"]?.int ?? 0)
            let primaryBytes = imageBytes > 0
                ? imageBytes
                : (textBytes > 0 ? textBytes : Int(types.compactMap { $0["byte_count"]?.int }.max() ?? 0))
            let listIDs = (memberships[text] ?? []).compactMap { $0["list_id"]?.text }
            return HistoryEntry(id: id, preview: row["preview"]?.text ?? "", title: row["title"]?.text ?? "", favorite: row["favorite"]?.int == 1,
                                offlineFavorite: row["offline_favorite"]?.int == 1, availability: row["finder_local"]?.int == 1 ? .local : availability,
                                lastUsedMilliseconds: row["display_used"]?.int ?? 0,
                                formats: row["finder_local"]?.int != nil ? [FinderHistoryReference.format] : types.compactMap { $0["type"]?.text },
                                recognizedPreview: row["ocr_preview"]?.text,
                                sourceAppID: rawSourceApp.isEmpty ? nil : rawSourceApp,
                                sourceDeviceFingerprint: row["finder_source"]?.bytes.flatMap { try? DeviceID(spkiSHA256: Array($0)).fingerprint } ?? sourceFingerprints[text],
                                byteCount: primaryBytes,
                                textByteCount: textBytes,
                                listIDs: listIDs,
                                ocrMatched: row["ocr_hit"]?.int == 1)
        }
    }

    /// Backfills `source_app_id` for existing rows whose `source_app_id` is empty,
    /// keyed by `content_hash` (including `v1ref:...` reference keys).
    @discardableResult
    public func backfillSourceAppIDs(_ mapping: [String: String]) throws -> Int {
        guard !mapping.isEmpty else { return 0 }
        let missing = try db.rows("SELECT content_hash FROM history WHERE source_app_id=''")
            .compactMap { $0["content_hash"]?.text }
        var updates: [(hash: String, appID: String)] = []
        updates.reserveCapacity(missing.count)
        for hash in missing {
            guard let raw = mapping[hash] else { continue }
            let normalized = Self.normalizeSourceAppID(raw)
            if !normalized.isEmpty {
                updates.append((hash, normalized))
            }
        }
        guard !updates.isEmpty else { return 0 }
        try db.transaction {
            for item in updates {
                try db.execute(
                    "UPDATE history SET source_app_id=? WHERE content_hash=? AND source_app_id=''",
                    [.text(item.appID), .text(item.hash)]
                )
            }
        }
        return updates.count
    }

    static func normalizeSourceAppID(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return ""
        }
        if trimmed.utf8.count <= 256 { return trimmed }
        var result = ""
        var bytes = 0
        for character in trimmed {
            let count = String(character).utf8.count
            guard bytes + count <= 256 else { break }
            result.append(character)
            bytes += count
        }
        return result
    }

    public func recordFiles(_ reference: FinderHistoryReference, names: [String], sourceAppID: String? = nil) throws -> UUID {
        let now = try instant()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try encoder.encode(reference)
        guard !names.isEmpty, payload.count <= 1_048_576,
              names.allSatisfy({ !$0.isEmpty && !$0.contains("/") }) else { throw HistoryError.invalidData }
        let preview = String(names.joined(separator: "、").prefix(16_384))
        let hash = "files:" + Data(SHA256.hash(data: payload)).hex
        let local: Int64
        let source: Data?
        switch reference {
        case .local(let urls):
            guard urls.map(\.lastPathComponent) == names, urls.allSatisfy(\.isFileURL) else { throw HistoryError.invalidData }
            local = 1; source = nil
        case .remote(_, let fingerprint, let digest):
            guard fingerprint.count == 32, digest.count == 32 else { throw HistoryError.invalidData }
            local = 1; source = fingerprint
        }
        if let existing = try db.rows("SELECT id FROM history WHERE content_hash=?", [.text(hash)]).first?["id"]?.text,
           let id = UUID(uuidString: existing) {
            try db.execute("UPDATE history SET last_used=? WHERE id=?", [.integer(now.wallMilliseconds), .text(existing)])
            return id
        }
        let id = UUID()
        let trimmed = try db.transaction {
            let evicted = try ensurePhysicalHeadroom(additionalDatabaseBytes: payload.count + preview.utf8.count * 4 + 16384,
                                                     evicting: (nil, now.uptimeMilliseconds))
            let key = SQLiteValue.text(id.uuidString)
            try db.execute("INSERT INTO history(id,content_hash,last_used,preview,favorite,offline_favorite,source_app_id) VALUES(?,?,?,?,0,0,?)",
                           [key,.text(hash),.integer(now.wallMilliseconds),.text(preview),.text(sourceAppID ?? "")])
            let rowid = try db.scalar("SELECT last_insert_rowid()")
            try db.execute("INSERT INTO finder_history(history_id,reference,local,source) VALUES(?,?,?,?)", [key,.blob(payload),.integer(local),source.map(SQLiteValue.blob) ?? .null])
            if !preview.isEmpty {
                try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [.integer(rowid), key, .text(preview)])
                invalidateShortSearch(rowid)
            }
            cachedKindCounts = nil
            return try trim(excluding: id.uuidString, now: now.uptimeMilliseconds) || evicted
        }
        if trimmed { try reconcileDeadlines(); try sweepFiles() }
        try finishWriteMaintenance()
        return id
    }

    public func fileReference(_ id: UUID) throws -> FinderHistoryReference? {
        guard let bytes = try db.rows("SELECT reference FROM finder_history WHERE history_id=?", [.text(id.uuidString)]).first?["reference"]?.bytes else { return nil }
        return try JSONDecoder().decode(FinderHistoryReference.self, from: bytes)
    }

    /// Global counts for the clipboard sidebar. They intentionally do not
    /// depend on the current search or list filter, matching a library index
    /// rather than pretending the filtered page is the whole library.
    public func kindCounts() throws -> HistoryKindCounts {
        try refreshTextPairs()
        if let cachedKindCounts { return cachedKindCounts }
        let fileExpr = "EXISTS (SELECT 1 FROM finder_history f WHERE f.history_id=h.id)"
        let imageExpr = "EXISTS (SELECT 1 FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=h.id AND r.type IN ('public.png','public.tiff'))"
        let richExpr = "EXISTS (SELECT 1 FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=h.id AND r.type IN ('public.rtf','public.html'))"
        let linkExpr = "(ltrim(h.preview) LIKE 'http://%' OR ltrim(h.preview) LIKE 'https://%')"
        let row = try db.rows("""
            SELECT
                COUNT(*) AS total,
                SUM(CASE WHEN \(fileExpr) THEN 1 ELSE 0 END) AS files,
                SUM(CASE WHEN \(imageExpr) THEN 1 ELSE 0 END) AS images,
                SUM(CASE WHEN \(richExpr) THEN 1 ELSE 0 END) AS riches,
                SUM(CASE WHEN NOT \(fileExpr) AND NOT \(imageExpr) AND NOT \(richExpr) AND \(linkExpr) THEN 1 ELSE 0 END) AS links
            FROM history h WHERE h.id NOT IN (SELECT plain_id FROM text_pairs)
            """).first
        let total = Int(row?["total"]?.int ?? 0)
        let values: [HistoryKind: Int] = [
            .file: Int(row?["files"]?.int ?? 0),
            .image: Int(row?["images"]?.int ?? 0),
            .rich: Int(row?["riches"]?.int ?? 0),
            .link: Int(row?["links"]?.int ?? 0),
            .text: max(0, total - Int((row?["files"]?.int ?? 0) + (row?["images"]?.int ?? 0) + (row?["riches"]?.int ?? 0) + (row?["links"]?.int ?? 0))),
        ]
        let counts = HistoryKindCounts(total: total, values: values)
        cachedKindCounts = counts
        return counts
    }

    private static func kindPredicate(_ kind: HistoryKind) -> String {
        let image = "EXISTS (SELECT 1 FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=h.id AND r.type IN ('public.png','public.tiff'))"
        let rich = "EXISTS (SELECT 1 FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=h.id AND r.type IN ('public.rtf','public.html'))"
        let link = "(ltrim(h.preview) LIKE 'http://%' OR ltrim(h.preview) LIKE 'https://%')"
        switch kind {
        case .file: return "EXISTS (SELECT 1 FROM finder_history f WHERE f.history_id=h.id)"
        case .image: return image
        case .rich: return rich
        case .link: return "NOT \(kindPredicate(.file)) AND NOT \(image) AND NOT \(rich) AND \(link)"
        case .text: return "NOT \(kindPredicate(.file)) AND NOT \(image) AND NOT \(rich) AND NOT \(link)"
        }
    }

    /// Moves an existing history entry to the head of the recency queue when
    /// the user re-pastes or re-copies it. Guarantees strictly greater
    /// `last_used` than every other entry even within the same millisecond.
    public func markUsed(_ id: UUID) throws {
        try requireHistory(id)
        let now = try instant().wallMilliseconds
        try db.transaction {
            let currentMax = try db.scalar("SELECT COALESCE(MAX(last_used), 0) FROM history")
            let updated = max(now, currentMax + 1)
            try db.execute("UPDATE history SET last_used=? WHERE id=?", [.integer(updated), .text(id.uuidString)])
        }
    }

    /// Titles are user metadata, not content: changing one never mutates an
    /// Offer, Blob, content hash or the original text index.
    public func setTitle(_ id: UUID, title: String?) throws {
        try requireHistory(id)
        let now = try instant()
        let value = try HistoryCollectionValidation.title(title, limits: limits.collections)
        let old = try db.rows("SELECT title FROM history WHERE id=?", [.text(id.uuidString)]).first?["title"]?.text ?? ""
        let growth = HistoryDiskEstimate.titleGrowth(oldByteCount: old.utf8.count, newByteCount: value.utf8.count)
        if value.utf8.count > old.utf8.count {
            _ = try ensurePhysicalHeadroom(
                additionalDatabaseBytes: growth
            )
        } else {
            try refreshDatabasePageLimit()
        }
        try db.transaction {
            try db.execute("UPDATE history SET title=? WHERE id=?", [.text(value), .text(id.uuidString)])
            try replaceTitleFTS(for: id.uuidString, title: value)
            try recordSyncTitle(historyID: id.uuidString, title: value, now: now.wallMilliseconds)
        }
        bestEffortPostWriteMaintenance()
    }

    public func title(_ id: UUID) throws -> String? {
        try requireHistory(id)
        guard let title = try db.rows("SELECT title FROM history WHERE id=?", [.text(id.uuidString)]).first?["title"]?.text,
              !title.isEmpty else { return nil }
        return title
    }

    public func lists() throws -> [HistoryList] {
        try db.rows(
            "SELECT l.id,l.name,l.position,l.created_at,l.updated_at,(SELECT COUNT(*) FROM history_list_members m WHERE m.list_id=l.id) AS members FROM history_lists l ORDER BY l.position,l.id"
        ).map(historyList)
    }

    public func list(_ id: String) throws -> HistoryListContents {
        let listID = try HistoryCollectionValidation.listID(id, limits: limits.collections)
        guard let row = try db.rows(
            "SELECT l.id,l.name,l.position,l.created_at,l.updated_at,(SELECT COUNT(*) FROM history_list_members m WHERE m.list_id=l.id) AS members FROM history_lists l WHERE l.id=?",
            [.text(listID)]
        ).first else { throw HistoryError.missingEntry }
        let members = try db.rows(
            "SELECT m.history_id,m.position,h.title,h.preview FROM history_list_members m JOIN history h ON h.id=m.history_id WHERE m.list_id=? ORDER BY m.position,m.history_id",
            [.text(listID)]
        ).map { row in
            guard let text = row["history_id"]?.text, let historyID = UUID(uuidString: text) else {
                throw HistoryError.invalidData
            }
            return HistoryListMember(
                historyID: historyID, position: row["position"]?.int ?? 0,
                title: row["title"]?.text ?? "", preview: row["preview"]?.text ?? "",
                availability: try availability(text)
            )
        }
        return HistoryListContents(list: try historyList(row), members: members)
    }

    @discardableResult
    public func createList(name: String, position requested: Int64? = nil) throws -> HistoryList {
        let name = try HistoryCollectionValidation.listName(name, limits: limits.collections)
        let now = try instant()
        _ = try ensurePhysicalHeadroom(
            additionalDatabaseBytes: HistoryDiskEstimate.listGrowth(nameByteCount: name.utf8.count, members: 0)
        )
        let result = try db.transaction {
            let count = try db.scalar("SELECT COUNT(*) FROM history_lists")
            guard count < Int64(limits.collections.lists) else {
                throw HistoryError.protectedCapacity
            }
            // Migration preserves v1 positions, which can contain gaps or the
            // largest Int64. Normalize before an insertion can increment them.
            let ordered = try db.rows("SELECT id FROM history_lists ORDER BY position,id")
            for (index, row) in ordered.enumerated() {
                guard let id = row["id"]?.text else { throw HistoryError.invalidData }
                try db.execute("UPDATE history_lists SET position=? WHERE id=?", [.integer(Int64(index)), .text(id)])
            }
            let position: Int64
            if let requested {
                guard requested >= 0, requested <= count else { throw HistoryError.invalidData }
                position = requested
                try db.execute("UPDATE history_lists SET position=position+1 WHERE position>=?", [.integer(position)])
            } else {
                position = count
            }
            let id = UUID().uuidString
            try db.execute(
                "INSERT INTO history_lists(id,name,position,created_at,updated_at) VALUES(?,?,?,?,?)",
                [.text(id), .text(name), .integer(position), .integer(now.wallMilliseconds), .integer(now.wallMilliseconds)]
            )
            try recordSyncListUpsert(listID: id, name: name, position: position, createdAt: now.wallMilliseconds, now: now.wallMilliseconds)
            return HistoryList(
                id: id, name: name, position: position,
                createdAtMilliseconds: now.wallMilliseconds, updatedAtMilliseconds: now.wallMilliseconds,
                memberCount: 0
            )
        }
        bestEffortPostWriteMaintenance()
        return result
    }

    public func renameList(_ id: String, to name: String) throws {
        let listID = try HistoryCollectionValidation.listID(id, limits: limits.collections)
        let name = try HistoryCollectionValidation.listName(name, limits: limits.collections)
        let now = try instant()
        try requireList(listID)
        let old = try db.rows("SELECT name FROM history_lists WHERE id=?", [.text(listID)]).first?["name"]?.text ?? ""
        if name.utf8.count > old.utf8.count {
            let delta = name.utf8.count - old.utf8.count
            _ = try ensurePhysicalHeadroom(
                additionalDatabaseBytes: HistoryDiskEstimate.listGrowth(nameByteCount: delta, members: 0)
            )
        } else {
            try refreshDatabasePageLimit()
        }
        try db.transaction {
            try db.execute(
                "UPDATE history_lists SET name=?,updated_at=? WHERE id=?",
                [.text(name), .integer(now.wallMilliseconds), .text(listID)]
            )
            if let row = try db.rows("SELECT position,created_at FROM history_lists WHERE id=?", [.text(listID)]).first {
                try recordSyncListUpsert(
                    listID: listID,
                    name: name,
                    position: row["position"]?.int ?? 0,
                    createdAt: row["created_at"]?.int ?? now.wallMilliseconds,
                    now: now.wallMilliseconds
                )
            }
        }
        bestEffortPostWriteMaintenance()
    }

    public func deleteList(_ id: String) throws {
        let listID = try HistoryCollectionValidation.listID(id, limits: limits.collections)
        try requireList(listID)
        let now = try instant()
        try db.transaction {
            try recordSyncListDelete(listID: listID, now: now.wallMilliseconds)
            try db.execute("DELETE FROM history_list_members WHERE list_id=?", [.text(listID)])
            try db.execute("DELETE FROM history_lists WHERE id=?", [.text(listID)])
        }
        bestEffortPostWriteMaintenance()
    }

    public func reorderLists(_ ids: [String]) throws {
        let listIDs = try ids.map { try HistoryCollectionValidation.listID($0, limits: limits.collections) }
        guard Set(listIDs).count == listIDs.count else { throw HistoryError.invalidData }
        let now = try instant()
        try db.transaction {
            let existing = Set(try db.rows("SELECT id FROM history_lists").compactMap { $0["id"]?.text })
            guard existing == Set(listIDs) else { throw HistoryError.missingEntry }
            for (position, id) in listIDs.enumerated() {
                try db.execute("UPDATE history_lists SET position=? WHERE id=?", [.integer(Int64(position)), .text(id)])
                if let row = try db.rows("SELECT name,created_at FROM history_lists WHERE id=?", [.text(id)]).first,
                   let name = row["name"]?.text {
                    try recordSyncListUpsert(
                        listID: id,
                        name: name,
                        position: Int64(position),
                        createdAt: row["created_at"]?.int ?? now.wallMilliseconds,
                        now: now.wallMilliseconds
                    )
                }
            }
        }
        bestEffortPostWriteMaintenance()
    }

    public func addListMember(_ historyID: UUID, to listID: String, at requested: Int64? = nil) throws {
        let listID = try HistoryCollectionValidation.listID(listID, limits: limits.collections)
        try requireHistory(historyID)
        try requireList(listID)
        let now = try instant()
        _ = try ensurePhysicalHeadroom(
            additionalDatabaseBytes: HistoryDiskEstimate.listGrowth(nameByteCount: 0, members: 1)
        )
        try db.transaction {
            guard try db.scalar("SELECT COUNT(*) FROM history_list_members") < Int64(limits.collections.members),
                  try db.scalar("SELECT COUNT(*) FROM history_list_members WHERE list_id=?", [.text(listID)]) < Int64(limits.collections.members) else {
                throw HistoryError.protectedCapacity
            }
            guard try db.scalar(
                "SELECT COUNT(*) FROM history_list_members WHERE list_id=? AND history_id=?",
                [.text(listID), .text(historyID.uuidString)]
            ) == 0 else { throw HistoryError.immutableConflict }
            let count = try db.scalar("SELECT COUNT(*) FROM history_list_members WHERE list_id=?", [.text(listID)])
            let position = requested ?? count
            guard position >= 0, position <= count else { throw HistoryError.invalidData }
            try db.execute(
                "UPDATE history_list_members SET position=position+1 WHERE list_id=? AND position>=?",
                [.text(listID), .integer(position)]
            )
            try db.execute(
                "INSERT INTO history_list_members(list_id,history_id,position,added_at) VALUES(?,?,?,?)",
                [.text(listID), .text(historyID.uuidString), .integer(position), .integer(now.wallMilliseconds)]
            )
            try db.execute("UPDATE history_lists SET updated_at=? WHERE id=?", [.integer(now.wallMilliseconds), .text(listID)])
            try recordSyncMembership(historyID: historyID.uuidString, listID: listID, present: true, position: position, now: now.wallMilliseconds)
        }
        bestEffortPostWriteMaintenance()
    }

    public func removeListMember(_ historyID: UUID, from listID: String) throws {
        let listID = try HistoryCollectionValidation.listID(listID, limits: limits.collections)
        try requireList(listID)
        guard try db.scalar(
            "SELECT COUNT(*) FROM history_list_members WHERE list_id=? AND history_id=?",
            [.text(listID), .text(historyID.uuidString)]
        ) == 1 else { throw HistoryError.missingEntry }
        let now = try instant()
        try db.transaction {
            try recordSyncMembership(historyID: historyID.uuidString, listID: listID, present: false, position: 0, now: now.wallMilliseconds)
            try db.execute(
                "DELETE FROM history_list_members WHERE list_id=? AND history_id=?",
                [.text(listID), .text(historyID.uuidString)]
            )
            let ordered = try db.rows("SELECT history_id FROM history_list_members WHERE list_id=? ORDER BY position,history_id", [.text(listID)])
            for (index, row) in ordered.enumerated() {
                guard let id = row["history_id"]?.text else { throw HistoryError.invalidData }
                try db.execute("UPDATE history_list_members SET position=? WHERE list_id=? AND history_id=?",
                               [.integer(Int64(index)), .text(listID), .text(id)])
            }
            try db.execute("UPDATE history_lists SET updated_at=? WHERE id=?", [.integer(now.wallMilliseconds), .text(listID)])
        }
        bestEffortPostWriteMaintenance()
    }

    // A fresh copy (including a newer plain/rich pair) returns to chronological order.
    private static func displayOrderJoin(used: String) -> String {
        " LEFT JOIN history_display_order d ON d.history_id=h.id AND d.used=\(used)"
    }

    /// Rotate only the visible slots crossed by a drag. Filtered-out rows keep their
    /// positions and retention, cleanup and synchronization still use real timestamps.
    public func moveHistoryEntry(_ source: UUID, across visible: [UUID], listID: String?) throws {
        guard visible.count > 1, source == visible.first || source == visible.last,
              Set(visible).count == visible.count else { throw HistoryError.invalidData }
        var moved = visible
        if source == visible.first { moved.append(moved.removeFirst()) }
        else { moved.insert(moved.removeLast(), at: 0) }

        if let listID {
            let members = try db.rows("SELECT history_id FROM history_list_members WHERE list_id=? ORDER BY position,history_id",
                                      [.text(listID)]).compactMap { $0["history_id"]?.text.flatMap(UUID.init(uuidString:)) }
            let included = Set(visible)
            let indices = members.indices.filter { included.contains(members[$0]) }
            guard indices.map({ members[$0] }) == visible else { throw HistoryError.missingEntry }
            var updated = members
            for (index, id) in zip(indices, moved) { updated[index] = id }
            try reorderListMembers(listID, historyIDs: updated)
            return
        }

        try refreshTextPairs()
        let used = "COALESCE(pair.last_used,h.last_used)"
        try db.transaction {
            let slots = try db.rows("""
                SELECT h.id,\(used) AS used,COALESCE(d.slot_time,\(used)) AS slot_time,COALESCE(d.slot_id,h.id) AS slot_id
                FROM history h LEFT JOIN text_pairs pair ON pair.rich_id=h.id\(Self.displayOrderJoin(used: used))
                WHERE h.id IN (SELECT value FROM json_each(?)) AND h.id NOT IN (SELECT plain_id FROM text_pairs)
                ORDER BY slot_time DESC,slot_id,h.id
                """, [try Self.jsonText(visible.map(\.uuidString))])
            guard slots.compactMap({ $0["id"]?.text }) == visible.map(\.uuidString) else { throw HistoryError.missingEntry }
            let timestamps = Dictionary(uniqueKeysWithValues: zip(visible, slots))
            for (slot, id) in zip(slots, moved) {
                guard let time = timestamps[id]?["used"], let slotTime = slot["slot_time"], let tie = slot["slot_id"] else {
                    throw HistoryError.invalidData
                }
                try db.execute("INSERT OR REPLACE INTO history_display_order(history_id,used,slot_time,slot_id) VALUES(?,?,?,?)",
                               [.text(id.uuidString), time, slotTime, tie])
            }
        }
    }

    /// Replaces every member position in one transaction. The caller must pass
    /// exactly the current membership set; omissions never silently remove rows.
    public func reorderListMembers(_ listID: String, historyIDs: [UUID]) throws {
        let listID = try HistoryCollectionValidation.listID(listID, limits: limits.collections)
        try requireList(listID)
        let values = historyIDs.map(\.uuidString)
        guard Set(values).count == values.count else { throw HistoryError.invalidData }
        let now = try instant()
        try db.transaction {
            let existing = Set(try db.rows(
                "SELECT history_id FROM history_list_members WHERE list_id=?", [.text(listID)]
            ).compactMap { $0["history_id"]?.text })
            guard existing == Set(values) else { throw HistoryError.missingEntry }
            for (position, id) in values.enumerated() {
                try db.execute(
                    "UPDATE history_list_members SET position=? WHERE list_id=? AND history_id=?",
                    [.integer(Int64(position)), .text(listID), .text(id)]
                )
                try recordSyncMembership(historyID: id, listID: listID, present: true, position: Int64(position), now: now.wallMilliseconds)
            }
        }
        bestEffortPostWriteMaintenance()
    }

    public func recognizedText(_ id: UUID) throws -> HistoryRecognizedText? {
        try requireHistory(id)
        guard let row = try db.rows("SELECT image_hash,text,truncated FROM history_ocr WHERE history_id=?", [.text(id.uuidString)]).first,
              let hash = row["image_hash"]?.bytes, let text = row["text"]?.text else { return nil }
        return HistoryRecognizedText(imageSHA256: hash, text: text, truncated: row["truncated"]?.int == 1)
    }

    /// Returns newest local image history IDs that have not yet recorded OCR results
    /// (empty recognition results still write a `history_ocr` row and are not returned again).
    public func pendingOCRHistoryIDs(limit: Int = 32) throws -> [UUID] {
        guard (1...200).contains(limit) else { throw HistoryError.invalidData }
        if !pendingOCRDirty && cachedPendingOCREmpty {
            return []
        }
        let rows = try db.rows("""
            SELECT h.id FROM history h
            WHERE EXISTS (
                SELECT 1 FROM offers o
                JOIN representations r ON r.offer_id=o.id
                JOIN blobs b ON b.hash=r.hash
                WHERE o.history_id=h.id AND r.type IN ('public.png','public.tiff')
            )
            AND NOT EXISTS (
                SELECT 1 FROM history_ocr ocr WHERE ocr.history_id=h.id
            )
            ORDER BY h.last_used DESC, h.id
            LIMIT ?
            """, [.integer(Int64(limit))])
        let ids = rows.compactMap { $0["id"]?.text.flatMap(UUID.init(uuidString:)) }
        pendingOCRDirty = false
        cachedPendingOCREmpty = ids.isEmpty
        return ids
    }

    /// Local derived metadata only. Does not mutate an Offer, Blob or original
    /// text index. Image identity/local availability are rechecked on commit.
    public func recordRecognizedText(_ result: HistoryRecognizedText, for id: UUID) throws {
        try requireHistory(id)
        guard result.imageSHA256.count == 32, result.text.utf8.count <= HistoryRecognizedText.maximumUTF8Bytes else { throw HistoryError.invalidData }
        guard try db.scalar("SELECT COUNT(*) FROM representations r JOIN offers o ON o.id=r.offer_id JOIN blobs b ON b.hash=r.hash WHERE o.history_id=? AND r.hash=? AND r.type IN ('public.png','public.tiff')", [.text(id.uuidString), .text(result.imageSHA256.hex)]) > 0 else { throw HistoryError.referenceOnly }
        let oldTextBytes = try db.rows("SELECT text FROM history_ocr WHERE history_id=?", [.text(id.uuidString)])
            .first?["text"]?.text?.utf8.count ?? 0
        let growth = HistoryDiskEstimate.ocrGrowth(oldByteCount: oldTextBytes, newByteCount: result.text.utf8.count)
        if result.text.utf8.count > oldTextBytes {
            _ = try ensurePhysicalHeadroom(
                additionalDatabaseBytes: growth
            )
        } else {
            try refreshDatabasePageLimit()
        }
        try db.transaction {
            try db.execute("INSERT INTO history_ocr(history_id,image_hash,text,truncated) VALUES(?,?,?,?) ON CONFLICT(history_id) DO UPDATE SET image_hash=excluded.image_hash,text=excluded.text,truncated=excluded.truncated", [.text(id.uuidString), .blob(result.imageSHA256), .text(result.text), .integer(result.truncated ? 1 : 0)])
            if !limits.unlimitedBytes {
                guard try db.scalar("SELECT COALESCE(SUM(length(CAST(text AS BLOB))),0) FROM history_ocr") <= 32 * 1024 * 1024 else { throw HistoryError.derivedTextCapacity }
            }
            try replaceOCRFTS(for: id.uuidString, text: result.text)
        }
        pendingOCRDirty = true
        cachedPendingOCREmpty = false
        bestEffortPostWriteMaintenance()
    }

    public func favorite(_ id: UUID, mode: HistoryFavorite) throws {
        try requireHistory(id)
        let now = try instant()
        if mode == .offline {
            guard try availability(id.uuidString) == .local else { throw HistoryError.referenceOnly }
            _ = try prepare(id) // Verify actual bytes, not just cached metadata.
        }
        try refreshDatabasePageLimit()
        try db.transaction {
            try db.execute("UPDATE history SET favorite=?,offline_favorite=? WHERE id=?", [
                .integer(mode == .none ? 0 : 1), .integer(mode == .offline ? 1 : 0), .text(id.uuidString),
            ])
            try recordSyncFavorite(historyID: id.uuidString, favorite: mode != .none, now: now.wallMilliseconds)
        }
    }

    /// Persistent current-clipboard protection. The owner releases this when the
    /// system generation changes; restart must revalidate it, never silently drop it.
    public func protectCurrent(_ id: UUID) throws -> UUID {
        try requireHistory(id)
        guard try db.scalar("SELECT COUNT(*) FROM protections WHERE kind='current'") < 32 else { throw HistoryError.readerLimit }
        try refreshDatabasePageLimit()
        let token = UUID()
        try db.execute("INSERT INTO protections(token,history_id,kind) VALUES(?,?,'current')", [.text(token.uuidString), .text(id.uuidString)])
        return token
    }
    public func releaseProtection(_ token: UUID) throws { try db.execute("DELETE FROM protections WHERE token=? AND kind='current'", [.text(token.uuidString)]) }

    /// Revalidate durable clipboard pins after an application restart. The caller
    /// passes ONLY the entry from its own currently observed origin marker.
    public func reconcileCurrent(offerID: UUID?) throws -> UUID? {
        let historyID: String?
        if let offerID {
            historyID = try db.rows("SELECT history_id FROM offers WHERE id=?", [.text(offerID.uuidString)]).first?["history_id"]?.text
        } else { historyID = nil }
        try refreshDatabasePageLimit()
        return try db.transaction {
            var keep: UUID?
            for row in try db.rows("SELECT token,history_id FROM protections WHERE kind='current' ORDER BY token") {
                guard let token = row["token"]?.text, let id = UUID(uuidString: token) else { throw HistoryError.invalidData }
                if keep == nil, historyID != nil, row["history_id"]?.text == historyID { keep = id }
                else { try db.execute("DELETE FROM protections WHERE token=?", [.text(token)]) }
            }
            return keep
        }
    }

    public func beginOfferRead(_ offerID: UUID) throws -> UUID {
        let now = try instant()
        guard readers.count < 128 else { throw HistoryError.readerLimit }
        try refreshDatabasePageLimit()
        guard let row = try db.rows("SELECT history_id,withdrawn FROM offers WHERE id=?", [.text(offerID.uuidString)]).first,
              let historyID = row["history_id"]?.text else { throw HistoryError.missingEntry }
        guard row["withdrawn"]?.int == 0 else { throw HistoryError.cancelled }
        guard (deadlines[offerID] ?? 0) > now.uptimeMilliseconds else { throw HistoryError.expired }
        let token = UUID()
        try db.execute("INSERT INTO protections(token,history_id,kind) VALUES(?,?,'read')", [.text(token.uuidString), .text(historyID)])
        readers[token] = offerID
        return token
    }
    public func read(_ token: UUID, type: String) throws -> Data {
        guard let offerID = readers[token] else { throw HistoryError.cancelled }
        return try bytes(offerID, type: type)
    }
    public func endRead(_ token: UUID) throws {
        streamReaders.removeValue(forKey: token)?.close()
        try db.execute("DELETE FROM protections WHERE token=? AND kind='read'", [.text(token.uuidString)])
        readers.removeValue(forKey: token)
    }
    public func withdraw(_ offerID: UUID) throws {
        try refreshDatabasePageLimit()
        try db.transaction {
            try db.execute("UPDATE offers SET withdrawn=1 WHERE id=?", [.text(offerID.uuidString)])
            for token in readers.filter({ $0.value == offerID }).map(\.key) {
                try db.execute("DELETE FROM protections WHERE token=?", [.text(token.uuidString)])
            }
        }
        for token in streamReaders.filter({ readers[$0.key] == offerID }).map(\.key) { streamReaders.removeValue(forKey: token)?.close() }
        readers = readers.filter { $0.value != offerID }
        for token in streamWriters.filter({ $0.value.offerID == offerID }).map(\.key) { try cancelBlobWrite(token) }
        deadlines.removeValue(forKey: offerID)
    }

    /// Local history access remains valid after the remote Offer's retention. A
    /// network BlobPull must instead use an authorized beginOfferRead token.
    public func prepare(_ historyID: UUID) throws -> PreparedClipboard {
        guard let row = try db.rows("SELECT id FROM offers WHERE history_id=? ORDER BY id LIMIT 1", [.text(historyID.uuidString)]).first,
              let id = row["id"]?.text.flatMap(UUID.init(uuidString:)) else { throw HistoryError.missingEntry }
        let offer = try loadOffer(id)
        guard offer.representations.reduce(0, { $0 + $1.byteCount }) <= PreparedClipboard.maximumCacheBytes else { throw ClipboardError.cacheLimit }
        var cached: [String: Data] = [:]
        for item in offer.representations { cached[item.type] = try bytes(id, type: item.type) }
        return try PreparedClipboard(offer: offer, downloaded: cached)
    }

    /// Lightweight image locator for concurrent thumbnail decoding: avoids reading
    /// sibling clipboard formats, copying full images into memory, or recomputing
    /// full-file SHA-256 on every thumbnail request.
    public func imageSource(_ historyID: UUID) throws -> HistoryImageSource? {
        let rows = try db.rows("""
            SELECT r.type, b.hash, b.size, b.inline_data
            FROM offers o
            JOIN representations r ON r.offer_id = o.id
            JOIN blobs b ON b.hash = r.hash
            WHERE o.history_id = ? AND r.type IN ('public.png', 'public.tiff')
            ORDER BY CASE r.type WHEN 'public.png' THEN 0 ELSE 1 END, o.id
            LIMIT 1
            """, [.text(historyID.uuidString)])
        guard let row = rows.first, let hash = row["hash"]?.text, let size = row["size"]?.int else { return nil }
        if let inline = row["inline_data"]?.bytes {
            return .inline(data: inline, sha256: hash)
        }
        guard size > Self.inlineLimit, hash.count == 64, Data(hex: hash) != nil else { return nil }
        let url = blobDirectory.appendingPathComponent(hash)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return .file(url: url, sha256: hash, expectedSize: size)
    }

    /// Local history publication may outlive the remote retention promise. It
    /// fully verifies every representation before returning transient bytes.
    public func materialize(_ historyID: UUID) throws -> MaterializedClipboard {
        guard let row = try db.rows("SELECT id FROM offers WHERE history_id=? ORDER BY id LIMIT 1", [.text(historyID.uuidString)]).first,
              let id = row["id"]?.text.flatMap(UUID.init(uuidString:)) else { throw HistoryError.missingEntry }
        let offer = try loadOffer(id)
        guard offer.representations.reduce(0, { $0 + $1.byteCount }) <= MaterializedClipboard.maximumBytes else { throw ClipboardError.cacheLimit }
        var values: [String: Data] = [:]
        for item in offer.representations {
            try Task.checkCancellation()
            values[item.type] = try bytes(id, type: item.type, maximum: MaterializedClipboard.maximumBytes)
        }
        return try MaterializedClipboard(offer: offer, bytes: values)
    }

    /// Explicit local re-share creates a NEW immutable Offer/source identity,
    /// including when the selected history originally came from another peer.
    /// The returned ID is not whichever old alias prepare(historyID) selected.
    public func makeLocalShare(_ historyID: UUID, source: DeviceID, supportedTypes: Set<String>? = nil) throws -> ClipboardOffer {
        try requireHistory(historyID)
        guard try availability(historyID.uuidString) == .local,
              let row = try db.rows("SELECT id FROM offers WHERE history_id=? ORDER BY id LIMIT 1", [.text(historyID.uuidString)]).first,
              let originalID = row["id"]?.text.flatMap(UUID.init(uuidString:)) else { throw HistoryError.referenceOnly }
        let original = try loadOffer(originalID)
        let representations = try original.representations.map {
            try ClipboardRepresentation(type: $0.type, blobID: UUID(), byteCount: $0.byteCount, sha256: $0.sha256, inlineBytes: $0.inlineBytes)
        }
        let offer = try ClipboardOffer(entryID: UUID(), source: source, representations: representations, retentionMilliseconds: 600_000)
        let supported = representations.filter { supportedTypes?.contains($0.type) ?? true }
        guard !supported.isEmpty else { throw ClipboardError.unsupportedFormat }
        let projection = supported.count == representations.count ? offer : try ClipboardOffer(
            entryID: offer.entryID, source: offer.source, representations: supported, retentionMilliseconds: offer.retentionMilliseconds
        )
        _ = try store(PreparedClipboard(offer: offer))
        do {
            // A new local Offer grants a new retention window, but only after
            // every advertised representation has passed bounded full verification.
            // No complete payload or provider cache is allocated for re-sharing.
            for representation in projection.representations {
                let read = try beginBlobRead(offerID: offer.entryID, type: representation.type)
                try endRead(read.token)
            }
        } catch { try? withdraw(offer.entryID); throw error }
        return projection
    }

    public func remove(_ historyID: UUID, options: HistoryRemovalOptions = []) throws {
        let result = try remove([historyID], options: options)
        if result.missingIDs.contains(historyID) { throw HistoryError.missingEntry }
        if result.skippedProtectedIDs.contains(historyID) { throw HistoryError.protectedEntry }
    }

    /// Removes multiple history entries in a single transaction and maintenance pass.
    /// Entries skipped because of protection rules or missing IDs are reported in the result.
    @discardableResult
    public func remove(_ historyIDs: [UUID], options: HistoryRemovalOptions = []) throws -> HistoryRemovalResult {
        let now = try instant()
        guard !historyIDs.isEmpty else {
            return HistoryRemovalResult(removedIDs: [], skippedProtectedIDs: [], missingIDs: [])
        }
        var seen = Set<UUID>()
        let uniqueIDs = historyIDs.filter { seen.insert($0).inserted }
        var removedIDs: [UUID] = []
        var skippedProtectedIDs: [UUID] = []
        var missingIDs: [UUID] = []
        var removedOfferIDs = Set<UUID>()
        var affectedListIDs = Set<String>()
        var targets = uniqueIDs
        if options.contains(.includeFoldedText) {
            try refreshTextPairs()
            for id in uniqueIDs {
                guard let plain = try db.rows("SELECT plain_id FROM text_pairs WHERE rich_id=?", [.text(id.uuidString)]).first?["plain_id"]?.text,
                      let plainID = UUID(uuidString: plain),
                      try !isProtected(id.uuidString, now: now.uptimeMilliseconds, options: options),
                      seen.insert(plainID).inserted else { continue }
                targets.append(plainID)
            }
        }
        try db.transaction {
            for id in targets {
                let key = id.uuidString
                guard try db.scalar("SELECT COUNT(*) FROM history WHERE id=?", [.text(key)]) == 1 else {
                    missingIDs.append(id)
                    continue
                }
                if try isProtected(key, now: now.uptimeMilliseconds, options: options) {
                    skippedProtectedIDs.append(id)
                    continue
                }
                for row in try db.rows("SELECT id FROM offers WHERE history_id=?", [.text(key)]) {
                    if let offerID = row["id"]?.text.flatMap(UUID.init(uuidString:)) {
                        removedOfferIDs.insert(offerID)
                    }
                }
                for row in try db.rows("SELECT DISTINCT list_id FROM history_list_members WHERE history_id=?", [.text(key)]) {
                    if let listID = row["list_id"]?.text {
                        affectedListIDs.insert(listID)
                    }
                }
                try recordSyncEntryDeletion(historyID: key, now: now.wallMilliseconds)
                try delete(key)
                removedIDs.append(id)
            }
            for listID in affectedListIDs.sorted() {
                let ordered = try db.rows(
                    "SELECT history_id FROM history_list_members WHERE list_id=? ORDER BY position,history_id",
                    [.text(listID)]
                )
                for (index, row) in ordered.enumerated() {
                    guard let memberID = row["history_id"]?.text else { throw HistoryError.invalidData }
                    try db.execute(
                        "UPDATE history_list_members SET position=? WHERE list_id=? AND history_id=?",
                        [.integer(Int64(index)), .text(listID), .text(memberID)]
                    )
                }
                try db.execute(
                    "UPDATE history_lists SET updated_at=? WHERE id=?",
                    [.integer(now.wallMilliseconds), .text(listID)]
                )
            }
            if !removedIDs.isEmpty {
                try dropOrphanBlobs()
            }
        }

        if !removedIDs.isEmpty {
            if !removedOfferIDs.isEmpty {
                for token in streamReaders.filter({ readers[$0.key].map(removedOfferIDs.contains) == true }).map(\.key) {
                    streamReaders.removeValue(forKey: token)?.close()
                }
                readers = readers.filter { !removedOfferIDs.contains($0.value) }
                for token in streamWriters.filter({ removedOfferIDs.contains($0.value.offerID) }).map(\.key) {
                    streamWriters.removeValue(forKey: token)?.discard()
                }
                for offerID in removedOfferIDs {
                    deadlines.removeValue(forKey: offerID)
                }
            }
            try sweepFiles()
            try reconcileDeadlines()
            try checkpointDatabase(.truncate)
            try reclaimPages(maximumPages: 2048)
            invalidateDiskUsage()
        }

        return HistoryRemovalResult(
            removedIDs: removedIDs,
            skippedProtectedIDs: skippedProtectedIDs,
            missingIDs: missingIDs
        )
    }
    /// Bounded age-based maintenance; favorites, named lists, readers/writers,
    /// the current clipboard and unexpired offers always take precedence.
    @discardableResult
    public func pruneHistory(retentionDays: UInt32, limit: Int = 200) throws -> Int {
        guard retentionDays > 0, (1...1000).contains(limit) else { throw HistoryError.invalidData }
        let now = try instant()
        let duration = Int64(retentionDays) * 86_400_000
        let subtraction = now.wallMilliseconds.subtractingReportingOverflow(duration)
        let cutoff = subtraction.overflow ? Int64.min : subtraction.partialValue
        var removed = 0
        try db.transaction {
            try retireExpiredOffers(now: now.uptimeMilliseconds)
            for row in try db.rows("SELECT id FROM history WHERE last_used<? ORDER BY last_used,id", [.integer(cutoff)]) {
                try Task.checkCancellation()
                guard let id = row["id"]?.text else { throw HistoryError.invalidData }
                if try !isProtected(id, now: now.uptimeMilliseconds) {
                    try delete(id); removed += 1
                    if removed == limit { break }
                }
            }
            try dropOrphanBlobs()
        }
        try sweepFiles()
        try reconcileDeadlines()
        try checkpointDatabase(.truncate)
        try reclaimPages(maximumPages: 2048)
        invalidateDiskUsage()
        return removed
    }

    public struct RecentCleanupPreview: Sendable {
        public let count: Int
        fileprivate let store: ClipboardHistoryStore
        fileprivate let window: ClosedRange<Int64>
        fileprivate let protectedHistoryIDs: SQLiteValue
    }

    /// Freeze the period shown in the confirmation dialog. The current
    /// millisecond stays outside the window so a copy at that instant is safe.
    public func previewRecentHistory(days: UInt32) throws -> RecentCleanupPreview {
        guard days > 0 else { throw HistoryError.invalidData }
        let now = try instant()
        let window = (now.wallMilliseconds - Int64(days) * 86_400_000)...(now.wallMilliseconds - 1)
        let bindings = try recentCleanupBindings(in: window, offerTime: now.uptimeMilliseconds)
        let count = try countRecentHistory(bindings + [.text("[]")])
        // Keep temporary protections from the preview for this confirmation
        // even if the Offer alias is retired or a read or pin ends before it.
        let protected = try db.rows("""
            SELECT h.id FROM history h WHERE h.last_used BETWEEN ? AND ?
              AND (\(Self.recentCleanupActiveProtection))
            """, bindings).compactMap { $0["id"]?.text }
        return RecentCleanupPreview(count: count, store: self, window: window, protectedHistoryIDs: try Self.jsonText(protected))
    }

    /// Recheck current protections as well as honoring the ones from preview.
    @discardableResult
    public func clearRecentHistory(_ preview: RecentCleanupPreview) throws -> Int? {
        guard preview.store === self else { return nil }
        let now = try instant()
        guard now.wallMilliseconds > preview.window.upperBound else { return nil }
        let bindings = try recentCleanupBindings(in: preview.window, offerTime: now.uptimeMilliseconds) + [preview.protectedHistoryIDs]
        guard try countRecentHistory(bindings) <= preview.count else { return nil }
        return try clearRecentHistory(bindings, batchSize: 500)
    }

    private static let recentCleanupActiveProtection = """
        EXISTS (SELECT 1 FROM protections p WHERE p.history_id=h.id)
        OR EXISTS (SELECT 1 FROM offers o WHERE o.history_id=h.id AND o.withdrawn=0
                   AND upper(o.id) NOT IN (SELECT value FROM json_each(?)))
        """

    /// Favorites, custom titles, list members, protected entries and content
    /// with collection-sync metadata (including tombstones) are excluded.
    private static let recentCleanupCandidates = """
        FROM history h WHERE h.last_used BETWEEN ? AND ?
          AND h.favorite=0 AND h.offline_favorite=0 AND h.title=''
          AND NOT EXISTS (SELECT 1 FROM history_list_members m WHERE m.history_id=h.id)
          AND NOT EXISTS (SELECT 1 FROM history_entry_sync s WHERE s.content_hash=h.content_hash)
          AND NOT (\(recentCleanupActiveProtection))
          AND h.id NOT IN (SELECT value FROM json_each(?))
        """

    private func recentCleanupBindings(in window: ClosedRange<Int64>, offerTime: UInt64) throws -> [SQLiteValue] {
        // Deadlines are monotonic and in memory. Pass only known expired IDs,
        // leaving any unresolved deadline protected. A single JSON parameter
        // keeps the SQL statement stable for any number of expired aliases.
        let expiredOffers = deadlines.compactMap { id, deadline in deadline <= offerTime ? id.uuidString : nil }
        return [.integer(window.lowerBound), .integer(window.upperBound), try Self.jsonText(expiredOffers)]
    }

    private static func jsonText(_ values: [String]) throws -> SQLiteValue {
        .text(String(decoding: try JSONEncoder().encode(values), as: UTF8.self))
    }

    private func countRecentHistory(_ bindings: [SQLiteValue]) throws -> Int {
        Int(try db.scalar("SELECT COUNT(*) \(Self.recentCleanupCandidates)", bindings))
    }

    public func countRecentHistory(since cutoffMilliseconds: Int64) throws -> Int {
        let bindings = try recentCleanupBindings(in: cutoffMilliseconds...Int64.max, offerTime: instant().uptimeMilliseconds)
        return try countRecentHistory(bindings + [.text("[]")])
    }

    /// Deletes unprotected entries from a recent window in bounded transactions.
    /// Collection-sync tombstones are never removed here.
    @discardableResult
    public func clearRecentHistory(since cutoffMilliseconds: Int64, batchSize: Int = 500) throws -> Int {
        let bindings = try recentCleanupBindings(in: cutoffMilliseconds...Int64.max, offerTime: instant().uptimeMilliseconds)
        return try clearRecentHistory(bindings + [.text("[]")], batchSize: batchSize)
    }

    private func clearRecentHistory(_ bindings: [SQLiteValue], batchSize: Int) throws -> Int {
        guard batchSize > 0 else { throw HistoryError.invalidData }
        let parameters = bindings + [.integer(Int64(batchSize))]
        var removed = 0
        while true {
            let batchRemoved = try db.transaction {
                let rows = try db.rows(
                    "SELECT h.id \(Self.recentCleanupCandidates) ORDER BY h.last_used DESC,h.id LIMIT ?", parameters
                )
                // The filter excludes every entry with collection-sync state.
                // Select and delete in the same transaction so it stays true.
                for row in rows {
                    guard let id = row["id"]?.text else { throw HistoryError.invalidData }
                    try delete(id)
                }
                if !rows.isEmpty { try dropOrphanBlobs() }
                return rows.count
            }
            removed += batchRemoved
            if batchRemoved < batchSize { break }
        }
        guard removed > 0 else { return 0 }
        try sweepFiles()
        try reconcileDeadlines()
        try checkpointDatabase(.truncate)
        try reclaimPages(maximumPages: 4096)
        invalidateDiskUsage()
        return removed
    }

    public func updateLimits(_ newLimits: HistoryLimits) throws {
        let now = try instant()
        limits = newLimits
        invalidateDiskUsage()
        // Release or adjust SQLite max_page_count BEFORE running maintenance so
        // relaxing a tight budget to unlimited never fails with SQLITE_FULL.
        try refreshDatabasePageLimit()
        try db.transaction {
            try retireExpiredOffers(now: now.uptimeMilliseconds)
            _ = try enforceSyncBufferLimit(excluding: nil, now: now.uptimeMilliseconds)
            _ = try trim(excluding: nil, now: now.uptimeMilliseconds, maximumDeletes: 1000, requireUnderLimit: false)
            try dropOrphanBlobs()
        }
        try sweepFiles()
        try reconcileDeadlines()
        invalidateDiskUsage()
        try refreshDatabasePageLimit()
    }

    public func collect(maximumEntries: Int = 512) throws {
        guard (1...10_000).contains(maximumEntries) else { throw HistoryError.invalidData }
        let now = try instant()
        try expireBlobWrites(now: now.uptimeMilliseconds)
        try expireBlobReads(now: now.uptimeMilliseconds)
        try db.transaction {
            try retireExpiredOffers(now: now.uptimeMilliseconds)
            _ = try enforceSyncBufferLimit(excluding: nil, now: now.uptimeMilliseconds)
            try pruneExpiredAliases(now: now.uptimeMilliseconds)
            try dropOrphanBlobs()
            _ = try trim(
                excluding: nil, now: now.uptimeMilliseconds,
                maximumDeletes: maximumEntries, requireUnderLimit: false
            )
            try dropOrphanBlobs()
        }
        try sweepFiles()
        try reconcileDeadlines()
        try checkpointDatabase(.truncate)
        try reclaimPages(maximumPages: 4096)
        invalidateDiskUsage()
    }
    public func statistics() throws -> HistoryStatistics {
        // Statistics must remain readable when the Blob directory was removed
        // or replaced; the mutation paths still reject such a directory.
        let usage = (try? diskUsage(force: true)) ?? HistoryDiskUsage()
        return HistoryStatistics(
            entries: try searchCount(),
            offers: Int(try db.scalar("SELECT COUNT(*) FROM offers")),
            blobs: Int(try db.scalar("SELECT COUNT(*) FROM blobs")),
            localBytes: Int(try db.scalar("SELECT COALESCE(SUM(size),0) FROM blobs")),
            protectedReferences: Int(try db.scalar("SELECT COUNT(*) FROM protections")),
            physicalBytes: usage.totalBytes,
            walBytes: usage.walBytes,
            stagingBytes: usage.stagingBytes,
            diskBudgetBytes: limits.disk.totalBytes
        )
    }
    public func diagnostics() throws -> HistoryDiagnostics {
        HistoryDiagnostics(sqliteVersion: try db.rows("SELECT sqlite_version() AS version").first?["version"]?.text ?? "unknown",
                           journalMode: try db.rows("PRAGMA journal_mode").first?.values.first?.text ?? "unknown",
                           foreignKeysEnabled: try db.scalar("PRAGMA foreign_keys") == 1,
                           schemaVersion: Int(try db.scalar("PRAGMA user_version")))
    }

    public func close() throws {
        guard !db.isClosed else { return }
        for token in Array(streamWriters.keys) { try cancelBlobWrite(token) }
        for token in Array(streamReaders.keys) { try endRead(token) }
        defer { db.close(); directoryLease.release(); readers.removeAll(); deadlines.removeAll(); shortSearch = HistoryHanIndex() }
        let now = clock().uptimeMilliseconds
        if now >= lastUptime { _ = try? retireExpiredOffers(now: now) }
        try db.execute("DELETE FROM protections WHERE kind IN ('read','write')")
        try checkpointDatabase(.truncate)
        try reclaimPages(maximumPages: 512)
    }

    private func loadOffer(_ id: UUID) throws -> ClipboardOffer {
        guard let row = try db.rows("SELECT * FROM offers WHERE id=?", [.text(id.uuidString)]).first,
              let source = row["source"]?.bytes, let retention = row["retention"]?.int,
              retention > 0, retention <= 600_000 else { throw HistoryError.missingEntry }
        let representations = try db.rows("SELECT * FROM representations WHERE offer_id=? ORDER BY type", [.text(id.uuidString)]).map { row in
            guard let type = row["type"]?.text, let blob = row["blob_id"]?.text.flatMap(UUID.init(uuidString:)),
                  let hash = row["hash"]?.text.flatMap(Data.init(hex:)), let size = row["size"]?.int else { throw HistoryError.invalidData }
            return try ClipboardRepresentation(type: type, blobID: blob, byteCount: Int(size), sha256: hash, inlineBytes: row["inline_offer"]?.bytes)
        }
        return try ClipboardOffer(entryID: id, source: DeviceID(spkiSHA256: Array(source)), representations: representations,
                                  retentionMilliseconds: UInt64(retention))
    }

    /// Authorize via the owning announced Offer before calling this method.
    /// It performs bounded-memory complete hash verification BEFORE exposing a
    /// read token. The opened inode is retained, never reopened by remote path.
    public func beginBlobRead(offerID: UUID, type: String) throws -> HistoryBlobRead {
        let now = try instant()
        try expireBlobReads(now: now.uptimeMilliseconds)
        guard streamReaders.count < Self.maximumStreamReaders else { throw HistoryError.readerLimit }
        let token = try beginOfferRead(offerID)
        do {
            try Task.checkCancellation()
            let offer = try loadOffer(offerID)
            guard let metadata = offer.representations.first(where: { $0.type == type }),
                  let row = try db.rows("SELECT size,inline_data FROM blobs WHERE hash=?", [.text(metadata.sha256.hex)]).first,
                  row["size"]?.int == Int64(metadata.byteCount) else { throw HistoryError.missingBlob }
            let reader: HistoryBlobReader
            if let inline = row["inline_data"]?.bytes {
                guard inline.count <= Self.inlineLimit, inline.count == metadata.byteCount,
                      Data(SHA256.hash(data: inline)) == metadata.sha256 else { throw HistoryError.integrityFailure }
                reader = HistoryBlobReader(metadata: metadata, inline: inline, lastActivity: now.uptimeMilliseconds)
            } else {
                let path = blobDirectory.appendingPathComponent(metadata.sha256.hex)
                let descriptor = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard descriptor >= 0 else { throw HistoryError.missingBlob }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                do {
                    let signature = try BlobFileSignature(descriptor)
                    guard signature.size == metadata.byteCount else { throw HistoryError.integrityFailure }
                    var hasher = SHA256(), size = 0
                    while let chunk = try handle.read(upToCount: Self.maximumStreamChunkBytes), !chunk.isEmpty {
                        try Task.checkCancellation()
                        guard chunk.count <= metadata.byteCount - size else { throw HistoryError.integrityFailure }
                        hasher.update(data: chunk); size += chunk.count
                    }
                    guard size == metadata.byteCount, Data(hasher.finalize()) == metadata.sha256,
                          try BlobFileSignature(descriptor) == signature else { throw HistoryError.integrityFailure }
                    try handle.seek(toOffset: 0)
                    reader = HistoryBlobReader(metadata: metadata, handle: handle, signature: signature, lastActivity: now.uptimeMilliseconds)
                } catch { try? handle.close(); throw error }
            }
            streamReaders[token] = reader
            return HistoryBlobRead(token: token, byteCount: metadata.byteCount, sha256: metadata.sha256)
        } catch {
            try? endRead(token)
            if [.integrityFailure, .missingBlob].contains(error as? HistoryError ?? .cancelled),
               let metadata = try? loadOffer(offerID).representations.first(where: { $0.type == type }) {
                try? db.execute("DELETE FROM blobs WHERE hash=?", [.text(metadata.sha256.hex)])
            }
            throw error
        }
    }
    public func readBlobChunk(_ token: UUID, offset: Int, maximum: Int = 64 * 1024) throws -> Data {
        guard let reader = streamReaders[token], readers[token] != nil else { throw HistoryError.cancelled }
        do {
            let now = try instant()
            try Task.checkCancellation()
            guard now.uptimeMilliseconds - reader.lastActivity < Self.streamWriterIdleMilliseconds else { throw HistoryError.expired }
            guard offset == reader.offset, (1...Self.maximumStreamChunkBytes).contains(maximum) else { throw HistoryError.invalidOffset }
            let count = min(maximum, reader.metadata.byteCount - reader.offset)
            let bytes: Data
            if let handle = reader.handle, let signature = reader.signature {
                guard try BlobFileSignature(handle.fileDescriptor) == signature else { throw HistoryError.integrityFailure }
                bytes = try handle.read(upToCount: count) ?? Data()
                guard bytes.count == count, try BlobFileSignature(handle.fileDescriptor) == signature else { throw HistoryError.integrityFailure }
            } else if let inline = reader.inline { bytes = inline.subdata(in: offset..<(offset + count)) }
            else { throw HistoryError.cancelled }
            reader.offset += bytes.count; reader.lastActivity = now.uptimeMilliseconds
            return bytes
        } catch {
            try? endRead(token)
            if error as? HistoryError == .integrityFailure { try? db.execute("DELETE FROM blobs WHERE hash=?", [.text(reader.metadata.sha256.hex)]) }
            throw error
        }
    }
    public func expireBlobReads() throws { try expireBlobReads(now: instant().uptimeMilliseconds) }
    private func expireBlobReads(now: UInt64) throws {
        for token in streamReaders.filter({ now - $0.value.lastActivity >= Self.streamWriterIdleMilliseconds }).map(\.key) { try endRead(token) }
    }

    /// Disk-backed receive admission for an already stored immutable Offer.
    /// The network owner must separately authorize its session/peer/object. This
    /// token is local-only and never obtained by knowing a wire Blob UUID.
    public func beginBlobWrite(offerID: UUID, type: String) throws -> UUID {
        let now = try instant()
        try expireBlobWrites(now: now.uptimeMilliseconds)
        try Task.checkCancellation()
        guard streamWriters.count < Self.maximumStreamWriters else { throw HistoryError.writerLimit }
        guard let row = try db.rows("SELECT o.history_id,o.withdrawn FROM offers o WHERE o.id=?", [.text(offerID.uuidString)]).first,
              row["withdrawn"]?.int == 0, let historyID = row["history_id"]?.text else { throw HistoryError.cancelled }
        let offer = try loadOffer(offerID)
        guard let metadata = offer.representations.first(where: { $0.type == type }) else { throw HistoryError.missingBlob }
        let reserved = streamWriters.values.reduce(0) { HistoryDiskMath.add($0, $1.remainingPayloadReservation) }
        guard limits.unlimitedBytes || (metadata.byteCount <= limits.bytes && reserved <= limits.bytes - metadata.byteCount) else { throw HistoryError.protectedCapacity }
        guard !streamWriters.values.contains(where: { $0.offerID == offerID && $0.metadata.type == type }) else { throw HistoryError.writerLimit }
        let derived = metadata.type == "public.utf8-plain-text"
            ? HistoryDiskEstimate.indexBytes(forUTF8Count: metadata.byteCount)
            : 0
        _ = try ensurePhysicalHeadroom(
            additionalExternalBytes: metadata.byteCount,
            additionalDatabaseBytes: derived
        )
        let token = UUID(), temporary = blobDirectory.appendingPathComponent(".\(UUID()).stream")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let writer = HistoryBlobWriter(
            offerID: offerID, metadata: metadata, temporary: temporary, descriptor: fd,
            lastActivity: now.uptimeMilliseconds, payloadReservation: metadata.byteCount
        )
        do {
            try db.execute("INSERT INTO protections(token,history_id,kind) VALUES(?,?,'write')", [.text(token.uuidString), .text(historyID)])
            streamWriters[token] = writer
            invalidateDiskUsage()
        } catch { writer.discard(); throw error }
        return token
    }
    /// Every chunk is copied/written/hashed before returning. Never buffers a
    /// complete representation; contiguous offset, <=64KiB per invocation.
    public func appendBlobWrite(_ token: UUID, offset: Int, bytes: Data) throws {
        guard let writer = streamWriters[token] else { throw HistoryError.cancelled }
        do {
            let now = try instant()
            guard now.uptimeMilliseconds - writer.lastActivity < Self.streamWriterIdleMilliseconds else { throw HistoryError.expired }
            try Task.checkCancellation()
            guard offset == writer.received else { throw HistoryError.invalidOffset }
            guard !bytes.isEmpty, bytes.count <= Self.maximumStreamChunkBytes, bytes.count <= writer.metadata.byteCount - writer.received else { throw HistoryError.invalidData }
            try writer.handle.write(contentsOf: bytes)
            writer.hasher.update(data: bytes); writer.received += bytes.count; writer.lastActivity = now.uptimeMilliseconds
            writer.remainingPayloadReservation = max(0, writer.remainingPayloadReservation - bytes.count)
            invalidateDiskUsage()
            if writer.metadata.type == "public.utf8-plain-text", writer.textPrefix.count < HistoryDiskEstimate.maximumIndexedTextBytes {
                writer.textPrefix.append(bytes.prefix(HistoryDiskEstimate.maximumIndexedTextBytes - writer.textPrefix.count))
            }
        } catch { try? cancelBlobWrite(token); throw error }
    }
    /// Full length/hash, fsync file, atomic rename, fsync directory, then DB
    /// availability commit. A failed or incomplete download is never published.
    public func finishBlobWrite(_ token: UUID) throws {
        guard let writer = streamWriters[token] else { throw HistoryError.cancelled }
        do {
            try Task.checkCancellation()
            guard writer.received == writer.metadata.byteCount,
                  Data(writer.hasher.finalize()) == writer.metadata.sha256 else { throw HistoryError.integrityFailure }
            let now = try instant()
            guard now.uptimeMilliseconds - writer.lastActivity < Self.streamWriterIdleMilliseconds else { throw HistoryError.expired }
            guard let row = try db.rows("SELECT history_id,withdrawn FROM offers WHERE id=?", [.text(writer.offerID.uuidString)]).first,
                  row["withdrawn"]?.int == 0, let historyID = row["history_id"]?.text else { throw HistoryError.cancelled }
            var databaseGrowth = writer.metadata.type == "public.utf8-plain-text"
                ? HistoryDiskEstimate.indexBytes(forUTF8Count: writer.textPrefix.count)
                : 0
            if writer.received <= Self.inlineLimit {
                databaseGrowth = HistoryDiskMath.add(databaseGrowth, HistoryDiskEstimate.inlineBytes(writer.received))
            }
            let usage = try diskUsage()
            try writer.handle.synchronize(); try writer.handle.close()
            var inline: Data?
            if writer.received <= Self.inlineLimit { inline = try Data(contentsOf: writer.temporary) }
            else {
                let target = blobDirectory.appendingPathComponent(writer.metadata.sha256.hex)
                guard rename(writer.temporary.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let fd = open(blobDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else { throw HistoryError.unsafeDirectory }
                defer { Darwin.close(fd) }
                guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            try db.transaction {
                _ = try ensurePhysicalHeadroom(additionalDatabaseBytes: databaseGrowth, usage: usage,
                                               evicting: (historyID, now.uptimeMilliseconds))
                try db.execute("INSERT INTO blobs(hash,size,inline_data) VALUES(?,?,?) ON CONFLICT(hash) DO UPDATE SET size=excluded.size,inline_data=excluded.inline_data", [
                    .text(writer.metadata.sha256.hex), .integer(Int64(writer.received)), inline.map(SQLiteValue.blob) ?? .null,
                ])
                if writer.metadata.type == "public.utf8-plain-text" {
                    // Bounded derived index. Invalid/truncated UTF-8 is rendered
                    // with replacement here; original Blob bytes stay unchanged.
                    try indexText(writer.textPrefix, for: historyID)
                }
                _ = try trim(excluding: historyID, now: now.uptimeMilliseconds)
                try db.execute("DELETE FROM protections WHERE token=? AND kind='write'", [.text(token.uuidString)])
            }
            streamWriters.removeValue(forKey: token); writer.discard()
            invalidateDiskUsage()
            // A committed Blob stays committed if optional GC fails later.
            do {
                try reconcileDeadlines(); try sweepFiles()
                try finishWriteMaintenance()
                maintenanceFailure = nil
            }
            catch { maintenanceFailure = String(describing: error) }
        } catch {
            try? cancelBlobWrite(token)
            try? sweepFiles()
            throw error
        }
    }
    public func expireBlobWrites() throws { try expireBlobWrites(now: instant().uptimeMilliseconds) }
    private func expireBlobWrites(now: UInt64) throws {
        for token in streamWriters.filter({ now - $0.value.lastActivity >= Self.streamWriterIdleMilliseconds }).map(\.key) { try cancelBlobWrite(token) }
    }
    public func cancelBlobWrite(_ token: UUID) throws {
        guard let writer = streamWriters.removeValue(forKey: token) else { return }
        writer.discard()
        invalidateDiskUsage()
        try db.execute("DELETE FROM protections WHERE token=? AND kind='write'", [.text(token.uuidString)])
        try? sweepFiles()
    }

    private func bytes(_ offerID: UUID, type: String, maximum: Int = PreparedClipboard.maximumCacheBytes) throws -> Data {
        guard let row = try db.rows("SELECT r.hash,r.size,b.inline_data FROM representations r LEFT JOIN blobs b ON b.hash=r.hash WHERE r.offer_id=? AND r.type=?",
                                    [.text(offerID.uuidString), .text(type)]).first,
              let hash = row["hash"]?.text, let size = row["size"]?.int else { throw HistoryError.missingEntry }
        guard size >= 0, size <= maximum else { throw HistoryError.invalidData }
        let data: Data
        if let inline = row["inline_data"]?.bytes { data = inline }
        else {
            guard size > Self.inlineLimit, hash.count == 64, Data(hex: hash) != nil else { throw HistoryError.missingBlob }
            let url = blobDirectory.appendingPathComponent(hash)
            guard FileManager.default.fileExists(atPath: url.path) else {
                try db.execute("DELETE FROM blobs WHERE hash=?", [.text(hash)])
                throw HistoryError.missingBlob
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular, (attributes[.size] as? NSNumber)?.int64Value == size else {
                try db.execute("DELETE FROM blobs WHERE hash=?", [.text(hash)])
                throw HistoryError.integrityFailure
            }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw HistoryError.missingBlob }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            let signature = try BlobFileSignature(fd)
            guard signature.size == size else { throw HistoryError.integrityFailure }
            var contents = Data(); contents.reserveCapacity(Int(size))
            while let chunk = try handle.read(upToCount: Self.maximumStreamChunkBytes), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= Int(size) - contents.count else { throw HistoryError.integrityFailure }
                contents.append(chunk)
            }
            guard try BlobFileSignature(fd) == signature else { throw HistoryError.integrityFailure }
            data = contents
        }
        guard data.count == size, SHA256.hash(data: data).hex == hash else {
            try db.execute("DELETE FROM blobs WHERE hash=?", [.text(hash)])
            throw HistoryError.integrityFailure
        }
        return data
    }

    func saveBlob(_ metadata: ClipboardRepresentation, bytes: Data) throws {
        guard bytes.count == metadata.byteCount, Data(SHA256.hash(data: bytes)) == metadata.sha256 else { throw HistoryError.integrityFailure }
        let hash = metadata.sha256.hex
        if bytes.count > Self.inlineLimit {
            let temporary = blobDirectory.appendingPathComponent(".\(UUID()).tmp")
            let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
            try bytes.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < bytes.count {
                    try Task.checkCancellation()
                    let remaining = bytes.count - written
                    let step = min(remaining, Self.maximumStreamChunkBytes)
                    let n = Darwin.write(fd, base.advanced(by: written), step)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    guard n > 0 else { throw POSIXError(.EIO) }
                    written += n
                }
            }
            try handle.synchronize()
            try handle.close()
            let target = blobDirectory.appendingPathComponent(hash)
            guard rename(temporary.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let directoryFD = open(blobDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { Darwin.close(directoryFD) }
            guard fsync(directoryFD) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try db.execute("INSERT INTO blobs(hash,size,inline_data) VALUES(?,?,?) ON CONFLICT(hash) DO UPDATE SET size=excluded.size,inline_data=excluded.inline_data", [
            .text(hash), .integer(Int64(bytes.count)), bytes.count <= Self.inlineLimit ? .blob(bytes) : .null,
        ])
        invalidateDiskUsage()
    }

    private func availability(_ historyID: String) throws -> HistoryAvailability {
        let counts = try db.rows("SELECT COUNT(*) AS total,SUM(CASE WHEN b.hash IS NOT NULL THEN 1 ELSE 0 END) AS local FROM (SELECT DISTINCT hash FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=?) x LEFT JOIN blobs b ON b.hash=x.hash", [.text(historyID)]).first
        let total = counts?["total"]?.int ?? 0
        let local = counts?["local"]?.int ?? 0
        return local == 0 ? .referenceOnly : local == total ? .local : .partial
    }
    private func isProtected(_ id: String, now: UInt64, options: HistoryRemovalOptions = []) throws -> Bool {
        if !options.contains(.includeProtectedCollections) {
            if try db.scalar("SELECT favorite FROM history WHERE id=?", [.text(id)]) == 1 { return true }
            if try db.scalar("SELECT COUNT(*) FROM history_list_members WHERE history_id=?", [.text(id)]) > 0 { return true }
            if try db.scalar("SELECT COUNT(*) FROM history WHERE id=? AND title<>''", [.text(id)]) > 0 { return true }
        }
        if !options.contains(.releaseCurrentPin) {
            if try db.scalar("SELECT COUNT(*) FROM protections WHERE history_id=? AND kind='current'", [.text(id)]) > 0 { return true }
        }
        if !options.contains(.withdrawActiveOffers) {
            if try db.scalar("SELECT COUNT(*) FROM protections WHERE history_id=? AND kind!='current'", [.text(id)]) > 0 { return true }
            let hasLiveOffer = try db.rows("SELECT id FROM offers WHERE history_id=? AND withdrawn=0", [.text(id)]).contains { row in
                guard let offer = row["id"]?.text.flatMap(UUID.init(uuidString:)) else { return true }
                return (deadlines[offer] ?? UInt64.max) > now
            }
            if hasLiveOffer { return true }
        }
        return false
    }
    /// Delete only unprotected history, oldest first. Protected IDs are
    /// collected once, so trimming one victim does not rescan every row and
    /// run three protection queries per candidate.
    private func trim(
        excluding incoming: String?,
        now: UInt64,
        maximumDeletes: Int = .max,
        requireUnderLimit: Bool = true
    ) throws -> Bool {
        var changed = try retireExpiredOffers(now: now)
        var entries = try db.scalar("SELECT COUNT(*) FROM history")
        var payload = try db.scalar("SELECT COALESCE(SUM(size),0) FROM blobs")
        func overLimit() -> Bool {
            (!limits.unlimitedEntries && entries > limits.entries)
                || (!limits.unlimitedBytes && payload > limits.bytes)
        }
        guard overLimit() else { return changed }
        let candidates = try trimCandidates(excluding: incoming, now: now)
        for id in candidates.prefix(maximumDeletes) {
            guard overLimit() else { break }
            let released = try evict(id)
            changed = true
            entries -= 1
            payload -= Int64(released.payload)
        }
        if requireUnderLimit, overLimit() {
            throw HistoryError.protectedCapacity
        }
        return changed
    }

    private func evict(_ id: String) throws -> (payload: Int, external: Int) {
        let blobs = try db.rows("""
            SELECT DISTINCT b.hash,b.size,b.inline_data IS NULL AS external
            FROM offers o JOIN representations r ON r.offer_id=o.id JOIN blobs b ON b.hash=r.hash
            WHERE o.history_id=?
            """, [.text(id)])
        try delete(id)
        var payload = 0, external = 0
        for blob in blobs {
            guard let hash = blob["hash"]?.text, let size = blob["size"]?.int else { throw HistoryError.invalidData }
            let argument = [SQLiteValue.text(hash)]
            guard try db.scalar("SELECT EXISTS(SELECT 1 FROM representations WHERE hash=?)", argument) == 0 else { continue }
            try db.execute("DELETE FROM blobs WHERE hash=?", argument)
            payload += Int(size)
            if blob["external"]?.int == 1 { external += Int(size) }
        }
        return (payload, external)
    }

    func historyRowID(for id: String) throws -> Int64? {
        try db.rows("SELECT rowid FROM history WHERE id=?", [.text(id)]).first?["rowid"]?.int
    }

    func replaceHistoryFTS(for id: String, text: String) throws {
        guard let rowid = try historyRowID(for: id) else { return }
        invalidateShortSearch(rowid)
        try db.execute("DELETE FROM history_fts WHERE rowid=?", [.integer(rowid)])
        if !text.isEmpty {
            try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [.integer(rowid), .text(id), .text(text)])
        }
    }

    func replaceTitleFTS(for id: String, title: String) throws {
        guard let rowid = try historyRowID(for: id) else { return }
        invalidateShortSearch(rowid)
        try db.execute("DELETE FROM history_title_fts WHERE rowid=?", [.integer(rowid)])
        if !title.isEmpty {
            try db.execute("INSERT INTO history_title_fts(rowid,id,title) VALUES(?,?,?)", [.integer(rowid), .text(id), .text(title)])
        }
    }

    func replaceOCRFTS(for id: String, text: String) throws {
        guard let rowid = try historyRowID(for: id) else { return }
        invalidateShortSearch(rowid)
        try db.execute("DELETE FROM history_ocr_fts WHERE rowid=?", [.integer(rowid)])
        if !text.isEmpty {
            try db.execute("INSERT INTO history_ocr_fts(rowid,id,text) VALUES(?,?,?)", [.integer(rowid), .text(id), .text(text)])
        }
    }

    func indexText(_ bytes: Data, for id: String) throws {
        let text = String(decoding: bytes.prefix(HistoryDiskEstimate.maximumIndexedTextBytes), as: UTF8.self)
        try db.execute("UPDATE history SET preview=? WHERE id=?", [.text(String(text.prefix(16_384))), .text(id)])
        try replaceHistoryFTS(for: id, text: text)
        cachedKindCounts = nil
    }

    private func trimCandidates(excluding incoming: String?, now: UInt64) throws -> [String] {
        var protected = Set<String>()
        for row in try db.rows("SELECT id FROM history WHERE favorite=1") {
            if let id = row["id"]?.text { protected.insert(id) }
        }
        for row in try db.rows("SELECT DISTINCT history_id FROM protections") {
            if let id = row["history_id"]?.text { protected.insert(id) }
        }
        for row in try db.rows("SELECT DISTINCT history_id FROM history_list_members") {
            if let id = row["history_id"]?.text { protected.insert(id) }
        }
        for row in try db.rows("SELECT id,history_id FROM offers WHERE withdrawn=0") {
            guard let historyID = row["history_id"]?.text else { continue }
            guard let offerID = row["id"]?.text.flatMap(UUID.init(uuidString:)) else {
                protected.insert(historyID)
                continue
            }
            if (deadlines[offerID] ?? UInt64.max) > now { protected.insert(historyID) }
        }
        return try db.rows("SELECT id FROM history ORDER BY last_used,id").compactMap { row in
            guard let id = row["id"]?.text, id != incoming, !protected.contains(id) else { return nil }
            return id
        }
    }
    private var activeOfferIDs: Set<UUID> {
        var active = Set(readers.values)
        for writer in streamWriters.values { active.insert(writer.offerID) }
        return active
    }

    @discardableResult
    private func retireExpiredOffers(now: UInt64) throws -> Bool {
        let active = activeOfferIDs
        var retired = false
        for row in try db.rows("SELECT id FROM offers WHERE withdrawn=0") {
            guard let text = row["id"]?.text, let offerID = UUID(uuidString: text),
                  !active.contains(offerID), (deadlines[offerID] ?? UInt64.max) <= now else { continue }
            try db.execute("UPDATE offers SET withdrawn=1 WHERE id=?", [.text(text)])
            retired = true
        }
        return retired
    }

    @discardableResult
    private func enforceSyncBufferLimit(excluding incoming: String?, now: UInt64) throws -> Bool {
        if limits.unlimitedSyncBuffer { return false }
        return try Self.enforceSyncBufferLimit(
            db: db, limitBytes: limits.syncBufferBytes, deadlines: deadlines,
            activeOfferIDs: activeOfferIDs, excludingHistoryID: incoming, now: now
        )
    }

    /// Keeps unexpired auto-sync offer protection within `limitBytes` (newest first).
    /// Older offers beyond the ring are marked withdrawn so their history entries
    /// become eligible for normal capacity eviction without deleting them immediately.
    @discardableResult
    private static func enforceSyncBufferLimit(
        db: HistorySQLite,
        limitBytes: Int,
        deadlines: [UUID: UInt64],
        activeOfferIDs: Set<UUID>,
        excludingHistoryID: String?,
        now: UInt64
    ) throws -> Bool {
        let rows = try db.rows("""
            SELECT o.id AS offer_id, o.history_id AS history_id, b.hash AS blob_hash, b.size AS blob_size
            FROM offers o
            JOIN history h ON h.id = o.history_id
            LEFT JOIN representations r ON r.offer_id = o.id
            LEFT JOIN blobs b ON b.hash = r.hash
            WHERE o.withdrawn = 0
            ORDER BY h.last_used DESC, o.id DESC
            """)
        struct OfferEntry {
            let id: UUID
            let text: String
            let historyID: String
            var blobs: [(hash: String, size: Int)]
        }
        var ordered: [OfferEntry] = []
        var indexByOffer: [String: Int] = [:]
        for row in rows {
            guard let offerText = row["offer_id"]?.text,
                  let offerID = UUID(uuidString: offerText),
                  let historyID = row["history_id"]?.text else { continue }
            guard (deadlines[offerID] ?? UInt64.max) > now else { continue }
            let idx: Int
            if let existing = indexByOffer[offerText] {
                idx = existing
            } else {
                idx = ordered.count
                indexByOffer[offerText] = idx
                ordered.append(OfferEntry(id: offerID, text: offerText, historyID: historyID, blobs: []))
            }
            if let hash = row["blob_hash"]?.text, let size = row["blob_size"]?.int, size > 0 {
                ordered[idx].blobs.append((hash, Int(size)))
            }
        }
        var keptBlobs: Set<String> = []
        var totalBytes = 0
        var changed = false
        for entry in ordered {
            let mustKeep = entry.historyID == excludingHistoryID || activeOfferIDs.contains(entry.id)
            var addedBytes = 0
            var newHashes: [String] = []
            for blob in entry.blobs where !keptBlobs.contains(blob.hash) {
                if !newHashes.contains(blob.hash) {
                    newHashes.append(blob.hash)
                    addedBytes += blob.size
                }
            }
            if mustKeep || totalBytes + addedBytes <= limitBytes {
                for hash in newHashes { keptBlobs.insert(hash) }
                totalBytes += addedBytes
            } else {
                try db.execute("UPDATE offers SET withdrawn=1 WHERE id=?", [.text(entry.text)])
                changed = true
            }
        }
        return changed
    }

    private func pruneExpiredAliases(now: UInt64) throws {
        let histories = try db.rows("SELECT history_id,COUNT(*) AS count FROM offers GROUP BY history_id HAVING COUNT(*)>1")
        for history in histories {
            guard let id = history["history_id"]?.text, var count = history["count"]?.int else { throw HistoryError.invalidData }
            for row in try db.rows("SELECT id,withdrawn FROM offers WHERE history_id=? ORDER BY id", [.text(id)]) {
                guard count > 1, let text = row["id"]?.text, let offerID = UUID(uuidString: text),
                      !readers.values.contains(offerID), !streamWriters.values.contains(where: { $0.offerID == offerID }), row["withdrawn"]?.int == 1 || (deadlines[offerID] ?? UInt64.max) <= now else { continue }
                try db.execute("DELETE FROM offers WHERE id=?", [.text(text)])
                count -= 1
            }
        }
    }
    func delete(_ id: String) throws {
        if let rowid = try historyRowID(for: id) {
            invalidateShortSearch(rowid)
            try db.execute("DELETE FROM history_ocr_fts WHERE rowid=?", [.integer(rowid)])
            try db.execute("DELETE FROM history_fts WHERE rowid=?", [.integer(rowid)])
            try db.execute("DELETE FROM history_title_fts WHERE rowid=?", [.integer(rowid)])
        }
        try db.execute("DELETE FROM history_list_members WHERE history_id=?", [.text(id)])
        try db.execute("DELETE FROM history WHERE id=?", [.text(id)])
        cachedKindCounts = nil
        cachedMissingBlobs = nil
    }
    func dropOrphanBlobs() throws { try db.execute("DELETE FROM blobs WHERE hash NOT IN (SELECT hash FROM representations)") }
    func reconcileDeadlines() throws {
        let live = Set(try db.rows("SELECT id FROM offers WHERE withdrawn=0").compactMap { $0["id"]?.text.flatMap(UUID.init(uuidString:)) })
        deadlines = deadlines.filter { live.contains($0.key) }
    }
    private func requireHistory(_ id: UUID) throws {
        guard try db.scalar("SELECT COUNT(*) FROM history WHERE id=?", [.text(id.uuidString)]) == 1 else { throw HistoryError.missingEntry }
    }
    private func requireList(_ id: String) throws {
        guard try db.scalar("SELECT COUNT(*) FROM history_lists WHERE id=?", [.text(id)]) == 1 else { throw HistoryError.missingEntry }
    }
    private func historyList(_ row: [String: SQLiteValue]) throws -> HistoryList {
        guard let id = row["id"]?.text, let name = row["name"]?.text,
              let position = row["position"]?.int, let created = row["created_at"]?.int,
              let updated = row["updated_at"]?.int, let members = row["members"]?.int,
              members >= 0, members <= Int64(Int32.max) else { throw HistoryError.invalidData }
        return HistoryList(
            id: id, name: name, position: position,
            createdAtMilliseconds: created, updatedAtMilliseconds: updated,
            memberCount: Int(members)
        )
    }
    func instant() throws -> HistoryClock {
        guard !db.isClosed else { throw HistoryError.cancelled }
        let now = clock()
        guard now.uptimeMilliseconds >= lastUptime, now.wallMilliseconds >= 0 else { throw HistoryError.invalidData }
        lastUptime = now.uptimeMilliseconds
        return now
    }

    private var reservedDiskBytes: Int {
        streamWriters.values.reduce(0) {
            HistoryDiskMath.add($0, $1.remainingPayloadReservation)
        }
    }

    func invalidateDiskUsage() {
        cachedDiskUsage = nil
        cachedKindCounts = nil
        cachedMissingBlobs = nil
    }

    func invalidateCollectionSyncCache() {
        cachedCollectionDigest = nil
        cachedMissingBlobs = nil
    }

    private func diskUsage(force: Bool = false) throws -> HistoryDiskUsage {
        if !force, let cachedDiskUsage { return cachedDiskUsage }
        let usage = force || maintenanceFailure != nil
            ? try fullDiskUsage()
            : try quickDiskUsage()
        cachedDiskUsage = usage
        return usage
    }

    /// Full single-directory verification used at open, after over-budget
    /// maintenance, and for diagnostics. It catches orphan/staging files that
    /// are not represented by a Blob row.
    private func fullDiskUsage() throws -> HistoryDiskUsage {
        try HistoryDiskAccounting.measure(
            directory: rootDirectory, databaseURL: databaseURL, blobDirectory: blobDirectory
        )
    }

    /// Admission path: no per-file directory walk. External Blob bytes come from
    /// immutable Blob rows, staging comes from writer progress, and SQLite
    /// sidecars use lstat. Orphans are removed by sweep, which invalidates this
    /// cache; a failed maintenance falls back to the full check.
    private func quickDiskUsage() throws -> HistoryDiskUsage {
        var usage = HistoryDiskUsage()
        usage.databaseBytes = HistoryDiskAccounting.regularFileSize(databaseURL)
        usage.walBytes = HistoryDiskAccounting.regularFileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
        usage.sharedMemoryBytes = HistoryDiskAccounting.regularFileSize(URL(fileURLWithPath: databaseURL.path + "-shm"))
        usage.journalBytes = HistoryDiskAccounting.regularFileSize(URL(fileURLWithPath: databaseURL.path + "-journal"))
        usage.blobBytes = max(0, Int(try db.scalar(
            "SELECT COALESCE(SUM(size),0) FROM blobs WHERE inline_data IS NULL"
        )))
        usage.stagingBytes = streamWriters.values.reduce(0) {
            HistoryDiskMath.add($0, $1.received)
        }
        usage.blobBytes = HistoryDiskMath.add(usage.blobBytes, usage.stagingBytes)
        return usage
    }

    private func estimateAdmissionGrowth(
        offer: ClipboardOffer,
        cachedBytes: [String: Data],
        existingHistoryID: String?
    ) throws -> (external: Int, database: Int) {
        var external = 0
        var database = HistoryDiskEstimate.entryOverheadBytes
        database = HistoryDiskMath.add(database, HistoryDiskEstimate.offerOverheadBytes)
        database = HistoryDiskMath.add(
            database,
            HistoryDiskMath.multiply(
                offer.representations.count,
                HistoryDiskEstimate.representationOverheadBytes
            )
        )
        database = HistoryDiskMath.add(database, HistoryDiskEstimate.admissionSlackBytes)
        let existingTextBytes = existingHistoryID.map { id -> Int in
            guard let rowid = try? historyRowID(for: id) else { return 0 }
            return Int((try? db.scalar(
                "SELECT COALESCE(LENGTH(CAST(text AS BLOB)),0) FROM history_fts WHERE rowid=?",
                [.integer(rowid)]
            )) ?? 0)
        } ?? 0
        for representation in offer.representations {
            guard let bytes = cachedBytes[representation.type],
                  bytes.count == representation.byteCount else { continue }
            if let existingHistoryID,
               try db.scalar(
                   "SELECT COUNT(*) FROM blobs b JOIN representations r ON r.hash=b.hash JOIN offers o ON o.id=r.offer_id WHERE o.history_id=? AND r.hash=? AND b.size=?",
                   [.text(existingHistoryID), .text(representation.sha256.hex), .integer(Int64(bytes.count))]
               ) > 0 {
                // The existing history is excluded from preflight eviction, so
                // its Blob cannot disappear underneath this admission.
                continue
            }
            // Always treat the incoming bytes as growth. A preflight trim can
            // remove the only unprotected history that owned an otherwise
            // deduplicated Blob; counting it again is conservative and avoids
            // re-adding bytes that the preflight believed already existed.
            if bytes.count > Self.inlineLimit {
                external = HistoryDiskMath.add(external, bytes.count)
            } else {
                database = HistoryDiskMath.add(database, HistoryDiskEstimate.inlineBytes(bytes.count))
            }
            if representation.type == "public.utf8-plain-text",
               bytes.count > existingTextBytes {
                database = HistoryDiskMath.add(
                    database,
                    HistoryDiskEstimate.indexBytes(forUTF8Count: bytes.count - existingTextBytes)
                )
            }
        }
        return (external, database)
    }

    @discardableResult
    private func ensurePhysicalHeadroom(
        additionalExternalBytes: Int = 0,
        additionalDatabaseBytes: Int = 0,
        usage measuredUsage: HistoryDiskUsage? = nil,
        evicting: (excluding: String?, now: UInt64)? = nil
    ) throws -> Bool {
        guard additionalExternalBytes >= 0, additionalDatabaseBytes >= 0 else {
            throw HistoryError.invalidData
        }
        let required = HistoryDiskMath.add(additionalExternalBytes, additionalDatabaseBytes)
        var usage = try measuredUsage ?? diskUsage()
        if budgetAvailable(usage: usage, needed: required) {
            try applyDatabasePageLimit(additionalExternalBytes: additionalExternalBytes, usage: usage)
            return false
        }
        // External files stay intact until the same transaction that admitted
        // the new content commits. SQLite supplies the actual reusable pages.
        let pageSize = Int(try db.scalar("PRAGMA page_size"))
        let canReclaimPages = try db.scalar("PRAGMA auto_vacuum") == 2
        func fitsAfterCheckpoint() throws -> Bool {
            let pages = Int(try db.scalar("PRAGMA page_count"))
            let free = Int(try db.scalar("PRAGMA freelist_count"))
            let reusable = canReclaimPages ? free * pageSize : min(additionalDatabaseBytes, free * pageSize)
            usage.databaseBytes = pages * pageSize - reusable
            usage.walBytes = 0
            return budgetAvailable(usage: usage, needed: required)
        }
        var fits = try fitsAfterCheckpoint()
        var changed = false
        if !fits, let evicting {
            for id in try trimCandidates(excluding: evicting.excluding, now: evicting.now) {
                usage.blobBytes = max(0, usage.blobBytes - (try evict(id)).external)
                changed = true
                fits = try fitsAfterCheckpoint()
                if fits { break }
            }
        }
        guard fits else { throw HistoryError.protectedCapacity }
        try applyDatabasePageLimit(additionalExternalBytes: additionalExternalBytes, usage: usage)
        return changed
    }

    private func applyDatabasePageLimit(additionalExternalBytes: Int, usage: HistoryDiskUsage) throws {
        if limits.unlimitedBytes {
            _ = try db.scalar("PRAGMA max_page_count = 1073741823")
            return
        }
        let pageSize = max(512, Int(try db.scalar("PRAGMA page_size")))
        let nonDatabaseBytes = HistoryDiskMath.add(
            usage.blobBytes,
            HistoryDiskMath.add(reservedDiskBytes, additionalExternalBytes)
        )
        let allowance = max(0, limits.disk.totalBytes - nonDatabaseBytes)
        let pages = max(1, allowance / pageSize)
        _ = try db.scalar("PRAGMA max_page_count = \(pages)")
    }

    func refreshDatabasePageLimit() throws {
        let usage = try diskUsage()
        try applyDatabasePageLimit(additionalExternalBytes: 0, usage: usage)
    }

    private func budgetAvailable(usage: HistoryDiskUsage, needed: Int) -> Bool {
        if limits.unlimitedBytes { return true }
        let used = HistoryDiskMath.add(
            HistoryDiskMath.add(usage.totalBytes, reservedDiskBytes),
            needed
        )
        return used <= limits.disk.totalBytes
    }

    private func finishWriteMaintenance() throws {
        invalidateDiskUsage()
        if limits.unlimitedBytes {
            return
        }
        var usage = try diskUsage()
        guard !budgetAvailable(usage: usage, needed: 0) else { return }
        try reclaimPages(maximumPages: Int.max)
        _ = try? checkpointDatabase(.truncate)
        invalidateDiskUsage()
        usage = try diskUsage()
        if !budgetAvailable(usage: usage, needed: 0) {
            throw HistoryError.protectedCapacity
        }
    }

    func bestEffortPostWriteMaintenance() {
        do {
            try finishWriteMaintenance()
            maintenanceFailure = nil
        } catch {
            maintenanceFailure = String(describing: error)
        }
    }

    private func checkpointDatabase(_ mode: HistoryCheckpointMode) throws {
        try db.execute("PRAGMA wal_checkpoint(\(mode.rawValue))")
        invalidateDiskUsage()
    }

    private func reclaimPages(maximumPages: Int) throws {
        guard maximumPages > 0 else { return }
        guard try db.scalar("PRAGMA auto_vacuum") == 2 else { return }
        var remaining = maximumPages
        while remaining > 0 {
            let free = try db.scalar("PRAGMA freelist_count")
            guard free > 0 else { break }
            let pages = min(remaining, Int(min(free, Int64(Int32.max))))
            guard pages > 0 else { break }
            try db.execute("PRAGMA incremental_vacuum(\(pages))")
            remaining -= pages
            let after = try db.scalar("PRAGMA freelist_count")
            if after >= free { break }
        }
        invalidateDiskUsage()
    }

    /// Enable incremental auto-vacuum for an empty database. Existing stores
    /// retain their mode: a full VACUUM can need another database-sized file
    /// and must not silently run before disk admission during ordinary open.
    private static func prepareDiskReclamation(_ db: HistorySQLite) throws {
        let mode = try db.scalar("PRAGMA auto_vacuum")
        guard mode != 2 else { return }
        guard try db.scalar("PRAGMA page_count") == 0 else { return }
        try db.execute("PRAGMA auto_vacuum=INCREMENTAL")
    }

    private static func fileExistsNoFollow(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0
    }

    private static func isRegularFileNoFollow(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
    }

    private static func privateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFDIR,
              (metadata.st_mode & 0o077) == 0 else { throw HistoryError.unsafeDirectory }
    }
    func sweepFiles() throws {
        try Self.sweepFiles(db: db, directory: blobDirectory, preserving: Set(streamWriters.values.map { $0.temporary.lastPathComponent }))
        invalidateDiskUsage()
    }
    private static func sweepFiles(db: HistorySQLite, directory: URL, preserving: Set<String> = []) throws {
        guard HistoryDiskAccounting.isDirectoryNoFollow(directory) else { throw HistoryError.unsafeDirectory }
        let hashes = Set(try db.rows("SELECT hash FROM blobs WHERE inline_data IS NULL").compactMap { $0["hash"]?.text })
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let path = directory.appendingPathComponent(name).path
            var metadata = stat()
            guard lstat(path, &metadata) == 0 else { continue }
            switch metadata.st_mode & S_IFMT {
            case S_IFREG:
                if !hashes.contains(name), !preserving.contains(name) { try FileManager.default.removeItem(atPath: path) }
            case S_IFLNK:
                // Remove the link itself; never follow it into another owner's
                // tree. A legitimate Blob is always a regular file.
                if !preserving.contains(name) { try FileManager.default.removeItem(atPath: path) }
            case S_IFDIR:
                // Blobs are flat. Never recurse into an unexpected directory.
                throw HistoryError.unsafeDirectory
            default:
                if !preserving.contains(name) { try FileManager.default.removeItem(atPath: path) }
            }
        }
    }
    static func schema(_ db: HistorySQLite) throws {
        let version = try db.scalar("PRAGMA user_version")
        guard (0...4).contains(version) else { throw HistoryError.invalidData }
        try db.transaction {
            try db.execute("CREATE TABLE IF NOT EXISTS history(id TEXT PRIMARY KEY,content_hash TEXT UNIQUE NOT NULL,last_used INTEGER NOT NULL,preview TEXT NOT NULL,favorite INTEGER NOT NULL,offline_favorite INTEGER NOT NULL,title TEXT NOT NULL DEFAULT '',source_app_id TEXT NOT NULL DEFAULT '')")
            if version < 4 {
                let columns = Set(try db.rows("PRAGMA table_info(history)").compactMap { $0["name"]?.text })
                guard columns.contains("id"), columns.contains("content_hash") else {
                    throw HistoryError.invalidData
                }
                if !columns.contains("title") {
                    try db.execute("ALTER TABLE history ADD COLUMN title TEXT NOT NULL DEFAULT ''")
                }
                if !columns.contains("source_app_id") {
                    try db.execute("ALTER TABLE history ADD COLUMN source_app_id TEXT NOT NULL DEFAULT ''")
                }
            }
            try db.execute("CREATE TABLE IF NOT EXISTS history_display_order(history_id TEXT PRIMARY KEY REFERENCES history(id) ON DELETE CASCADE,used INTEGER NOT NULL,slot_time INTEGER NOT NULL,slot_id TEXT NOT NULL)")
            try db.execute("CREATE VIRTUAL TABLE IF NOT EXISTS history_fts USING fts5(id UNINDEXED,text,tokenize='trigram')")
            try db.execute("CREATE VIRTUAL TABLE IF NOT EXISTS history_title_fts USING fts5(id UNINDEXED,title,tokenize='trigram')")
            try db.execute("CREATE TABLE IF NOT EXISTS offers(id TEXT PRIMARY KEY,history_id TEXT NOT NULL REFERENCES history(id) ON DELETE CASCADE,source BLOB NOT NULL,retention INTEGER NOT NULL,withdrawn INTEGER NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS representations(offer_id TEXT NOT NULL REFERENCES offers(id) ON DELETE CASCADE,type TEXT NOT NULL,blob_id TEXT NOT NULL,hash TEXT NOT NULL,size INTEGER NOT NULL,inline_offer BLOB,PRIMARY KEY(offer_id,type))")
            try db.execute("CREATE INDEX IF NOT EXISTS rep_blob ON representations(blob_id)")
            try db.execute("CREATE INDEX IF NOT EXISTS rep_hash ON representations(hash)")
            try db.execute("CREATE INDEX IF NOT EXISTS offers_history ON offers(history_id)")
            try db.execute("CREATE TABLE IF NOT EXISTS blobs(hash TEXT PRIMARY KEY,size INTEGER NOT NULL,inline_data BLOB)")
            try db.execute("CREATE TABLE IF NOT EXISTS protections(token TEXT PRIMARY KEY,history_id TEXT NOT NULL REFERENCES history(id) ON DELETE CASCADE,kind TEXT NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_ocr(history_id TEXT PRIMARY KEY REFERENCES history(id) ON DELETE CASCADE,image_hash BLOB NOT NULL,text TEXT NOT NULL,truncated INTEGER NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS finder_history(history_id TEXT PRIMARY KEY REFERENCES history(id) ON DELETE CASCADE,reference BLOB NOT NULL,local INTEGER NOT NULL,source BLOB)")
            try db.execute("CREATE VIRTUAL TABLE IF NOT EXISTS history_ocr_fts USING fts5(id UNINDEXED,text,tokenize='trigram')")
            try db.execute("CREATE TABLE IF NOT EXISTS history_lists(id TEXT PRIMARY KEY,name TEXT NOT NULL,position INTEGER NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_list_members(list_id TEXT NOT NULL REFERENCES history_lists(id) ON DELETE CASCADE,history_id TEXT NOT NULL REFERENCES history(id) ON DELETE CASCADE,position INTEGER NOT NULL CHECK(position>=0),added_at INTEGER NOT NULL,PRIMARY KEY(list_id,history_id))")
            try db.execute("CREATE INDEX IF NOT EXISTS history_lists_order ON history_lists(position,id)")
            try db.execute("CREATE INDEX IF NOT EXISTS history_list_members_order ON history_list_members(list_id,position,history_id)")
            try db.execute("CREATE INDEX IF NOT EXISTS history_list_members_history ON history_list_members(history_id)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_list_sync(list_id TEXT PRIMARY KEY,name TEXT NOT NULL,position INTEGER NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,updated_by TEXT NOT NULL,deleted INTEGER NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_entry_sync(content_hash TEXT PRIMARY KEY,favorite INTEGER NOT NULL,favorite_updated_at INTEGER NOT NULL,favorite_updated_by TEXT NOT NULL,title TEXT NOT NULL,title_updated_at INTEGER NOT NULL,title_updated_by TEXT NOT NULL,deleted_at INTEGER NOT NULL,deleted_by TEXT NOT NULL)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_member_sync(list_id TEXT NOT NULL,content_hash TEXT NOT NULL,present INTEGER NOT NULL,position INTEGER NOT NULL,updated_at INTEGER NOT NULL,updated_by TEXT NOT NULL,PRIMARY KEY(list_id,content_hash))")
            try db.execute("CREATE INDEX IF NOT EXISTS history_member_sync_hash ON history_member_sync(content_hash)")
            try db.execute("CREATE INDEX IF NOT EXISTS history_last_used ON history(last_used DESC, id)")
            try db.execute("CREATE INDEX IF NOT EXISTS history_favorite_order ON history(last_used DESC, id) WHERE favorite=1")
            try db.execute("CREATE INDEX IF NOT EXISTS offers_active ON offers(history_id, id) WHERE withdrawn=0")
            try db.execute("CREATE INDEX IF NOT EXISTS blobs_external ON blobs(size) WHERE inline_data IS NULL")
            try db.execute("CREATE INDEX IF NOT EXISTS protections_history ON protections(history_id, kind)")
            try db.execute("CREATE TABLE IF NOT EXISTS history_meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL)")
            let aligned = (try? db.rows("SELECT value FROM history_meta WHERE key='fts_rowid_aligned'").first?["value"]?.int) == 1
            if !aligned {
                let textBackup = try db.rows("SELECT h.rowid AS rid, h.id AS id, f.text AS text FROM history h JOIN history_fts f ON f.id = h.id WHERE f.text <> ''")
                try db.execute("DELETE FROM history_fts")
                for row in textBackup {
                    if let rid = row["rid"]?.int, let id = row["id"]?.text, let text = row["text"]?.text {
                        try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [.integer(rid), .text(id), .text(text)])
                    }
                }
                try db.execute("DELETE FROM history_title_fts")
                try db.execute("INSERT INTO history_title_fts(rowid,id,title) SELECT rowid,id,title FROM history WHERE title<>''")
                try db.execute("DELETE FROM history_ocr_fts")
                try db.execute("INSERT INTO history_ocr_fts(rowid,id,text) SELECT h.rowid,o.history_id,o.text FROM history_ocr o JOIN history h ON h.id=o.history_id WHERE o.text<>''")
                try db.execute("INSERT INTO history_meta(key,value) VALUES('fts_rowid_aligned',1) ON CONFLICT(key) DO UPDATE SET value=1")
            }
            try db.execute("PRAGMA user_version=4")
        }
    }
}

/// Keep recovery/GC single-owner even if another app or test tries this directory.
/// The OS drops flock on process death; an old lock FILE is not a live owner.
private final class HistoryDirectoryLease {
    private var descriptor: Int32
    init(directory: URL) throws {
        let descriptor = open(directory.appendingPathComponent("history.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw HistoryError.unsafeDirectory }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); throw HistoryError.alreadyOpen }
        self.descriptor = descriptor
    }
    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        descriptor = -1
    }
    deinit { release() }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
extension Data {
    init?(hex: String) {
        guard hex.utf8.count == 64, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        let chars = Array(hex)
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(String(chars[index...index + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}

/// Actor-confined IO state; no handle crosses into a provider or network callback.
private final class HistoryBlobWriter {
    let offerID: UUID
    let metadata: ClipboardRepresentation
    let temporary: URL
    let handle: FileHandle
    var hasher = SHA256()
    var received = 0
    var textPrefix = Data()
    var lastActivity: UInt64
    var remainingPayloadReservation: Int
    init(offerID: UUID, metadata: ClipboardRepresentation, temporary: URL, descriptor: Int32, lastActivity: UInt64, payloadReservation: Int) {
        self.offerID = offerID; self.metadata = metadata; self.temporary = temporary; self.lastActivity = lastActivity
        remainingPayloadReservation = payloadReservation
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
    func discard() { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
    deinit { discard() }
}

public struct HistoryBlobRead: Sendable {
    public let token: UUID
    public let byteCount: Int
    public let sha256: Data
}
private enum HistoryCheckpointMode: String {
    case passive = "PASSIVE"
    case truncate = "TRUNCATE"
}
private struct BlobFileSignature: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int
    init(_ descriptor: Int32) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0, metadata.st_size <= 1_073_741_824 else { throw HistoryError.integrityFailure }
        device = metadata.st_dev; inode = metadata.st_ino; size = Int(metadata.st_size)
        modifiedSeconds = metadata.st_mtimespec.tv_sec; modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
        changedSeconds = metadata.st_ctimespec.tv_sec; changedNanoseconds = metadata.st_ctimespec.tv_nsec
    }
}
private final class HistoryBlobReader {
    let metadata: ClipboardRepresentation
    let inline: Data?
    let handle: FileHandle?
    let signature: BlobFileSignature?
    var offset = 0
    var lastActivity: UInt64
    init(metadata: ClipboardRepresentation, inline: Data, lastActivity: UInt64) {
        self.metadata = metadata; self.inline = inline; self.lastActivity = lastActivity; handle = nil; signature = nil
    }
    init(metadata: ClipboardRepresentation, handle: FileHandle, signature: BlobFileSignature, lastActivity: UInt64) {
        self.metadata = metadata; self.handle = handle; self.signature = signature; self.lastActivity = lastActivity; inline = nil
    }
    func close() { try? handle?.close() }
    deinit { close() }
}

// MARK: - Offline v1 history import

extension ClipboardHistoryStore {
    /// Writes a complete v2 history directory that is not owned by an actor and
    /// is never the active library.  The caller supplies a private, empty
    /// directory; publication and crash recovery remain the migration
    /// transaction's responsibility.
    ///
    /// The importer keeps the same invariants as the live store: content hashes
    /// bind sorted formats/lengths/hashes, Blob rows are immutable, external
    /// bytes are length/hash checked before publication, and nothing is exposed
    /// through an Offer until its metadata transaction commits.
    static func importMigration(
        at directory: URL,
        entries: [HistoryMigrationEntry],
        source: DeviceID,
        lists: [HistoryMigrationList] = [],
        collections: HistoryCollectionLimits = .standard
    ) throws -> HistoryMigrationImportResult {
        guard entries.count <= 200_000, lists.count <= collections.lists else { throw HistoryError.invalidData }
        var memberTotal = 0
        for list in lists {
            guard list.members.count <= collections.members,
                  memberTotal <= collections.members - list.members.count else { throw HistoryError.invalidData }
            memberTotal += list.members.count
            _ = try HistoryCollectionValidation.listID(list.id, limits: collections)
            _ = try HistoryCollectionValidation.listName(list.name, limits: collections)
            guard Set(list.members.map(\.uuidString)).count == list.members.count else { throw HistoryError.invalidData }
        }
        guard Set(lists.map(\.id)).count == lists.count else { throw HistoryError.invalidData }
        try Self.privateDirectory(directory)
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw HistoryError.alreadyOpen
        }
        let blobDirectory = directory.appendingPathComponent("blobs", isDirectory: true)
        try Self.privateDirectory(blobDirectory)
        let databaseURL = directory.appendingPathComponent("history.sqlite")
        if FileManager.default.fileExists(atPath: databaseURL.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw HistoryError.unsafeDirectory
            }
        }
        let db = try HistorySQLite(databaseURL.path)
        defer { db.close() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        try Self.schema(db)
        guard try db.rows("PRAGMA quick_check").first?.values.first?.text == "ok" else {
            throw HistoryError.integrityFailure
        }

        var counts = Counts()
        try db.transaction {
            for entry in entries {
                try importMigrationEntry(
                    entry, db: db, blobDirectory: blobDirectory, source: source,
                    collections: collections, counts: &counts
                )
            }
            for list in lists {
                try importMigrationList(list, db: db, collections: collections, counts: &counts)
            }
        }
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
        for suffix in ["-wal", "-shm"] {
            let sidecar = databaseURL.path + suffix
            if FileManager.default.fileExists(atPath: sidecar) {
                try FileManager.default.removeItem(atPath: sidecar)
            }
        }
        return HistoryMigrationImportResult(
            entries: counts.entries,
            offers: counts.offers,
            representations: counts.representations,
            blobs: counts.blobs,
            inlineBlobs: counts.inlineBlobs,
            externalBlobs: counts.externalBlobs,
            byteCount: counts.byteCount,
            referenceEntries: counts.referenceEntries,
            titles: counts.titles,
            lists: counts.lists,
            listMembers: counts.listMembers
        )
    }

    private struct Counts {
        var entries = 0
        var offers = 0
        var representations = 0
        var blobs = 0
        var inlineBlobs = 0
        var externalBlobs = 0
        var byteCount = 0
        var referenceEntries = 0
        var titles = 0
        var lists = 0
        var listMembers = 0
    }

    private static func importMigrationEntry(
        _ entry: HistoryMigrationEntry,
        db: HistorySQLite,
        blobDirectory: URL,
        source: DeviceID,
        collections: HistoryCollectionLimits,
        counts: inout Counts
    ) throws {
        guard entry.lastUsedMilliseconds >= 0,
              entry.preview.utf8.count <= 16 * 1024,
              entry.searchText.utf8.count <= 1_048_576 else {
            throw HistoryError.invalidData
        }
        let preview = String(entry.preview.prefix(16_384))
        let title = try HistoryCollectionValidation.title(entry.title, limits: collections)
        let sourceAppID = normalizeSourceAppID(entry.sourceAppID)
        let searchText = String(entry.searchText.prefix(1_048_576))
        let historyID = entry.historyID.uuidString

        if let referenceKey = entry.referenceKey, entry.representations.isEmpty {
            guard referenceKey.hasPrefix("v1ref:"),
                  referenceKey.utf8.count == 6 + 64,
                  referenceKey.dropFirst(6).allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw HistoryError.invalidData
            }
            guard try db.scalar("SELECT COUNT(*) FROM history WHERE content_hash=?", [.text(referenceKey)]) == 0 else {
                throw HistoryError.immutableConflict
            }
            try db.execute(
                "INSERT INTO history(id,content_hash,last_used,preview,favorite,offline_favorite,title,source_app_id) VALUES(?,?,?,?,?,0,?,?)",
                [.text(historyID), .text(referenceKey), .integer(entry.lastUsedMilliseconds), .text(preview), .integer(entry.favorite ? 1 : 0), .text(title), .text(sourceAppID)]
            )
            let rowid = try db.scalar("SELECT last_insert_rowid()")
            let indexedText = searchText.isEmpty ? preview : searchText
            if !indexedText.isEmpty {
                try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [
                    .integer(rowid), .text(historyID), .text(indexedText),
                ])
            }
            if !title.isEmpty {
                try db.execute("INSERT INTO history_title_fts(rowid,id,title) VALUES(?,?,?)", [.integer(rowid), .text(historyID), .text(title)])
                counts.titles += 1
            }
            counts.entries += 1
            counts.referenceEntries += 1
            return
        }

        guard entry.referenceKey == nil, !entry.representations.isEmpty else {
            throw HistoryError.invalidData
        }
        let representations = try entry.representations.map { item in
            guard item.byteCount == item.source.byteCount else { throw HistoryError.invalidData }
            return try ClipboardRepresentation(
                type: item.type, blobID: item.blobID, byteCount: item.byteCount, sha256: item.sha256
            )
        }
        guard let offerID = entry.offerID else { throw HistoryError.invalidData }
        let offer = try ClipboardOffer(
            entryID: offerID, source: source, representations: representations,
            retentionMilliseconds: 600_000
        )
        if let expected = entry.contentHash, expected != offer.contentHash {
            throw HistoryError.immutableConflict
        }
        let contentHash = offer.contentHash.hex
        guard try db.scalar("SELECT COUNT(*) FROM history WHERE content_hash=?", [.text(contentHash)]) == 0 else {
            throw HistoryError.immutableConflict
        }
        try db.execute(
            "INSERT INTO history(id,content_hash,last_used,preview,favorite,offline_favorite,title,source_app_id) VALUES(?,?,?,?,?,?,?,?)",
            [
                .text(historyID), .text(contentHash), .integer(entry.lastUsedMilliseconds), .text(preview),
                .integer(entry.favorite ? 1 : 0), .integer(entry.offlineFavorite ? 1 : 0), .text(title),
                .text(sourceAppID),
            ]
        )
        let rowid = try db.scalar("SELECT last_insert_rowid()")
        let indexedText = searchText.isEmpty ? preview : searchText
        if !indexedText.isEmpty {
            try db.execute("INSERT INTO history_fts(rowid,id,text) VALUES(?,?,?)", [
                .integer(rowid), .text(historyID), .text(indexedText),
            ])
        }
        if !title.isEmpty {
            try db.execute("INSERT INTO history_title_fts(rowid,id,title) VALUES(?,?,?)", [.integer(rowid), .text(historyID), .text(title)])
            counts.titles += 1
        }
        try db.execute(
            "INSERT INTO offers(id,history_id,source,retention,withdrawn) VALUES(?,?,?,?,1)",
            [
                .text(offer.entryID.uuidString), .text(historyID), .blob(Data(offer.source.spkiSHA256)),
                .integer(Int64(offer.retentionMilliseconds)),
            ]
        )
        counts.offers += 1

        let sources = Dictionary(uniqueKeysWithValues: entry.representations.map { ($0.type, $0.source) })
        for metadata in offer.representations {
            guard let source = sources[metadata.type] else { throw HistoryError.invalidData }
            let importedBlob = try importMigrationBlob(db: db, blobDirectory: blobDirectory, metadata: metadata, source: source)
            try db.execute(
                "INSERT INTO representations(offer_id,type,blob_id,hash,size,inline_offer) VALUES(?,?,?,?,?,NULL)",
                [
                    .text(offer.entryID.uuidString), .text(metadata.type), .text(metadata.blobID.uuidString),
                    .text(metadata.sha256.hex), .integer(Int64(metadata.byteCount)),
                ]
            )
            counts.representations += 1
            counts.byteCount += metadata.byteCount
            if importedBlob.inline { counts.inlineBlobs += 1 } else { counts.externalBlobs += 1 }
            if importedBlob.inserted { counts.blobs += 1 }
        }
        if let ocr = entry.ocr {
            guard ocr.imageSHA256.count == 32, ocr.text.utf8.count <= HistoryRecognizedText.maximumUTF8Bytes,
                  offer.representations.contains(where: {
                      (["public.png", "public.tiff"].contains($0.type))
                          && $0.sha256 == ocr.imageSHA256
                  }) else {
                throw HistoryError.invalidData
            }
            try db.execute(
                "INSERT INTO history_ocr(history_id,image_hash,text,truncated) VALUES(?,?,?,?)",
                [
                    .text(historyID), .blob(ocr.imageSHA256), .text(ocr.text),
                    .integer(ocr.truncated ? 1 : 0),
                ]
            )
            if !ocr.text.isEmpty {
                try db.execute("INSERT INTO history_ocr_fts(rowid,id,text) VALUES(?,?,?)", [
                    .integer(rowid), .text(historyID), .text(ocr.text),
                ])
            }
        }
        counts.entries += 1
    }

    private static func importMigrationList(
        _ list: HistoryMigrationList,
        db: HistorySQLite,
        collections: HistoryCollectionLimits,
        counts: inout Counts
    ) throws {
        let id = try HistoryCollectionValidation.listID(list.id, limits: collections)
        let name = try HistoryCollectionValidation.listName(list.name, limits: collections)
        guard try db.scalar("SELECT COUNT(*) FROM history_lists WHERE id=?", [.text(id)]) == 0 else {
            throw HistoryError.immutableConflict
        }
        try db.execute(
            "INSERT INTO history_lists(id,name,position,created_at,updated_at) VALUES(?,?,?,0,0)",
            [.text(id), .text(name), .integer(list.position)]
        )
        counts.lists += 1
        for (position, member) in list.members.enumerated() {
            guard try db.scalar("SELECT COUNT(*) FROM history WHERE id=?", [.text(member.uuidString)]) == 1 else {
                throw HistoryError.missingEntry
            }
            try db.execute(
                "INSERT INTO history_list_members(list_id,history_id,position,added_at) VALUES(?,?,?,0)",
                [.text(id), .text(member.uuidString), .integer(Int64(position))]
            )
            counts.listMembers += 1
        }
    }

    /// Reports whether the Blob was stored inline and whether this call created
    /// a new immutable Blob identity.
    private static func importMigrationBlob(
        db: HistorySQLite,
        blobDirectory: URL,
        metadata: ClipboardRepresentation,
        source: HistoryMigrationBlobSource
    ) throws -> (inline: Bool, inserted: Bool) {
        guard source.byteCount == metadata.byteCount else { throw HistoryError.invalidData }
        let hash = metadata.sha256.hex
        if let row = try db.rows("SELECT size,inline_data FROM blobs WHERE hash=?", [.text(hash)]).first {
            guard row["size"]?.int == Int64(metadata.byteCount) else { throw HistoryError.immutableConflict }
            return (row["inline_data"]?.bytes != nil, false)
        }

        if metadata.byteCount <= Self.inlineLimit {
            let bytes = try source.read(offset: 0, length: metadata.byteCount)
            guard bytes.count == metadata.byteCount,
                  Data(SHA256.hash(data: bytes)) == metadata.sha256 else {
                throw HistoryError.integrityFailure
            }
            try db.execute(
                "INSERT INTO blobs(hash,size,inline_data) VALUES(?,?,?)",
                [.text(hash), .integer(Int64(bytes.count)), .blob(bytes)]
            )
            return (true, true)
        }

        let temporary = blobDirectory.appendingPathComponent(".\(UUID().uuidString).stream")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var hasher = SHA256()
        var received = 0
        do {
            while received < metadata.byteCount {
                try Task.checkCancellation()
                let count = min(Self.maximumStreamChunkBytes, metadata.byteCount - received)
                let chunk = try source.read(offset: received, length: count)
                guard chunk.count == count else { throw HistoryError.invalidData }
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                received += count
            }
            guard received == metadata.byteCount,
                  Data(hasher.finalize()) == metadata.sha256 else {
                throw HistoryError.integrityFailure
            }
            try handle.synchronize()
            try handle.close()
            let target = blobDirectory.appendingPathComponent(hash)
            guard rename(temporary.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let directoryFD = open(blobDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard directoryFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { Darwin.close(directoryFD) }
            guard fsync(directoryFD) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try db.execute(
                "INSERT INTO blobs(hash,size,inline_data) VALUES(?,?,NULL)",
                [.text(hash), .integer(Int64(received))]
            )
            return (false, true)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
