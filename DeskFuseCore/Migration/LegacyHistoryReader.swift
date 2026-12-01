import CSQLite
import CryptoKit
import Darwin
import Foundation

public struct LegacyHistoryLimits {
    public var maximumDatabaseBytes: Int
    public var maximumSnapshotBytes: Int
    public var maximumInMemoryBlobBytes: Int
    public var maximumSingleBlobBytes: Int
    public var maximumTotalMaterializedBytes: Int
    public var maximumItems: Int
    public var maximumRecords: Int
    public var maximumLegacyRows: Int
    public var maximumBlobFiles: Int
    public var maximumReportBytes: Int

    public init(
        maximumDatabaseBytes: Int = 8 * 1024 * 1024 * 1024,
        maximumSnapshotBytes: Int = 1 * 1024 * 1024 * 1024,
        maximumInMemoryBlobBytes: Int = 128 * 1024 * 1024,
        maximumSingleBlobBytes: Int = 1 * 1024 * 1024 * 1024,
        maximumTotalMaterializedBytes: Int = 16 * 1024 * 1024 * 1024,
        maximumItems: Int = 200_000,
        maximumRecords: Int = 200_000,
        maximumLegacyRows: Int = 200_000,
        maximumBlobFiles: Int = 200_000,
        maximumReportBytes: Int = 64 * 1024 * 1024
    ) {
        self.maximumDatabaseBytes = maximumDatabaseBytes
        self.maximumSnapshotBytes = maximumSnapshotBytes
        self.maximumInMemoryBlobBytes = maximumInMemoryBlobBytes
        self.maximumSingleBlobBytes = maximumSingleBlobBytes
        self.maximumTotalMaterializedBytes = maximumTotalMaterializedBytes
        self.maximumItems = maximumItems
        self.maximumRecords = maximumRecords
        self.maximumLegacyRows = maximumLegacyRows
        self.maximumBlobFiles = maximumBlobFiles
        self.maximumReportBytes = maximumReportBytes
    }
}

extension LegacyHistoryLimits {
    func validate() throws {
        guard (1...8 * 1024 * 1024 * 1024).contains(maximumDatabaseBytes),
              (1...1_073_741_824).contains(maximumSnapshotBytes),
              (1...1_073_741_824).contains(maximumSingleBlobBytes),
              (0...128 * 1024 * 1024).contains(maximumInMemoryBlobBytes),
              (1...16 * 1024 * 1024 * 1024).contains(maximumTotalMaterializedBytes),
              (1...200_000).contains(maximumItems), (1...200_000).contains(maximumRecords),
              (1...200_000).contains(maximumLegacyRows), (1...200_000).contains(maximumBlobFiles),
              (1...64 * 1024 * 1024).contains(maximumReportBytes) else {
            throw MigrationError.invalidArgument("history migration limits exceed supported bounds")
        }
    }
}

public enum LegacyHistoryPhase: String {
    case validatingPaths, hashingDatabase, checkingSchema, readingRecords, readingItems
    case decodingSnapshots, materializing, readingLegacyRows, verifyingDatabase
}

public struct LegacyHistoryProgress {
    public let phase: LegacyHistoryPhase
    public let completed: Int
    public let total: Int?
    public let bytes: UInt64

    public init(phase: LegacyHistoryPhase, completed: Int, total: Int? = nil, bytes: UInt64) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.bytes = bytes
    }
}

struct LegacyHistoryReadOptions {
    let sourceRoot: URL
    let databaseURL: URL
    let blobDirectoryURL: URL
    let materializationRoot: URL
    let expectedDatabaseSHA256: String?
    let expectedDatabaseBytes: Int?
    let limits: LegacyHistoryLimits
    let shouldCancel: () -> Bool
    let progress: (LegacyHistoryProgress) -> Void

    init(
        sourceRoot: URL,
        databaseURL: URL,
        blobDirectoryURL: URL,
        materializationRoot: URL,
        expectedDatabaseSHA256: String? = nil,
        expectedDatabaseBytes: Int? = nil,
        limits: LegacyHistoryLimits = LegacyHistoryLimits(),
        shouldCancel: @escaping () -> Bool = { false },
        progress: @escaping (LegacyHistoryProgress) -> Void = { _ in }
    ) {
        self.sourceRoot = sourceRoot
        self.databaseURL = databaseURL
        self.blobDirectoryURL = blobDirectoryURL
        self.materializationRoot = materializationRoot
        self.expectedDatabaseSHA256 = expectedDatabaseSHA256
        self.expectedDatabaseBytes = expectedDatabaseBytes
        self.limits = limits
        self.shouldCancel = shouldCancel
        self.progress = progress
    }
}

struct LegacyMaterializedBlob {
    let sha256: Data
    let byteCount: Int
    let source: HistoryMigrationBlobSource
    let temporaryURL: URL?
}

struct LegacyMaterializedRepresentation {
    let type: String
    let blob: LegacyMaterializedBlob
    let isInternalMarker: Bool
    let isFileReference: Bool
}

struct LegacyMaterializedSnapshot {
    let source: String
    let changeCount: Int64
    let text: LegacyMaterializedBlob?
    let png: LegacyMaterializedBlob?
    let fileURLs: [String]
    let representations: [LegacyMaterializedRepresentation]
}

struct LegacyItemRecord {
    let id: Int64
    let globalID: String
    let digest: String
    let summaryJSON: String
    let searchText: String
    let copiedMilliseconds: Int64?
    let importedMilliseconds: Int64?
    let lastUsedMilliseconds: Int64?
    let ordinary: Bool
    let remote: Bool
    let blobHash: String?
    let originDevice: String?
    let title: String?
    let ocrText: String?
    let ocrVersion: Int64
    let snapshot: LegacyMaterializedSnapshot?
    let encodedByteCount: Int
    let encodedSHA256: String?
    let referenceReason: String?
    let issues: [MigrationConversionIssue]
}

struct LegacyClipboardRecord {
    let key: String
    let value: String
    let deleted: Bool
    let revision: Int64
    let author: String
}

struct LegacyHistoryReadResult {
    let schemaVersion: Int64
    let databaseSHA256: String
    let databaseBytes: Int
    let items: [LegacyItemRecord]
    let records: [LegacyClipboardRecord]
    let blobRowCount: Int
    let blobFileCount: Int
    let legacyRowCount: Int
    let referencedBlobHashes: Set<String>
    let temporaryFiles: [URL]
}

enum LegacyHistoryHash {
    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func sha256(
        descriptor: Int32,
        length: Int,
        shouldCancel: () -> Bool
    ) throws -> Data {
        var hasher = SHA256()
        var offset = 0
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        while offset < length {
            if shouldCancel() { throw MigrationError.unsupportedConversion("history migration cancelled") }
            let count = min(chunk, length - offset)
            let received = pread(descriptor, &buffer, count, off_t(offset))
            if received < 0 {
                if errno == EINTR { continue }
                throw MigrationError.io(operation: "pread v1 bytes", code: errno)
            }
            guard received > 0 else {
                throw MigrationError.sourceChanged("v1 bytes ended before their declared length")
            }
            hasher.update(data: Data(buffer[0..<received]))
            offset += received
        }
        return Data(hasher.finalize())
    }
}

