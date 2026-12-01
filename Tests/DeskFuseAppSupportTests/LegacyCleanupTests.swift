import Darwin
@testable import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Legacy cleanup guards")
struct LegacyCleanupTests {
    @Test func rejectsEverythingOutsideTheFixedAllowlist() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for path in ["Library/Caches/com.deskfuse.app", "Library/Preferences", "Library/WebKit", "Library/Application Support/DeskFuse/blobs"] {
            let candidate = fixture.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
            #expect(throws: NativeLegacyCleanupError.unsafePath) { try fixture.service.validatedTarget(at: candidate) }
            #expect(FileManager.default.fileExists(atPath: candidate.path))
        }
    }

    @Test func rejectsAllowlistedSymlinkToCurrentVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let history = fixture.active.appendingPathComponent("History/history.sqlite")
        try fixture.write(at: history)
        try FileManager.default.createSymbolicLink(at: fixture.backups, withDestinationURL: fixture.active)
        let sizes = await fixture.service.sizes()
        #expect(sizes[.backups] == .failure(.unsafePath))
        await #expect(throws: NativeLegacyCleanupError.unsafePath) {
            try await fixture.service.remove(.backups, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: history.path))
    }

    @Test func rejectsLegacyRootSymlinkToCurrentVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.legacy)
        try FileManager.default.createSymbolicLink(at: fixture.legacy, withDestinationURL: fixture.base)
        await #expect(throws: NativeLegacyCleanupError.unsafePath) {
            try await fixture.service.remove(.data, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.active.path))
    }

    @Test(arguments: [NativeAutoMigrationRecord.Status?.none, .pending, .skipped])
    func rejectsIncompleteMigration(status: NativeAutoMigrationRecord.Status?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let log = fixture.logs.appendingPathComponent("diagnostics.jsonl")
        try fixture.write(at: log)
        if let status {
            try NativeAutoMigrationStore.saveRecord(.init(status: status), base: fixture.base)
        } else {
            NativeAutoMigrationStore.clearRecord(base: fixture.base)
        }
        #expect(await fixture.service.blockages(context: fixture.context)[.logs] == .migrationIncomplete)
        await #expect(throws: NativeLegacyCleanupError.migrationIncomplete) {
            try await fixture.service.remove(.logs, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test func rejectsOngoingMigrationOrBackfillEvenWithCompletedRecord() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let busy = NativeLegacyCleanup.Context(activeDirectory: fixture.active, migrationInProgress: true)
        for item in NativeLegacyCleanupItem.allCases {
            await #expect(throws: NativeLegacyCleanupError.migrationInProgress) {
                try await fixture.service.remove(item, context: busy)
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.legacy.path))
    }

    @Test func runningProcessOrHeldSingletonRejectsEveryItem() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let running = NativeLegacyCleanup(home: fixture.home, isLegacyRunning: { true })
        let lockURL = fixture.legacy.appendingPathComponent("instance.lock")
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        try fixture.write(at: fixture.logs.appendingPathComponent("diagnostics.jsonl"))
        try fixture.write(at: fixture.backups.appendingPathComponent("backup.sqlite"))
        for service in [running, fixture.service] {
            #expect(await service.blockages(context: fixture.context)[.data] == .legacyRunning)
            for item in NativeLegacyCleanupItem.allCases {
                await #expect(throws: NativeLegacyCleanupError.legacyRunning) {
                    try await service.remove(item, context: fixture.context)
                }
            }
        }
        #expect(FileManager.default.fileExists(atPath: fixture.backups.path))
        #expect(FileManager.default.fileExists(atPath: fixture.logs.path))
    }

    @Test func activeInputBlocksAllCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let log = fixture.logs.appendingPathComponent("diagnostics.jsonl")
        try fixture.write(at: log)
        let busy = NativeLegacyCleanup.Context(activeDirectory: fixture.active, migrationInProgress: false, inputActive: true)
        let blocked = await fixture.service.blockages(context: busy)
        for item in NativeLegacyCleanupItem.allCases {
            #expect(blocked[item] == .inputActive)
            await #expect(throws: NativeLegacyCleanupError.inputActive) {
                try await fixture.service.remove(item, context: busy)
            }
        }
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test func activeHistoryLinkIntoV1PreventsRemoval() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let history = fixture.legacy.appendingPathComponent("state.sqlite3")
        try fixture.write(at: history)
        let historyPath = fixture.active.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: historyPath, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: historyPath.appendingPathComponent("history.sqlite"), withDestinationURL: history)
        await #expect(throws: NativeLegacyCleanupError.activeDataUsesLegacy) {
            try await fixture.service.remove(.data, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: history.path))
    }

    @Test func v2FolderRedirectedIntoV1PreventsRemoval() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let alternate = fixture.base.deletingLastPathComponent().appendingPathComponent("DeskFuse-v2-Development")
        try FileManager.default.createSymbolicLink(at: alternate, withDestinationURL: fixture.legacy)
        await #expect(throws: NativeLegacyCleanupError.activeDataUsesLegacy) {
            try await fixture.service.remove(.data, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.legacy.path))
    }

    @Test func rejectsCompletedRecordWithWrongActiveTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write(at: fixture.logs.appendingPathComponent("diagnostics.jsonl"))
        try fixture.write(at: fixture.backups.appendingPathComponent("backup.sqlite"))
        try NativeAutoMigrationStore.saveRecord(.init(status: .completed, targetID: UUID().uuidString), base: fixture.base)
        let blocked = await fixture.service.blockages(context: fixture.context)
        #expect(blocked == [.data: .activeDataUnverified])
        await #expect(throws: NativeLegacyCleanupError.activeDataUnverified) {
            try await fixture.service.remove(.data, context: fixture.context)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.legacy.path))
    }

    @Test func deletesOnlySelectedTreesAndCountsReleasedBlocks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let log = fixture.logs.appendingPathComponent("diagnostics.jsonl")
        let backup = fixture.backups.appendingPathComponent("old/snapshot.sqlite")
        let legacyDB = fixture.legacy.appendingPathComponent("state.sqlite3")
        let history = fixture.active.appendingPathComponent("History/history.sqlite")
        let shared = fixture.home.appendingPathComponent("Library/Caches/com.deskfuse.app/keep")
        let sharedLink = fixture.logs.appendingPathComponent("keep-hardlink")
        try fixture.write(at: log, size: 8_193)
        try fixture.write(at: backup, size: 16_385)
        try fixture.write(at: legacyDB, size: 32_769)
        try fixture.write(at: history)
        try fixture.write(at: shared)
        try FileManager.default.linkItem(at: shared, to: sharedLink)
        try FileManager.default.createSymbolicLink(at: fixture.legacy.appendingPathComponent("active-link"), withDestinationURL: fixture.active)

        let logBytes = try fixture.allocatedBytes(log)
        let backupBytes = try fixture.allocatedBytes(backup)
        let legacyBytes = try fixture.allocatedBytes(legacyDB)
        let sizes = await fixture.service.sizes()
        #expect(sizes[.logs] == .success(logBytes))
        #expect(sizes[.backups] == .success(backupBytes))
        #expect(sizes[.data] == .success(backupBytes + legacyBytes))
        let lock = fixture.legacy.appendingPathComponent("instance.lock")
        #expect(try await fixture.service.remove(.logs, context: fixture.context) == logBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.logs.path))
        #expect(!FileManager.default.fileExists(atPath: lock.path))
        let lockContents = Data("existing lock".utf8)
        try lockContents.write(to: lock)
        #expect(try await fixture.service.remove(.backups, context: fixture.context) == backupBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.backups.path))
        #expect(try Data(contentsOf: lock) == lockContents)
        #expect(FileManager.default.fileExists(atPath: legacyDB.path))
        let lockBytes = try fixture.allocatedBytes(lock)
        #expect(try await fixture.service.remove(.data, context: fixture.context) == legacyBytes + lockBytes)
        #expect(!fixture.service.hasLegacyFolders())
        #expect(FileManager.default.fileExists(atPath: history.path))
        #expect(FileManager.default.fileExists(atPath: shared.path))
    }

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-cleanup-tests-" + UUID().uuidString)
        let active: URL
        var legacy: URL { home.appendingPathComponent("Library/Application Support/DeskFuse") }
        var backups: URL { legacy.appendingPathComponent("history-import-backups") }
        var logs: URL { home.appendingPathComponent("Library/Logs/DeskFuse") }
        var base: URL { home.appendingPathComponent("Library/Application Support/DeskFuse-v2") }
        var service: NativeLegacyCleanup { NativeLegacyCleanup(home: home) }
        var context: NativeLegacyCleanup.Context { .init(activeDirectory: active, migrationInProgress: false) }

        init() throws {
            active = NativeRuntimeLocationStore.importedTarget(base: home.appendingPathComponent("Library/Application Support/DeskFuse-v2"))
            do {
                for directory in [legacy, active] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
                try NativeRuntimeLocationStore.select(active, base: base, expectedCurrent: base,
                                                      planFingerprint: String(repeating: "a", count: 64))
                try NativeAutoMigrationStore.saveRecord(.init(status: .completed, targetID: active.lastPathComponent), base: base)
            } catch {
                remove()
                throw error
            }
        }

        func write(at url: URL, size: Int = 41) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(repeating: 0x41, count: size).write(to: url)
        }

        func allocatedBytes(_ url: URL) throws -> Int64 {
            var entry = stat()
            try #require(lstat(url.path, &entry) == 0)
            return entry.st_blocks * 512
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }
}
