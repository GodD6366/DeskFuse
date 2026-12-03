import Darwin
@testable import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Seamless first-launch migration and bundle identity")
struct AutoMigrationTests {
    @Test func fileBackedIdentityPersistsAcrossReloadsAndRejectsSymlinks() throws {
        #expect(NativeAppIdentity.productionBundleID == "com.deskfuse.app")
        #expect(NativeAppIdentity.developmentBundleID == "cc.godd.deskfuse.v2.development")

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let keyFile = NativeAppIdentity.identityKeyFileURL(base: root)

        let first = try NativeIdentity.loadOrCreate(fileURL: keyFile)
        let second = try NativeIdentity.loadOrCreate(fileURL: keyFile)
        #expect(first.deviceID == second.deviceID)

        let attrs = try FileManager.default.attributesOfItem(atPath: keyFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let link = root.appendingPathComponent("symlink.key")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: keyFile)
        #expect(throws: IdentityError.keyCreation) {
            _ = try NativeIdentity.loadOrCreate(fileURL: link)
        }
    }

    @Test func eligibilityChecksMarkerCurrentRootAndExistingHistory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("v2-base", isDirectory: true)
        let legacy = root.appendingPathComponent("v1-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)

        // No legacy DB -> not eligible.
        #expect(!NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: base, legacySource: legacy))

        // Create legacy DB -> eligible.
        try createMinimalV1Database(at: legacy, walMode: false)
        #expect(NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: base, legacySource: legacy))

        // Saving a pending record keeps first-launch migration eligible for retry.
        try NativeAutoMigrationStore.saveRecord(.init(status: .pending, reason: "retry"), base: base)
        #expect(NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: base, legacySource: legacy))

        // Saving a skipped record suppresses re-triggering.
        try NativeAutoMigrationStore.saveRecord(.init(status: .skipped, reason: "test"), base: base)
        #expect(!NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: base, legacySource: legacy))

        // Clearing record makes it eligible again.
        NativeAutoMigrationStore.clearRecord(base: base)
        #expect(NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: base, legacySource: legacy))

        // Already running on an imported directory -> not eligible.
        let imported = NativeRuntimeLocationStore.importedTarget(base: base)
        #expect(!NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: imported, legacySource: legacy))
    }

    @Test func heldV1LockReportsV1StillRunningWithoutMarkingCompleted() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("v2-base", isDirectory: true)
        let legacy = root.appendingPathComponent("v1-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try createMinimalV1Database(at: legacy, walMode: false)

        let lockURL = legacy.appendingPathComponent("instance.lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

        let identity = try NativeIdentity.ephemeral().deviceID.fingerprint
        await #expect(throws: NativeAutoMigrationError.v1StillRunning) {
            _ = try await NativeMigrationAppService.prepareAutomaticMigration(
                base: base,
                legacySource: legacy,
                identity: identity
            )
        }
        #expect(NativeAutoMigrationStore.loadRecord(base: base) == nil)
    }

    @Test func endToEndAutomaticMigrationHandlesLeftoverWALAndCleansWorkspace() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("v2-base", isDirectory: true)
        let legacy = root.appendingPathComponent("v1-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try createMinimalV1Database(at: legacy, walMode: true)

        // Simulate a leftover -wal sidecar after v1 exited (lock is free).
        let walPath = legacy.appendingPathComponent("state.sqlite3-wal").path
        #expect(FileManager.default.fileExists(atPath: walPath))

        let identity = try NativeIdentity.ephemeral().deviceID.fingerprint
        let prepared = try await NativeMigrationAppService.prepareAutomaticMigration(
            base: base,
            legacySource: legacy,
            identity: identity
        )
        try await NativeMigrationAppService.adoptPreparedAutomaticMigration(
            prepared,
            base: base,
            current: base,
            identity: identity
        )

        // Original v1 directory and its WAL sidecar stay untouched.
        #expect(FileManager.default.fileExists(atPath: walPath))

        // Active runtime selection points to the adopted imported target.
        let selected = try NativeRuntimeLocationStore.load(base: base)
        #expect(selected.resolvingSymlinksInPath().path == prepared.target.resolvingSymlinksInPath().path)

        // Auto-migration record is marked completed and suppresses re-runs.
        let record = try #require(NativeAutoMigrationStore.loadRecord(base: base))
        #expect(record.status == .completed)
        #expect(record.targetID == prepared.target.lastPathComponent)
        #expect(!NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: selected, legacySource: legacy))

        // Transient MigrationWork directory was cleaned up after adoption.
        #expect(!FileManager.default.fileExists(atPath: prepared.workDirectory.path))
    }

    @Test func automaticMigrationIgnoresOversizedIndexRecordsAndOrphanedListMembers() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("v2-base", isDirectory: true)
        let legacy = root.appendingPathComponent("v1-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try createMinimalV1Database(at: legacy, walMode: false)

        // Insert a >1 MiB CRDT `index:*` record (mirrors cl_items search_text in v1)
        // plus a manual list with an orphaned `member:` record whose item is absent from cl_items.
        let dbURL = legacy.appendingPathComponent("state.sqlite3")
        let listJSON = "{\"id\":\"list-1\",\"kind\":\"manual\",\"name\":\"常用\",\"position\":0,\"rules\":[]}"
        let memberJSON = "{\"list_id\":\"list-1\",\"item_id\":\"archive:missing-item-id\"}"
        let sql = """
        INSERT INTO cl_records(key, revision, author, deleted, value) VALUES
          ('index:oversized-item', 1, 'dev-1', 0, '{"search_text":"' || replace(hex(zeroblob(600000)), '00', 'aa') || '"}'),
          ('list:list-1', 2, 'dev-1', 0, '\(listJSON)'),
          ('member:list-1:archive:missing-item-id', 3, 'dev-1', 0, '\(memberJSON)');
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbURL.path, sql]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let identity = try NativeIdentity.ephemeral().deviceID.fingerprint
        let prepared = try await NativeMigrationAppService.prepareAutomaticMigration(
            base: base,
            legacySource: legacy,
            identity: identity
        )
        try await NativeMigrationAppService.adoptPreparedAutomaticMigration(
            prepared,
            base: base,
            current: base,
            identity: identity
        )

        let selected = try NativeRuntimeLocationStore.load(base: base)
        #expect(selected.resolvingSymlinksInPath().path == prepared.target.resolvingSymlinksInPath().path)
        let record = try #require(NativeAutoMigrationStore.loadRecord(base: base))
        #expect(record.status == .completed)
    }

    @Test func legacySourceAppBackfillReadsV1MetadataAndUpdatesMigratedRows() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("DeskFuse", isDirectory: true)
        let runtimeDir = root.appendingPathComponent("Runtime", isDirectory: true)
        let migrationDir = runtimeDir.appendingPathComponent("migration", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: migrationDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        try createMinimalV1Database(at: legacy, walMode: false)
        let v1DB = legacy.appendingPathComponent("state.sqlite3")
        let addMetadataSQL = """
        CREATE TABLE IF NOT EXISTS cl_item_metadata(id INTEGER PRIMARY KEY, summary TEXT NOT NULL);
        INSERT INTO cl_item_metadata(id, summary) VALUES(10, '{"source_app_id":"com.apple.Safari"}');
        INSERT INTO cl_item_metadata(id, summary) VALUES(20, '{"source_app_id":"com.apple.Terminal"}');
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [v1DB.path, addMetadataSQL]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let session = try await HistorySession.open(directory: runtimeDir, ephemeralIdentity: true)
        let insertedID = try await session.insertFixture(text: "migrated without app id")
        let detail = try await session.detail(insertedID)
        let contentHashHex = detail.prepared.offer.contentHash.map { String(format: "%02x", $0) }.joined()

        let reportJSON = """
        {"entries":[{"contentHash":"\(contentHashHex)","v1IDs":[10,20]}]}
        """
        try Data(reportJSON.utf8).write(to: migrationDir.appendingPathComponent("legacy-history-report.json"))

        let mapping = try #require(LegacySourceAppBackfill.readMapping(runtimeDirectory: runtimeDir, legacySource: legacy))
        #expect(mapping[contentHashHex] == "com.apple.Terminal")

        let updated = try await session.backfillSourceAppIDs(mapping)
        #expect(updated == 1)
        let rows = try await session.rows(query: "", favorites: false)
        #expect(rows.first(where: { $0.id == insertedID })?.sourceAppID == "com.apple.Terminal")

        LegacySourceAppBackfill.markCompleted(runtimeDirectory: runtimeDir)
        #expect(FileManager.default.fileExists(atPath: LegacySourceAppBackfill.markerURL(runtimeDirectory: runtimeDir).path))

        let repeated = try await session.backfillSourceAppIDs(mapping)
        #expect(repeated == 0)
        try await session.close()
    }

    @Test(arguments: [NativeAutoMigrationCheckpoint.preferencesSaved, .completionSaved, .selectorCommitted])
    func interruptionAtEachAdoptionWriteLeavesOnlyReadyDataSelected(at interruption: NativeAutoMigrationCheckpoint) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (base, legacy, identity, prepared) = try await prepareWithHistoryOverDefaultQuota(at: root)
        try NativeAutoMigrationStore.saveRecord(.init(status: .pending), base: base)

        await #expect(throws: InterruptedAdoption.stopped) {
            try await NativeMigrationAppService.adoptPreparedAutomaticMigration(prepared, base: base, current: base, identity: identity) {
                if $0 == interruption { throw InterruptedAdoption.stopped }
            }
        }

        let selected = try NativeRuntimeLocationStore.loadRuntime(base: base)
        let selector = base.appendingPathComponent("RuntimeSelection/active.json")
        #expect(!FileManager.default.fileExists(atPath: prepared.workDirectory.path))
        if interruption == .selectorCommitted {
            #expect(selected.directory.path == prepared.target.path)
            #expect(FileManager.default.fileExists(atPath: selector.path))
            #expect(NativeAutoMigrationStore.loadRecord(base: base)?.status == .completed)
            let capacity = try #require(selected.historyCapacity)
            let preferences = NativePreferencesStore(directory: selected.directory.appendingPathComponent("Settings"))
            let persisted = try await preferences.load(requiringPersisted: true)
            await preferences.close()
            #expect(persisted.historyEntries == prepared.importedEntries)
            #expect(capacity.fits(in: persisted))
            let limits = try HistoryLimits(entries: persisted.historyEntries, bytes: persisted.historyPayloadBytes)
            let history = try ClipboardHistoryStore(directory: selected.directory.appendingPathComponent("History"), limits: limits)
            #expect(try await history.statistics().entries == prepared.importedEntries)
            try await history.close()
            #expect(try !NativeRuntimeLocationStore.discardUnreferencedImportedTarget(prepared.target, base: base))
            try NativeRuntimeLocationStore.useOriginal(base: base, expectedCurrent: selected.directory)
            #expect(try !NativeRuntimeLocationStore.discardUnreferencedImportedTarget(prepared.target, base: base))
            #expect(FileManager.default.fileExists(atPath: prepared.target.path))
        } else {
            #expect(selected.directory.path == base.path)
            #expect(!FileManager.default.fileExists(atPath: selector.path))
            #expect(NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: selected.directory, legacySource: legacy))
            #expect(!FileManager.default.fileExists(atPath: prepared.target.path))
        }
    }

    @Test func preferenceWriteFailureLeavesPriorSelectionAndHistoryIntact() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (base, _, identity, prepared) = try await prepareWithHistoryOverDefaultQuota(at: root)
        let previous = NativeRuntimeLocationStore.importedTarget(base: base)
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try NativeRuntimeLocationStore.select(previous, base: base, expectedCurrent: base, planFingerprint: prepared.planFingerprint)
        let selector = base.appendingPathComponent("RuntimeSelection/active.json")
        let savedSelector = try Data(contentsOf: selector)
        let preferences = prepared.target.appendingPathComponent("Settings/preferences.json")

        await #expect(throws: (any Error).self) {
            try await NativeMigrationAppService.adoptPreparedAutomaticMigration(prepared, base: base, current: previous, identity: identity) {
                guard $0 == .beforePreferences else { return }
                if FileManager.default.fileExists(atPath: preferences.path) { try FileManager.default.removeItem(at: preferences) }
                try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: false)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: prepared.workDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: prepared.target.path))
        #expect(try Data(contentsOf: selector) == savedSelector)
        #expect(try NativeRuntimeLocationStore.loadRuntime(base: base).directory.path == previous.path)
    }

    @Test func startupRejectsAnIncompleteOldSelectionAndAnAutomaticTargetMissingPreferences() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (base, legacy, identity, prepared) = try await prepareWithHistoryOverDefaultQuota(at: root)
        let selector = base.appendingPathComponent("RuntimeSelection/active.json")
        try NativeAutoMigrationStore.saveRecord(.init(status: .pending), base: base)
        let oldSelector = Data(#"{"schema":1,"active":"\#(prepared.target.lastPathComponent)"}"#.utf8)
        try oldSelector.write(to: selector, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: selector.path)
        let rejected = try NativeRuntimeLocationStore.loadRuntime(base: base)
        #expect(rejected.rejectedSelection)
        #expect(rejected.directory.path == base.path)
        #expect(NativeAutoMigrationStore.shouldRunOnFirstLaunch(base: base, current: rejected.directory, legacySource: legacy))

        let previous = NativeRuntimeLocationStore.importedTarget(base: base)
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try NativeRuntimeLocationStore.select(previous, base: base, expectedCurrent: base, planFingerprint: prepared.planFingerprint)
        try await NativeMigrationAppService.adoptPreparedAutomaticMigration(prepared, base: base, current: previous, identity: identity)

        let preferencesStore = NativePreferencesStore(directory: prepared.target.appendingPathComponent("Settings"))
        try await preferencesStore.save(NativePreferences())
        await preferencesStore.close()
        let tooSmall = try NativeRuntimeLocationStore.loadRuntime(base: base)
        #expect(tooSmall.rejectedSelection)
        #expect(tooSmall.directory.path == previous.path)
        let preferencesFile = prepared.target.appendingPathComponent("Settings/preferences.json")
        try FileManager.default.removeItem(at: preferencesFile)
        #expect(throws: NativeRuntimeLocationStore.LocationError.automaticPreferencesUnavailable) {
            try NativeRuntimeLocationStore.loadRuntime(base: base)
        }
        try Data("not JSON".utf8).write(to: preferencesFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preferencesFile.path)
        #expect(throws: NativeRuntimeLocationStore.LocationError.automaticPreferencesUnavailable) {
            try NativeRuntimeLocationStore.loadRuntime(base: base)
        }
        #expect(try NativeRuntimeLocationStore.importedHistoryUsage(target: prepared.target).entries == prepared.importedEntries)

        var restored = NativePreferences()
        restored.historyEntries = prepared.importedEntries
        try await preferencesStore.save(restored)
        await preferencesStore.close()
        try FileManager.default.removeItem(at: prepared.target.appendingPathComponent("automatic-migration-ready.json"))
        let unmarked = try NativeRuntimeLocationStore.loadRuntime(base: base)
        #expect(unmarked.rejectedSelection)
        #expect(unmarked.directory.path == previous.path)
        #expect(try NativeRuntimeLocationStore.importedHistoryUsage(target: prepared.target).entries == prepared.importedEntries)
    }

    @Test func legacyCompletedSelectionSurvivesPostMigrationHistoryGrowthBeyondDefaultEntryLimit() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (base, _, _, prepared) = try await prepareWithHistoryOverDefaultQuota(at: root)

        let preferencesStore = NativePreferencesStore(directory: prepared.target.appendingPathComponent("Settings"))
        try await preferencesStore.save(NativePreferences())
        await preferencesStore.close()

        // Simulate a legacy (activeKind == nil) completed migration whose original importedEntries (4752)
        // fit within preferences.historyEntries (5000), while live history.sqlite later grew past 5000 rows
        // (e.g. due to pinned/favorite items). Startup must NOT reject the adopted v2 directory.
        let targetID = prepared.target.lastPathComponent
        let selectorDir = base.appendingPathComponent("RuntimeSelection", isDirectory: true)
        try FileManager.default.createDirectory(at: selectorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try NativeAutoMigrationStore.saveRecord(
            NativeAutoMigrationRecord(status: .completed, targetID: targetID, importedEntries: 4752),
            base: base
        )
        let legacySelector = Data(#"{"schema":1,"active":"\#(targetID)"}"#.utf8)
        let selectorURL = selectorDir.appendingPathComponent("active.json")
        try legacySelector.write(to: selectorURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: selectorURL.path)

        let loaded = try NativeRuntimeLocationStore.loadRuntime(base: base)
        #expect(!loaded.rejectedSelection)
        #expect(loaded.directory.standardizedFileURL == prepared.target.standardizedFileURL)
    }

    private enum InterruptedAdoption: Error { case stopped }

    private func prepareWithHistoryOverDefaultQuota(at root: URL) async throws -> (URL, URL, String, NativeAutoMigrationPrepared) {
        let base = root.appendingPathComponent("v2")
        let legacy = root.appendingPathComponent("v1")
        for directory in [base, legacy] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try createMinimalV1Database(at: legacy, walMode: false)
        let count = NativePreferences().historyEntries + 1
        let sql = """
        WITH RECURSIVE fixture(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM fixture WHERE id < \(count))
        INSERT INTO cl_items(global_id, digest, summary, imported, remote)
        SELECT 'fixture-' || id, printf('%064x', id), '{"preview":"migration fixture"}', id, 1 FROM fixture;
        """
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [legacy.appendingPathComponent("state.sqlite3").path, sql]
        try sqlite.run()
        sqlite.waitUntilExit()
        try #require(sqlite.terminationStatus == 0)
        let identity = String(repeating: "a", count: 64)
        let prepared = try await NativeMigrationAppService.prepareAutomaticMigration(base: base, legacySource: legacy, identity: identity)
        try #require(prepared.importedEntries == count)
        return (base, legacy, identity, prepared)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-auto-migration-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func createMinimalV1Database(at directory: URL, walMode: Bool) throws {
        let fm = FileManager.default
        let dbURL = directory.appendingPathComponent("state.sqlite3")
        let blobsDir = directory.appendingPathComponent("blobs", isDirectory: true)
        try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let lockURL = directory.appendingPathComponent("instance.lock")
        _ = fm.createFile(atPath: lockURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])

        let sql = """
        \(walMode ? "PRAGMA journal_mode=WAL;" : "PRAGMA journal_mode=DELETE;")
        CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY NOT NULL, applied_at INTEGER NOT NULL);
        INSERT INTO schema_migrations(version, applied_at) VALUES(4, 1789964614419);
        CREATE TABLE settings(key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
        CREATE TABLE cl_records(key TEXT PRIMARY KEY, revision INTEGER NOT NULL, author TEXT NOT NULL, deleted INTEGER NOT NULL, value TEXT NOT NULL);
        CREATE TABLE cl_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE cl_blobs(hash TEXT PRIMARY KEY, bytes BLOB NOT NULL);
        CREATE TABLE cl_items(id INTEGER PRIMARY KEY AUTOINCREMENT, global_id TEXT UNIQUE NOT NULL, digest TEXT NOT NULL, summary TEXT NOT NULL, payload BLOB, search_text TEXT NOT NULL DEFAULT '', search_index TEXT NOT NULL DEFAULT '', copied INTEGER, imported INTEGER NOT NULL, ordinary INTEGER NOT NULL DEFAULT 1, blob_hash TEXT, origin_device TEXT, title TEXT, ocr_text TEXT, ocr_version INTEGER NOT NULL DEFAULT 0, remote INTEGER NOT NULL DEFAULT 0, last_used INTEGER);
        CREATE TABLE clipboard_history_v1(id INTEGER PRIMARY KEY NOT NULL, position INTEGER NOT NULL, payload BLOB NOT NULL, copied_at_ms INTEGER);
        INSERT INTO settings(key, value) VALUES('history_retention_limit', '2000');
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbURL.path, sql]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        if walMode {
            // Keep an uncheckpointed WAL file alongside state.sqlite3 by creating a zero-byte/valid WAL
            // if sqlite3 auto-checkpointed on close.
            let wal = directory.appendingPathComponent("state.sqlite3-wal")
            if !fm.fileExists(atPath: wal.path) {
                _ = fm.createFile(atPath: wal.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            }
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
    }
}
