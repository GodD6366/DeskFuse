import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// App-side owner for history Quick Look and drag preparation. It never reads
/// the pasteboard and never substitutes the current selection for the row that
/// started the operation.
@MainActor
final class HistoryExportModel: ObservableObject {
    @Published private(set) var preparing = false
    @Published private(set) var error: String? {
        didSet { DFLog.change("history-export", "error", from: oldValue, to: error, level: .warning) }
    }

    private let runtime: AppRuntime
    private let staging: NativeHistoryExportStaging
    private let quickLook: NativeHistoryQuickLookController
    private var previewTask: Task<Void, Never>?
    private var generation = 0
    private var suspended = false

    init(runtime: AppRuntime) {
        self.runtime = runtime
        let staging = NativeHistoryExportStaging()
        self.staging = staging
        quickLook = NativeHistoryQuickLookController(staging: staging)
    }

    func previewOptions(for entry: HistoryEntry) -> [NativeHistoryExportFormat] {
        NativeHistoryExportFormat.ordered(for: entry.formats)
    }

    func preview(_ entry: HistoryEntry, format: NativeHistoryExportFormat) {
        guard !suspended else {
            error = NativeHistoryExportError.sessionUnavailable.message
            return
        }
        guard let session = runtime.session else {
            error = NativeHistoryExportError.sessionUnavailable.message
            return
        }
        guard entry.availability != .referenceOnly else {
            error = NativeHistoryExportError.notDownloaded.message
            return
        }
        guard entry.formats.contains(format.uti) else {
            error = NativeHistoryExportError.missingFormat(format.uti).message
            return
        }

        generation += 1
        let generation = generation
        previewTask?.cancel()
        preparing = true
        error = nil
        let historyID = entry.id
        let title = Self.previewTitle(entry)
        previewTask = Task { [weak self] in
            guard let self else { return }
            var staged: NativeHistoryExportArtifact?
            do {
                let materialized = try await session.publication(historyID)
                try Task.checkCancellation()
                guard let data = materialized.bytes[format.uti] else {
                    throw NativeHistoryExportError.missingFormat(format.uti)
                }
                guard data.count <= MaterializedClipboard.maximumBytes else {
                    throw ClipboardError.cacheLimit
                }
                let artifact = try await self.staging.stage(
                    data,
                    format: format,
                    historyID: historyID,
                    title: title
                )
                staged = artifact
                try Task.checkCancellation()
                guard !self.suspended else { throw CancellationError() }
                self.quickLook.present(artifact)
                staged = nil
            } catch is CancellationError {
            } catch {
                if !self.suspended, self.generation == generation {
                    self.runtime.recordFailure(error)
                    self.error = Self.message(for: error)
                }
            }
            if let staged {
                await self.staging.remove(staged.token)
            }
            if self.generation == generation {
                self.preparing = false
            }
        }
    }

    func dragProvider(for entry: HistoryEntry) -> NSItemProvider? {
        guard !suspended else {
            error = NativeHistoryExportError.sessionUnavailable.message
            return nil
        }
        guard let session = runtime.session else {
            error = NativeHistoryExportError.sessionUnavailable.message
            return nil
        }
        guard entry.availability != .referenceOnly else {
            error = NativeHistoryExportError.notDownloaded.message
            return nil
        }
        let formats = NativeHistoryExportFormat.ordered(for: entry.formats)
        guard !formats.isEmpty else {
            error = NativeHistoryExportError.unsupportedFormat.message
            return nil
        }
        error = nil
        let source = NativeHistoryDragSource(
            session: session,
            historyID: entry.id,
            formats: formats
        )
        let provider = NSItemProvider()
        provider.suggestedName = Self.previewTitle(entry)
        source.register(on: provider)
        return provider
    }

    func resume() {
        suspended = false
    }

    /// Called when the history window closes. Active drag providers keep their
    /// own fixed history id and session; this only cancels preparation and
    /// removes preview files that are no longer displayed.
    func suspend() {
        suspended = true
        generation += 1
        previewTask?.cancel()
        previewTask = nil
        preparing = false
        error = nil
        quickLook.dismiss()
        Task { await staging.removeAll() }
    }

    func clearError() {
        error = nil
    }

    private static func message(for error: any Error) -> String {
        if let exportError = error as? NativeHistoryExportError {
            return exportError.message
        }
        return HistoryPresentation.recovery(error)
    }

    private static func previewTitle(_ entry: HistoryEntry) -> String {
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return String(custom.prefix(120)) }
        return HistoryPresentation.title(entry)
    }
}
