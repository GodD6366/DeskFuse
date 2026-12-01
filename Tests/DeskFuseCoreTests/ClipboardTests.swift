import AppKit
import CryptoKit
import Foundation
import Testing
@testable import DeskFuseCore

private let clipboardSource = try! DeviceID(spkiSHA256: Array(repeating: 3, count: 32))

@Suite("Immutable clipboard snapshot and cache")
struct ClipboardTests {
    @Test func smallTextInlineAndNewCopiesDoNotMutateEarlierBlob() throws {
        let text = "原生剪贴板 🌱"
        let first = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.utf8-plain-text": Data(text.utf8)])
        let next = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.utf8-plain-text": Data("下一次复制".utf8)])
        #expect(first.offer.entryID != next.offer.entryID)
        #expect(first.offer.representations.first?.blobID != next.offer.representations.first?.blobID)
        #expect(first.offer.representations.first?.inlineBytes == Data(text.utf8))
        #expect(first.bytes["public.utf8-plain-text"] == Data(text.utf8))
    }

    @Test func contentHashIsStableAcrossDictionaryOrderAndEntryIDs() throws {
        let a = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.rtf": Data([1]), "public.utf8-plain-text": Data([65])])
        let b = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.utf8-plain-text": Data([65]), "public.rtf": Data([1])])
        #expect(a.offer.contentHash == b.offer.contentHash)
        #expect(a.offer.entryID != b.offer.entryID)
    }

