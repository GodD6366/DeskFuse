import DeskFuseCore
import Foundation

/// Short-lived, bounded record of what the local publication path actually
/// produced for one automation run. Only a run that a remote request waits on
/// is read, and entries expire on their own.
///
/// The ledger never claims a file was transferred. It records the durable
/// result files that exist on this Mac so the UI can offer the existing
/// transfer channel as an explicit action.
@MainActor
public final class NativeWorkflowRemoteResultLedger {
    public static let shared = NativeWorkflowRemoteResultLedger()

    public struct File: Sendable, Equatable {
        public let name: String
        public let byteCount: UInt64
        public let kind: TransferEntryKind
        public let url: URL?

        public init(name: String, byteCount: UInt64, kind: TransferEntryKind, url: URL?) {
            self.name = name
            self.byteCount = byteCount
            self.kind = kind
            self.url = url
        }
    }

    public struct Entry: Sendable, Equatable {
        public let runID: UUID
        /// Empty when the run produced no text.
        public let text: String
        public let textByteCount: UInt64
        public let textDigest: String?
        public let truncated: Bool
        public let files: [File]
        public let copied: Bool
    }

    private struct Stored {
        let entry: Entry
        let recordedAt: ContinuousClock.Instant
    }

    private static let maximumEntries = 32
    private static let retention: Duration = .seconds(300)
    /// Full text kept for materialization. Longer results keep only the inline
    /// prefix plus digest and are reported as truncated instead of holding a
    /// multi-megabyte string for minutes.
    public static let maximumRetainedTextBytes = 4 * 1024 * 1024
    /// Hard budget across entries, independent of the entry count.
    private static let maximumTotalTextBytes = 8 * 1024 * 1024

    private var stored: [UUID: Stored] = [:]
    private var order: [UUID] = []
    private var totalTextBytes = 0

    public init() {}

    /// Called from the same publication path as a manual run, after the result
    /// has been materialized and before its lease is closed.
    public func record(
        runID: UUID,
        text: String,
        files: [WorkflowResultFile],
        publishedFiles: [URL],
        copied: Bool,
        now: ContinuousClock.Instant = .now
    ) {
        let bytes = Data(text.utf8)
        let digest = bytes.isEmpty ? nil : WorkflowAutomationDigest.sha256Hex(bytes)
        let inline = Self.retainedText(of: text)
        let entry = Entry(
            runID: runID,
            text: inline.text,
            textByteCount: UInt64(bytes.count),
            textDigest: digest,
            truncated: inline.truncated,
            files: Self.descriptors(files: files, publishedFiles: publishedFiles),
            copied: copied
        )
        prune(now: now)
        if let previous = stored[runID] {
            totalTextBytes -= previous.entry.text.utf8.count
        }
        while order.count >= Self.maximumEntries
            || totalTextBytes + entry.text.utf8.count > Self.maximumTotalTextBytes {
            guard let oldest = order.first(where: { $0 != runID }) else { break }
            order.removeAll { $0 == oldest }
            if let removed = stored.removeValue(forKey: oldest) {
                totalTextBytes -= removed.entry.text.utf8.count
            }
        }
        stored[runID] = Stored(entry: entry, recordedAt: now)
        totalTextBytes += entry.text.utf8.count
        order.removeAll { $0 == runID }
        order.append(runID)
    }

    public func entry(for runID: UUID, now: ContinuousClock.Instant = .now) -> Entry? {
        prune(now: now)
        return stored[runID]?.entry
    }

    public func forget(runID: UUID) {
        if let removed = stored.removeValue(forKey: runID) {
            totalTextBytes -= removed.entry.text.utf8.count
        }
        order.removeAll { $0 == runID }
    }

    private static func descriptors(
        files: [WorkflowResultFile],
        publishedFiles: [URL]
    ) -> [File] {
        files.prefix(WorkflowRemoteLimits.maximumResultFiles).enumerated().map { index, file in
            File(
                name: file.relativePath,
                byteCount: file.byteCount,
                kind: file.kind,
                url: publishedFiles.indices.contains(index) ? publishedFiles[index] : nil
            )
        }
    }

    private static func retainedText(of text: String) -> (text: String, truncated: Bool) {
        let bytes = Data(text.utf8)
        guard bytes.count > maximumRetainedTextBytes else { return (text, false) }
        var count = maximumRetainedTextBytes
        var candidate = String(decoding: bytes.prefix(count), as: UTF8.self)
        while !text.hasPrefix(candidate), count > 0 {
            count -= 1
            candidate = String(decoding: bytes.prefix(count), as: UTF8.self)
        }
        return (candidate, true)
    }

    private func prune(now: ContinuousClock.Instant) {
        var expired: [UUID] = []
        for runID in order {
            guard let stored = stored[runID] else {
                expired.append(runID)
                continue
            }
            if now - stored.recordedAt >= Self.retention {
                expired.append(runID)
            }
        }
        for runID in expired {
            if let removed = stored.removeValue(forKey: runID) {
                totalTextBytes -= removed.entry.text.utf8.count
            }
            order.removeAll { $0 == runID }
        }
    }
}
