import Foundation

/// A validated MCP request passed across the boundary to the application.
public struct MCPAppRequest: Sendable {
    /// Original JSON-RPC method, independent of the HTTP routing hint.
    public let method: String
    /// Entire params object, including per-call metadata and any MRTR inputs.
    public let params: Data
    /// True for the stateless 2026-07-28 binding.
    public let modern: Bool
    /// Server-resolved grant identifier. Only the primary credential has nil scope.
    public let scope: String?
    /// Self-reported identity for display only.
    public let caller: CLICallCaller?
    /// Type-prefixed RPC ID for distinguishing original and retried calls.
    public let requestID: String

    public init(method: String, params: Data, modern: Bool, scope: String?, caller: CLICallCaller?, requestID: String = "") {
        self.method = method
        self.params = params
        self.modern = modern
        self.scope = scope
        self.caller = caller
        self.requestID = requestID
    }
}

/// Application responses contain the JSON result or error data, without an RPC envelope.
public enum MCPAppReply: Sendable {
    case result(Data)
    case error(code: Int, message: String, data: Data?)
}

/// A single HTTP POST. Nothing about the client or its capabilities survives the request.
struct MCPWireRequest {
    typealias Response = NativeAIMCPHTTPServer.HTTPResponseData
    private static let versionKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let clientKey = "io.modelcontextprotocol/clientInfo"
    private static let cacheable: Set<String> = [
        "server/discover", "tools/list", "prompts/list", "resources/list", "resources/read",
        "resources/templates/list", "skills/list", "skills/get"
    ]

    private let headers: [String: String]
    private let json: [String: Any]
    private let meta: [String: Any]
    private let parseFailed: Bool
    let serverInfo: [String: String]
    let method: String
    let params: [String: Any]

    init(_ request: NativeAIMCPHTTPServer.ParsedHTTPRequest, appVersion: String) {
        let parsed: Any?
        if !request.body.contains(0), String(data: request.body, encoding: .utf8) != nil {
            parsed = try? JSONSerialization.jsonObject(with: request.body, options: .fragmentsAllowed)
        } else {
            parsed = nil
        }
        parseFailed = parsed == nil
        json = parsed as? [String: Any] ?? [:]
        method = json["method"] as? String ?? ""
        params = json["params"] as? [String: Any] ?? [:]
        meta = params["_meta"] as? [String: Any] ?? [:]
        serverInfo = ["name": MCPProtocol.serverName, "version": appVersion]
        headers = request.headers
    }

    var modern: Bool {
        // A malformed modern request must not silently downgrade to unvalidated legacy dispatch.
        if headers["mcp-method"] != nil || headers["mcp-name"] != nil { return true }
        if meta[Self.versionKey] != nil || meta[Self.capabilitiesKey] != nil || meta[Self.clientKey] != nil { return true }
        if method == "server/discover" || method.hasPrefix("tasks/") || method.hasPrefix("skills/") { return true }
        if params["inputResponses"] != nil || params["requestState"] != nil { return true }
        guard let version = headers["mcp-protocol-version"] else { return false }
        if method == "initialize", version == "2025-06-18" || version == "2025-11-25" { return false }
        return version != MCPProtocol.legacyProtocolVersion
    }

    var clientName: String? {
        (meta[Self.clientKey] as? [String: Any])?["name"] as? String
    }

    private var id: Any? {
        if let string = json["id"] as? String { return string }
        return MCPProtocol.integer(json["id"])
    }

    var requestID: String {
        if let string = id as? String { return "s:" + string }
        if let number = id as? Int { return "n:\(number)" }
        return ""
    }

    private var nameKey: String? {
        switch method {
        case "tools/call", "prompts/get": "name"
        case "resources/read": "uri"
        case "tasks/get", "tasks/update", "tasks/cancel": "taskId"
        default: nil
        }
    }

