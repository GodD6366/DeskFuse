import DeskFuseAppSupport
import Testing

@Suite("History panel search action generations")
struct HistorySearchGenerationTests {
    @Test func onlyPublishedResultsCanPasteAndOldActionsCannotResume() {
        var search = HistorySearchGeneration()
        let old = search.begin()
        search.publish(old)
        #expect(search.actionable == old)
        let new = search.begin()
        #expect(search.actionable == nil)
        #expect(!search.allows(old))
        search.publish(old)
        #expect(search.actionable == nil)
        let retry = search.begin()
        search.publish(new)
        #expect(search.actionable == nil)
        search.publish(retry)
        #expect(search.allows(retry))
        #expect(!search.allows(old))
    }

    @Test func backgroundRefreshKeepsPublishedGenerationActionableUntilFilterChanges() {
        var search = HistorySearchGeneration()
        let initial = search.begin()
        search.publish(initial)
        #expect(search.allows(initial))

        // Background historyRevision updates (e.g. Bulk image chunk/completion or OCR)
        // must not invalidate an already-visible list generation mid-click.
        let refreshing = search.beginRefreshing()
        #expect(search.actionable == initial)
        #expect(search.allows(initial))

        search.publish(refreshing)
        #expect(search.actionable == refreshing)
        #expect(search.allows(refreshing))
        #expect(!search.allows(initial))

        // Changing query/filter still clears actionable immediately.
        let filtered = search.begin()
        #expect(search.actionable == nil)
        #expect(!search.allows(refreshing))
        search.publish(filtered)
        #expect(search.allows(filtered))
    }
}
