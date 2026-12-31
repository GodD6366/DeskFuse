import CryptoKit
import DeskFuseCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum FinderHistoryError: Error { case missingOriginal }

private struct ClipboardImageSignature {
    let width: Int
    let height: Int
    let beforeShift: SHA256.Digest
    let afterShift: SHA256.Digest

    init?(_ snapshot: MaterializedClipboard) {
        guard let bytes = snapshot.bytes["public.png"] ?? snapshot.bytes["public.tiff"],
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width >= 8, image.height >= 2, image.width <= 4_194_304 / image.height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = context.data else { return nil }
        width = image.width
        height = image.height
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = Data(bytesNoCopy: buffer, count: width * height * 4, deallocator: .none)
        let maskBytes = 3 * MemoryLayout<UInt32>.size
        (beforeShift, afterShift) = withExtendedLifetime(context) {
            (SHA256.hash(data: pixels.dropFirst(maskBytes)), SHA256.hash(data: pixels.dropLast(maskBytes)))
        }
    }

    func matches(_ previous: Self) -> Bool {
        guard width == previous.width, height == previous.height else { return false }
        if beforeShift == previous.beforeShift && afterShift == previous.afterShift { return true }
        // Accept a one-pixel shift in either direction. Decoding order differs
        // between AppKit, Windows DIB and screen-capture providers.
        return afterShift == previous.beforeShift || beforeShift == previous.afterShift
    }
}

/// Content identity carried by a clipboard item that DeskFuse just applied from
/// a peer. A receiving device must never publish that content again, even when
/// the OS or another app re-encodes or shifts the bitmap on the next read.
private struct ClipboardEchoSignature {
    let formats: [String: SHA256.Digest]
    let text: SHA256.Digest?
    let image: ClipboardImageSignature?

    init?(_ snapshot: MaterializedClipboard) {
        guard !snapshot.bytes.isEmpty else { return nil }
        let formats = snapshot.bytes.mapValues { SHA256.hash(data: $0) }
        self.formats = formats
        text = formats["public.utf8-plain-text"]
        image = ClipboardImageSignature(snapshot)
    }

    func matches(_ previous: Self) -> Bool {
        if let image, let previousImage = previous.image, image.matches(previousImage) { return true }
        if let text, let previousText = previous.text, text == previousText { return true }
        return formats == previous.formats
    }
}

public struct HistoryDetail: Sendable {
    public let historyID: UUID
    public let prepared: PreparedClipboard
    public let text: String?
    public let thumbnail: Data?
    /// 源图片像素尺寸，独立于预览缩略图的降采样上限。
    public let imagePixels: (width: Int, height: Int)?
    public let recognized: HistoryRecognizedText?
    public let textTruncated: Bool
    public let previewMessage: String?
}

