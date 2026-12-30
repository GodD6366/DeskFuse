@testable import DeskFuseAppSupport
@testable import DeskFuseCore
import Foundation
import ImageIO
import Network
import Testing
import UniformTypeIdentifiers

private actor StubLanWebBackend: NativeLanWebBackend {
    var committedTexts: [String] = []
    var committedPhotos: [(filename: String, bytes: Int)] = []
    private let history: HistorySession?
    private let commitDelay: Duration?

    init(history: HistorySession? = nil, commitDelay: Duration? = nil) {
        self.history = history
        self.commitDelay = commitDelay
    }

    func state() async throws -> LanWebStatePayload {
        LanWebStatePayload(
            revision: "1:1",
            name: "Test Mac",
            lists: [LanWebNamedItem(id: "work", name: "工作")],
            devices: [LanWebNamedItem(id: "local", name: "这台 Mac")]
        )
    }

    func items(
        offset: Int,
        limit: Int,
        query: String?,
        listID: String?
    ) async throws -> LanWebItemsPayload {
        let sample = LanWebHistoryItem(
            id: "00000000-0000-0000-0000-000000000001",
            title: "Sample",
            preview: "Hello from Mac",
            source: "这台 Mac",
            copiedAtMs: 1_700_000_000_000,
            length: 14,
            hasImage: false,
            fileCount: 0,
            available: true,
            remote: false
        )
        return LanWebItemsPayload(items: [sample], total: 1, nextOffset: nil)
    }

    func itemDetail(id: String) async throws -> LanWebItemDetail? {
        LanWebItemDetail(
            id: id,
            text: "Hello from Mac",
            hasImage: false,
            fileCount: 0,
            files: [],
            available: true,
            imageURL: nil,
            downloadURL: "/api/items/\(id)/download"
        )
    }

    func itemImage(id: String, size: Int) async throws -> Data? { nil }

    func itemDownload(id: String) async throws -> (data: Data, contentType: String, filename: String)? {
        if let history, let itemID = UUID(uuidString: id) { return try await history.downloadPayload(for: itemID) }
        return (Data("Hello from Mac".utf8), "text/plain; charset=utf-8", "note.txt")
    }

    func commitText(_ text: String) async throws -> LanWebCommitResult {
        if let commitDelay { try await Task.sleep(for: commitDelay) }
        committedTexts.append(text)
        return LanWebCommitResult(
            itemID: "text-\(committedTexts.count)",
            clipboardWritten: true,
            message: "文字已加入列表，并写入 Mac 剪贴板。"
        )
    }

    func commitPhoto(_ data: Data, filename: String) async throws -> LanWebCommitResult {
        committedPhotos.append((filename: filename, bytes: data.count))
        let itemID: String
        if let history {
            itemID = try await history.insertImage(data, title: filename).uuidString
        } else {
            itemID = "photo-\(committedPhotos.count)"
        }
        return LanWebCommitResult(
            itemID: itemID,
            clipboardWritten: true,
            message: "照片已加入列表，并写入 Mac 剪贴板。"
        )
    }
}

private final class LanWebNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@Suite("Restored clipboard masonry, shortcut recorder, and LAN web sharing")
struct RestoredFeaturesTests {
    @Test func phoneSharingOnlyAcceptsLocalIPv4AndNeverAdvertisesLoopback() throws {
        for ip in ["10.0.0.1", "172.16.1.2", "172.31.255.254", "192.168.2.3"] {
            let address = try #require(IPv4Address(ip))
            #expect(LanWebNetworkDiscovery.allows(address))
            #expect(LanWebNetworkDiscovery.allows(address, advertised: true))
        }
        for ip in ["0.0.0.0", "172.15.1.2", "172.32.0.1", "169.254.2.1", "203.0.113.10"] {
            let address = try #require(IPv4Address(ip))
            #expect(!LanWebNetworkDiscovery.allows(address))
            #expect(!LanWebNetworkDiscovery.allows(address, advertised: true))
        }
        #expect(LanWebNetworkDiscovery.allows(.loopback))
        #expect(!LanWebNetworkDiscovery.allows(.loopback, advertised: true))
    }

    @Test func singleImageFileCardsShowThumbnails() {
        func file(_ preview: String) -> HistoryEntry {
            HistoryEntry(id: UUID(), preview: preview, title: "", favorite: false, offlineFavorite: false,
                         availability: .local, lastUsedMilliseconds: 0, formats: [FinderHistoryReference.format], recognizedPreview: nil)
        }
        #expect(HistoryMasonryLayout.isImageFile(file("Snapzy_2026-12-08_23-30-42_006.png")))
        #expect(HistoryMasonryLayout.isImageFile(file("photo.HEIC")))
        #expect(!HistoryMasonryLayout.isImageFile(file("report.pdf")))
        #expect(!HistoryMasonryLayout.isImageFile(file("a.png、b.png")))
        #expect(!HistoryMasonryLayout.isImageFile(file("README")))
    }

