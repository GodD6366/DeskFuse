import CryptoKit
import Darwin
import DeskFuseCore
import Foundation
import Network
import Security

public struct LanWebNamedItem: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct LanWebHistoryItem: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let preview: String
    public let source: String
    public let copiedAtMs: Int64
    public let length: Int
    public let hasImage: Bool
    public let fileCount: Int
    public let available: Bool
    public let remote: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, preview, source
        case copiedAtMs = "copied_at_ms"
        case length
        case hasImage = "has_image"
        case fileCount = "file_count"
        case available, remote
    }

    public init(
        id: String,
        title: String,
        preview: String,
        source: String,
        copiedAtMs: Int64,
        length: Int,
        hasImage: Bool,
        fileCount: Int,
        available: Bool,
        remote: Bool
    ) {
        self.id = id
        self.title = title
        self.preview = preview
        self.source = source
        self.copiedAtMs = copiedAtMs
        self.length = length
        self.hasImage = hasImage
        self.fileCount = fileCount
        self.available = available
        self.remote = remote
    }
}

public struct LanWebItemFile: Codable, Equatable, Sendable {
    public let name: String
    public init(name: String) { self.name = name }
}

public struct LanWebItemDetail: Codable, Equatable, Sendable {
    public let id: String
    public let text: String?
    public let hasImage: Bool
    public let fileCount: Int
    public let files: [LanWebItemFile]
    public let available: Bool
    public let imageURL: String?
    public let downloadURL: String?

    enum CodingKeys: String, CodingKey {
        case id, text
        case hasImage = "has_image"
        case fileCount = "file_count"
        case files, available
        case imageURL = "image_url"
        case downloadURL = "download_url"
    }

    public init(
        id: String,
        text: String?,
        hasImage: Bool,
        fileCount: Int,
        files: [LanWebItemFile],
        available: Bool,
        imageURL: String?,
        downloadURL: String?
    ) {
        self.id = id
        self.text = text
        self.hasImage = hasImage
        self.fileCount = fileCount
        self.files = files
        self.available = available
        self.imageURL = imageURL
        self.downloadURL = downloadURL
    }
}

public struct LanWebStatePayload: Codable, Equatable, Sendable {
    public let revision: String
    public let name: String
    public let lists: [LanWebNamedItem]
    public let devices: [LanWebNamedItem]

    public init(revision: String, name: String, lists: [LanWebNamedItem], devices: [LanWebNamedItem]) {
        self.revision = revision
        self.name = name
        self.lists = lists
        self.devices = devices
    }
}

public struct LanWebItemsPayload: Codable, Equatable, Sendable {
    public let items: [LanWebHistoryItem]
    public let total: Int
    public let nextOffset: Int?

    enum CodingKeys: String, CodingKey {
        case items, total
        case nextOffset = "next_offset"
    }

    public init(items: [LanWebHistoryItem], total: Int, nextOffset: Int?) {
        self.items = items
        self.total = total
        self.nextOffset = nextOffset
    }
}

public struct LanWebCommitResult: Equatable, Sendable {
    public let itemID: String
    public let clipboardWritten: Bool
    public let message: String

    public init(itemID: String, clipboardWritten: Bool, message: String) {
        self.itemID = itemID
        self.clipboardWritten = clipboardWritten
        self.message = message
    }
}

public struct LanWebUploadTask: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var state: String
    public var receivedBytes: UInt64
    public var totalBytes: UInt64?
    public var clipboardWritten: Bool?
    public var message: String

    enum CodingKeys: String, CodingKey {
        case id, name, state
        case receivedBytes = "received_bytes"
        case totalBytes = "total_bytes"
        case clipboardWritten = "clipboard_written"
        case message
    }

    public var isActive: Bool {
        state == "receiving" || state == "queued" || state == "committing"
    }

    public var stateTitle: String {
        switch state {
        case "receiving": "正在接收"
        case "queued": "等待保存"
        case "committing": "正在保存"
        case "done": "已保存"
        case "error": "接收失败"
        case "cancelled": "已取消"
        default: "处理中"
        }
    }

    public init(
        id: String,
        name: String,
        state: String,
        receivedBytes: UInt64,
        totalBytes: UInt64?,
        clipboardWritten: Bool?,
        message: String
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.clipboardWritten = clipboardWritten
        self.message = message
    }
}

public protocol NativeLanWebBackend: Sendable {
    func state() async throws -> LanWebStatePayload
    func items(offset: Int, limit: Int, query: String?, listID: String?) async throws -> LanWebItemsPayload
    func itemDetail(id: String) async throws -> LanWebItemDetail?
    func itemImage(id: String, size: Int) async throws -> Data?
    func itemDownload(id: String) async throws -> (data: Data, contentType: String, filename: String)?
    func commitText(_ text: String) async throws -> LanWebCommitResult
    func commitPhoto(_ data: Data, filename: String) async throws -> LanWebCommitResult
}

public struct LanWebInterfaceAddress: Equatable, Sendable {
    public let interfaceName: String
    public let ipAddress: String

    public init(interfaceName: String, ipAddress: String) {
        self.interfaceName = interfaceName
        self.ipAddress = ipAddress
    }
}

