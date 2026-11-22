import Darwin
import Foundation

/// A small, atomically written selector outside the adopted data root. Only a
/// direct UUID child of Imported is accepted; original data is never renamed.
public enum NativeRuntimeLocationStore {
    private struct Selection: Codable {
        let schema: Int
        let active: String?
        let previous: String?
        let planFingerprint: String?
    }
    public static func importedTarget(base: URL, id: UUID = UUID()) -> URL {
        base.appendingPathComponent("Imported", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }
    public static func isManagedTarget(_ target: URL, base: URL) throws -> Bool {
        let resolvedBase = try MigrationPaths.canonicalCandidate(base)
        let resolved = try MigrationPaths.canonicalCandidate(target)
        let parent = resolvedBase.appendingPathComponent("Imported")
        return resolved.deletingLastPathComponent() == parent && UUID(uuidString: resolved.lastPathComponent) != nil
    }
    public static func load(base: URL) throws -> URL {
        // Loading a selector never creates either the default or selected root.
        let selector = base.appendingPathComponent("RuntimeSelection")
        guard try MigrationFS.lstat(selector) != nil else { return base }
        let root = try MigrationPrivateDirectory.openExisting(selector)
        defer { root.close() }
        guard try root.exists("active.json") else { return base }
        let value = try JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
        guard value.schema == 1 else { throw MigrationError.phaseConflict("unsupported runtime data selector") }
        guard let active = value.active else { return base }
        guard UUID(uuidString: active) != nil else { throw MigrationError.invalidPath("invalid imported data identifier") }
        let target = base.appendingPathComponent("Imported").appendingPathComponent(active)
        guard try isManagedTarget(target, base: base) else { throw MigrationError.invalidPath("selected data root escaped Imported") }
        let selected = try MigrationPrivateDirectory.openExisting(target)
        selected.close()
        return target
    }
    /// Read-only admission for a freshly converted history store. Do not open
    /// the writable store before the selector commits: initialization changes
    /// SQLite bytes and would invalidate the immutable migration output hash.
    public static func validateImportedHistory(target: URL, limits: HistoryLimits) throws {
        let url = target.appendingPathComponent("History/history.sqlite")
        guard try MigrationFS.lstat(url) != nil else { return }
        for suffix in ["-wal", "-shm", "-journal"] {
            guard try MigrationFS.lstat(URL(fileURLWithPath: url.path + suffix)) == nil else {
                throw MigrationError.sourceNotQuiescent("imported history has an active SQLite sidecar")
            }
        }
        let file = try LegacyHistoryFS.openFile(url, under: target, maximumBytes: 8 * 1024 * 1024 * 1024, privateOnly: true)
        defer { Darwin.close(file.fd) }
        let db = try LegacySQLite(path: url.path, shouldCancel: { false })
        defer { db.close() }
        guard try db.scalar("PRAGMA user_version") == 3,
              try db.rows("PRAGMA quick_check(1)").allSatisfy({ $0.values.first?.text == "ok" }) else {
            throw MigrationError.verificationFailed("imported history schema or integrity is invalid")
        }
        let count = try db.scalar("SELECT COUNT(*) FROM history")
        let bytes = try db.scalar("SELECT COALESCE(SUM(size),0) FROM blobs")
        guard count <= limits.entries, bytes <= limits.bytes else {
            throw MigrationError.phaseConflict("迁入历史超过目标保留容量；请先用离线审核工具调整目标容量，避免首次打开时自动淘汰迁入内容")
        }
        guard try MigrationFileSignature(file.fd) == file.signature else {
            throw MigrationError.sourceChanged("imported history changed during admission")
        }
    }

    public static func select(_ target: URL, base: URL, expectedCurrent: URL, planFingerprint: String) throws {
        guard MigrationHash.isSHA256Hex(planFingerprint), try isManagedTarget(target, base: base) else {
            throw MigrationError.invalidPath("only a verified imported target can be selected")
        }
        try writeSelection(target: target, base: base, expectedCurrent: expectedCurrent, fingerprint: planFingerprint)
    }
    public static func useOriginal(base: URL, expectedCurrent: URL) throws {
        try writeSelection(target: base, base: base, expectedCurrent: expectedCurrent, fingerprint: nil)
    }
    public static func usePrevious(base: URL, expectedCurrent: URL) throws -> URL {
        let root = try MigrationPrivateDirectory.openExisting(base.appendingPathComponent("RuntimeSelection"))
        defer { root.close() }
        try root.lease()
        let value = try JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
        guard value.schema == 1 else { throw MigrationError.phaseConflict("unsupported runtime data selector") }
        let current = try load(base: base)
        guard try MigrationPaths.canonicalCandidate(current) == MigrationPaths.canonicalCandidate(expectedCurrent) else {
            throw MigrationError.phaseConflict("active data selection changed")
        }
        let target: URL
        if let previous = value.previous {
            guard UUID(uuidString: previous) != nil else { throw MigrationError.invalidPath("invalid previous data identifier") }
            target = base.appendingPathComponent("Imported").appendingPathComponent(previous)
            guard try isManagedTarget(target, base: base) else { throw MigrationError.invalidPath("previous data root escaped Imported") }
            let selected = try MigrationPrivateDirectory.openExisting(target)
            selected.close()
        } else { target = base }
        let next = Selection(schema: 1, active: value.previous, previous: value.active, planFingerprint: nil)
        try root.atomicWrite("active.json", data: JSONEncoder().encode(next))
        return target
    }

    private static func writeSelection(target: URL, base: URL, expectedCurrent: URL, fingerprint: String?) throws {
        let root = try MigrationPrivateDirectory.openOrCreate(base.appendingPathComponent("RuntimeSelection"))
        defer { root.close() }
        try root.lease()
        let current: URL
        do { current = try load(base: base) }
        catch {
            // Explicit recovery to the original root is also available when a
            // selected directory is missing. Preserve the selector as evidence.
            guard try MigrationPaths.canonicalCandidate(target) == MigrationPaths.canonicalCandidate(base),
                  try MigrationPaths.canonicalCandidate(expectedCurrent) == MigrationPaths.canonicalCandidate(base) else { throw error }
            if try root.exists("active.json") {
                let bytes = try root.read("active.json", maximum: 4096)
                try root.atomicWrite("rejected-" + UUID().uuidString.lowercased() + ".json", data: bytes)
            }
            current = base
        }
        guard try MigrationPaths.canonicalCandidate(current) == MigrationPaths.canonicalCandidate(expectedCurrent) else {
            throw MigrationError.phaseConflict("another instance changed the active data selection")
        }
        let isOriginal = try MigrationPaths.canonicalCandidate(target) == MigrationPaths.canonicalCandidate(base)
        let previousOriginal = try MigrationPaths.canonicalCandidate(current) == MigrationPaths.canonicalCandidate(base)
        let value = Selection(schema: 1, active: isOriginal ? nil : target.lastPathComponent,
                              previous: previousOriginal ? nil : current.lastPathComponent, planFingerprint: fingerprint)
        try root.atomicWrite("active.json", data: JSONEncoder().encode(value))
    }
}
