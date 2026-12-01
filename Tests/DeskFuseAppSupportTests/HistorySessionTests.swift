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

    @Test func detailQueuesBehindPayloadPreparationInsteadOfFailingAsReaderLimit() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let marker = fixture.directory.appendingPathComponent("recognizing")
        let worker = try fixture.script(#"""
/bin/cat > /dev/null
touch 'MARKER'
sleep 0.4
printf '%s' '{"version":1,"text":"ok","truncated":false,"error":null,"residentBytes":1,"physicalFootprintBytes":1}'
"""#.replacingOccurrences(of: "MARKER", with: marker.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-session-gate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(
            directory: directory, ephemeralIdentity: true, workerExecutable: worker,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: testOCRWorkerExecutable()))
        let board = NSPasteboard(name: .init("DeskFuse-v2-session-gate-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(Data([1, 2, 3]), forType: .png)
        let id = try await session.capture(pasteboardName: board.name.rawValue)

        let recognition = Task { try await session.recognizeText(id) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        // The old single boolean threw HistoryError.readerLimit here and blanked
        // the preview. A queued read must instead wait for its turn.
        let detail = try await session.detail(id)
        #expect(detail.prepared.cachedBytes["public.png"] == Data([1, 2, 3]))
        #expect(try await recognition.value.text == "ok")
        try await session.close()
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
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable)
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

    @Test @MainActor func screenshotWithTemporaryFileURLCapturesBitmapInSubprocessWorkerAndNormalizesTIFF() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-pixpin-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(
            directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable))
        let board = NSPasteboard(name: .init("DeskFuse-v2-pixpin-test-\(UUID())"))
        defer { board.releaseGlobally() }

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 320, height: 180).fill()
        NSGraphicsContext.restoreGraphicsState()
        let rawTIFF = try #require(bitmap.representation(using: .tiff, properties: [:]))

        // Case 1: Screenshot tool writes TIFF bitmap + ephemeral /var/folders file-url onto pasteboard.
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("PixPin_\(UUID().uuidString).png")
        board.prepareLocalContents()
        let item = NSPasteboardItem()
        item.setData(rawTIFF, forType: .tiff)
        item.setString(tempURL.absoluteString, forType: .fileURL)
        #expect(board.writeObjects([item]))

        let capturedID = try await session.capture(pasteboardName: board.name.rawValue)
        let materialized = try await session.publication(capturedID)
        let pngBytes = try #require(materialized.bytes["public.png"])
        #expect(materialized.bytes["public.tiff"] == nil)
        #expect(pngBytes.count < rawTIFF.count)
        #expect(NSBitmapImageRep(data: pngBytes)?.pixelsWide == 320)

        // Case 2: Ephemeral dead file-url alone (no bitmap/text) fails cleanly as .empty, not .fileTransferRequired.
        board.prepareLocalContents()
        board.setString(tempURL.absoluteString, forType: .fileURL)
        await #expect(throws: ClipboardCaptureError.empty) {
            try await session.capture(pasteboardName: board.name.rawValue)
        }

        // Case 3: Real user file-url + Finder icon TIFF still requires file transfer.
        let realUserURL = URL(fileURLWithPath: "/Users/shared/QuarterlyReport.pdf")
        board.prepareLocalContents()
        let fileItem = NSPasteboardItem()
        fileItem.setData(rawTIFF, forType: .tiff)
        fileItem.setString(realUserURL.absoluteString, forType: .fileURL)
        #expect(board.writeObjects([fileItem]))
        await #expect(throws: ClipboardCaptureError.fileTransferRequired) {
            try await session.capture(pasteboardName: board.name.rawValue)
        }

        try await session.close()
    }

    @Test func publicationFastPathBypassesSlowOCRAndCancelledDetailWaiterReleasesCleanly() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let marker = fixture.directory.appendingPathComponent("ocr-running")
        let worker = try fixture.script(#"""
/bin/cat > /dev/null
touch 'MARKER'
sleep 0.6
printf '%s' '{"version":1,"text":"done","truncated":false,"error":null,"residentBytes":1,"physicalFootprintBytes":1}'
"""#.replacingOccurrences(of: "MARKER", with: marker.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-fast-pub-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(
            directory: directory, ephemeralIdentity: true, workerExecutable: worker,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: testOCRWorkerExecutable()))
        let board = NSPasteboard(name: .init("DeskFuse-v2-fast-pub-\(UUID())"))
        defer { board.releaseGlobally() }

        board.prepareLocalContents()
        board.setData(Data([1, 2, 3, 4]), forType: .png)
        let imageID = try await session.capture(pasteboardName: board.name.rawValue)
        let textID = try await session.insertFixture(text: "粘贴历史不等待后台 OCR")

        let ocrTask = Task { try await session.recognizeText(imageID) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))

        // Publication must return immediately on the zero-wait fast path while OCR is still sleeping 0.6s.
        let start = ContinuousClock.now
        let published = try await session.publication(textID)
        let elapsed = ContinuousClock.now - start
        #expect(published.bytes["public.utf8-plain-text"] == Data("粘贴历史不等待后台 OCR".utf8))
        #expect(elapsed < .milliseconds(250))

        // Pre-cancelled detail task must throw CancellationError without wedging the detail gate.
        let cancelledDetail = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.detail(textID)
        }
        await #expect(throws: CancellationError.self) { try await cancelledDetail.value }
        #expect(try await session.detail(textID).text == "粘贴历史不等待后台 OCR")
        #expect(try await ocrTask.value.text == "done")
        try await session.close()
    }
}
