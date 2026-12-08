import AppKit
@testable import DeskFuseApp
import DeskFuseCore
import Foundation
import Testing

@MainActor
struct HistoryPanelInteractionTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.deskfuse.tests.history-panel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready())
    }

    @Test func layoutPreferenceHandlesFreshInstallUpgradeAndExplicitChoices() throws {
        // Case 1: Fresh install (empty directory + empty defaults) -> defaults to horizontal (true).
        do {
            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-fresh-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            #expect(!HistoryPanelLayoutPreference.isExistingInstall(runtimeDirectory: dir, defaults: defaults))
            #expect(HistoryPanelLayoutPreference.resolveInitialHorizontal(existingInstall: false, defaults: defaults))
            let seeded = HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: dir, defaults: defaults)
            #expect(seeded)
            #expect(defaults.object(forKey: HistoryPanelLayoutPreference.horizontalKey) as? Bool == true)
        }

        // Case 2: Upgrade from existing install (native v2 root artifacts, legacy migration dirs, or defaults keys) -> preserves vertical (false).
        for marker in ["history.sqlite", "identity.p256.key", "Peers", "Transfers", "Workflows", "Settings/preferences.json", "Identity", "History"] {
            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-existing-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let target = dir.appendingPathComponent(marker)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: target)

            #expect(HistoryPanelLayoutPreference.isExistingInstall(runtimeDirectory: dir, defaults: defaults))
            #expect(!HistoryPanelLayoutPreference.resolveInitialHorizontal(existingInstall: true, defaults: defaults))
            let seeded = HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: dir, defaults: defaults)
            #expect(!seeded)
            #expect(defaults.object(forKey: HistoryPanelLayoutPreference.horizontalKey) as? Bool == false)
        }

        for legacyKey in ["df.native.lastPage", "deskfuse.lastPage", "deskfuse.clipboard.displayMode"] {
            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-defaults-existing-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            defaults.set("grid", forKey: legacyKey)

            #expect(HistoryPanelLayoutPreference.isExistingInstall(runtimeDirectory: dir, defaults: defaults))
            let seeded = HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: dir, defaults: defaults)
            #expect(!seeded)
            #expect(defaults.object(forKey: HistoryPanelLayoutPreference.horizontalKey) as? Bool == false)
        }

        // Case 3: Existing install with explicit horizontal = true -> preserved as true.
        do {
            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-explicit-true-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("History"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            HistoryPanelLayoutPreference.setHorizontal(true, defaults: defaults)

            #expect(HistoryPanelLayoutPreference.resolveInitialHorizontal(existingInstall: true, defaults: defaults))
            let seeded = HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: dir, defaults: defaults)
            #expect(seeded)
            #expect(defaults.object(forKey: HistoryPanelLayoutPreference.horizontalKey) as? Bool == true)
        }

        // Case 4: Fresh install with explicit horizontal = false -> preserved as false.
        do {
            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-explicit-false-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            HistoryPanelLayoutPreference.setHorizontal(false, defaults: defaults)

            #expect(!HistoryPanelLayoutPreference.resolveInitialHorizontal(existingInstall: false, defaults: defaults))
            let seeded = HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: dir, defaults: defaults)
            #expect(!seeded)
            #expect(defaults.object(forKey: HistoryPanelLayoutPreference.horizontalKey) as? Bool == false)
        }
    }

    @Test func inputPromptControllerUsesNonActivatingKeyCapablePanelAbovePopUpMenu() {
        _ = NSApplication.shared
        let controller = HistoryPanelInputPromptController()
        defer { controller.close(restoreParent: false) }

        let panel = controller.promptPanel
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.titled))
        #expect(panel.styleMask.contains(.closable))
        #expect(panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.isFloatingPanel)
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.level.rawValue == NSWindow.Level.popUpMenu.rawValue + 3)

        controller.presentTitleEditor(initialTitle: "旧标题", parentPanel: nil) { _ in }
        #expect(controller.isVisible)
        #expect(controller.window === panel)
        #expect(panel.title == "编辑标题")

        controller.close(restoreParent: false)
        #expect(!controller.isVisible)
        #expect(controller.window == nil)
    }

    @Test func toggleFavoriteRoundTripsInHistoryPanelModel() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-fav-\(UUID().uuidString)", isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let entryID = try await session.insertText("收藏测试条目")
        let panel = HistoryPanelModel(runtime: runtime)
        defer { panel.release() }
        panel.prepareForPresentation(dockMode: true, pasteTargetName: nil)
        try await wait { panel.rows.contains(where: { $0.id == entryID }) }

        let initial = try #require(panel.rows.first(where: { $0.id == entryID }))
        #expect(!initial.favorite)

        // Favorite the entry.
        panel.toggleFavorite(initial)
        try await wait { panel.rows.first(where: { $0.id == entryID })?.favorite == true }
        let favoritesOnly = try await session.rows(query: "", favorites: true)
        #expect(favoritesOnly.contains(where: { $0.id == entryID }))

        // Unfavorite the entry.
        let favorited = try #require(panel.rows.first(where: { $0.id == entryID }))
        panel.toggleFavorite(favorited)
        try await wait { panel.rows.first(where: { $0.id == entryID })?.favorite == false }
        let favoritesAfter = try await session.rows(query: "", favorites: true)
        #expect(!favoritesAfter.contains(where: { $0.id == entryID }))

        try await runtime.close()
    }
}
