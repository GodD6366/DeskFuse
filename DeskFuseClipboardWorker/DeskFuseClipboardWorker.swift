import AppKit
import CryptoKit
import Darwin
import DeskFuseCore
import Foundation

private struct Failure: Error {
    let code: ClipboardCaptureWire.ErrorCode
}

/// One pasteboard, one request, then exit. The child receives no identity,
/// credential, network or history database access. Its only output channel is a
/// bounded JSON reply on stdout; payload bytes are handed over through files in
/// a private directory that the parent deletes after verified reads.
@main
private struct DeskFuseClipboardWorker {
    static func main() {
        var watchdog: (any DispatchSourceTimer)?
        var status: Int32 = 1
        do {
            // Bound the request read too; a parent stopped mid-write must not
            // leave this process waiting forever for the rest of its input.
            let bootstrap = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            bootstrap.schedule(deadline: .now() + .seconds(ClipboardCaptureWire.maximumDeadlineMilliseconds / 1000 + 5))
            bootstrap.setEventHandler { _exit(124) }
            bootstrap.resume()
            watchdog = bootstrap
            let request = try readRequest()
            bootstrap.cancel()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(request.deadlineMilliseconds + 2_000))
            // Orphan protection: if the parent died without killing us, a
            // provider call blocked in AppKit must not leave this process alive.
            timer.setEventHandler { _exit(124) }
            timer.resume()
            watchdog = timer
            do {
                let reply = try capture(request)
                try write(reply)
                status = 0
            } catch let failure as Failure {
                try? write(.failure(failure.code, mode: request.mode))
            } catch {
                try? write(.failure(.workerFailed, mode: request.mode))
            }
        } catch let failure as Failure {
            try? write(.failure(failure.code))
        } catch {
            try? write(.failure(.invalidRequest))
        }
        watchdog?.cancel()
        exit(status)
    }

    private static func readRequest() throws -> ClipboardCaptureWire.Request {
        let input = FileHandle.standardInput
        let header = try exact(4, from: input)
        let size = header.enumerated().reduce(0) { total, byte in total | Int(byte.element) << (byte.offset * 8) }
        guard size > 0, size <= ClipboardCaptureWire.maximumRequestBytes else { throw Failure(code: .invalidRequest) }
        let payload = try exact(size, from: input)
        guard try input.read(upToCount: 1)?.isEmpty != false else { throw Failure(code: .invalidRequest) }
        let request: ClipboardCaptureWire.Request
        do { request = try JSONDecoder().decode(ClipboardCaptureWire.Request.self, from: payload) }
        catch { throw Failure(code: .invalidRequest) }
        guard request.version == ClipboardCaptureWire.version,
              !request.pasteboardName.isEmpty,
              request.pasteboardName.utf8.count <= ClipboardCaptureWire.maximumPasteboardNameBytes,
              !request.pasteboardName.contains("\0"),
              request.maximumBytes > 0, request.maximumBytes <= MaterializedClipboard.maximumBytes,
              request.deadlineMilliseconds >= ClipboardCaptureWire.minimumDeadlineMilliseconds,
              request.deadlineMilliseconds <= ClipboardCaptureWire.maximumDeadlineMilliseconds,
              request.temporaryDirectory.hasPrefix("/"),
              request.temporaryDirectory.utf8.count <= ClipboardCaptureWire.maximumTemporaryPathBytes,
              request.expectedChangeCount.map({ $0 >= 0 }) ?? true,
              request.mode != .history || !request.allowOwnPublication,
              request.mode == .history || !request.allowSensitive else {
            throw Failure(code: .invalidRequest)
        }
        try validateDirectory(request.temporaryDirectory)
        return request
    }

    private static func capture(_ request: ClipboardCaptureWire.Request) throws -> ClipboardCaptureWire.Reply {
        let board = NSPasteboard(name: .init(request.pasteboardName))
        let generation = board.changeCount
        if let expected = request.expectedChangeCount, expected != generation {
            throw Failure(code: .changedDuringRead)
        }
        let types = Set((board.types ?? []).map(\.rawValue))
        switch request.mode {
        case .references:
            return try captureReferences(board, types: types, generation: generation, request: request)
        case .markers:
            return try captureMarkers(board, types: types, generation: generation, request: request)
        case .history, .workflow:
            return try captureContent(board, types: types, generation: generation, request: request)
        }
    }

    /// File URLs only. No text, image or file content is read, and referenced
    /// files are neither opened nor stat'ed. A file type that exists but
    /// cannot be decoded into a URL is an error, never an empty list.
    private static func captureReferences(
        _ board: NSPasteboard,
        types: Set<String>,
        generation: Int,
        request: ClipboardCaptureWire.Request
    ) throws -> ClipboardCaptureWire.Reply {
        var list: ClipboardCaptureWire.FileList?
        if !request.allowOwnPublication {
            guard !ClipboardCaptureWire.isSensitive(types: types) else { throw Failure(code: .sensitive) }
            guard !ClipboardCaptureWire.isUniversalClipboard(types: types) else { throw Failure(code: .universalClipboard) }
            guard !types.contains(ClipboardCaptureWire.originType), !types.contains(ClipboardCaptureWire.fileReferenceType) else {
                throw Failure(code: .ownPublication)
            }
        }
        if !types.isDisjoint(with: ClipboardCaptureWire.fileTypes) {
            guard let urls = try fileURLs(on: board), !urls.isEmpty else {
                throw Failure(code: .unsupported)
            }
            let filtered = request.allowOwnPublication || request.sourceAppID == "com.apple.finder"
                ? urls
                : urls.filter { !ClipboardCaptureWire.isTemporaryClipboardFile($0) }
            guard !filtered.isEmpty else {
                throw Failure(code: .universalClipboard)
            }
            list = try writeFileURLs(filtered, directory: request.temporaryDirectory)
        }
        guard board.changeCount == generation else { throw Failure(code: .changedDuringRead) }
        return .init(
            mode: .references,
            changeCount: generation,
            error: nil,
            formats: [],
            fileURLs: list,
            isOwnPublication: types.contains(ClipboardCaptureWire.originType)
        )
    }

    /// Reads only DeskFuse's own marker types. Content formats are not touched;
    /// a marker type that is advertised but returns nil fails closed.
    private static func captureMarkers(
        _ board: NSPasteboard,
        types: Set<String>,
        generation: Int,
        request: ClipboardCaptureWire.Request
    ) throws -> ClipboardCaptureWire.Reply {
        var markers: [ClipboardCaptureWire.Format] = []
        var total = 0
        for type in ClipboardCaptureWire.markerTypes where types.contains(type) {
            guard let bytes = board.data(forType: NSPasteboard.PasteboardType(type)) else {
                throw Failure(code: .ioFailed)
            }
            guard bytes.count <= ClipboardCaptureWire.maximumMarkerBytes,
                  bytes.count <= ClipboardCaptureWire.maximumMarkerTotalBytes - total else {
                throw Failure(code: .tooLarge)
            }
            total += bytes.count
            let name = "payload-\(markers.count).bin"
            try writePayload(bytes, name: name, directory: request.temporaryDirectory)
            markers.append(.init(type: type, byteCount: bytes.count,
                                 sha256: ClipboardCaptureWire.hex(Data(SHA256.hash(data: bytes))), file: name))
        }
        guard board.changeCount == generation else { throw Failure(code: .changedDuringRead) }
        return .init(
            mode: .markers,
            changeCount: generation,
            error: nil,
            formats: [],
            markers: markers,
            isOwnPublication: types.contains(ClipboardCaptureWire.originType)
        )
    }

    private static func captureContent(
        _ board: NSPasteboard,
        types: Set<String>,
        generation: Int,
        request: ClipboardCaptureWire.Request
    ) throws -> ClipboardCaptureWire.Reply {
        // Guards run before any provider read and before any payload file exists.
        let boardSensitive = ClipboardCaptureWire.isSensitive(types: types)
        if boardSensitive, !(request.mode == .history && request.allowSensitive) {
            throw Failure(code: .sensitive)
        }
        if !request.allowOwnPublication, ClipboardCaptureWire.isUniversalClipboard(types: types) {
            throw Failure(code: .universalClipboard)
        }
        let isOwnPublication = types.contains(ClipboardCaptureWire.originType)
        guard request.allowOwnPublication || !isOwnPublication else {
            throw Failure(code: .ownPublication)
        }
        guard let items = board.pasteboardItems, !items.isEmpty else { throw Failure(code: .empty) }
        let isSensitive = boardSensitive || items.contains { item in
            ClipboardCaptureWire.isSensitive(types: Set(item.types.map(\.rawValue)))
        }
        if isSensitive, !(request.mode == .history && request.allowSensitive) {
            throw Failure(code: .sensitive)
        }
        let effectiveMaxBytes = isSensitive
            ? min(request.maximumBytes, ClipboardWireMessage.maximumMainBlobBytes)
            : request.maximumBytes
        if request.mode == .workflow, !types.isDisjoint(with: ClipboardCaptureWire.fileTypes) {
            if let urls = try fileURLs(on: board), !urls.isEmpty,
               !urls.allSatisfy({ ClipboardCaptureWire.isTemporaryClipboardFile($0) }) {
                let list = try writeFileURLs(urls, directory: request.temporaryDirectory)
                let total = fileByteCount(urls)
                guard board.changeCount == generation else { throw Failure(code: .changedDuringRead) }
                return .init(
                    mode: request.mode,
                    changeCount: generation,
                    error: nil,
                    formats: [],
                    fileURLs: list,
                    fileByteCount: total,
                    isOwnPublication: isOwnPublication
                )
            } else if (try? fileURLs(on: board)) == nil {
                throw Failure(code: .unsupported)
            }
        }
        if request.mode != .workflow, types.contains(ClipboardCaptureWire.fileReferenceType) {
            throw Failure(code: .fileTransferRequired)
        }
        var strippedTemporaryFiles = false
        if request.mode == .history, !isSensitive {
            do {
                let resolvedFileURLs = types.isDisjoint(with: ClipboardCaptureWire.fileTypes)
                    ? []
                    : ((try? fileURLs(on: board)) ?? [])
                if let png = try ClipboardCaptureWire.stagedClipboardImage(
                    sourceAppID: request.sourceAppID,
                    items: items,
                    fileURLs: resolvedFileURLs,
                    maximum: effectiveMaxBytes
                ) {
                    let name = "payload-0.bin"
                    try writePayload(png, name: name, directory: request.temporaryDirectory)
                    guard board.changeCount == generation else { throw Failure(code: .changedDuringRead) }
                    return .init(changeCount: generation, error: nil, formats: [
                        .init(type: "public.png", byteCount: png.count, sha256: ClipboardCaptureWire.hex(Data(SHA256.hash(data: png))), file: name)
                    ])
                }
            } catch ClipboardCaptureError.multipleItems { throw Failure(code: .multipleItems) }
            catch ClipboardCaptureError.tooLarge { throw Failure(code: .tooLarge) }
        }
        if request.mode != .workflow, !isSensitive, !types.isDisjoint(with: ClipboardCaptureWire.fileTypes) {
            let urls = (try? fileURLs(on: board)) ?? []
            if request.sourceAppID == "com.apple.finder" || urls.isEmpty || !urls.allSatisfy({ ClipboardCaptureWire.isTemporaryClipboardFile($0) }) {
                if items.count > 1 || urls.count > 1 { throw Failure(code: .multipleItems) }
                throw Failure(code: .fileTransferRequired)
            }
            strippedTemporaryFiles = true
        }

        let supportedSet = Set(ClipboardCaptureWire.supportedTypes)
        let contentItems = items.filter { item in
            item.types.contains { supportedSet.contains($0.rawValue) }
        }
        if items.count > 1 {
            if contentItems.count > 1 { throw Failure(code: .multipleItems) }
            if contentItems.isEmpty {
                throw Failure(code: strippedTemporaryFiles ? .empty : .unsupported)
            }
        }
        let targetItem = contentItems.count == 1 ? contentItems[0] : items[0]
        let itemTypes = Set(targetItem.types.map(\.rawValue))

        var formats: [ClipboardCaptureWire.Format] = []
        var hasPNG = false
        var total = 0
        for type in ClipboardCaptureWire.supportedTypes where itemTypes.contains(type) {
            if type == "public.tiff", hasPNG {
                continue
            }
            // This call is the one that can block on another application's
            // data provider; the parent deadline and this process' watchdog
            // bound it without involving the main app.
            let nsType = NSPasteboard.PasteboardType(type)
            if let rawBytes = targetItem.data(forType: nsType) ?? board.data(forType: nsType) {
                let effectiveType: String
                let bytes: Data
                if type == "public.tiff", !hasPNG,
                   let png = ClipboardCaptureWire.canonicalPNGData(fromTIFF: rawBytes) {
                    effectiveType = "public.png"
                    bytes = png
                } else {
                    effectiveType = type
                    bytes = rawBytes
                }
                guard bytes.count <= effectiveMaxBytes - total else { throw Failure(code: .tooLarge) }
                total += bytes.count
                if effectiveType == "public.png", !bytes.isEmpty {
                    hasPNG = true
                }
                let name = "payload-\(formats.count).bin"
                try writePayload(bytes, name: name, directory: request.temporaryDirectory)
                formats.append(.init(type: effectiveType, byteCount: bytes.count,
                                     sha256: ClipboardCaptureWire.hex(Data(SHA256.hash(data: bytes))), file: name))
            }
        }
        guard board.changeCount == generation else { throw Failure(code: .changedDuringRead) }
        guard !formats.isEmpty else {
            throw Failure(code: strippedTemporaryFiles ? .empty : .unsupported)
        }
        return .init(
            mode: request.mode,
            changeCount: generation,
            error: nil,
            formats: formats,
            isOwnPublication: isOwnPublication,
            isSensitive: isSensitive
        )
    }

    private static func fileURLs(on board: NSPasteboard) throws -> [URL]? {
        guard let urls = board.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return nil
        }
        guard urls.count <= ClipboardCaptureWire.maximumFileURLEntries else {
            throw Failure(code: .tooLarge)
        }
        return urls
    }

    private static func writeFileURLs(
        _ urls: [URL],
        directory: String
    ) throws -> ClipboardCaptureWire.FileList {
        var values: [String] = []
        values.reserveCapacity(urls.count)
        var total = 0
        for url in urls {
            let value = url.absoluteString
            guard url.isFileURL, !value.contains("\0"),
                  value.utf8.count <= ClipboardCaptureWire.maximumFileURLBytes else {
                throw Failure(code: .unsupported)
            }
            total += value.utf8.count + 1
            guard total <= ClipboardCaptureWire.maximumFileURLListBytes else {
                throw Failure(code: .tooLarge)
            }
            values.append(value)
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(values)
        } catch {
            throw Failure(code: .ioFailed)
        }
        guard data.count <= ClipboardCaptureWire.maximumFileURLListBytes else {
            throw Failure(code: .tooLarge)
        }
        let name = ClipboardCaptureWire.fileListName
        try writePayload(data, name: name, directory: directory)
        return .init(
            count: values.count,
            byteCount: data.count,
            sha256: ClipboardCaptureWire.hex(Data(SHA256.hash(data: data))),
            file: name
        )
    }

    /// Metadata only: this walks resource values to preserve the existing
    /// descriptor byte budget. It never opens or reads a selected file.
    private static func fileByteCount(_ urls: [URL]) -> Int {
        var total = 0
        var entries = 0
        let limit = Int(WorkflowLimits.maximumFileTotalBytes)
        for url in urls {
            if entries >= WorkflowLimits.maximumFileEntries { break }
            entries += 1
            let values = try? url.resourceValues(forKeys: [
                .fileSizeKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
            ])
            guard values?.isSymbolicLink != true else { continue }
            if values?.isDirectory == true {
                let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey],
                    options: [.skipsPackageDescendants]
                )
                while let child = enumerator?.nextObject() as? URL,
                      entries < WorkflowLimits.maximumFileEntries {
                    entries += 1
                    let childValues = try? child.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                    guard childValues?.isSymbolicLink != true else { continue }
                    total += childValues?.fileSize ?? 0
                    if total >= limit { return limit }
                }
            } else {
                total += values?.fileSize ?? 0
            }
            if total >= limit { return limit }
        }
        return total
    }

    private static func validateDirectory(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0 else {
            throw Failure(code: .invalidRequest)
        }
    }

    private static func writePayload(_ bytes: Data, name: String, directory: String) throws {
        let descriptor = open(directory + "/" + name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure(code: .ioFailed) }
        var closed = false
        defer { if !closed { close(descriptor) } }
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure(code: .ioFailed)
                }
                guard written > 0 else { throw Failure(code: .ioFailed) }
                offset += written
            }
        }
        let closeResult = close(descriptor)
        closed = true
        guard closeResult == 0 else { throw Failure(code: .ioFailed) }
    }

    private static func write(_ reply: ClipboardCaptureWire.Reply) throws {
        let data = try JSONEncoder().encode(reply)
        guard data.count <= ClipboardCaptureWire.maximumReplyBytes else { throw Failure(code: .invalidRequest) }
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func exact(_ size: Int, from input: FileHandle) throws -> Data {
        var bytes = Data()
        while bytes.count < size {
            guard let part = try input.read(upToCount: min(8 * 1024, size - bytes.count)), !part.isEmpty else {
                throw Failure(code: .invalidRequest)
            }
            bytes.append(part)
        }
        return bytes
    }
}