    func validationFailure() -> Response? {
        if parseFailed { return error(-32700, "Invalid JSON") }
        let validID = method.hasPrefix("notifications/") ? json["id"] == nil : id != nil
        guard json["jsonrpc"] as? String == "2.0", !method.isEmpty,
              json["result"] == nil, json["error"] == nil, validID else {
            return error(-32600, "Invalid JSON-RPC request")
        }
        guard json["params"] == nil || json["params"] is [String: Any],
              params["_meta"] == nil || params["_meta"] is [String: Any] else {
            return error(-32602, "Expected object parameters and metadata")
        }
        if modern, let failure = validateMetadata() { return failure }
        if let nameKey {
            guard let name = params[nameKey] as? String, !name.isEmpty else {
                return error(-32602, "Missing or invalid \(nameKey)")
            }
        }
        if modern, nameKey != nil || headers["mcp-name"] != nil {
            let field = nameKey ?? (params["uri"] != nil ? "uri" : "name")
            guard let name = params[field] as? String, let header = headers["mcp-name"],
                  let decoded = Self.decodeName(header), decoded.utf8.elementsEqual(name.utf8) else {
                return error(-32020, "Missing or mismatched Mcp-Name")
            }
        }
        if method == "tools/call", let arguments = params["arguments"], !(arguments is [String: Any]) {
            return error(-32602, "Expected an object for tool arguments")
        }
        if let responses = params["inputResponses"], !(responses is [String: Any]) {
            return error(-32602, "Invalid inputResponses")
        }
        if let state = params["requestState"], !(state is String) {
            return error(-32602, "Invalid requestState")
        }
        return nil
    }

    private func validateMetadata() -> Response? {
        guard let headerVersion = headers["mcp-protocol-version"], !headerVersion.isEmpty,
              headerVersion.utf8.allSatisfy({ (0x21...0x7e).contains($0) }),
              headers["mcp-method"] == method, method.utf8.allSatisfy({ (0x21...0x7e).contains($0) }),
              nameKey == nil || headers["mcp-name"] != nil else {
            return error(-32020, "Missing or invalid MCP request headers")
        }
        if !MCPProtocol.supportedVersions.contains(headerVersion), meta[Self.versionKey] == nil {
            return unsupported(headerVersion)
        }
        guard let version = meta[Self.versionKey] as? String, !version.isEmpty else {
            return error(-32602, "Missing or invalid protocolVersion in params._meta")
        }
        guard headerVersion == version else {
            return error(-32020, "MCP-Protocol-Version does not match params._meta")
        }
        if version == MCPProtocol.legacyProtocolVersion {
            return error(-32602, "Legacy clients must use initialization-based requests")
        }
        guard version == MCPProtocol.protocolVersion else { return unsupported(version) }
        guard meta[Self.capabilitiesKey] is [String: Any] else {
            return error(-32602, "Missing or invalid clientCapabilities in params._meta")
        }
        if let info = meta[Self.clientKey] {
            guard let client = info as? [String: Any], client["name"] is String, client["version"] is String else {
                return error(-32602, "Invalid clientInfo in params._meta")
            }
        }
        return nil
    }

    private func unsupported(_ version: String) -> Response {
        error(-32022, "Unsupported protocol version",
              data: ["requested": version, "supported": MCPProtocol.supportedVersions])
    }

    private static func decodeName(_ value: String) -> String? {
        let prefix = "=?base64?"
        guard value.hasPrefix(prefix), value.hasSuffix("?=") else {
            return value.utf8.allSatisfy { (0x20...0x7e).contains($0) || $0 == 9 } ? value : nil
        }
        let encoded = String(value.dropFirst(prefix.count).dropLast(2))
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func appResponse(_ reply: MCPAppReply) -> Response {
        switch reply {
        case .result(let data):
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return error(-32603, "Invalid application result")
            }
            return result(object)
        case let .error(code, message, data):
            let detail = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            return error(code, message, data: detail)
        }
    }

    func result(_ object: [String: Any]) -> Response {
        guard let id else { return error(-32600, "Missing request ID") }
        var result = object
        if modern {
            let type = result["resultType"] as? String ?? "complete"
            result["resultType"] = type
            var meta = result["_meta"] as? [String: Any] ?? [:]
            meta["io.modelcontextprotocol/serverInfo"] = serverInfo
            result["_meta"] = meta
            if type == "complete", Self.cacheable.contains(method) {
                if result["ttlMs"] == nil { result["ttlMs"] = 0 }
                if result["cacheScope"] == nil { result["cacheScope"] = "private" }
            }
        }
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return error(-32603, "Unable to encode MCP response")
        }
        return Response(status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
    }

    func error(_ code: Int, _ message: String, data: [String: Any]? = nil) -> Response {
        let status: String
        switch code {
        case -32601 where modern: status = "404 Not Found"
        case -32603: status = "500 Internal Server Error"
        case -32700, -32600: status = "400 Bad Request"
        default: status = modern ? "400 Bad Request" : "200 OK"
        }
        var error: [String: Any] = ["code": code, "message": message]
        if let data { error["data"] = data }
        var payload: [String: Any] = ["jsonrpc": "2.0", "error": error]
        if let id { payload["id"] = id }
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return Response(status: status, contentType: "application/json; charset=utf-8", body: body)
    }
}
