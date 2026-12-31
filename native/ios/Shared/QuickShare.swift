import Foundation
import ImageIO
import UniformTypeIdentifiers

struct MacList: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct HistoryRow: Decodable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let preview: String
    let hasImage: Bool
    let copiedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, title, preview
        case hasImage = "has_image"
        case copiedAtMs = "copied_at_ms"
    }
}

struct HistoryPage: Decodable, Sendable {
    let items: [HistoryRow]
    let nextOffset: Int?

    enum CodingKeys: String, CodingKey {
        case items
        case nextOffset = "next_offset"
    }
}

struct Attachment: Sendable {
    static let limit = 64 << 20
    let name: String
    let data: Data

    init(name: String, data: Data) throws {
        guard !data.isEmpty, data.count <= Self.limit else { throw QuickShareError.fileSize }
        self.name = Self.safeName(name)
        self.data = data
    }

    static func safeName(_ name: String) -> String {
        let invalid = CharacterSet.controlCharacters.union(.illegalCharacters)
            .union(CharacterSet(charactersIn: "/\\:\""))
        let safeName = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return safeName.isEmpty || safeName.utf8.count > 240 ? "DeskFuse-file" : safeName
    }

    static func fileLength(_ url: URL) throws -> Int {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let length = values.fileSize else { throw QuickShareError.invalidFile }
        guard (1...limit).contains(length) else { throw QuickShareError.fileSize }
        return length
    }

    static func read(_ url: URL) async throws -> Attachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let length = try fileLength(url)
        try Task.checkCancellation()
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw QuickShareError.invalidFile }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: limit + 1), bytes.count == length else {
            throw QuickShareError.invalidFile
        }
        return try Attachment(name: url.lastPathComponent, data: bytes)
    }
}

enum SharedContent: Sendable {
    case text(String)
    case file(Attachment)
}

/// An explicit resend keeps the same identifier until the user changes the payload.
struct OutboxItem: Sendable {
    let id = UUID()
    let content: SharedContent
}

/// Desktop-specific grants are only used with fixed routes on the scanned origin.
struct QuickShare: Sendable {
    private struct MacState: Decodable {
        let name: String
        let lists: [MacList]
    }

    private struct MacReceipt: Decodable {
        let taskID: UUID
        let clipboardWritten: Bool

        enum CodingKeys: String, CodingKey {
            case taskID = "task_id"
            case clipboardWritten = "clipboard_written"
        }
    }

    let desktop: MobileLink.Desktop
    let address: String
    let name: String
    let lists: [MacList]
    let credential: String

    static func connect(_ link: MobileLink) async throws -> (QuickShare, SharedContent?) {
        let session = try await outgoing(link)
        if link.desktop == .windows { return (session, try await session.receiveWindows()) }
        return (session, nil)
    }

