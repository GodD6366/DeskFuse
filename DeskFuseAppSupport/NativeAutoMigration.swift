import AppKit
import Darwin
import DeskFuseCore
import Foundation

public enum NativeAutoMigrationError: LocalizedError, Equatable, Sendable {
    case v1StillRunning
    case legacySourceMissing

    public var errorDescription: String? {
        switch self {
        case .v1StillRunning:
            return "检测到旧版 DeskFuse 正在运行，退出旧版后即可自动迁入历史与设置。"
        case .legacySourceMissing:
            return "未检测到可导入的旧版 DeskFuse 数据。"
        }
    }
}

public struct NativeAutoMigrationRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending
        case completed
        case skipped
    }

    public let schema: Int
    public let status: Status
    public let timestamp: Date
    public let targetID: String?
    public let importedEntries: Int?
    public let reason: String?

    public init(
        status: Status,
        timestamp: Date = Date(),
        targetID: String? = nil,
        importedEntries: Int? = nil,
        reason: String? = nil
    ) {
        self.schema = 1
        self.status = status
        self.timestamp = timestamp
        self.targetID = targetID
        self.importedEntries = importedEntries
        self.reason = reason
    }
}

/// Tracks whether first-launch automatic migration from v1 has settled
/// (`completed` or explicitly `skipped`) under `<base>/RuntimeSelection/`.
public enum NativeAutoMigrationStore {
    private static let fileName = "auto-migration.json"

