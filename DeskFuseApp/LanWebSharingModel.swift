import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI

/// Bridges `NativeLanWebServer` to `AppRuntime` and `HistorySession` so phones
/// on the same LAN can browse clipboard history and send text or photos directly
/// into DeskFuse.
private final class AppRuntimeLanWebBackend: NativeLanWebBackend, @unchecked Sendable {
    private weak var runtime: AppRuntime?

    init(runtime: AppRuntime) {
        self.runtime = runtime
    }

    func state() async throws -> LanWebStatePayload {
        guard let runtime else {
            throw NativeLanWebServerError.listenerClosed
        }
        let (revision, session) = await MainActor.run { (runtime.historyRevision, runtime.session) }
        guard let session else {
            throw NativeLanWebServerError.listenerClosed
        }
        let lists = (try? await session.lists()) ?? []
        let mappedLists = lists.map { LanWebNamedItem(id: $0.id, name: $0.name) }
        let hostName = Host.current().localizedName ?? "这台 Mac"
        let devices = [LanWebNamedItem(id: "local", name: "这台 Mac")]
        return LanWebStatePayload(
            revision: "\(revision):\(mappedLists.count)",
            name: hostName,
            lists: mappedLists,
            devices: devices
        )
    }

    func items(
        offset: Int,
        limit: Int,
        query: String?,
        listID: String?
    ) async throws -> LanWebItemsPayload {
        guard let runtime else {
            throw NativeLanWebServerError.listenerClosed
        }
        let session = await MainActor.run { runtime.session }
        guard let session else {
            throw NativeLanWebServerError.listenerClosed
        }
        let rows = try await session.rows(
            query: query ?? "",
            favorites: false,
            limit: limit + 1,
            offset: offset,
            listID: listID
        )
        let hasMore = rows.count > limit
        let page = Array(rows.prefix(limit))
        let totalCount: Int
        if (query ?? "").isEmpty, listID == nil,
           let counts = try? await session.kindCounts() {
            totalCount = counts.total
        } else {
            totalCount = offset + page.count + (hasMore ? 1 : 0)
        }
        let mapped = page.map { entry -> LanWebHistoryItem in
            let isImage = entry.formats.contains("public.png") || entry.formats.contains("public.tiff")
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return LanWebHistoryItem(
                id: entry.id.uuidString,
                title: title,
                preview: entry.preview,
                source: "这台 Mac",
                copiedAtMs: entry.lastUsedMilliseconds,
                length: entry.preview.utf8.count,
                hasImage: isImage,
                fileCount: 0,
                available: entry.availability == .local,
                remote: entry.availability != .local
            )
        }
        return LanWebItemsPayload(
            items: mapped,
            total: totalCount,
            nextOffset: hasMore ? offset + page.count : nil
        )
    }

    func itemDetail(id: String) async throws -> LanWebItemDetail? {
        guard let uuid = UUID(uuidString: id), let runtime else { return nil }
        let session = await MainActor.run { runtime.session }
        guard let session else { return nil }
        let detail = try await session.detail(uuid)
        let hasImage = detail.prepared.offer.representations.contains {
            $0.type == "public.png" || $0.type == "public.tiff"
        }
        let encoded = uuid.uuidString
        return LanWebItemDetail(
            id: encoded,
            text: detail.text,
            hasImage: hasImage,
            fileCount: 0,
            files: [],
            available: true,
            imageURL: hasImage ? "/api/items/\(encoded)/image" : nil,
            downloadURL: "/api/items/\(encoded)/download"
        )
    }

    func itemImage(id: String, size: Int) async throws -> Data? {
        guard let uuid = UUID(uuidString: id), let runtime else { return nil }
        let session = await MainActor.run { runtime.session }
        guard let session else { return nil }
        return try await session.thumbnailJPEG(for: uuid, maxPixelSize: size)?.data
    }

    func itemDownload(id: String) async throws -> (data: Data, contentType: String, filename: String)? {
        guard let uuid = UUID(uuidString: id), let runtime else { return nil }
        let session = await MainActor.run { runtime.session }
        guard let session else { return nil }
        return try await session.downloadPayload(for: uuid)
    }