struct LegacyHistoryFS {
    static func containedPath(_ url: URL, under resolvedRoot: URL) throws -> [String] {
        let root = resolvedRoot.standardizedFileURL.pathComponents
        let target = url.standardizedFileURL.pathComponents
        guard target.count > root.count,
              zip(target, root).allSatisfy({ $0.caseInsensitiveCompare($1) == .orderedSame }) else {
            throw MigrationError.invalidPath("\(url.path) is not below \(resolvedRoot.path)")
        }
        return Array(target[root.count...])
    }

    static func openFile(
        _ url: URL,
        under resolvedRoot: URL,
        maximumBytes: Int,
        privateOnly: Bool
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let components = try containedPath(url, under: resolvedRoot)
        let rootFD = open(resolvedRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            throw MigrationError.io(operation: "open v1 source root", code: errno)
        }
        defer { close(rootFD) }
        var current = rootFD
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for (index, component) in components.enumerated() {
            try MigrationPaths.validateComponent(component)
            let final = index == components.count - 1
            let fd = openat(
                current, component,
                (final ? O_RDONLY : O_RDONLY | O_DIRECTORY) | O_NOFOLLOW | O_CLOEXEC
            )
            guard fd >= 0 else {
                throw MigrationError.io(operation: "openat v1 \(final ? "file" : "directory")", code: errno)
            }
            if final {
                do {
                    let signature = try MigrationFileSignature(fd)
                    guard signature.kind == S_IFREG, signature.owner == getuid(), signature.links == 1 else {
                        throw MigrationError.unsafePermissions("\(url.path) is not a private regular file")
                    }
                    let forbidden: mode_t = privateOnly ? 0o077 : 0o022
                    guard signature.mode & forbidden == 0 else {
                        throw MigrationError.unsafePermissions("\(url.path) has group/other access")
                    }
                    guard signature.size >= 0, signature.size <= Int64(maximumBytes) else {
                        throw MigrationError.sizeMismatch("\(url.path) exceeds the accepted v1 size")
                    }
                    return (fd, signature)
                } catch {
                    close(fd)
                    throw error
                }
            }
            do {
                let signature = try MigrationFileSignature(fd)
                guard signature.kind == S_IFDIR, signature.owner == getuid() else {
                    throw MigrationError.unsafePermissions("\(url.path) has an unsafe ancestor")
                }
                let forbidden: mode_t = 0o022
                guard signature.mode & forbidden == 0 else {
                    throw MigrationError.unsafePermissions("\(url.path) has a writable ancestor")
                }
            } catch {
                close(fd)
                throw error
            }
            opened.append(fd)
            current = fd
        }
        throw MigrationError.invalidPath(url.path)
    }

    static func openDirectory(
        _ url: URL,
        under resolvedRoot: URL
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        let components = try containedPath(url, under: resolvedRoot)
        let rootFD = open(resolvedRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            throw MigrationError.io(operation: "open v1 source root", code: errno)
        }
        defer { close(rootFD) }
        var current = rootFD
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for component in components {
            try MigrationPaths.validateComponent(component)
            let fd = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                throw MigrationError.io(operation: "openat v1 directory", code: errno)
            }
            do {
                let signature = try MigrationFileSignature(fd)
                guard signature.kind == S_IFDIR, signature.owner == getuid(),
                      signature.mode & 0o022 == 0 else {
                    throw MigrationError.unsafePermissions("\(url.path) has unsafe permissions")
                }
            } catch {
                close(fd)
                throw error
            }
            opened.append(fd)
            current = fd
        }
        let duplicate = dup(current)
        guard duplicate >= 0 else {
            throw MigrationError.io(operation: "dup v1 directory", code: errno)
        }
        do {
            let signature = try MigrationFileSignature(duplicate)
            return (duplicate, signature)
        } catch {
            close(duplicate)
            throw error
        }
    }

    static func openChild(
        _ parent: Int32,
        name: String,
        maximumBytes: Int
    ) throws -> (fd: Int32, signature: MigrationFileSignature) {
        try MigrationPaths.validateComponent(name)
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw MigrationError.io(operation: "openat v1 blob file", code: errno)
        }
        do {
            let signature = try MigrationFileSignature(fd)
            guard signature.kind == S_IFREG, signature.owner == getuid(), signature.links == 1 else {
                throw MigrationError.unsafePermissions("v1 blob \(name) is not a private regular file")
            }
            guard signature.mode & 0o022 == 0 else {
                throw MigrationError.unsafePermissions("v1 blob \(name) is writable by another user")
            }
            guard signature.size >= 0, signature.size <= Int64(maximumBytes) else {
                throw MigrationError.sizeMismatch("v1 blob \(name) exceeds the accepted size")
            }
            return (fd, signature)
        } catch {
            close(fd)
            throw error
        }
    }
}

final class LegacySQLite {
    private(set) var handle: OpaquePointer?
    private var progressBox: LegacyProgressBox?

    init(path: String, shouldCancel: @escaping () -> Bool) throws {
        var db: OpaquePointer?
        let uri = URL(fileURLWithPath: path).absoluteString + "?mode=ro&immutable=1"
        let status = sqlite3_open_v2(
            uri, &db,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw MigrationError.io(operation: "open v1 SQLite", code: status)
        }
        handle = db
        sqlite3_busy_timeout(db, 0)
        do {
            try execute("PRAGMA query_only=ON")
            guard sqlite3_db_readonly(db, "main") == 1 else {
                throw MigrationError.unsupportedConversion("v1 SQLite did not open read-only")
            }
            let box = LegacyProgressBox(shouldCancel: shouldCancel)
            progressBox = box
            sqlite3_progress_handler(
                db, 2_000,
                { context in
                    guard let context else { return 0 }
                    let box = Unmanaged<LegacyProgressBox>.fromOpaque(context).takeUnretainedValue()
                    return box.shouldCancel() ? 1 : 0
                },
                Unmanaged.passUnretained(box).toOpaque()
            )
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        if let handle {
            sqlite3_progress_handler(handle, 0, nil, nil)
            sqlite3_close_v2(handle)
            self.handle = nil
        }
        progressBox = nil
    }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        _ = try rows(sql, values)
    }

    func rows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        guard let handle else { throw MigrationError.unsupportedConversion("v1 SQLite is closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        var result: [[String: SQLiteValue]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw failure() }
            result.append(try row(statement))
        }
    }

