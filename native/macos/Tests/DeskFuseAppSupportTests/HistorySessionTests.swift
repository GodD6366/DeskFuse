import AppKit
import Darwin
import DeskFuseCore
import DeskFuseOCR
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite("Native history session and capture")
struct HistorySessionTests {
    private var workerExecutable: URL {
        testOCRWorkerExecutable()
    }
    @Test func closingHistoryCancelsWorkerBeforeUnlockingDatabaseAndDoesNotSaveLateText() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let executable = try fixture.sleepingWorker()
        let directory = fixture.directory.appendingPathComponent("history")
        let store = try ClipboardHistoryStore(directory: directory)
        let source = try DeviceID(spkiSHA256: Array(repeating: 13, count: 32))
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.png": Data([1, 2, 3])])
        let id = try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
        try await store.close()
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: executable)
        let recognition = Task { try await session.recognizeText(id) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: fixture.pidFile.path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try fixture.pid()
        try await session.close()
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        await #expect(throws: CancellationError.self) { try await recognition.value }
        #expect(await session.ocrWorkerAttempts().last?.reaped == true)
        let reopened = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        #expect(try await reopened.detail(id).recognized == nil)
        try await reopened.close()
    }
    @Test @MainActor func realVisionRecognizesLocalImageAndPersistsDerivedText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-ocr-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable)
        let board = NSPasteboard(name: .init("DeskFuse-v2-ocr-test-\(UUID())"))
        defer { board.releaseGlobally() }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1000, height: 200).fill()
        ("DeskFuse OCR 7429" as NSString).draw(at: NSPoint(x: 30, y: 65), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 64, weight: .regular), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        board.clearContents()
        board.setData(bitmap.representation(using: .png, properties: [:]), forType: .png)
        let id = try await session.capture(pasteboardName: board.name.rawValue)
        let original = try await session.detail(id).prepared
        let result = try await session.recognizeText(id)
        #expect(result.text.contains("7429"))
        #expect(try await session.rows(query: "7429", favorites: false).map(\.id) == [id])
        #expect(try await session.detail(id).prepared.offer == original.offer)
        #expect(try await session.detail(id).prepared.cachedBytes == original.cachedBytes)
        try await session.close()
        let reopened = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        #expect(try await reopened.detail(id).recognized == result)
        try await reopened.close()
    }

    @Test func invalidImagesAndCancelledRecognitionDoNotReturnText() async throws {
        let worker = LocalImageTextRecognizer()
        await #expect(throws: ImageRecognitionError.invalidImage) { try await worker.recognize(Data([1, 2, 3])) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await worker.recognize(Data([1, 2, 3]))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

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
