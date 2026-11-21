import AppKit
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite("Native history session and capture")
struct HistorySessionTests {
    @Test func actorSessionCapturesNamedClipboardAndSupportsPagingFavorites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-session-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        let name = "DeskFuse-v2-session-test-\(UUID())"
        let board = NSPasteboard(name: .init(name))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("原生会话测试", forType: .string)
        let id = try await session.capture(pasteboardName: name)
        #expect(try await session.detail(id).text == "原生会话测试")
        try await session.favorite(id, mode: .offline)
        #expect(try await session.rows(query: "会话", favorites: true).map(\.id) == [id])
        #expect(try await session.rows(query: "", favorites: false, offset: 100).isEmpty)
        try await session.close()
    }

    @Test func sensitiveAndOwnPublicationsAreNotRecollected() async throws {
        let capture = LocalClipboardCapture()
        let source = try DeviceID(spkiSHA256: Array(repeating: 5, count: 32))
        let name = "DeskFuse-v2-sensitive-test-\(UUID())"
        let board = NSPasteboard(name: .init(name))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("private", forType: .string)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        await #expect(throws: ClipboardCaptureError.sensitive) { try await capture.capture(name: name, source: source) }
        board.clearContents()
        board.setString("own", forType: .string)
        board.setString("v2", forType: .init("cc.godd.deskfuse.origin"))
        await #expect(throws: ClipboardCaptureError.ownPublication) { try await capture.capture(name: name, source: source) }
    }

    @Test func filePathsAreNotMistakenForTransferredFiles() async throws {
        let capture = LocalClipboardCapture()
        let source = try DeviceID(spkiSHA256: Array(repeating: 5, count: 32))
        let name = "DeskFuse-v2-file-test-\(UUID())"
        let board = NSPasteboard(name: .init(name))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("file:///other-device/file", forType: .fileURL)
        await #expect(throws: ClipboardCaptureError.fileTransferRequired) { try await capture.capture(name: name, source: source) }
    }

    @Test func currentPinsCanBeReconciledAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-pins-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ClipboardHistoryStore(directory: directory)
        let source = try DeviceID(spkiSHA256: Array(repeating: 5, count: 32))
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data("protected".utf8)])
        let id = try await store.store(PreparedClipboard(offer: snapshot.offer))
        _ = try await store.protectCurrent(id)
        _ = try await store.protectCurrent(id)
        #expect(try await store.reconcileCurrent(offerID: snapshot.offer.entryID) != nil)
        #expect(try await store.statistics().protectedReferences == 1)
        #expect(try await store.reconcileCurrent(offerID: nil) == nil)
        #expect(try await store.statistics().protectedReferences == 0)
        try await store.close()
    }
}