public enum LanWebNetworkDiscovery {
    private static let excludedPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "ap", "anpi", "gif", "stf", "ipsec"]

    /// Enumerates active non-loopback IPv4 LAN addresses suitable for phones on the same Wi-Fi/Ethernet.
    public static func localIPv4Addresses() -> [LanWebInterfaceAddress] {
        ipv4Addresses(advertised: true)
    }

    fileprivate static func assignedIPv4Addresses() -> [LanWebInterfaceAddress] {
        ipv4Addresses(advertised: false)
    }

    static func allows(_ address: IPv4Address, advertised: Bool = false) -> Bool {
        let bytes = address.rawValue
        switch (bytes[0], bytes[1]) {
        case (10, _), (172, 16...31), (192, 168): return true
        case (127, _): return !advertised
        default: return false
        }
    }

    private static func ipv4Addresses(advertised: Bool) -> [LanWebInterfaceAddress] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let head = pointer else { return [] }
        defer { freeifaddrs(head) }

        var found: [LanWebInterfaceAddress] = []
        var seenIPs: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  let namePtr = current.pointee.ifa_name else {
                continue
            }
            let name = String(cString: namePtr)
            if advertised {
                let flags = Int32(current.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                      flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                      !excludedPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = host.withUnsafeBufferPointer { buffer -> String in
                buffer.baseAddress.map { String(cString: $0) } ?? ""
            }
            guard !ip.isEmpty, ip != "0.0.0.0", seenIPs.insert(ip).inserted else { continue }
            guard let address = IPv4Address(ip), allows(address, advertised: advertised) else { continue }
            found.append(LanWebInterfaceAddress(interfaceName: name, ipAddress: ip))
        }

        return found.sorted { lhs, rhs in
            priority(lhs) < priority(rhs)
        }
    }

    private static func priority(_ entry: LanWebInterfaceAddress) -> (Int, Int, String, String) {
        let ifaceRank: Int
        if entry.interfaceName == "en0" {
            ifaceRank = 0
        } else if entry.interfaceName.hasPrefix("en") {
            ifaceRank = 1
        } else {
            ifaceRank = 2
        }
        let ipRank: Int
        if entry.ipAddress.hasPrefix("192.168.") {
            ipRank = 0
        } else if entry.ipAddress.hasPrefix("10.") {
            ipRank = 1
        } else if isPrivate172(entry.ipAddress) {
            ipRank = 2
        } else {
            ipRank = 3
        }
        return (ifaceRank, ipRank, entry.interfaceName, entry.ipAddress)
    }

    private static func isPrivate172(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, parts[0] == "172", let second = Int(parts[1]) else { return false }
        return (16...31).contains(second)
    }
}

public enum NativeLanWebServerError: LocalizedError, Sendable {
    case failedToBind(String)
    case listenerClosed
    case randomUnavailable

    public var errorDescription: String? {
        switch self {
        case .failedToBind(let message): return "无法启动局域网网页服务：\(message)"
        case .listenerClosed: return "局域网网页服务已停止"
        case .randomUnavailable: return "无法生成扫码凭据，请重试。"
        }
    }
}

struct LanWebAccess: Sendable {
    static let cookieName = "DeskFuseLanWebSession"
    let generation = UUID()
    private let token: String
    private let sessionKey: SymmetricKey
    private let tokenProof: HMAC<SHA256>.MAC

    init() throws {
        token = try Self.randomBytes(16).map { String(format: "%02x", $0) }.joined()
        sessionKey = SymmetricKey(data: try Self.randomBytes(32))
        tokenProof = HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: sessionKey)
    }

    func entryURL(for address: String) -> String {
        "\(address)/?t=\(token)"
    }

    enum Authorization: Equatable {
        case authorized, unauthorized, exchange(cookie: String)
    }

    func authorize(method: String, path: String, token: String?, cookie: String?, host: String) throws -> Authorization {
        if let token {
            guard method == "GET", path == "/", let session = try exchange(token: token, host: host) else { return .unauthorized }
            return .exchange(cookie: "\(Self.cookieName)=\(session); Path=/; HttpOnly; SameSite=Strict")
        }
        return accepts(cookie: cookie, host: host) ? .authorized : .unauthorized
    }

    private func exchange(token candidate: String, host: String) throws -> String? {
        guard candidate.utf8.count == token.utf8.count,
              HMAC<SHA256>.isValidAuthenticationCode(tokenProof, authenticating: Data(candidate.utf8), using: sessionKey) else {
            return nil
        }
        let nonce = try Self.randomBytes(16).base64EncodedString()
        let proof = HMAC<SHA256>.authenticationCode(for: sessionInput(nonce: nonce, host: host), using: sessionKey)
        return "\(nonce).\(Data(proof).base64EncodedString())"
    }

    private func accepts(cookie: String?, host: String) -> Bool {
        guard let cookie else { return false }
        let prefix = "\(Self.cookieName)="
        let sessions = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(prefix) }
        guard sessions.count == 1, let session = sessions.first else { return false }
        let parts = session.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 24, parts[1].utf8.count == 44,
              let proof = Data(base64Encoded: String(parts[1])), proof.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: sessionInput(nonce: String(parts[0]), host: host),
                                                       using: sessionKey)
    }

    private func sessionInput(nonce: String, host: String) -> Data {
        Data("\(host)/\(nonce)".utf8)
    }

    private static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NativeLanWebServerError.randomUnavailable
        }
        return Data(bytes)
    }
}

