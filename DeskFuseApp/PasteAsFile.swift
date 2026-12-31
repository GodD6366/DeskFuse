import AppKit
import Darwin
import DeskFuseAppSupport
import DeskFuseCore
import UniformTypeIdentifiers

/// An explicit Finder action. Read the current pasteboard once, without
/// publishing a new clipboard item or interpreting plain text as a path.
enum PasteAsFile {
    private enum Content: Sendable {
        case files([URL])
        case bytes(Data, String)
    }

    @MainActor
    static func save(from board: NSPasteboard, generation: Int, into directory: URL) async throws -> Int {
        guard board.changeCount == generation else { throw AppActionError.clipboardChanged }
        let files = FileDragPasteboard.hasFileURLs(board) ? FileDragPasteboard.fileURLs(board) : []
        let content: Content
        if !files.isEmpty {
            content = .files(files)
        } else if let legacy = board.propertyList(forType: .init("NSFilenamesPboardType")) as? [String],
                  !legacy.isEmpty, legacy.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) {
            content = .files(legacy.map { URL(fileURLWithPath: $0) })
        } else if let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
                  !promises.isEmpty {
            guard board.changeCount == generation else { throw AppActionError.clipboardChanged }
            let staging = try FileDragStaging.makeStagingDirectory()
            defer { FileDragStaging.remove(staging) }
            let urls = try await receive(promises, into: staging)
            return try await write(.files(urls), into: directory)
        } else {
            guard let value = representation(from: board) else { return 0 }
            content = value
        }
        guard board.changeCount == generation else { throw AppActionError.clipboardChanged }
        return try await write(content, into: directory)
    }

    @MainActor
    private static func representation(from board: NSPasteboard) -> Content? {
        let types = board.types ?? []
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = date.string(from: Date())
        // Prefer an encoded original over the TIFF preview, including animated GIFs.
        for type in types {
            guard let ext = FinderClipboardFormats.imageExtension(type),
                  let data = board.data(forType: type), !data.isEmpty else { continue }
            return .bytes(data, "粘贴的图片 \(stamp).\(ext)")
        }
        if types.contains(where: { $0 == .tiff || $0.rawValue == "NSTIFFPboardType" || UTType($0.rawValue)?.conforms(to: .image) == true }),
           let data = NSImage(pasteboard: board)?.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
            return .bytes(png, "粘贴的图片 \(stamp).png")
        }
        let rich: [(NSPasteboard.PasteboardType, String)] = [
            (.rtf, "rtf"), (.init("NSRTFPboardType"), "rtf"), (.html, "html"), (.init("NSHTMLPboardType"), "html")
        ]
        for (type, ext) in rich {
            if types.contains(type), let data = board.data(forType: type), !data.isEmpty {
                return .bytes(data, "粘贴的富文本 \(stamp).\(ext)")
            }
        }
        let plain: [NSPasteboard.PasteboardType] = [.string, .init("public.utf16-plain-text"),
                                                     .init("public.utf16-external-plain-text"), .init("NSStringPboardType")]
        for type in plain + types.filter({ UTType($0.rawValue)?.conforms(to: .plainText) == true }) where types.contains(type) {
            guard let text = board.string(forType: type), !text.isEmpty else { continue }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            return .bytes(Data(normalized.utf8), "粘贴的文本 \(stamp).txt")
        }
        return nil
    }

    @MainActor
    private static func receive(_ promises: [NSFilePromiseReceiver], into staging: URL) async throws -> [URL] {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let (stream, writer) = AsyncThrowingStream<URL, any Error>.makeStream()
        var remaining = 0
        for promise in promises {
            promise.receivePromisedFiles(atDestination: staging, options: [:], operationQueue: queue) { @Sendable url, error in
                if let error { writer.finish(throwing: error) }
                else { writer.yield(url) }
            }
            remaining += max(1, promise.fileNames.count)
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            writer.finish(throwing: CocoaError(.fileReadUnknown))
        }
        defer {
            timeout.cancel()
            writer.finish()
            queue.cancelAllOperations()
            withExtendedLifetime(promises) {}
        }
        var urls: [URL] = []
        for try await url in stream {
            guard url.isFileURL, url.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                    staging.resolvingSymlinksInPath().path else { throw TransferError.unsafeFile }
            urls.append(url)
            if urls.count == remaining { return urls }
        }
        throw CancellationError()
    }

    /// Stage next to the destination so publication can use an exclusive
    /// rename even on external volumes. Never remove or replace a user's file.
    private static func write(_ content: Content, into directory: URL) async throws -> Int {
        let manager = FileManager.default
        let folder = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw TransferError.invalidPath
        }
        if case let .files(files) = content {
            for file in files {
                let source = file.standardizedFileURL.resolvingSymlinksInPath()
                guard file.isFileURL, source.path != "/", !file.lastPathComponent.isEmpty else { throw TransferError.invalidPath }
                if try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    var relationship = FileManager.URLRelationship.other
                    try manager.getRelationship(&relationship, ofDirectoryAt: source, toItemAt: folder)
                    guard relationship == .other else { throw TransferError.invalidPath }
                }
            }
        }
        let temp = folder.appendingPathComponent(".deskfuse-paste-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temp) }
        var staged: [(url: URL, name: String, directory: Bool)] = []
        switch content {
        case let .bytes(data, name):
            let url = temp.appendingPathComponent("data")
            try data.write(to: url, options: .withoutOverwriting)
            staged.append((url, name, false))
        case let .files(files):
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                let url = temp.appendingPathComponent(String(index))
                let isDirectory = try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                try manager.copyItem(at: file, to: url)
                staged.append((url, file.lastPathComponent, isDirectory))
            }
        }
        try Task.checkCancellation()
        for item in staged {
            let ext = item.directory ? "" : (item.name as NSString).pathExtension
            let stem = ext.isEmpty ? item.name : (item.name as NSString).deletingPathExtension
            var number = 1
            while true {
                let suffix = (number == 1 ? "" : " (\(number))") + (ext.isEmpty ? "" : ".\(ext)")
                var base = stem
                while !base.isEmpty, base.utf8.count + suffix.utf8.count > 255 { base.removeLast() }
                guard !base.isEmpty, base != ".", base != ".." else { throw TransferError.invalidPath }
                let target = folder.appendingPathComponent(base + suffix, isDirectory: item.directory)
                if renameatx_np(AT_FDCWD, item.url.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 { break }
                guard errno == EEXIST, number < 10_000 else { throw CocoaError(.fileWriteUnknown) }
                number += 1
            }
        }
        return staged.count
    }
}
