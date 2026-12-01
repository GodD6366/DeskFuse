import CSQLite
import Darwin
import Foundation

/// A small, atomically written selector outside the adopted data root. Only a
/// direct UUID child of Imported is accepted; original data is never renamed.
public enum NativeRuntimeLocationStore {
    public struct HistoryCapacity: Codable, Equatable, Sendable {
        public let entries: Int
        public let bytes: Int

        public init(entries: Int, bytes: Int) {
            self.entries = entries
            self.bytes = bytes
        }

        public func fits(in preferences: NativePreferences) -> Bool {
            entries >= 0 && bytes >= 0 && entries <= preferences.historyEntries
                && (preferences.historyUnlimitedCapacity || bytes <= preferences.historyPayloadBytes)
        }
    }

    public struct AutomaticCompletion: Codable, Equatable, Sendable {
        fileprivate let schema: Int
        public let targetID: String
        public let historyCapacity: HistoryCapacity
        public let settingsMigrated: Bool
        public let timestamp: Date

        public init(targetID: String, historyCapacity: HistoryCapacity, settingsMigrated: Bool) {
            schema = 1
            self.targetID = targetID
            self.historyCapacity = historyCapacity
            self.settingsMigrated = settingsMigrated
            timestamp = Date()
        }
    }

    public struct Runtime: Sendable {
        public let directory: URL
        public let historyCapacity: HistoryCapacity?
        public let completion: AutomaticCompletion?
        public let rejectedSelection: Bool
    }

    public enum LocationError: LocalizedError {
        case automaticPreferencesUnavailable

        public var errorDescription: String? { "已迁移数据的设置文件丢失、损坏或无法读取" }
    }

    private enum Kind: String, Codable { case reviewed, automatic }

    private struct Selection: Codable {
        let schema: Int
        let active: String?
        let previous: String?
        let planFingerprint: String?
        let activeKind: Kind?
        let previousKind: Kind?
        let lastAutomaticTarget: String?
    }

    private struct LegacyCompletion: Decodable {
        let schema: Int
        let status: String
        let targetID: String?
        let importedEntries: Int?
    }

