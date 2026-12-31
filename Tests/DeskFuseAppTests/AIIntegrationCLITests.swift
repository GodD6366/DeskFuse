import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct AIIntegrationCLITests {
    @Test func credentialsStayLocalEvenWhenConcealedSyncIsAllowed() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        runtime.start()
        for _ in 0..<250 where !runtime.isReady && runtime.startupError == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let model = try #require(runtime.readyAIIntegration)
        final class TestBundle {}
        let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
        let session = try await HistorySession.open(
            directory: directory.appendingPathComponent("Capture"), ephemeralIdentity: true,
            clipboardWorkerExecutable: ClipboardCaptureWorkerClient.resolveExecutable(near: products.appendingPathComponent("DeskFuseClipboardWorker"))
        )
        for copy in [model.copyAPIKey, model.copyClaudeCodeMCPConfig,
                     model.copyCodexMCPConfig, model.copyGenericMCPConfig] {
            copy()
            #expect(board.string(forType: .string)?.contains(model.currentAPIKey) == true)
            #expect(board.types?.contains(NativeClipboardPublication.concealedType) == true)
            #expect(board.types?.contains(NativeClipboardPublication.transientType) == true)
            await #expect(throws: ClipboardCaptureError.ownPublication) {
                try await session.captureConcealed(pasteboardName: board.name.rawValue)
            }
            await #expect(throws: ClipboardCaptureError.sensitive) {
                try await session.capture(pasteboardName: board.name.rawValue)
            }
        }
        #expect(try await session.rowCount(query: "", favorites: false) == 0)
        model.copyMCPURL()
        #expect(board.string(forType: .string) == model.mcpURL)
        #expect(board.types?.contains(NativeClipboardPublication.originType) == false)
        _ = try await session.capture(pasteboardName: board.name.rawValue)
        try await session.close()
        try await runtime.close()
    }

    @Test
    func p0CLIHandlersWorkEndToEndAgainstAppRuntime() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("df-cli-app-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let runtime = AppRuntime(directory: tempDir, board: board, ephemeral: true)
        runtime.start()
        for _ in 0..<120 where !runtime.isReady && runtime.startupError == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(runtime.isReady, "runtime failed to start: \(runtime.startupError ?? "timeout")")

        // 1. status & doctor & devices
        let statusResp = await AppCLIRequestHandler.handle(CLIRequest(action: .status), runtime: runtime)
        #expect(statusResp.ok)
        guard case .status(let status) = statusResp.result else {
            Issue.record("expected status")
            return
        }
        #expect(status.ready)

        let doctorResp = await AppCLIRequestHandler.handle(CLIRequest(action: .doctor), runtime: runtime)
        #expect(doctorResp.ok)

        let devicesResp = await AppCLIRequestHandler.handle(CLIRequest(action: .devicesList), runtime: runtime)
        #expect(devicesResp.ok)

        // 2. clip push / search / get / copy / export
        let pushResp = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipPush(text: "DeskFuse CLI P0 smoke text", copyToClipboard: true)),
            runtime: runtime
        )
        #expect(pushResp.ok)
        guard case .clipAction(let pushed) = pushResp.result else {
            Issue.record("expected clipAction")
            return
        }
        #expect(pushed.copied)

        let searchResp = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipList(query: "smoke text", limit: 10, offset: 0, kind: "text", favoritesOnly: false, listID: nil)),
            runtime: runtime
        )
        #expect(searchResp.ok)
        guard case .clipList(let list) = searchResp.result else {
            Issue.record("expected clipList")
            return
        }
        #expect(list.total >= 1)
        #expect(list.limit == 10)
        #expect(list.page == 1)
        #expect(list.category == "text")
        #expect(list.entries.contains { $0.id == pushed.id })

        // Category alias & pagination metadata & categories endpoint
        let linkPush = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipPush(text: "https://deskfuse.godd.cc/docs", copyToClipboard: false)),
            runtime: runtime
        )
        #expect(linkPush.ok)
        let linksOnlyResp = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipList(query: nil, limit: 20, offset: 0, kind: "链接", favoritesOnly: false, listID: nil)),
            runtime: runtime
        )
        #expect(linksOnlyResp.ok)
        guard case .clipList(let linksList) = linksOnlyResp.result else {
            Issue.record("expected link clipList")
            return
        }
        #expect(linksList.category == "link")
        #expect(linksList.limit == 20)
        #expect(linksList.entries.count == 1)
        #expect(!linksList.hasMore)

        let categoriesResp = await AppCLIRequestHandler.handle(CLIRequest(action: .clipCategories), runtime: runtime)
        #expect(categoriesResp.ok)
        guard case .clipCategories(let categories) = categoriesResp.result else {
            Issue.record("expected clipCategories")
            return
        }
        #expect(categories.total >= 2)
        #expect(categories.categories.first(where: { $0.id == "link" })?.count == 1)

        // Automatic peer update toggle & status via CLI handler
        let updateAutoOn = await AppCLIRequestHandler.handle(CLIRequest(action: .updateAuto(enabled: true)), runtime: runtime)
        #expect(updateAutoOn.ok)
        guard case .updateStatus(let enabledStatus) = updateAutoOn.result else {
            Issue.record("expected updateStatus")
            return
        }
        #expect(enabledStatus.automaticPeerUpdate)
        #expect(runtime.preferences.automaticPeerUpdate)

        let updateAutoOff = await AppCLIRequestHandler.handle(CLIRequest(action: .updateAuto(enabled: false)), runtime: runtime)
        #expect(updateAutoOff.ok)
        #expect(!runtime.preferences.automaticPeerUpdate)

        let prefix = String(pushed.id.prefix(8))
        let getResp = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipGet(id: prefix, includeOCR: true)),
            runtime: runtime
        )
        #expect(getResp.ok)
        guard case .clipDetail(let detail) = getResp.result else {
            Issue.record("expected clipDetail")
            return
        }
        #expect(detail.text == "DeskFuse CLI P0 smoke text")

        let exportURL = tempDir.appendingPathComponent("exported.txt")
        let exportResp = await AppCLIRequestHandler.handle(
            CLIRequest(action: .clipExport(id: prefix, outputPath: exportURL.path)),
            runtime: runtime
        )
        #expect(exportResp.ok)
        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(exportedText == "DeskFuse CLI P0 smoke text")

        // 3. shelf add / list / remove / clear
        runtime.updatePreferences { $0.fileShelfEnabled = true }
        let sampleFile = tempDir.appendingPathComponent("sample.txt")
        try Data("hello shelf".utf8).write(to: sampleFile)
        let shelfAdd = await AppCLIRequestHandler.handle(
            CLIRequest(action: .shelfAdd(paths: [sampleFile.path])),
            runtime: runtime
        )
        #expect(shelfAdd.ok)
        guard case .shelf(let addedShelf) = shelfAdd.result else {
            Issue.record("expected shelf")
            return
        }
        #expect(addedShelf.entries.count == 1)
        #expect(addedShelf.entries[0].name == "sample.txt")

        runtime.updatePreferences { $0.fileShelfEnabled = false }
        let blockedActions: [CLIAction] = [.shelfList, .shelfClear, .shelfRemove(paths: [sampleFile.path]),
                                          .shelfAdd(paths: [sampleFile.path]), .shelfSend(device: "B")]
        for action in blockedActions {
            let response = await AppCLIRequestHandler.handle(CLIRequest(action: action), runtime: runtime)
            #expect(!response.ok && response.error?.code == .unavailable)
        }
        #expect(runtime.fileShelf.shelf.urls == [sampleFile.standardizedFileURL])
        runtime.updatePreferences { $0.fileShelfEnabled = true }
        let shelfClear = await AppCLIRequestHandler.handle(CLIRequest(action: .shelfClear), runtime: runtime)
        #expect(shelfClear.ok)
        guard case .shelf(let clearedShelf) = shelfClear.result else {
            Issue.record("expected shelf")
            return
        }
        #expect(clearedShelf.entries.isEmpty)

        // 4. share status
        let shareStatus = await AppCLIRequestHandler.handle(CLIRequest(action: .shareStatus), runtime: runtime)
        #expect(shareStatus.ok)

        // 5. Real HTTP MCP & CLI round-trip via AIIntegrationModel
        await runtime.aiIntegration.setServiceEnabledAndWait(true, persist: false)
        #expect(runtime.aiIntegration.serviceRunning)
        let baseURL = runtime.aiIntegration.baseURL
        let mcpURL = runtime.aiIntegration.mcpURL
        let apiKey = runtime.aiIntegration.currentAPIKey
        let secretPayload = "super-secret-token-should-not-leak-in-timeline"

        let (cliStatusResp, cliPushResp, cliFailResp, mcpOK) = try await Task.detached {
            let client = NativeCLIHTTPClient(timeoutSeconds: 5)
            let sResp = try client.sendOnce(CLIRequest(action: .status), baseURL: baseURL, apiKey: apiKey)
            let pResp = try client.sendOnce(
                CLIRequest(action: .clipPush(text: secretPayload, copyToClipboard: false)),
                baseURL: baseURL,
                apiKey: apiKey
            )
            let fResp = try client.sendOnce(
                CLIRequest(action: .clipGet(id: "nonexistent-id-0000", includeOCR: false)),
                baseURL: baseURL,
                apiKey: apiKey
            )

            // Also call via MCP JSON-RPC endpoint
            let cfg = URLSessionConfiguration.ephemeral
            cfg.connectionProxyDictionary = [:]
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }
            var req = URLRequest(url: URL(string: mcpURL)!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.setValue("ClaudeCode/1.0", forHTTPHeaderField: "User-Agent")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 9,
                "method": "tools/call",
                "params": ["name": "deskfuse_status", "arguments": [:]],
            ])
            let (data, resp) = try await session.data(for: req)
            let okStatus = (resp as? HTTPURLResponse)?.statusCode == 200
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let isErr = ((parsed?["result"] as? [String: Any])?["isError"] as? Bool) ?? true
            return (sResp, pResp, fResp, okStatus && !isErr)
        }.value

        #expect(cliStatusResp.ok)
        #expect(cliPushResp.ok)
        #expect(!cliFailResp.ok)
        #expect(mcpOK)

        // Verify call timeline captured all 4 invocations (MCP + CLI) without leaking clipboard text.
        #expect(runtime.aiIntegration.callTimeline.count >= 4)
        let newest = runtime.aiIntegration.callTimeline[0]
        let second = runtime.aiIntegration.callTimeline[1]
        let third = runtime.aiIntegration.callTimeline[2]
        let fourth = runtime.aiIntegration.callTimeline[3]
        #expect(newest.source == .mcp)
        #expect(newest.command == "status")
        #expect(newest.caller?.displayLabel == "Claude Code (MCP)")
        #expect(second.source == .cli)
        #expect(second.command == "clip.get")
        #expect(!second.ok)
        #expect(second.errorCode == .notFound)
        #expect(third.source == .cli)
        #expect(third.command == "clip.push")
        #expect(third.ok)
        #expect(!third.summary.contains(secretPayload))
        #expect(fourth.source == .cli)
        #expect(fourth.command == "status")

        runtime.aiIntegration.clearTimeline()
        #expect(runtime.aiIntegration.callTimeline.isEmpty)

        // 6. Verify AI Integration page renders cleanly inside MainWindowController and collapsed sidebar top bar receives clicks
        let controller = MainWindowController(runtime: runtime)
        let window = try #require(controller.window)
        controller.state.page = .ai
        #expect(controller.state.page == .ai)
        controller.state.sidebarVisible = false
        let windowFrameView = try #require(window.contentView?.superview)
        windowFrameView.layoutSubtreeIfNeeded()
        windowFrameView.displayIfNeeded()
        let expandSidebarCenter = NSPoint(
            x: DFMetrics.trafficLightsInset + DFMetrics.compactControlHeight / 2,
            y: window.frame.height - 15
        )
        #expect(windowFrameView.hitTest(expandSidebarCenter) is NSHostingView<MainShellView>)
        window.close()

        try await runtime.close()
        #expect(!runtime.aiIntegration.serviceRunning)
    }
}
