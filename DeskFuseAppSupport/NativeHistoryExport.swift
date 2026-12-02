import AppKit
import DeskFuseCore
import Darwin
import Foundation
import QuickLookUI

public enum NativeHistoryExportFormat: String, CaseIterable, Sendable {
    case plainText
    case rtf
    case html
    case png
    case tiff

    public var uti: String {
        switch self {
        case .plainText: "public.utf8-plain-text"
        case .rtf: "public.rtf"
        case .html: "public.html"
        case .png: "public.png"
        case .tiff: "public.tiff"
        }
    }

    public var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .rtf: "rtf"
        case .html: "html"
        case .png: "png"
        case .tiff: "tiff"
        }
    }

    public var title: String {
        switch self {
        case .plainText: "纯文本"
        case .rtf: "富文本 (RTF)"
        case .html: "HTML"
        case .png: "图片 (PNG)"
        case .tiff: "图片 (TIFF)"
        }
    }

    public init?(uti: String) {
        guard let format = Self.allCases.first(where: { $0.uti == uti }) else { return nil }
        self = format
    }

    public static func ordered(for types: [String]) -> [Self] {
        allCases.filter { types.contains($0.uti) }
    }
}

public enum NativeHistoryExportError: Error, Sendable, Equatable {
    case notDownloaded
    case unsupportedFormat
    case missingFormat(String)
    case sessionUnavailable
    case stagingFailed

    public var message: String {
        switch self {
        case .notDownloaded:
            "这份内容尚未下载到本机，无法快速查看或拖出。请先让原内容在本机可用。"
        case .unsupportedFormat:
            "这条历史只包含当前无法预览的原格式。可复制到支持该格式的应用中查看。"
        case .missingFormat(let type):
            "这份历史不包含所选格式（\(type)），未开始准备。"
        case .sessionUnavailable:
            "历史会话当前不可用。请重新打开窗口后再试。"
        case .stagingFailed:
            "临时预览文件未能创建。请检查磁盘空间和临时目录权限后重试。"
        }
    }
}

public struct NativeHistoryExportArtifact: Sendable {
    public let token: UUID
    public let url: URL
    public let format: NativeHistoryExportFormat
    public let historyID: UUID
    public let title: String
}

/// Owns private temporary files handed to Quick Look. The caller must remove an
/// artifact only after the preview panel or the owning window has closed.
public actor NativeHistoryExportStaging {
    private let root: URL
    private var directory: URL?
    private var order: [UUID] = []
    private var artifacts: [UUID: URL] = [:]
    private let maximumArtifacts = 4

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("DeskFuse-History-Export", isDirectory: true)
    }

    public func stage(
        _ bytes: Data,
        format: NativeHistoryExportFormat,
        historyID: UUID,
        title: String
    ) throws -> NativeHistoryExportArtifact {
        guard bytes.count <= MaterializedClipboard.maximumBytes else {
            throw ClipboardError.cacheLimit
        }
        let directory = try ensureDirectory()
        let token = UUID()
        let url = directory.appendingPathComponent(
            "\(historyID.uuidString)-\(token.uuidString).\(format.fileExtension)",
            isDirectory: false
        )
        do {
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw NativeHistoryExportError.stagingFailed
        }
        artifacts[token] = url
        order.append(token)
        while order.count > maximumArtifacts {
            removeFile(order.removeFirst())
        }
        return NativeHistoryExportArtifact(
            token: token,
            url: url,
            format: format,
            historyID: historyID,
            title: title
        )
    }

    public func remove(_ token: UUID) {
        removeFile(token)
    }

    public func removeAll() {
        for token in Array(order) {
            removeFile(token)
        }
        artifacts.removeAll()
        order.removeAll()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
            self.directory = nil
        }
    }

    private func ensureDirectory() throws -> URL {
        if let directory { return directory }
        do {
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var info = stat()
            guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                throw NativeHistoryExportError.stagingFailed
            }
            var run = root.appendingPathComponent(
                "run-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: run,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: run.path
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? run.setResourceValues(values)
            directory = run
            return run
        } catch {
            throw NativeHistoryExportError.stagingFailed
        }
    }

    private func removeFile(_ token: UUID) {
        guard let url = artifacts.removeValue(forKey: token) else { return }
        order.removeAll { $0 == token }
        try? FileManager.default.removeItem(at: url)
        if artifacts.isEmpty, let directory {
            try? FileManager.default.removeItem(at: directory)
            self.directory = nil
        }
    }
}

/// Retained by the export model. Quick Look keeps an unretained data source and
/// delegate, so this controller must outlive the shared preview panel's content.
@MainActor
public final class NativeHistoryQuickLookController: NSObject, @MainActor QLPreviewPanelDataSource, @MainActor QLPreviewPanelDelegate {
    private let staging: NativeHistoryExportStaging
    private var artifact: NativeHistoryExportArtifact?
    private weak var panel: QLPreviewPanel?
    private var observingPanel = false
    private var generation = 0