    func iterate(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        _ body: ([String: SQLiteValue]) throws -> Void
    ) throws {
        guard let handle else { throw MigrationError.unsupportedConversion("v1 SQLite is closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        try bind(statement, values)
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else { throw failure() }
            try body(try row(statement))
        }
    }

    func scalar(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64 {
        guard let value = try rows(sql, values).first?.values.first?.int else {
            throw MigrationError.unsupportedConversion("v1 SQLite scalar was not an integer")
        }
        return value
    }

    func blobSource(table: String, column: String, rowid: Int64, length: Int) throws -> LegacySQLiteBlobByteSource {
        guard let handle, length >= 0, length <= Int(Int32.max) else {
            throw MigrationError.unsupportedConversion("v1 SQLite Blob is too large")
        }
        var blob: OpaquePointer?
        let status = sqlite3_blob_open(handle, "main", table, column, rowid, 0, &blob)
        guard status == SQLITE_OK, let blob else {
            throw MigrationError.unsupportedConversion("v1 SQLite Blob cannot be opened (status \(status))")
        }
        guard sqlite3_blob_bytes(blob) == Int32(length) else {
            sqlite3_blob_close(blob)
            throw MigrationError.sizeMismatch("v1 SQLite Blob length changed")
        }
        return LegacySQLiteBlobByteSource(blob: blob, byteCount: length)
    }

    private func bind(_ statement: OpaquePointer, _ values: [SQLiteValue]) throws {
        guard sqlite3_bind_parameter_count(statement) == values.count else {
            throw MigrationError.unsupportedConversion("v1 SQLite parameter count mismatch")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case let .text(text):
                status = text.withCString { sqlite3_bind_text(statement, index, $0, Int32(text.utf8.count), transient) }
            case let .blob(data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient)
                }
            case let .integer(value):
                status = sqlite3_bind_int64(statement, index, value)
            case .null:
                status = sqlite3_bind_null(statement, index)
            }
            guard status == SQLITE_OK else { throw failure() }
        }
    }

    private func row(_ statement: OpaquePointer) throws -> [String: SQLiteValue] {
        var result: [String: SQLiteValue] = [:]
        for index in 0..<sqlite3_column_count(statement) {
            let name = String(cString: sqlite3_column_name(statement, index))
            switch sqlite3_column_type(statement, index) {
            case SQLITE_INTEGER:
                result[name] = .integer(sqlite3_column_int64(statement, index))
            case SQLITE_TEXT:
                let count = Int(sqlite3_column_bytes(statement, index))
                guard count <= 1_048_576 else {
                    throw MigrationError.unsupportedConversion("v1 SQLite text exceeds the bounded metadata field size")
                }
                if let bytes = sqlite3_column_text(statement, index) {
                    guard let text = String(data: Data(bytes: bytes, count: count), encoding: .utf8) else {
                        throw MigrationError.unsupportedConversion("v1 SQLite text is not valid UTF-8")
                    }
                    result[name] = .text(text)
                } else {
                    result[name] = .text("")
                }
            case SQLITE_BLOB:
                let count = Int(sqlite3_column_bytes(statement, index))
                guard count <= 64 * 1024 else {
                    throw MigrationError.unsupportedConversion("large SQLite Blobs must use the streaming reader")
                }
                if let bytes = sqlite3_column_blob(statement, index) {
                    result[name] = .blob(Data(bytes: bytes, count: count))
                } else {
                    result[name] = .blob(Data())
                }
            default:
                result[name] = .null
            }
        }
        return result
    }

    private func failure() -> MigrationError {
        guard let handle else { return .unsupportedConversion("v1 SQLite is closed") }
        return .unsupportedConversion(
            "v1 SQLite error \(sqlite3_errcode(handle)): \(String(cString: sqlite3_errmsg(handle)))"
        )
    }
}

private final class LegacyProgressBox {
    let shouldCancel: () -> Bool
    init(shouldCancel: @escaping () -> Bool) {
        self.shouldCancel = shouldCancel
    }
}

enum LegacyHistorySchema {
    struct Column: Equatable {
        let name: String
        let type: String
        let primaryKey: Bool
        let notNull: Bool
    }

    static func validate(_ db: LegacySQLite) throws -> Int64 {
        try requireTable(db, "schema_migrations", columns: [
            .init(name: "version", type: "INTEGER", primaryKey: true, notNull: true),
            .init(name: "applied_at", type: "INTEGER", primaryKey: false, notNull: true),
        ])
        let version = try db.scalar("SELECT COALESCE(MAX(version),0) FROM schema_migrations")
        guard (1...4).contains(version) else {
            throw MigrationError.unsupportedConversion(
                "v1 database schema version \(version) is not the known clipboard schema"
            )
        }
        try requireTable(db, "cl_items", columns: [
            .init(name: "id", type: "INTEGER", primaryKey: true, notNull: false),
            .init(name: "global_id", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "digest", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "summary", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "payload", type: "BLOB", primaryKey: false, notNull: false),
            .init(name: "search_text", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "search_index", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "copied", type: "INTEGER", primaryKey: false, notNull: false),
            .init(name: "imported", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "ordinary", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "blob_hash", type: "TEXT", primaryKey: false, notNull: false),
            .init(name: "origin_device", type: "TEXT", primaryKey: false, notNull: false),
            .init(name: "title", type: "TEXT", primaryKey: false, notNull: false),
            .init(name: "ocr_text", type: "TEXT", primaryKey: false, notNull: false),
            .init(name: "ocr_version", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "remote", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "last_used", type: "INTEGER", primaryKey: false, notNull: false),
        ])
        try requireTable(db, "cl_blobs", columns: [
            .init(name: "hash", type: "TEXT", primaryKey: true, notNull: false),
            .init(name: "bytes", type: "BLOB", primaryKey: false, notNull: true),
        ])
        try requireTable(db, "cl_records", columns: [
            .init(name: "key", type: "TEXT", primaryKey: true, notNull: false),
            .init(name: "revision", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "author", type: "TEXT", primaryKey: false, notNull: true),
            .init(name: "deleted", type: "INTEGER", primaryKey: false, notNull: true),
            .init(name: "value", type: "TEXT", primaryKey: false, notNull: true),
        ])
        try requireTable(db, "cl_meta", columns: [
            .init(name: "key", type: "TEXT", primaryKey: true, notNull: false),
            .init(name: "value", type: "TEXT", primaryKey: false, notNull: true),
        ])
        if try tableExists(db, "clipboard_history_v1") {
            try requireTable(db, "clipboard_history_v1", columns: [
                .init(name: "id", type: "INTEGER", primaryKey: true, notNull: true),
                .init(name: "position", type: "INTEGER", primaryKey: false, notNull: true),
                .init(name: "payload", type: "BLOB", primaryKey: false, notNull: true),
                .init(name: "copied_at_ms", type: "INTEGER", primaryKey: false, notNull: false),
            ])
        }
        return version
    }

    static func tableExists(_ db: LegacySQLite, _ name: String) throws -> Bool {
        try db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?", [.text(name)]) == 1
    }