    /// Opening the Share Extension must never fetch a computer's outgoing files.
    static func outgoing(_ link: MobileLink) async throws -> QuickShare {
        switch link.desktop {
        case .mac:
            guard let entry = URL(string: "\(link.origin)/?t=\(link.token)") else { throw QuickShareError.invalidCode }
            let reply = try await LocalReply.load(URLRequest(url: entry))
            guard reply.response.statusCode == 303, reply.response.value(forHTTPHeaderField: "Location") == "/",
                  let header = reply.response.value(forHTTPHeaderField: "Set-Cookie"),
                  let pair = header.split(separator: ";").first, pair.hasPrefix("DeskFuseLanWebSession="),
                  pair.utf8.count < 256, pair.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw QuickShareError.unexpected
            }
            let temporary = QuickShare(desktop: .mac, address: link.address, name: "", lists: [], credential: String(pair))
            let state = try await temporary.get("/api/state").decode(MacState.self)
            return QuickShare(desktop: .mac, address: link.address, name: state.name,
                              lists: state.lists, credential: String(pair))
        case .windows:
            return QuickShare(desktop: .windows, address: link.address, name: "Windows",
                              lists: [], credential: link.token)
        }
    }

    func history(query: String, list: String?, offset: Int) async throws -> HistoryPage {
        guard desktop == .mac else { throw QuickShareError.unexpected }
        var items = [URLQueryItem(name: "limit", value: "30"), URLQueryItem(name: "offset", value: String(offset))]
        if !query.isEmpty { items.append(URLQueryItem(name: "query", value: query)) }
        if let list { items.append(URLQueryItem(name: "list_id", value: list)) }
        return try await get("/api/items", query: items).decode(HistoryPage.self)
    }

    func read(_ row: HistoryRow) async throws -> SharedContent {
        guard desktop == .mac else { throw QuickShareError.unexpected }
        let path = "/api/items/\(row.id.uuidString)"
        if row.hasImage {
            let reply = try await get("\(path)/download", limit: Attachment.limit)
            guard reply.response.statusCode == 200, reply.response.mimeType?.hasPrefix("image/") == true else {
                throw QuickShareError.unexpected
            }
            let file = try Attachment(name: reply.response.suggestedFilename ?? "DeskFuse-image", data: reply.data)
            return .file(file)
        }
        struct Detail: Decodable { let text: String? }
        let detail = try await get(path).decode(Detail.self)
        guard let text = detail.text else { throw QuickShareError.unexpected }
        return .text(text)
    }

    func receiveWindows() async throws -> SharedContent? {
        guard desktop == .windows else { throw QuickShareError.unexpected }
        let reply = try await get("/receive", limit: Attachment.limit)
        if reply.response.statusCode == 204 { return nil }
        guard reply.response.statusCode == 200 else { throw QuickShareError.unexpected }
        if let name = reply.response.value(forHTTPHeaderField: "X-Name") {
            return .file(try Attachment(name: name.removingPercentEncoding ?? name, data: reply.data))
        }
        guard reply.response.mimeType == "text/plain", let text = String(data: reply.data, encoding: .utf8) else {
            throw QuickShareError.unexpected
        }
        return .text(text)
    }

    func send(_ item: OutboxItem) async throws -> String {
        var request: URLRequest
        switch (desktop, item.content) {
        case (.mac, .text(let text)):
            guard text.utf8.count <= 1 << 20 else { throw QuickShareError.textSize }
            let json = try JSONEncoder().encode(["request_id": item.id.uuidString, "text": text])
            guard json.count <= 1 << 20 else { throw QuickShareError.textSize }
            request = try makeRequest("/api/text")
            request.httpBody = json
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        case (.mac, .file(let photo)):
            let form = try photoForm(name: photo.name, id: item.id)
            var body = form.prefix
            body.append(photo.data)
            body.append(form.suffix)
            request = form.request
            request.httpBody = body
        case (.windows, .text(let text)):
            guard text.utf8.count <= 64 << 10 else { throw QuickShareError.textSize }
            request = try makeRequest("/text")
            request.httpBody = Data(text.utf8)
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        case (.windows, .file(let file)):
            request = try windowsFileRequest(name: file.name)
            request.httpBody = file.data
        }
        return try await submit(request, id: item.id)
    }

    /// Upload the extension's private copy without materializing the attachment in memory.
    @concurrent func sendFile(at url: URL, name: String, id: UUID) async throws -> String {
        try Task.checkCancellation()
        let length = try Attachment.fileLength(url)
        let name = Attachment.safeName(name)
        switch desktop {
        case .windows:
            return try await submit(windowsFileRequest(name: name), id: id, upload: url)
        case .mac:
            try Self.validatePhoto(url)
            let form = try photoForm(name: name, id: id)
            let body = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: body) }
            do {
                try form.prefix.write(to: body, options: [.withoutOverwriting, .completeFileProtection])
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                let output = try FileHandle(forWritingTo: body)
                defer { try? output.close() }
                try output.seekToEnd()
                var remaining = length
                while remaining > 0 {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        guard let chunk = try input.read(upToCount: min(remaining, 128 << 10)), !chunk.isEmpty else {
                            throw QuickShareError.invalidFile
                        }
                        try output.write(contentsOf: chunk)
                        remaining -= chunk.count
                    }
                }
                if let extra = try input.read(upToCount: 1), !extra.isEmpty { throw QuickShareError.invalidFile }
                try output.write(contentsOf: form.suffix)
            } catch {
                try Task.checkCancellation()
                throw QuickShareError.invalidFile
            }
            return try await submit(form.request, id: id, upload: body)
        }
    }

    private static func validatePhoto(_ url: URL) throws {
        // Check the actual file, not a provider's extension. Match the Mac history importer limits.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let identifier = CGImageSourceGetType(source) as String?, UTType(identifier)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw QuickShareError.photoFormat }
        guard width <= 32_768, height <= 32_768, width <= 40_000_000 / height else {
            throw QuickShareError.photoDimensions
        }
    }

    private func photoForm(name: String, id: UUID) throws -> (request: URLRequest, prefix: Data, suffix: Data) {
        let boundary = "DeskFuse-\(UUID().uuidString)"
        var prefix = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"request_id\"\r\n\r\n\(id.uuidString)\r\n".utf8)
        prefix.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"\(name)\"\r\n".utf8)
        prefix.append(contentsOf: "Content-Type: application/octet-stream\r\n\r\n".utf8)
        var request = try makeRequest("/api/photos")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return (request, prefix, Data("\r\n--\(boundary)--\r\n".utf8))
    }

    private func windowsFileRequest(name: String) throws -> URLRequest {
        var request = try makeRequest("/file")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file", forHTTPHeaderField: "X-Name")
        return request
    }

    private func submit(_ request: URLRequest, id: UUID, upload: URL? = nil) async throws -> String {
        var request = request
        request.httpMethod = "POST"
        request.setValue("http://\(address)", forHTTPHeaderField: "Origin")
        let result = try await LocalReply.load(request, limit: 64 << 10, upload: upload)
        switch desktop {
        case .windows:
            if result.response.statusCode == 409 { throw QuickShareError.windowsBusy }
            guard result.response.statusCode == 204 else { throw QuickShareError.failedUpload }
            return "已传到 Windows，等待在电脑上确认。"
        case .mac:
            let receipt = try result.decode(MacReceipt.self)
            guard receipt.taskID == id else { throw QuickShareError.failedUpload }
            return receipt.clipboardWritten ? "已存入历史，并写入 Mac 剪贴板。" : "已存入历史，未覆盖 Mac 当前剪贴板。"
        }
    }

    private func get(_ path: String, query: [URLQueryItem] = [], limit: Int = 4 << 20) async throws -> LocalReply {
        try await LocalReply.load(makeRequest(path, query: query), limit: limit)
    }

    private func makeRequest(_ path: String, query: [URLQueryItem] = []) throws -> URLRequest {
        guard var parts = URLComponents(string: "http://\(address)") else { throw QuickShareError.invalidCode }
        parts.path = path
        if !query.isEmpty {
            parts.queryItems = query
            // The Mac service treats unescaped '+' as a form-encoded space.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw QuickShareError.invalidCode }
        var request = URLRequest(url: url)
        switch desktop {
        case .mac: request.setValue(credential, forHTTPHeaderField: "Cookie")
        case .windows: request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
