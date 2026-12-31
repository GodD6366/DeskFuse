import AppKit
import Darwin
import DeskFuseCore
import Foundation

/// Reads the system drag pasteboard for a Finder file drag and describes it for the peer.
public enum FileDragPasteboard {
    /// Before a press only sample changeCount. Read content only at a held edge crossing.
    nonisolated(unsafe) public static let board = NSPasteboard(name: .drag)

    public static func hasFileURLs(_ pasteboard: NSPasteboard = board) -> Bool {
        pasteboard.availableType(from: [.fileURL]) != nil ||
            pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    public static func fileURLs(_ pasteboard: NSPasteboard = board) -> [URL] {
        // Finder can publish a file reference (file:///.file/id=...) instead
        // of a path. Resolve it before deriving either the name or the snapshot.
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        let files = pasteboard.pasteboardItems?.filter { $0.types.contains(.fileURL) } ?? []
        let candidates: [URL]
        if files.count > objects.count {
            candidates = files.compactMap { item in
                guard let raw = item.string(forType: .fileURL) else { return nil }
                return URL(string: raw)
            }
            guard candidates.count == files.count else { return [] }
        } else {
            candidates = objects.map { $0 as URL }
        }
        let resolved = candidates.compactMap(ClipboardCaptureWire.resolvedLocalFileURL)
        guard resolved.count == candidates.count else { return [] }
        return resolved
    }

    public static func probe(heldButtons: Set<UInt32>, modifierHeld: Bool, baseline: FileDragBaseline,
                             pasteboard: NSPasteboard = board) -> FileDragProbe {
        FileDragProbe(heldButtons: heldButtons, modifierHeld: modifierHeld, baselineChangeCount: baseline.changeCount,
                      changeCount: pasteboard.changeCount, hasFileURLs: hasFileURLs(pasteboard)
                          || pasteboard.availableType(from: [.png, .tiff, .string]) != nil)
    }

    public static func isAccessDenied(_ error: any Error) -> Bool {
        let failure = error as NSError
        let causes: [NSError?] = [failure, failure.userInfo[NSUnderlyingErrorKey] as? NSError]
        return causes.compactMap { $0 }.contains { cause in
            (cause.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(cause.code)) ||
                (cause.domain == NSCocoaErrorDomain &&
                    [CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue].contains(cause.code))
        }
    }

    /// Names and sizes only; the snapshot itself is built separately. Throws when the selection cannot travel
    /// (more than 16 top-level items, an invalid name, a symbolic link at the top level).
    public static func summary(for urls: [URL], dragID: UUID = UUID()) throws -> FileDragSummary {
        guard (1...FileDragSummary.maximumItems).contains(urls.count) else { throw TransferError.tooLarge }
        var items: [FileDragItem] = []
        for url in urls {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                throw TransferError.unsafeFile
            }
            let isDirectory = values.isDirectory == true
            // Never enumerate a directory on the edge-crossing path.
            let bytes = isDirectory ? UInt64(0) : UInt64(values.fileSize ?? 0)
            items.append(try FileDragItem(name: url.lastPathComponent.precomposedStringWithCanonicalMapping, byteCount: bytes, isDirectory: isDirectory))
        }
        return try FileDragSummary(dragID: dragID, items: items)
    }
}

/// Private staging for verified URLs and file promise writes.
public enum FileDragStaging {
    public static func makeStagingDirectory(root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let directory = root.appendingPathComponent("DeskFuse-Drag", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// A chat client can start reading asynchronously after returning from Drop.
    /// Match the local shelf's two-minute upload grace period.
    public static func retainForDrop(_ staging: URL) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120) { remove(staging) }
    }

    /// Keep a staged item in place if an app also requested its URL.
    public static func deliver(name: String, from staging: URL, to destination: URL, preserveSource: Bool = false) throws {
        let source = staging.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path) else { throw CocoaError(.fileNoSuchFile) }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if preserveSource { try manager.copyItem(at: source, to: destination) }
        else { try manager.moveItem(at: source, to: destination) }
    }

    public static func remove(_ staging: URL) { try? FileManager.default.removeItem(at: staging) }
}