    private static func requireTable(_ db: LegacySQLite, _ name: String, columns: [Column]) throws {
        guard try tableExists(db, name) else {
            throw MigrationError.unsupportedConversion("v1 clipboard table \(name) is missing")
        }
        let rows = try db.rows("PRAGMA table_info('\(name.replacingOccurrences(of: "'", with: "''"))')")
        var actual: [Column] = []
        for row in rows {
            guard let columnName = row["name"]?.text, let type = row["type"]?.text else {
                throw MigrationError.unsupportedConversion("v1 table \(name) has no readable column metadata")
            }
            actual.append(Column(
                name: columnName,
                type: type.uppercased(),
                primaryKey: (row["pk"]?.int ?? 0) != 0,
                notNull: (row["notnull"]?.int ?? 0) != 0
            ))
        }
        guard actual.count == columns.count else {
            throw MigrationError.unsupportedConversion(
                "v1 table \(name) has \(actual.count) columns, expected \(columns.count)"
            )
        }
        for (lhs, rhs) in zip(actual, columns) {
            guard lhs.name == rhs.name, lhs.type == rhs.type,
                  lhs.primaryKey == rhs.primaryKey else {
                throw MigrationError.unsupportedConversion(
                    "v1 table \(name) schema differs at column \(rhs.name)"
                )
            }
        }
    }
}

final class LegacyHistoryReader {
    private let options: LegacyHistoryReadOptions
    private var resolvedSourceRoot: URL?
    private var blobDirectoryFD: Int32 = -1
    private var databaseFD: Int32 = -1
    private var databaseSignature: MigrationFileSignature?
    private var temporaryFiles: [URL] = []
    private var materializedBytes = 0
    private var metadataBytes = 0

    init(options: LegacyHistoryReadOptions) {
        self.options = options
    }

    func read() throws -> LegacyHistoryReadResult {
        try options.limits.validate()
        let root = try MigrationPaths.canonicalExisting(options.sourceRoot)
        resolvedSourceRoot = root
        _ = try LegacyHistoryFS.containedPath(options.databaseURL, under: root)
        _ = try LegacyHistoryFS.containedPath(options.blobDirectoryURL, under: root)
        try requireNoSidecar(options.databaseURL.path + "-wal")
        try requireNoSidecar(options.databaseURL.path + "-shm")
        try requireNoSidecar(options.databaseURL.path + "-journal")
        try prepareMaterializationRoot()

        options.progress(LegacyHistoryProgress(phase: .hashingDatabase, completed: 0, total: nil, bytes: 0))
        let (fd, signature) = try LegacyHistoryFS.openFile(
            options.databaseURL, under: root,
            maximumBytes: options.limits.maximumDatabaseBytes,
            privateOnly: false
        )
        databaseFD = fd
        databaseSignature = signature
        let databaseBytes = Int(signature.size)
        if let expected = options.expectedDatabaseBytes, expected != databaseBytes {
            throw MigrationError.sizeMismatch("v1 clipboard database byte count changed")
        }
        let beforeHash = try LegacyHistoryHash.sha256(
            descriptor: fd, length: databaseBytes, shouldCancel: options.shouldCancel
        )
        if let expected = options.expectedDatabaseSHA256,
           expected.caseInsensitiveCompare(beforeHash.hexString) != .orderedSame {
            throw MigrationError.hashMismatch("v1 clipboard database SHA-256 does not match the pinned value")
        }

        let blobPath = options.blobDirectoryURL
        let blobDirectory: (fd: Int32, signature: MigrationFileSignature)
        if try MigrationFS.lstat(blobPath) != nil {
            blobDirectory = try LegacyHistoryFS.openDirectory(blobPath, under: root)
            blobDirectoryFD = blobDirectory.fd
        } else {
            throw MigrationError.sourceMissing("v1 clipboard blob directory is missing")
        }

        let db = try LegacySQLite(path: options.databaseURL.path, shouldCancel: options.shouldCancel)
        defer { db.close() }
        var pathInfo = stat()
        guard stat(options.databaseURL.path, &pathInfo) == 0,
              pathInfo.st_dev == signature.device, pathInfo.st_ino == signature.inode else {
            throw MigrationError.sourceChanged("v1 clipboard database path changed while opening SQLite")
        }
        options.progress(LegacyHistoryProgress(phase: .checkingSchema, completed: 0, total: nil, bytes: 0))
        let schemaVersion = try LegacyHistorySchema.validate(db)
        let quickCheck = try db.rows("PRAGMA quick_check(1)")
        guard quickCheck.allSatisfy({ $0.values.first?.text == "ok" }) else {
            throw MigrationError.verificationFailed("v1 clipboard database failed quick_check")
        }

        options.progress(LegacyHistoryProgress(phase: .readingRecords, completed: 0, total: nil, bytes: 0))
        let records = try readRecords(db)
        let blobRows = try readBlobRows(db)
        let blobStore = try LegacyBlobStore(
            db: db,
            directoryFD: blobDirectory.fd,
            rows: blobRows.rows,
            payloadFallback: blobRows.payloadFallback,
            payloadLengths: blobRows.payloadLengths,
            limits: options.limits,
            shouldCancel: options.shouldCancel
        )

        options.progress(LegacyHistoryProgress(phase: .readingItems, completed: 0, total: nil, bytes: 0))
        var items = try readItems(db, blobStore: blobStore)
        let blobFileCount = blobStore.verifiedFileCount
        options.progress(LegacyHistoryProgress(phase: .readingLegacyRows, completed: 0, total: nil, bytes: 0))
        let legacy = try readLegacyRows(db)
        items.append(contentsOf: legacy)

        options.progress(LegacyHistoryProgress(phase: .verifyingDatabase, completed: 0, total: nil, bytes: 0))
        let afterHash = try LegacyHistoryHash.sha256(
            descriptor: fd, length: databaseBytes, shouldCancel: options.shouldCancel
        )
        guard afterHash == beforeHash,
              try MigrationFileSignature(fd) == signature,
              stat(options.databaseURL.path, &pathInfo) == 0,
              pathInfo.st_dev == signature.device, pathInfo.st_ino == signature.inode else {
            throw MigrationError.sourceChanged("v1 clipboard database changed during the snapshot read")
        }
        try requireNoSidecar(options.databaseURL.path + "-wal")
        try requireNoSidecar(options.databaseURL.path + "-shm")
        try requireNoSidecar(options.databaseURL.path + "-journal")
        return LegacyHistoryReadResult(
            schemaVersion: schemaVersion,
            databaseSHA256: beforeHash.hexString,
            databaseBytes: databaseBytes,
            items: items,
            records: records,
            blobRowCount: blobRows.rows.count,
            blobFileCount: blobFileCount,
            legacyRowCount: legacy.count,
            referencedBlobHashes: blobStore.referencedHashes,
            temporaryFiles: temporaryFiles
        )
    }

    deinit {
        if blobDirectoryFD >= 0 { close(blobDirectoryFD) }
        if databaseFD >= 0 { close(databaseFD) }
    }

    private func requireNoSidecar(_ path: String) throws {
        if try MigrationFS.lstat(URL(fileURLWithPath: path)) != nil {
            throw MigrationError.sourceNotQuiescent(
                "v1 SQLite sidecar is present; checkpoint the protected snapshot before migration: \(path)"
            )
        }
    }

    private func prepareMaterializationRoot() throws {
        let root = options.materializationRoot
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else {
            throw MigrationError.unsafePermissions("history materialization root is not private")
        }
    }