    private static let completionFile = "automatic-migration-ready.json"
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
        try loadRuntime(base: base).directory
    }

    public static func loadRuntime(base: URL) throws -> Runtime {
        let selector = base.appendingPathComponent("RuntimeSelection")
        guard try MigrationFS.lstat(selector) != nil else { return original(base) }
        let root = try MigrationPrivateDirectory.openExisting(selector)
        defer { root.close() }
        guard try root.exists("active.json") else { return original(base) }
        let value = try JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
        guard value.schema == 1 else { throw MigrationError.phaseConflict("unsupported runtime data selector") }
        guard let active = value.active else { return retainingCompletion(original(base), from: value, base: base) }
        if value.activeKind == .reviewed {
            return retainingCompletion(try admit(active, kind: .reviewed, base: base, selector: root), from: value, base: base)
        }
        do {
            let selected = try admit(active, kind: value.activeKind, base: base, selector: root)
            return retainingCompletion(selected, from: value, base: base)
        } catch LocationError.automaticPreferencesUnavailable {
            throw LocationError.automaticPreferencesUnavailable
        } catch {
            if let previous = value.previous, previous != active {
                do {
                    let recovered = try admit(previous, kind: value.previousKind, base: base, selector: root)
                    return Runtime(directory: recovered.directory, historyCapacity: recovered.historyCapacity,
                                   completion: recovered.completion, rejectedSelection: true)
                } catch LocationError.automaticPreferencesUnavailable {
                    throw LocationError.automaticPreferencesUnavailable
                } catch { return original(base, rejected: true) }
            }
            return original(base, rejected: true)
        }
    }

    public static func discardUnreferencedImportedTarget(_ target: URL, base: URL) throws -> Bool {
        let root = try MigrationPrivateDirectory.openOrCreate(base.appendingPathComponent("RuntimeSelection"))
        defer { root.close() }
        try root.lease()
        let resolved = try MigrationPaths.canonicalCandidate(target)
        guard let id = UUID(uuidString: target.lastPathComponent),
              resolved.lastPathComponent == target.lastPathComponent,
              try isManagedTarget(target, base: base) else {
            throw MigrationError.invalidPath("invalid unselected imported data target")
        }
        if try root.exists("active.json") {
            let value = try JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
            guard value.schema == 1 else { throw MigrationError.phaseConflict("unsupported runtime data selector") }
            let references = [value.active, value.previous, value.lastAutomaticTarget].compactMap { $0 }
            guard !references.contains(where: { UUID(uuidString: $0) == id }) else { return false }
        }
        if try MigrationFS.lstat(target) != nil { try FileManager.default.removeItem(at: target) }
        return true
    }

    private static func original(_ base: URL, rejected: Bool = false) -> Runtime {
        Runtime(directory: base, historyCapacity: nil, completion: nil, rejectedSelection: rejected)
    }

    private static func retainingCompletion(_ runtime: Runtime, from selection: Selection, base: URL) -> Runtime {
        guard runtime.completion == nil, let id = selection.lastAutomaticTarget,
              let target = try? target(id, base: base),
              let directory = try? MigrationPrivateDirectory.openExisting(target) else { return runtime }
        defer { directory.close() }
        let completion = try? readCompletion(from: directory, targetID: id)
        return Runtime(directory: runtime.directory, historyCapacity: runtime.historyCapacity,
                       completion: completion, rejectedSelection: runtime.rejectedSelection)
    }

    private static func target(_ active: String, base: URL) throws -> URL {
        guard UUID(uuidString: active) != nil else { throw MigrationError.invalidPath("invalid imported data identifier") }
        let target = base.appendingPathComponent("Imported").appendingPathComponent(active)
        guard try isManagedTarget(target, base: base) else { throw MigrationError.invalidPath("selected data root escaped Imported") }
        return target
    }

    private static func admit(_ active: String, kind: Kind?, base: URL, selector: TransferDirectory) throws -> Runtime {
        let target = try target(active, base: base)
        let selected = try MigrationPrivateDirectory.openExisting(target)
        defer { selected.close() }
        if kind == .reviewed { return original(target) }

        let completion: AutomaticCompletion?
        let capacity: HistoryCapacity
        if kind == .automatic {
            let ready = try readCompletion(from: selected, targetID: active)
            completion = ready
            capacity = ready.historyCapacity
        } else {
            let legacy = try JSONDecoder().decode(LegacyCompletion.self, from: selector.read("auto-migration.json", maximum: 8192))
            guard legacy.schema == 1, legacy.status == "completed", legacy.targetID == active else {
                throw MigrationError.phaseConflict("自动迁移尚未完成")
            }
            completion = nil
            let usage = try importedHistoryUsage(target: target)
            capacity = HistoryCapacity(entries: max(legacy.importedEntries ?? 0, usage.entries), bytes: usage.bytes)
        }
        let preferences: NativePreferences
        do { preferences = try NativePreferencesStore.readPersisted(at: target.appendingPathComponent("Settings")) }
        catch where completion != nil { throw LocationError.automaticPreferencesUnavailable }
        if capacity.entries > 0 || capacity.bytes > 0 {
            let history = try MigrationPrivateDirectory.openExisting(target.appendingPathComponent("History"))
            defer { history.close() }
            let database = try history.openFile("history.sqlite")
            try database.close()
        }
        guard capacity.fits(in: preferences) else { throw MigrationError.phaseConflict("无法确认迁入历史的保留容量") }
        return Runtime(directory: target, historyCapacity: capacity, completion: completion, rejectedSelection: false)
    }

    private static func readCompletion(from target: TransferDirectory, targetID: String) throws -> AutomaticCompletion {
        let value = try JSONDecoder().decode(AutomaticCompletion.self, from: target.read(completionFile, maximum: 4096))
        guard value.schema == 1, value.targetID == targetID else { throw MigrationError.phaseConflict("自动迁移完成记录与数据目录不一致") }
        return value
    }

    public static func saveAutomaticCompletion(_ completion: AutomaticCompletion, target: URL, base: URL) throws {
        guard completion.targetID == target.lastPathComponent, try isManagedTarget(target, base: base) else {
            throw MigrationError.invalidPath("invalid automatic migration target")
        }
        let directory = try MigrationPrivateDirectory.openExisting(target)
        defer { directory.close() }
        try directory.atomicWrite(completionFile, data: JSONEncoder().encode(completion))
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
        let userVersion = try db.scalar("PRAGMA user_version")
        guard (userVersion == 3 || userVersion == 4),
              try db.rows("PRAGMA quick_check(1)").allSatisfy({ $0.values.first?.text == "ok" }) else {
            throw MigrationError.verificationFailed("imported history schema or integrity is invalid")
        }
        let count = try db.scalar("SELECT COUNT(*) FROM history")
        let bytes = try db.scalar("SELECT COALESCE(SUM(size),0) FROM blobs")
        guard count <= limits.entries, limits.unlimitedBytes || bytes <= limits.bytes else {
            throw MigrationError.phaseConflict("迁入历史超过目标保留容量；请先用离线审核工具调整目标容量，避免首次打开时自动淘汰迁入内容")
        }
        guard try MigrationFileSignature(file.fd) == file.signature else {
            throw MigrationError.sourceChanged("imported history changed during admission")
        }
    }

    /// Read-only inspection of imported history count and blob payload size so
    /// automatic migration can raise the new target's retention budget before
    /// adoption without opening the database read-write.
    public static func importedHistoryUsage(target: URL) throws -> (entries: Int, bytes: Int) {
        let url = target.appendingPathComponent("History/history.sqlite")
        guard try MigrationFS.lstat(url) != nil else { return (0, 0) }
        let file = try LegacyHistoryFS.openFile(url, under: target, maximumBytes: 8 * 1024 * 1024 * 1024, privateOnly: true)
        defer { Darwin.close(file.fd) }
        let db = try LegacySQLite(path: url.path, shouldCancel: { false })
        defer { db.close() }
        let count = Int(try db.scalar("SELECT COUNT(*) FROM history"))
        let bytes = Int(try db.scalar("SELECT COALESCE(SUM(size),0) FROM blobs"))
        return (count, bytes)
    }

    /// Returns true if a v2 data directory already contains at least one
    /// clipboard history entry (in either root or migrated History layout).
    public static func hasExistingHistoryEntries(in directory: URL) -> Bool {
        let candidates = [
            directory.appendingPathComponent("history.sqlite"),
            directory.appendingPathComponent("History/history.sqlite"),
        ]
        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            var db: OpaquePointer?
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT 1 FROM history LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    return true
                }
            }
        }
        return false
    }

    /// Checkpoints a private cloned copy of a stopped v1 SQLite database when
    /// leftover WAL/SHM sidecars remain from an unclean v1 shutdown. Never call
    /// this on the user's live v1 data directory.
    public static func checkpointClonedSQLite(at url: URL) throws {
        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard openStatus == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw MigrationError.verificationFailed("unable to open cloned SQLite snapshot for checkpoint")
        }
        var closed = false
        defer { if !closed { sqlite3_close(db) } }
        var logFrames: Int32 = 0
        var checkpointedFrames: Int32 = 0
        let cpStatus = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames)
        guard cpStatus == SQLITE_OK else {
            throw MigrationError.verificationFailed("WAL checkpoint failed on cloned snapshot (code \(cpStatus))")
        }
        let modeStatus = sqlite3_exec(db, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
        guard modeStatus == SQLITE_OK else {
            throw MigrationError.verificationFailed("unable to clear journal mode on cloned snapshot (code \(modeStatus))")
        }
        let closeStatus = sqlite3_close(db)
        closed = true
        guard closeStatus == SQLITE_OK else {
            throw MigrationError.verificationFailed("unable to close cloned SQLite snapshot (code \(closeStatus))")
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try FileManager.default.removeItem(at: sidecar)
            }
        }
    }

    public static func select(_ target: URL, base: URL, expectedCurrent: URL, planFingerprint: String) throws {
        guard MigrationHash.isSHA256Hex(planFingerprint), try isManagedTarget(target, base: base) else {
            throw MigrationError.invalidPath("only a verified imported target can be selected")
        }
        try writeSelection(target: target, kind: .reviewed, base: base, expectedCurrent: expectedCurrent, fingerprint: planFingerprint)
    }

    public static func selectAutomatic(_ target: URL, base: URL, expectedCurrent: URL, planFingerprint: String) throws {
        guard MigrationHash.isSHA256Hex(planFingerprint), try isManagedTarget(target, base: base) else {
            throw MigrationError.invalidPath("only a verified imported target can be selected")
        }
        try writeSelection(target: target, kind: .automatic, base: base, expectedCurrent: expectedCurrent, fingerprint: planFingerprint)
    }
    public static func useOriginal(base: URL, expectedCurrent: URL) throws {
        try writeSelection(target: base, kind: nil, base: base, expectedCurrent: expectedCurrent, fingerprint: nil)
    }
    public static func usePrevious(base: URL, expectedCurrent: URL) throws -> URL {
        let root = try MigrationPrivateDirectory.openExisting(base.appendingPathComponent("RuntimeSelection"))
        defer { root.close() }
        try root.lease()
        let value = try JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
        guard value.schema == 1 else { throw MigrationError.phaseConflict("unsupported runtime data selector") }
        let runtime = try loadRuntime(base: base)
        guard !runtime.rejectedSelection,
              try MigrationPaths.canonicalCandidate(runtime.directory) == MigrationPaths.canonicalCandidate(expectedCurrent) else {
            throw MigrationError.phaseConflict("active data selection changed")
        }
        let target: URL
        if let previous = value.previous {
            target = try admit(previous, kind: value.previousKind, base: base, selector: root).directory
        } else { target = base }
        let next = Selection(schema: 1, active: value.previous, previous: value.active, planFingerprint: nil,
                             activeKind: value.previousKind, previousKind: value.activeKind,
                             lastAutomaticTarget: value.lastAutomaticTarget)
        try publish(next, in: root)
        return target
    }

    private static func writeSelection(target: URL, kind: Kind?, base: URL, expectedCurrent: URL, fingerprint: String?) throws {
        let root = try MigrationPrivateDirectory.openOrCreate(base.appendingPathComponent("RuntimeSelection"))
        defer { root.close() }
        try root.lease()
        let current: URL
        var prior: Selection?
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
        if try root.exists("active.json") {
            prior = try? JSONDecoder().decode(Selection.self, from: root.read("active.json", maximum: 4096))
        }
        guard try MigrationPaths.canonicalCandidate(current) == MigrationPaths.canonicalCandidate(expectedCurrent) else {
            throw MigrationError.phaseConflict("another instance changed the active data selection")
        }
        let isOriginal = try MigrationPaths.canonicalCandidate(target) == MigrationPaths.canonicalCandidate(base)
        let previousOriginal = try MigrationPaths.canonicalCandidate(current) == MigrationPaths.canonicalCandidate(base)
        let currentKind = prior?.active == current.lastPathComponent ? prior?.activeKind : prior?.previousKind
        if let kind { _ = try admit(target.lastPathComponent, kind: kind, base: base, selector: root) }
        let value = Selection(schema: 1, active: isOriginal ? nil : target.lastPathComponent,
                              previous: previousOriginal ? nil : current.lastPathComponent, planFingerprint: fingerprint,
                              activeKind: kind, previousKind: previousOriginal ? nil : currentKind,
                              lastAutomaticTarget: kind == .automatic ? target.lastPathComponent : prior?.lastAutomaticTarget)
        try publish(value, in: root)
    }

    private static func publish(_ selection: Selection, in root: TransferDirectory) throws {
        let data = try JSONEncoder().encode(selection)
        do { try root.atomicWrite("active.json", data: data) }
        catch {
            guard (try? root.read("active.json", maximum: 4096)) == data else { throw error }
        }
    }
}
