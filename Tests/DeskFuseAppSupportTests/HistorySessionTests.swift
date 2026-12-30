import AppKit
import Darwin
import DeskFuseCore
import DeskFuseOCR
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite("Native history session and capture")
struct HistorySessionTests {
    @Test @MainActor func remoteAppliedImageIsNeverRecapturedAsLocalOrRebroadcast() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable)
        let board = NSPasteboard(name: .init("DeskFuse-image-echo-\(UUID())"))
        defer { board.releaseGlobally() }
        func write(_ pixels: [UInt8]) throws {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 8,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 64, bitsPerPixel: 32))
            let data = try #require(bitmap.bitmapData)
            for (index, value) in pixels.enumerated() {
                let offset = ((7 - index / 16) * 16 + index % 16) * 4
                data[offset] = value
                data[offset + 1] = 64
                data[offset + 2] = 128
                data[offset + 3] = 255
            }
            board.clearContents()
            board.setData(try #require(bitmap.representation(using: .png, properties: [:])), forType: .png)
        }
        let original = Array(UInt8(0)..<128)
        try write(original)
        let first = try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
        await session.noteRemoteApply(try await session.publication(first))
        // A late OS re-encode is still the same remote item. The receiver must
        // never capture it as local or broadcast it, even after the quiet window.
        try await Task.sleep(for: .seconds(3.2))
        try write(Array(original.dropFirst(3)) + [111, 123, 100])
        await #expect(throws: ClipboardCaptureError.ownPublication) {
            try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
        }
        var echoed = original
        for _ in 0..<5 {
            echoed = Array(echoed.dropFirst(3)) + [111, 123, 100]
            try write(echoed)
            await #expect(throws: ClipboardCaptureError.ownPublication) {
                try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
            }
        }
        #expect(try await session.rows(query: "", favorites: false).map(\.id) == [first])
        // A genuinely different local image is still captured normally.
        var edited = Array(echoed.dropFirst(3)) + [111, 123, 100]
        edited[50] = 250
        try write(edited)
        let second = try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
        #expect(second != first)
        try write(Array(edited.dropFirst(3)) + [12, 13, 14])
        #expect(try await session.capture(pasteboardName: board.name.rawValue) != second)
        try await session.close()
    }

    @Test @MainActor func remoteAppliedTextIsNotCapturedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable)
        let board = NSPasteboard(name: .init("DeskFuse-text-echo-\(UUID())"))
        defer { board.releaseGlobally() }
        let source = try DeskFuseCore.DeviceID(spkiSHA256: Array(repeating: 7, count: 32))
        let snapshot = try LocalClipboardSnapshot(source: source,
                                                  bytes: ["public.utf8-plain-text": Data("remote text".utf8),
                                                          "public.html": Data("<b>remote text</b>".utf8)])
        await session.noteRemoteApply(try MaterializedClipboard(offer: snapshot.offer, bytes: snapshot.bytes))
        board.clearContents()
        board.setString("remote text", forType: .string)
        await #expect(throws: ClipboardCaptureError.ownPublication) {
            try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
        }
        let copied = try await session.capture(pasteboardName: board.name.rawValue)
        #expect(try await session.rows(query: "remote text", favorites: false).map(\.id) == [copied])
        board.clearContents()
        board.setString("local text", forType: .string)
        _ = try await session.capture(pasteboardName: board.name.rawValue, automaticSync: true)
        try await session.close()
    }

    @Test @MainActor func finderHistoryKeepsMultiFileReferencesPrivateAndDeduplicatesAcrossCaptureAndRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable)
        let urls = ["notes.pdf", "archive.zip"].map { directory.appendingPathComponent($0) }
        for url in urls { try Data([1, 2, 3]).write(to: url) }
        let board = NSPasteboard(name: .init("FinderHistory-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(board.writeObjects(urls as [NSURL]))
        let generation = board.changeCount, name = board.name.rawValue
        async let first = session.capture(pasteboardName: name, expectedChangeCount: generation, sourceAppID: "com.apple.finder")
        async let second = session.capture(pasteboardName: name, expectedChangeCount: generation, sourceAppID: "com.apple.finder")
        let (id, duplicate) = try await (first, second)
        #expect(id == duplicate)
        try await session.close()
        let reopened = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        let rows = try await reopened.rows(query: "archive", favorites: false, kind: .file)
        #expect(rows.map(\.id) == [id])
        #expect(rows.first?.preview == "notes.pdf、archive.zip")
        #expect(rows.first.map(HistoryCardKind.classify) == .file)
        #expect(try await reopened.kindCounts().count(.text) == 0)
        #expect(try await reopened.fileReference(id) == .local(urls))
        await #expect(throws: HistoryError.missingEntry) { try await reopened.publication(id) }
        try await reopened.remove(id)
        #expect(try await reopened.fileReference(id) == nil)
        #expect(FileManager.default.fileExists(atPath: urls[0].path))
        try await reopened.close()
    }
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
        let pid = try await fixture.waitForPID()
        try await session.close()
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        await #expect(throws: CancellationError.self) { try await recognition.value }
        #expect(await session.ocrWorkerAttempts().last?.reaped == true)
        let reopened = try await HistorySession.open(directory: directory, ephemeralIdentity: true)
        #expect(try await reopened.detail(id).recognized == nil)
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

        let realUserURL = directory.appendingPathComponent("QuarterlyReport.pdf")
        try Data([1, 2, 3]).write(to: realUserURL)
        board.prepareLocalContents()
        let fileItem = NSPasteboardItem()
        fileItem.setData(rawTIFF, forType: .tiff)
        fileItem.setString(realUserURL.absoluteString, forType: .fileURL)
        #expect(board.writeObjects([fileItem]))
        let fileID = try await session.capture(pasteboardName: board.name.rawValue, expectedChangeCount: board.changeCount, sourceAppID: "com.apple.finder")
        #expect(try await session.fileReference(fileID) == .local([realUserURL]))
        #expect(try await session.rows(query: "QuarterlyReport", favorites: false, kind: .file).map(\.id) == [fileID])

        try await session.close()
    }

    @Test @MainActor func feishuJPEGBitmapAndImageFileURLProduceImageHistory() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appendingPathComponent("history")
        let session = try await HistorySession.open(directory: directory, ephemeralIdentity: true,
            workerExecutable: workerExecutable, clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable))
        let board = NSPasteboard(name: .init("DeskFuse-Lark-\(UUID())"))
        defer { board.releaseGlobally() }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 19, pixelsHigh: 7,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let file = fixture.directory.appendingPathComponent("飞书 图片.jpg")
        try jpeg.write(to: file)
        let source = try DeviceID(spkiSHA256: Array(repeating: 4, count: 32))
        let reference = LocalClipboardCapture()
        for inline in [true, false] {
            board.prepareLocalContents()
            let item = NSPasteboardItem()
            if inline {
                item.setData(jpeg, forType: .init("public.jpeg"))
                item.setString("<img>", forType: .html)
            } else {
                item.setString(file.absoluteString, forType: .fileURL)
            }
            #expect(board.writeObjects([item]))
            let id = try await session.capture(pasteboardName: board.name.rawValue, expectedChangeCount: board.changeCount, sourceAppID: "com.electron.lark")
            let downloaded = try await session.downloadPayload(for: id)
            #expect(downloaded.contentType == "image/png")
            #expect(NSBitmapImageRep(data: downloaded.data)?.pixelsWide == 19)
            let local = try await reference.capture(name: board.name.rawValue, source: source, sourceAppID: "com.electron.lark")
            #expect(local.bytes == ["public.png": downloaded.data])
        }
        let client = ClipboardCaptureWorkerClient(executable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable))
        let finderImage = try await client.capture(name: board.name.rawValue, source: source, sourceAppID: "com.apple.finder")
        #expect(finderImage.bytes["public.png"] != nil)
        await client.close()
        try await session.close()
    }

    @Test @MainActor func fileURLRecognizesImageContentsFromAnyApp() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let session = try await HistorySession.open(directory: fixture.directory.appendingPathComponent("history"),
            ephemeralIdentity: true, workerExecutable: workerExecutable,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable))
        defer { Task { try? await session.close() } }
        let board = NSPasteboard(name: .init("DeskFuse-Snapzy-\(UUID())"))
        defer { board.releaseGlobally() }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 19, pixelsHigh: 7,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        for (path, source) in [("custom/screenshot.unknown", "com.example.any-app"),
                               ("custom/no-extension", "com.apple.finder"),
                               ("Desktop/Snapzy/Snapzy_2026-12-11.png", "com.deskfuse.app"),
                               ("Library/Application Support/Snapzy/Captures/Snapzy_clipboard_123.png", "com.apple.Notes")] {
            let file = fixture.directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: file)
            board.prepareLocalContents()
            let item = NSPasteboardItem()
            item.setString(file.absoluteString, forType: .fileURL)
            if source == "com.apple.finder" {
                item.setString(file.lastPathComponent, forType: .string)
                item.setString(file.lastPathComponent, forType: .init("public.utf16-external-plain-text"))
                item.setData(Data(), forType: .init("com.apple.icns"))
            }
            #expect(board.writeObjects([item]))
            let id = try await session.capture(pasteboardName: board.name.rawValue, expectedChangeCount: board.changeCount, sourceAppID: source)
            try FileManager.default.removeItem(at: file)
            #expect(try await session.publication(id).bytes["public.png"] == png)
        }
        let document = fixture.directory.appendingPathComponent("document.png")
        try Data("plain text".utf8).write(to: document)
        board.prepareLocalContents()
        board.setString(document.absoluteString, forType: .fileURL)
        let documentID = try await session.capture(pasteboardName: board.name.rawValue, sourceAppID: "com.apple.finder")
        #expect(try await session.fileReference(documentID) == .local([document]))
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

    @Test @MainActor func universalClipboardAndHandoffTemporaryFilesAreSuppressed() async throws {
        let capture = LocalClipboardCapture()
        let source = try DeviceID(spkiSHA256: Array(repeating: 6, count: 32))
        let name = "DeskFuse-v2-handoff-test-\(UUID())"
        let board = NSPasteboard(name: .init(name))
        defer { board.releaseGlobally() }

        // 1. Text marked by Apple Universal Clipboard is rejected by LocalClipboardCapture and worker.
        board.prepareLocalContents()
        let textItem = NSPasteboardItem()
        textItem.setString("from-handoff", forType: .string)
        textItem.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCaptureWire.universalClipboardType))
        #expect(board.writeObjects([textItem]))
        await #expect(throws: ClipboardCaptureError.universalClipboard) {
            try await capture.capture(name: name, source: source)
        }

        let workerClient = ClipboardCaptureWorkerClient(
            executable: ClipboardCaptureWorkerClient.resolveExecutable(near: testOCRWorkerExecutable())
        )
        await #expect(throws: ClipboardCaptureError.universalClipboard) {
            try await workerClient.capture(name: name, source: source)
        }
        await #expect(throws: ClipboardCaptureError.universalClipboard) {
            try await workerClient.readFileReferences(name: name, allowOwnPublication: false)
        }

        // 2. File URL marked with com.apple.is-remote-clipboard is rejected without reading/materializing.
        board.prepareLocalContents()
        let fileItem = NSPasteboardItem()
        fileItem.setString("file:///Users/shared/HandoffDoc.pdf", forType: .fileURL)
        fileItem.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCaptureWire.universalClipboardType))
        #expect(board.writeObjects([fileItem]))
        await #expect(throws: ClipboardCaptureError.universalClipboard) {
            try await workerClient.readFileReferences(name: name, allowOwnPublication: false)
        }

        // 3. Handoff shared-pasteboard temporary file URL without marker is also suppressed in .references.
        let handoffTempURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard/doc.pdf")
        board.prepareLocalContents()
        board.setString(handoffTempURL.absoluteString, forType: .fileURL)
        await #expect(throws: ClipboardCaptureError.universalClipboard) {
            try await workerClient.readFileReferences(name: name, allowOwnPublication: false)
        }
        await workerClient.close()
    }

    @Test func feishuHelperFileReferenceURLAndFilenamesCaptureAsPasteableImage() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let workerExecutable = testOCRWorkerExecutable()
        let historyDir = fixture.directory.appendingPathComponent("history", isDirectory: true)
        let session = try await HistorySession.open(
            directory: historyDir,
            ephemeralIdentity: true,
            workerExecutable: workerExecutable,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable)
        )
        defer { Task { try? await session.close() } }

        let board = NSPasteboard(name: .init("DeskFuse-Feishu-Ref-\(UUID())"))
        defer { board.releaseGlobally() }

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 12,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))

        // Stage image inside a LarkShell-shaped path (matching macOS Feishu storage).
        let larkDir = fixture.directory
            .appendingPathComponent("Library/Application Support/LarkShell/sdk_storage", isDirectory: true)
        try FileManager.default.createDirectory(at: larkDir, withIntermediateDirectories: true)
        let imgFile = larkDir.appendingPathComponent("img_v3_02181_283596f3-be5e-4ca9-b52-4115fd7e55fg.jpg")
        try jpeg.write(to: imgFile)
        let pdfFile = larkDir.appendingPathComponent("spec.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdfFile)

        // 1. Real macOS file-reference URL (`file:///.file/id=...`) from `com.electron.lark.helper`.
        let rawRefCFURL = try #require(
            CFURLCreateFileReferenceURL(nil, imgFile as CFURL, nil)?.takeRetainedValue()
        )
        let refString = CFURLGetString(rawRefCFURL) as String
        #expect(refString.hasPrefix("file:///.file/id="))
        board.prepareLocalContents()
        let refItem = NSPasteboardItem()
        refItem.setString(refString, forType: .fileURL)
        #expect(board.writeObjects([refItem]))

        let refID = try await session.capture(
            pasteboardName: board.name.rawValue,
            expectedChangeCount: board.changeCount,
            sourceAppID: "com.electron.lark.helper"
        )
        #expect(try await session.fileReference(refID) == nil)
        let refPub = try await session.publication(refID)
        let refPNG = try #require(refPub.bytes["public.png"])
        #expect(NSBitmapImageRep(data: refPNG)?.pixelsWide == 24)

        // 2. Legacy NSFilenamesPboardType only, after user already switched away from Feishu.
        board.prepareLocalContents()
        let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        board.declareTypes([filenamesType], owner: nil)
        #expect(board.setPropertyList([imgFile.path], forType: filenamesType))
        let switchedID = try await session.capture(
            pasteboardName: board.name.rawValue,
            expectedChangeCount: board.changeCount,
            sourceAppID: "com.apple.Notes"
        )
        #expect(try await session.fileReference(switchedID) == nil)
        let switchedPub = try await session.publication(switchedID)
        #expect(switchedPub.bytes["public.png"] != nil)

        // 3. Non-image document copied from Feishu is never misclassified as an image.
        board.prepareLocalContents()
        let pdfItem = NSPasteboardItem()
        pdfItem.setString(pdfFile.absoluteString, forType: .fileURL)
        #expect(board.writeObjects([pdfItem]))
        let pdfImage = try ClipboardCaptureWire.stagedClipboardImage(
            sourceAppID: "com.electron.lark.helper",
            items: board.pasteboardItems ?? [],
            fileURLs: [pdfFile],
            maximum: MaterializedClipboard.maximumBytes
        )
        #expect(pdfImage == nil)

        // Finder 提供同一个文件引用时同样识别图片。
        let source = try DeviceID(spkiSHA256: Array(repeating: 9, count: 32))
        let client = ClipboardCaptureWorkerClient(
            executable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable)
        )
        board.prepareLocalContents()
        let finderItem = NSPasteboardItem()
        finderItem.setString(refString, forType: .fileURL)
        #expect(board.writeObjects([finderItem]))
        let finderImage = try await client.capture(name: board.name.rawValue, source: source, sourceAppID: "com.apple.finder")
        #expect(finderImage.bytes["public.png"] != nil)
        await client.close()

        // 5. HistorySession.markUsed moves an earlier entry to the head of rows.
        let textID = try await session.insertFixture(text: "newer text entry")
        let before = try await session.rows(query: "", favorites: false).map(\.id)
        #expect(before.first == textID)
        try await session.markUsed(refID)
        let after = try await session.rows(query: "", favorites: false).map(\.id)
        #expect(after.first == refID)
    }

    @Test @MainActor func concealedClipboardCapturesWithoutHistoryAndPublishesConcealedMarkers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-concealed-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await HistorySession.open(
            directory: directory, ephemeralIdentity: true, workerExecutable: workerExecutable,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable))

        let board = NSPasteboard(name: .init("DeskFuse-v2-concealed-test-\(UUID())"))
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("1password-demo-secret", forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("com.agilebits.onepassword"))
        board.prepareLocalContents()
        #expect(board.writeObjects([item]))

        // Regular history capture still refuses concealed items and records nothing.
        await #expect(throws: ClipboardCaptureError.sensitive) {
            try await session.capture(pasteboardName: board.name.rawValue, expectedChangeCount: board.changeCount)
        }
        #expect(try await session.statistics().entries == 0)

        // Concealed capture reads via worker without writing to history storage.
        let concealed = try await session.captureConcealed(
            pasteboardName: board.name.rawValue,
            expectedChangeCount: board.changeCount,
            automaticSync: true
        )
        #expect(concealed.offer.concealed)
        #expect(concealed.bytes["public.utf8-plain-text"] == Data("1password-demo-secret".utf8))
        #expect(try await session.statistics().entries == 0)

        // Reference LocalClipboardCapture also honors allowSensitive.
        let refCapture = LocalClipboardCapture()
        let refSnapshot = try await refCapture.capture(name: board.name.rawValue, source: session.source, allowSensitive: true)
        #expect(refSnapshot.offer.concealed)
        #expect(refSnapshot.bytes["public.utf8-plain-text"] == Data("1password-demo-secret".utf8))

        // Publishing concealed content to macOS pasteboard preserves ConcealedType, TransientType and origin marker.
        let targetBoard = NSPasteboard(name: .init("DeskFuse-v2-concealed-pub-\(UUID())"))
        defer { targetBoard.releaseGlobally() }
        let publication = try NativeClipboardPublication(materialized: concealed, pasteboard: targetBoard)
        #expect(publication.stillOwnsClipboard)
        #expect(targetBoard.string(forType: .string) == "1password-demo-secret")
        let publishedTypes = Set((targetBoard.types ?? []).map(\.rawValue))
        #expect(publishedTypes.contains("org.nspasteboard.ConcealedType"))
        #expect(publishedTypes.contains("org.nspasteboard.TransientType"))
        #expect(publishedTypes.contains("cc.godd.deskfuse.origin"))
        try await session.close()
    }
}