    @Test func missingLargeContentIsNeverInventedAndDownloadedBytesAreVerified() throws {
        let data = Data(repeating: 65, count: 20_000)
        let snapshot = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.utf8-plain-text": data])
        #expect(snapshot.offer.representations.first?.inlineBytes == nil)
        #expect(try PreparedClipboard(offer: snapshot.offer).cachedBytes.isEmpty)
        #expect(try PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes).cachedBytes == snapshot.bytes)
        #expect(throws: ClipboardError.lengthMismatch) {
            try PreparedClipboard(offer: snapshot.offer, downloaded: ["public.utf8-plain-text": Data([1])])
        }
        #expect(throws: ClipboardError.hashMismatch) {
            try PreparedClipboard(offer: snapshot.offer, downloaded: ["public.utf8-plain-text": Data(repeating: 66, count: data.count)])
        }
    }

    @Test(arguments: ["public.file-url", "NSFilenamesPboardType", "NSFilesPromisePboardType", "cc.godd.deskfuse.origin"])
    func remoteFilePathsAndForgedOriginAreNotPublished(type: String) {
        #expect(throws: (any Error).self) { try LocalClipboardSnapshot(source: clipboardSource, bytes: [type: Data("file:///other-device/secret".utf8)]) }
    }

    @Test func immutableRepresentationsRequireValidFullHashesAndUniqueTypes() throws {
        let representation = try ClipboardRepresentation(type: "public.png", blobID: UUID(), byteCount: 10, sha256: Data(repeating: 1, count: 32))
        #expect(throws: ClipboardError.duplicateFormat) {
            try ClipboardOffer(entryID: UUID(), source: clipboardSource, representations: [representation, representation], retentionMilliseconds: 100)
        }
        #expect(throws: ClipboardError.invalidMetadata) {
            try ClipboardRepresentation(type: "public.png", blobID: UUID(), byteCount: 10, sha256: Data([1]))
        }
        #expect(throws: ClipboardError.cacheLimit) {
            try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.png": Data(repeating: 1, count: PreparedClipboard.maximumCacheBytes + 1)])
        }
    }

    @Test func directProviderInvalidationMissAndExpiryNeverSupplyEmptySuccess() throws {
        let data = Data(repeating: 42, count: 20_000)
        let snapshot = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.png": data])
        let prepared = try PreparedClipboard(offer: snapshot.offer)
        let provider = NativeClipboardProvider(prepared: prepared)
        let item = NSPasteboardItem()
        provider.pasteboard(nil, item: item, provideDataForType: .png)
        #expect(provider.renderObservations.last?.availability == .requiresDownload)
        #expect(provider.renderObservations.last?.suppliedBytes == nil)
        provider.invalidate(.sourceUnavailable)
        provider.pasteboard(nil, item: item, provideDataForType: .png)
        #expect(provider.renderObservations.last?.availability == .sourceUnavailable)
        provider.invalidate(.cancelled)
        provider.pasteboard(nil, item: item, provideDataForType: .png)
        #expect(provider.renderObservations.last?.availability == .cancelled)
        let expired = NativeClipboardProvider(prepared: try PreparedClipboard(offer: snapshot.offer),
                                              now: .now.advanced(by: .seconds(-601)))
        expired.pasteboard(nil, item: NSPasteboardItem(), provideDataForType: .png)
        #expect(expired.renderObservations.last?.availability == .expired)
        #expect(expired.renderObservations.last?.suppliedBytes == nil)
        let local = NativeClipboardProvider(prepared: try PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes),
                                            now: .now.advanced(by: .seconds(-601)))
        local.pasteboard(nil, item: NSPasteboardItem(), provideDataForType: .png)
        #expect(local.renderObservations.last?.availability == .local)
    }

    @Test func localCacheStillWorksWhenSourceIsOffline() throws {
        let snapshot = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.utf8-plain-text": Data("cached".utf8)])
        let provider = NativeClipboardProvider(prepared: try PreparedClipboard(offer: snapshot.offer))
        provider.invalidate(.sourceUnavailable)
        let item = NSPasteboardItem()
        provider.pasteboard(nil, item: item, provideDataForType: .string)
        #expect(item.data(forType: .string) == Data("cached".utf8))
        #expect(provider.renderObservations.last?.availability == .local)
    }

    @MainActor @Test func downloadCompletionCannotOverwriteNewLocalClipboard() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("DeskFuse-v2-test-\(UUID())"))
        defer { board.releaseGlobally() }
        let snapshot = try LocalClipboardSnapshot(source: clipboardSource, bytes: ["public.png": Data([1, 2, 3])])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board)
        board.clearContents()
        board.setString("new local copy", forType: .string)
        #expect(!publication.checkOwnership())
        #expect(throws: ClipboardError.ownershipChanged) {
            try publication.replaceAfterDownload(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
        }
        #expect(board.string(forType: .string) == "new local copy")
    }

    @Test func temporaryScreenshotFileURLsAreClassifiedWhileUserFilesAreProtected() {
        let tempDir = URL(fileURLWithPath: "/private/var/folders/m5/abc123/T", isDirectory: true)
        let homeDir = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let temporarySamples = [
            "/var/folders/m5/abc123/T/PixPin_2026-12-01.png",
            "/private/var/folders/m5/abc123/T/CleanShot.png",
            "/tmp/clipboard-image.png",
            "/private/tmp/clipboard-image.png",
            "/Users/tester/Library/Caches/com.depthpicture.PixPin/capture.png",
            "/Users/tester/Library/Containers/com.tencent.xinWeChat/Data/tmp/wx_shot.png",
            "/Users/tester/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard/items/item.png",
            "/Users/tester/Library/Application Support/SomeTool/.ephemeral.png",
        ]
        for path in temporarySamples {
            let url = URL(fileURLWithPath: path)
            #expect(ClipboardCaptureWire.isTemporaryClipboardFile(url, temporaryDirectory: tempDir, homeDirectory: homeDir),
                    "Expected temporary classification for \(path)")
        }
        let userFileSamples = [
            "/Users/tester/Desktop/Architecture.pdf",
            "/Users/tester/Downloads/IMG_1024.png",
            "/Users/tester/Library/Caches/com.deskfuse.app/staged-drop.png",
            "/Users/tester/Library/Caches/cc.godd.deskfuse.v2.development/staged-drop.png",
        ]
        for path in userFileSamples {
            let url = URL(fileURLWithPath: path)
            #expect(!ClipboardCaptureWire.isTemporaryClipboardFile(url, temporaryDirectory: tempDir, homeDirectory: homeDir),
                    "Expected real user file classification for \(path)")
        }
    }

    @MainActor @Test func singleFrameTIFFNormalizesToSmallerPNGAndHostOnlyPrepareAdvancesGeneration() throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 120,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 240, height: 120).fill()
        NSGraphicsContext.restoreGraphicsState()

        let tiff = try #require(bitmap.representation(using: .tiff, properties: [:]))
        let normalizedPNG = try #require(ClipboardCaptureWire.canonicalPNGData(fromTIFF: tiff))
        #expect(normalizedPNG.count < tiff.count)
        #expect(NSBitmapImageRep(data: normalizedPNG)?.pixelsWide == 240)

        let board = NSPasteboard(name: NSPasteboard.Name("DeskFuse-v2-hostonly-\(UUID())"))
        defer { board.releaseGlobally() }
        let before = board.changeCount
        let after = board.prepareLocalContents()
        #expect(after > before)
        #expect(board.setString("isolated", forType: .string))
        #expect(board.string(forType: .string) == "isolated")
    }
}
