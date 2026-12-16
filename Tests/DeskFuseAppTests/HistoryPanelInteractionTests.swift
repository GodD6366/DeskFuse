import AppKit
@testable import DeskFuseApp
import DeskFuseCore
import Foundation
import SwiftUI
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

    @Test func dockHoverPreviewSkipsFullyDisplayedTextCardAndHidesPrevious() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-hover-\(UUID().uuidString)", isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        let shortID = try await session.insertText("短文本")
        let longID = try await session.insertText(String(repeating: "超长文本内容", count: 80))

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 800, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.orderBack(nil)
        defer { hostWindow.orderOut(nil) }

        let panel = HistoryPanelModel(runtime: runtime)
        panel.hostWindowProvider = { hostWindow }
        defer { panel.release() }

        panel.prepareForPresentation(dockMode: true, pasteTargetName: nil)
        try await wait {
            panel.rows.contains(where: { $0.id == shortID })
                && panel.rows.contains(where: { $0.id == longID })
        }

        // Hovering a fully displayed text card must never activate hover preview.
        panel.dockCardHoverChanged(shortID, inside: true, allowsPreview: false)
        try await Task.sleep(for: .milliseconds(500))
        #expect(panel.dockHoverActiveEntryID == nil)

        // Hovering a truncated card activates hover preview after open delay,
        // and moving to a fully displayed text card immediately hides it.
        panel.dockCardHoverChanged(longID, inside: true, allowsPreview: true)
        try await wait { panel.dockHoverActiveEntryID == longID }
        panel.dockCardHoverChanged(shortID, inside: true, allowsPreview: false)
        #expect(panel.dockHoverActiveEntryID == nil)

        try await runtime.close()
    }

    @Test func dockCardMeasurableTextDetectsVisualWrappingTruncationAccurately() async throws {
        _ = NSApplication.shared

        func measure(_ text: String, maxLines: Int) async throws -> Bool {
            var latest: Bool?
            let host = NSHostingView(
                rootView: DockCardMeasurableText(
                    text: text,
                    maxLines: maxLines,
                    measureTruncation: true,
                    onTruncationMeasured: { latest = $0 }
                )
                .frame(width: 226, alignment: .topLeading)
            )
            let window = NSWindow(
                contentRect: NSRect(x: 40, y: 40, width: 252, height: 234),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            try await wait { latest != nil }
            return try #require(latest as Bool?)
        }

        // Single short line fits completely.
        #expect(!(try await measure("brew install deskfuse", maxLines: 6)))

        // 6 short lines with trailing newline fit completely in 6 lines, but truncate in 5-line titled card.
        let sixLines = "第 1 行\n第 2 行\n第 3 行\n第 4 行\n第 5 行\n第 6 行\n"
        #expect(!(try await measure(sixLines, maxLines: 6)))
        #expect(try await measure(sixLines, maxLines: 5))

        // 3 explicit lines that wrap beyond 6 lines at 226pt width (matching screenshot scenario) truncate!
        let wrappedLong = """
        请将 https://shop44714196.youzan.com/shopping-mcp 新增为远程 MCP 服务（名称：yz-shop44714196）
        Token:
        O_d9I1z65VQJTcGvJ9D6o8pRaoLc1234567890abcdef1234567890
        """
        #expect(try await measure(wrappedLong, maxLines: 6))
    }

    @Test func dockJumpToStartFloatingButtonAppearsOnlyWhenHorizontallyScrolled() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-jump-\(UUID().uuidString)", isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        for index in 1...10 {
            _ = try await session.insertText("横向卡片测试内容 #\(index)")
        }

        let controller = HistoryPanelController(runtime: runtime)
        controller.autoDismissEnabled = false
        defer { controller.teardown() }

        controller.present(atPointer: false, statusButton: nil, forceDockMode: true)
        controller.model.dockRevealed = true
        try await wait { controller.model.rows.count == 10 }
        try await Task.sleep(for: .milliseconds(250))

        let rootView = try #require(controller.panelWindow?.contentView)

        func findHorizontalScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view as? NSScrollView,
               let doc = scrollView.documentView,
               doc.frame.width > scrollView.contentView.bounds.width + 0.5,
               doc.frame.height <= scrollView.contentView.bounds.height + 0.5 {
                return scrollView
            }
            for child in view.subviews {
                if let found = findHorizontalScrollView(in: child) {
                    return found
                }
            }
            return nil
        }

        func hasVisibleFloatingJumpButtonView(in view: NSView) -> Bool {
            if view.isHidden || view.alphaValue <= 0.01 {
                return false
            }
            if abs(view.frame.width - 36) < 1 && abs(view.frame.height - 36) < 1 {
                return true
            }
            return view.subviews.contains(where: hasVisibleFloatingJumpButtonView(in:))
        }

        let scrollView = try #require(findHorizontalScrollView(in: rootView))
        // Initially at the leftmost edge -> floating jump-to-start button must be hidden.
        #expect(scrollView.contentView.bounds.origin.x <= 1)
        #expect(!controller.model.dockScrolledFromStart)
        #expect(!hasVisibleFloatingJumpButtonView(in: rootView))

        // Scroll right past threshold -> model flips true and 36x36 floating button mounts in overlay.
        scrollView.contentView.scroll(to: NSPoint(x: 240, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await wait { controller.model.dockScrolledFromStart && hasVisibleFloatingJumpButtonView(in: rootView) }

        // Scroll back to leftmost edge -> model flips false and floating button disappears cleanly.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await wait { !controller.model.dockScrolledFromStart && !hasVisibleFloatingJumpButtonView(in: rootView) }

        // Scroll right again, then switch to an empty filter -> floating button hides and stays hidden.
        scrollView.contentView.scroll(to: NSPoint(x: 240, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await wait { controller.model.dockScrolledFromStart && hasVisibleFloatingJumpButtonView(in: rootView) }

        controller.model.selectFilter(favorites: true)
        try await wait { controller.model.rows.isEmpty && !controller.model.dockScrolledFromStart && !hasVisibleFloatingJumpButtonView(in: rootView) }

        try await runtime.close()
    }

    @Test func verticalFilterCapsuleScrollsInsideIntactTrackWhenOverflowing() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-filter-capsule-\(UUID().uuidString)", isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: directory)
        }

        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)

        _ = try await session.insertText("竖屏顶部胶囊测试条目")

        let controller = HistoryPanelController(runtime: runtime)
        controller.autoDismissEnabled = false
        defer { controller.teardown() }

        func findHorizontalScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view as? NSScrollView,
               let doc = scrollView.documentView,
               doc.frame.width > scrollView.contentView.bounds.width + 0.5,
               doc.frame.height <= scrollView.contentView.bounds.height + 0.5 {
                return scrollView
            }
            for child in view.subviews {
                if let found = findHorizontalScrollView(in: child) {
                    return found
                }
            }
            return nil
        }

        controller.present(atPointer: false, statusButton: nil, forceDockMode: false)
        try await wait { !controller.model.rows.isEmpty }
        try await Task.sleep(for: .milliseconds(200))

        let rootView = try #require(controller.panelWindow?.contentView)
        // With only built-in tabs (all/image/favorites), ViewThatFits chooses the compact non-scrolling capsule.
        #expect(findHorizontalScrollView(in: rootView) == nil)

        // Add custom lists so tabs overflow the vertical header's available width (matching BUG/APP screenshot).
        _ = try await session.createList(name: "BUG")
        _ = try await session.createList(name: "APP")
        _ = try await session.createList(name: "DESIGN")
        controller.model.reload(immediate: true)
        try await wait { controller.model.lists.count == 3 }
        try await wait { findHorizontalScrollView(in: rootView) != nil }

        let filterScroll = try #require(findHorizontalScrollView(in: rootView))
        #expect(abs(filterScroll.frame.height - 32) <= 2.5)
        let doc = try #require(filterScroll.documentView)
        #expect(doc.frame.width > filterScroll.contentView.bounds.width + 10)

        // Scrolling inside the intact capsule track moves horizontally to the trailing end cleanly.
        let maxX = max(0, doc.frame.width - filterScroll.contentView.bounds.width)
        filterScroll.contentView.scroll(to: NSPoint(x: maxX, y: 0))
        filterScroll.reflectScrolledClipView(filterScroll.contentView)
        #expect(filterScroll.contentView.bounds.origin.x > 1)

        try await runtime.close()
    }
}
