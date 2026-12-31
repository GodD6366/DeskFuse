import CoreFoundation
import Foundation

public enum MCPProtocol {
    public static let protocolVersion = "2026-07-28"
    public static let legacyProtocolVersion = "2025-03-26"
    public static let supportedVersions = [protocolVersion, legacyProtocolVersion]
    public static let serverName = "deskfuse"
    private static let maximumOffset = 200_000 // ClipboardHistoryStore.search

    public static func toolsCatalog() -> [[String: Any]] {
        let categories = ["text", "image", "rich", "link", "file"]
        let filters: [String: [String: Any]] = [
            "category": ["type": "string", "enum": categories, "description": "按分类筛选（例如 image 只查图片与截图 OCR）"],
            "kind": ["type": "string", "enum": categories, "description": "category 的兼容别名"],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "每页条数（1-100，默认 20）"],
            "page": ["type": "integer", "minimum": 1, "maximum": maximumOffset + 1, "description": "页码（从 1 开始，默认 1）"],
            "offset": ["type": "integer", "minimum": 0, "maximum": maximumOffset, "description": "偏移量（传入 page 时自动按 (page-1)*limit 计算）"],
            "favorites": ["type": "boolean", "description": "是否仅返回收藏条目"],
            "list_id": ["type": "string", "description": "自定义列表 ID"],
        ]
        var search = filters
        search["query"] = ["type": "string", "description": "搜索关键词"]
        return [
            tool(
                name: "deskfuse_status",
                description: "查看本机 DeskFuse 运行状态、剪贴板历史统计、在线设备数、文件暂存抽屉数及局域网快传状态。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_doctor",
                description: "检查 DeskFuse 运行时、权限、配对设备链路、文件缓存与局域网服务的健康状况。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_devices_list",
                description: "列出所有已配对设备及其在线状态、传输协议（QUIC/TCP）、链路类型、延迟与文件传输可用性。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_clip_categories",
                description: "获取剪贴板历史的全部内容分类（text/image/rich/link/file）条目统计及用户自定义列表。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_clip_list",
                description: "按时间倒序分页列出剪贴板历史，默认每页 20 条，支持按分类（category/kind：text/image/rich/link/file）、页码（page）与收藏过滤。",
                properties: filters,
                required: []
            ),
            tool(
                name: "deskfuse_clip_search",
                description: "搜索跨设备剪贴板历史，同时匹配文本内容、文件名以及截图的本地 OCR 识别文字，默认每页 20 条，支持按分类筛选与分页。",
                properties: search,
                required: ["query"]
            ),
            tool(
                name: "deskfuse_clip_get",
                description: "读取指定剪贴板历史条目的完整正文、OCR 识别文字及关联文件路径（支持完整 UUID 或唯一前缀）。",
                properties: [
                    "id": ["type": "string", "description": "条目 UUID 或唯一前缀（至少 6 位）"],
                    "include_ocr": ["type": "boolean", "description": "是否包含图片 OCR 文本（默认 true）"],
                ],
                required: ["id"]
            ),
            tool(
                name: "deskfuse_clip_copy",
                description: "将指定历史条目重新写入系统剪贴板。",
                properties: [
                    "id": ["type": "string", "description": "条目 UUID 或唯一前缀"],
                ],
                required: ["id"]
            ),
            tool(
                name: "deskfuse_clip_push",
                description: "写入新文本到 DeskFuse 剪贴板历史，默认同时写入系统剪贴板并同步到已连接设备。",
                properties: [
                    "text": ["type": "string", "description": "要写入的 UTF-8 文本"],
                    "copy": ["type": "boolean", "description": "是否同时写入系统剪贴板（默认 true）"],
                ],
                required: ["text"]
            ),
            tool(
                name: "deskfuse_clip_export",
                description: "将指定图片或文本历史条目导出到本地文件路径。",
                properties: [
                    "id": ["type": "string", "description": "条目 UUID 或唯一前缀"],
                    "output_path": ["type": "string", "description": "目标文件或目录路径"],
                ],
                required: ["id", "output_path"]
            ),
            tool(
                name: "deskfuse_send_files",
                description: "将本机文件或文件夹直接发送到已配对在线设备的「下载」目录，不改变剪贴板。",
                properties: [
                    "paths": ["type": "array", "items": ["type": "string"], "description": "本地文件或文件夹绝对路径列表"],
                    "to": ["type": "string", "description": "目标设备名称或 ID 前缀"],
                ],
                required: ["paths", "to"]
            ),
            tool(
                name: "deskfuse_shelf_list",
                description: "列出文件暂存抽屉中的当前条目。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_shelf_add",
                description: "向文件暂存抽屉添加本地文件或文件夹。",
                properties: [
                    "paths": ["type": "array", "items": ["type": "string"], "description": "要添加的本地路径列表"],
                ],
                required: ["paths"]
            ),
            tool(
                name: "deskfuse_shelf_remove",
                description: "从文件暂存抽屉移除指定路径。",
                properties: [
                    "paths": ["type": "array", "items": ["type": "string"], "description": "要移除的本地路径列表"],
                ],
                required: ["paths"]
            ),
            tool(
                name: "deskfuse_shelf_clear",
                description: "清空文件暂存抽屉。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_shelf_send",
                description: "将文件暂存抽屉中的全部可用文件发送给指定在线设备。",
                properties: [
                    "to": ["type": "string", "description": "目标设备名称或 ID 前缀"],
                ],
                required: ["to"]
            ),
            tool(
                name: "deskfuse_share_status",
                description: "查看局域网手机扫码快传服务状态与可用访问 URL。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_share_start",
                description: "开启局域网手机扫码快传并返回局域网访问 URL。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_share_stop",
                description: "关闭局域网手机扫码快传服务。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_update_status",
                description: "查看本机与已配对设备的版本关系、自动更新对端开关及推送状态。",
                properties: [:],
                required: []
            ),
            tool(
                name: "deskfuse_update_push",
                description: "将本机较新版本推送给指定旧设备或全部较旧在线设备进行自动更新。",
                properties: [
                    "to": ["type": "string", "description": "目标设备名称或 ID 前缀；省略则推送给所有版本较旧的在线设备"],
                ],
                required: []
            ),
            tool(
                name: "deskfuse_update_auto",
                description: "开启或关闭「自动更新对端版本」开关。",
                properties: [
                    "enabled": ["type": "boolean", "description": "true 开启自动推送更新给较旧对端，false 关闭"],
                ],
                required: ["enabled"]
            ),
        ]
    }

    // JSONSerialization bridges both JSON booleans and numbers as NSNumber.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    // Validate the small schema subset used by DeskFuse's built-in tools before
    // applying defaults. In particular an invalid optional target cannot mean "all".
    private static func validate(name: String, arguments: [String: Any]) throws {
        guard let tool = toolsCatalog().first(where: { $0["name"] as? String == name }),
              let schema = tool["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: [String: Any]],
              let required = schema["required"] as? [String] else {
            throw MCPDispatchError.unknownTool(name)
        }
        for key in required where arguments[key] == nil {
            throw MCPDispatchError.invalidArguments("缺少必填参数 \(key)")
        }
        for (key, value) in arguments {
            guard let spec = properties[key] else {
                throw MCPDispatchError.invalidArguments("工具收到未声明的参数。")
            }
            let invalid = MCPDispatchError.invalidArguments("参数 \(key) 的类型或取值不正确。")
            switch spec["type"] as? String {
            case "integer":
                guard let n = integer(value), n >= (spec["minimum"] as? Int ?? 0),
                      n <= (spec["maximum"] as? Int ?? Int.max) else { throw invalid }
            case "boolean":
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw invalid }
            case "string":
                guard let text = value as? String, !text.isEmpty else { throw invalid }
                if key != "text", text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw invalid }
                if let choices = spec["enum"] as? [String], !choices.contains(text) { throw invalid }
                if key == "output_path", text.utf8.contains(0) { throw invalid }
            case "array":
                guard let paths = value as? [String], !paths.isEmpty,
                      paths.allSatisfy({ !$0.utf8.contains(0) && ($0.hasPrefix("/") || $0.hasPrefix("~/")) }) else {
                    throw invalid
                }
            default: throw invalid
            }
        }
    }

    public static func parseToolCall(name: String, arguments: [String: Any]) throws -> CLIAction {
        try validate(name: name, arguments: arguments)
        func stringArg(_ key: String) -> String? {
            arguments[key] as? String
        }
        func boolArg(_ key: String, default value: Bool) -> Bool {
            if let v = arguments[key] as? Bool { return v }
            return value
        }
        func stringArrayArg(_ key: String) -> [String]? {
            arguments[key] as? [String]
        }

        switch name {
        case "deskfuse_status":
            return .status
        case "deskfuse_doctor":
            return .doctor
        case "deskfuse_devices_list":
            return .devicesList
        case "deskfuse_clip_categories":
            return .clipCategories
        case "deskfuse_clip_list", "deskfuse_clip_search":
            let limit = integer(arguments["limit"]) ?? 20
            var offset = integer(arguments["offset"]) ?? 0
            if let page = integer(arguments["page"]) {
                guard page - 1 <= maximumOffset / limit else { throw MCPDispatchError.invalidArguments("页码过大。") }
                offset = (page - 1) * limit
            }
            return .clipList(
                query: stringArg("query"),
                limit: limit,
                offset: offset,
                kind: stringArg("category") ?? stringArg("kind"),
                favoritesOnly: boolArg("favorites", default: false),
                listID: stringArg("list_id")
            )
        case "deskfuse_clip_get":
            guard let id = stringArg("id"), !id.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 id")
            }
            return .clipGet(id: id, includeOCR: boolArg("include_ocr", default: true))
        case "deskfuse_clip_copy":
            guard let id = stringArg("id"), !id.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 id")
            }
            return .clipCopy(id: id)
        case "deskfuse_clip_push":
            guard let text = stringArg("text"), !text.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 text")
            }
            return .clipPush(text: text, copyToClipboard: boolArg("copy", default: true))
        case "deskfuse_clip_export":
            guard let id = stringArg("id"), !id.isEmpty,
                  let outputPath = stringArg("output_path"), !outputPath.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 id 或 output_path")
            }
            return .clipExport(id: id, outputPath: outputPath)
        case "deskfuse_send_files":
            guard let paths = stringArrayArg("paths"), !paths.isEmpty,
                  let to = stringArg("to"), !to.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 paths 或 to")
            }
            return .sendFiles(paths: paths, device: to)
        case "deskfuse_shelf_list":
            return .shelfList
        case "deskfuse_shelf_add":
            guard let paths = stringArrayArg("paths"), !paths.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 paths")
            }
            return .shelfAdd(paths: paths)
        case "deskfuse_shelf_remove":
            guard let paths = stringArrayArg("paths"), !paths.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 paths")
            }
            return .shelfRemove(paths: paths)
        case "deskfuse_shelf_clear":
            return .shelfClear
        case "deskfuse_shelf_send":
            guard let to = stringArg("to"), !to.isEmpty else {
                throw MCPDispatchError.invalidArguments("缺少必填参数 to")
            }
            return .shelfSend(device: to)
        case "deskfuse_share_status":
            return .shareStatus
        case "deskfuse_share_start":
            return .shareStart
        case "deskfuse_share_stop":
            return .shareStop
        case "deskfuse_update_status":
            return .updateStatus
        case "deskfuse_update_push":
            return .updatePush(device: stringArg("to"))
        case "deskfuse_update_auto":
            guard let enabled = arguments["enabled"] as? Bool else {
                throw MCPDispatchError.invalidArguments("缺少必填布尔参数 enabled")
            }
            return .updateAuto(enabled: enabled)
        default:
            throw MCPDispatchError.unknownTool(name)
        }
    }

    private static func tool(
        name: String,
        description: String,
        properties: [String: [String: Any]],
        required: [String]
    ) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required,
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }
}

public enum MCPDispatchError: LocalizedError, Sendable, Equatable {
    case unknownTool(String)
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name): "未知工具：\(name)"
        case .invalidArguments(let detail): detail
        }
    }
}
