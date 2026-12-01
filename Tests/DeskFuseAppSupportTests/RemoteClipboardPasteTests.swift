import AppKit
import DeskFuseAppSupport
import Foundation
import Testing

@Suite("Remote clipboard paste placeholder and interception")
@MainActor
struct RemoteClipboardPasteTests {
    @Test func placeholderClearsPreviousClipboardAndExposesOnlyPrivateMarker() throws {
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.remote-paste.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        board.clearContents()
        #expect(board.setString("previous local text", forType: .string))
        #expect(board.string(forType: .string) == "previous local text")

        let payload = RemoteClipboardPasteMarker.Payload(
            id: UUID(),
            offerID: UUID(),
            historyID: UUID(),
            title: "图片",
            byteCount: 4 * 1024 * 1024
        )
        let generation = try #require(RemoteClipboardPasteMarker.writePlaceholder(payload: payload, to: board))

        // Previous content is gone, and no standard text/image type is published.
        #expect(board.string(forType: .string) == nil)
        #expect(board.data(forType: .png) == nil)
        #expect(board.data(forType: .tiff) == nil)
        #expect(board.data(forType: .rtf) == nil)
        #expect(board.data(forType: .html) == nil)
        #expect(board.types == [NSPasteboard.PasteboardType(RemoteClipboardPasteMarker.pasteboardType)])

        let decoded = try #require(RemoteClipboardPasteMarker.readPlaceholder(from: board))
        #expect(decoded == payload)

        let marker = RemoteClipboardPasteMarker(
            id: payload.id,
            offerID: payload.offerID,
            historyID: payload.historyID,
            changeCount: generation
        )
        #expect(marker.shouldIntercept(changeCount: board.changeCount, payload: decoded, online: true))
        #expect(!marker.shouldIntercept(changeCount: board.changeCount, payload: decoded, online: false))
        #expect(!marker.shouldIntercept(changeCount: board.changeCount + 1, payload: decoded, online: true))

        // A new local copy immediately invalidates placeholder interception.
        board.clearContents()
        #expect(board.setString("new user copy", forType: .string))
        #expect(RemoteClipboardPasteMarker.readPlaceholder(from: board) == nil)
        #expect(!marker.shouldIntercept(changeCount: board.changeCount, payload: RemoteClipboardPasteMarker.readPlaceholder(from: board), online: true))
    }

    @Test func progressFractionBoundsReceivedAndTotalBytes() {
        #expect(RemoteClipboardPasteMarker.fraction(receivedBytes: 0, totalBytes: 0) == nil)
        #expect(RemoteClipboardPasteMarker.fraction(receivedBytes: -10, totalBytes: 100) == 0)
        #expect(RemoteClipboardPasteMarker.fraction(receivedBytes: 50, totalBytes: 200) == 0.25)
        #expect(RemoteClipboardPasteMarker.fraction(receivedBytes: 300, totalBytes: 200) == 1)
    }
}
