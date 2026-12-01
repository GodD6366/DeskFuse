import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Clipboard history infinite scrolling")
struct HistoryPaginationTests {
    @Test func shortContentKeepsLoadingWhileMoreRowsFit() throws {
        var pagination = HistoryPagination()
        pagination.publish(nextOffset: 2, generation: 1)
        let request = try #require(pagination.next)
        #expect(HistoryPagination.trigger(request, distance: 500, viewportLength: 400) == nil)
        #expect(HistoryPagination.trigger(request, distance: 80, viewportLength: 400) == request)
        #expect(HistoryPagination.trigger(request, distance: -80, viewportLength: 0) == nil)
        #expect(HistoryPagination.trigger(request, distance: -80, viewportLength: 400) == request)
        let began = pagination.beginAppend(request)
        let beganTwice = pagination.beginAppend(request)
        #expect(began)
        #expect(!beganTwice)

        let first = entry()
        let second = entry()
        let third = entry()
        let lookAhead = entry()
        let page = HistoryPagination.Page([second, third, lookAhead], offset: request.offset, pageSize: 2)
        let appended = pagination.append(page, for: request, to: [first, second])
        let rows = try #require(appended)
        #expect(rows.map(\.id) == [first.id, second.id, third.id])
        let beganStalePage = pagination.beginAppend(request)
        #expect(!beganStalePage)
        let next = try #require(pagination.next)
        #expect(next.offset == 4)
        #expect(HistoryPagination.trigger(next, distance: -80, viewportLength: 400) == next)
    }

    @Test func changingSearchRejectsTheOutstandingAppendEvenAtTheSameOffset() throws {
        var pagination = HistoryPagination()
        pagination.publish(nextOffset: 2, generation: 1)
        let old = try #require(pagination.next)
        let beganOld = pagination.beginAppend(old)
        #expect(beganOld)

        pagination.reset()
        pagination.publish(nextOffset: 2, generation: 2)
        let current = try #require(pagination.next)
        let beganStaleSearch = pagination.beginAppend(old)
        let beganCurrent = pagination.beginAppend(current)
        #expect(!beganStaleSearch)
        #expect(beganCurrent)
        let page = HistoryPagination.Page([entry()], offset: current.offset, pageSize: 2)
        let stale = pagination.append(page, for: old, to: [])
        #expect(stale == nil)
        pagination.cancelAppend(old)
        let updated = pagination.append(page, for: current, to: [])
        #expect(updated?.count == 1)
        #expect(pagination.next == nil)
    }

    @Test func pagesKeepSearchFavoritesAndListFiltersAndStopOnExactPageSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-history-scroll-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        let list = try await session.createList(name: "Paging fixtures")
        var expected = Set<UUID>()
        for index in 1...4 {
            let id = try await session.insertFixture(text: "needle match \(index)")
            try await session.favorite(id, mode: .reference)
            try await session.addListMember(id, to: list.id)
            expected.insert(id)
        }
        let queryMismatch = try await session.insertFixture(text: "different text")
        try await session.favorite(queryMismatch, mode: .reference)
        try await session.addListMember(queryMismatch, to: list.id)
        let notFavorite = try await session.insertFixture(text: "needle not favorite")
        try await session.addListMember(notFavorite, to: list.id)
        let notInList = try await session.insertFixture(text: "needle not in list")
        try await session.favorite(notInList, mode: .reference)

        let query = HistoryPagination.Query(text: "needle", favorites: true, kind: .text, listID: list.id)
        let first = try await query.page(in: session, size: 2, offset: 0)
        #expect(first.rows.count == 2)
        let offset = try #require(first.nextOffset)
        let last = try await query.page(in: session, size: 2, offset: offset)
        #expect(last.rows.count == 2)
        #expect(last.nextOffset == nil)
        #expect(Set((first.rows + last.rows).map(\.id)) == expected)
        try await session.close()
    }

    private func entry() -> HistoryEntry {
        HistoryEntry(id: UUID(), preview: "", title: "", favorite: false, offlineFavorite: false,
                     availability: .local, lastUsedMilliseconds: 0, formats: [], recognizedPreview: nil)
    }
}
