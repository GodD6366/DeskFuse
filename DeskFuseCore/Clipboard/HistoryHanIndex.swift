import Foundation

/// Session-local candidates for one- and two-Han searches that FTS5 trigram
/// cannot answer. SQLite always verifies the original text before returning a hit.
struct HistoryHanIndex {
    var ready = false
    var pending = Set<Int64>()
    private var termsByRow: [Int64: Set<UInt32>] = [:]
    private var rowsByTerm: [UInt32: Set<Int64>] = [:]
    private var unindexed = Set<Int64>()
    private var postingCount = 0
    private static let postingLimit = 256_000
    private static let rowLimit = 4_096

    private static func isHan(_ value: UInt32) -> Bool {
        (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value)
    }

    static func key(for query: String) -> UInt32? {
        guard (1...2).contains(query.unicodeScalars.count),
              query.unicodeScalars.allSatisfy({ Self.isHan($0.value) }) else { return nil }
        return query.unicodeScalars.reduce(UInt32(0)) { ($0 << 16) | $1.value }
    }

    func candidates(for key: UInt32) -> String? {
        guard ready else { return nil }
        let hits = rowsByTerm[key] ?? []
        // Prefer the sequential scan to thousands of random FTS lookups.
        guard hits.count + unindexed.count + pending.count <= 1_024 else { return nil }
        return Self.json(hits.union(unindexed).union(pending))
    }

    private static func json(_ ids: Set<Int64>) -> String {
        "[" + ids.map { String($0) }.joined(separator: ",") + "]"
    }

    mutating func refresh(_ db: HistorySQLite) throws {
        if !ready {
            let rows = try db.rows("SELECT rowid AS rid FROM history")
            pending.formUnion(rows.compactMap { $0["rid"]?.int })
            ready = true
        }
        let ids = Set(pending.prefix(16))
        guard !ids.isEmpty else { return }
        // Zero flags oversized fields. Keep those rows in every candidate set
        // without materializing an entire batch of large blobs as Swift strings.
        let rows = try db.rows("""
            SELECT value AS rid,
                (SELECT iif(length(CAST(text AS BLOB)) > 65536, 0, text) FROM history_fts WHERE rowid=batch.value) AS body,
                (SELECT title FROM history_title_fts WHERE rowid=batch.value) AS title,
                (SELECT iif(length(CAST(text AS BLOB)) > 65536, 0, text) FROM history_ocr_fts WHERE rowid=batch.value) AS ocr
            FROM json_each(?) AS batch
            """, [.text(Self.json(ids))])
        for row in rows {
            guard let id = row["rid"]?.int else { throw HistoryError.invalidData }
            if let old = termsByRow.removeValue(forKey: id) {
                postingCount -= old.count
                for term in old {
                    rowsByTerm[term]?.remove(id)
                    if rowsByTerm[term]?.isEmpty == true { rowsByTerm.removeValue(forKey: term) }
                }
            }
            unindexed.remove(id)
            pending.remove(id)
            if row["body"]?.int != nil || row["ocr"]?.int != nil {
                unindexed.insert(id)
                continue
            }
            var terms = Set<UInt32>()
            let limit = min(Self.rowLimit, Self.postingLimit - postingCount)
            fields: for field in ["body", "title", "ocr"] {
                guard let text = row[field]?.text else { continue }
                var previous: UInt32 = 0
                for scalar in text.unicodeScalars {
                    let value = scalar.value
                    guard Self.isHan(value) else { previous = 0; continue }
                    terms.insert(value)
                    if previous != 0 { terms.insert((previous << 16) | value) }
                    previous = value
                    if terms.count > limit { break fields }
                }
            }
            if terms.count > limit {
                unindexed.insert(id)
            } else if !terms.isEmpty {
                termsByRow[id] = terms
                postingCount += terms.count
                for term in terms { rowsByTerm[term, default: []].insert(id) }
            }
        }
    }
}