    func commitText(_ text: String) async throws -> LanWebCommitResult {
        guard let runtime else {
            throw NativeLanWebServerError.listenerClosed
        }
        let (session, baseline) = await MainActor.run { (runtime.session, runtime.board.changeCount) }
        guard let session else {
            throw NativeLanWebServerError.listenerClosed
        }
        let itemID = try await session.insertText(text)
        let written = await publish(itemID, to: runtime, baseline: baseline)
        return LanWebCommitResult(
            itemID: itemID.uuidString,
            clipboardWritten: written,
            message: written ? "文字已加入列表，并写入 Mac 剪贴板。" : "文字已加入列表，未覆盖 Mac 当前剪贴板。"
        )
    }

    func commitPhoto(_ data: Data, filename: String) async throws -> LanWebCommitResult {
        guard let runtime else {
            throw NativeLanWebServerError.listenerClosed
        }
        let (session, baseline) = await MainActor.run { (runtime.session, runtime.board.changeCount) }
        guard let session else {
            throw NativeLanWebServerError.listenerClosed
        }
        let itemID = try await session.insertImage(data, title: filename)
        let written = await publish(itemID, to: runtime, baseline: baseline)
        return LanWebCommitResult(
            itemID: itemID.uuidString,
            clipboardWritten: written,
            message: written ? "照片已加入列表，并写入 Mac 剪贴板。" : "照片已加入列表，未覆盖 Mac 当前剪贴板。"
        )
    }

    @MainActor
    private func publish(_ id: UUID, to runtime: AppRuntime, baseline: Int) async -> Bool {
        runtime.historyChanged()
        guard !Task.isCancelled, runtime.board.changeCount == baseline else { return false }
        do {
            try await runtime.copy(id, expectedGeneration: baseline)
        } catch {
            return false
        }
        if runtime.onLocalClipboardChange != nil,
           runtime.board.types?.contains(NativeClipboardPublication.originType) == true {
            let generation = runtime.board.changeCount
            let recipients = runtime.devicesModel().sessions.compactMap { session -> (DevicesPeerSession, UInt64)? in
                guard let epoch = session.handleLocalClipboardChange(generation) else { return nil }
                return (session, epoch)
            }
            if !recipients.isEmpty {
                Task {
                    for (session, epoch) in recipients {
                        await session.shareAutomaticCapture(id, generation: generation, epoch: epoch)
                    }
                }
            }
        }
        return true
    }
}

