import Foundation
import Network
import Security

public enum CLITransportError: LocalizedError, Sendable, Equatable {
    case endpointNotFound([String])
    case serverFailed(String)
    case connectionFailed(url: String, detail: String)
    case unauthorized
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .endpointNotFound(let paths):
            return "未检测到正在运行的 DeskFuse MCP 服务（已检查：\(paths.joined(separator: ", "))）。请先启动 DeskFuse 并在「AI 集成」页面开启 MCP 服务器。"
        case .serverFailed(let detail):
            return "启动本地 MCP 服务器失败：\(detail)"
        case .connectionFailed(let url, let detail):
            return "无法连接 DeskFuse 本地服务（\(url)）：\(detail)。请确认 DeskFuse 正在运行且已在「AI 集成」页面开启 MCP 服务器。"
        case .unauthorized:
            return "DeskFuse 本地 API Key 校验失败，请确认本机服务运行状态。"
        case .invalidResponse:
            return "收到无效的 DeskFuse 本地服务响应。"
        }
    }
}

public struct NativeAIEndpointRecord: Codable, Sendable, Equatable {
    public let baseURL: String
    public let mcpURL: String
    public let apiKey: String
    public let port: UInt16
    public let updatedAtMs: Int64

    public init(baseURL: String, mcpURL: String, apiKey: String, port: UInt16, updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.baseURL = baseURL
        self.mcpURL = mcpURL
        self.apiKey = apiKey
        self.port = port
        self.updatedAtMs = updatedAtMs
    }
}

public enum NativeAIEndpointStore {
    public static let endpointFileName = "ai-api.json"
    public static let keyFileName = "ai-api.key"
    public static let defaultPort: UInt16 = 27182

    public static func endpointFileURL(forBaseDataDirectory base: URL) -> URL {
        base.appendingPathComponent(endpointFileName)
    }

    public static func keyFileURL(forBaseDataDirectory base: URL) -> URL {
        base.appendingPathComponent(keyFileName)
    }

    public static func loadOrCreateAPIKey(in baseDirectory: URL) -> String {
        let url = keyFileURL(forBaseDataDirectory: baseDirectory)
        if let existing = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 24 {
            return existing
        }
        return regenerateAPIKey(in: baseDirectory)
    }

    @discardableResult
    public static func regenerateAPIKey(in baseDirectory: URL) -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let key = "df_" + bytes.map { String(format: "%02x", $0) }.joined()
        let url = keyFileURL(forBaseDataDirectory: baseDirectory)
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? Data(key.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return key
    }

    public static func writeEndpoint(_ record: NativeAIEndpointRecord, in baseDirectory: URL) {
        let url = endpointFileURL(forBaseDataDirectory: baseDirectory)
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public static func removeEndpoint(in baseDirectory: URL) {
        try? FileManager.default.removeItem(at: endpointFileURL(forBaseDataDirectory: baseDirectory))
    }

    public static func candidateEndpointFiles(
        explicitEndpointFile: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var urls: [URL] = []
        func appendUnique(_ url: URL) {
            let std = url.standardizedFileURL
            if !urls.contains(std) { urls.append(std) }
        }
        if let explicitEndpointFile, !explicitEndpointFile.isEmpty {
            appendUnique(URL(fileURLWithPath: explicitEndpointFile))
        }
        if let envFile = environment["DESKFUSE_API_FILE"], !envFile.isEmpty {
            appendUnique(URL(fileURLWithPath: envFile))
        }

        let appSupport = homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        let prodBase = appSupport.appendingPathComponent("DeskFuse-v2", isDirectory: true)
        let devBase = appSupport.appendingPathComponent("DeskFuse-v2-Development", isDirectory: true)
        let preferProd = inferPrefersProduction(executableURL: executableURL)
        let ordered = preferProd ? [prodBase, devBase] : [devBase, prodBase]
        for base in ordered {
            // The installed app publishes its endpoint at the stable base.
            appendUnique(endpointFileURL(forBaseDataDirectory: base))
            guard let active = try? NativeDataDirectory.active(in: base) else { continue }
            appendUnique(endpointFileURL(forBaseDataDirectory: active))
        }
        return urls
    }

    private static func inferPrefersProduction(executableURL: URL?) -> Bool {
        guard let resolved = executableURL?.resolvingSymlinksInPath() else { return true }
        let components = resolved.pathComponents
        if let contentsIdx = components.lastIndex(of: "Contents"), contentsIdx > 0 {
            let infoPlist = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...contentsIdx])))
                .appendingPathComponent("Info.plist")
            if let dict = NSDictionary(contentsOf: infoPlist),
               let bundleID = dict["CFBundleIdentifier"] as? String {
                return bundleID == "com.deskfuse.app"
            }
        }
        return true
    }
}