    private func readRecords(_ db: LegacySQLite) throws -> [LegacyClipboardRecord] {
        var records: [LegacyClipboardRecord] = []
        // `index:*` rows are CRDT search-index mirrors of `cl_items` whose embedded
        // `search_text` can exceed 1 MiB per row and are unused by list/member/tombstone migration.
        try db.iterate(
            "SELECT key,revision,author,deleted,value FROM cl_records WHERE key NOT LIKE 'index:%' ORDER BY key"
        ) { row in
            guard records.count < options.limits.maximumRecords else {
                throw MigrationError.unsupportedConversion("v1 clipboard records exceed the accepted count")
            }
            guard let key = row["key"]?.text, let revision = row["revision"]?.int,
                  let author = row["author"]?.text, let deleted = row["deleted"]?.int,
                  let value = row["value"]?.text,
                  key.utf8.count <= 4096, author.utf8.count <= 256,
                  value.utf8.count <= 1_048_576, deleted == 0 || deleted == 1 else {
                throw MigrationError.unsupportedConversion("v1 clipboard record has an invalid shape")
            }
            try chargeMetadata(key.utf8.count + author.utf8.count + value.utf8.count)
            records.append(LegacyClipboardRecord(
                key: key, value: value, deleted: deleted == 1, revision: revision, author: author
            ))
        }
        return records
    }

    private struct BlobRows {
        let rows: [String: (rowid: Int64, length: Int)]
        let payloadFallback: [String: Int64]
        let payloadLengths: [Int64: Int]
    }

    private func readBlobRows(_ db: LegacySQLite) throws -> BlobRows {
        var rows: [String: (rowid: Int64, length: Int)] = [:]
        try db.iterate("SELECT rowid,hash,length(bytes) AS length FROM cl_blobs ORDER BY hash") { row in
            guard let rowid = row["rowid"]?.int, let hash = row["hash"]?.text,
                  let length = row["length"]?.int else {
                throw MigrationError.unsupportedConversion("v1 clipboard Blob row has an invalid shape")
            }
            guard Self.isLowercaseSHA256(hash), length >= 0,
                  length <= options.limits.maximumSingleBlobBytes else {
                throw MigrationError.unsupportedConversion("v1 clipboard Blob row is not a bounded SHA-256 object")
            }
            guard rows.count < options.limits.maximumBlobFiles else {
                throw MigrationError.unsupportedConversion("v1 Blob index exceeds the accepted count")
            }
            rows[hash] = (rowid, Int(length))
        }

        var payloadFallback: [String: Int64] = [:]
        var payloadLengths: [Int64: Int] = [:]
        try db.iterate(
            "SELECT id,blob_hash,length(payload) AS length FROM cl_items WHERE payload IS NOT NULL ORDER BY id"
        ) { row in
            guard let id = row["id"]?.int, let length = row["length"]?.int, length >= 0 else {
                throw MigrationError.unsupportedConversion("v1 payload row has an invalid shape")
            }
            guard length <= options.limits.maximumSnapshotBytes else {
                throw MigrationError.unsupportedConversion("v1 payload exceeds the accepted snapshot size")
            }
            guard payloadLengths.count < options.limits.maximumItems else {
                throw MigrationError.unsupportedConversion("v1 payload index exceeds the accepted count")
            }
            payloadLengths[id] = Int(length)
            if let hash = row["blob_hash"]?.text, payloadFallback[hash] == nil {
                guard Self.isLowercaseSHA256(hash) else {
                    throw MigrationError.unsupportedConversion("v1 payload references an invalid Blob hash")
                }
                payloadFallback[hash] = id
            }
        }
        return BlobRows(rows: rows, payloadFallback: payloadFallback, payloadLengths: payloadLengths)
    }

