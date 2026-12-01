import AppKit
@testable import DeskFuseAppSupport
@testable import DeskFuseCore
import Foundation
import Testing

struct HistoryPanelCardParityTests {
    @Test func searchPopulatesByteCountSourceFingerprintListMembershipsAndOCRHit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-parity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try ClipboardHistoryStore(directory: dir)
        let identity = try NativeIdentity.ephemeral()
        let text = "DeskFuse V1 卡片元数据校验"
        let textBytes = Data(text.utf8)
        let snapshot = try MaterializedClipboard(
            source: identity.deviceID,
            bytes: ["public.utf8-plain-text": textBytes]
        )
        let textID = try await store.storeMaterialized(snapshot, sourceAppID: "com.apple.Notes")
        let workList = try await store.createList(name: "工作")
        try await store.addListMember(textID, to: workList.id)

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: UInt8(0x42), count: 1500))
        let imageSnapshot = try MaterializedClipboard(
            source: identity.deviceID,
            bytes: ["public.png": pngBytes]
        )
        let imageID = try await store.storeMaterialized(imageSnapshot, sourceAppID: "com.apple.Preview")
        let imageRep = try #require(imageSnapshot.offer.representations.first)
        try await store.recordRecognizedText(
            HistoryRecognizedText(imageSHA256: imageRep.sha256, text: "发票金额 1280 元", truncated: false),
            for: imageID
        )

        // 空查询时即使有 OCR 文本，ocrMatched 也必须为 false（与 v1 isOCRHit 一致）。
        let unfiltered = try await store.search("")
        let loadedText = try #require(unfiltered.first(where: { $0.id == textID }))
        #expect(loadedText.byteCount == textBytes.count)
        #expect(loadedText.textByteCount == textBytes.count)
        #expect(loadedText.sourceDeviceFingerprint == identity.deviceID.fingerprint)
        #expect(loadedText.listIDs == [workList.id])
        #expect(!loadedText.ocrMatched)

        let loadedImage = try #require(unfiltered.first(where: { $0.id == imageID }))
        #expect(loadedImage.byteCount == pngBytes.count)
        #expect(loadedImage.recognizedPreview == "发票金额 1280 元")
        #expect(!loadedImage.ocrMatched)

        // 搜索命中图片 OCR 文本时，ocrMatched 变为 true。
        let ocrFiltered = try await store.search("发票金额")
        let matchedImage = try #require(ocrFiltered.first(where: { $0.id == imageID }))
        #expect(matchedImage.ocrMatched)

        try await store.close()
    }

    @Test func saveEditedTextPreservesTitleFavoriteAndListMemberships() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-edit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = try await HistorySession.open(directory: dir, ephemeralIdentity: true)
        let list = try await session.createList(name: "常用")
        let originalID = try await session.insertText("初始文本", sourceAppID: "com.apple.TextEdit")
        try await session.setTitle(originalID, title: "周报草稿")
        try await session.favorite(originalID, mode: .reference)
        try await session.addListMember(originalID, to: list.id)

        let updatedID = try await session.saveEditedText(
            replacing: originalID,
            text: "修改后的新文本内容",
            rtf: nil,
            title: "周报草稿",
            favorite: true,
            listIDs: [list.id],
            sourceAppID: "com.apple.TextEdit"
        )
        let rows = try await session.rows(query: "", favorites: true, listID: list.id)
        let updated = try #require(rows.first(where: { $0.id == updatedID }))
        #expect(updated.preview == "修改后的新文本内容")
        #expect(updated.title == "周报草稿")
        #expect(updated.favorite)
        #expect(updated.listIDs == [list.id])

        try await session.close()
    }

    @Test func dockMetaLabelTitleAndPreviewPolicyMatchV1() {
        let urlEntry = HistoryEntry(
            id: UUID(),
            preview: "https://github.com/GodD6366/DeskFuse",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: 0,
            formats: ["public.utf8-plain-text"],
            recognizedPreview: nil,
            byteCount: 36,
            textByteCount: 36
        )
        #expect(HistoryMasonryLayout.panelClipboardTitle(urlEntry) == "github.com/GodD6366/DeskFuse")
        #expect(HistoryMasonryLayout.dockMetaLabel(for: urlEntry) == "URL")
        #expect(HistoryMasonryLayout.shouldPreview(urlEntry, gridPresentation: false))
        #expect(!HistoryMasonryLayout.shouldPreview(urlEntry, gridPresentation: true))

        let imageEntry = HistoryEntry(
            id: UUID(),
            preview: "",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: 0,
            formats: ["public.png"],
            recognizedPreview: "OCR 文字",
            byteCount: 24_500
        )
        #expect(HistoryMasonryLayout.panelClipboardTitle(imageEntry) == "剪贴板图片")
        #expect(HistoryMasonryLayout.dockMetaLabel(for: imageEntry) == "24.5 KB")
        #expect(HistoryMasonryLayout.shouldPreview(imageEntry, gridPresentation: true))

        let shortText = HistoryEntry(
            id: UUID(),
            preview: "Hello 世界",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: 0,
            formats: ["public.utf8-plain-text"],
            recognizedPreview: nil,
            byteCount: "Hello 世界".utf8.count,
            textByteCount: "Hello 世界".utf8.count
        )
        #expect(HistoryMasonryLayout.dockMetaLabel(for: shortText) == "8 字符")
        #expect(!HistoryMasonryLayout.shouldPreview(shortText, gridPresentation: false))
    }

    @Test func masonryFourWayNavigationMovesWithinAndAcrossColumns() {
        let entries = (0..<4).map { idx in
            HistoryEntry(
                id: UUID(),
                preview: "卡片 \(idx)",
                title: "",
                favorite: false,
                offlineFavorite: false,
                availability: .local,
                lastUsedMilliseconds: Int64(idx),
                formats: ["public.utf8-plain-text"],
                recognizedPreview: nil
            )
        }
        // 2 列均衡下：列 0 为 [0, 2]，列 1 为 [1, 3]。
        #expect(HistoryMasonryNavigation.target(entries: entries, selected: entries[0].id, columnCount: 2, direction: .right) == entries[1].id)
        #expect(HistoryMasonryNavigation.target(entries: entries, selected: entries[1].id, columnCount: 2, direction: .left) == entries[0].id)
        #expect(HistoryMasonryNavigation.target(entries: entries, selected: entries[0].id, columnCount: 2, direction: .down) == entries[2].id)
        #expect(HistoryMasonryNavigation.target(entries: entries, selected: entries[2].id, columnCount: 2, direction: .up) == entries[0].id)
    }

    @Test @MainActor func pendingOCRQueueIndexesScreenshotsAndFiltersImageTab() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let worker = try fixture.script(#"""
/bin/cat > /dev/null
printf '%s' '{"version":1,"text":"SCREENSHOT 9081","truncated":false,"error":null,"residentBytes":1,"physicalFootprintBytes":1}'
"""#)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-auto-ocr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = try await HistorySession.open(
            directory: dir,
            ephemeralIdentity: true,
            workerExecutable: worker,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: testOCRWorkerExecutable())
        )
        let textID = try await session.insertText("普通文本条目", sourceAppID: "com.apple.Notes")

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 960,
            pixelsHigh: 200,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 960, height: 200).fill()
        ("SCREENSHOT 9081" as NSString).draw(
            at: NSPoint(x: 32, y: 64),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 60, weight: .semibold),
                .foregroundColor: NSColor.black,
            ]
        )
        NSGraphicsContext.restoreGraphicsState()

        let board = NSPasteboard(name: .init("DeskFuse-panel-ocr-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(bitmap.representation(using: .png, properties: [:]), forType: .png)
        let imageID = try await session.capture(pasteboardName: board.name.rawValue)

        // 新捕获的本地截图进入待识别队列，普通文本不进入。
        let pendingBefore = try await session.pendingOCRHistoryIDs(limit: 16)
        #expect(pendingBefore == [imageID])

        // “图片”分类 tab 只返回图片条目。
        let imageRows = try await session.rows(query: "", favorites: false, kind: .image)
        #expect(imageRows.map(\.id) == [imageID])
        #expect(!imageRows.map(\.id).contains(textID))

        // 执行 OCR 后移出待识别队列，并可通过截图内文字检索命中且标记 ocrMatched。
        let recognized = try await session.recognizeText(imageID)
        #expect(recognized.text.contains("9081"))
        let pendingAfter = try await session.pendingOCRHistoryIDs(limit: 16)
        #expect(pendingAfter.isEmpty)

        let matched = try await session.rows(query: "9081", favorites: false)
        let hit = try #require(matched.first(where: { $0.id == imageID }))
        #expect(hit.ocrMatched)

        try await session.close()
    }

    @Test func emptyOCRRecordMarksImageIndexedWithoutRequeueing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-panel-empty-ocr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try ClipboardHistoryStore(directory: dir)
        let identity = try NativeIdentity.ephemeral()
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let snapshot = try MaterializedClipboard(source: identity.deviceID, bytes: ["public.png": pngBytes])
        let imageID = try await store.storeMaterialized(snapshot, sourceAppID: "com.apple.screencaptureui")
        #expect(try await store.pendingOCRHistoryIDs(limit: 8) == [imageID])

        let rep = try #require(snapshot.offer.representations.first)
        try await store.recordRecognizedText(
            HistoryRecognizedText(imageSHA256: rep.sha256, text: "", truncated: false),
            for: imageID
        )
        #expect(try await store.pendingOCRHistoryIDs(limit: 8).isEmpty)
        try await store.close()
    }

    @Test func nativePreferencesDefaultsAutomaticImageOCRTrueForLegacyJSON() throws {
        let defaults = NativePreferences()
        #expect(defaults.automaticImageOCR)

        let encoder = JSONEncoder()
        var dictionary = try #require(
            JSONSerialization.jsonObject(with: encoder.encode(defaults)) as? [String: Any]
        )
        dictionary.removeValue(forKey: "automaticImageOCR")
        let legacyData = try JSONSerialization.data(withJSONObject: dictionary)
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: legacyData)
        #expect(decoded.automaticImageOCR)
    }
}