    public static func recordURL(base: URL) -> URL {
        base.appendingPathComponent("RuntimeSelection", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public static func loadRecord(base: URL) -> NativeAutoMigrationRecord? {
        let url = recordURL(base: base)
        let stored = (try? Data(contentsOf: url)).flatMap { data in
            data.count <= 8192 ? try? JSONDecoder().decode(NativeAutoMigrationRecord.self, from: data) : nil
        }.flatMap { $0.schema == 1 ? $0 : nil }
        if let runtime = try? NativeRuntimeLocationStore.loadRuntime(base: base) {
            if let completion = runtime.completion {
                return NativeAutoMigrationRecord(status: .completed, timestamp: completion.timestamp,
                                                 targetID: completion.targetID, importedEntries: completion.historyCapacity.entries,
                                                 reason: completion.settingsMigrated ? nil : "history-only")
            }
            if runtime.rejectedSelection, stored?.status != .skipped {
                return NativeAutoMigrationRecord(status: .pending, reason: "target-not-ready")
            }
        }
        return stored
    }

    public static func saveRecord(_ record: NativeAutoMigrationRecord, base: URL) throws {
        let dir = base.appendingPathComponent("RuntimeSelection", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(record)
        let url = recordURL(base: base)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func clearRecord(base: URL) {
        try? FileManager.default.removeItem(at: recordURL(base: base))
    }

    public static func hasLegacyDatabase(in legacySource: URL) -> Bool {
        var isDir: ObjCBool = false
        let db = legacySource.appendingPathComponent("state.sqlite3")
        return FileManager.default.fileExists(atPath: db.path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// Eligible on first launch when:
    /// 1. Runtime is still on the original base root (not already adopted);
    /// 2. Legacy v1 `state.sqlite3` exists;
    /// 3. Either a prior first-launch attempt is still `.pending` (e.g. v1 was
    ///    running or the attempt was interrupted), OR no record exists yet and
    ///    the current v2 history database has zero entries.
    public static func shouldRunOnFirstLaunch(base: URL, current: URL, legacySource: URL) -> Bool {
        guard current.standardizedFileURL == base.standardizedFileURL else { return false }
        guard hasLegacyDatabase(in: legacySource) else { return false }
        if let record = loadRecord(base: base) {
            return record.status == .pending
        }
        guard !NativeRuntimeLocationStore.hasExistingHistoryEntries(in: current) else { return false }
        return true
    }
}

public struct NativeAutoMigrationPrepared: Sendable {
    public let bundle: URL
    public let target: URL
    public let workDirectory: URL
    public let planFingerprint: String
    public let inputFingerprint: String
    public let importedEntries: Int
    public let importedBytes: Int
    public let settingsMigrated: Bool
}

enum NativeAutoMigrationCheckpoint: Sendable {
    case beforePreferences, preferencesSaved, completionSaved, selectorCommitted
}

extension NativeMigrationAppService {
    /// Builds, executes, and reviews a complete v1 -> v2 migration into a fresh
    /// isolated `<base>/Imported/<uuid>` directory without touching the live
    /// runtime or modifying the original v1 directory.
    ///
    /// If v1 is still running (`instance.lock` held), throws
    /// `NativeAutoMigrationError.v1StillRunning` so the caller can retry later.
    /// If v1 has exited cleanly or uncleanly with leftover `-wal`/`-shm`
    /// sidecars, clones the source into a private staging snapshot (APFS CoW)
    /// and checkpoints only the clone.
    @concurrent public static func prepareAutomaticMigration(
        base: URL,
        legacySource: URL,
        identity: String
    ) async throws -> NativeAutoMigrationPrepared {
        guard NativeAutoMigrationStore.hasLegacyDatabase(in: legacySource) else {
            throw NativeAutoMigrationError.legacySourceMissing
        }

        let fm = FileManager.default
        let runID = UUID().uuidString.lowercased()
        let workRoot = base.appendingPathComponent("MigrationWork", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
        try fm.createDirectory(at: workRoot, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])

        var keepWorkRoot = false
        defer {
            if !keepWorkRoot {
                removeTemporaryTree(at: workRoot)
            }
        }

        let (effectiveSource, effectiveLock) = try prepareQuiescentSource(
            legacySource: legacySource,
            workRoot: workRoot
        )

        var createdTargets: [URL] = []
        var succeededTarget: URL?
        defer {
            for candidate in createdTargets where candidate != succeededTarget {
                try? fm.removeItem(at: candidate)
            }
        }

        func attempt(includeSettings: Bool, attemptName: String) throws -> (
            bundle: URL,
            target: URL,
            planFingerprint: String,
            inputFingerprint: String
        ) {
            let attemptWork = workRoot.appendingPathComponent(attemptName, isDirectory: true)
            try fm.createDirectory(at: attemptWork, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let target = NativeRuntimeLocationStore.importedTarget(base: base)
            createdTargets.append(target)

            let config = NativeMigrationConfiguration(
                roots: .init(
                    workspace: attemptWork.appendingPathComponent("workspace", isDirectory: true),
                    source: effectiveSource,
                    staging: attemptWork.appendingPathComponent("staging", isDirectory: true),
                    target: target
                ),
                v1InstanceLock: effectiveLock,
                identity: .init(localDeviceID: identity),
                settings: includeSettings ? .init(database: "state.sqlite3") : nil,
                history: .init(database: "state.sqlite3", blobs: "blobs")
            )
            let configData = try JSONEncoder().encode(config)
            let built = try NativeMigrationPlanner().build(configurationData: configData)
            defer { built.cleanup() }
            let bundle = attemptWork.appendingPathComponent("plan", isDirectory: true)
            try NativeMigrationPlanBundle.save(built, to: bundle)

            let loaded = try NativeMigrationPlanBundle.load(from: bundle)
            _ = try loaded.transaction().run()

            if loaded.requiresUserActivation,
               NativeMigrationReviewActivator().hasReviewModels(in: loaded) {
                let reviewOptions = NativeMigrationReviewActivationOptions(allowPartial: true)
                let report = try NativeMigrationReviewActivator().apply(loaded: loaded, options: reviewOptions)
                if !report.applied {
                    let allSkipped = report.canApply && report.changes.allSatisfy { $0.action == "skip" }
                    if !allSkipped {
                        throw MigrationError.phaseConflict("旧版部分设置存在阻断项，将改用仅迁入剪贴板历史")
                    }
                }
            }
            return (bundle, target, loaded.planFingerprint, loaded.inputFingerprint)
        }

        let completed: (bundle: URL, target: URL, planFingerprint: String, inputFingerprint: String)
        let settingsMigrated: Bool
        do {
            completed = try attempt(includeSettings: true, attemptName: "full")
            settingsMigrated = true
        } catch {
            // If settings conversion or review activation hits a blocked legacy
            // item, retry history-only so clipboard history & blobs still import.
            if let autoError = error as? NativeAutoMigrationError { throw autoError }
            if case MigrationError.sourceNotQuiescent = error {
                throw NativeAutoMigrationError.v1StillRunning
            }
            completed = try attempt(includeSettings: false, attemptName: "history-only")
            settingsMigrated = false
        }

        let usage = try NativeRuntimeLocationStore.importedHistoryUsage(target: completed.target)
        succeededTarget = completed.target
        keepWorkRoot = true

        return NativeAutoMigrationPrepared(
            bundle: completed.bundle,
            target: completed.target,
            workDirectory: workRoot,
            planFingerprint: completed.planFingerprint,
            inputFingerprint: completed.inputFingerprint,
            importedEntries: usage.entries,
            importedBytes: usage.bytes,
            settingsMigrated: settingsMigrated
        )
    }

    /// Commits adoption of a prepared automatic migration inside the app's
    /// maintenance gate, raises target retention limits if migrated history
    /// exceeds defaults, records completion, and removes transient staging work.
    @concurrent public static func adoptPreparedAutomaticMigration(
        _ prepared: NativeAutoMigrationPrepared,
        base: URL,
        current: URL,
        identity: String
    ) async throws {
        try await adoptPreparedAutomaticMigration(prepared, base: base, current: current, identity: identity, checkpoint: { _ in })
    }

    @concurrent static func adoptPreparedAutomaticMigration(
        _ prepared: NativeAutoMigrationPrepared,
        base: URL,
        current: URL,
        identity: String,
        checkpoint: @Sendable (NativeAutoMigrationCheckpoint) throws -> Void
    ) async throws {
        let workParent = base.appendingPathComponent("MigrationWork", isDirectory: true)
        let resolvedParent = try MigrationPaths.canonicalCandidate(workParent)
        guard UUID(uuidString: prepared.workDirectory.lastPathComponent) != nil,
              try MigrationPaths.canonicalCandidate(prepared.workDirectory).path ==
                resolvedParent.appendingPathComponent(prepared.workDirectory.lastPathComponent).path else {
            throw MigrationError.invalidPath("自动迁移工作目录不匹配")
        }
        var committed = false
        defer {
            if committed || (try? NativeRuntimeLocationStore.discardUnreferencedImportedTarget(prepared.target, base: base)) == true {
                removeTemporaryTree(at: prepared.workDirectory)
            }
        }
        let loaded = try NativeMigrationPlanBundle.load(from: prepared.bundle)
        guard try NativeRuntimeLocationStore.isManagedTarget(prepared.target, base: base),
              try MigrationPaths.canonicalCandidate(loaded.paths.resolvedTargetRoot) == MigrationPaths.canonicalCandidate(prepared.target),
              loaded.report.identity.localDeviceID.lowercased() == identity.lowercased(),
              loaded.planFingerprint == prepared.planFingerprint,
              loaded.inputFingerprint == prepared.inputFingerprint else {
            throw MigrationError.phaseConflict("自动迁移计划指纹不一致，已取消切换")
        }

        let status = try loaded.status()
        guard status.committed, !status.rolledBack else {
            throw MigrationError.phaseConflict("自动迁移事务尚未提交，不能切换")
        }

        if loaded.requiresUserActivation,
           NativeMigrationReviewActivator().hasReviewModels(in: loaded) {
            let report = try NativeMigrationReviewActivator().inspect(loaded: loaded)
            if report.journalState == "committed" {
                guard try NativeMigrationReviewActivator().inspectRollback(loaded: loaded).restorable else {
                    throw MigrationError.phaseConflict("已激活配置在其后改变，已取消切换")
                }
            } else {
                guard report.canApply, report.changes.allSatisfy({ $0.action == "skip" }) else {
                    throw MigrationError.phaseConflict("配置审核尚未就绪，已取消切换")
                }
            }
        }

        switch try loaded.transaction().resume() {
        case .committed: break
        case .rolledBack: throw MigrationError.phaseConflict("自动迁移事务已撤回，不能切换")
        }

        let preferencesStore = NativePreferencesStore(directory: prepared.target.appendingPathComponent("Settings", isDirectory: true))
        do {
            var preferences = try await preferencesStore.load()
            preferences.historyEntries = max(preferences.historyEntries, prepared.importedEntries)
            preferences.historyPayloadBytes = max(preferences.historyPayloadBytes, prepared.importedBytes)
            let limits = try HistoryLimits(entries: preferences.historyEntries, bytes: preferences.historyPayloadBytes)
            try NativeRuntimeLocationStore.validateImportedHistory(target: prepared.target, limits: limits)
            try checkpoint(.beforePreferences)
            try await preferencesStore.save(preferences)
            await preferencesStore.close()
        } catch {
            await preferencesStore.close()
            throw error
        }

        try checkpoint(.preferencesSaved)
        try NativeRuntimeLocationStore.saveAutomaticCompletion(
            .init(
                targetID: prepared.target.lastPathComponent,
                historyCapacity: .init(entries: prepared.importedEntries, bytes: prepared.importedBytes),
                settingsMigrated: prepared.settingsMigrated
            ),
            target: prepared.target,
            base: base
        )
        try checkpoint(.completionSaved)
        try NativeRuntimeLocationStore.selectAutomatic(prepared.target, base: base, expectedCurrent: current,
                                                       planFingerprint: prepared.planFingerprint)
        committed = true
        try checkpoint(.selectorCommitted)
    }

    /// Migration plan bundles and backups intentionally mark directories 0500 /
    /// files 0400. Restore owner write bits before deleting transient workdirs.
    private static func removeTemporaryTree(at root: URL) {
        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) {
            var paths: [(URL, Bool)] = []
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                paths.append((url, values?.isDirectory == true))
            }
            for (url, isDir) in paths.reversed() {
                try? fm.setAttributes([.posixPermissions: isDir ? 0o700 : 0o600], ofItemAtPath: url.path)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try? fm.removeItem(at: root)
    }

    private static func prepareQuiescentSource(
        legacySource: URL,
        workRoot: URL
    ) throws -> (source: URL, lock: URL) {
        let fm = FileManager.default
        let dbURL = legacySource.appendingPathComponent("state.sqlite3")
        let lockURL = legacySource.appendingPathComponent("instance.lock")
        let hasLock = fm.fileExists(atPath: lockURL.path)
        let hasSidecar = ["-wal", "-shm", "-journal"].contains { suffix in
            fm.fileExists(atPath: dbURL.path + suffix)
        }
        let hasBlobsDir: Bool = {
            var isDir: ObjCBool = false
            let blobsURL = legacySource.appendingPathComponent("blobs", isDirectory: true)
            return fm.fileExists(atPath: blobsURL.path, isDirectory: &isDir) && isDir.boolValue
        }()

        // Probe quiescence first; if v1 holds instance.lock, report cleanly.
        var probeLease: MigrationQuiescenceLease?
        if hasLock {
            do {
                probeLease = try MigrationQuiescenceLease(url: lockURL)
            } catch MigrationError.sourceNotQuiescent {
                throw NativeAutoMigrationError.v1StillRunning
            }
        } else if isOtherDeskFuseRunning() {
            throw NativeAutoMigrationError.v1StillRunning
        }

        // Fast path: clean stopped v1 directory with instance.lock, blobs dir,
        // and no leftover WAL/SHM sidecars. Close probe lease so planner can acquire it.
        if hasLock, !hasSidecar, hasBlobsDir {
            probeLease?.close()
            return (legacySource, lockURL)
        }

        // Snapshot path: v1 is stopped (we hold the exclusive lock if present),
        // but leftover WAL/SHM sidecars or missing blobs/lock require a private
        // APFS copy-on-write snapshot so the original v1 directory stays untouched.
        defer { probeLease?.close() }
        let snapshotDir = workRoot.appendingPathComponent("snapshot", isDirectory: true)
        try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])

        let snapshotDB = snapshotDir.appendingPathComponent("state.sqlite3")
        try fm.copyItem(at: dbURL, to: snapshotDB)
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try fm.copyItem(at: sidecar, to: URL(fileURLWithPath: snapshotDB.path + suffix))
            }
        }

        let snapshotBlobs = snapshotDir.appendingPathComponent("blobs", isDirectory: true)
        if hasBlobsDir {
            try fm.copyItem(at: legacySource.appendingPathComponent("blobs", isDirectory: true), to: snapshotBlobs)
        } else {
            try fm.createDirectory(at: snapshotBlobs, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }

        // Release v1 lock as soon as the consistent snapshot copy is complete.
        probeLease?.close()
        probeLease = nil

        if hasSidecar {
            try NativeRuntimeLocationStore.checkpointClonedSQLite(at: snapshotDB)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotDB.path)

        let snapshotLock = snapshotDir.appendingPathComponent("instance.lock")
        let created = fm.createFile(atPath: snapshotLock.path, contents: Data(),
                                    attributes: [.posixPermissions: 0o600])
        guard created else {
            throw MigrationError.io(operation: "create snapshot lock", code: errno)
        }
        return (snapshotDir, snapshotLock)
    }

    static func isOtherDeskFuseRunning() -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: NativeAppIdentity.productionBundleID)
            .contains { $0.processIdentifier != myPID && !$0.isTerminated }
    }
}