    private func readItems(_ db: LegacySQLite, blobStore: LegacyBlobStore) throws -> [LegacyItemRecord] {
        var result: [LegacyItemRecord] = []
        var completed = 0
        try db.iterate(
            "SELECT id,global_id,digest,summary,substr(search_text,1,262144) AS search_text,copied,imported,ordinary,blob_hash,origin_device,title,ocr_text,ocr_version,remote,last_used,payload IS NOT NULL AS has_payload,length(payload) AS payload_length FROM cl_items ORDER BY id"
        ) { row in
            guard result.count < options.limits.maximumItems else {
                throw MigrationError.unsupportedConversion("v1 clipboard history exceeds the accepted item count")
            }
            if options.shouldCancel() {
                throw MigrationError.unsupportedConversion("history migration cancelled")
            }
            let id = try requiredInt(row, "id")
            let globalID = try requiredText(row, "global_id", maximum: 512)
            let digest = try requiredText(row, "digest", maximum: 512)
            let summary = try requiredText(row, "summary", maximum: 1_048_576)
            let searchText = try optionalText(row, "search_text", maximum: 1_048_576) ?? ""
            let copied = try optionalNonnegativeInt(row, "copied")
            let imported = try optionalNonnegativeInt(row, "imported")
            let lastUsed = try optionalNonnegativeInt(row, "last_used")
            let ordinary = try requiredBool(row, "ordinary")
            let remote = try requiredBool(row, "remote")
            let blobHash = try optionalHash(row, "blob_hash")
            let originDevice = try optionalText(row, "origin_device", maximum: 128)
            let title = try optionalText(row, "title", maximum: 1_048_576)
            let ocrText = try optionalText(row, "ocr_text", maximum: 1_048_576)
            let ocrVersion = try optionalNonnegativeInt(row, "ocr_version") ?? 0
            try chargeMetadata([globalID, digest, summary, searchText, originDevice ?? "", title ?? "", ocrText ?? ""]
                .reduce(0) { $0 + $1.utf8.count })
            let hasPayload = try requiredBool(row, "has_payload")
            let payloadLength = try optionalNonnegativeInt(row, "payload_length").map(Int.init) ?? 0
            guard payloadLength <= options.limits.maximumSnapshotBytes else {
                throw MigrationError.unsupportedConversion("v1 item payload exceeds the accepted snapshot size")
            }
            let encoded: (source: LegacyByteSource, byteCount: Int)?
            var referenceReason: String?
            var issues: [MigrationConversionIssue] = []

            let payloadSource: LegacyByteSource?
            if hasPayload {
                payloadSource = try db.blobSource(table: "cl_items", column: "payload", rowid: id, length: payloadLength)
            } else {
                payloadSource = nil
            }
            var blobSource: (source: LegacyByteSource, byteCount: Int)?
            var blobFailure: String?
            if let blobHash {
                do {
                    blobSource = try blobStore.source(for: blobHash)
                } catch {
                    blobFailure = Self.stableErrorDescription(error)
                }
            }
            if let blobFailure {
                issues.append(MigrationConversionIssue(
                    field: "cl_items[\(id)].blob",
                    severity: .blocking,
                    reason: "referenced v1 Blob failed verification: \(blobFailure)"
                ))
                result.append(LegacyItemRecord(
                    id: id, globalID: globalID, digest: digest, summaryJSON: summary,
                    searchText: searchText, copiedMilliseconds: copied,
                    importedMilliseconds: imported, lastUsedMilliseconds: lastUsed,
                    ordinary: ordinary, remote: remote, blobHash: blobHash,
                    originDevice: originDevice, title: title, ocrText: ocrText,
                    ocrVersion: ocrVersion, snapshot: nil,
                    encodedByteCount: 0, encodedSHA256: nil,
                    referenceReason: nil, issues: issues
                ))
                return
            }
            if let blobHash, let payloadSource {
                let payloadHash = try LegacyHistoryHash.sha256(
                    source: payloadSource, shouldCancel: options.shouldCancel
                )
                guard payloadHash.hexString == blobHash else {
                    issues.append(MigrationConversionIssue(
                        field: "cl_items[\(id)].payload",
                        severity: .blocking,
                        reason: "payload SHA-256 does not match blob_hash"
                    ))
                    encoded = nil
                    referenceReason = nil
                    result.append(LegacyItemRecord(
                        id: id, globalID: globalID, digest: digest, summaryJSON: summary,
                        searchText: searchText, copiedMilliseconds: copied,
                        importedMilliseconds: imported, lastUsedMilliseconds: lastUsed,
                        ordinary: ordinary, remote: remote, blobHash: blobHash,
                        originDevice: originDevice, title: title, ocrText: ocrText,
                        ocrVersion: ocrVersion, snapshot: nil,
                        encodedByteCount: payloadLength, encodedSHA256: payloadHash.hexString,
                        referenceReason: referenceReason, issues: issues
                    ))
                    return
                }
                encoded = (payloadSource, payloadLength)
            } else if let blobSource {
                encoded = (blobSource.source, blobSource.byteCount)
            } else if let payloadSource {
                if let blobHash {
                    let payloadHash = try LegacyHistoryHash.sha256(
                        source: payloadSource, shouldCancel: options.shouldCancel
                    )
                    guard payloadHash.hexString == blobHash else {
                        issues.append(MigrationConversionIssue(
                            field: "cl_items[\(id)].payload",
                            severity: .blocking,
                            reason: "payload SHA-256 does not match blob_hash"
                        ))
                        result.append(LegacyItemRecord(
                            id: id, globalID: globalID, digest: digest, summaryJSON: summary,
                            searchText: searchText, copiedMilliseconds: copied,
                            importedMilliseconds: imported, lastUsedMilliseconds: lastUsed,
                            ordinary: ordinary, remote: remote, blobHash: blobHash,
                            originDevice: originDevice, title: title, ocrText: ocrText,
                            ocrVersion: ocrVersion, snapshot: nil,
                            encodedByteCount: payloadLength, encodedSHA256: payloadHash.hexString,
                            referenceReason: nil, issues: issues
                        ))
                        return
                    }
                }
                encoded = (payloadSource, payloadLength)
            } else {
                encoded = nil
                if remote {
                    referenceReason = "v1 remote index row has no local payload"
                } else {
                    issues.append(MigrationConversionIssue(
                        field: "cl_items[\(id)].content",
                        severity: .blocking,
                        reason: "local v1 history row has no payload or readable Blob"
                    ))
                }
            }

            var snapshot: LegacyMaterializedSnapshot?
            var encodedHash: String?
            if let encoded {
                do {
                    encodedHash = try LegacyHistoryHash.sha256(
                        source: encoded.source, shouldCancel: options.shouldCancel
                    ).hexString
                    if let blobHash, encodedHash != blobHash {
                        throw MigrationError.hashMismatch("v1 item Blob hash does not match its bytes")
                    }
                    let decoded = try LegacySnapshotDecoder.decode(encoded.source)
                    snapshot = try materialize(decoded, limits: options.limits)
                } catch let error as MigrationError {
                    issues.append(MigrationConversionIssue(
                        field: "cl_items[\(id)].snapshot",
                        severity: .blocking,
                        reason: Self.stableErrorDescription(error)
                    ))
                    snapshot = nil
                } catch {
                    issues.append(MigrationConversionIssue(
                        field: "cl_items[\(id)].snapshot",
                        severity: .blocking,
                        reason: Self.stableErrorDescription(error)
                    ))
                    snapshot = nil
                }
            }
            result.append(LegacyItemRecord(
                id: id, globalID: globalID, digest: digest, summaryJSON: summary,
                searchText: searchText, copiedMilliseconds: copied,
                importedMilliseconds: imported, lastUsedMilliseconds: lastUsed,
                ordinary: ordinary, remote: remote, blobHash: blobHash,
                originDevice: originDevice, title: title, ocrText: ocrText,
                ocrVersion: ocrVersion, snapshot: snapshot,
                encodedByteCount: encoded?.byteCount ?? 0, encodedSHA256: encodedHash,
                referenceReason: referenceReason, issues: issues
            ))
            completed += 1
            if completed % 128 == 0 {
                options.progress(LegacyHistoryProgress(
                    phase: .readingItems, completed: completed, total: nil,
                    bytes: UInt64(materializedBytes)
                ))
            }
        }
        return result
    }

    private func readLegacyRows(_ db: LegacySQLite) throws -> [LegacyItemRecord] {
        guard try LegacyHistorySchema.tableExists(db, "clipboard_history_v1") else { return [] }
        var result: [LegacyItemRecord] = []
        try db.iterate(
            "SELECT id,position,copied_at_ms,length(payload) AS length FROM clipboard_history_v1 ORDER BY position,id"
        ) { row in
            guard result.count < options.limits.maximumLegacyRows else {
                throw MigrationError.unsupportedConversion("v1 legacy history exceeds the accepted count")
            }
            let id = try requiredInt(row, "id")
            let position = try requiredInt(row, "position")
            let copied = try optionalNonnegativeInt(row, "copied_at_ms")
            let length = Int(try requiredInt(row, "length"))
            guard position >= 0, length > 0, length <= options.limits.maximumSnapshotBytes else {
                throw MigrationError.unsupportedConversion("v1 legacy history row has an invalid payload size")
            }
            let source = try db.blobSource(
                table: "clipboard_history_v1", column: "payload", rowid: id, length: length
            )
            var issues: [MigrationConversionIssue] = []
            var snapshot: LegacyMaterializedSnapshot?
            var hash: String?
            do {
                hash = try LegacyHistoryHash.sha256(
                    source: source, shouldCancel: options.shouldCancel
                ).hexString
                snapshot = try materialize(
                    try LegacySnapshotDecoder.decode(source), limits: options.limits
                )
            } catch {
                issues.append(MigrationConversionIssue(
                    field: "clipboard_history_v1[\(id)]",
                    severity: .blocking,
                    reason: "legacy v1 history payload cannot be decoded: \(Self.stableErrorDescription(error))"
                ))
            }
            result.append(LegacyItemRecord(
                id: id, globalID: "legacy:\(id)", digest: "", summaryJSON: "{}",
                searchText: "", copiedMilliseconds: copied, importedMilliseconds: nil,
                lastUsedMilliseconds: copied, ordinary: true, remote: false,
                blobHash: nil, originDevice: nil, title: nil, ocrText: nil,
                ocrVersion: 0, snapshot: snapshot, encodedByteCount: length,
                encodedSHA256: hash, referenceReason: nil, issues: issues
            ))
        }
        return result
    }

