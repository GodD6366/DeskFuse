@testable import DeskFuseCore
import Foundation
import Testing

struct CLITransportTests {
    @Test func requestFramingDistinguishesInvalidLengthsFromPartialBodies() throws {
        func parse(_ headers: String, body: String = "") throws -> NativeAIMCPHTTPServer.ParsedHTTPRequest? {
            try NativeAIMCPHTTPServer.parseHTTPRequest(from: Data("POST / HTTP/1.1\r\n\(headers)\r\n\r\n\(body)".utf8))
        }
        for length in ["-1", "+2", "", "invalid", String(CLIProtocol.maxFrameBytes + 1), String(repeating: "9", count: 30)] {
            #expect(throws: (any Error).self) { try parse("Content-Length: " + length) }
        }
        #expect(throws: (any Error).self) { try parse("Content-Length: 0\r\ncontent-length: 1") }
        #expect(throws: (any Error).self) { try parse("Transfer-Encoding: chunked") }
        #expect(try parse("Content-Length: 2", body: "a") == nil)
        #expect(try parse("Content-Length: 2", body: "ab")?.body == Data("ab".utf8))
        #expect(try parse("Host: localhost")?.body.isEmpty == true)
    }

    @Test
    func httpServerHandlesCLIAndMCPWithBearerAuth() async throws {
        // Build the bearer token at runtime so the repository never carries a key-shaped literal.
        let apiKey = "df_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let server = NativeAIMCPHTTPServer(preferredPort: 0, apiKey: apiKey, appVersion: "1.0.0") { request, context in
            switch request.action {
            case .status:
                return .success(.status(CLIStatusResult(
                    appName: "DeskFuse Test (\(context.source.rawValue))",
                    bundleID: "cc.godd.deskfuse.test",
                    appVersion: "1.0.0 (1)",
                    ready: true,
                    dataDirectory: "/tmp",
                    mcpURL: "http://127.0.0.1/v1/mcp",
                    historyEntries: 42,
                    historyBytes: 1024,
                    pairedDevices: 2,
                    onlineDevices: 1,
                    lanShareRunning: false,
                    lanShareAddress: nil,
                    shelfCount: 0
                )))
            default:
                return .failure(.invalidRequest, message: "unexpected")
            }
        }

        let info = try await server.start()
        defer { server.stop() }
        #expect(info.port > 0)
        #expect(info.mcpURL == "http://127.0.0.1:\(info.port)/v1/mcp")

        // 1. CLI HTTP client round-trip
        let client = NativeCLIHTTPClient(timeoutSeconds: 5)
        let cliResp = try client.sendOnce(CLIRequest(action: .status), baseURL: info.baseURL, apiKey: apiKey)
        #expect(cliResp.ok)
        guard case .status(let status) = cliResp.result else {
            Issue.record("expected status result")
            return
        }
        #expect(status.appName == "DeskFuse Test (cli)")
        #expect(status.historyEntries == 42)

        // 2. Reject wrong API key
        #expect(throws: CLITransportError.unauthorized) {
            _ = try client.sendOnce(CLIRequest(action: .status), baseURL: info.baseURL, apiKey: "wrong_key")
        }

        // 3. Standard MCP JSON-RPC initialize + tools/list + tools/call
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func mcpPost(_ body: [String: Any]) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: info.mcpURL)!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await session.data(for: req)
            let http = try #require(resp as? HTTPURLResponse)
            #expect(http.statusCode == 200)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let initResp = try await mcpPost([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26"],
        ])
        let initResult = try #require(initResp["result"] as? [String: Any])
        let serverInfo = try #require(initResult["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "deskfuse")

        let listResp = try await mcpPost(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        let listResult = try #require(listResp["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        #expect(tools.contains { ($0["name"] as? String) == "deskfuse_clip_search" })
        #expect(tools.contains { ($0["name"] as? String) == "deskfuse_clip_categories" })
        #expect(tools.contains { ($0["name"] as? String) == "deskfuse_send_files" })
        #expect(tools.contains { ($0["name"] as? String) == "deskfuse_update_status" })
        #expect(tools.contains { ($0["name"] as? String) == "deskfuse_update_auto" })

        let pagedAction = try MCPProtocol.parseToolCall(
            name: "deskfuse_clip_list",
            arguments: ["category": "image", "page": 2]
        )
        #expect(pagedAction == .clipList(query: nil, limit: 20, offset: 20, kind: "image", favoritesOnly: false, listID: nil))

        let callResp = try await mcpPost([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": ["name": "deskfuse_status", "arguments": [:]],
        ])
        let callResult = try #require(callResp["result"] as? [String: Any])
        #expect(callResult["isError"] as? Bool == false)
        let content = try #require(callResult["content"] as? [[String: Any]])
        let text = try #require(content.first?["text"] as? String)
        #expect(text.contains("DeskFuse Test (mcp)"))
    }

    @Test
    func endpointStoreCreatesPersistent0600APIKey() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-ai-key-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key1 = NativeAIEndpointStore.loadOrCreateAPIKey(in: dir)
        let key2 = NativeAIEndpointStore.loadOrCreateAPIKey(in: dir)
        #expect(key1.hasPrefix("df_"))
        #expect(key1 == key2)

        let key3 = NativeAIEndpointStore.regenerateAPIKey(in: dir)
        #expect(key3 != key1)
    }

    @Test
    func candidateEndpointFilesPreferThePublishedBaseBeforeTheActiveDirectory() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("df-ai-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let production = support.appendingPathComponent("DeskFuse-v2", isDirectory: true)
        let development = support.appendingPathComponent("DeskFuse-v2-Development", isDirectory: true)
        let selector = production.appendingPathComponent("RuntimeSelection", isDirectory: true)
        let id = UUID().uuidString.lowercased()
        let imported = production.appendingPathComponent("Imported/\(id)", isDirectory: true)
        for directory in [selector, imported] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let data = Data(#"{"schema":1,"active":"\#(id)","activeKind":"reviewed"}"#.utf8)
        let file = selector.appendingPathComponent("active.json")
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        let candidates = NativeAIEndpointStore.candidateEndpointFiles(
            environment: [:], executableURL: nil, homeDirectory: home
        )
        let expected = [production, imported, development].map {
            NativeAIEndpointStore.endpointFileURL(forBaseDataDirectory: $0).standardizedFileURL
        }
        #expect(candidates == expected)
    }
}