/// App-owned session persists independently of windows; the history window can
/// release its view/controllers/details without closing the database or provider.
public actor HistorySession {
    private struct CancellableGate {
        var busy = false
        var order: [UUID] = []
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let store: ClipboardHistoryStore
    private let captureService: ClipboardCaptureWorkerClient
    private let textRecognizer: OCRWorkerClient
    private var workerMeasurements: [OCRWorkerMeasurement] = []
    private var recognizing = false
    /// Capture and large preview decodes use independent cancellable gates so
    /// background OCR, slow provider captures, or cancelled preview scrolls can
    /// never block an explicit clipboard copy/paste (`publication`).
    private var captureGate = CancellableGate()
    private var recentRemoteApplies: [ClipboardEchoSignature] = []
    private var remoteImageQuietUntil: ContinuousClock.Instant?
    private var remoteImageQuietStarted: ContinuousClock.Instant?
    private var detailGate = CancellableGate()
    private var closed = false
    public let source: DeviceID

    init(store: ClipboardHistoryStore, source: DeviceID, workerExecutable: URL, clipboardWorkerExecutable: URL) {
        self.store = store; self.source = source
        textRecognizer = OCRWorkerClient(executable: workerExecutable)
        captureService = ClipboardCaptureWorkerClient(executable: clipboardWorkerExecutable)
    }

    /// Explicit executor boundary: Keychain and SQLite opening must not stall the
    /// first native window. No reference to the private key crosses this boundary.
    @concurrent public static func open(directory: URL, ephemeralIdentity: Bool = false, workerExecutable: URL = OCRWorkerClient.resolveExecutable(), clipboardWorkerExecutable: URL? = nil, limits: HistoryLimits = try! HistoryLimits()) async throws -> HistorySession {
        let identity = try ephemeralIdentity ? NativeIdentity.ephemeral() : NativeIdentity.loadOrCreate(fileURL: NativeAppIdentity.identityKeyFileURL())
        let clipboardWorker = clipboardWorkerExecutable ?? ClipboardCaptureWorkerClient.resolveExecutable(near: workerExecutable)
        // Offline history conversion publishes History/history.sqlite. Earlier
        // native development stores live at the root; keep them there and fail
        // closed on ambiguity instead of silently displaying an empty library.
        let rootHistory = directory.appendingPathComponent("history.sqlite")
        let importedHistory = directory.appendingPathComponent("History/history.sqlite")
        let hasRoot = FileManager.default.fileExists(atPath: rootHistory.path)
        let hasImported = FileManager.default.fileExists(atPath: importedHistory.path)
        guard !(hasRoot && hasImported) else { throw HistoryError.immutableConflict }
        let historyDirectory = hasImported ? importedHistory.deletingLastPathComponent() : directory
        let store = try ClipboardHistoryStore(directory: historyDirectory, limits: limits)
        await store.setSyncDeviceID(identity.deviceID)
        return HistorySession(store: store, source: identity.deviceID,
                              workerExecutable: workerExecutable, clipboardWorkerExecutable: clipboardWorker)
    }

    public func clipboardExchange(local: DeviceID, peer: DeviceID) throws -> ClipboardExchange {
        guard !closed else { throw ClipboardWireError.notAllowed }
        return ClipboardExchange(local: local, peer: peer, history: store)
    }

    public func rows(query: String, favorites: Bool, limit: Int = 100, offset: Int = 0, listID: String? = nil,
                     kind: HistoryKind? = nil, manualOrder: Bool = false,
                     sourceDevice: DeviceID? = nil, usedFrom: Int64? = nil, usedThrough: Int64? = nil) async throws -> [HistoryEntry] {
        try requireOpen()
        try Task.checkCancellation()
        return try await store.search(query, limit: limit, offset: offset, favoritesOnly: favorites,
                                      listID: listID, kind: kind, manualOrder: manualOrder,
                                      sourceDevice: sourceDevice, usedFrom: usedFrom, usedThrough: usedThrough)
    }
    public func moveHistoryEntry(_ source: UUID, across visible: [UUID], listID: String?) async throws {
        try requireOpen()
        try await store.moveHistoryEntry(source, across: visible, listID: listID)
    }
    public func rowCount(query: String, favorites: Bool, listID: String? = nil,
                         kind: HistoryKind? = nil) async throws -> Int {
        try requireOpen()
        try Task.checkCancellation()
        return try await store.searchCount(query, favoritesOnly: favorites, listID: listID, kind: kind)
    }
    public func kindCounts() async throws -> HistoryKindCounts {
        try requireOpen()
        return try await store.kindCounts()
    }
    public func remove(_ id: UUID, options: HistoryRemovalOptions = []) async throws {
        try requireOpen()
        try await store.remove(id, options: options)
        DFLog.info("history", "removed single item")
    }
    @discardableResult
    public func remove(_ ids: [UUID], options: HistoryRemovalOptions = []) async throws -> HistoryRemovalResult {
        try requireOpen()
        let result = try await store.remove(ids, options: options)
        DFLog.info("history", "removed=\(result.removedIDs.count) protected=\(result.skippedProtectedIDs.count) missing=\(result.missingIDs.count)")
        return result
    }
    public func markUsed(_ id: UUID) async throws { try requireOpen(); try await store.markUsed(id) }
    public func recallDownloadedText(_ id: UUID, snapshot: MaterializedClipboard) async throws -> Bool {
        try requireOpen()
        return try await store.recallDownloadedText(id, snapshot: snapshot)
    }
    public func setTitle(_ id: UUID, title: String?) async throws {
        try requireOpen()
        try await store.setTitle(id, title: title)
        DFLog.info("collections", "title changed")
    }
    public func lists() async throws -> [HistoryList] { try requireOpen(); return try await store.lists() }
    public func list(_ id: String) async throws -> HistoryListContents { try requireOpen(); return try await store.list(id) }
    public func createList(name: String) async throws -> HistoryList {
        try requireOpen()
        let created = try await store.createList(name: name)
        DFLog.info("collections", "list created")
        return created
    }
    public func renameList(_ id: String, to name: String) async throws {
        try requireOpen()
        try await store.renameList(id, to: name)
        DFLog.info("collections", "list renamed")
    }
    public func deleteList(_ id: String) async throws {
        try requireOpen()
        try await store.deleteList(id)
        DFLog.info("collections", "list deleted")
    }
    public func addListMember(_ historyID: UUID, to listID: String) async throws {
        try requireOpen()
        try await store.addListMember(historyID, to: listID)
        DFLog.info("collections", "list member added")
    }
    /// User-initiated cleanup for a recent window. Favorites, custom titles,
    /// list members, protected entries and collection-sync tombstones remain.
    public func previewRecentHistory(days: UInt32) async throws -> ClipboardHistoryStore.RecentCleanupPreview {
        try requireOpen()
        return try await store.previewRecentHistory(days: days)
    }

    @discardableResult
    public func clearRecentHistory(_ preview: ClipboardHistoryStore.RecentCleanupPreview) async throws -> Int? {
        try requireOpen()
        let count = try await store.clearRecentHistory(preview)
        DFLog.info("history", "cleanup removed=\(count ?? 0) previewExpired=\(count == nil)")
        return count
    }

    public func removeListMember(_ historyID: UUID, from listID: String) async throws {
        try requireOpen()
        try await store.removeListMember(historyID, from: listID)
        DFLog.info("collections", "list member removed")
    }
    public func collectionSyncSnapshot(includePayloads: Bool = true) async throws -> ClipboardCollectionSyncSnapshot {
        try requireOpen()
        return try await store.collectionSyncSnapshot(includePayloads: includePayloads)
    }
    public func collectionSyncDigest() async throws -> String {
        try requireOpen()
        return try await store.collectionSyncDigest()
    }
    @discardableResult
    public func mergeCollectionSync(
        lists: [SyncedClipboardList],
        entries: [SyncedClipboardEntry],
        peerDeviceID: DeviceID
    ) async throws -> ClipboardCollectionMergeResult {
        try requireOpen()
        return try await store.mergeCollectionSync(lists: lists, entries: entries, peerDeviceID: peerDeviceID)
    }
    public func missingCollectionBlobs() async throws -> [CollectionBlobTarget] {
        try requireOpen()
        return try await store.missingCollectionBlobs()
    }
    public func readCollectionBlobChunk(
        contentHash: String,
        type: String,
        offset: UInt32,
        maxLength: Int = ClipboardCollectionSyncMessage.maximumChunkBytes
    ) async throws -> CollectionBlobChunkData? {
        try requireOpen()
        return try await store.readCollectionBlobChunk(contentHash: contentHash, type: type, offset: offset, maxLength: maxLength)
    }
    @discardableResult
    public func commitCollectionBlob(
        contentHash: String,
        type: String,
        expectedSHA256: String,
        bytes: Data
    ) async throws -> Bool {
        try requireOpen()
        return try await store.commitCollectionBlob(contentHash: contentHash, type: type, expectedSHA256: expectedSHA256, bytes: bytes)
    }
    private func requireOpen() throws { guard !closed else { throw HistoryError.cancelled } }

    public func capture(pasteboardName: String, expectedChangeCount: Int? = nil, sourceAppID: String? = nil,
                        automaticSync: Bool = false) async throws -> UUID {
        try await acquireCaptureGate()
        defer { releaseCaptureGate() }
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        // The provider read happens in a disposable helper with a hard deadline;
        // the app never waits on a pasteboard provider in this process.
        let snapshot: MaterializedClipboard
        do {
            snapshot = try await captureService.capture(name: pasteboardName, source: source, expectedChangeCount: expectedChangeCount, sourceAppID: sourceAppID)
        } catch let error as ClipboardCaptureError where error == .fileTransferRequired || error == .multipleItems {
            let result = try await captureService.readFileReferences(name: pasteboardName, expectedChangeCount: expectedChangeCount, allowOwnPublication: false, sourceAppID: sourceAppID)
            guard !result.fileURLs.isEmpty else { throw error }
            try Task.checkCancellation()
            try requireOpen()
            let historyID = try await store.recordFiles(.local(result.fileURLs), names: result.fileURLs.map(\.lastPathComponent), sourceAppID: sourceAppID)
            DFLog.info("clipboard", "files recorded count=\(result.fileURLs.count) automatic=\(automaticSync)")
            return historyID
        }
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        if automaticSync, shouldSuppressRemoteEcho(snapshot) {
            throw ClipboardCaptureError.ownPublication
        }
        let historyID = try await store.storeMaterialized(snapshot, sourceAppID: sourceAppID)
        DFLog.info("clipboard", "recorded formats=\(snapshot.offer.representations.count) automatic=\(automaticSync)")
        return historyID
    }

    /// Captures a concealed/sensitive pasteboard snapshot solely in memory for
    /// cross-device synchronization without writing it to history storage.
    public func captureConcealed(pasteboardName: String, expectedChangeCount: Int? = nil, sourceAppID: String? = nil,
                                 automaticSync: Bool = false) async throws -> MaterializedClipboard {
        try await acquireCaptureGate()
        defer { releaseCaptureGate() }
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        let snapshot = try await captureService.capture(
            name: pasteboardName,
            source: source,
            expectedChangeCount: expectedChangeCount,
            maximumBytes: ClipboardWireMessage.maximumMainBlobBytes,
            sourceAppID: sourceAppID,
            allowSensitive: true
        )
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        guard snapshot.offer.concealed else { throw ClipboardCaptureError.unsupported }
        if automaticSync, shouldSuppressRemoteEcho(snapshot) {
            throw ClipboardCaptureError.ownPublication
        }
        DFLog.info("clipboard", "captured concealed formats=\(snapshot.offer.representations.count) automatic=\(automaticSync)")
        return snapshot
    }

    /// Records the exact content a peer just installed on the local pasteboard.
    /// Any automatic capture matching it is the receiving side's own echo and
    /// must be dropped instead of being stored and broadcast again.
    public func noteRemoteApply(_ snapshot: MaterializedClipboard) {
        guard let signature = ClipboardEchoSignature(snapshot) else { return }
        let now = ContinuousClock.now
        if signature.image != nil {
            remoteImageQuietStarted = now
            remoteImageQuietUntil = now.advanced(by: .seconds(3))
        }
        // A receiver must never publish remote content again. Keep the identity
        // for the lifetime of the session (bounded) instead of trusting a short
        // time window: OS re-encodes and DIB/PNG conversions can arrive late.
        recentRemoteApplies.removeAll { $0.matches(signature) }
        appendRemoteApply(signature)
    }

    private func appendRemoteApply(_ signature: ClipboardEchoSignature) {
        recentRemoteApplies.append(signature)
        if recentRemoteApplies.count > 32 {
            recentRemoteApplies.removeFirst(recentRemoteApplies.count - 32)
        }
    }

    private func shouldSuppressRemoteEcho(_ snapshot: MaterializedClipboard) -> Bool {
        guard let signature = ClipboardEchoSignature(snapshot) else { return false }
        let now = ContinuousClock.now
        if signature.image != nil, let until = remoteImageQuietUntil, now < until {
            let started = remoteImageQuietStarted ?? now
            remoteImageQuietUntil = Swift.max(until,
                Swift.min(now.advanced(by: .seconds(2)), started.advanced(by: .seconds(8))))
            // Track each re-encode so late echoes still match after the window.
            if let index = recentRemoteApplies.firstIndex(where: { $0.matches(signature) }) {
                recentRemoteApplies[index] = signature
            } else {
                appendRemoteApply(signature)
            }
            return true
        }
        guard let index = recentRemoteApplies.firstIndex(where: { $0.matches(signature) }) else { return false }
        recentRemoteApplies[index] = signature
        DFLog.info("clipboard", "已抑制远端剪贴板回写，不再入库或广播")
        return true
    }
    public func insertFixture(text: String, sourceAppID: String? = nil) async throws -> UUID {
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data(text.utf8)])
        return try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes), sourceAppID: sourceAppID)
    }

    public func fileReference(_ id: UUID) async throws -> FinderHistoryReference? {
        try requireOpen()
        return try await store.fileReference(id)
    }

    public func recordRemoteFiles(_ manifest: TransferManifest, source: DeviceID) async throws -> UUID {
        try requireOpen()
        return try await store.recordFiles(.remote(transferID: manifest.transferID, source: Data(source.spkiSHA256), manifestHash: manifest.sha256),
                                           names: manifest.entries.map(\.path).filter { !$0.contains("/") })
    }

    /// Inserts plain UTF-8 text (e.g. from LAN Web sharing) directly into history.
    public func insertText(_ text: String, sourceAppID: String? = nil) async throws -> UUID {
        try requireOpen()
        let snapshot = try MaterializedClipboard(source: source, bytes: ["public.utf8-plain-text": Data(text.utf8)])
        return try await store.storeUserContent(snapshot, sourceAppID: sourceAppID)
    }

    /// Saves edited text (and optional styled RTF) from the in-app content editor
    /// without touching the system pasteboard, preserving custom title, favorite
    /// status, and list memberships on the updated entry.
    public func saveEditedText(
        replacing id: UUID,
        text: String,
        rtf: Data?,
        title: String?,
        favorite: Bool,
        listIDs: [String],
        sourceAppID: String?
    ) async throws -> UUID {
        try requireOpen()
        var bytes: [String: Data] = ["public.utf8-plain-text": Data(text.utf8)]
        if let rtf, !rtf.isEmpty {
            bytes["public.rtf"] = rtf
        }
        let snapshot = try MaterializedClipboard(source: source, bytes: bytes)
        let nextID = try await store.storeUserContent(snapshot, sourceAppID: sourceAppID)
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Editing only the formatting can put both IDs in one card. Move metadata by raw ID.
        if let trimmedTitle, !trimmedTitle.isEmpty {
            try await store.setTitle(nextID, title: trimmedTitle, includeFoldedText: false)
        }
        if favorite {
            try await store.favorite(nextID, mode: .reference)
        }
        for listID in listIDs {
            do { try await store.addListMember(nextID, to: listID) }
            catch HistoryError.immutableConflict { continue }
        }
        if nextID != id {
            if favorite {
                try? await store.favorite(id, mode: .none, includeFoldedText: false)
            }
            for listID in listIDs {
                try? await store.removeListMember(id, from: listID, includeFoldedText: false)
            }
            if let trimmedTitle, !trimmedTitle.isEmpty {
                try? await store.setTitle(id, title: nil, includeFoldedText: false)
            }
            try? await store.remove(id, options: .explicitUnprotected)
        }
        return nextID
    }

    private enum PhotoImportError: LocalizedError {
        case invalidImage, pixelLimit

        var errorDescription: String? {
            switch self {
            case .invalidImage: "无法读取这张照片，请选择完整的图片文件。"
            case .pixelLimit: "照片像素过大，最多支持 4000 万像素，单边不能超过 32768 像素。"
            }
        }
    }

    private static let imageIdentifiers = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
    private static let commonImageMIMETypes = [
        UTType.jpeg.identifier: "image/jpeg", UTType.png.identifier: "image/png", UTType.tiff.identifier: "image/tiff",
        UTType.heic.identifier: "image/heic", UTType.heif.identifier: "image/heif", UTType.gif.identifier: "image/gif",
        UTType.webP.identifier: "image/webp", UTType.bmp.identifier: "image/bmp",
    ]

    public func insertImage(_ rawData: Data, title: String? = nil, sourceAppID: String? = nil) async throws -> UUID {
        try requireOpen()
        try Task.checkCancellation()
        guard rawData.count <= MaterializedClipboard.maximumBytes else { throw ClipboardError.cacheLimit }
        guard let imageSource = CGImageSourceCreateWithData(rawData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(imageSource) as String?,
              Self.imageIdentifiers.contains(identifier),
              let dimensions = Self.imageDimensions(imageSource) else { throw PhotoImportError.invalidImage }
        guard Self.withinImageLimits(dimensions) else { throw PhotoImportError.pixelLimit }
        guard let preview = Self.renderThumbnailPNG(source: imageSource, maxPixelSize: 2048),
              CGImageSourceGetStatusAtIndex(imageSource, 0) == .statusComplete else { throw PhotoImportError.invalidImage }

        var bytes = [identifier: rawData]
        if identifier != UTType.png.identifier, identifier != UTType.tiff.identifier { bytes[UTType.png.identifier] = preview }
        let snapshot = try MaterializedClipboard(source: source, bytes: bytes)
        let id = try await store.storeUserContent(snapshot, sourceAppID: sourceAppID)
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            try? await store.setTitle(id, title: title)
        }
        return id
    }

    /// Generates a PNG thumbnail for an image history entry without acquiring the
    /// payload preparation slot or reading unrelated clipboard formats.
    public nonisolated func thumbnail(for id: UUID, maxPixelSize: Int = 480) async throws -> Data? {
        let source = try await locateImageSource(for: id)
        guard let source else { return nil }
        try Task.checkCancellation()
        let clamped = max(120, min(maxPixelSize, 2048))
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return Self.renderThumbnailData(from: source, maxPixelSize: clamped, asJPEG: false)
        }.value
    }

    /// Generates a JPEG thumbnail for LAN Web or remote previews with disk caching.
    public nonisolated func thumbnailJPEG(for id: UUID, maxPixelSize: Int = 480) async throws -> (data: Data, sha256: String)? {
        let source = try await locateImageSource(for: id)
        guard let source else { return nil }
        try Task.checkCancellation()
        let clamped = max(120, min(maxPixelSize, 2048))
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if let cached = Self.loadDiskThumbnail(sha256: source.sha256, maxPixelSize: clamped) {
                return (cached, source.sha256)
            }
            guard let jpeg = Self.renderThumbnailData(from: source, maxPixelSize: clamped, asJPEG: true) else {
                return nil
            }
            Self.saveDiskThumbnail(jpeg, sha256: source.sha256, maxPixelSize: clamped)
            return (jpeg, source.sha256)
        }.value
    }

    /// Decodes a ready-to-display `CGImage` off-actor using streaming ImageIO
    /// downsampling and persistent disk JPEG thumbnails, avoiding the actor serial
    /// bottleneck, duplicate SHA-256 passes, and PNG encode/re-decode roundtrips.
    public nonisolated func renderThumbnailImage(for id: UUID, maxPixelSize: Int = 480) async throws -> CGImage? {
        let source = try await locateImageSource(for: id)
        guard let source else { return nil }
        try Task.checkCancellation()
        let clamped = max(120, min(maxPixelSize, 2048))
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if let cached = Self.loadDiskThumbnail(sha256: source.sha256, maxPixelSize: clamped),
               let cgSource = CGImageSourceCreateWithData(cached as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               let image = CGImageSourceCreateImageAtIndex(cgSource, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
                return image
            }
            guard let cgImage = Self.decodeDownsampledImage(from: source, maxPixelSize: clamped) else {
                return nil
            }
            if let jpeg = Self.encodeJPEG(cgImage) {
                Self.saveDiskThumbnail(jpeg, sha256: source.sha256, maxPixelSize: clamped)
            }
            return cgImage
        }.value
    }

    private func locateImageSource(for id: UUID) async throws -> HistoryImageSource? {
        try requireOpen()
        try Task.checkCancellation()
        return try await store.imageSource(id)
    }

    private static let diskThumbnailDirectory: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("DeskFuse/HistoryThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private nonisolated static func diskThumbnailURL(sha256: String, maxPixelSize: Int) -> URL? {
        guard let dir = diskThumbnailDirectory, sha256.count == 64 else { return nil }
        return dir.appendingPathComponent("\(sha256)-\(maxPixelSize).jpg")
    }

    private nonisolated static func loadDiskThumbnail(sha256: String, maxPixelSize: Int) -> Data? {
        guard let url = diskThumbnailURL(sha256: sha256, maxPixelSize: maxPixelSize) else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    private nonisolated static func saveDiskThumbnail(_ data: Data, sha256: String, maxPixelSize: Int) {
        guard let url = diskThumbnailURL(sha256: sha256, maxPixelSize: maxPixelSize) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func decodeDownsampledImage(from source: HistoryImageSource, maxPixelSize: Int) -> CGImage? {
        let createOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let imageSource: CGImageSource?
        switch source {
        case let .file(url, _, _):
            imageSource = CGImageSourceCreateWithURL(url as CFURL, createOptions)
        case let .inline(data, _):
            imageSource = CGImageSourceCreateWithData(data as CFData, createOptions)
        }
        guard let cgSource = imageSource,
              let dimensions = imageDimensions(cgSource),
              withinImageLimits(dimensions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(cgSource, 0, options)
    }

    private nonisolated static func encodeJPEG(_ image: CGImage) -> Data? {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let properties = [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination) ? (encoded as Data) : nil
    }

    private nonisolated static func renderThumbnailData(from source: HistoryImageSource, maxPixelSize: Int, asJPEG: Bool) -> Data? {
        guard let scaled = decodeDownsampledImage(from: source, maxPixelSize: maxPixelSize) else { return nil }
        if asJPEG { return encodeJPEG(scaled) }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, scaled, nil)
        return CGImageDestinationFinalize(destination) ? (encoded as Data) : nil
    }

    /// Returns downloadable bytes, MIME type, and suggested filename for a history entry.
    public func downloadPayload(for id: UUID) async throws -> (data: Data, contentType: String, filename: String) {
        try requireOpen()
        try Task.checkCancellation()
        let materialized = try await store.materialize(id)
        let imageTypes = materialized.bytes.keys.filter { Self.imageIdentifiers.contains($0) }.sorted()
        if let identifier = imageTypes.first(where: { $0 != UTType.png.identifier }) ?? imageTypes.first,
           let original = materialized.bytes[identifier] {
            let type = UTType(identifier)
            let mimeType = Self.commonImageMIMETypes[identifier] ?? type?.preferredMIMEType ?? "application/octet-stream"
            let fileExtension = type?.preferredFilenameExtension ?? "img"
            return (original, mimeType, "deskfuse-\(id.uuidString.prefix(8)).\(fileExtension)")
        }
        if let text = materialized.bytes["public.utf8-plain-text"] {
            return (text, "text/plain; charset=utf-8", "deskfuse-\(id.uuidString.prefix(8)).txt")
        }
        throw HistoryError.missingBlob
    }

    private static func renderThumbnailPNG(_ data: Data, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let dimensions = imageDimensions(source), withinImageLimits(dimensions) else { return nil }
        return renderThumbnailPNG(source: source, maxPixelSize: maxPixelSize)
    }

    private static func imageDimensions(_ source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    private static func withinImageLimits(_ size: (width: Int, height: Int)) -> Bool {
        size.width <= 32_768 && size.height <= 32_768 && size.width <= 40_000_000 / size.height
    }

    private static func renderThumbnailPNG(source: CGImageSource, maxPixelSize: Int) -> Data? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, scaled, nil)
        return CGImageDestinationFinalize(destination) ? (encoded as Data) : nil
    }

    public func detail(_ id: UUID) async throws -> HistoryDetail {
        try await acquireDetailGate()
        defer { releaseDetailGate() }
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        let materialized = try await store.materialize(id)
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        let prepared = try materialized.providerCache()
        let textBytes = materialized.bytes["public.utf8-plain-text"]
        let text = textBytes.map { String(decoding: $0.prefix(1_048_576), as: UTF8.self) }
        let image = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"]
        var thumbnail: Data?
        var imagePixels: (width: Int, height: Int)?
        if let image, let source = CGImageSourceCreateWithData(image as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           width > 0, height > 0, width <= 32_768, height <= 32_768, width <= 40_000_000 / height {
            imagePixels = (width, height)
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024,
                           kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
            if let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                let encoded = NSMutableData()
                if let destination = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, scaled, nil)
                    if CGImageDestinationFinalize(destination) { thumbnail = encoded as Data }
                }
            }
        }
        return HistoryDetail(historyID: id, prepared: prepared, text: text, thumbnail: thumbnail,
                             imagePixels: imagePixels, recognized: try await store.recognizedText(id),
                             textTruncated: (textBytes?.count ?? 0) > 1_048_576, previewMessage: image != nil && thumbnail == nil ? "图片暂时无法预览，原始内容仍可复制。" : nil)
    }

    /// Direct fast lane for copy/paste: never waits behind OCR, capture workers,
    /// or preview thumbnail decoding.
    public func publication(_ id: UUID) async throws -> MaterializedClipboard {
        guard !closed else { throw HistoryError.cancelled }
        try Task.checkCancellation()
        let result = try await store.materialize(id)
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        return result
    }

    public func previewBytes(_ id: UUID, format: NativeHistoryExportFormat) async throws -> Data {
        try requireOpen()
        let data = try await store.previewBytes(id, type: format.uti)
        try Task.checkCancellation()
        try requireOpen()
        return data
    }

    public func recognizedText(_ id: UUID) async throws -> HistoryRecognizedText? {
        try requireOpen()
        let result = try await store.recognizedText(id)
        try requireOpen()
        return result
    }

    public func recognizeText(_ id: UUID) async throws -> HistoryRecognizedText {
        guard !closed else { throw LocalOCRError.unavailable }
        guard !recognizing else { throw LocalOCRError.busy }
        recognizing = true
        defer { recognizing = false }
        let prepared = try await store.materialize(id)
        guard !closed else { throw LocalOCRError.unavailable }
        guard let type = ["public.png", "public.tiff"].first(where: { prepared.bytes[$0] != nil }),
              let bytes = prepared.bytes[type],
              let representation = prepared.offer.representations.first(where: { $0.type == type }) else { throw LocalOCRError.unsupported }
        if let cached = try await store.recognizedText(id), cached.imageSHA256 == representation.sha256 {
            guard !closed else { throw LocalOCRError.unavailable }
            return cached
        }
        guard !closed else { throw LocalOCRError.unavailable }
        let result: OCRWorkerResult
        do { result = try await textRecognizer.recognize(bytes) }
        catch {
            let reason = (error as? LocalOCRError).map { String(describing: $0) } ?? String(describing: Swift.type(of: error))
            DFLog.warning("ocr", "recognition failed reason=\(reason)")
            throw error
        }
        if workerMeasurements.count == 32 { workerMeasurements.removeFirst() }
        workerMeasurements.append(result.measurement)
        try Task.checkCancellation()
        guard !closed else { throw LocalOCRError.unavailable }
        let recognized = HistoryRecognizedText(imageSHA256: representation.sha256, text: result.text, truncated: result.truncated)
        try await store.recordRecognizedText(recognized, for: id)
        DFLog.info("ocr", "recognized elapsedMs=\(result.measurement.elapsedMilliseconds) truncated=\(result.truncated)")
        return recognized
    }
    public func pendingOCRHistoryIDs(limit: Int = 32) async throws -> [UUID] {
        try requireOpen()
        return try await store.pendingOCRHistoryIDs(limit: limit)
    }
    public func favorite(_ id: UUID, mode: HistoryFavorite) async throws {
        try await store.favorite(id, mode: mode)
        DFLog.info("collections", "favorite mode=\(mode)")
    }
    public func protect(_ id: UUID) async throws -> UUID { try await store.protectCurrent(id) }
    public func release(_ token: UUID) async throws { try await store.releaseProtection(token) }
    public func reconcileCurrent(offerID: UUID?) async throws -> UUID? { try await store.reconcileCurrent(offerID: offerID) }
    public func pruneHistory(retentionDays: UInt32) async throws -> Int {
        try requireOpen()
        return try await store.pruneHistory(retentionDays: retentionDays)
    }
    public func updateLimits(_ limits: HistoryLimits) async throws {
        try requireOpen()
        try await store.updateLimits(limits)
    }
    public func statistics() async throws -> HistoryStatistics { try await store.statistics() }
    public func clipboardWorkerAttempts() async -> [ClipboardCaptureAttempt] { await captureService.diagnostics() }
    public func ocrWorkerMeasurements() -> [OCRWorkerMeasurement] { workerMeasurements }
    public func ocrWorkerAttempts() async -> [OCRWorkerAttempt] { await textRecognizer.diagnostics() }
    public func close() async throws {
        closed = true
        drainGate(&captureGate, throwing: HistoryError.cancelled)
        drainGate(&detailGate, throwing: HistoryError.cancelled)
        await textRecognizer.close()
        await captureService.close()
        try await store.close()
    }

    private func acquireCaptureGate() async throws {
        guard !closed else { throw HistoryError.cancelled }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if closed {
                    continuation.resume(throwing: HistoryError.cancelled)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !captureGate.busy {
                    captureGate.busy = true
                    continuation.resume()
                } else {
                    captureGate.order.append(id)
                    captureGate.waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelCaptureWaiter(id) }
        }
    }

    private func releaseCaptureGate() {
        releaseGate(&captureGate)
    }

    private func cancelCaptureWaiter(_ id: UUID) {
        cancelWaiter(id, in: &captureGate)
    }

    private func acquireDetailGate() async throws {
        guard !closed else { throw HistoryError.cancelled }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if closed {
                    continuation.resume(throwing: HistoryError.cancelled)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !detailGate.busy {
                    detailGate.busy = true
                    continuation.resume()
                } else {
                    detailGate.order.append(id)
                    detailGate.waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelDetailWaiter(id) }
        }
    }

    private func releaseDetailGate() {
        releaseGate(&detailGate)
    }

    private func cancelDetailWaiter(_ id: UUID) {
        cancelWaiter(id, in: &detailGate)
    }

    private func releaseGate(_ gate: inout CancellableGate) {
        while !gate.order.isEmpty {
            let nextID = gate.order.removeFirst()
            if let waiter = gate.waiters.removeValue(forKey: nextID) {
                waiter.resume()
                return
            }
        }
        gate.busy = false
    }

    private func cancelWaiter(_ id: UUID, in gate: inout CancellableGate) {
        guard let waiter = gate.waiters.removeValue(forKey: id) else { return }
        gate.order.removeAll { $0 == id }
        waiter.resume(throwing: CancellationError())
    }

    private func drainGate(_ gate: inout CancellableGate, throwing error: any Error) {
        let pending = gate.order.compactMap { gate.waiters[$0] }
        gate.order.removeAll()
        gate.waiters.removeAll()
        gate.busy = false
        for waiter in pending { waiter.resume(throwing: error) }
    }
}

