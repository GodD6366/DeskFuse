import AppKit
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite
struct FinderPasteTests {
    @MainActor @Test func pendingRemoteFilesAreNotPasteableAsTextOrFileURLs() throws {
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.finder-paste.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(board.setString("previous local text", forType: .string))

        let marker = try #require(FinderPasteMarker.writePlaceholder(to: board))
        #expect(board.types == [NSPasteboard.PasteboardType(FinderPasteMarker.pasteboardType)])
        #expect(board.string(forType: .string) == nil)
        #expect(board.string(forType: .fileURL) == nil)
        #expect(FinderPasteMarker.readPlaceholder(from: board) == marker.id)
        #expect(marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: board.changeCount,
                                       marker: FinderPasteMarker.readPlaceholder(from: board), online: true))

        board.clearContents()
        #expect(board.setString("new local copy", forType: .string))
        #expect(FinderPasteMarker.readPlaceholder(from: board) == nil)
        #expect(!marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: board.changeCount,
                                        marker: FinderPasteMarker.readPlaceholder(from: board), online: true))
    }

    @Test func interceptsOnlyTheMatchingOnlineFinderPlaceholder() {
        let marker = FinderPasteMarker(id: UUID(), changeCount: 17)
        #expect(marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: 17, marker: marker.id, online: true))
        #expect(!marker.shouldIntercept(frontmost: "com.apple.TextEdit", changeCount: 17, marker: marker.id, online: true))
        #expect(!marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: 18, marker: marker.id, online: true))
        #expect(!marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: 17, marker: UUID(), online: true))
        #expect(!marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: 17, marker: nil, online: true))
        #expect(!marker.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: 17, marker: marker.id, online: false))
    }

    @MainActor @Test func deniedAutomationOffersManualCopyWithoutStartingDownload() async throws {
        var triedDelivery = false
        let outcome = try await FinderPasteWorkflow.run(resolve: { throw FinderPasteFailure.automationDenied }) { _ in triedDelivery = true }
        #expect(outcome == .useManualCopy)
        #expect(!triedDelivery)
        #expect(FinderPasteFailure.automationDenied.localizedDescription.contains("下载并复制"))
    }
}
