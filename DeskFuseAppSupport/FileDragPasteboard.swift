import AppKit
import DeskFuseCore
import Foundation

/// Reads the system drag pasteboard for a Finder file drag and describes it for the peer.
public enum FileDragPasteboard {
    /// One shared handle: `changeCount` is read on every pointer sample while crossing is armed.
    nonisolated(unsafe) public static let board = NSPasteboard(name: .drag)

    public static func hasFileURLs(_ pasteboard: NSPasteboard = board) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    public static func fileURLs(_ pasteboard: NSPasteboard = board) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return objects.map(\.standardizedFileURL)
    }

    public static func probe(heldButtons: Set<UInt32>, modifierHeld: Bool, baseline: FileDragBaseline,
                             pasteboard: NSPasteboard = board) -> FileDragProbe {
        FileDragProbe(heldButtons: heldButtons, modifierHeld: modifierHeld, baselineChangeCount: baseline.changeCount,
                      changeCount: pasteboard.changeCount, hasFileURLs: hasFileURLs(pasteboard))
    }

    /// Names and sizes only; the snapshot itself is built separately. Throws when the selection cannot travel
    /// (more than 16 top-level items, an invalid name, a symbolic link at the top level).
    public static func summary(for urls: [URL], dragID: UUID = UUID(), directoryEntryLimit: Int = 5_000) throws -> FileDragSummary {
        var items: [FileDragItem] = []
        for url in urls {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw TransferError.unsafeFile }
            let isDirectory = values.isDirectory == true
            var bytes = UInt64(values.fileSize ?? 0)
            if isDirectory {
                bytes = 0
                var seen = 0
                let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [])
                while let child = enumerator?.nextObject() as? URL, seen < directoryEntryLimit {
                    seen += 1
                    let childValues = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if childValues?.isRegularFile == true { bytes &+= UInt64(childValues?.fileSize ?? 0) }
                }
            }
            items.append(try FileDragItem(name: url.lastPathComponent.precomposedStringWithCanonicalMapping, byteCount: bytes, isDirectory: isDirectory))
        }
        return try FileDragSummary(dragID: dragID, items: items)
    }
}

/// Where dragged files land on the target: staging first (so each promised file can be moved to the exact
/// location the drop target hands over), or straight to Downloads when the drop was refused.
public enum FileDragStaging {
    public static func makeStagingDirectory(root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let directory = root.appendingPathComponent("DeskFuse-Drag", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Moves one finished top-level item from staging to the promised location.
    public static func deliver(name: String, from staging: URL, to destination: URL) throws {
        let source = staging.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path) else { throw CocoaError(.fileNoSuchFile) }
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: source, to: destination)
    }

    /// Fallback when nobody took the promises: whatever is still staged goes to Downloads under free names.
    @discardableResult
    public static func moveRemaining(from staging: URL, toDownloads downloads: URL) throws -> [URL] {
        let manager = FileManager.default
        var moved: [URL] = []
        for item in try manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            let target = freeName(for: item.lastPathComponent, in: downloads)
            try manager.moveItem(at: item, to: target)
            moved.append(target)
        }
        return moved
    }

    public static func freeName(for name: String, in directory: URL) -> URL {
        let manager = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        guard manager.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var index = 2
        repeat {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            index += 1
        } while manager.fileExists(atPath: candidate.path)
        return candidate
    }

    public static func remove(_ staging: URL) { try? FileManager.default.removeItem(at: staging) }
}