public enum HistoryPresentation {
    public static func title(_ entry: HistoryEntry) -> String {
        let text = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return String(text.prefix(120)) }
        if let recognized = entry.recognizedPreview, !recognized.isEmpty { return recognized }
        if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") { return "图片" }
        if entry.formats.contains("public.rtf") || entry.formats.contains("public.html") { return "富文本" }
        return "无文本预览"
    }
    /// 列表里的内容类型：只用于视觉区分，不改变任何复制或存储语义。
    public struct Kind: Sendable, Equatable {
        public let id: String
        public let title: String
        public let symbol: String
    }

    public static func kind(_ entry: HistoryEntry) -> Kind {
        if entry.formats.contains(FinderHistoryReference.format) { return Kind(id: "file", title: "文件", symbol: "doc") }
        if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") {
            return Kind(id: "image", title: "图片", symbol: "photo")
        }
        if entry.formats.contains("public.rtf") || entry.formats.contains("public.html") {
            return Kind(id: "rich", title: "富文本", symbol: "doc.richtext")
        }
        let text = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            return Kind(id: "link", title: "链接", symbol: "link")
        }
        return Kind(id: "text", title: "文字", symbol: "text.alignleft")
    }

    public static func availability(_ value: HistoryAvailability) -> String {
        switch value { case .local: "本机可用"; case .partial: "部分内容未下载"; case .referenceOnly: "尚未下载" }
    }
    public static func recovery(_ error: any Error) -> String {
        if error is FinderHistoryError { return "找不到原文件。请在 Finder 中重新复制文件。" }
        if error as? ClipboardError == .cacheLimit { return "这份内容超过当前 128MiB 本机准备上限，可改用文件传输。原内容仍保留。" }
        if let error = error as? LocalOCRError {
            switch error {
            case .unsupported: return "这条历史不包含本机图片。请先准备图片内容。"
            case .invalidImage: return "图片无法解码，未识别文字。请重新获取原图片。"
            case .imageTooLarge: return "图片像素超过当前识别上限。请缩小图片后重试。"
            case .busy: return "正在识别另一张图片，请完成后再试。"
            case .unavailable: return "图片识别组件或历史会话不可用。重新构建并打开开发 App 后再试。"
            case .timeout: return "图片识别超时，识别进程已回收。请缩小图片后重试。"
            case .invalidReply, .workerFailed: return "图片识别进程未能完成，已回收。请重试；仍失败时复制诊断并反馈。"
            case .recognitionFailed: return "图片文字识别失败，识别进程已回收。请重试；仍失败时复制诊断并反馈。"
            }
        }
        if let error = error as? ClipboardCaptureError {
            switch error {
            case .empty: return "剪贴板为空。复制一些文字或图片后再试。"
            case .sensitive: return "这份内容标记为敏感或临时内容，未记录。"
            case .universalClipboard: return "这条内容来自苹果接力（通用剪贴板），已忽略以避免与 DeskFuse 冲突。"
            case .ownPublication: return "这份内容已从 DeskFuse 历史复制，无需重复记录。"
            case .multipleItems: return "这次复制包含多份不同内容。请复制一组文件，或单独复制文字、图片或富文本。"
            case .fileTransferRequired: return "文件需要先通过文件传输物化到本机，当前未记录文件路径。"
            case .unsupported: return "这份内容没有可记录的文字、图片或富文本格式。"
            case .changedDuringRead: return "读取时剪贴板发生变化。请重新记录。"
            case .tooLarge: return "这份内容超过当前 128MiB 本机采集上限，未记录。可改用文件传输。"
            case .timeout: return "读取剪贴板超时，已停止等待并结束读取进程。请重试；仍失败时改用文件传输。"
            }
        }
        if let error = error as? ClipboardCaptureWorkerError {
            switch error {
            case .unavailable: return "剪贴板读取组件缺失或无法启动。重新构建并打开开发 App 后再试。"
            case .busy: return "正在读取另一份剪贴板内容，请稍后重试。"
            case .invalidReply, .workerFailed: return "剪贴板读取进程未能完成，已回收。请重试；仍失败时复制诊断并反馈。"
            }
        }
        if let error = error as? HistoryError {
            switch error {
            case .protectedCapacity: return "剪贴板历史已达上限，且剩余内容受收藏、列表或正在同步的内容保护。可在「设置 → 剪贴板」调大上限或设置保存时间。"
            case .protectedEntry: return "当前内容受收藏或自定义列表保护。请取消收藏、移出列表或确认后再删除。"
            case .missingBlob, .referenceOnly: return "内容尚未保存在本机。来源设备未连接或引用已过期，请在对端重新复制；引用仍保留。"
            case .integrityFailure: return "本地内容校验失败，未复制。请重新获取原内容，并通过反馈入口附上诊断。"
            case .alreadyOpen: return "这份历史库正由另一个实例使用。退出另一个开发版实例后重试。"
            case .derivedTextCapacity: return "图片文字存储已达到当前上限。清理不再需要的历史后再试。"
            case .readerLimit, .writerLimit: return "正在准备另一份剪贴板内容，请稍后重试。"
            default: return "历史库操作失败。请重试；仍失败时可复制诊断并反馈。"
            }
        }
        if error is CancellationError { return "操作已取消。" }
        return "操作失败。请重试；仍失败时可复制诊断并反馈。"
    }
}