    private func materialize(
        _ snapshot: LegacySnapshot,
        limits: LegacyHistoryLimits
    ) throws -> LegacyMaterializedSnapshot {
        var bytes = 0
        var representations: [LegacyMaterializedRepresentation] = []
        for item in snapshot.items {
            for representation in item.representations {
                bytes += representation.bytes.byteCount
                guard bytes <= limits.maximumTotalMaterializedBytes,
                      bytes <= limits.maximumSnapshotBytes else {
                    throw MigrationError.unsupportedConversion(
                        "v1 snapshot expands beyond the accepted materialized size"
                    )
                }
                representations.append(try materializeRepresentation(representation, limits: limits))
            }
        }
        let sourceRepresentations = snapshot.items.flatMap(\.representations)
        let hasTextRepresentation = sourceRepresentations.contains {
            Self.readableTextTypes.contains($0.type) && $0.bytes.byteCount > 0
        }
        let hasPNGRepresentation = sourceRepresentations.contains {
            $0.type == "public.png" && $0.bytes.byteCount > 0
        }
        let text = try (hasTextRepresentation ? nil : snapshot.text)
            .map { try materializeBlob($0, limits: limits) }
        let png = try (hasPNGRepresentation ? nil : snapshot.png)
            .map { try materializeBlob($0, limits: limits) }
        if let text { bytes += text.byteCount }
        if let png { bytes += png.byteCount }
        guard bytes <= limits.maximumTotalMaterializedBytes else {
            throw MigrationError.unsupportedConversion("v1 snapshot exceeds the materialized byte budget")
        }
        return LegacyMaterializedSnapshot(
            source: snapshot.source, changeCount: snapshot.changeCount,
            text: text, png: png, fileURLs: snapshot.fileURLs, representations: representations
        )
    }

    private func materializeRepresentation(
        _ representation: LegacySnapshotRepresentation,
        limits: LegacyHistoryLimits
    ) throws -> LegacyMaterializedRepresentation {
        let blob = try materializeBlob(representation.bytes, limits: limits)
        return LegacyMaterializedRepresentation(
            type: representation.type,
            blob: blob,
            isInternalMarker: Self.markerTypes.contains(representation.type),
            isFileReference: Self.fileReferenceTypes.contains(representation.type)
        )
    }

    private func materializeBlob(
        _ bytes: LegacySnapshotBytes,
        limits: LegacyHistoryLimits
    ) throws -> LegacyMaterializedBlob {
        guard bytes.byteCount <= limits.maximumTotalMaterializedBytes - materializedBytes else {
            throw MigrationError.unsupportedConversion("v1 history exceeds the total materialized byte budget")
        }
        guard bytes.byteCount <= limits.maximumSingleBlobBytes else {
            throw MigrationError.unsupportedConversion(
                "v1 object exceeds the v2 representation limit (\(bytes.byteCount) bytes)"
            )
        }
        let inlineThreshold = min(64 * 1024, limits.maximumInMemoryBlobBytes)
        if bytes.byteCount <= inlineThreshold {
            let data = try bytes.source.read(offset: bytes.range.lowerBound, length: bytes.byteCount)
            let hash = LegacyHistoryHash.sha256(data)
            materializedBytes += data.count
            return LegacyMaterializedBlob(
                sha256: hash, byteCount: data.count,
                source: HistoryMigrationBlobSource(data: data), temporaryURL: nil
            )
        }

        let temporary = options.materializationRoot.appendingPathComponent(
            UUID().uuidString.lowercased() + ".v1blob"
        )
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw MigrationError.io(operation: "create v1 materialization file", code: errno)
        }
        var hasher = SHA256()
        var offset = 0
        var descriptorOpen = true
        defer { if descriptorOpen { _ = close(descriptor) } }
        do {
            while offset < bytes.byteCount {
                if options.shouldCancel() {
                    throw MigrationError.unsupportedConversion("history migration cancelled")
                }
                let count = min(64 * 1024, bytes.byteCount - offset)
                let chunk = try bytes.source.read(offset: bytes.range.lowerBound + offset, length: count)
                try Self.writeAll(descriptor: descriptor, data: chunk)
                hasher.update(data: chunk)
                offset += count
            }
            guard fsync(descriptor) == 0 else {
                throw MigrationError.io(operation: "fsync v1 materialization file", code: errno)
            }
            let closeStatus = close(descriptor)
            descriptorOpen = false
            guard closeStatus == 0 else {
                throw MigrationError.io(operation: "close v1 materialization file", code: errno)
            }
            guard chmod(temporary.path, 0o400) == 0 else {
                throw MigrationError.io(operation: "chmod v1 materialization file", code: errno)
            }
            guard let info = try MigrationFS.lstat(temporary),
                  info.st_mode & S_IFMT == S_IFREG,
                  info.st_size == Int64(bytes.byteCount) else {
                throw MigrationError.sizeMismatch("v1 materialization file changed while being written")
            }
            temporaryFiles.append(temporary)
            materializedBytes += bytes.byteCount
            return LegacyMaterializedBlob(
                sha256: Data(hasher.finalize()), byteCount: bytes.byteCount,
                source: Self.fileBackedSource(url: temporary, byteCount: bytes.byteCount),
                temporaryURL: temporary
            )
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Reads the materialized snapshot from disk in bounded chunks.  Keeping a
    /// descriptor open per Blob would exhaust the process limit on large
    /// histories, so each 64 KiB importer read reopens the private file with
    /// `O_NOFOLLOW` and uses `pread` for random access.
    private static func fileBackedSource(
        url: URL, byteCount: Int
    ) -> HistoryMigrationBlobSource {
        HistoryMigrationBlobSource(byteCount: byteCount) { offset, length in
            try readFileRange(url: url, offset: offset, length: length)
        }
    }

    private static func readFileRange(url: URL, offset: Int, length: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw MigrationError.io(operation: "open v1 materialized blob", code: errno)
        }
        defer { _ = close(fd) }
        var data = Data(count: length)
        var done = 0
        while done < length {
            let count = data.withUnsafeMutableBytes { raw -> Int in
                pread(fd, raw.baseAddress!.advanced(by: done), length - done, off_t(offset + done))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw MigrationError.io(operation: "read v1 materialized blob", code: errno)
            }
            guard count > 0 else {
                throw MigrationError.sizeMismatch("v1 materialized blob ended early")
            }
            done += count
        }
        return data
    }

