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
    private var handle: OpaquePointer?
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
            try execute("PRAGMA synchronous=FULL")
            try execute("PRAGMA foreign_keys=ON")
            // Keep the WAL bounded even if a caller never runs maintenance.
            try execute("PRAGMA journal_size_limit=16777216")
            try execute("PRAGMA wal_autocheckpoint=256")
            guard sqlite3_create_function_v2(db, "history_contains", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                                            nil, Self.contains, nil, nil, nil) == SQLITE_OK else { throw failure() }
        } catch { close(); throw error }
    }
    private static let contains: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = { context, count, values in
        guard count == 2, let values else { sqlite3_result_int(context, 0); return }
        func string(_ value: OpaquePointer?) -> String? {
            guard let value, let bytes = sqlite3_value_text(value) else { return nil }
            return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(value))), as: UTF8.self)
        }
        guard let text = string(values[0]), let query = string(values[1]) else { sqlite3_result_int(context, 0); return }
        sqlite3_result_int(context, text.range(of: query, options: .caseInsensitive) == nil ? 0 : 1)
    }
    deinit { close() }
    func close() { if let handle { sqlite3_close(handle); self.handle = nil } }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws { _ = try rows(sql, values) }

    func rows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        guard let handle else { throw HistoryError.cancelled }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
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
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw failure() }
            var row: [String: SQLiteValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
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
