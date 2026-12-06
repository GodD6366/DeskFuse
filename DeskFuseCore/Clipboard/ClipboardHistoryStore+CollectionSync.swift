import CryptoKit
import Darwin
import Foundation

extension ClipboardHistoryStore {
    private static let maximumSyncTombstoneAgeMs: Int64 = 90 * 24 * 60 * 60 * 1000

    private static func isHex64(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func nextSyncTimestamp(now: Int64, previous: Int64) -> Int64 {
        max(max(1, now), previous + 1)
    }

    private func syncableContentHash(for historyID: String) throws -> (hash: String, title: String, favorite: Bool)? {
        guard try db.scalar("SELECT COUNT(*) FROM finder_history WHERE history_id=?", [.text(historyID)]) == 0 else {
            return nil
        }
        guard let row = try db.rows("SELECT content_hash,title,favorite FROM history WHERE id=?", [.text(historyID)]).first,
              let hash = row["content_hash"]?.text,
              Self.isHex64(hash) else {
            return nil
        }
        return (hash, row["title"]?.text ?? "", row["favorite"]?.int == 1)
    }

    func recordSyncListUpsert(listID: String, name: String, position: Int64, createdAt: Int64, now: Int64) throws {
        let prev = try db.rows("SELECT updated_at FROM history_list_sync WHERE list_id=?", [.text(listID)]).first?["updated_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: prev)
        try db.execute("""
            INSERT INTO history_list_sync(list_id,name,position,created_at,updated_at,updated_by,deleted)
            VALUES(?,?,?,?,?,?,0)
            ON CONFLICT(list_id) DO UPDATE SET
                name=excluded.name,
                position=excluded.position,
                created_at=MIN(history_list_sync.created_at, excluded.created_at),
                updated_at=excluded.updated_at,
                updated_by=excluded.updated_by,
                deleted=0
            """, [
                .text(listID), .text(name), .integer(max(0, position)),
                .integer(max(0, createdAt)), .integer(ts), .text(syncActorID),
            ])
        invalidateCollectionSyncCache()
    }

    func recordSyncListDelete(listID: String, now: Int64) throws {
        let existing = try db.rows("SELECT name,position,created_at,updated_at FROM history_list_sync WHERE list_id=?", [.text(listID)]).first
        let live = try db.rows("SELECT name,position,created_at FROM history_lists WHERE id=?", [.text(listID)]).first
        let name = existing?["name"]?.text ?? live?["name"]?.text ?? ""
        let position = existing?["position"]?.int ?? live?["position"]?.int ?? 0
        let createdAt = existing?["created_at"]?.int ?? live?["created_at"]?.int ?? now
        let prev = existing?["updated_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: prev)
        try db.execute("""
            INSERT INTO history_list_sync(list_id,name,position,created_at,updated_at,updated_by,deleted)
            VALUES(?,?,?,?,?,?,1)
            ON CONFLICT(list_id) DO UPDATE SET
                updated_at=excluded.updated_at,
                updated_by=excluded.updated_by,
                deleted=1
            """, [
                .text(listID), .text(name), .integer(max(0, position)),
                .integer(max(0, createdAt)), .integer(ts), .text(syncActorID),
            ])
        // Tombstone memberships of this deleted list as well so remote peers drop them cleanly.
        let members = try db.rows("SELECT history_id FROM history_list_members WHERE list_id=?", [.text(listID)])
        for row in members {
            guard let historyID = row["history_id"]?.text else { continue }
            try recordSyncMembership(historyID: historyID, listID: listID, present: false, position: 0, now: now)
        }
        invalidateCollectionSyncCache()
    }

    func recordSyncFavorite(historyID: String, favorite: Bool, now: Int64) throws {
        guard let info = try syncableContentHash(for: historyID) else { return }
        let existing = try db.rows("SELECT favorite_updated_at,title,title_updated_at,title_updated_by,deleted_at,deleted_by FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]).first
        let prev = existing?["favorite_updated_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: prev)
        let title = existing?["title"]?.text ?? info.title
        let titleUpdatedAt = existing?["title_updated_at"]?.int ?? (info.title.isEmpty ? 0 : ts)
        let titleUpdatedBy = existing?["title_updated_by"]?.text ?? (info.title.isEmpty ? "" : syncActorID)
        let deletedAt = existing?["deleted_at"]?.int ?? 0
        let deletedBy = existing?["deleted_by"]?.text ?? ""
        try db.execute("""
            INSERT INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(content_hash) DO UPDATE SET
                favorite=excluded.favorite,
                favorite_updated_at=excluded.favorite_updated_at,
                favorite_updated_by=excluded.favorite_updated_by
            """, [
                .text(info.hash), .integer(favorite ? 1 : 0), .integer(ts), .text(syncActorID),
                .text(title), .integer(titleUpdatedAt), .text(titleUpdatedBy),
                .integer(deletedAt), .text(deletedBy),
            ])
        invalidateCollectionSyncCache()
    }

    func recordSyncTitle(historyID: String, title: String, now: Int64) throws {
        guard let info = try syncableContentHash(for: historyID) else { return }
        let hasSyncRow = try db.scalar("SELECT COUNT(*) FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]) > 0
        let isInList = try db.scalar("SELECT COUNT(*) FROM history_list_members WHERE history_id=?", [.text(historyID)]) > 0
        guard info.favorite || isInList || hasSyncRow else { return }
        let existing = try db.rows("SELECT favorite,favorite_updated_at,favorite_updated_by,title_updated_at,deleted_at,deleted_by FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]).first
        let prev = existing?["title_updated_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: prev)
        let fav = existing?["favorite"]?.int ?? (info.favorite ? 1 : 0)
        let favAt = existing?["favorite_updated_at"]?.int ?? (info.favorite ? ts : 0)
        let favBy = existing?["favorite_updated_by"]?.text ?? (info.favorite ? syncActorID : "")
        let deletedAt = existing?["deleted_at"]?.int ?? 0
        let deletedBy = existing?["deleted_by"]?.text ?? ""
        try db.execute("""
            INSERT INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(content_hash) DO UPDATE SET
                title=excluded.title,
                title_updated_at=excluded.title_updated_at,
                title_updated_by=excluded.title_updated_by
            """, [
                .text(info.hash), .integer(fav), .integer(favAt), .text(favBy),
                .text(title), .integer(ts), .text(syncActorID),
                .integer(deletedAt), .text(deletedBy),
            ])
        invalidateCollectionSyncCache()
    }

    func recordSyncMembership(historyID: String, listID: String, present: Bool, position: Int64, now: Int64) throws {
        guard let info = try syncableContentHash(for: historyID) else { return }
        let prev = try db.rows("SELECT updated_at FROM history_member_sync WHERE list_id=? AND content_hash=?", [.text(listID), .text(info.hash)]).first?["updated_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: prev)
        try db.execute("""
            INSERT INTO history_member_sync(list_id,content_hash,present,position,updated_at,updated_by)
            VALUES(?,?,?,?,?,?)
            ON CONFLICT(list_id,content_hash) DO UPDATE SET
                present=excluded.present,
                position=excluded.position,
                updated_at=excluded.updated_at,
                updated_by=excluded.updated_by
            """, [
                .text(listID), .text(info.hash), .integer(present ? 1 : 0),
                .integer(max(0, position)), .integer(ts), .text(syncActorID),
            ])
        // Ensure an entry sync row exists so title/favorite metadata travels with list memberships.
        let hasEntry = try db.scalar("SELECT COUNT(*) FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]) > 0
        if !hasEntry {
            let titleAt = info.title.isEmpty ? 0 : ts
            let titleBy = info.title.isEmpty ? "" : syncActorID
            let favAt = info.favorite ? ts : 0
            let favBy = info.favorite ? syncActorID : ""
            try db.execute("""
                INSERT INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
                VALUES(?,?,?,?,?,?,?,0,'')
                """, [
                    .text(info.hash), .integer(info.favorite ? 1 : 0), .integer(favAt), .text(favBy),
                    .text(info.title), .integer(titleAt), .text(titleBy),
                ])
        }
        invalidateCollectionSyncCache()
    }

    func recordSyncEntryDeletion(historyID: String, now: Int64) throws {
        guard let info = try syncableContentHash(for: historyID) else { return }
        let memberLists = try db.rows("SELECT list_id FROM history_list_members WHERE history_id=?", [.text(historyID)]).compactMap { $0["list_id"]?.text }
        let hasSyncRow = try db.scalar("SELECT COUNT(*) FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]) > 0
        guard info.favorite || !memberLists.isEmpty || hasSyncRow else { return }

        let existing = try db.rows("SELECT favorite_updated_at,title,title_updated_at,title_updated_by,deleted_at FROM history_entry_sync WHERE content_hash=?", [.text(info.hash)]).first
        let prevFav = existing?["favorite_updated_at"]?.int ?? 0
        let prevDel = existing?["deleted_at"]?.int ?? 0
        let ts = nextSyncTimestamp(now: now, previous: max(prevFav, prevDel))
        try db.execute("""
            INSERT INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
            VALUES(?,0,?,?,?,?,?,?,?)
            ON CONFLICT(content_hash) DO UPDATE SET
                favorite=0,
                favorite_updated_at=excluded.favorite_updated_at,
                favorite_updated_by=excluded.favorite_updated_by,
                deleted_at=excluded.deleted_at,
                deleted_by=excluded.deleted_by
            """, [
                .text(info.hash), .integer(ts), .text(syncActorID),
                .text(existing?["title"]?.text ?? info.title),
                .integer(existing?["title_updated_at"]?.int ?? 0),
                .text(existing?["title_updated_by"]?.text ?? ""),
                .integer(ts), .text(syncActorID),
            ])
        for listID in memberLists {
            try recordSyncMembership(historyID: historyID, listID: listID, present: false, position: 0, now: ts)
        }
        invalidateCollectionSyncCache()
    }

    private func backfillCollectionSyncIfNeeded(now: Int64) throws {
        guard !collectionSyncBackfilled else { return }
        collectionSyncBackfilled = true
        let missingLists = try db.rows("""
            SELECT l.id,l.name,l.position,l.created_at,l.updated_at
            FROM history_lists l
            LEFT JOIN history_list_sync s ON s.list_id=l.id
            WHERE s.list_id IS NULL
            """)
        let missingEntries = try db.rows("""
            SELECT DISTINCT h.id,h.content_hash,h.favorite,h.title,h.last_used
            FROM history h
            LEFT JOIN history_entry_sync s ON s.content_hash=h.content_hash
            LEFT JOIN history_list_members m ON m.history_id=h.id
            LEFT JOIN finder_history f ON f.history_id=h.id
            WHERE f.history_id IS NULL AND s.content_hash IS NULL AND (h.favorite=1 OR m.history_id IS NOT NULL)
            """)
        let missingMembers = try db.rows("""
            SELECT m.list_id,h.content_hash,m.position,m.added_at
            FROM history_list_members m
            JOIN history h ON h.id=m.history_id
            LEFT JOIN finder_history f ON f.history_id=h.id
            LEFT JOIN history_member_sync s ON s.list_id=m.list_id AND s.content_hash=h.content_hash
            WHERE f.history_id IS NULL AND s.list_id IS NULL
            """)
        guard !missingLists.isEmpty || !missingEntries.isEmpty || !missingMembers.isEmpty else { return }
        try db.transaction {
            for row in missingLists {
                guard let id = row["id"]?.text, let name = row["name"]?.text else { continue }
                let pos = max(0, row["position"]?.int ?? 0)
                let created = max(1, row["created_at"]?.int ?? now)
                let updated = max(1, row["updated_at"]?.int ?? created)
                try db.execute("""
                    INSERT OR IGNORE INTO history_list_sync(list_id,name,position,created_at,updated_at,updated_by,deleted)
                    VALUES(?,?,?,?,?,?,0)
                    """, [.text(id), .text(name), .integer(pos), .integer(created), .integer(updated), .text(syncActorID)])
            }
            for row in missingEntries {
                guard let hash = row["content_hash"]?.text, Self.isHex64(hash) else { continue }
                let fav = row["favorite"]?.int == 1
                let title = row["title"]?.text ?? ""
                let baseTs = max(1, row["last_used"]?.int ?? now)
                try db.execute("""
                    INSERT OR IGNORE INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
                    VALUES(?,?,?,?,?,?,?,0,'')
                    """, [
                        .text(hash), .integer(fav ? 1 : 0), .integer(fav ? baseTs : 0), .text(fav ? syncActorID : ""),
                        .text(title), .integer(title.isEmpty ? 0 : baseTs), .text(title.isEmpty ? "" : syncActorID),
                    ])
            }
            for row in missingMembers {
                guard let listID = row["list_id"]?.text, let hash = row["content_hash"]?.text, Self.isHex64(hash) else { continue }
                let pos = max(0, row["position"]?.int ?? 0)
                let added = max(1, row["added_at"]?.int ?? now)
                try db.execute("""
                    INSERT OR IGNORE INTO history_member_sync(list_id,content_hash,present,position,updated_at,updated_by)
                    VALUES(?,?,1,?,?,?)
                    """, [.text(listID), .text(hash), .integer(pos), .integer(added), .text(syncActorID)])
            }
        }
    }

    public func collectionSyncDigest() throws -> String {
        if let cachedCollectionDigest { return cachedCollectionDigest }
        let now = try instant()
        try backfillCollectionSyncIfNeeded(now: now.wallMilliseconds)

        let listRows = try db.rows("""
            SELECT list_id,name,position,created_at,updated_at,updated_by,deleted
            FROM history_list_sync ORDER BY list_id
            """)
        var lists: [SyncedClipboardList] = []
        lists.reserveCapacity(listRows.count)
        for row in listRows {
            guard let id = row["list_id"]?.text else { continue }
            lists.append(SyncedClipboardList(
                id: id,
                name: row["name"]?.text ?? "",
                position: max(0, row["position"]?.int ?? 0),
                createdAtMs: max(0, row["created_at"]?.int ?? 0),
                updatedAtMs: max(0, row["updated_at"]?.int ?? 0),
                updatedBy: row["updated_by"]?.text ?? "",
                deleted: row["deleted"]?.int == 1
            ))
        }

        let memberRows = try db.rows("""
            SELECT list_id,content_hash,present,position,updated_at,updated_by
            FROM history_member_sync ORDER BY content_hash,list_id
            """)
        var membershipsByHash: [String: [SyncedClipboardMembership]] = [:]
        for row in memberRows {
            guard let listID = row["list_id"]?.text, let hash = row["content_hash"]?.text else { continue }
            membershipsByHash[hash, default: []].append(SyncedClipboardMembership(
                listID: listID,
                present: row["present"]?.int == 1,
                position: max(0, row["position"]?.int ?? 0),
                updatedAtMs: max(0, row["updated_at"]?.int ?? 0),
                updatedBy: row["updated_by"]?.text ?? ""
            ))
        }

        let entryRows = try db.rows("""
            SELECT content_hash,favorite,favorite_updated_at,favorite_updated_by,
                   title,title_updated_at,title_updated_by,deleted_at,deleted_by
            FROM history_entry_sync
            ORDER BY content_hash
            """)
        var entries: [SyncedClipboardEntry] = []
        entries.reserveCapacity(entryRows.count)
        for row in entryRows {
            guard let hash = row["content_hash"]?.text, Self.isHex64(hash) else { continue }
            entries.append(SyncedClipboardEntry(
                contentHash: hash,
                title: row["title"]?.text ?? "",
                titleUpdatedAtMs: max(0, row["title_updated_at"]?.int ?? 0),
                titleUpdatedBy: row["title_updated_by"]?.text ?? "",
                favorite: row["favorite"]?.int == 1,
                favoriteUpdatedAtMs: max(0, row["favorite_updated_at"]?.int ?? 0),
                favoriteUpdatedBy: row["favorite_updated_by"]?.text ?? "",
                deletedAtMs: max(0, row["deleted_at"]?.int ?? 0),
                deletedBy: row["deleted_by"]?.text ?? "",
                memberships: membershipsByHash[hash] ?? []
            ))
        }

        let digest = ClipboardCollectionSyncCodec.digest(lists: lists, entries: entries)
        cachedCollectionDigest = digest
        return digest
    }

    public func collectionSyncSnapshot(includePayloads: Bool = true) throws -> ClipboardCollectionSyncSnapshot {
        let now = try instant()
        try backfillCollectionSyncIfNeeded(now: now.wallMilliseconds)

        let listRows = try db.rows("""
            SELECT list_id,name,position,created_at,updated_at,updated_by,deleted
            FROM history_list_sync ORDER BY list_id
            """)
        var lists: [SyncedClipboardList] = []
        var activeListIDs = Set<String>()
        for row in listRows {
            guard let id = row["list_id"]?.text else { continue }
            let deleted = row["deleted"]?.int == 1
            let item = SyncedClipboardList(
                id: id,
                name: row["name"]?.text ?? "",
                position: max(0, row["position"]?.int ?? 0),
                createdAtMs: max(0, row["created_at"]?.int ?? 0),
                updatedAtMs: max(0, row["updated_at"]?.int ?? 0),
                updatedBy: row["updated_by"]?.text ?? "",
                deleted: deleted
            )
            lists.append(item)
            if !deleted { activeListIDs.insert(id) }
        }

        let memberRows = try db.rows("""
            SELECT list_id,content_hash,present,position,updated_at,updated_by
            FROM history_member_sync ORDER BY content_hash,list_id
            """)
        var membershipsByHash: [String: [SyncedClipboardMembership]] = [:]
        for row in memberRows {
            guard let listID = row["list_id"]?.text, let hash = row["content_hash"]?.text else { continue }
            membershipsByHash[hash, default: []].append(SyncedClipboardMembership(
                listID: listID,
                present: row["present"]?.int == 1,
                position: max(0, row["position"]?.int ?? 0),
                updatedAtMs: max(0, row["updated_at"]?.int ?? 0),
                updatedBy: row["updated_by"]?.text ?? ""
            ))
        }

        let entryRows = try db.rows("""
            SELECT s.content_hash,s.favorite,s.favorite_updated_at,s.favorite_updated_by,
                   s.title,s.title_updated_at,s.title_updated_by,s.deleted_at,s.deleted_by,
                   h.id AS history_id,h.last_used,h.source_app_id
            FROM history_entry_sync s
            LEFT JOIN history h ON h.content_hash=s.content_hash
            ORDER BY s.content_hash
            """)
        var activeHistoryIDs: [String] = []
        for row in entryRows {
            guard let hash = row["content_hash"]?.text, Self.isHex64(hash),
                  let historyID = row["history_id"]?.text else { continue }
            let favorite = row["favorite"]?.int == 1
            let memberships = membershipsByHash[hash] ?? []
            if favorite || memberships.contains(where: { $0.present && activeListIDs.contains($0.listID) }) {
                activeHistoryIDs.append(historyID)
            }
        }
        var repsByHistoryID: [String: [[String: SQLiteValue]]] = [:]
        if !activeHistoryIDs.isEmpty {
            for chunkStart in stride(from: 0, to: activeHistoryIDs.count, by: 400) {
                let slice = Array(activeHistoryIDs[chunkStart..<min(activeHistoryIDs.count, chunkStart + 400)])
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let batch = try db.rows("""
                    SELECT o.history_id,r.type,r.hash,r.size,b.hash AS blob_present
                    FROM representations r
                    JOIN offers o ON o.id=r.offer_id
                    LEFT JOIN blobs b ON b.hash=r.hash
                    WHERE o.history_id IN (\(placeholders))
                    GROUP BY o.history_id,r.type
                    ORDER BY o.history_id,r.type
                    """, slice.map(SQLiteValue.text))
                for rep in batch {
                    guard let hid = rep["history_id"]?.text else { continue }
                    repsByHistoryID[hid, default: []].append(rep)
                }
            }
        }

        var entries: [SyncedClipboardEntry] = []
        entries.reserveCapacity(entryRows.count)
        for row in entryRows {
            guard let hash = row["content_hash"]?.text, Self.isHex64(hash) else { continue }
            let favorite = row["favorite"]?.int == 1
            let memberships = membershipsByHash[hash] ?? []
            let isActive = favorite || memberships.contains(where: { $0.present && activeListIDs.contains($0.listID) })
            var formats: [SyncedClipboardFormat] = []
            var inlinePayloads: [String: String] = [:]

            if isActive, let historyID = row["history_id"]?.text, let repRows = repsByHistoryID[historyID] {
                var totalSize = 0
                var allLocal = true
                for rep in repRows {
                    guard let type = rep["type"]?.text,
                          ClipboardCollectionSyncCodec.syncableTypes.contains(type),
                          let blobHash = rep["hash"]?.text, Self.isHex64(blobHash),
                          let size = rep["size"]?.int, size >= 0,
                          size <= Int64(ClipboardCollectionSyncMessage.maximumBlobBytes) else { continue }
                    formats.append(SyncedClipboardFormat(type: type, byteCount: Int(size), sha256: blobHash))
                    totalSize += Int(size)
                    if rep["blob_present"]?.text == nil { allLocal = false }
                }
                if includePayloads, allLocal, !formats.isEmpty,
                   totalSize <= ClipboardCollectionSyncMessage.maximumInlineEntryBytes {
                    var loaded: [String: String] = [:]
                    var ok = true
                    for format in formats {
                        if let raw = try readVerifiedBlobBytes(hash: format.sha256, expectedSize: format.byteCount) {
                            loaded[format.type] = raw.base64EncodedString()
                        } else {
                            ok = false
                            break
                        }
                    }
                    if ok { inlinePayloads = loaded }
                }
            }

            entries.append(SyncedClipboardEntry(
                contentHash: hash,
                title: row["title"]?.text ?? "",
                titleUpdatedAtMs: max(0, row["title_updated_at"]?.int ?? 0),
                titleUpdatedBy: row["title_updated_by"]?.text ?? "",
                favorite: favorite,
                favoriteUpdatedAtMs: max(0, row["favorite_updated_at"]?.int ?? 0),
                favoriteUpdatedBy: row["favorite_updated_by"]?.text ?? "",
                deletedAtMs: max(0, row["deleted_at"]?.int ?? 0),
                deletedBy: row["deleted_by"]?.text ?? "",
                lastUsedMs: max(0, row["last_used"]?.int ?? 0),
                sourceAppID: row["source_app_id"]?.text ?? "",
                memberships: memberships,
                formats: formats,
                inlinePayloads: inlinePayloads
            ))
        }

        let snapshot = ClipboardCollectionSyncSnapshot(lists: lists, entries: entries)
        cachedCollectionDigest = snapshot.digest
        return snapshot
    }

    @discardableResult
    public func mergeCollectionSync(
        lists remoteLists: [SyncedClipboardList],
        entries remoteEntries: [SyncedClipboardEntry],
        peerDeviceID: DeviceID
    ) throws -> ClipboardCollectionMergeResult {
        let now = try instant()
        try backfillCollectionSyncIfNeeded(now: now.wallMilliseconds)
        var changed = false
        var touchedHashes = Set<String>()
        var touchedLists = Set<String>()
        var createdInlineBlobs = false

        try db.transaction {
            // 1. Merge list metadata & tombstones.
            for remote in remoteLists {
                try remote.validate()
                let existing = try db.rows(
                    "SELECT name,position,created_at,updated_at,updated_by,deleted FROM history_list_sync WHERE list_id=?",
                    [.text(remote.id)]
                ).first
                if let existing {
                    let localAt = existing["updated_at"]?.int ?? 0
                    let localBy = existing["updated_by"]?.text ?? ""
                    if ClipboardCollectionSyncCodec.isNewer(
                        candidateMs: remote.updatedAtMs, candidateBy: remote.updatedBy,
                        than: localAt, existingBy: localBy
                    ) {
                        let existingCreated = existing["created_at"]?.int ?? remote.createdAtMs
                        let created = existingCreated > 0 && remote.createdAtMs > 0
                            ? min(existingCreated, remote.createdAtMs)
                            : max(existingCreated, remote.createdAtMs)
                        try db.execute("""
                            UPDATE history_list_sync
                            SET name=?,position=?,created_at=?,updated_at=?,updated_by=?,deleted=?
                            WHERE list_id=?
                            """, [
                                .text(remote.name), .integer(remote.position), .integer(created),
                                .integer(remote.updatedAtMs), .text(remote.updatedBy),
                                .integer(remote.deleted ? 1 : 0), .text(remote.id),
                            ])
                        changed = true
                        touchedLists.insert(remote.id)
                    }
                } else {
                    try db.execute("""
                        INSERT INTO history_list_sync(list_id,name,position,created_at,updated_at,updated_by,deleted)
                        VALUES(?,?,?,?,?,?,?)
                        """, [
                            .text(remote.id), .text(remote.name), .integer(remote.position),
                            .integer(remote.createdAtMs > 0 ? remote.createdAtMs : now.wallMilliseconds),
                            .integer(remote.updatedAtMs), .text(remote.updatedBy),
                            .integer(remote.deleted ? 1 : 0),
                        ])
                    changed = true
                    touchedLists.insert(remote.id)
                }
            }

            // Materialize history_lists from history_list_sync.
            let syncLists = try db.rows(
                "SELECT list_id,name,position,created_at,updated_at,deleted FROM history_list_sync ORDER BY position,list_id"
            )
            var activeLists = Set<String>()
            var livePosition: Int64 = 0
            for row in syncLists {
                guard let id = row["list_id"]?.text else { continue }
                let deleted = row["deleted"]?.int == 1
                if deleted {
                    if try db.scalar("SELECT COUNT(*) FROM history_lists WHERE id=?", [.text(id)]) > 0 {
                        try db.execute("DELETE FROM history_list_members WHERE list_id=?", [.text(id)])
                        try db.execute("DELETE FROM history_lists WHERE id=?", [.text(id)])
                        changed = true
                    }
                } else {
                    activeLists.insert(id)
                    let name = row["name"]?.text ?? ""
                    guard !name.isEmpty else { continue }
                    let created = row["created_at"]?.int ?? now.wallMilliseconds
                    let updated = row["updated_at"]?.int ?? created
                    try db.execute("""
                        INSERT INTO history_lists(id,name,position,created_at,updated_at)
                        VALUES(?,?,?,?,?)
                        ON CONFLICT(id) DO UPDATE SET
                            name=excluded.name,
                            position=excluded.position,
                            updated_at=MAX(history_lists.updated_at, excluded.updated_at)
                        """, [.text(id), .text(name), .integer(livePosition), .integer(created), .integer(updated)])
                    livePosition += 1
                }
            }

            // 2. Merge entry LWW state, memberships, and payloads.
            for remote in remoteEntries {
                try remote.validate()
                let existing = try db.rows("""
                    SELECT favorite,favorite_updated_at,favorite_updated_by,
                           title,title_updated_at,title_updated_by,
                           deleted_at,deleted_by
                    FROM history_entry_sync WHERE content_hash=?
                    """, [.text(remote.contentHash)]).first

                var favorite = existing?["favorite"]?.int == 1
                var favoriteAt = existing?["favorite_updated_at"]?.int ?? 0
                var favoriteBy = existing?["favorite_updated_by"]?.text ?? ""
                var title = existing?["title"]?.text ?? ""
                var titleAt = existing?["title_updated_at"]?.int ?? 0
                var titleBy = existing?["title_updated_by"]?.text ?? ""
                var deletedAt = existing?["deleted_at"]?.int ?? 0
                var deletedBy = existing?["deleted_by"]?.text ?? ""
                var entryChanged = existing == nil

                if ClipboardCollectionSyncCodec.isNewer(
                    candidateMs: remote.favoriteUpdatedAtMs, candidateBy: remote.favoriteUpdatedBy,
                    than: favoriteAt, existingBy: favoriteBy
                ) {
                    favorite = remote.favorite
                    favoriteAt = remote.favoriteUpdatedAtMs
                    favoriteBy = remote.favoriteUpdatedBy
                    entryChanged = true
                }
                if ClipboardCollectionSyncCodec.isNewer(
                    candidateMs: remote.titleUpdatedAtMs, candidateBy: remote.titleUpdatedBy,
                    than: titleAt, existingBy: titleBy
                ) {
                    title = remote.title
                    titleAt = remote.titleUpdatedAtMs
                    titleBy = remote.titleUpdatedBy
                    entryChanged = true
                }
                if ClipboardCollectionSyncCodec.isNewer(
                    candidateMs: remote.deletedAtMs, candidateBy: remote.deletedBy,
                    than: deletedAt, existingBy: deletedBy
                ) {
                    deletedAt = remote.deletedAtMs
                    deletedBy = remote.deletedBy
                    entryChanged = true
                }

                if entryChanged {
                    try db.execute("""
                        INSERT INTO history_entry_sync(content_hash,favorite,favorite_updated_at,favorite_updated_by,title,title_updated_at,title_updated_by,deleted_at,deleted_by)
                        VALUES(?,?,?,?,?,?,?,?,?)
                        ON CONFLICT(content_hash) DO UPDATE SET
                            favorite=excluded.favorite,
                            favorite_updated_at=excluded.favorite_updated_at,
                            favorite_updated_by=excluded.favorite_updated_by,
                            title=excluded.title,
                            title_updated_at=excluded.title_updated_at,
                            title_updated_by=excluded.title_updated_by,
                            deleted_at=excluded.deleted_at,
                            deleted_by=excluded.deleted_by
                        """, [
                            .text(remote.contentHash),
                            .integer(favorite ? 1 : 0), .integer(favoriteAt), .text(favoriteBy),
                            .text(title), .integer(titleAt), .text(titleBy),
                            .integer(deletedAt), .text(deletedBy),
                        ])
                    changed = true
                    touchedHashes.insert(remote.contentHash)
                }

                for membership in remote.memberships {
                    let localMember = try db.rows(
                        "SELECT present,position,updated_at,updated_by FROM history_member_sync WHERE list_id=? AND content_hash=?",
                        [.text(membership.listID), .text(remote.contentHash)]
                    ).first
                    let localAt = localMember?["updated_at"]?.int ?? 0
                    let localBy = localMember?["updated_by"]?.text ?? ""
                    if localMember == nil || ClipboardCollectionSyncCodec.isNewer(
                        candidateMs: membership.updatedAtMs, candidateBy: membership.updatedBy,
                        than: localAt, existingBy: localBy
                    ) {
                        try db.execute("""
                            INSERT INTO history_member_sync(list_id,content_hash,present,position,updated_at,updated_by)
                            VALUES(?,?,?,?,?,?)
                            ON CONFLICT(list_id,content_hash) DO UPDATE SET
                                present=excluded.present,
                                position=excluded.position,
                                updated_at=excluded.updated_at,
                                updated_by=excluded.updated_by
                            """, [
                                .text(membership.listID), .text(remote.contentHash),
                                .integer(membership.present ? 1 : 0), .integer(membership.position),
                                .integer(membership.updatedAtMs), .text(membership.updatedBy),
                            ])
                        changed = true
                        touchedHashes.insert(remote.contentHash)
                    }
                }

                // Determine if this entry is currently active in favorites or any non-deleted list.
                let activeMemberships = try db.rows(
                    "SELECT list_id,position FROM history_member_sync WHERE content_hash=? AND present=1",
                    [.text(remote.contentHash)]
                ).filter { row in
                    guard let listID = row["list_id"]?.text else { return false }
                    return activeLists.contains(listID)
                }
                let isActive = favorite || !activeMemberships.isEmpty

                if isActive {
                    let historyID = try ensureHistoryRowForSyncedEntry(
                        remote: remote,
                        peerDeviceID: peerDeviceID,
                        now: now.wallMilliseconds,
                        wroteBlobs: &createdInlineBlobs
                    )
                    if let historyID {
                        try applySyncedEntryProjection(
                            historyID: historyID,
                            contentHash: remote.contentHash,
                            favorite: favorite,
                            title: title,
                            activeLists: activeLists,
                            now: now.wallMilliseconds
                        )
                    }
                } else if let historyRow = try db.rows(
                    "SELECT id,last_used FROM history WHERE content_hash=?",
                    [.text(remote.contentHash)]
                ).first, let historyID = historyRow["id"]?.text {
                    let localLastUsed = historyRow["last_used"]?.int ?? 0
                    if deletedAt > 0 && deletedAt >= localLastUsed {
                        try delete(historyID)
                        try dropOrphanBlobs()
                        changed = true
                    } else {
                        try applySyncedEntryProjection(
                            historyID: historyID,
                            contentHash: remote.contentHash,
                            favorite: false,
                            title: title,
                            activeLists: activeLists,
                            now: now.wallMilliseconds
                        )
                    }
                }
            }

            // If newly arrived lists were created after their members arrived on an earlier page,
            // materialize memberships for those lists too.
            for listID in touchedLists where activeLists.contains(listID) {
                let members = try db.rows(
                    "SELECT content_hash,position FROM history_member_sync WHERE list_id=? AND present=1 ORDER BY position,content_hash",
                    [.text(listID)]
                )
                for (idx, row) in members.enumerated() {
                    guard let hash = row["content_hash"]?.text,
                          let historyID = try db.rows("SELECT id FROM history WHERE content_hash=?", [.text(hash)]).first?["id"]?.text else { continue }
                    try db.execute("""
                        INSERT INTO history_list_members(list_id,history_id,position,added_at)
                        VALUES(?,?,?,?)
                        ON CONFLICT(list_id,history_id) DO UPDATE SET position=excluded.position
                        """, [.text(listID), .text(historyID), .integer(Int64(idx)), .integer(now.wallMilliseconds)])
                }
            }

            // Compact member positions for every active list touched.
            if !touchedLists.isEmpty || !touchedHashes.isEmpty {
                for listID in activeLists.sorted() {
                    let ordered = try db.rows(
                        "SELECT history_id FROM history_list_members WHERE list_id=? ORDER BY position,history_id",
                        [.text(listID)]
                    )
                    for (index, row) in ordered.enumerated() {
                        guard let memberID = row["history_id"]?.text else { continue }
                        try db.execute(
                            "UPDATE history_list_members SET position=? WHERE list_id=? AND history_id=?",
                            [.integer(Int64(index)), .text(listID), .text(memberID)]
                        )
                    }
                }
            }
        }

        if changed || createdInlineBlobs {
            invalidateCollectionSyncCache()
            try? sweepFiles()
            bestEffortPostWriteMaintenance()
        }

        let missing = try missingCollectionBlobs()
        return ClipboardCollectionMergeResult(changed: changed, missingBlobs: missing)
    }

    private func ensureHistoryRowForSyncedEntry(
        remote: SyncedClipboardEntry,
        peerDeviceID: DeviceID,
        now: Int64,
        wroteBlobs: inout Bool
    ) throws -> String? {
        let existingID = try db.rows("SELECT id FROM history WHERE content_hash=?", [.text(remote.contentHash)]).first?["id"]?.text
        let historyID: String
        if let existingID {
            historyID = existingID
        } else {
            guard !remote.formats.isEmpty else { return nil }
            historyID = UUID().uuidString
            let lastUsed = remote.lastUsedMs > 0 ? remote.lastUsedMs : now
            let sourceApp = String(remote.sourceAppID.prefix(255))
            try db.execute(
                "INSERT INTO history(id,content_hash,last_used,preview,favorite,offline_favorite,title,source_app_id) VALUES(?,?,?,'',0,0,'',?)",
                [.text(historyID), .text(remote.contentHash), .integer(lastUsed), .text(sourceApp)]
            )
        }

        // Ensure an offer + representations exist for this history row so availability & prepare work.
        let hasOffers = try db.scalar("SELECT COUNT(*) FROM offers WHERE history_id=?", [.text(historyID)]) > 0
        if !hasOffers && !remote.formats.isEmpty {
            let offerID = UUID().uuidString
            // Synced collection entries use withdrawn=1 so they never consume active 10-minute
            // real-time offer slots while remaining protected by favorite/list membership.
            try db.execute(
                "INSERT INTO offers(id,history_id,source,retention,withdrawn) VALUES(?,?,?,?,1)",
                [.text(offerID), .text(historyID), .blob(Data(peerDeviceID.spkiSHA256)), .integer(600_000)]
            )
            for format in remote.formats {
                try db.execute(
                    "INSERT INTO representations(offer_id,type,blob_id,hash,size,inline_offer) VALUES(?,?,?,?,?,NULL)",
                    [.text(offerID), .text(format.type), .text(UUID().uuidString), .text(format.sha256), .integer(Int64(format.byteCount))]
                )
            }
        }

        // Persist any validated inline payloads right away.
        for format in remote.formats {
            guard let b64 = remote.inlinePayloads[format.type],
                  let payload = Data(base64Encoded: b64),
                  let shaData = Data(hex: format.sha256) else { continue }
            let alreadyLocal = try db.scalar("SELECT COUNT(*) FROM blobs WHERE hash=?", [.text(format.sha256)]) > 0
            if !alreadyLocal {
                let rep = try ClipboardRepresentation(
                    type: format.type,
                    blobID: UUID(),
                    byteCount: format.byteCount,
                    sha256: shaData
                )
                try saveBlob(rep, bytes: payload)
                wroteBlobs = true
            }
            if format.type == "public.utf8-plain-text" {
                let existingPreview = try db.rows("SELECT preview FROM history WHERE id=?", [.text(historyID)]).first?["preview"]?.text ?? ""
                if existingPreview.isEmpty {
                    try indexText(payload, for: historyID)
                }
            }
        }

        return historyID
    }

    private func applySyncedEntryProjection(
        historyID: String,
        contentHash: String,
        favorite: Bool,
        title: String,
        activeLists: Set<String>,
        now: Int64
    ) throws {
        try db.execute(
            "UPDATE history SET favorite=?,offline_favorite=CASE WHEN ?=0 THEN 0 ELSE offline_favorite END,title=? WHERE id=?",
            [.integer(favorite ? 1 : 0), .integer(favorite ? 1 : 0), .text(title), .text(historyID)]
        )
        try replaceTitleFTS(for: historyID, title: title)

        let syncMemberships = try db.rows(
            "SELECT list_id,present,position FROM history_member_sync WHERE content_hash=?",
            [.text(contentHash)]
        )
        for row in syncMemberships {
            guard let listID = row["list_id"]?.text else { continue }
            let present = row["present"]?.int == 1 && activeLists.contains(listID)
            let position = max(0, row["position"]?.int ?? 0)
            if present {
                try db.execute("""
                    INSERT INTO history_list_members(list_id,history_id,position,added_at)
                    VALUES(?,?,?,?)
                    ON CONFLICT(list_id,history_id) DO UPDATE SET position=excluded.position
                    """, [.text(listID), .text(historyID), .integer(position), .integer(now)])
            } else {
                try db.execute(
                    "DELETE FROM history_list_members WHERE list_id=? AND history_id=?",
                    [.text(listID), .text(historyID)]
                )
            }
        }
    }

    public func missingCollectionBlobs() throws -> [CollectionBlobTarget] {
        if let cachedMissingBlobs { return cachedMissingBlobs }
        let rows = try db.rows("""
            SELECT DISTINCT h.content_hash,r.type,r.size,r.hash
            FROM history h
            JOIN offers o ON o.history_id=h.id
            JOIN representations r ON r.offer_id=o.id
            LEFT JOIN blobs b ON b.hash=r.hash
            LEFT JOIN history_list_members m ON m.history_id=h.id
            WHERE b.hash IS NULL
              AND (h.favorite=1 OR m.history_id IS NOT NULL)
            ORDER BY h.last_used DESC,h.content_hash,r.type
            """)
        var targets: [CollectionBlobTarget] = []
        var seen = Set<String>()
        for row in rows {
            guard let contentHash = row["content_hash"]?.text, Self.isHex64(contentHash),
                  let type = row["type"]?.text, ClipboardCollectionSyncCodec.syncableTypes.contains(type),
                  let sha256 = row["hash"]?.text, Self.isHex64(sha256),
                  let size = row["size"]?.int, size >= 0,
                  size <= Int64(ClipboardCollectionSyncMessage.maximumBlobBytes) else { continue }
            let key = "\(contentHash)|\(type)"
            guard seen.insert(key).inserted else { continue }
            targets.append(CollectionBlobTarget(
                contentHash: contentHash,
                type: type,
                byteCount: Int(size),
                sha256: sha256
            ))
        }
        cachedMissingBlobs = targets
        return targets
    }

    public func readCollectionBlobChunk(
        contentHash: String,
        type: String,
        offset: UInt32,
        maxLength: Int = ClipboardCollectionSyncMessage.maximumChunkBytes
    ) throws -> CollectionBlobChunkData? {
        guard Self.isHex64(contentHash),
              ClipboardCollectionSyncCodec.syncableTypes.contains(type),
              (1...ClipboardCollectionSyncMessage.maximumChunkBytes).contains(maxLength) else {
            return nil
        }
        // Only serve blobs belonging to currently protected (favorite/list) entries.
        guard let row = try db.rows("""
            SELECT r.hash,r.size,b.inline_data
            FROM history h
            JOIN offers o ON o.history_id=h.id
            JOIN representations r ON r.offer_id=o.id
            JOIN blobs b ON b.hash=r.hash
            LEFT JOIN history_list_members m ON m.history_id=h.id
            WHERE h.content_hash=? AND r.type=?
              AND (h.favorite=1 OR m.history_id IS NOT NULL)
            LIMIT 1
            """, [.text(contentHash), .text(type)]).first,
              let sha = row["hash"]?.text, Self.isHex64(sha),
              let total = row["size"]?.int, total >= 0,
              total <= Int64(ClipboardCollectionSyncMessage.maximumBlobBytes) else {
            return nil
        }
        let start = Int(offset)
        guard start <= Int(total) else { return nil }
        let chunkLen = min(maxLength, Int(total) - start)
        let chunkBytes: Data
        if let inline = row["inline_data"]?.bytes {
            guard inline.count == Int(total) else { return nil }
            chunkBytes = inline.subdata(in: start..<(start + chunkLen))
        } else {
            let url = blobDirectory.appendingPathComponent(sha)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(start))
            chunkBytes = (try handle.read(upToCount: chunkLen)) ?? Data()
            guard chunkBytes.count == chunkLen else { return nil }
        }
        let isFinal = (start + chunkBytes.count) == Int(total)
        return CollectionBlobChunkData(
            contentHash: contentHash,
            type: type,
            offset: offset,
            totalBytes: Int(total),
            sha256: sha,
            data: chunkBytes,
            final: isFinal
        )
    }

    @discardableResult
    public func commitCollectionBlob(
        contentHash: String,
        type: String,
        expectedSHA256: String,
        bytes: Data
    ) throws -> Bool {
        guard Self.isHex64(contentHash),
              Self.isHex64(expectedSHA256),
              ClipboardCollectionSyncCodec.syncableTypes.contains(type),
              bytes.count <= ClipboardCollectionSyncMessage.maximumBlobBytes else {
            throw ClipboardCollectionSyncError.malformed
        }
        let actualSHA = Data(SHA256.hash(data: bytes)).hex
        guard actualSHA == expectedSHA256, let shaData = Data(hex: expectedSHA256) else {
            throw ClipboardCollectionSyncError.hashMismatch
        }
        guard let row = try db.rows("""
            SELECT h.id,r.size
            FROM history h
            JOIN offers o ON o.history_id=h.id
            JOIN representations r ON r.offer_id=o.id
            WHERE h.content_hash=? AND r.type=? AND r.hash=?
            LIMIT 1
            """, [.text(contentHash), .text(type), .text(expectedSHA256)]).first,
              let historyID = row["id"]?.text,
              let expectedSize = row["size"]?.int,
              Int(expectedSize) == bytes.count else {
            return false
        }
        let rep = try ClipboardRepresentation(
            type: type,
            blobID: UUID(),
            byteCount: bytes.count,
            sha256: shaData
        )
        try db.transaction {
            try saveBlob(rep, bytes: bytes)
            if type == "public.utf8-plain-text" {
                try indexText(bytes, for: historyID)
            }
        }
        invalidateCollectionSyncCache()
        bestEffortPostWriteMaintenance()
        return true
    }

    private func readVerifiedBlobBytes(hash: String, expectedSize: Int) throws -> Data? {
        guard let row = try db.rows("SELECT size,inline_data FROM blobs WHERE hash=?", [.text(hash)]).first,
              let size = row["size"]?.int, Int(size) == expectedSize else { return nil }
        let data: Data
        if let inline = row["inline_data"]?.bytes {
            data = inline
        } else {
            let url = blobDirectory.appendingPathComponent(hash)
            guard let loaded = try? Data(contentsOf: url), loaded.count == expectedSize else { return nil }
            data = loaded
        }
        guard data.count == expectedSize, Data(SHA256.hash(data: data)).hex == hash else { return nil }
        return data
    }
}