/// UI-facing observable controller for LAN Web Sharing. Owned by `AppRuntime`
/// so navigating away from the Files page keeps the HTTP server alive and
/// relaunching the app automatically restores the previous toggle state.
@MainActor
final class LanWebSharingModel: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var running = false {
        didSet { if running != oldValue { DFLog.info("lan-web", "running=\(running)") } }
    }
    @Published private(set) var configuring = false
    @Published private(set) var addresses: [String] = []
    @Published var selectedAddress = "" {
        didSet {
            if selectedAddress != oldValue {
                rebuildQRCodeIfNeeded()
            }
        }
    }
    @Published private(set) var qrImage: NSImage?
    @Published private(set) var error: String? {
        didSet { DFLog.change("lan-web", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published private(set) var tasks: [LanWebUploadTask] = []

    /// Gallery-only preview override so `--ui-gallery` can render the active QR state reliably.
    static var galleryPreviewAddress: String?

    private weak var runtime: AppRuntime?
    private var server: NativeLanWebServer?
    private var refreshTask: Task<Void, Never>?
    private var accessSnapshot: NativeLanWebServer.Snapshot?
    private var lastQRAddress: String?

    var liveAddress: String? {
        if let preview = Self.galleryPreviewAddress, !preview.isEmpty {
            return preview
        }
        guard running else { return nil }
        if addresses.contains(selectedAddress) { return selectedAddress }
        return addresses.first
    }

    var effectiveEnabled: Bool {
        if Self.galleryPreviewAddress != nil { return true }
        return enabled
    }

    var entryAddress: String? {
        guard let address = liveAddress else { return nil }
        if Self.galleryPreviewAddress != nil { return address }
        return accessSnapshot?.entryURL(for: address)
    }

    var canRegenerateQRCode: Bool {
        running && !configuring && Self.galleryPreviewAddress == nil
    }

    var effectiveQRImage: NSImage? {
        if let preview = Self.galleryPreviewAddress, !preview.isEmpty {
            return Self.makeQRCode(preview)
        }
        return qrImage
    }

    init(runtime: AppRuntime) {
        self.runtime = runtime
    }

    func restoreIfEnabled(_ shouldEnable: Bool) {
        guard shouldEnable, !enabled, !configuring else { return }
        setEnabled(true, persist: false)
    }

    func setEnabled(_ on: Bool, persist: Bool = true) {
        guard !configuring else { return }
        Task { @MainActor [weak self] in
            await self?.setEnabledAndWait(on, persist: persist)
        }
    }

    func setEnabledAndWait(_ on: Bool, persist: Bool = true) async {
        guard !configuring else { return }
        configuring = true
        defer { configuring = false }
        error = nil
        enabled = on
        if persist {
            runtime?.updatePreferences { $0.lanWebEnabled = on }
        }
        if on {
            await startServer()
        } else {
            await stopServer()
        }
    }

    func refreshAddresses() async {
        guard let server, running, !configuring else { return }
        let snapshot = await server.snapshot()
        guard self.server === server, running, !configuring else { return }
        apply(snapshot)
    }

    func regenerateQRCode() async {
        guard let server, canRegenerateQRCode else { return }
        configuring = true
        defer { configuring = false }
        do {
            let snapshot = try await server.regenerateAccess()
            DFLog.info("lan-web", "sharing access renewed")
            guard self.server === server, running else { return }
            error = nil
            apply(snapshot)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func shutdown() async {
        refreshTask?.cancel()
        refreshTask = nil
        if let server {
            await server.stop()
        }
        server = nil
        running = false
        addresses = []
        accessSnapshot = nil
        qrImage = nil
        lastQRAddress = nil
    }

    private func startServer() async {
        guard let runtime else { return }
        if server == nil {
            let backend = AppRuntimeLanWebBackend(runtime: runtime)
            let assetsDir = Self.resolveAssetsDirectory()
            server = NativeLanWebServer(backend: backend, assetsDirectory: assetsDir) { [weak self] updated in
                Task { @MainActor [weak self] in
                    self?.tasks = updated
                }
            }
        }
        guard let server else { return }
        do {
            let snapshot = try await server.start(port: 0)
            error = nil
            apply(snapshot)
            startAddressPolling()
        } catch {
            DFLog.warning("lan-web", "start failed errorType=\(type(of: error))")
            self.error = error.localizedDescription
            self.running = false
            self.addresses = []
            self.accessSnapshot = nil
            self.qrImage = nil
            self.lastQRAddress = nil
        }
    }

    private func stopServer() async {
        refreshTask?.cancel()
        refreshTask = nil
        if let server {
            await server.stop()
        }
        running = false
        addresses = []
        accessSnapshot = nil
        qrImage = nil
        lastQRAddress = nil
    }

    private func startAddressPolling() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, self.running else { break }
                await self.refreshAddresses()
            }
        }
    }

    private func apply(_ snapshot: NativeLanWebServer.Snapshot) {
        accessSnapshot = snapshot
        running = snapshot.running
        addresses = snapshot.addresses
        tasks = snapshot.tasks
        if !snapshot.addresses.contains(selectedAddress) {
            selectedAddress = snapshot.addresses.first ?? ""
        }
        rebuildQRCodeIfNeeded()
    }

    private func rebuildQRCodeIfNeeded() {
        let address = entryAddress
        guard address != lastQRAddress || (address != nil && qrImage == nil) else { return }
        lastQRAddress = address
        qrImage = address.flatMap(Self.makeQRCode)
    }

    private static func resolveAssetsDirectory() -> URL? {
        if let url = Bundle.module.url(forResource: "LanWeb", withExtension: nil, subdirectory: "Resources") {
            return url
        }
        if let url = Bundle.module.url(forResource: "LanWeb", withExtension: nil) {
            return url
        }
        if let resourceRoot = Bundle.module.resourceURL {
            let candidates = [
                resourceRoot.appendingPathComponent("Resources/LanWeb"),
                resourceRoot.appendingPathComponent("LanWeb"),
            ]
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate.appendingPathComponent("index.html").path) {
                return candidate
            }
        }
        return nil
    }

    static func makeQRCode(_ address: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(address.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
