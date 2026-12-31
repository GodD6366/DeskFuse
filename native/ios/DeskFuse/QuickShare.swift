import Foundation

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
        let invalid = CharacterSet.controlCharacters.union(.illegalCharacters)
            .union(CharacterSet(charactersIn: "/\\:\""))
        let safeName = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        self.name = safeName.isEmpty || safeName.utf8.count > 240 ? "DeskFuse-file" : safeName
        self.data = data
    }

    static func read(_ url: URL) async throws -> Attachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let length = values.fileSize else { throw QuickShareError.invalidFile }
        guard (1...limit).contains(length) else { throw QuickShareError.fileSize }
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
    private let credential: String

    static func connect(_ link: MobileLink) async throws -> (QuickShare, SharedContent?) {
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
            let session = QuickShare(desktop: .mac, address: link.address, name: state.name,
                                     lists: state.lists, credential: String(pair))
            return (session, nil)
        case .windows:
            let session = QuickShare(desktop: .windows, address: link.address, name: "Windows",
                                     lists: [], credential: link.token)
            return (session, try await session.receiveWindows())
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
        let id = item.id.uuidString
        var request: URLRequest
        switch (desktop, item.content) {
        case (.mac, .text(let text)):
            guard text.utf8.count <= 1 << 20 else { throw QuickShareError.textSize }
            let json = try JSONEncoder().encode(["request_id": id, "text": text])
            guard json.count <= 1 << 20 else { throw QuickShareError.textSize }
            request = try makeRequest("/api/text")
            request.httpBody = json
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        case (.mac, .file(let photo)):
            let boundary = "DeskFuse-\(UUID().uuidString)"
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"request_id\"\r\n\r\n\(id)\r\n".utf8)
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"\(photo.name)\"\r\n".utf8)
            body.append(contentsOf: "Content-Type: application/octet-stream\r\n\r\n".utf8)
            body.append(photo.data)
            body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            request = try makeRequest("/api/photos")
            request.httpBody = body
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        case (.windows, .text(let text)):
            guard text.utf8.count <= 64 << 10 else { throw QuickShareError.textSize }
            request = try makeRequest("/text")
            request.httpBody = Data(text.utf8)
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        case (.windows, .file(let file)):
            request = try makeRequest("/file")
            request.httpBody = file.data
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let name = file.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
            request.setValue(name, forHTTPHeaderField: "X-Name")
        }
        request.httpMethod = "POST"
        request.setValue("http://\(address)", forHTTPHeaderField: "Origin")
        let result = try await LocalReply.load(request)
        switch desktop {
        case .windows:
            if result.response.statusCode == 409 { throw QuickShareError.windowsBusy }
            guard result.response.statusCode == 204 else { throw QuickShareError.failedUpload }
            return "已传到 Windows，等待在电脑上确认。"
        case .mac:
            let receipt = try result.decode(MacReceipt.self)
            guard receipt.taskID == item.id else { throw QuickShareError.failedUpload }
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