/// Lightweight local HTTP/1.1 server for DeskFuse LAN Web Sharing.
/// Serves static mobile web UI assets and implements the `/api/*` contract
/// consumed by `lan_web_assets/app.js` so phones on the same LAN can browse
/// Mac clipboard history and upload text or photos.
public actor NativeLanWebServer {
    public struct Snapshot: Equatable, Sendable {
        public let running: Bool
        public let port: UInt16?
        public let addresses: [String]
        public let tasks: [LanWebUploadTask]
        fileprivate let access: LanWebAccess?

        public func entryURL(for address: String) -> String? {
            guard let port, let host = URLComponents(string: address)?.host, address == "http://\(host):\(port)",
                  addresses.contains(address) || LanWebNetworkDiscovery.assignedIPv4Addresses().contains(where: { $0.ipAddress == host }) else {
                return nil
            }
            return access?.entryURL(for: address)
        }

        public static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.running == rhs.running && lhs.port == rhs.port && lhs.addresses == rhs.addresses
                && lhs.tasks == rhs.tasks && lhs.access?.generation == rhs.access?.generation
        }
    }

    private static let maximumHeaderBytes = 64 * 1024
    private static let maximumTextBodyBytes = 1024 * 1024
    private static let maximumPhotoBytes = 64 * 1024 * 1024
    private static let maximumPhotoBodyBytes = maximumPhotoBytes + 64 * 1024
    private static let maximumInFlightBodyBytes = 2 * maximumPhotoBodyBytes
    private static let maximumConnections = 16
    private static let maximumUploads = 4
    private static let headerTimeout: Duration = .seconds(15)
    private static let uploadTimeout: Duration = .seconds(120)
    private static let responseTimeout: Duration = .seconds(30)
    private static let maxRetainedTasks = 100

    private struct ActiveConnection {
        let connection: NWConnection
        var closed = false
        var bodyBytes: Int?
        var submissionID: String?
    }

    private struct UploadFingerprint: Equatable {
        let filename: String?
        let digest: SHA256.Digest
    }

    private struct PendingSubmission {
        let fingerprint: UploadFingerprint
        let task: Task<HTTPResponse, Never>
        var waiters: Set<UUID>
    }

    private struct UploadReceipt {
        let fingerprint: UploadFingerprint
        let response: HTTPResponse?
    }

    private let backend: any NativeLanWebBackend
    private let assetsDirectory: URL?
    private let onTasksChanged: (@Sendable ([LanWebUploadTask]) -> Void)?
    private let queue = DispatchQueue(label: "cc.deskfuse.lanweb.server", qos: .userInitiated)

    private var listener: NWListener?
    private var boundPort: UInt16?
    private var access: LanWebAccess?
    private var activeConnections: [UUID: ActiveConnection] = [:]
    private var tasks: [LanWebUploadTask] = []
    private var pendingSubmissions: [String: PendingSubmission] = [:]
    private var taskResults: [String: UploadReceipt] = [:]
    private var commitTail: Task<HTTPResponse, Never>?
    private var cachedAssignedIPv4: (addresses: [String], expiresAt: ContinuousClock.Instant)?
    private var staticAssetCache: [String: (mtime: Date?, data: Data)] = [:]

    public init(
        backend: any NativeLanWebBackend,
        assetsDirectory: URL?,
        onTasksChanged: (@Sendable ([LanWebUploadTask]) -> Void)? = nil
    ) {
        self.backend = backend
        self.assetsDirectory = assetsDirectory
        self.onTasksChanged = onTasksChanged
    }

    public func start(port: UInt16 = 0) async throws -> Snapshot {
        if listener != nil, let boundPort {
            return makeSnapshot(port: boundPort)
        }
        guard listener == nil else { throw NativeLanWebServerError.failedToBind("服务正在启动") }
        let newAccess = try LanWebAccess()
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let created: NWListener
        do {
            created = try NWListener(using: parameters, on: nwPort)
        } catch {
            throw NativeLanWebServerError.failedToBind(error.localizedDescription)
        }

        listener = created
        defer {
            if listener === created, boundPort == nil {
                created.cancel()
                listener = nil
            }
        }
        let listeningPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let settled = LockedFlag()
            created.stateUpdateHandler = { [weak created] state in
                switch state {
                case .ready:
                    guard settled.claim() else { return }
                    if let assigned = created?.port?.rawValue, assigned > 0 {
                        continuation.resume(returning: assigned)
                    } else {
                        continuation.resume(throwing: NativeLanWebServerError.failedToBind("未能分配监听端口"))
                    }
                case .failed(let error):
                    guard settled.claim() else { return }
                    created?.cancel()
                    continuation.resume(throwing: NativeLanWebServerError.failedToBind(error.localizedDescription))
                case .cancelled:
                    guard settled.claim() else { return }
                    continuation.resume(throwing: NativeLanWebServerError.listenerClosed)
                default:
                    break
                }
            }
            created.newConnectionHandler = { [weak self, weak created] connection in
                guard let self, let created else {
                    connection.cancel()
                    return
                }
                Task {
                    await self.accept(connection, listener: created)
                }
            }
            created.start(queue: queue)
        }

        guard listener === created else { throw NativeLanWebServerError.listenerClosed }
        boundPort = listeningPort
        access = newAccess
        return makeSnapshot(port: listeningPort)
    }

    public func stop() {
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil
        access = nil
        for connectionID in Array(activeConnections.keys) { closeConnection(connectionID) }
    }

    public func regenerateAccess() throws -> Snapshot {
        guard listener != nil, let boundPort else { throw NativeLanWebServerError.listenerClosed }
        access = try LanWebAccess()
        for connectionID in Array(activeConnections.keys) { closeConnection(connectionID) }
        return makeSnapshot(port: boundPort)
    }

    public func snapshot() -> Snapshot {
        makeSnapshot(port: boundPort)
    }

    private func makeSnapshot(port: UInt16?) -> Snapshot {
        guard let port, listener != nil else {
            return Snapshot(running: false, port: nil, addresses: [], tasks: tasks, access: nil)
        }
        let lan = LanWebNetworkDiscovery.localIPv4Addresses().map { "http://\($0.ipAddress):\(port)" }
        return Snapshot(running: true, port: port, addresses: lan, tasks: tasks, access: access)
    }

    private func accept(_ connection: NWConnection, listener: NWListener) {
        guard self.listener === listener, let boundPort,
              case .hostPort(.ipv4(let address), _) = connection.endpoint,
              LanWebNetworkDiscovery.allows(address),
              activeConnections.count < Self.maximumConnections else {
            connection.cancel()
            return
        }
        let connectionID = UUID()
        activeConnections[connectionID] = ActiveConnection(connection: connection)
        connection.start(queue: queue)
        Task {
            await serve(connection: connection, connectionID: connectionID, port: boundPort)
        }
    }

    private func closeConnection(_ id: UUID) {
        guard let active = activeConnections[id], !active.closed else { return }
        activeConnections[id]?.closed = true
        active.connection.cancel()
        if let submissionID = active.submissionID {
            pendingSubmissions[submissionID]?.waiters.remove(id)
            if let pending = pendingSubmissions[submissionID], pending.waiters.isEmpty {
                pending.task.cancel()
            }
        }
    }

    private func deadline(for id: UUID, after duration: Duration) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: duration)
                try Task.checkCancellation()
                closeConnection(id)
            } catch {}
        }
    }

    // MARK: - HTTP Connection Lifecycle

    private func serve(connection: NWConnection, connectionID: UUID, port: UInt16) async {
        defer {
            closeConnection(connectionID)
            activeConnections.removeValue(forKey: connectionID)
        }
        do {
            guard let incoming = try await readRequest(from: connection, id: connectionID, port: port),
                  activeConnections[connectionID]?.closed == false else { return }
            let request: HTTPRequest
            switch incoming {
            case .response(let response):
                try await send(response, over: connection, id: connectionID)
                return
            case .request(let parsedRequest):
                request = parsedRequest
            }
            if request.method == "POST" {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                    Task { await self?.closeConnection(connectionID) }
                }
            }
            let timeout = deadline(for: connectionID, after: Self.uploadTimeout)
            let response = await route(request, connectionID: connectionID)
            timeout.cancel()
            try await send(response, over: connection, id: connectionID)
        } catch let error as HTTPRejectError {
            let response = HTTPResponse.jsonError(status: error.status, reason: error.reason, message: error.message)
            try? await send(response, over: connection, id: connectionID)
        } catch NativeLanWebServerError.randomUnavailable {
            let response = HTTPResponse.jsonError(status: 503, reason: "Service Unavailable", message: "无法生成扫码凭据，请重试。")
            try? await send(response, over: connection, id: connectionID)
        } catch {
            // Connection reset / client closed before completion.
        }
    }

    private enum IncomingRequest {
        case request(HTTPRequest)
        case response(HTTPResponse)
    }

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let queryItems: [String: String]
        let body: Data
        let contentType: String?
    }

    private struct HTTPResponse: Sendable {
        let status: Int
        let reason: String
        let headers: [(String, String)]
        let body: Data

        static func json(_ data: Data, status: Int = 200, reason: String = "OK") -> HTTPResponse {
            HTTPResponse(
                status: status,
                reason: reason,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: data
            )
        }

        static func jsonError(status: Int, reason: String, message: String) -> HTTPResponse {
            let payload = (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{\"error\":\"请求失败\"}".utf8)
            return .json(payload, status: status, reason: reason)
        }

        static func unauthorized(api: Bool, head: Bool) -> HTTPResponse {
            let message = "请重新扫码"
            let response = jsonError(status: 401, reason: "Unauthorized", message: message)
            let contentType = api ? "application/json; charset=utf-8" : "text/plain; charset=utf-8"
            let body = api ? response.body : Data(message.utf8)
            return HTTPResponse(status: 401, reason: "Unauthorized", headers: [
                ("Content-Type", contentType), ("Referrer-Policy", "no-referrer"),
            ], body: head ? Data() : body)
        }
    }

    struct HTTPRejectError: Error {
        let status: Int
        let reason: String
        let message: String
    }

    private func readRequest(from connection: NWConnection, id: UUID, port: UInt16) async throws -> IncomingRequest? {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>?
        let headerDeadline = deadline(for: id, after: Self.headerTimeout)
        defer { headerDeadline.cancel() }

        while headerEndRange == nil {
            let chunk = try await receiveChunk(from: connection, maximumLength: 65_536)
            if chunk.isEmpty {
                if buffer.isEmpty { return nil }
                throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求头不完整")
            }
            buffer.append(chunk)
            headerEndRange = buffer.range(of: delimiter)
            if (headerEndRange?.lowerBound ?? buffer.count) > Self.maximumHeaderBytes {
                throw HTTPRejectError(status: 431, reason: "Request Header Fields Too Large", message: "请求头过大")
            }
        }

        headerDeadline.cancel()
        guard let headerEndRange else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        var body = buffer.subdata(in: headerEndRange.upperBound..<buffer.endIndex)

        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求编码无效")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw HTTPRejectError(status: 400, reason: "Bad Request", message: "缺少请求行")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, parts[1].hasPrefix("/"), parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求行格式无效")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求头格式无效")
            }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[key] == nil else {
                throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求头重复或无效")
            }
            headers[key] = value
        }

        guard activeConnections[id]?.closed == false, let access else { return nil }
        let assignedIPv4 = currentAssignedIPv4Addresses()
        let host = try Self.validateSource(headers, method: method, port: port,
                                           assignedIPv4: assignedIPv4)

        let (path, queryItems) = Self.parseTarget(rawTarget)
        switch try access.authorize(method: method, path: path, token: queryItems["t"], cookie: headers["cookie"], host: host) {
        case .unauthorized:
            return .response(.unauthorized(api: path == "/api" || path.hasPrefix("/api/"), head: method == "HEAD"))
        case .exchange(let cookie):
            return .response(HTTPResponse(status: 303, reason: "See Other", headers: [
                ("Location", "/"), ("Set-Cookie", cookie), ("Referrer-Policy", "no-referrer"),
            ], body: Data()))
        case .authorized:
            break
        }
        let isUpload = method == "POST" && (path == "/api/text" || path == "/api/photos")
        let lengthHeader = headers["content-length"] ?? (isUpload ? "" : "0")
        guard headers["transfer-encoding"] == nil, !lengthHeader.isEmpty,
              lengthHeader.utf8.allSatisfy({ (48...57).contains($0) }),
              let contentLength = Int(lengthHeader), isUpload || contentLength == 0 else {
            throw HTTPRejectError(status: 400, reason: "Bad Request", message: "Content-Length 无效")
        }
        let maxAllowed = path == "/api/photos" ? Self.maximumPhotoBodyBytes : Self.maximumTextBodyBytes
        if contentLength > maxAllowed {
            throw HTTPRejectError(status: 413, reason: "Payload Too Large", message: "上传内容超过大小限制")
        }

        if isUpload {
            let reservations = activeConnections.values.compactMap(\.bodyBytes)
            try Self.validateUploadReservation(contentLength: contentLength, reservations: reservations)
            activeConnections[id]?.bodyBytes = contentLength
            body.reserveCapacity(contentLength)
        }

        let bodyDeadline = deadline(for: id, after: Self.uploadTimeout)
        defer { bodyDeadline.cancel() }
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let chunk = try await receiveChunk(from: connection, maximumLength: min(remaining, 256 * 1024))
            if chunk.isEmpty {
                throw HTTPRejectError(status: 400, reason: "Bad Request", message: "上传中断，请重试")
            }
            body.append(chunk)
        }
        guard body.count == contentLength else {
            throw HTTPRejectError(status: 400, reason: "Bad Request", message: "请求体长度不一致")
        }

        return .request(HTTPRequest(method: method, path: path, queryItems: queryItems, body: body, contentType: headers["content-type"]))
    }

    static func validateUploadReservation(contentLength: Int, reservations: [Int]) throws {
        guard reservations.count < maximumUploads,
              contentLength <= maximumInFlightBodyBytes - reservations.reduce(0, +) else {
            throw HTTPRejectError(status: 503, reason: "Service Unavailable", message: "同时接收的内容过多，请稍后重试")
        }
    }

    @discardableResult
    static func validateSource(_ headers: [String: String], method: String, port: UInt16, assignedIPv4: [String]) throws -> String {
        let rejected = HTTPRejectError(status: 403, reason: "Forbidden", message: "请从 Mac 上显示的局域网地址进入")
        guard let host = headers["host"],
              let ip = assignedIPv4.first(where: { host == "\($0):\(port)" || (port == 80 && host == $0) }) else {
            throw rejected
        }

        let origin = headers["origin"]
        let referer = headers["referer"]
        let fetchSite = headers["sec-fetch-site"]
        if let origin {
            guard origin == "http://\(ip):\(port)" || (port == 80 && origin == "http://\(ip)") else { throw rejected }
        }
        if let referer {
            guard let url = URLComponents(string: referer), url.scheme == "http", url.host == ip,
                  (url.port ?? 80) == Int(port), url.user == nil, url.password == nil else { throw rejected }
        }
        if let fetchSite, fetchSite != "same-origin", fetchSite != "none" { throw rejected }
        if method == "POST", origin == nil && referer == nil && fetchSite != "same-origin" { throw rejected }
        return host
    }

    private func receiveChunk(from connection: NWConnection, maximumLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func currentAssignedIPv4Addresses() -> [String] {
        let now = ContinuousClock.now
        if let cached = cachedAssignedIPv4, now < cached.expiresAt {
            return cached.addresses
        }
        let addresses = LanWebNetworkDiscovery.assignedIPv4Addresses().map(\.ipAddress)
        cachedAssignedIPv4 = (addresses, now.advanced(by: .seconds(3)))
        return addresses
    }

    private func send(_ response: HTTPResponse, over connection: NWConnection, id: UUID) async throws {
        guard activeConnections[id]?.closed == false else { return }
        let timeout = deadline(for: id, after: Self.responseTimeout)
        defer { timeout.cancel() }
        var headerLines = ["HTTP/1.1 \(response.status) \(response.reason)"]
        for (key, value) in response.headers {
            headerLines.append("\(key): \(value)")
        }
        if !response.headers.contains(where: { $0.0.caseInsensitiveCompare("Cache-Control") == .orderedSame }) {
            headerLines.append("Cache-Control: no-store")
        }
        if !response.headers.contains(where: { $0.0 == "Referrer-Policy" }) {
            headerLines.append("Referrer-Policy: same-origin")
        }
        headerLines.append("X-Content-Type-Options: nosniff")
        headerLines.append("Content-Security-Policy: frame-ancestors 'none'")
        headerLines.append("Content-Length: \(response.body.count)")
        headerLines.append("Connection: close")
        let headerBytes = (headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8
        var combined = Data(capacity: headerBytes.count + response.body.count)
        combined.append(contentsOf: headerBytes)
        if !response.body.isEmpty { combined.append(response.body) }
        try await sendBytes(combined, final: true, over: connection)
    }

    private func sendBytes(_ data: Data, final: Bool, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                            completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    // MARK: - Routing

    private func route(_ request: HTTPRequest, connectionID: UUID) async -> HTTPResponse {
        if request.method == "GET" || request.method == "HEAD" {
            let response = await routeGet(request)
            if request.method == "HEAD" {
                return HTTPResponse(status: response.status, reason: response.reason, headers: response.headers, body: Data())
            }
            return response
        }
        if request.method == "POST" {
            switch request.path {
            case "/api/text":
                return await handlePostText(request, connectionID: connectionID)
            case "/api/photos":
                return await handlePostPhoto(request, connectionID: connectionID)
            default:
                return .jsonError(status: 404, reason: "Not Found", message: "接口不存在")
            }
        }
        return .jsonError(status: 405, reason: "Method Not Allowed", message: "不支持此请求方法")
    }

    private func routeGet(_ request: HTTPRequest) async -> HTTPResponse {
        switch request.path {
        case "/", "/index.html":
            return staticAsset(named: "index.html", contentType: "text/html; charset=utf-8")
        case "/app.css":
            return staticAsset(named: "app.css", contentType: "text/css; charset=utf-8")
        case "/app.js":
            return staticAsset(named: "app.js", contentType: "application/javascript; charset=utf-8")
        case "/favicon.svg":
            return staticAsset(named: "favicon.svg", contentType: "image/svg+xml")
        case "/api/state":
            do {
                let state = try await backend.state()
                return .json(try JSONEncoder().encode(state))
            } catch {
                return .jsonError(status: 503, reason: "Service Unavailable", message: error.localizedDescription)
            }
        case "/api/items":
            let offset = max(0, min(100_000, Int(request.queryItems["offset"] ?? "") ?? 0))
            let limit = max(1, min(100, Int(request.queryItems["limit"] ?? "") ?? 40))
            let query = request.queryItems["query"].flatMap { $0.isEmpty ? nil : $0 }
            let listID = request.queryItems["list_id"].flatMap { $0.isEmpty ? nil : $0 }
            do {
                let payload = try await backend.items(
                    offset: offset,
                    limit: limit,
                    query: query,
                    listID: listID
                )
                return .json(try JSONEncoder().encode(payload))
            } catch {
                return .jsonError(status: 400, reason: "Bad Request", message: error.localizedDescription)
            }
        case "/api/tasks":
            let wrapper = ["tasks": tasks]
            if let data = try? JSONEncoder().encode(wrapper) {
                return .json(data)
            }
            return .json(Data("{\"tasks\":[]}".utf8))
        default:
            if request.path.hasPrefix("/api/items/") {
                return await routeItem(request)
            }
            return .jsonError(status: 404, reason: "Not Found", message: "页面不存在")
        }
    }

    private func routeItem(_ request: HTTPRequest) async -> HTTPResponse {
        let remainder = String(request.path.dropFirst("/api/items/".count))
        let segments = remainder.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        guard let itemID = segments.first, !itemID.isEmpty else {
            return .jsonError(status: 404, reason: "Not Found", message: "记录不存在")
        }
        if segments.count == 1 {
            do {
                guard let detail = try await backend.itemDetail(id: itemID) else {
                    return .jsonError(status: 404, reason: "Not Found", message: "记录不存在")
                }
                return .json(try JSONEncoder().encode(detail))
            } catch {
                return .jsonError(status: 404, reason: "Not Found", message: error.localizedDescription)
            }
        }
        if segments.count == 2 && segments[1] == "image" {
            let size = max(160, min(2048, Int(request.queryItems["size"] ?? "") ?? 1600))
            do {
                guard let imageBytes = try await backend.itemImage(id: itemID, size: size) else {
                    return .jsonError(status: 404, reason: "Not Found", message: "此记录没有可预览的图片")
                }
                let isJPEG = imageBytes.count >= 2 && imageBytes[imageBytes.startIndex] == 0xFF && imageBytes[imageBytes.startIndex + 1] == 0xD8
                return HTTPResponse(
                    status: 200,
                    reason: "OK",
                    headers: [
                        ("Content-Type", isJPEG ? "image/jpeg" : "image/png"),
                        ("Cache-Control", "private, max-age=3600"),
                    ],
                    body: imageBytes
                )
            } catch {
                return .jsonError(status: 404, reason: "Not Found", message: error.localizedDescription)
            }
        }
        if segments.count == 2 && segments[1] == "download" {
            do {
                guard let file = try await backend.itemDownload(id: itemID) else {
                    return .jsonError(status: 404, reason: "Not Found", message: "此记录没有可下载的内容")
                }
                return HTTPResponse(
                    status: 200,
                    reason: "OK",
                    headers: Self.attachmentHeaders(filename: file.filename, contentType: file.contentType),
                    body: file.data
                )
            } catch {
                return .jsonError(status: 404, reason: "Not Found", message: error.localizedDescription)
            }
        }
        return .jsonError(status: 404, reason: "Not Found", message: "接口不存在")
    }

    static func attachmentHeaders(filename: String, contentType: String) -> [(String, String)] {
        let disallowed = CharacterSet.controlCharacters.union(.newlines)
        func sanitize(_ value: String) -> String {
            String(value.unicodeScalars.filter { !disallowed.contains($0) }).trimmingCharacters(in: .whitespaces)
        }
        let name = sanitize(filename).replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let type = sanitize(contentType)
        return [
            ("Content-Type", type.isEmpty ? "application/octet-stream" : type),
            ("Content-Disposition", "attachment; filename=\"\(name.isEmpty ? "download" : name)\""),
        ]
    }

    private func staticAsset(named fileName: String, contentType: String) -> HTTPResponse {
        guard let dir = assetsDirectory else {
            return .jsonError(status: 503, reason: "Service Unavailable", message: "网页资源不可用")
        }
        let url = dir.appendingPathComponent(fileName)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let data: Data
        if let cached = staticAssetCache[fileName], cached.mtime == mtime {
            data = cached.data
        } else {
            guard let loaded = try? Data(contentsOf: url) else {
                return .jsonError(status: 404, reason: "Not Found", message: "缺少网页资源 \(fileName)")
            }
            staticAssetCache[fileName] = (mtime, loaded)
            data = loaded
        }
        var headers: [(String, String)] = [("Content-Type", contentType)]
        if fileName != "index.html" {
            headers.append(("Cache-Control", "private, max-age=300"))
        }
        return HTTPResponse(
            status: 200,
            reason: "OK",
            headers: headers,
            body: data
        )
    }

    // MARK: - Uploads

    private struct TextUploadRequest: Decodable {
        let text: String
        let requestID: String

        enum CodingKeys: String, CodingKey {
            case text
            case requestID = "request_id"
        }
    }

    private func handlePostText(_ request: HTTPRequest, connectionID: UUID) async -> HTTPResponse {
        let decoded: TextUploadRequest
        do {
            decoded = try JSONDecoder().decode(TextUploadRequest.self, from: request.body)
        } catch {
            return .jsonError(status: 400, reason: "Bad Request", message: "文字请求格式无效")
        }
        let trimmed = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .jsonError(status: 400, reason: "Bad Request", message: "文字不能为空")
        }
        let taskID = decoded.requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let textBytes = Data(decoded.text.utf8)
        let fingerprint = UploadFingerprint(filename: nil, digest: SHA256.hash(data: textBytes))
        return await submit(id: taskID, name: "文字：\(trimmed.prefix(36))", size: textBytes.count,
                            fingerprint: fingerprint, connectionID: connectionID) { [backend] in
            try await backend.commitText(decoded.text)
        }
    }

    private func handlePostPhoto(_ request: HTTPRequest, connectionID: UUID) async -> HTTPResponse {
        guard let contentType = request.contentType,
              let boundary = Self.extractMultipartBoundary(from: contentType) else {
            return .jsonError(status: 400, reason: "Bad Request", message: "照片上传缺少 multipart boundary")
        }
        let parts = Self.parseMultipart(body: request.body, boundary: boundary)
        guard parts.count == 2,
              let idPart = parts.first(where: { $0.name == "request_id" }),
              idPart.data.count <= 128, let requestID = String(data: idPart.data, encoding: .utf8) else {
            return .jsonError(status: 400, reason: "Bad Request", message: "照片上传格式或请求标识无效")
        }
        guard let photoPart = parts.first(where: { $0.name == "photo" }), !photoPart.data.isEmpty else {
            return .jsonError(status: 400, reason: "Bad Request", message: "照片为空")
        }
        guard photoPart.data.count <= Self.maximumPhotoBytes else {
            return .jsonError(status: 413, reason: "Payload Too Large", message: "原始照片不能超过 64 MiB")
        }

        let filename = Self.sanitizeFilename(photoPart.filename ?? "photo.jpg")
        let taskID = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let fingerprint = UploadFingerprint(filename: filename, digest: SHA256.hash(data: photoPart.data))
        return await submit(id: taskID, name: filename, size: photoPart.data.count, fingerprint: fingerprint,
                            connectionID: connectionID) { [backend] in
            try await backend.commitPhoto(photoPart.data, filename: filename)
        }
    }

    private func submit(id: String, name: String, size: Int, fingerprint: UploadFingerprint, connectionID: UUID,
                        commit: @escaping @Sendable () async throws -> LanWebCommitResult) async -> HTTPResponse {
        guard !id.isEmpty, id.utf8.count <= 128 else {
            return .jsonError(status: 400, reason: "Bad Request", message: "上传请求标识无效")
        }
        let conflict = HTTPResponse.jsonError(status: 409, reason: "Conflict", message: "此请求标识已经用于其他内容")
        let cancelled = HTTPResponse.jsonError(status: 503, reason: "Service Unavailable", message: "上传已取消，请重试")

        while activeConnections[connectionID]?.closed == false {
            if let pending = pendingSubmissions[id] {
                guard pending.fingerprint == fingerprint else { return conflict }
                if pending.task.isCancelled {
                    _ = await pending.task.value
                    continue
                }
                pendingSubmissions[id]?.waiters.insert(connectionID)
                activeConnections[connectionID]?.submissionID = id
                return await pending.task.value
            }
            if let receipt = taskResults[id] {
                guard receipt.fingerprint == fingerprint else { return conflict }
                if let response = receipt.response { return response }
            }

            beginTask(id: id, name: name, totalBytes: UInt64(size))
            DFLog.info("lan-web", "upload queued bytes=\(size)")
            let previous = commitTail
            let task = Task {
                _ = await previous?.value
                return await finishSubmission(id: id, fingerprint: fingerprint, cancelled: cancelled, commit: commit)
            }
            pendingSubmissions[id] = PendingSubmission(fingerprint: fingerprint, task: task, waiters: [connectionID])
            activeConnections[connectionID]?.submissionID = id
            commitTail = task
            return await task.value
        }
        return cancelled
    }

    private func finishSubmission(id: String, fingerprint: UploadFingerprint, cancelled: HTTPResponse,
                                  commit: @Sendable () async throws -> LanWebCommitResult) async -> HTTPResponse {
        defer {
            if let pending = pendingSubmissions.removeValue(forKey: id) {
                for connectionID in pending.waiters { activeConnections[connectionID]?.submissionID = nil }
            }
            if pendingSubmissions.isEmpty { commitTail = nil }
            pruneReceipts()
        }
        do {
            try Task.checkCancellation()
            updateTask(id: id) {
                $0.state = "committing"
                $0.message = "正在加入列表"
            }
            let outcome = try await commit()
            DFLog.info("lan-web", "upload committed clipboardWritten=\(outcome.clipboardWritten)")
            let response = try HTTPResponse.json(encodeCommitResponse(taskID: id, outcome: outcome))
            taskResults[id] = UploadReceipt(fingerprint: fingerprint, response: response)
            updateTask(id: id) {
                $0.state = "done"
                $0.clipboardWritten = outcome.clipboardWritten
                $0.message = outcome.message
            }
            return response
        } catch is CancellationError {
            taskResults[id] = UploadReceipt(fingerprint: fingerprint, response: nil)
            DFLog.info("lan-web", "upload cancelled")
            updateTask(id: id) {
                $0.state = "cancelled"
                $0.message = "上传已取消，可重新发送"
            }
            return cancelled
        } catch {
            DFLog.warning("lan-web", "upload failed errorType=\(type(of: error))")
            let message = error.localizedDescription
            let response = HTTPResponse.jsonError(status: 400, reason: "Bad Request", message: message)
            taskResults[id] = UploadReceipt(fingerprint: fingerprint, response: nil)
            updateTask(id: id) {
                $0.state = "error"
                $0.message = message
            }
            return response
        }
    }

    private func encodeCommitResponse(taskID: String, outcome: LanWebCommitResult) throws -> Data {
        let object: [String: Any] = [
            "task_id": taskID,
            "item_id": outcome.itemID,
            "clipboard_written": outcome.clipboardWritten,
            "message": outcome.message,
        ]
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func beginTask(id: String, name: String, totalBytes: UInt64?) {
        tasks.removeAll { $0.id == id }
        tasks.insert(
            LanWebUploadTask(
                id: id,
                name: name,
                state: "queued",
                receivedBytes: totalBytes ?? 0,
                totalBytes: totalBytes,
                clipboardWritten: nil,
                message: "已接收，等待保存"
            ),
            at: 0
        )
        notifyTasksChanged()
    }

    private func pruneReceipts() {
        let previousCount = tasks.count
        var retained = 0
        tasks.removeAll { task in
            guard !task.isActive else { return false }
            retained += 1
            guard retained > Self.maxRetainedTasks else { return false }
            taskResults.removeValue(forKey: task.id)
            return true
        }
        if tasks.count != previousCount { notifyTasksChanged() }
    }

    private func updateTask(id: String, mutate: (inout LanWebUploadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[index])
        notifyTasksChanged()
    }

    private func notifyTasksChanged() {
        let snapshot = tasks
        onTasksChanged?(snapshot)
    }

    // MARK: - HTTP & Multipart Parsing Helpers

    private static func parseTarget(_ raw: String) -> (path: String, query: [String: String]) {
        guard let question = raw.firstIndex(of: "?") else {
            return (raw, [:])
        }
        let path = String(raw[..<question])
        let queryString = String(raw[raw.index(after: question)...])
        var query: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(kv[0]).replacingOccurrences(of: "+", with: " ")
            let key = rawKey.removingPercentEncoding ?? rawKey
            let value: String
            if kv.count == 2 {
                let rawValue = String(kv[1]).replacingOccurrences(of: "+", with: " ")
                value = rawValue.removingPercentEncoding ?? rawValue
            } else {
                value = ""
            }
            if !key.isEmpty {
                query[key] = value
            }
        }
        return (path, query)
    }

    public static func extractMultipartBoundary(from contentType: String) -> String? {
        let segments = contentType.split(separator: ";")
        guard segments.first?.trimmingCharacters(in: .whitespaces).lowercased() == "multipart/form-data" else { return nil }
        for segment in segments.dropFirst() {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var value = String(trimmed.dropFirst("boundary=".count)).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                guard (1...70).contains(value.utf8.count), value.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
                return value
            }
        }
        return nil
    }

    public struct MultipartPart: Equatable, Sendable {
        public let name: String
        public let filename: String?
        public let data: Data
    }

    public static func parseMultipart(body: Data, boundary: String) -> [MultipartPart] {
        let firstMarker = Data("--\(boundary)\r\n".utf8)
        let marker = Data("\r\n--\(boundary)".utf8)
        let headerSeparator = Data("\r\n\r\n".utf8)
        let crlf = Data("\r\n".utf8)
        let closing = Data("--".utf8)
        guard body.starts(with: firstMarker) else { return [] }
        var parts: [MultipartPart] = []
        var partStart = body.startIndex + firstMarker.count
        var searchStart = partStart
        while let range = body.range(of: marker, in: searchStart..<body.endIndex) {
            let suffix = body[range.upperBound...]
            let isClosing = suffix == closing || (suffix.count == 4 && suffix.starts(with: closing) && suffix.suffix(2) == crlf)
            searchStart = range.upperBound
            guard isClosing || suffix.starts(with: crlf) else { continue }
            let headerEnd = min(partStart + Self.maximumHeaderBytes, range.lowerBound)
            guard parts.count < 2, let separator = body.range(of: headerSeparator, in: partStart..<headerEnd),
                  let disposition = parseContentDisposition(String(decoding: body[partStart..<separator.lowerBound], as: UTF8.self)) else {
                return []
            }
            parts.append(MultipartPart(name: disposition.name, filename: disposition.filename,
                                       data: body[separator.upperBound..<range.lowerBound]))
            if isClosing { return parts }
            partStart = range.upperBound + crlf.count
            searchStart = partStart
        }
        return []
    }

    private static func parseContentDisposition(_ headers: String) -> (name: String, filename: String?)? {
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("content-disposition:") else { continue }
            var name: String?
            var filename: String?
            var segments: [String] = []
            var segment = ""
            var quoted = false
            var escaped = false
            for character in line {
                if escaped {
                    escaped = false
                } else if quoted && character == "\\" {
                    escaped = true
                    continue
                } else if character == "\"" {
                    quoted.toggle()
                } else if character == ";" && !quoted {
                    segments.append(segment)
                    segment = ""
                    continue
                }
                segment.append(character)
            }
            guard !quoted else { return nil }
            segments.append(segment)
            for segment in segments.dropFirst() {
                let parameter = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parameter.count == 2 else { continue }
                switch parameter[0].trimmingCharacters(in: .whitespaces).lowercased() {
                case "name": name = unquote(String(parameter[1]))
                case "filename": filename = unquote(String(parameter[1]))
                default: break
                }
            }
            if let name { return (name, filename) }
        }
        return nil
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "photo.jpg" : cleaned
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