public final class NativeAIMCPHTTPServer: @unchecked Sendable {
    public typealias ContextHandler = @Sendable (CLIRequest, CLIRequestContext) async -> CLIResponse

    public struct RunningInfo: Sendable, Equatable {
        public let port: UInt16
        public let baseURL: String
        public let mcpURL: String
    }

    private let preferredPort: UInt16
    private let apiKey: String
    private let appVersion: String
    private let handler: ContextHandler
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.ai.mcp.http", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var activePort: UInt16 = 0
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private static let maxClients = 16

    public init(
        preferredPort: UInt16 = NativeAIEndpointStore.defaultPort,
        apiKey: String,
        appVersion: String = "0.0.0",
        handler: @escaping ContextHandler
    ) {
        self.preferredPort = preferredPort
        self.apiKey = apiKey
        self.appVersion = appVersion
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() async throws -> RunningInfo {
        do {
            return try await startListening(on: preferredPort)
        } catch {
            guard preferredPort != 0 else { throw error }
            return try await startListening(on: 0)
        }
    }

    public func stop() {
        lock.lock()
        let current = listener
        listener = nil
        activePort = 0
        let connections = Array(clients.values)
        clients.removeAll()
        lock.unlock()
        current?.cancel()
        for connection in connections { connection.cancel() }
    }

    private func startListening(on requestedPort: UInt16) async throws -> RunningInfo {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback),
            port: requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        )

