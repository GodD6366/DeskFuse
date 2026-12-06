import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseApp

@MainActor
struct HistoryBatchDeletionTests {
    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(ready())
    }

    @Test func unprotectedSingleAndBatchDeleteSkipConfirmationAndSucceedImmediately() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-batch-del-\(UUID())")
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let id1 = try await session.insertText("bash -n scripts/build.sh #1")
        let id2 = try await session.insertText("bash -n scripts/build.sh #2")
        let id3 = try await session.insertText("bash -n scripts/build.sh #3")
        let id4 = try await session.insertText("bash -n scripts/build.sh #4")

        // Copy id2 so it also holds a durable current-clipboard protection pin.
        try await runtime.copy(id2)

        let model = HistoryModel(runtime: runtime)
        await model.refresh()
        #expect(model.rows.count == 4)

        // Single delete of a fresh unprotected entry skips confirmation and removes immediately.
        let firstEntry = try #require(model.rows.first { $0.id == id1 })
        #expect(!firstEntry.isCollectionProtected)
        model.requestDelete([firstEntry])
        #expect(model.pendingDeletion == nil)
        try await wait { !model.actionBusy && !model.rows.contains(where: { $0.id == id1 }) }
        #expect(model.error == nil)

        // Range selection (Shift+click) across remaining rows, including the current-pinned entry.
        let remainingOrdered = model.rows.map(\.id)
        #expect(remainingOrdered.count == 3)
        model.handleItemClick(remainingOrdered[0], modifiers: [])
        model.handleItemClick(remainingOrdered[2], modifiers: [.shift])
        #expect(model.isSelecting)
        #expect(model.selectedIDs == Set([id2, id3, id4]))

        // Batch delete of all unprotected entries skips confirmation and removes all of them.
        model.requestDeleteSelected()
        #expect(model.pendingDeletion == nil)
        try await wait { !model.actionBusy && model.rows.isEmpty }
        #expect(model.error == nil)
        #expect(!model.isSelecting)
        #expect(model.selectedIDs.isEmpty)
        #expect(try await session.rowCount(query: "", favorites: false) == 0)
        try await runtime.close()
    }

    @Test func protectedEntriesRequireConfirmationAndSupportSelectiveOrFullBatchDelete() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-batch-prot-\(UUID())")
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let plainID = try await session.insertText("regular history row")
        let favID = try await session.insertText("favorited history row")
        let listedID = try await session.insertText("custom list history row")

        try await session.favorite(favID, mode: .reference)
        let list = try await session.createList(name: "APP")
        try await session.addListMember(listedID, to: list.id)

        let model = HistoryModel(runtime: runtime)
        await model.refresh()

        // Deleting a single favorite opens confirmation instead of deleting directly.
        let favEntry = try #require(model.rows.first { $0.id == favID })
        #expect(favEntry.isCollectionProtected)
        model.requestDelete([favEntry])
        let singlePlan = try #require(model.pendingDeletion)
        #expect(singlePlan.requiresConfirmation)
        #expect(singlePlan.allIDs == [favID])
        #expect(model.rows.contains(where: { $0.id == favID }))

        // Confirming deletes the favorite cleanly without protectedEntry error.
        model.pendingDeletion = nil
        await model.removeEntries(singlePlan.allIDs, includeProtected: true)
        #expect(model.error == nil)
        #expect(!model.rows.contains(where: { $0.id == favID }))

        // Selecting both plain + custom-list entries requires confirmation and exposes both subsets.
        model.selectAllVisible()
        #expect(model.selectedIDs == Set([plainID, listedID]))
        model.requestDeleteSelected()
        let mixedPlan = try #require(model.pendingDeletion)
        #expect(mixedPlan.totalCount == 2)
        #expect(mixedPlan.protectedCount == 1)
        #expect(mixedPlan.unprotectedCount == 1)
        #expect(mixedPlan.unprotectedIDs == [plainID])

        // Option: delete only unprotected entries.
        model.pendingDeletion = nil
        await model.removeEntries(mixedPlan.unprotectedIDs, includeProtected: false)
        #expect(model.error == nil)
        #expect(model.rows.map(\.id) == [listedID])

        // Confirming full deletion removes the listed entry too and updates list member count.
        await model.removeEntries([listedID], includeProtected: true)
        #expect(model.error == nil)
        #expect(model.rows.isEmpty)
        let refreshedList = try #require(model.lists.first { $0.id == list.id })
        #expect(refreshedList.memberCount == 0)
        try await runtime.close()
    }

    @Test func switchingFiltersExitsBatchSelectionMode() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-batch-filter-\(UUID())")
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let id1 = try await session.insertText("item one")
        let id2 = try await session.insertText("item two")
        try await session.favorite(id2, mode: .reference)

        let model = HistoryModel(runtime: runtime)
        await model.refresh()
        model.handleItemClick(id1, modifiers: [.command])
        #expect(model.isSelecting)
        #expect(model.selectedIDs.contains(id1))

        model.favorites = true
        await model.refresh()
        #expect(!model.isSelecting)
        #expect(model.selectedIDs.isEmpty)
        try await runtime.close()
    }

    @Test func historyPanelDirectDeletesUnprotectedAndConfirmsProtected() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-panel-del-\(UUID())")
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let plainID = try await session.insertText("panel plain entry")
        let favID = try await session.insertText("panel favorite entry")
        try await session.favorite(favID, mode: .reference)

        let panel = HistoryPanelModel(runtime: runtime)
        defer { panel.release() }
        panel.prepareForPresentation(dockMode: false, pasteTargetName: nil)
        try await wait { panel.rows.count == 2 }

        // Direct delete of unprotected entry skips confirmation.
        panel.delete(plainID)
        #expect(panel.pendingDeleteEntry == nil)
        try await wait { !panel.rows.contains(where: { $0.id == plainID }) }
        #expect(panel.error == nil)

        // Deleting favorite entry stages confirmation first, then deletes cleanly on confirm.
        panel.delete(favID)
        let pending = try #require(panel.pendingDeleteEntry)
        #expect(pending.id == favID)
        #expect(panel.rows.contains(where: { $0.id == favID }))

        panel.confirmDelete(pending)
        try await wait { !panel.rows.contains(where: { $0.id == favID }) }
        #expect(panel.error == nil)
        try await runtime.close()
    }
}