    private static func writeAll(descriptor: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw MigrationError.io(operation: "write v1 materialization file", code: errno)
                }
                guard count > 0 else {
                    throw MigrationError.io(operation: "write v1 materialization file", code: EIO)
                }
                offset += count
            }
        }
    }

    private static let markerTypes: Set<String> = [
        "com.deskfuse.clipboard-source-v1",
        "com.deskfuse.clipboard-origin",
        "com.apple.is-remote-clipboard",
        "com.deskfuse.lan-photo-v1",
    ]
    private static let fileReferenceTypes: Set<String> = [
        "public.file-url",
        "NSFilenamesPboardType",
        "NSFilesPromisePboardType",
        "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type",
        "com.deskfuse.library-file-reference-v1",
    ]
    private static let readableTextTypes: Set<String> = [
        "public.utf8-plain-text", "public.plain-text", "NSStringPboardType",
    ]

    static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func stableErrorDescription(_ error: Error) -> String {
        if let error = error as? MigrationError {
            return String(describing: error)
        }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    private func chargeMetadata(_ count: Int) throws {
        guard count >= 0, count <= options.limits.maximumReportBytes - metadataBytes else {
            throw MigrationError.unsupportedConversion("v1 history metadata exceeds the report byte budget")
        }
        metadataBytes += count
    }

    private func requiredInt(_ row: [String: SQLiteValue], _ name: String) throws -> Int64 {
        guard let value = row[name]?.int else {
            throw MigrationError.unsupportedConversion("v1 column \(name) is not an integer")
        }
        return value
    }

    private func optionalNonnegativeInt(_ row: [String: SQLiteValue], _ name: String) throws -> Int64? {
        guard let value = row[name]?.int else { return nil }
        guard value >= 0 else {
            throw MigrationError.unsupportedConversion("v1 column \(name) is negative")
        }
        return value
    }

    private func requiredText(_ row: [String: SQLiteValue], _ name: String, maximum: Int) throws -> String {
        guard let value = row[name]?.text, value.utf8.count <= maximum else {
            throw MigrationError.unsupportedConversion("v1 column \(name) is not a bounded string")
        }
        return value
    }

    private func optionalText(_ row: [String: SQLiteValue], _ name: String, maximum: Int) throws -> String? {
        guard let value = row[name]?.text else { return nil }
        guard value.utf8.count <= maximum else {
            throw MigrationError.unsupportedConversion("v1 column \(name) exceeds its string bound")
        }
        return value
    }

    private func requiredBool(_ row: [String: SQLiteValue], _ name: String) throws -> Bool {
        guard let value = row[name]?.int, value == 0 || value == 1 else {
            throw MigrationError.unsupportedConversion("v1 column \(name) is not a boolean")
        }
        return value == 1
    }

    private func optionalHash(_ row: [String: SQLiteValue], _ name: String) throws -> String? {
        guard let value = row[name]?.text else { return nil }
        guard Self.isLowercaseSHA256(value) else {
            throw MigrationError.unsupportedConversion("v1 column \(name) is not a SHA-256 hash")
        }
        return value
    }
}

final class LegacyBlobStore {
    private let db: LegacySQLite
    private let directoryFD: Int32
    private let rows: [String: (rowid: Int64, length: Int)]
    private let payloadFallback: [String: Int64]
    private let payloadLengths: [Int64: Int]
    private let limits: LegacyHistoryLimits
    private let shouldCancel: () -> Bool
    private var verifiedFiles: [String: MigrationFileSignature] = [:]
    private var verifiedSQLite: Set<String> = []
    private(set) var verifiedFileCount = 0
    private(set) var referencedHashes: Set<String> = []

    init(
        db: LegacySQLite,
        directoryFD: Int32,
        rows: [String: (rowid: Int64, length: Int)],
        payloadFallback: [String: Int64],
        payloadLengths: [Int64: Int],
        limits: LegacyHistoryLimits,
        shouldCancel: @escaping () -> Bool
    ) throws {
        self.db = db
        self.directoryFD = directoryFD
        self.rows = rows
        self.payloadFallback = payloadFallback
        self.payloadLengths = payloadLengths
        self.limits = limits
        self.shouldCancel = shouldCancel
    }

    func source(for hash: String) throws -> (source: LegacyByteSource, byteCount: Int)? {
        guard LegacyHistoryReader.isLowercaseSHA256(hash) else {
            throw MigrationError.unsupportedConversion("v1 Blob hash is not lowercase SHA-256")
        }
        if let file = try fileSource(for: hash) {
            referencedHashes.insert(hash)
            return file
        }
        if let row = rows[hash], row.length > 0 {
            let source = try db.blobSource(
                table: "cl_blobs", column: "bytes", rowid: row.rowid, length: row.length
            )
            try verifySQLite(source, hash: hash, length: row.length)
            referencedHashes.insert(hash)
            return (source, row.length)
        }
        if let rowid = payloadFallback[hash], let length = payloadLengths[rowid], length > 0 {
            let source = try db.blobSource(
                table: "cl_items", column: "payload", rowid: rowid, length: length
            )
            try verifySQLite(source, hash: hash, length: length)
            referencedHashes.insert(hash)
            return (source, length)
        }
        return nil
    }

    private func fileSource(for hash: String) throws -> (source: LegacyByteSource, byteCount: Int)? {
        let prefix = String(hash.prefix(2))
        let prefixFD = openat(directoryFD, prefix, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if prefixFD < 0 {
            if errno == ENOENT { return nil }
            throw MigrationError.io(operation: "open v1 blob prefix", code: errno)
        }
        defer { close(prefixFD) }
        let name = hash + ".bin"
        let opened: (fd: Int32, signature: MigrationFileSignature)
        do {
            opened = try LegacyHistoryFS.openChild(
                prefixFD, name: name, maximumBytes: limits.maximumSingleBlobBytes
            )
        } catch let error as MigrationError {
            if case .io(_, let code) = error, code == ENOENT { return nil }
            throw error
        }
        do {
            if verifiedFiles[hash] != opened.signature {
                let actual = try LegacyHistoryHash.sha256(
                    descriptor: opened.fd, length: Int(opened.signature.size),
                    shouldCancel: shouldCancel
                )
                guard actual.hexString == hash else {
                    throw MigrationError.hashMismatch("v1 blob \(hash) content hash does not match its name")
                }
                verifiedFiles[hash] = opened.signature
                verifiedFileCount += 1
            }
            return (LegacyFileByteSource(descriptor: opened.fd, byteCount: Int(opened.signature.size)), Int(opened.signature.size))
        } catch {
            close(opened.fd)
            throw error
        }
    }

    private func verifySQLite(_ source: LegacySQLiteBlobByteSource, hash: String, length: Int) throws {
        guard !verifiedSQLite.contains(hash) else { return }
        let actual = try LegacyHistoryHash.sha256(source: source, shouldCancel: shouldCancel)
        guard actual.hexString == hash else {
            throw MigrationError.hashMismatch("v1 SQLite Blob \(hash) content hash does not match its key")
        }
        guard source.byteCount == length else {
            throw MigrationError.sizeMismatch("v1 SQLite Blob \(hash) length changed")
        }
        verifiedSQLite.insert(hash)
    }
}

extension LegacyHistoryHash {
    static func sha256(source: LegacyByteSource, shouldCancel: () -> Bool) throws -> Data {
        var hasher = SHA256()
        var offset = 0
        while offset < source.byteCount {
            if shouldCancel() { throw MigrationError.unsupportedConversion("history migration cancelled") }
            let count = min(64 * 1024, source.byteCount - offset)
            let chunk = try source.read(offset: offset, length: count)
            hasher.update(data: chunk)
            offset += count
        }
        return Data(hasher.finalize())
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
