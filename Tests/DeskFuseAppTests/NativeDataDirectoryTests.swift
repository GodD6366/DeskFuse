import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseApp

@MainActor
struct NativeDataDirectoryTests {
    private struct Fixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-active-\(UUID())", isDirectory: true)
        let id = UUID().uuidString.lowercased()
        var selection: URL { base.appendingPathComponent("RuntimeSelection") }
        var target: URL { base.appendingPathComponent("Imported/\(id)", isDirectory: true) }

        func prepare(kind: String? = nil) throws {
            for folder in [selection, target] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            var record: [String: Any] = ["schema": 1, "active": id, "planFingerprint": String(repeating: "a", count: 64)]
            record["activeKind"] = kind
            try write(record, name: "active.json")
        }

        func write(_ object: [String: Any], name: String) throws {
            let file = selection.appendingPathComponent(name)
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }

        func complete(schema: Int = 1, status: String = "completed", targetID: String? = nil) throws {
            try write(["schema": schema, "status": status, "targetID": targetID ?? id, "importedEntries": 1],
                      name: "auto-migration.json")
        }
    }

    @Test(arguments: [false, true])
    func completedSelectionWithoutKindReopensTheSameStore(afterRetry: Bool) async throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try fixture.prepare()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let settings = NativePreferencesStore(directory: fixture.target.appendingPathComponent("Settings"))
        var preferences = NativePreferences.appDefaults
        preferences.permissionOnboardingCompleted = true
        try await settings.save(preferences)
        await settings.close()
        let initial = try await HistorySession.open(directory: fixture.target.appendingPathComponent("History"),
                                                    ephemeralIdentity: true)
        let entry = try await initial.insertText("existing native entry")
        try await initial.close()
        let file = fixture.selection.appendingPathComponent("active.json")
        let original = try Data(contentsOf: file)
        let runtime = AppRuntime(directory: fixture.base, board: board, ephemeral: true)
        var readyCount = 0
        runtime.onReady = { readyCount += 1 }
        if afterRetry {
            runtime.start()
            #expect(runtime.startupError != nil)
            #expect(!runtime.canResetPreferences)
            #expect(runtime.session == nil)
            #expect(runtime.readyAIIntegration == nil)
            #expect(readyCount == 0)
            try fixture.complete(targetID: UUID().uuidString)
            runtime.start()
            #expect(runtime.startupError?.contains("不匹配") == true)
            #expect(!runtime.canResetPreferences)
        }
        try fixture.complete()
        #expect(try NativeDataDirectory.active(in: fixture.base) == fixture.target)
        runtime.start()
        try await waitUntilReady(runtime)
        #expect(readyCount == 1)
        #expect(runtime.directory == fixture.target)
        #expect(runtime.readyAIIntegration != nil)
        #expect(FileManager.default.fileExists(atPath: NativeAIEndpointStore.keyFileURL(forBaseDataDirectory: fixture.target).path))
        #expect(runtime.preferences.permissionOnboardingCompleted)
        #expect(try await runtime.session?.rows(query: "existing native entry", favorites: false).first?.id == entry)
        try await runtime.close()
        #expect(try Data(contentsOf: file) == original)
        for path in ["history.sqlite", "Settings", NativeAIEndpointStore.keyFileName] {
            #expect(!FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent(path).path))
        }
    }

    @Test func confirmedSettingsOnlyStoreDoesNotRequireAHistoryCount() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try fixture.prepare()
        let settings = NativePreferencesStore(directory: fixture.target.appendingPathComponent("Settings"))
        try await settings.save(.appDefaults)
        await settings.close()
        try fixture.write(["schema": 1, "status": "completed", "targetID": fixture.id],
                          name: "auto-migration.json")
        #expect(try NativeDataDirectory.active(in: fixture.base) == fixture.target)
        try fixture.complete()
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
    }

    @Test func invalidConfirmationOrMissingFilesNeverSelectAnEmptyStore() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try fixture.prepare()
        try fixture.complete()
        let settings = fixture.target.appendingPathComponent("Settings/preferences.json")
        let database = fixture.target.appendingPathComponent("History/history.sqlite")
        for file in [database, settings] {
            #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        #expect(try NativeDataDirectory.active(in: fixture.base) == fixture.target)
        try fixture.complete(status: "pending")
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
        try fixture.complete(schema: 2)
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
        try fixture.complete(targetID: UUID().uuidString)
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
        try fixture.complete()
        try fixture.prepare(kind: "unknown")
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: fixture.base) }
        try fixture.prepare(kind: "automatic")
        #expect(try NativeDataDirectory.active(in: fixture.base) == fixture.target)
    }

    private func waitUntilReady(_ runtime: AppRuntime) async throws {
        for _ in 0..<250 where !runtime.isReady && runtime.startupError == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(runtime.isReady)
    }
}