        let created: NWListener
        do {
            created = try NWListener(using: parameters)
        } catch {
            throw CLITransportError.serverFailed(error.localizedDescription)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let settled = LockedBox(false)
            created.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard settled.setIfFalse() else { return }
                    let bound = created.port?.rawValue ?? requestedPort
                    self?.lock.lock()
                    self?.listener = created
                    self?.activePort = bound
                    self?.lock.unlock()
                    continuation.resume(returning: bound)
                case .failed(let error):
                    guard settled.setIfFalse() else { return }
                    created.cancel()
                    continuation.resume(throwing: CLITransportError.serverFailed(error.localizedDescription))
                case .cancelled:
                    guard settled.setIfFalse() else { return }
                    continuation.resume(throwing: CLITransportError.serverFailed("监听已取消"))
                default:
                    break
                }
            }
            created.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            created.start(queue: queue)
        }

        let baseURL = "http://127.0.0.1:\(port)"
        return RunningInfo(port: port, baseURL: baseURL, mcpURL: "\(baseURL)/v1/mcp")
    }

    private func handleConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = lock.withLock {
            guard listener != nil, clients.count < Self.maxClients else { return false }
            clients[id] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.lock.withLock { self?.clients[id] = nil }
            default: break
            }
        }
        // One HTTP request per connection. Bound slow reads and blocked sends,
        // allowing the same execution window as the CLI client.
        queue.asyncAfter(deadline: .now() + 35) { [weak connection] in connection?.cancel() }
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var nextBuffer = buffer
            if let data {
                nextBuffer.append(data)
            }
            if nextBuffer.count > CLIProtocol.maxFrameBytes + 65_536 {
                self.sendHTTPResponse(on: connection, status: "413 Payload Too Large", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                return
            }

            let request: ParsedHTTPRequest?
            do {
                request = try Self.parseHTTPRequest(from: nextBuffer)
            } catch {
                self.sendHTTPResponse(on: connection, status: "400 Bad Request", body: Data(#"{"error":"invalid_request"}"#.utf8))
                return
            }
            if let parsed = request {
                Task { [weak self] in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    let response = await self.route(parsed)
                    self.sendHTTPResponse(on: connection, status: response.status, contentType: response.contentType, body: response.body)
                }
                return
            }

            if isComplete {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: nextBuffer)
        }
    }

    struct ParsedHTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPResponseData: Sendable {
        let status: String
        let contentType: String
        let body: Data
    }

    private static let headerDelimiter = Data([13, 10, 13, 10])

    private enum RequestError: Error { case malformed }

    // nil means a partial request only. Reject malformed framing before slicing the body.
    static func parseHTTPRequest(from data: Data) throws -> ParsedHTTPRequest? {
        let headerLimit = 65_536
        guard let delimiterRange = data.prefix(headerLimit).range(of: headerDelimiter) else {
            guard data.count < headerLimit else { throw RequestError.malformed }
            return nil
        }
        let headerData = data[..<delimiterRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw RequestError.malformed
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw RequestError.malformed }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { throw RequestError.malformed }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw RequestError.malformed }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key != "transfer-encoding",
                  key != "content-length" || headers[key] == nil else { throw RequestError.malformed }
            headers[key] = value
        }

        let length = headers["content-length"] ?? "0"
        guard length.utf8.allSatisfy({ (48...57).contains($0) }),
              let contentLength = Int(length), contentLength <= CLIProtocol.maxFrameBytes else {
            throw RequestError.malformed
        }
        let bodyStart = delimiterRange.upperBound
        guard data.endIndex - bodyStart >= contentLength else { return nil }
        let body = Data(data[bodyStart..<(bodyStart + contentLength)])
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private func route(_ req: ParsedHTTPRequest) async -> HTTPResponseData {
        // Reject DNS rebinding by validating Host header when present.
        if let host = req.headers["host"]?.lowercased() {
            let hostname = host.split(separator: ":").first.map(String.init) ?? host
            guard hostname == "127.0.0.1" || hostname == "localhost" else {
                return jsonError(status: "403 Forbidden", message: "forbidden host")
            }
        }

        if req.method == "GET", req.path == "/v1/health" {
            return HTTPResponseData(status: "200 OK", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":true}".utf8))
        }

        guard isAuthorized(headers: req.headers) else {
            return jsonError(status: "401 Unauthorized", message: "missing or invalid API key")
        }

        switch (req.method, req.path) {
        case ("POST", "/v1/cli"):
            return await handleCLIEndpoint(req)
        case ("POST", "/v1/mcp"):
            return await handleMCPEndpoint(req)
        case ("GET", "/v1/mcp"):
            return HTTPResponseData(
                status: "405 Method Not Allowed",
                contentType: "application/json; charset=utf-8",
                body: Data("{\"error\":\"use POST for MCP JSON-RPC requests\"}".utf8)
            )
        default:
            return jsonError(status: "404 Not Found", message: "not found")
        }
    }

    private func isAuthorized(headers: [String: String]) -> Bool {
        let provided: String?
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            provided = String(auth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
        } else if let direct = headers["x-deskfuse-key"] {
            provided = direct.trimmingCharacters(in: .whitespaces)
        } else {
            provided = nil
        }
        guard let provided else { return false }
        return Self.constantTimeEquals(provided, apiKey)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private func handleCLIEndpoint(_ req: ParsedHTTPRequest) async -> HTTPResponseData {
        let request: CLIRequest
        do {
            request = try JSONDecoder().decode(CLIRequest.self, from: req.body)
        } catch {
            let resp = CLIResponse.failure(.invalidRequest, message: "请求格式无效：\(error.localizedDescription)")
            let data = (try? JSONEncoder().encode(resp)) ?? Data()
            return HTTPResponseData(status: "400 Bad Request", contentType: "application/json; charset=utf-8", body: data)
        }

        let callerLabel = req.headers["x-deskfuse-caller"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let caller: CLICallCaller? = if let callerLabel, !callerLabel.isEmpty {
            CLICallCaller(pid: 0, processName: "deskfuse", parentProcessName: nil, displayLabel: callerLabel)
        } else {
            CLICallCaller(pid: 0, processName: "deskfuse", parentProcessName: nil, displayLabel: "CLI")
        }
        let response = await handler(request, CLIRequestContext(source: .cli, caller: caller))
        let data = (try? JSONEncoder().encode(response)) ?? Data()
        return HTTPResponseData(status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    private func handleMCPEndpoint(_ req: ParsedHTTPRequest) async -> HTTPResponseData {
        guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
              let method = obj["method"] as? String else {
            return mcpJSONRPCError(id: nil, code: -32700, message: "Invalid JSON-RPC request")
        }
        let id = obj["id"]
        let params = obj["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let clientVersion = params["protocolVersion"] as? String
            let negotiated = clientVersion?.isEmpty == false ? clientVersion! : MCPProtocol.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": [
                        "listChanged": false,
                    ],
                ],
                "serverInfo": [
                    "name": MCPProtocol.serverName,
                    "version": appVersion,
                ],
            ]
            return mcpJSONRPCResult(id: id, result: result)

        case "notifications/initialized", "notifications/cancelled":
            return HTTPResponseData(status: "202 Accepted", contentType: "application/json; charset=utf-8", body: Data())

        case "ping":
            return mcpJSONRPCResult(id: id, result: [:])

        case "tools/list":
            return mcpJSONRPCResult(id: id, result: ["tools": MCPProtocol.toolsCatalog()])

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return mcpJSONRPCError(id: id, code: -32602, message: "Missing tool name")
            }
            let toolArgs = params["arguments"] as? [String: Any] ?? [:]
            let action: CLIAction
            do {
                action = try MCPProtocol.parseToolCall(name: toolName, arguments: toolArgs)
            } catch {
                return mcpJSONRPCError(id: id, code: -32602, message: error.localizedDescription)
            }

            let userAgent = req.headers["user-agent"]
            let callerLabel = Self.inferMCPClientLabel(userAgent: userAgent)
            let caller = CLICallCaller(pid: 0, processName: "mcp", parentProcessName: userAgent, displayLabel: callerLabel)
            let cliResponse = await handler(CLIRequest(action: action), CLIRequestContext(source: .mcp, caller: caller))

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let payloadText: String
            if let encoded = try? encoder.encode(cliResponse), let text = String(data: encoded, encoding: .utf8) {
                payloadText = text
            } else {
                payloadText = cliResponse.error?.message ?? (cliResponse.ok ? "ok" : "error")
            }

            let mcpResult: [String: Any] = [
                "content": [
                    [
                        "type": "text",
                        "text": payloadText,
                    ],
                ],
                "isError": !cliResponse.ok,
            ]
            return mcpJSONRPCResult(id: id, result: mcpResult)

        default:
            return mcpJSONRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func inferMCPClientLabel(userAgent: String?) -> String {
        let lower = (userAgent ?? "").lowercased()
        if lower.contains("claude") { return "Claude Code (MCP)" }
        if lower.contains("codex") { return "Codex (MCP)" }
        if lower.contains("cursor") { return "Cursor (MCP)" }
        if lower.contains("windsurf") { return "Windsurf (MCP)" }
        if lower.contains("cindy") { return "Cindy (MCP)" }
        return "MCP 客户端"
    }

    private func mcpJSONRPCResult(id: Any?, result: [String: Any]) -> HTTPResponseData {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "result": result,
        ]
        if let id { payload["id"] = id }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return HTTPResponseData(status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    private func mcpJSONRPCError(id: Any?, code: Int, message: String) -> HTTPResponseData {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": [
                "code": code,
                "message": message,
            ] as [String: Any],
        ]
        payload["id"] = id ?? NSNull()
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return HTTPResponseData(status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    private func jsonError(status: String, message: String) -> HTTPResponseData {
        let escaped = message.replacingOccurrences(of: "\"", with: "\\\"")
        return HTTPResponseData(
            status: status,
            contentType: "application/json; charset=utf-8",
            body: Data("{\"error\":\"\(escaped)\"}".utf8)
        )
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        status: String,
        contentType: String = "application/json; charset=utf-8",
        body: Data
    ) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
}

private extension LockedBox where Value == Bool {
    func setIfFalse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !value else { return false }
        value = true
        return true
    }
}

public struct NativeCLIHTTPClient: Sendable {
    public let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 30) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func send(
        _ request: CLIRequest,
        explicitBaseURL: String? = nil,
        explicitAPIKey: String? = nil,
        explicitEndpointFile: String? = nil
    ) throws -> CLIResponse {
        if let explicitBaseURL, !explicitBaseURL.isEmpty {
            let key = explicitAPIKey ?? ProcessInfo.processInfo.environment["DESKFUSE_API_KEY"] ?? ""
            return try sendOnce(request, baseURL: explicitBaseURL, apiKey: key)
        }

        if let envURL = ProcessInfo.processInfo.environment["DESKFUSE_API_URL"], !envURL.isEmpty,
           let envKey = ProcessInfo.processInfo.environment["DESKFUSE_API_KEY"], !envKey.isEmpty {
            return try sendOnce(request, baseURL: envURL, apiKey: envKey)
        }

        let candidates = NativeAIEndpointStore.candidateEndpointFiles(explicitEndpointFile: explicitEndpointFile)
        var lastError: CLITransportError?
        for fileURL in candidates {
            guard let data = try? Data(contentsOf: fileURL),
                  let record = try? JSONDecoder().decode(NativeAIEndpointRecord.self, from: data) else {
                continue
            }
            do {
                return try sendOnce(request, baseURL: record.baseURL, apiKey: record.apiKey)
            } catch let error as CLITransportError {
                lastError = error
                if explicitEndpointFile != nil { throw error }
            }
        }
        throw lastError ?? CLITransportError.endpointNotFound(candidates.map(\.path))
    }

    public func sendOnce(_ request: CLIRequest, baseURL: String, apiKey: String) throws -> CLIResponse {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmed)/v1/cli") else {
            throw CLITransportError.connectionFailed(url: baseURL, detail: "无效地址")
        }

        var urlRequest = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if let caller = CLICallerResolver.resolve(pid: getpid()) {
            urlRequest.setValue(caller.displayLabel, forHTTPHeaderField: "X-DeskFuse-Caller")
        }
        urlRequest.httpBody = try JSONEncoder().encode(request)

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let semaphore = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: (any Error)?
        }
        let box = ResultBox()

        let task = session.dataTask(with: urlRequest) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()

        if let error = box.error {
            throw CLITransportError.connectionFailed(url: url.absoluteString, detail: error.localizedDescription)
        }
        guard let http = box.response as? HTTPURLResponse else {
            throw CLITransportError.invalidResponse
        }
        if http.statusCode == 401 {
            throw CLITransportError.unauthorized
        }
        guard let data = box.data else {
            throw CLITransportError.invalidResponse
        }
        do {
            return try JSONDecoder().decode(CLIResponse.self, from: data)
        } catch {
            throw CLITransportError.invalidResponse
        }
    }
}