    @Test func masonryClassifiesKindsAndBalancesShortestColumn() {
        let nowMs: Int64 = 1_750_000_000_000
        let image = HistoryEntry(
            id: UUID(),
            preview: "",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: nowMs,
            formats: ["public.png"],
            recognizedPreview: nil
        )
        let link = HistoryEntry(
            id: UUID(),
            preview: "https://deskfuse.godd.cc/docs/install",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: nowMs - 120_000,
            formats: ["public.utf8-plain-text"],
            recognizedPreview: nil
        )
        let code = HistoryEntry(
            id: UUID(),
            preview: "func send(_ data: Data) async throws {\n    try await socket.write(data)\n}",
            title: "",
            favorite: false,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: nowMs - 3_600_000,
            formats: ["public.utf8-plain-text"],
            recognizedPreview: nil
        )
        let plain = HistoryEntry(
            id: UUID(),
            preview: "买牛奶和咖啡豆",
            title: "购物清单",
            favorite: true,
            offlineFavorite: false,
            availability: .local,
            lastUsedMilliseconds: nowMs - 90_000_000,
            formats: ["public.utf8-plain-text"],
            recognizedPreview: nil
        )

        #expect(HistoryCardKind.classify(image) == .image)
        #expect(HistoryCardKind.classify(link) == .link)
        #expect(HistoryCardKind.linkParts(in: link.preview)?.host == "deskfuse.godd.cc")
        #expect(HistoryCardKind.linkParts(in: link.preview)?.path == "/docs/install")
        #expect(HistoryCardKind.classify(code) == .code)
        #expect(HistoryCardKind.classify(plain) == .text)

        let columns = HistoryMasonryLayout.columns(for: [image, link, code, plain], columnCount: 2)
        #expect(columns.count == 2)
        // Image (156) goes to col 0, then link (92) goes to col 1, then code (110) goes to col 1 or col 0 based on running sum.
        #expect(columns[0].first?.id == image.id)
        #expect(columns[1].first?.id == link.id)
        #expect(columns[0].count + columns[1].count == 4)

        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        #expect(HistoryMasonryLayout.relativeChineseTime(milliseconds: nowMs - 20_000, now: now) == "刚刚")
        #expect(HistoryMasonryLayout.relativeChineseTime(milliseconds: nowMs - 120_000, now: now) == "2 分钟前")
        #expect(HistoryMasonryLayout.relativeChineseTime(milliseconds: nowMs - 3_600_000, now: now) == "1 小时前")
        #expect(HistoryMasonryLayout.relativeChineseTime(milliseconds: nowMs - 90_000_000, now: now) == "昨天")
    }

