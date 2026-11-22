import DeskFuseCore
import Foundation
import ImageIO

public struct HistoryDetail: Sendable {
    public let historyID: UUID
    public let prepared: PreparedClipboard
    public let text: String?
    public let thumbnail: Data?
    public let recognized: HistoryRecognizedText?
    public let textTruncated: Bool
    public let previewMessage: String?
}

/// App-owned session persists independently of windows; the history window can
/// release its view/controllers/details without closing the database or provider.
public actor HistorySession {
    private let store: ClipboardHistoryStore
    private let captureService: ClipboardCaptureWorkerClient
    private let textRecognizer: OCRWorkerClient
    private var workerMeasurements: [OCRWorkerMeasurement] = []
    private var recognizing = false
    private var preparingPayload = false
    private var closed = false
    public let source: DeviceID

    private init(store: ClipboardHistoryStore, source: DeviceID, workerExecutable: URL, clipboardWorkerExecutable: URL) {
        self.store = store; self.source = source
        textRecognizer = OCRWorkerClient(executable: workerExecutable)
        captureService = ClipboardCaptureWorkerClient(executable: clipboardWorkerExecutable)
    }

    /// Explicit executor boundary: Keychain and SQLite opening must not stall the
    /// first native window. No reference to the private key crosses this boundary.
    @concurrent public static func open(directory: URL, ephemeralIdentity: Bool = false, workerExecutable: URL = OCRWorkerClient.bundledExecutable, clipboardWorkerExecutable: URL? = nil, limits: HistoryLimits = try! HistoryLimits()) async throws -> HistorySession {
        let identity = try ephemeralIdentity ? NativeIdentity.ephemeral() : NativeIdentity.loadOrCreate(keychainTag: "cc.godd.deskfuse.v2.development.identity")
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
        return try HistorySession(store: ClipboardHistoryStore(directory: historyDirectory, limits: limits), source: identity.deviceID,
                                  workerExecutable: workerExecutable, clipboardWorkerExecutable: clipboardWorker)
    }

    public func clipboardExchange(local: DeviceID, peer: DeviceID) throws -> ClipboardExchange {
        guard !closed else { throw ClipboardWireError.notAllowed }
        return ClipboardExchange(local: local, peer: peer, history: store)
    }

    public func rows(query: String, favorites: Bool, offset: Int = 0, listID: String? = nil) async throws -> [HistoryEntry] {
        try requireOpen()
        try Task.checkCancellation()
        return try await store.search(query, limit: 100, offset: offset, favoritesOnly: favorites, listID: listID)
    }
    public func remove(_ id: UUID) async throws { try requireOpen(); try await store.remove(id) }
    public func setTitle(_ id: UUID, title: String?) async throws { try requireOpen(); try await store.setTitle(id, title: title) }
    public func lists() async throws -> [HistoryList] { try requireOpen(); return try await store.lists() }
    public func list(_ id: String) async throws -> HistoryListContents { try requireOpen(); return try await store.list(id) }
    public func createList(name: String) async throws -> HistoryList { try requireOpen(); return try await store.createList(name: name) }
    public func renameList(_ id: String, to name: String) async throws { try requireOpen(); try await store.renameList(id, to: name) }
    public func deleteList(_ id: String) async throws { try requireOpen(); try await store.deleteList(id) }
    public func addListMember(_ historyID: UUID, to listID: String) async throws { try requireOpen(); try await store.addListMember(historyID, to: listID) }
    public func removeListMember(_ historyID: UUID, from listID: String) async throws { try requireOpen(); try await store.removeListMember(historyID, from: listID) }
    private func requireOpen() throws { guard !closed else { throw HistoryError.cancelled } }

    public func capture(pasteboardName: String, expectedChangeCount: Int? = nil) async throws -> UUID {
        guard !closed else { throw HistoryError.cancelled }
        guard !preparingPayload else { throw HistoryError.writerLimit }
        preparingPayload = true
        defer { preparingPayload = false }
        // The provider read happens in a disposable helper with a hard deadline;
        // the app never waits on a pasteboard provider in this process.
        let snapshot = try await captureService.capture(name: pasteboardName, source: source, expectedChangeCount: expectedChangeCount)
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        return try await store.storeMaterialized(snapshot)
    }
    public func insertFixture(text: String) async throws -> UUID {
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": Data(text.utf8)])
        return try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
    }
    public func detail(_ id: UUID) async throws -> HistoryDetail {
        guard !closed else { throw HistoryError.cancelled }
        guard !preparingPayload else { throw HistoryError.readerLimit }
        preparingPayload = true
        defer { preparingPayload = false }
        let materialized = try await store.materialize(id)
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        let prepared = try materialized.providerCache()
        let textBytes = materialized.bytes["public.utf8-plain-text"]
        let text = textBytes.map { String(decoding: $0.prefix(1_048_576), as: UTF8.self) }
        let image = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"]
        var thumbnail: Data?
        if let image, let source = CGImageSourceCreateWithData(image as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           width > 0, height > 0, width <= 32_768, height <= 32_768, width <= 40_000_000 / height {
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
        return HistoryDetail(historyID: id, prepared: prepared, text: text, thumbnail: thumbnail, recognized: try await store.recognizedText(id),
                             textTruncated: (textBytes?.count ?? 0) > 1_048_576, previewMessage: image != nil && thumbnail == nil ? "图片暂时无法预览，原始内容仍可复制。" : nil)
    }
    public func publication(_ id: UUID) async throws -> MaterializedClipboard {
        guard !closed else { throw HistoryError.cancelled }
        guard !preparingPayload else { throw HistoryError.readerLimit }
        preparingPayload = true
        defer { preparingPayload = false }
        let result = try await store.materialize(id)
        try Task.checkCancellation()
        guard !closed else { throw HistoryError.cancelled }
        return result
    }
    public func recognizeText(_ id: UUID) async throws -> HistoryRecognizedText {
        guard !closed else { throw LocalOCRError.unavailable }
        guard !recognizing else { throw LocalOCRError.busy }
        guard !preparingPayload else { throw HistoryError.readerLimit }
        recognizing = true
        preparingPayload = true
        defer { recognizing = false; preparingPayload = false }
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
        let result = try await textRecognizer.recognize(bytes)
        if workerMeasurements.count == 32 { workerMeasurements.removeFirst() }
        workerMeasurements.append(result.measurement)
        try Task.checkCancellation()
        guard !closed else { throw LocalOCRError.unavailable }
        let recognized = HistoryRecognizedText(imageSHA256: representation.sha256, text: result.text, truncated: result.truncated)
        try await store.recordRecognizedText(recognized, for: id)
        return recognized
    }
    public func favorite(_ id: UUID, mode: HistoryFavorite) async throws { try await store.favorite(id, mode: mode) }
    public func protect(_ id: UUID) async throws -> UUID { try await store.protectCurrent(id) }
    public func release(_ token: UUID) async throws { try await store.releaseProtection(token) }
    public func reconcileCurrent(offerID: UUID?) async throws -> UUID? { try await store.reconcileCurrent(offerID: offerID) }
    public func pruneHistory(retentionDays: UInt32) async throws -> Int {
        try requireOpen()
        return try await store.pruneHistory(retentionDays: retentionDays)
    }
    public func statistics() async throws -> HistoryStatistics { try await store.statistics() }
    public func clipboardWorkerAttempts() async -> [ClipboardCaptureAttempt] { await captureService.diagnostics() }
    public func ocrWorkerMeasurements() -> [OCRWorkerMeasurement] { workerMeasurements }
    public func ocrWorkerAttempts() async -> [OCRWorkerAttempt] { await textRecognizer.diagnostics() }
    public func close() async throws { closed = true; await textRecognizer.close(); await captureService.close(); try await store.close() }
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
    public static func availability(_ value: HistoryAvailability) -> String {
        switch value { case .local: "本机可用"; case .partial: "部分内容未下载"; case .referenceOnly: "尚未下载" }
    }
    public static func recovery(_ error: any Error) -> String {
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
            case .ownPublication: return "这份内容已从 DeskFuse 历史复制，无需重复记录。"
            case .multipleItems: return "这次复制包含多个项目。当前入口支持单份文字、图片或富文本。"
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
            case .protectedCapacity, .protectedEntry: return "当前内容受收藏、列表、剪贴板、正在读取的任务或未到期分享保护。请取消收藏、移出列表或复制其他内容；活跃任务与分享保留期结束后再试。"
            case .missingBlob, .referenceOnly: return "内容尚未保存在本机。跨设备下载接通后可重新下载；引用仍保留。"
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