    public init(staging: NativeHistoryExportStaging) {
        self.staging = staging
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    public func present(_ artifact: NativeHistoryExportArtifact) {
        guard let panel = QLPreviewPanel.shared() else {
            Task { await staging.remove(artifact.token) }
            return
        }
        generation += 1
        let previous = self.artifact
        self.artifact = artifact
        self.panel = panel
        panel.dataSource = self
        panel.delegate = self
        panel.currentPreviewItemIndex = 0
        panel.reloadData()
        if panel.isVisible { panel.refreshCurrentPreviewItem() }
        panel.makeKeyAndOrderFront(nil)
        if !observingPanel {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(panelDidResignKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: panel
            )
            observingPanel = true
        }
        if let previous, previous.token != artifact.token {
            Task { await staging.remove(previous.token) }
        }
    }

    public func dismiss() {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            discardArtifact()
            return
        }
        if (panel.dataSource as AnyObject?) === self {
            panel.orderOut(nil)
            detach(from: panel)
        } else {
            discardArtifact()
        }
    }

    public func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int {
        artifact == nil ? 0 : 1
    }

    public func previewPanel(
        _ panel: QLPreviewPanel,
        previewItemAt index: Int
    ) -> (any QLPreviewItem)? {
        guard index == 0, let artifact else { return nil }
        return NativeHistoryPreviewItem(url: artifact.url, title: artifact.title)
    }

    public func previewPanel(_ panel: QLPreviewPanel, handle event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              event.keyCode == 49 || event.keyCode == 53 else {
            return false
        }
        dismiss()
        return true
    }

    public func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? QLPreviewPanel,
              (panel.dataSource as AnyObject?) === self else { return }
        detach(from: panel)
    }

    @objc private func panelDidResignKey(_ notification: Notification) {
        guard let panel = notification.object as? QLPreviewPanel,
              (panel.dataSource as AnyObject?) === self else { return }
        let generation = generation
        Task { [weak self, weak panel] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, let panel, !panel.isVisible,
                  self.generation == generation else { return }
            self.detach(from: panel)
        }
    }

    @objc private func appWillTerminate() {
        guard let artifact else { return }
        try? FileManager.default.removeItem(at: artifact.url.deletingLastPathComponent())
        self.artifact = nil
        Task { await staging.remove(artifact.token) }
    }

    private func detach(from panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        if observingPanel {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didResignKeyNotification,
                object: panel
            )
            observingPanel = false
        }
        if self.panel === panel { self.panel = nil }
        discardArtifact()
    }

    private func discardArtifact() {
        guard let artifact else { return }
        self.artifact = nil
        Task { await staging.remove(artifact.token) }
    }
}

/// Lazily materializes one fixed history id for every representation registered
/// on its item provider. No pasteboard is read or written. Bytes stay bounded by
/// MaterializedClipboard and are dropped after the provider finishes serving the
/// requested types, so a closed history window cannot strand a 128MiB cache.
public final class NativeHistoryDragSource: @unchecked Sendable {
    private let session: HistorySession
    private let historyID: UUID
    private let formats: [NativeHistoryExportFormat]
    private let lock = NSLock()
    private var materialization: Task<MaterializedClipboard, Error>?
    private var cached: MaterializedClipboard?
    private var materializationID: UUID?
    private var expiry: Task<Void, Never>?

    public init(
        session: HistorySession,
        historyID: UUID,
        formats: [NativeHistoryExportFormat]
    ) {
        self.session = session
        self.historyID = historyID
        self.formats = formats
    }

    deinit {
        materialization?.cancel()
        expiry?.cancel()
    }

    public func register(on provider: NSItemProvider) {
        for format in formats {
            provider.registerDataRepresentation(
                forTypeIdentifier: format.uti,
                visibility: .all
            ) { completion in
                self.load(format, completion: completion)
            }
        }
    }

    private func load(
        _ format: NativeHistoryExportFormat,
        completion: @escaping (Data?, (any Error)?) -> Void
    ) -> Progress {
        let box = HistoryDragCompletion(completion)
        let progress = Progress(totalUnitCount: 1)
        let task = Task {
            defer { progress.completedUnitCount = 1 }
            do {
                let materialized = try await materialize()
                try Task.checkCancellation()
                guard let data = materialized.bytes[format.uti] else {
                    throw NativeHistoryExportError.missingFormat(format.uti)
                }
                guard data.count <= MaterializedClipboard.maximumBytes else {
                    throw ClipboardError.cacheLimit
                }
                box.call(data, nil)
                finish(format)
            } catch {
                box.call(nil, error)
                finish(format)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private func materialize() async throws -> MaterializedClipboard {
        if let cached = lock.withLock({ cached }) { return cached }
        let (task, operationID): (Task<MaterializedClipboard, Error>, UUID) = lock.withLock {
            if let materialization, let materializationID { return (materialization, materializationID) }
            let operationID = UUID()
            let created = Task { [session, historyID] in
                try await session.publication(historyID)
            }
            materialization = created
            materializationID = operationID
            return (created, operationID)
        }
        do {
            let value = try await task.value
            lock.withLock {
                if materializationID == operationID {
                    cached = value
                    materialization = nil
                    materializationID = nil
                }
            }
            return value
        } catch {
            lock.withLock {
                if materializationID == operationID { materialization = nil; materializationID = nil }
            }
            throw error
        }
    }

    private func finish(_ format: NativeHistoryExportFormat) {
        // A target normally asks for just one of the advertised formats. Expire
        // after every completed request, not only after all formats were read.
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            self.lock.withLock { self.cached = nil }
        }
        lock.withLock { expiry?.cancel(); expiry = task }
    }
}

private final class HistoryDragCompletion: @unchecked Sendable {
    let call: (Data?, (any Error)?) -> Void

    init(_ call: @escaping (Data?, (any Error)?) -> Void) {
        self.call = call
    }
}

private final class NativeHistoryPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        previewItemURL = url
        previewItemTitle = title
    }
}
