import AppKit
import DeskFuseCore
import Foundation

/// Reads the system drag pasteboard for a Finder file drag and describes it for the peer.
public enum FileDragPasteboard {
    /// Only consult the drag pasteboard at a button transition or a held edge crossing.
    nonisolated(unsafe) public static let board = NSPasteboard(name: .drag)

    public static func hasFileURLs(_ pasteboard: NSPasteboard = board) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    public static func fileURLs(_ pasteboard: NSPasteboard = board) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        let items = pasteboard.pasteboardItems ?? []
        let files = items.filter { $0.types.contains(.fileURL) }
        if files.count > objects.count {
            // Never silently transfer only part of a multi-selection.
            let urls = files.compactMap { item -> URL? in
                guard let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL else { return nil }
                return url.standardizedFileURL
            }
            return urls.count == files.count ? urls : []
        }
        return objects.map { ($0 as URL).standardizedFileURL }
    }

    public static func probe(heldButtons: Set<UInt32>, modifierHeld: Bool, baseline: FileDragBaseline,
                             pasteboard: NSPasteboard = board) -> FileDragProbe {
        FileDragProbe(heldButtons: heldButtons, modifierHeld: modifierHeld, baselineChangeCount: baseline.changeCount,
                      changeCount: pasteboard.changeCount, hasFileURLs: hasFileURLs(pasteboard)
                          || pasteboard.availableType(from: [.png, .tiff, .string]) != nil)
    }

    /// Names and sizes only; the snapshot itself is built separately. Throws when the selection cannot travel
    /// (more than 16 top-level items, an invalid name, a symbolic link at the top level).
    public static func summary(for urls: [URL], dragID: UUID = UUID()) throws -> FileDragSummary {
        guard (1...FileDragSummary.maximumItems).contains(urls.count) else { throw TransferError.tooLarge }
        var items: [FileDragItem] = []
        for url in urls {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw TransferError.unsafeFile }
            let isDirectory = values.isDirectory == true
            // Never enumerate a directory on the edge-crossing path.
            let bytes = isDirectory ? UInt64(0) : UInt64(values.fileSize ?? 0)
            items.append(try FileDragItem(name: url.lastPathComponent.precomposedStringWithCanonicalMapping, byteCount: bytes, isDirectory: isDirectory))
        }
        return try FileDragSummary(dragID: dragID, items: items)
    }
}

/// Keep partial files private until the receiving application requests a promise.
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
        guard !manager.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: source, to: destination)
    }

    public static func remove(_ staging: URL) { try? FileManager.default.removeItem(at: staging) }
}
