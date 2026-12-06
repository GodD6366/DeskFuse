import CSQLite
import Foundation

public enum HistoryError: Error, Equatable, Sendable {
    case sqlite(Int32, String)
    case invalidData, missingEntry, missingBlob, immutableConflict, integrityFailure
    case protectedCapacity, protectedEntry, referenceOnly, cancelled, expired, readerLimit, unsafeDirectory
    case alreadyOpen
    case derivedTextCapacity, writerLimit, invalidOffset
}

enum SQLiteValue {
    case text(String), blob(Data), integer(Int64), null
    var text: String? { if case let .text(value) = self { value } else { nil } }
    var bytes: Data? { if case let .blob(value) = self { value } else { nil } }
    var int: Int64? { if case let .integer(value) = self { value } else { nil } }
}

/// Owned exclusively by ClipboardHistoryStore's actor; FULLMUTEX also keeps
/// SQLite's destruction safe if actor deinit runs on a different executor.
final class HistorySQLite {
    private struct CachedStatement {
        let statement: OpaquePointer
        let columns: [String]
    }
    private var handle: OpaquePointer?
    private var statementCache: [String: CachedStatement] = [:]
    private static let maximumCachedStatements = 128
    var isClosed: Bool { handle == nil }
    init(_ path: String) throws {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw HistoryError.sqlite(status, "open")
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=NORMAL")
            try execute("PRAGMA foreign_keys=ON")
            // Keep the WAL bounded even if a caller never runs maintenance.
            try execute("PRAGMA journal_size_limit=16777216")
            try execute("PRAGMA wal_autocheckpoint=256")
            guard sqlite3_create_function_v2(db, "history_contains", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                                            nil, Self.contains, nil, nil, nil) == SQLITE_OK else { throw failure() }
        } catch { close(); throw error }
    }
    private static let contains: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = { context, count, values in
        guard count == 2, let values,
              let v0 = values[0], let v1 = values[1],
              let textPtr = sqlite3_value_text(v0),
              let queryPtr = sqlite3_value_text(v1) else {
            sqlite3_result_int(context, 0); return
        }
        let textLen = Int(sqlite3_value_bytes(v0))
        let queryLen = Int(sqlite3_value_bytes(v1))
        if queryLen == 0 { sqlite3_result_int(context, 1); return }
        if textLen < queryLen { sqlite3_result_int(context, 0); return }

        var isPureASCII = true
        var hasCaseSensitiveNonASCII = false
        var hasASCIIUpperOrLower = false
        var i = 0
        while i < queryLen {
            let b = queryPtr[i]
            if b >= 0x80 {
                isPureASCII = false
                // 3-byte+ UTF-8 sequences in CJK/emoji ranges have no case folding; 2-byte sequences (Latin-1/Cyrillic/Greek) may.
                if b < 0xE0 {
                    hasCaseSensitiveNonASCII = true
                    break
                }
            } else if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                hasASCIIUpperOrLower = true
            }
            i += 1
        }

        if isPureASCII {
            let limit = textLen - queryLen
            let first = queryPtr[0]
            let firstLower = (first >= 65 && first <= 90) ? (first &+ 32) : first
            var pos = 0
            while pos <= limit {
                let c = textPtr[pos]
                let cLower = (c >= 65 && c <= 90) ? (c &+ 32) : c
                if cLower == firstLower {
                    var matched = true
                    var j = 1
                    while j < queryLen {
                        let tb = textPtr[pos + j]
                        let qb = queryPtr[j]
                        let tl = (tb >= 65 && tb <= 90) ? (tb &+ 32) : tb
                        let ql = (qb >= 65 && qb <= 90) ? (qb &+ 32) : qb
                        if tl != ql { matched = false; break }
                        j += 1
                    }
                    if matched {
                        sqlite3_result_int(context, 1)
                        return
                    }
                }
                pos += 1
            }
            sqlite3_result_int(context, 0)
            return
        }

        if !hasCaseSensitiveNonASCII && !hasASCIIUpperOrLower {
            let found = memmem(textPtr, textLen, queryPtr, queryLen) != nil
            sqlite3_result_int(context, found ? 1 : 0)
            return
        }

        let text = String(decoding: UnsafeBufferPointer(start: textPtr, count: textLen), as: UTF8.self)
        let query = String(decoding: UnsafeBufferPointer(start: queryPtr, count: queryLen), as: UTF8.self)
        sqlite3_result_int(context, text.range(of: query, options: .caseInsensitive) == nil ? 0 : 1)
    }
    deinit { close() }
    func close() {
        clearStatementCache()
        if let handle { sqlite3_close(handle); self.handle = nil }
    }

    func clearStatementCache() {
        for entry in statementCache.values {
            sqlite3_finalize(entry.statement)
        }
        statementCache.removeAll()
    }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws { _ = try rows(sql, values) }

    private func prepareCached(_ sql: String) throws -> (statement: OpaquePointer, columns: [String], cacheable: Bool) {
        guard let handle else { throw HistoryError.cancelled }
        if let cached = statementCache[sql] {
            sqlite3_reset(cached.statement)
            sqlite3_clear_bindings(cached.statement)
            return (cached.statement, cached.columns, true)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        let colCount = sqlite3_column_count(statement)
        var columns: [String] = []
        columns.reserveCapacity(Int(colCount))
        for index in 0..<colCount {
            columns.append(String(cString: sqlite3_column_name(statement, index)))
        }
        // Cache parameterized/static queries; skip dynamic IN (...) or PRAGMA statements with variable literals.
        let isCacheable = sql.utf8.count <= 768 && !sql.contains(" IN (") && !sql.hasPrefix("PRAGMA ")
        if isCacheable {
            if statementCache.count >= Self.maximumCachedStatements {
                clearStatementCache()
            }
            statementCache[sql] = CachedStatement(statement: statement, columns: columns)
        }
        return (statement, columns, isCacheable)
    }

    func rows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let prepared = try prepareCached(sql)
        let statement = prepared.statement
        let columns = prepared.columns
        defer {
            if prepared.cacheable {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            } else {
                sqlite3_finalize(statement)
            }
        }
        guard sqlite3_bind_parameter_count(statement) == values.count else { throw HistoryError.invalidData }
        // Standard SQLite ABI sentinel: SQLite copies bound Swift storage before
        // returning. No pointer survives its withCString/withUnsafeBytes scope.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case let .text(text):
                status = text.withCString { sqlite3_bind_text(statement, index, $0, Int32(text.utf8.count), transient) }
            case let .blob(data):
                if data.isEmpty { status = sqlite3_bind_zeroblob(statement, index, 0) }
                else { status = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) } }
            case let .integer(value): status = sqlite3_bind_int64(statement, index, value)
            case .null: status = sqlite3_bind_null(statement, index)
            }
            guard status == SQLITE_OK else { throw failure() }
        }
        var result: [[String: SQLiteValue]] = []
        let colCount = Int32(columns.count)
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw failure() }
            var row: [String: SQLiteValue] = Dictionary(minimumCapacity: columns.count)
            for index in 0..<colCount {
                let name = columns[Int(index)]
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(statement, index))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    if let bytes = sqlite3_column_text(statement, index) {
                        row[name] = .text(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
                    } else { row[name] = .text("") }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, index))
                    if let bytes = sqlite3_column_blob(statement, index) { row[name] = .blob(Data(bytes: bytes, count: count)) }
                    else { row[name] = .blob(Data()) }
                default: row[name] = .null
                }
            }
            result.append(row)
        }
    }

    func scalar(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64 {
        guard let row = try rows(sql, values).first, let number = row.values.first?.int else { throw HistoryError.invalidData }
        return number
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let result = try work(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func failure() -> HistoryError {
        guard let handle else { return .cancelled }
        let code = sqlite3_errcode(handle)
        if code == SQLITE_FULL { return .protectedCapacity }
        return .sqlite(code, String(cString: sqlite3_errmsg(handle)))
    }
}