    @Test func shortcutRecorderValidationRejectsConflictsAndFormatsKeycaps() throws {
        // Missing primary modifier (bare key or shift-only) must be rejected.
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x09, modifiers: []) != nil)
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x09, modifiers: [.shift]) != nil)
        // System copy/paste and emergency reclaim must be rejected.
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x08, modifiers: [.command]) != nil)
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x09, modifiers: [.command]) != nil)
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x35, modifiers: [.control, .option, .command]) != nil)

        // Valid chords pass conflict checks and render expected keycaps.
        #expect(WorkflowHotKey.recordedConflictReason(keyCode: 0x09, modifiers: [.control, .option]) == nil)
        let hotKey = try WorkflowHotKey(keyCode: 0x09, modifiers: [.control, .option])
        #expect(hotKey.keycapTokens == ["⌃", "⌥", "V"])
    }

    @Test func lanWebServerServesAssetsAndCommitsTextAndPhotoIdempotently() async throws {
        let assetsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-lanweb-assets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: assetsDir) }
        try Data("<!doctype html><title>DeskFuse</title>".utf8).write(to: assetsDir.appendingPathComponent("index.html"))

        let backend = StubLanWebBackend()
        let server = NativeLanWebServer(backend: backend, assetsDirectory: assetsDir)
        let snapshot = try await server.start(port: 0)
        defer { Task { await server.stop() } }

        let port = try #require(snapshot.port)
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        try await openLanWebEntry(snapshot, base: base, session: session)

        // 1. Static asset GET /
        let (indexData, indexResp) = try await session.data(from: base)
        #expect((indexResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((indexResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(String(decoding: indexData, as: UTF8.self).contains("<title>DeskFuse</title>"))

        // 2. GET /api/state & /api/items
        let (stateData, stateResp) = try await session.data(from: base.appendingPathComponent("api/state"))
        #expect((stateResp as? HTTPURLResponse)?.statusCode == 200)
        let decodedState = try JSONDecoder().decode(LanWebStatePayload.self, from: stateData)
        #expect(decodedState.name == "Test Mac")
        #expect(decodedState.lists.count == 1)
        var crossSite = URLRequest(url: base.appendingPathComponent("api/state"))
        crossSite.setValue("http://other.invalid", forHTTPHeaderField: "Origin")
        let (_, refused) = try await session.data(for: crossSite)
        #expect((refused as? HTTPURLResponse)?.statusCode == 403)
        #expect((refused as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")

        // 3. POST /api/text (idempotent on identical request_id)
        var textReq = URLRequest(url: base.appendingPathComponent("api/text"))
        textReq.httpMethod = "POST"
        textReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        textReq.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        textReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": "手机发来的验证码 9283",
            "request_id": "req-text-1",
        ])
        let (_, textResp1) = try await session.data(for: textReq)
        let (_, textResp2) = try await session.data(for: textReq)
        #expect((textResp1 as? HTTPURLResponse)?.statusCode == 200)
        #expect((textResp2 as? HTTPURLResponse)?.statusCode == 200)
        let texts = await backend.committedTexts
        #expect(texts == ["手机发来的验证码 9283"])

        // 4. POST /api/photos multipart upload (idempotent on identical request_id)
        let boundary = "----DeskFuseBoundary7MA4YWxkTrZu0gW"
        let fakePng = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        var multipart = Data()
        multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"request_id\"\r\n\r\nreq-photo-1\r\n".utf8))
        multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"IMG_001.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
        multipart.append(fakePng)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var photoReq = URLRequest(url: base.appendingPathComponent("api/photos"))
        photoReq.httpMethod = "POST"
        photoReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        photoReq.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        photoReq.httpBody = multipart

        let (_, photoResp1) = try await session.data(for: photoReq)
        let (_, photoResp2) = try await session.data(for: photoReq)
        #expect((photoResp1 as? HTTPURLResponse)?.statusCode == 200)
        #expect((photoResp2 as? HTTPURLResponse)?.statusCode == 200)
        let photos = await backend.committedPhotos
        #expect(photos.count == 1)
        #expect(photos.first?.filename == "IMG_001.png")
        #expect(photos.first?.bytes == fakePng.count)

        // 5. GET /api/tasks reflects both completed uploads
        let (tasksData, tasksResp) = try await session.data(from: base.appendingPathComponent("api/tasks"))
        #expect((tasksResp as? HTTPURLResponse)?.statusCode == 200)
        let tasksJSON = try JSONSerialization.jsonObject(with: tasksData) as? [String: Any]
        let taskList = tasksJSON?["tasks"] as? [[String: Any]] ?? []
        #expect(taskList.count == 2)
        #expect(taskList.allSatisfy { ($0["state"] as? String) == "done" })

        await server.stop()
    }

    @Test func lanWebRejectsWrongHostAndCrossSiteSources() throws {
        let assigned = ["127.0.0.1", "192.168.1.8"]
        let host = "192.168.1.8:8080"
        let origin = "http://\(host)"
        let rejected = [
            ["host": "other.invalid:8080"],
            ["host": "192.168.1.8:8081"],
            ["host": "192.168.1.200:8080"],
            ["host": host, "origin": "http://other.invalid"],
            ["host": host, "origin": "null"],
            ["host": host, "origin": origin, "referer": "http://other.invalid/page"],
            ["host": host, "sec-fetch-site": "cross-site"],
        ]
        for headers in rejected {
            #expect(throws: (any Error).self, "\(headers)") {
                try NativeLanWebServer.validateSource(headers, method: "GET", port: 8080, assignedIPv4: assigned)
            }
            #expect(throws: (any Error).self, "\(headers)") {
                try NativeLanWebServer.validateSource(headers, method: "POST", port: 8080, assignedIPv4: assigned)
            }
        }
        #expect(throws: (any Error).self) {
            try NativeLanWebServer.validateSource(["host": host], method: "POST", port: 8080, assignedIPv4: assigned)
        }
        try NativeLanWebServer.validateSource(["host": host, "origin": origin, "referer": "\(origin)/"],
                                              method: "POST", port: 8080, assignedIPv4: assigned)
        try NativeLanWebServer.validateSource(["host": host, "referer": "\(origin)/"],
                                              method: "POST", port: 8080, assignedIPv4: assigned)
        try NativeLanWebServer.validateSource(["host": host], method: "GET", port: 8080, assignedIPv4: assigned)
        try NativeLanWebServer.validateSource(["host": "192.168.1.8", "origin": "http://192.168.1.8"],
                                              method: "POST", port: 80, assignedIPv4: assigned)
    }

    @Test func lanWebCoalescesConcurrentRetriesAndRejectsConflictingContent() async throws {
        let backend = StubLanWebBackend(commitDelay: .milliseconds(500))
        let server = NativeLanWebServer(backend: backend, assetsDirectory: nil)
        let snapshot = try await server.start()
        defer { Task { await server.stop() } }
        let port = try #require(snapshot.port)
        let origin = "http://127.0.0.1:\(port)"
        let base = try #require(URL(string: origin))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        try await openLanWebEntry(snapshot, base: base, session: session)
        let url = try #require(URL(string: "\(origin)/api/text"))
        let original = try lanWebTextRequest(url: url, id: "concurrent", text: "同一条文字", origin: origin)

        async let first = session.data(for: original)
        async let second = session.data(for: original)
        let ((firstData, firstResponse), (secondData, secondResponse)) = try await (first, second)
        #expect((firstResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect((secondResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(firstData == secondData)

        let conflicting = try lanWebTextRequest(url: url, id: "concurrent", text: "不同文字", origin: origin)
        let (_, conflictResponse) = try await session.data(for: conflicting)
        #expect((conflictResponse as? HTTPURLResponse)?.statusCode == 409)
        #expect(await backend.committedTexts == ["同一条文字"])
        await server.stop()
    }

    @Test func lanWebStoresAndDownloadsOriginalJPEG() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-lanweb-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try makeLanWebHistory(directory: directory)
        defer { Task { try? await history.close() } }
        let server = NativeLanWebServer(backend: StubLanWebBackend(history: history), assetsDirectory: nil)
        let snapshot = try await server.start()
        defer { Task { await server.stop() } }
        let port = try #require(snapshot.port)
        let origin = "http://127.0.0.1:\(port)"
        let base = try #require(URL(string: origin))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        try await openLanWebEntry(snapshot, base: base, session: session)
        let url = try #require(URL(string: "\(origin)/api/photos"))
        let jpeg = try makeJPEG()
        let request = lanWebPhotoRequest(url: url, origin: origin, id: "real-photo", bytes: jpeg)
        let (receipt, uploadResponse) = try await session.data(for: request)
        try #require((uploadResponse as? HTTPURLResponse)?.statusCode == 200, "\(String(decoding: receipt, as: UTF8.self))")
        let decoded = try JSONSerialization.jsonObject(with: receipt) as? [String: Any]
        let receiptID = try #require(decoded?["item_id"] as? String)
        let itemID = try #require(UUID(uuidString: receiptID))
        try await expectOriginalJPEG(jpeg, id: itemID, in: history)

        let downloadURL = try #require(URL(string: "\(origin)/api/items/\(itemID.uuidString)/download"))
        let (downloaded, downloadResponse) = try await session.data(from: downloadURL)
        #expect((downloadResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect((downloadResponse as? HTTPURLResponse)?.mimeType == "image/jpeg")
        #expect(downloaded == jpeg)

        let invalidRequest = lanWebPhotoRequest(url: url, origin: origin, id: "invalid-photo", bytes: Data("not an image".utf8))
        let (_, invalidResponse) = try await session.data(for: invalidRequest)
        #expect((invalidResponse as? HTTPURLResponse)?.statusCode == 400)
        #expect(try await history.rows(query: "", favorites: false).count == 1)
        await server.stop()
        try await history.close()
    }

    @Test func lanWebAccessRequiresTokenAndRevokesSessionsOnRotation() throws {
        let host = "127.0.0.1:8080"
        let original = try LanWebAccess()
        let entry = original.entryURL(for: "http://\(host)")
        let token = try #require(URLComponents(string: entry)?.queryItems?.first?.value)
        #expect(token.utf8.count == 32)
        let withoutToken = try original.authorize(method: "GET", path: "/", token: nil, cookie: nil, host: host)
        let wrongToken = try original.authorize(method: "GET", path: "/", token: String(repeating: "z", count: 32), cookie: nil, host: host)
        let tokenAtAPI = try original.authorize(method: "GET", path: "/api/state", token: token, cookie: nil, host: host)
        #expect(withoutToken == .unauthorized)
        #expect(wrongToken == .unauthorized)
        #expect(tokenAtAPI == .unauthorized)

        guard case .exchange(let setCookie) = try original.authorize(method: "GET", path: "/", token: token, cookie: nil, host: host) else {
            Issue.record("Valid entry token must produce a session cookie")
            return
        }
        let validFlags = setCookie.hasSuffix("; Path=/; HttpOnly; SameSite=Strict")
        #expect(validFlags)
        let cookie = String(setCookie.prefix { $0 != ";" })
        let authorized = try original.authorize(method: "GET", path: "/api/state", token: nil, cookie: cookie, host: host)
        let otherPort = try original.authorize(method: "GET", path: "/api/state", token: nil, cookie: cookie, host: "127.0.0.1:8081")
        #expect(authorized == .authorized)
        #expect(otherPort == .unauthorized)

        let rotated = try LanWebAccess()
        let oldSession = try rotated.authorize(method: "GET", path: "/api/state", token: nil, cookie: cookie, host: host)
        let oldToken = try rotated.authorize(method: "GET", path: "/", token: token, cookie: nil, host: host)
        #expect(oldSession == .unauthorized)
        let tokenRevoked = oldToken == .unauthorized
        #expect(tokenRevoked)
    }

    @Test func lanWebExchangeRedirectsAndRevokesHTTPSessions() async throws {
        let server = NativeLanWebServer(backend: StubLanWebBackend(), assetsDirectory: nil)
        let snapshot = try await server.start()
        defer { Task { await server.stop() } }
        let port = try #require(snapshot.port)
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let session = URLSession(configuration: .ephemeral, delegate: LanWebNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let api = base.appendingPathComponent("api/state")
        for url in [base, api, base.appendingPathComponent("app.js")] {
            let (message, response) = try await session.data(from: url)
            #expect((response as? HTTPURLResponse)?.statusCode == 401)
            #expect(String(decoding: message, as: UTF8.self).contains("请重新扫码"))
        }
        let wrong = try #require(URL(string: "\(base.absoluteString)/?t=wrong"))
        let (_, denied) = try await session.data(from: wrong)
        #expect((denied as? HTTPURLResponse)?.statusCode == 401)
        let entry = try lanWebEntryURL(snapshot, base: base)
        let (_, exchanged) = try await session.data(from: entry)
        let redirect = try #require(exchanged as? HTTPURLResponse)
        #expect(redirect.statusCode == 303)
        #expect(redirect.value(forHTTPHeaderField: "Location") == "/")
        #expect(redirect.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
        let flagsPresent = redirect.value(forHTTPHeaderField: "Set-Cookie")?.hasSuffix("; Path=/; HttpOnly; SameSite=Strict") == true
        #expect(flagsPresent)
        let (_, connected) = try await session.data(from: api)
        #expect((connected as? HTTPURLResponse)?.statusCode == 200)

        let replacement = try await server.regenerateAccess()
        let (_, expired) = try await session.data(from: api)
        #expect((expired as? HTTPURLResponse)?.statusCode == 401)
        let (_, revoked) = try await session.data(from: entry)
        #expect((revoked as? HTTPURLResponse)?.statusCode == 401)
        let (_, exchangedAgain) = try await session.data(from: lanWebEntryURL(replacement, base: base))
        #expect((exchangedAgain as? HTTPURLResponse)?.statusCode == 303)
        let (_, restored) = try await session.data(from: api)
        #expect((restored as? HTTPURLResponse)?.statusCode == 200)
        await server.stop()
    }

    private func lanWebEntryURL(_ snapshot: NativeLanWebServer.Snapshot, base: URL) throws -> URL {
        let entry = try #require(snapshot.entryURL(for: base.absoluteString))
        return try #require(URL(string: entry))
    }

    private func openLanWebEntry(_ snapshot: NativeLanWebServer.Snapshot, base: URL, session: URLSession) async throws {
        let (_, response) = try await session.data(from: lanWebEntryURL(snapshot, base: base))
        let cleanURL = response.url?.path == "/" && response.url?.query == nil
        try #require(cleanURL)
    }

    @Test func lanWebPhotoHistoryPreservesOriginalAndRejectsInvalidImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-lanweb-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try makeLanWebHistory(directory: directory)
        defer { Task { try? await history.close() } }
        let jpeg = try makeJPEG()
        let item = try await history.insertImage(jpeg, title: "misnamed.png")
        try await expectOriginalJPEG(jpeg, id: item, in: history)

        let invalid = await #expect(throws: (any Error).self) {
            try await history.insertImage(Data("not an image".utf8))
        }
        #expect(invalid?.localizedDescription.contains("无法读取") == true)
        let dimensionsMarker = try #require(jpeg.range(of: Data([0xff, 0xc0])) ?? jpeg.range(of: Data([0xff, 0xc2])))
        var oversized = jpeg
        let dimensionsOffset = dimensionsMarker.upperBound + 3
        oversized.replaceSubrange(dimensionsOffset..<(dimensionsOffset + 4), with: [0x20, 0x00, 0x20, 0x00])
        let rejected = await #expect(throws: (any Error).self) {
            try await history.insertImage(oversized)
        }
        #expect(rejected?.localizedDescription.contains("照片像素过大") == true)
        #expect(try await history.rows(query: "", favorites: false).count == 1)
        try await history.close()
    }

    @Test func lanWebMultipartPreservesPayloadAndRequiresAClosingBoundary() throws {
        let bytes = Data("untouched--DeskFuse\r\n--DeskFuse-extra\r\n\u{00}binary\r\n".utf8)
        let boundary = "DeskFuse"
        let prefix = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"image.jpeg\"\r\n\r\n".utf8)
        let ends = Data("\r\n--\(boundary)--\r\n".utf8)
        let body = prefix + bytes + ends
        let part = try #require(NativeLanWebServer.parseMultipart(body: body, boundary: boundary).first)
        #expect(part.data == bytes)
        #expect(NativeLanWebServer.parseMultipart(body: prefix + bytes, boundary: boundary).isEmpty)
    }

    @Test func lanWebMultipartPreservesQuotedFilenameContainingSemicolons() throws {
        let body = Data(("--sample\r\nContent-Disposition: form-data; name = \"photo\"; " +
            "filename=\"notes; revision \\\"2\\\".jpg\"\r\n\r\nimage\r\n--sample--\r\n").utf8)
        let part = try #require(NativeLanWebServer.parseMultipart(body: body, boundary: "sample").first)
        #expect(part.name == "photo")
        #expect(part.filename == "notes; revision \"2\".jpg")
        #expect(part.data == Data("image".utf8))
    }

    @Test func lanWebAttachmentHeadersStripControlCharacters() {
        let headers = Dictionary(uniqueKeysWithValues: NativeLanWebServer.attachmentHeaders(
            filename: "memo\r\n\u{0}\u{7F}.txt", contentType: "text/plain\r\n\u{1}\t"
        ))
        #expect(headers["Content-Type"] == "text/plain")
        #expect(headers["Content-Disposition"] == "attachment; filename=\"memo.txt\"")
    }

    @Test func lanWebRejectsFifthConcurrentUpload() throws {
        try NativeLanWebServer.validateUploadReservation(contentLength: 1, reservations: [1, 1, 1])
        let error = #expect(throws: NativeLanWebServer.HTTPRejectError.self) {
            try NativeLanWebServer.validateUploadReservation(contentLength: 1, reservations: [1, 1, 1, 1])
        }
        #expect(error?.status == 503)
    }

    @Test func lanWebRejectsAggregateUploadBytesAboveLimit() throws {
        let maximumPhotoBody = 64 * 1024 * 1024 + 64 * 1024
        try NativeLanWebServer.validateUploadReservation(contentLength: 1, reservations: [maximumPhotoBody, maximumPhotoBody - 1])
        let error = #expect(throws: NativeLanWebServer.HTTPRejectError.self) {
            try NativeLanWebServer.validateUploadReservation(contentLength: 1, reservations: [maximumPhotoBody, maximumPhotoBody])
        }
        #expect(error?.status == 503)
    }

    private func makeLanWebHistory(directory: URL) throws -> HistorySession {
        let store = try ClipboardHistoryStore(directory: directory)
        let source = try DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
        let unusedWorker = directory.appendingPathComponent("unused-worker")
        return HistorySession(store: store, source: source, workerExecutable: unusedWorker, clipboardWorkerExecutable: unusedWorker)
    }

    private func expectOriginalJPEG(_ jpeg: Data, id: UUID, in history: HistorySession) async throws {
        let stored = try await history.publication(id)
        #expect(stored.bytes[UTType.jpeg.identifier] == jpeg)
        let thumbnail = try #require(try await history.thumbnail(for: id))
        let thumbnailSource = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        #expect(CGImageSourceGetType(thumbnailSource) as String? == UTType.png.identifier)
        let download = try await history.downloadPayload(for: id)
        #expect(download.data == jpeg)
        #expect(download.contentType == "image/jpeg")
    }

    private func makeJPEG() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func lanWebTextRequest(url: URL, id: String, text: String, origin: String? = nil) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["text": text, "request_id": id])
        return request
    }

    private func lanWebPhotoRequest(url: URL, origin: String, id: String, bytes: Data) -> URLRequest {
        let boundary = "----DeskFuseOriginalPhotoTest"
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"request_id\"\r\n\r\n\(id)\r\n".utf8)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"misnamed.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
        body.append(bytes)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    @Test("NativePreferences feature switches, appearance mode, and Dock icon default, persist, and decode legacy JSON")
    func featureSwitchesAndDockPreferences() throws {
        var prefs = NativePreferences()
        #expect(prefs.hideDockIcon == false)
        #expect(prefs.appearance == .system)
        #expect(prefs.historyUnlimitedCapacity == true)
        #expect(prefs.clipboardSyncBufferUnlimited == true)
        #expect(prefs.disabledFeatures.isEmpty)
        for feature in NativeFeature.allCases {
            #expect(prefs.isFeatureEnabled(feature) == true)
        }

        prefs.hideDockIcon = true
        prefs.appearance = .dark
        prefs.historyUnlimitedCapacity = false
        prefs.clipboardSyncBufferUnlimited = false
        prefs.clipboardSyncBufferBytes = 512 * 1_048_576
        prefs.setFeature(.mouse, enabled: false)
        prefs.setFeature(.input, enabled: false)
        prefs.setFeature(.input, enabled: false) // idempotent, no duplicates
        #expect(prefs.isFeatureEnabled(.mouse) == false)
        #expect(prefs.isFeatureEnabled(.input) == false)
        #expect(prefs.isFeatureEnabled(.clipboard) == true)
        #expect(prefs.disabledFeatures == [.input, .mouse])

        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: encoded)
        #expect(decoded.hideDockIcon == true)
        #expect(decoded.appearance == .dark)
        #expect(decoded.historyUnlimitedCapacity == false)
        #expect(decoded.clipboardSyncBufferUnlimited == false)
        #expect(decoded.clipboardSyncBufferBytes == 512 * 1_048_576)
        #expect(decoded.disabledFeatures == [.input, .mouse])

        for mode in NativeAppearanceMode.allCases {
            prefs.appearance = mode
            let roundTripped = try JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(prefs))
            #expect(roundTripped.appearance == mode)
        }

        prefs.setFeature(.input, enabled: true)
        #expect(prefs.isFeatureEnabled(.input) == true)
        #expect(prefs.disabledFeatures == [.mouse])

        // Legacy JSON without hideDockIcon / appearance / disabledFeatures decodes cleanly with defaults.
        let legacyJSON = Data("""
        {
          "schema": 1,
          "automaticHistory": true,
          "historyEntries": 5000,
          "historyPayloadBytes": 1073741824,
          "transferPayloadBytes": 1073741824,
          "screenLayouts": {}
        }
        """.utf8)
        let fromLegacy = try JSONDecoder().decode(NativePreferences.self, from: legacyJSON)
        #expect(fromLegacy.hideDockIcon == false)
        #expect(fromLegacy.appearance == .system)
        #expect(fromLegacy.historyUnlimitedCapacity == true)
        #expect(fromLegacy.clipboardSyncBufferUnlimited == true)
        #expect(fromLegacy.disabledFeatures.isEmpty)

        // Duplicate entries in disabledFeatures are rejected by validated().
        var invalid = NativePreferences()
        invalid.disabledFeatures = [.files, .files]
        #expect(throws: Error.self) {
            _ = try invalid.validated()
        }
    }

    @Test("Audio component version check ignores rebuild/resign drift while catching content or tamper changes")
    func audioComponentVersionEvaluation() throws {
        let contentV1 = String(repeating: "a", count: 64)
        let contentV2 = String(repeating: "b", count: 64)
        let installedBroker = String(repeating: "1", count: 64)
        let resignedBroker = String(repeating: "2", count: 64)
        let installedDriver = String(repeating: "3", count: 64)
        let resignedDriver = String(repeating: "4", count: 64)
        let appReq = #"anchor apple generic and certificate leaf[subject.OU] = "UNZ234UP68" and identifier "com.deskfuse.app""#
        let coreReq = #"anchor apple and identifier "com.apple.audio.coreaudiod""#

        let installedMeta = NativeAudioBuildMetadata(
            brokerSHA256: installedBroker,
            driverSHA256: installedDriver,
            contentSHA256: contentV1,
            appRequirement: appReq,
            coreRequirement: coreReq
        )
        let resignedMeta = NativeAudioBuildMetadata(
            brokerSHA256: resignedBroker,
            driverSHA256: resignedDriver,
            contentSHA256: contentV1,
            appRequirement: appReq,
            coreRequirement: coreReq
        )

        // 1. Rebuilt/re-signed binaries with identical source content & requirements stay up to date.
        let resignedResult = NativeAudioComponentVersion.evaluate(
            installedBrokerSHA256: installedBroker,
            bundledBrokerSHA256: resignedBroker,
            installedPlistMatches: true,
            installedDriverBinarySHA256: installedDriver,
            bundledDriverBinarySHA256: resignedDriver,
            installedDriverInfoMatches: true,
            installedMetadata: installedMeta,
            bundledMetadata: resignedMeta,
            installedCodeSignaturesValid: true
        )
        #expect(resignedResult == .contentFingerprint)
        #expect(resignedResult.isUpToDate)

        // 2. Real source/config update (new content_sha256) triggers upgrade.
        let upgradedMeta = NativeAudioBuildMetadata(
            brokerSHA256: resignedBroker,
            driverSHA256: resignedDriver,
            contentSHA256: contentV2,
            appRequirement: appReq,
            coreRequirement: coreReq
        )
        let upgradedResult = NativeAudioComponentVersion.evaluate(
            installedBrokerSHA256: installedBroker,
            bundledBrokerSHA256: resignedBroker,
            installedPlistMatches: true,
            installedDriverBinarySHA256: installedDriver,
            bundledDriverBinarySHA256: resignedDriver,
            installedDriverInfoMatches: true,
            installedMetadata: installedMeta,
            bundledMetadata: upgradedMeta,
            installedCodeSignaturesValid: true
        )
        #expect(!upgradedResult.isUpToDate)

        // 3. Tampered installed binary (actual hash != installed.build.json hash) or invalid signature triggers upgrade.
        let tamperedBroker = NativeAudioComponentVersion.evaluate(
            installedBrokerSHA256: String(repeating: "9", count: 64),
            bundledBrokerSHA256: resignedBroker,
            installedPlistMatches: true,
            installedDriverBinarySHA256: installedDriver,
            bundledDriverBinarySHA256: resignedDriver,
            installedDriverInfoMatches: true,
            installedMetadata: installedMeta,
            bundledMetadata: resignedMeta,
            installedCodeSignaturesValid: true
        )
        #expect(!tamperedBroker.isUpToDate)

        let invalidSig = NativeAudioComponentVersion.evaluate(
            installedBrokerSHA256: installedBroker,
            bundledBrokerSHA256: resignedBroker,
            installedPlistMatches: true,
            installedDriverBinarySHA256: installedDriver,
            bundledDriverBinarySHA256: resignedDriver,
            installedDriverInfoMatches: true,
            installedMetadata: installedMeta,
            bundledMetadata: resignedMeta,
            installedCodeSignaturesValid: false
        )
        #expect(!invalidSig.isUpToDate)

        // 4. Legacy install without installed.build.json falls back to exact byte check.
        let legacyDifferent = NativeAudioComponentVersion.evaluate(
            installedBrokerSHA256: installedBroker,
            bundledBrokerSHA256: resignedBroker,
            installedPlistMatches: true,
            installedDriverBinarySHA256: installedDriver,
            bundledDriverBinarySHA256: resignedDriver,
            installedDriverInfoMatches: true,
            installedMetadata: nil,
            bundledMetadata: resignedMeta,
            installedCodeSignaturesValid: true
        )
        #expect(!legacyDifferent.isUpToDate)
    }
}

@Suite("Manual drag order")
struct ManualOrderTests {
    @Test func savedOrderWinsAndNewItemsKeepTheirPlaceAtTheEnd() {
        #expect(ManualOrder.apply(["a", "b", "c", "d"], saved: ["c", "x", "a"]) { $0 } == ["c", "a", "b", "d"])
        #expect(ManualOrder.apply(["a", "b"], saved: []) { $0 } == ["a", "b"])
        #expect(ManualOrder.move("c", to: "a", in: ["a", "b", "c"]) == ["c", "a", "b"])
        #expect(ManualOrder.move("a", to: "c", in: ["a", "b", "c"]) == ["b", "c", "a"])
        #expect(ManualOrder.move("z", to: "a", in: ["a", "b"]) == ["a", "b"])
    }
}
