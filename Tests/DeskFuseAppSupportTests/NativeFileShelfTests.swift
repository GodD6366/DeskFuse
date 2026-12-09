import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("File shelf references and sending")
@MainActor
struct NativeFileShelfTests {
    @Test func deduplicatesReferencesAndMarksMissingSourcesWithoutCopying() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("document.txt")
        let equivalent = directory.appendingPathComponent("./document.txt")
        let folder = directory.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: original)

        var shelf = NativeFileShelf()
        shelf.add([original, equivalent, folder, URL(string: "https://example.com")!])
        #expect(shelf.urls == [original, folder])
        #expect(await shelf.refreshEntries().map(\.isAvailable) == [true, true])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["document.txt", "Folder"])

        try FileManager.default.removeItem(at: original)
        #expect(await shelf.refreshEntries().map(\.isAvailable) == [false, true])
        shelf.remove([equivalent, folder])
        #expect(shelf.urls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func sendsOneBatchOfAvailableReferencesAndKeepsTheShelfIntact() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.txt")
        let second = directory.appendingPathComponent("second.txt")
        let missing = directory.appendingPathComponent("missing.txt")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        var shelf = NativeFileShelf()
        shelf.add([first, missing, second])

        var calls: [[URL]] = []
        try await shelf.send { calls.append($0) }
        #expect(calls == [[first, second]])
        #expect(shelf.urls == [first, missing, second])

        await #expect(throws: TransferError.closed) {
            try await shelf.send { _ in throw TransferError.closed }
        }
        shelf.remove([first, second])
        await #expect(throws: NativeFileShelf.SendError.noAvailableFiles) {
            try await shelf.send { calls.append($0) }
        }
        #expect(calls == [[first, second]])
    }

    @Test func persistsAnOptionalShelfShortcutWithoutRequiringItInOlderPreferences() throws {
        var preferences = NativePreferences()
        let olderPreferences = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(NativePreferences.self, from: olderPreferences).shelfHotKey == nil)
        preferences.shelfHotKey = NativeHistoryPanelHotKeyDefaults.shelfBinding
        let currentPreferences = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(NativePreferences.self, from: currentPreferences).shelfHotKey == preferences.shelfHotKey)
    }

    @Test func shelfIsEnabledForNewAndExistingInstallsAndRemembersOptOut() throws {
        var preferences = NativePreferences()
        preferences.shelfHotKey = NativeHistoryPanelHotKeyDefaults.shelfBinding
        #expect(preferences.fileShelfAvailable)
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        old.removeValue(forKey: "fileShelfEnabled")
        let migrated = try JSONDecoder().decode(NativePreferences.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(migrated.fileShelfAvailable)
        preferences.fileShelfEnabled = false
        let restored = try JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(preferences))
        #expect(!restored.fileShelfAvailable && restored.isFeatureEnabled(.files))
        #expect(restored.shelfHotKey == preferences.shelfHotKey)
    }

    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-file-shelf-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.standardizedFileURL
    }
}
