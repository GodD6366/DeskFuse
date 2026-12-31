import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// One service instance per listener. No request inherits another client's capabilities.
@MainActor
final class DeskFuseMCPService {
    private weak var runtime: AppRuntime?
    private var stopped = false
    private let approvals = MCPSendApprovals()
    private static let selectionPrefix = "deskfuse://selection/"
    private static let view = Bundle.module.url(forResource: "DeskFuseTransfer", withExtension: "html", subdirectory: "Resources")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    init(runtime: AppRuntime) { self.runtime = runtime }

    var active: Bool { !stopped && runtime?.isStopping == false }

    func stop() {
        stopped = true
        approvals.stop()
    }

    func scope(for token: String) -> String? {
        guard active else { return nil }
        return runtime?.aiIntegration.selectionStore.scope(for: token)
    }

    func handle(_ request: MCPAppRequest) async -> MCPAppReply? {
        guard active, let runtime else { return .invalid("本机服务已停止。") }
        guard let params = (try? JSONSerialization.jsonObject(with: request.params)) as? MCPObject else {
            return .invalid("无法读取调用参数。")
        }
        let scope = request.scope
        let store = runtime.aiIntegration.selectionStore
        let ids = store.selectionIDs(scope: scope)
        if let scope, !ids.contains(scope) { return .invalid("选区授权已失效。") }
        let features = MCPClientFeatures(params, modern: request.modern)
        let viewAvailable = scope == nil && Self.view != nil
        let apps = features.appsEnabled && viewAvailable
        let recipes = DeskFuseRecipe.allCases.filter { scope == nil || $0 == .report }
        let started = ContinuousClock.now
        let result: MCPAppReply
        var command = request.method
        var category = CLICallRecord.Category.system
        var summary = "调用 MCP 功能"
        switch request.method {
        case "server/discover":
            var extensions: MCPObject = [MCPClientFeatures.skills: MCPObject()]
            if scope == nil { extensions[MCPClientFeatures.tasks] = MCPObject() }
            if viewAvailable { extensions[MCPClientFeatures.ui] = ["mimeTypes": [MCPClientFeatures.mime]] }
            let capabilities: MCPObject = [
                "tools": MCPObject(), "resources": MCPObject(), "prompts": MCPObject(), "extensions": extensions,
            ]
            return .json([
                "supportedVersions": MCPProtocol.supportedVersions, "capabilities": capabilities,
                "instructions": scope == nil
                    ? "只访问用户指定的资料。发送后请查询传输回执。"
                    : "仅可读取本次选区和保存一次草稿。授权到期或写回后需重新选择。",
                "ttlMs": 60_000, "cacheScope": "private",
            ])
        case "tools/list":
            var tools = scope == nil ? MCPProtocol.toolsCatalog() : []
            for tool in DeskFuseMCPTool.allCases where scope == nil || tool.selectionOnly {
                tools.append(tool.definition(apps: apps))
            }
            return .json(["tools": tools, "ttlMs": 0, "cacheScope": "private"])
        case "prompts/list":
            return .json(["prompts": recipes.map(\.prompt)])
        case "prompts/get":
            guard let name = params["name"] as? String, let recipe = recipes.first(where: { $0.rawValue == name }),
                  let arguments = params["arguments"] as? [String: String],
                  let input = arguments[recipe.argument], !input.isEmpty, input.utf8.count <= 2048 else {
                return .invalid("请选择可用模板并提供所需参数。")
            }
            if recipe == .report, !ids.contains(input) { return .invalid("请在 DeskFuse 中重新授权选区。") }
            let text = recipe.instructions + "\n\n" + recipe.argument + " = " + input
            return .json(["description": recipe.title, "messages": [
                ["role": "user", "content": ["type": "text", "text": text]] as MCPObject,
            ]])
        case "resources/templates/list":
            return .json(["resourceTemplates": [MCPObject]()])
        case "resources/list":
            var resources = ids.map {
                ["uri": Self.selectionPrefix + $0, "name": "本次授权的文字与 OCR", "mimeType": "text/plain"]
            }
            if features.skillsEnabled {
                resources += recipes.map { ["uri": $0.uri, "name": $0.title, "mimeType": "text/markdown"] }
            }
            if apps {
                resources.append(["uri": MCPClientFeatures.viewURI, "name": "跨设备文件传输", "mimeType": MCPClientFeatures.mime])
            }
            return .json(["resources": resources, "cacheScope": "private", "ttlMs": 0])
        case "resources/read":
            guard let uri = params["uri"] as? String else { return .invalid("请提供资源 URI。") }
            let content: MCPObject
            if let id = ids.first(where: { Self.selectionPrefix + $0 == uri }),
               let text = store.text(id: id, scope: scope) {
                content = ["uri": uri, "mimeType": "text/plain", "text": text]
                summary = "读取本次授权的文字与 OCR"
                category = .clipboard
            } else if features.skillsEnabled, let recipe = recipes.first(where: { $0.uri == uri }) {
                content = ["uri": uri, "mimeType": "text/markdown", "text": recipe.markdown]
                summary = "读取技能「\(recipe.title)」"
            } else if apps, uri == MCPClientFeatures.viewURI, let html = Self.view {
                content = ["uri": uri, "mimeType": MCPClientFeatures.mime, "text": html]
                summary = "打开传输面板"
            } else {
                return .invalid("资源不可用或已超出授权范围。")
            }
            result = .json(["contents": [content], "cacheScope": "private", "ttlMs": 0])
        case "skills/list", "skills/get":
            guard features.skillsEnabled else { return .missingExtension(MCPClientFeatures.skills) }
            if request.method == "skills/list" {
                return .json(["skills": recipes.map(\.manifest)])
            }
            guard let uri = params["uri"] as? String, let recipe = recipes.first(where: { $0.uri == uri }) else {
                return .invalid("找不到对应的技能。")
            }
            return .json(["skill": recipe.manifest])
        case "tasks/get", "tasks/update", "tasks/cancel":
            guard scope == nil else { return .invalid("选区凭据无法访问传输任务。") }
            guard features.tasksEnabled else { return .missingExtension(MCPClientFeatures.tasks) }
            category = .files
            summary = request.method == "tasks/cancel" ? "请求取消传输" : "查询或更新传输任务"
            result = await runtime.aiIntegration.transferStore.task(method: request.method, params: params)
        case "tools/call":
            guard let name = params["name"] as? String else { return .invalid("缺少工具名称。") }
            let tool = DeskFuseMCPTool(rawValue: name)
            if scope != nil, tool?.selectionOnly != true {
                return .invalid("此凭据仅允许读取本次选区并写回草稿。")
            }
            let args = params["arguments"] as? MCPObject ?? [:]
            let sends = tool == .images || name == "deskfuse_send_files" || name == "deskfuse_shelf_send"
            if !sends, params["inputResponses"] != nil || params["requestState"] != nil {
                return .invalid("本工具不接受发送确认。")
            }
            if let tool, !tool.accepts(args) { return .toolFailure("参数不符合工具定义。请检查类型、长度和取值范围。") }
            command = name
            if sends {
                category = .files
                summary = "处理跨设备发送请求"
                result = await approvals.send(name: name, args: args, params: params, features: features,
                                              requestID: request.requestID, runtime: runtime)
            } else if let tool {
                summary = tool.title
                switch tool {
                case .read:
                    category = .clipboard
                    guard let id = args["selectionId"] as? String, let text = store.text(id: id, scope: scope) else {
                        return .toolFailure("选区已失效或未获授权。")
                    }
                    result = .tool(["selectionId": id, "text": text])
                case .draft:
                    category = .clipboard
                    guard let id = args["selectionId"] as? String, let text = args["text"] as? String,
                          store.saveDraft(id: id, text: text, scope: scope) else {
                        return .toolFailure("无法写入草稿。请检查选区授权和内容大小。")
                    }
                    result = .tool(["saved": true, "message": "草稿已保存在 DeskFuse，等待本机预览。"])
                case .find:
                    category = .clipboard
                    result = await Self.find(args, apps: apps, runtime: runtime)
                case .diagnose:
                    result = Self.diagnose(args, runtime: runtime)
                case .status:
                    category = .files
                    guard let id = args["transferId"] as? String,
                          let state = runtime.aiIntegration.transferStore.status(id: id) else {
                        return .toolFailure("传输编号未知或已过期，无法确认送达。")
                    }
                    result = .tool(state.object)
                case .images: return .invalid("图片发送需要确认。")
                case .workflow:
                    guard let title = args["name"] as? String, let steps = args["steps"] as? [MCPObject] else {
                        return .toolFailure("请提供工作流名称与处理步骤。")
                    }
                    if let issue = AIWorkflowDraft.present(runtime: runtime, name: title, steps: steps) {
                        return .toolFailure(issue)
                    }
                    result = .tool(["message": "草稿已在本机打开，请预览后决定是否保存。工作流尚未启用。"])
                }
            } else {
                // The core only dispatches the existing CLI tools for a primary credential.
                return nil
            }
        default: return nil
        }

        guard active else { return .invalid("本机服务已停止。") }
        let elapsed = started.duration(to: .now).components
        let duration = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        var ok = false
        if case let .result(data) = result,
           let object = (try? JSONSerialization.jsonObject(with: data)) as? MCPObject {
            ok = object["isError"] as? Bool != true
            if object["resultType"] as? String == "input_required" { summary = "等待用户确认发送" }
            if object["resultType"] as? String == "task" { summary = "已创建传输任务，等待回执" }
        }
        runtime.aiIntegration.recordCall(CLICallRecord(
            durationMs: duration, source: .mcp, command: command, category: category, summary: summary,
            ok: ok, errorCode: ok ? nil : .invalidRequest, caller: request.caller
        ))
        return result
    }
}
