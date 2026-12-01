import Darwin
import Foundation

/// Reads a stopped, checkpointed v1 database without writing SQLite sidecars.
/// Values are bounded before allocation; the enclosing planner holds v1's lock.
struct LegacySettingsDatabaseReader {
    func read(database: URL, root: URL, keys: [String], selectWorkflowByPrecedence: Bool) throws -> Data {
        func noSidecars() throws {
            for suffix in ["-wal", "-shm", "-journal"] {
                if try MigrationFS.lstat(URL(fileURLWithPath: database.path + suffix)) != nil {
                    throw MigrationError.sourceNotQuiescent("settings SQLite sidecar is present; use a stopped, checkpointed snapshot")
                }
            }
        }
        try noSidecars()
        let opened = try LegacyHistoryFS.openFile(database, under: root,
            maximumBytes: 8 * 1024 * 1024 * 1024, privateOnly: false)
        defer { close(opened.fd) }
        let before = try LegacyHistoryHash.sha256(descriptor: opened.fd, length: Int(opened.signature.size), shouldCancel: { false })
        let db = try LegacySQLite(path: database.path, shouldCancel: { false })
        defer { db.close() }
        func verifyPath() throws {
            let current = try LegacyHistoryFS.openFile(database, under: root,
                maximumBytes: 8 * 1024 * 1024 * 1024, privateOnly: false)
            defer { close(current.fd) }
            guard current.signature == opened.signature else { throw MigrationError.sourceChanged("settings database identity changed") }
        }
        try verifyPath()
        guard try db.rows("PRAGMA quick_check(1)").allSatisfy({ $0.values.first?.text == "ok" }) else {
            throw MigrationError.verificationFailed("settings database failed quick_check")
        }
        let columns = try db.rows("PRAGMA table_info(settings)")
        guard Set(columns.compactMap { $0["name"]?.text }).isSuperset(of: ["key", "value"]) else {
            throw MigrationError.unsupportedConversion("v1 settings table must contain key and value")
        }
        var rows: [[String: String]] = []
        var total = 0
        for key in keys.sorted() {
            let matches = try db.rows("SELECT rowid AS rid, length(CAST(value AS BLOB)) AS bytes, typeof(value) AS kind FROM settings WHERE key=? LIMIT 2", [.text(key)])
            guard matches.count <= 1 else { throw MigrationError.invalidArgument("duplicate v1 settings key \(key)") }
            guard let row = matches.first else { continue }
            guard row["kind"]?.text == "text", let length = row["bytes"]?.int,
                  length >= 0, length <= 16 * 1024 * 1024,
                  let rowid = row["rid"]?.int else {
                throw MigrationError.unsupportedConversion("v1 setting \(key) must be UTF-8 text no larger than 16 MiB")
            }
            total += Int(length)
            guard total <= 32 * 1024 * 1024 else { throw MigrationError.sizeMismatch("selected v1 settings exceed 32 MiB") }
            let source = try db.blobSource(table: "settings", column: "value", rowid: rowid, length: Int(length))
            var bytes = Data()
            while bytes.count < Int(length) {
                bytes.append(try source.read(offset: bytes.count, length: min(64 * 1024, Int(length) - bytes.count)))
            }
            guard let text = String(data: bytes, encoding: .utf8) else { throw MigrationError.unsupportedConversion("v1 setting \(key) is not UTF-8") }
            rows.append(["key": key, "value": text])
        }
        guard !rows.isEmpty else { throw MigrationError.unsupportedConversion("no selected v1 settings exist in database") }
        let after = try LegacyHistoryHash.sha256(descriptor: opened.fd, length: Int(opened.signature.size), shouldCancel: { false })
        guard before == after, try MigrationFileSignature(opened.fd) == opened.signature else {
            throw MigrationError.sourceChanged("settings database changed during read")
        }
        try verifyPath()
        try noSidecars()
        if selectWorkflowByPrecedence {
            let workflowKeys = ["workflows_v2", "image_workflows_v1", "workflows_v1"]
            if let selected = workflowKeys.first(where: { key in rows.contains(where: { $0["key"] == key }) }) {
                rows.removeAll { row in row["key"].map { workflowKeys.contains($0) && $0 != selected } ?? false }
            }
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        guard data.count <= NativeMigrationConfiguration.maximumSourceFileBytes else { throw MigrationError.sizeMismatch("settings export exceeds 64 MiB") }
        return data
    }
}
