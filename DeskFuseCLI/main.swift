import Darwin
import DeskFuseCore
import Foundation

private enum CLIUsageError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}

private struct ParsedCommand {
    let action: CLIAction
    let json: Bool
    let apiURL: String?
    let apiKey: String?
}

private enum DeskFuseCLI {
    static let usageText = """
    deskfuse — DeskFuse 本地命令行工具

    用法:
      deskfuse <command> [options]

    命令:
      status                                查看运行状态、剪贴板统计与在线设备数
      doctor                                检查运行时、权限、设备链路与服务健康
      devices [list]                        列出已配对设备与实时连接状态

      clip categories                       查看各分类（文字/图片/富文本/链接/文件）及列表统计
      clip list [options]                   按分类分页列出剪贴板历史（默认每页 20 条）
      clip search <query> [options]         按分类分页搜索文本、文件名与图片 OCR 文字
      clip images|texts|links|files|rich    按分类快速查询（每页默认 20 条，支持 --page）
      clip get <id> [--no-ocr]              查看条目全文、OCR 与文件路径（支持 ID 前缀）
      clip copy <id>                        将历史条目重新写入系统剪贴板
      clip push [text] [--no-copy]          写入文本到历史并复制（省略 text 时读取 stdin）
      clip export <id> <output-path>        导出图片或文本条目到本地文件

      send <path...> --to <device>          发送本地文件/文件夹到可信设备「下载」目录
      transfer status <transferId>          按传输编号查询对端接收回执

      shelf list                            查看文件暂存抽屉
      shelf add <path...>                   添加文件到暂存抽屉
      shelf remove <path...>                从暂存抽屉移除文件
      shelf clear                           清空暂存抽屉
      shelf send --to <device>              发送暂存抽屉中全部可用文件到指定设备

      share status | start | stop           查看或启停局域网手机扫码快传

      update status                         查看本机与对端版本关系及自动更新状态
      update push [<device> | --all]        推送本机较新版本给指定或全部较旧在线设备
      update auto on | off                  开启或关闭「自动更新对端版本」

    剪贴板分类与分页选项:
      -c, --category <cat>                  按分类过滤：text / image / rich / link / file（支持中文与 --kind）
      -p, --page <N>                        页码（从 1 开始，默认 1）
      -n, --limit <N>                       每页条数（1-100，默认 20）
      --offset <N>                          自定义偏移量（未传 --page 时生效）
      --favorites                           仅显示收藏条目
      --list <list-id>                      按自定义列表过滤

    全局选项:
      --json                                输出结构化 JSON（推荐供脚本与 AI 技能使用）
      --url <http://127.0.0.1:port>         指定本地 HTTP 服务地址（也可设置 DESKFUSE_API_URL）
      --api-key <key>                       指定本地 API Key（也可设置 DESKFUSE_API_KEY）
      -h, --help                            显示帮助信息
      -v, --version                         显示版本信息
    """

    static func run(arguments: [String]) -> Int32 {
        let rawArgs = Array(arguments.dropFirst())
        if rawArgs.isEmpty || rawArgs.contains("-h") || rawArgs.contains("--help") || rawArgs.first == "help" {
            print(usageText)
            return 0
        }
        if rawArgs.first == "-v" || rawArgs.first == "--version" || rawArgs.first == "version" {
            let json = rawArgs.contains("--json")
            if json {
                print("{\"cli\":\"deskfuse\",\"protocolVersion\":\(CLIProtocol.version)}")
            } else {
                print("deskfuse CLI (protocol v\(CLIProtocol.version))")
            }
            return 0
        }

        let parsed: ParsedCommand
        do {
            parsed = try parse(rawArgs)
        } catch {
            printError(error.localizedDescription, json: rawArgs.contains("--json"), code: .invalidRequest)
            return 2
        }

        let client = NativeCLIHTTPClient()
        let response: CLIResponse
        do {
            response = try client.send(
                CLIRequest(action: parsed.action),
                explicitBaseURL: parsed.apiURL,
                explicitAPIKey: parsed.apiKey
            )
        } catch {
            printError(error.localizedDescription, json: parsed.json, code: .unavailable)
            return 1
        }

        if parsed.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(response), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return response.ok ? 0 : 1
        }

        if !response.ok {
            let err = response.error
            fputs("错误 [\(err?.code.rawValue ?? "error")]: \(err?.message ?? "未知错误")\n", stderr)
            return 1
        }

        guard let result = response.result else {
            return 0
        }
        renderHuman(result)
        return 0
    }

    private static func parse(_ args: [String]) throws -> ParsedCommand {
        var json = false
        var apiURL: String?
        var apiKey: String?
        var rest: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--json" {
                json = true
                i += 1
            } else if arg == "--url" {
                guard i + 1 < args.count else { throw CLIUsageError.message("--url 缺少地址参数。") }
                apiURL = args[i + 1]
                i += 2
            } else if arg.hasPrefix("--url=") {
                apiURL = String(arg.dropFirst("--url=".count))
                i += 1
            } else if arg == "--api-key" {
                guard i + 1 < args.count else { throw CLIUsageError.message("--api-key 缺少密钥参数。") }
                apiKey = args[i + 1]
                i += 2
            } else if arg.hasPrefix("--api-key=") {
                apiKey = String(arg.dropFirst("--api-key=".count))
                i += 1
            } else {
                rest.append(arg)
                i += 1
            }
        }

        guard let command = rest.first else {
            throw CLIUsageError.message("缺少子命令。运行 deskfuse --help 查看用法。")
        }
        let tail = Array(rest.dropFirst())

        let action: CLIAction
        switch command {
        case "status":
            guard tail.isEmpty else { throw CLIUsageError.message("status 不接受额外参数。") }
            action = .status
        case "doctor":
            guard tail.isEmpty else { throw CLIUsageError.message("doctor 不接受额外参数。") }
            action = .doctor
        case "devices":
            if tail.isEmpty || (tail.count == 1 && tail[0] == "list") {
                action = .devicesList
            } else {
                throw CLIUsageError.message("未知 devices 子命令：\(tail.joined(separator: " "))")
            }
        case "clip":
            action = try parseClip(tail)
        case "send":
            action = try parseSend(tail)
        case "transfer":
            guard tail.count == 2, tail[0] == "status", UUID(uuidString: tail[1]) != nil else {
                throw CLIUsageError.message("用法：deskfuse transfer status <transferId>")
            }
            action = .transferStatus(id: tail[1])
        case "shelf":
            action = try parseShelf(tail)
        case "share":
            action = try parseShare(tail)
        case "update":
            action = try parseUpdate(tail)
        default:
            throw CLIUsageError.message("未知命令：\(command)。运行 deskfuse --help 查看用法。")
        }

        return ParsedCommand(action: action, json: json, apiURL: apiURL, apiKey: apiKey)
    }

    private static func parseClip(_ args: [String]) throws -> CLIAction {
        guard let sub = args.first else {
            throw CLIUsageError.message("clip 缺少子命令（categories / list / search / images / texts / links / files / rich / get / copy / push / export）。")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "categories", "kinds", "lists":
            guard rest.isEmpty else { throw CLIUsageError.message("clip \(sub) 不接受额外参数。") }
            return .clipCategories
        case "list":
            return try parseClipQuery(initialQuery: nil, initialCategory: nil, args: rest)
        case "image", "images", "图片":
            return try parseClipQuery(initialQuery: nil, initialCategory: "image", args: rest)
        case "text", "texts", "文字":
            return try parseClipQuery(initialQuery: nil, initialCategory: "text", args: rest)
        case "link", "links", "链接":
            return try parseClipQuery(initialQuery: nil, initialCategory: "link", args: rest)
        case "file", "files", "文件":
            return try parseClipQuery(initialQuery: nil, initialCategory: "file", args: rest)
        case "rich", "富文本":
            return try parseClipQuery(initialQuery: nil, initialCategory: "rich", args: rest)
        case "search":
            guard let query = rest.first, !query.hasPrefix("-") else {
                throw CLIUsageError.message("clip search 需要提供搜索关键字。")
            }
            return try parseClipQuery(initialQuery: query, initialCategory: nil, args: Array(rest.dropFirst()))
        case "get":
            var id: String?
            var includeOCR = true
            for token in rest {
                if token == "--no-ocr" {
                    includeOCR = false
                } else if token.hasPrefix("-") {
                    throw CLIUsageError.message("clip get 不支持选项：\(token)")
                } else if id == nil {
                    id = token
                } else {
                    throw CLIUsageError.message("clip get 多余参数：\(token)")
                }
            }
            guard let id else { throw CLIUsageError.message("clip get 需要条目 ID。") }
            return .clipGet(id: id, includeOCR: includeOCR)
        case "copy":
            guard rest.count == 1, !rest[0].hasPrefix("-") else {
                throw CLIUsageError.message("用法：deskfuse clip copy <id>")
            }
            return .clipCopy(id: rest[0])
        case "push":
            var copyToClipboard = true
            var positional: [String] = []
            for token in rest {
                if token == "--no-copy" {
                    copyToClipboard = false
                } else if token.hasPrefix("-") {
                    throw CLIUsageError.message("clip push 不支持选项：\(token)")
                } else {
                    positional.append(token)
                }
            }
            let text: String
            if !positional.isEmpty {
                text = positional.joined(separator: " ")
            } else if isatty(STDIN_FILENO) == 0 {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                text = String(decoding: data, as: UTF8.self)
            } else {
                throw CLIUsageError.message("clip push 需要文本参数或通过 stdin 管道输入。")
            }
            guard !text.isEmpty else {
                throw CLIUsageError.message("clip push 收到空文本。")
            }
            return .clipPush(text: text, copyToClipboard: copyToClipboard)
        case "export":
            guard rest.count == 2 else {
                throw CLIUsageError.message("用法：deskfuse clip export <id> <output-path>")
            }
            return .clipExport(id: rest[0], outputPath: resolvePath(rest[1]))
        default:
            throw CLIUsageError.message("未知 clip 子命令：\(sub)")
        }
    }

    private static func parseClipQuery(initialQuery: String?, initialCategory: String?, args: [String]) throws -> CLIAction {
        var query = initialQuery
        var limit = 20
        var offset: Int?
        var page: Int?
        var kind = initialCategory
        var favoritesOnly = false
        var listID: String?

        var i = 0
        while i < args.count {
            let token = args[i]
            switch token {
            case "--limit", "-n":
                guard i + 1 < args.count, let value = Int(args[i + 1]), value > 0 else {
                    throw CLIUsageError.message("\(token) 需要正整数参数。")
                }
                limit = value
                i += 2
            case "--page", "-p":
                guard i + 1 < args.count, let value = Int(args[i + 1]), value > 0 else {
                    throw CLIUsageError.message("\(token) 需要正整数页码（从 1 开始）。")
                }
                page = value
                i += 2
            case "--offset":
                guard i + 1 < args.count, let value = Int(args[i + 1]), value >= 0 else {
                    throw CLIUsageError.message("--offset 需要非负整数参数。")
                }
                offset = value
                i += 2
            case "--category", "-c", "--kind", "-k":
                guard i + 1 < args.count else { throw CLIUsageError.message("\(token) 缺少分类值。") }
                kind = args[i + 1]
                i += 2
            case "--favorites", "--fav":
                favoritesOnly = true
                i += 1
            case "--list":
                guard i + 1 < args.count else { throw CLIUsageError.message("--list 缺少列表 ID。") }
                listID = args[i + 1]
                i += 2
            case "--query", "-q":
                guard i + 1 < args.count else { throw CLIUsageError.message("\(token) 缺少关键字。") }
                query = args[i + 1]
                i += 2
            default:
                if token.hasPrefix("--category=") {
                    kind = String(token.dropFirst("--category=".count))
                    i += 1
                } else if token.hasPrefix("--kind=") {
                    kind = String(token.dropFirst("--kind=".count))
                    i += 1
                } else if token.hasPrefix("--page="), let value = Int(token.dropFirst("--page=".count)), value > 0 {
                    page = value
                    i += 1
                } else if token.hasPrefix("--limit="), let value = Int(token.dropFirst("--limit=".count)), value > 0 {
                    limit = value
                    i += 1
                } else {
                    throw CLIUsageError.message("未知选项：\(token)")
                }
            }
        }
        let clampedLimit = max(1, min(limit, 100))
        let resolvedOffset: Int
        if let page {
            resolvedOffset = (page - 1) * clampedLimit
        } else {
            resolvedOffset = offset ?? 0
        }
        return .clipList(
            query: query,
            limit: clampedLimit,
            offset: resolvedOffset,
            kind: kind,
            favoritesOnly: favoritesOnly,
            listID: listID
        )
    }

    private static func parseSend(_ args: [String]) throws -> CLIAction {
        var device: String?
        var paths: [String] = []
        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--to" || token == "-t" {
                guard i + 1 < args.count else { throw CLIUsageError.message("\(token) 缺少目标设备参数。") }
                device = args[i + 1]
                i += 2
            } else if token.hasPrefix("--to=") {
                device = String(token.dropFirst("--to=".count))
                i += 1
            } else if token.hasPrefix("-") {
                throw CLIUsageError.message("send 不支持选项：\(token)")
            } else {
                paths.append(resolvePath(token))
                i += 1
            }
        }
        guard !paths.isEmpty else {
            throw CLIUsageError.message("用法：deskfuse send <path...> --to <device>")
        }
        guard let device, !device.isEmpty else {
            throw CLIUsageError.message("请使用 --to <device> 指定目标设备。")
        }
        return .sendFiles(paths: paths, device: device)
    }

    private static func parseShelf(_ args: [String]) throws -> CLIAction {
        guard let sub = args.first else {
            throw CLIUsageError.message("shelf 缺少子命令（list / add / remove / clear / send）。")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list":
            guard rest.isEmpty else { throw CLIUsageError.message("shelf list 不接受额外参数。") }
            return .shelfList
        case "add":
            guard !rest.isEmpty else { throw CLIUsageError.message("用法：deskfuse shelf add <path...>") }
            return .shelfAdd(paths: rest.map(resolvePath))
        case "remove", "rm":
            guard !rest.isEmpty else { throw CLIUsageError.message("用法：deskfuse shelf remove <path...>") }
            return .shelfRemove(paths: rest.map(resolvePath))
        case "clear":
            guard rest.isEmpty else { throw CLIUsageError.message("shelf clear 不接受额外参数。") }
            return .shelfClear
        case "send":
            var device: String?
            var i = 0
            while i < rest.count {
                let token = rest[i]
                if token == "--to" || token == "-t" {
                    guard i + 1 < rest.count else { throw CLIUsageError.message("\(token) 缺少目标设备参数。") }
                    device = rest[i + 1]
                    i += 2
                } else if token.hasPrefix("--to=") {
                    device = String(token.dropFirst("--to=".count))
                    i += 1
                } else {
                    throw CLIUsageError.message("shelf send 不支持参数：\(token)")
                }
            }
            guard let device, !device.isEmpty else {
                throw CLIUsageError.message("用法：deskfuse shelf send --to <device>")
            }
            return .shelfSend(device: device)
        default:
            throw CLIUsageError.message("未知 shelf 子命令：\(sub)")
        }
    }

    private static func parseShare(_ args: [String]) throws -> CLIAction {
        guard let sub = args.first else {
            return .shareStatus
        }
        guard args.count == 1 else {
            throw CLIUsageError.message("用法：deskfuse share status | start | stop")
        }
        switch sub {
        case "status", "url": return .shareStatus
        case "start", "on": return .shareStart
        case "stop", "off": return .shareStop
        default:
            throw CLIUsageError.message("未知 share 子命令：\(sub)")
        }
    }

    private static func parseUpdate(_ args: [String]) throws -> CLIAction {
        guard let sub = args.first else {
            return .updateStatus
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "status":
            guard rest.isEmpty else { throw CLIUsageError.message("update status 不接受额外参数。") }
            return .updateStatus
        case "push":
            if rest.isEmpty || (rest.count == 1 && rest[0] == "--all") {
                return .updatePush(device: nil)
            }
            if rest.count == 2, rest[0] == "--to" || rest[0] == "-t" {
                return .updatePush(device: rest[1])
            }
            if rest.count == 1, rest[0].hasPrefix("--to=") {
                return .updatePush(device: String(rest[0].dropFirst("--to=".count)))
            }
            if rest.count == 1, !rest[0].hasPrefix("-") {
                return .updatePush(device: rest[0])
            }
            throw CLIUsageError.message("用法：deskfuse update push [<device> | --to <device> | --all]")
        case "auto":
            guard rest.count == 1 else {
                throw CLIUsageError.message("用法：deskfuse update auto on | off")
            }
            switch rest[0].lowercased() {
            case "on", "true", "1", "enable": return .updateAuto(enabled: true)
            case "off", "false", "0", "disable": return .updateAuto(enabled: false)
            default:
                throw CLIUsageError.message("update auto 参数应为 on 或 off。")
            }
        default:
            throw CLIUsageError.message("未知 update 子命令：\(sub)（可选：status / push / auto）")
        }
    }

    private static func resolvePath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return cwd.appendingPathComponent(expanded).standardizedFileURL.path
    }

    private static func printError(_ message: String, json: Bool, code: CLIErrorCode) {
        if json {
            let response = CLIResponse.failure(code, message: message)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(response), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            fputs("错误: \(message)\n", stderr)
        }
    }

    private static func renderHuman(_ result: CLIResult) {
        switch result {
        case .status(let s):
            print("\(s.appName) \(s.appVersion) [\(s.ready ? "就绪" : "初始化中")]")
            print("  Bundle:     \(s.bundleID)")
            print("  MCP URL:    \(s.mcpURL)")
            print("  剪贴板历史: \(s.historyEntries) 条（\(formatBytes(s.historyBytes))）")
            print("  配对设备:   在线 \(s.onlineDevices) / 共 \(s.pairedDevices) 台")
            print("  暂存抽屉:   \(s.shelfCount) 项")
            print("  局域网快传: \(s.lanShareRunning ? (s.lanShareAddress ?? "运行中") : "未开启")")

        case .doctor(let d):
            print("DeskFuse 健康诊断（\(d.healthy ? "正常" : "发现需要注意的项目")）")
            print("  版本: \(d.appVersion) | \(d.osVersion)")
            for check in d.checks {
                let tag: String = switch check.severity {
                case .ok: "[OK]"
                case .info: "[INFO]"
                case .warning: "[WARN]"
                case .error: "[ERR]"
                }
                print("  \(tag) \(check.title): \(check.detail)")
            }

        case .devicesList(let list):
            if list.devices.isEmpty {
                print("尚未配对任何设备。")
                return
            }
            for dev in list.devices {
                let state = dev.online ? "在线" : "离线"
                let rtt = dev.rttMs.map { "\($0)ms" } ?? "-"
                let files = dev.filesAvailable ? "可传文件" : "文件不可用"
                print("[\(state)] \(dev.name)  id=\(dev.id.prefix(12))  \(dev.status)  rtt=\(rtt)  剪贴板:\(dev.clipboardSync)  \(files)")
                if let err = dev.error, !err.isEmpty {
                    print("       异常: \(err)")
                }
            }

        case .clipList(let list):
            if list.entries.isEmpty {
                print("未找到匹配的剪贴板条目。")
                return
            }
            let catText = list.category.map { "分类: \($0)，" } ?? ""
            let moreText = list.hasMore ? "，还有更多（--page \(list.page + 1)）" : ""
            print("共匹配 \(list.total) 条（\(catText)第 \(list.page) 页，每页 \(list.limit) 条，显示 \(list.entries.count) 条\(moreText)）：")
            for item in list.entries {
                let fav = item.favorite ? "★ " : ""
                let ocr = item.ocrMatched ? " [OCR]" : ""
                let summary = (item.title.isEmpty ? item.preview : item.title)
                    .replacingOccurrences(of: "\n", with: " ")
                    .prefix(80)
                print("\(item.id.prefix(12))  [\(item.kind)]\(ocr)  \(fav)\(summary)")
            }

        case .clipCategories(let c):
            print("剪贴板分类统计（共 \(c.total) 条）：")
            for item in c.categories {
                print("  \(item.id.padding(toLength: 6, withPad: " ", startingAt: 0))  \(item.title)  \(item.count) 条")
            }
            if !c.lists.isEmpty {
                print("自定义列表（\(c.lists.count) 个）：")
                for list in c.lists {
                    print("  \(list.id)  \(list.name)  (\(list.count) 条)")
                }
            }

        case .clipDetail(let d):
            print("ID:       \(d.id)")
            print("类型:     \(d.kind)  收藏: \(d.favorite ? "是" : "否")  大小: \(formatBytes(Int64(d.byteCount)))")
            if !d.title.isEmpty { print("标题:     \(d.title)") }
            if let app = d.sourceAppID { print("来源应用: \(app)") }
            if !d.filePaths.isEmpty {
                print("文件路径:")
                for p in d.filePaths { print("  - \(p)") }
            }
            if let text = d.text, !text.isEmpty {
                print("--- 正文\(d.textTruncated ? "（已截断）" : "") ---")
                print(text)
            }
            if let ocr = d.recognizedText, !ocr.isEmpty {
                print("--- OCR 识别文字\(d.recognizedTruncated ? "（已截断）" : "") ---")
                print(ocr)
            }

        case .clipAction(let a):
            print(a.message)
            print("  ID: \(a.id)")
            if let path = a.outputPath {
                print("  路径: \(path)")
            }

        case .send(let s):
            print(s.message)
            for p in s.paths {
                print("  - \(p)")
            }

        case .transferStatus(let state):
            print("[\(state.status)] \(state.message)")

        case .shelf(let s):
            if let message = s.message {
                print(message)
            }
            if s.entries.isEmpty {
                print("文件暂存抽屉为空。")
            } else {
                for entry in s.entries {
                    let status = entry.isAvailable ? (entry.isDirectory ? "目录" : "文件") : "缺失"
                    print("[\(status)] \(entry.name)  (\(entry.path))")
                }
            }

        case .share(let s):
            if s.running {
                print("局域网手机快传：运行中")
                if let addr = s.selectedAddress {
                    print("  推荐地址: \(addr)")
                }
                for addr in s.addresses where addr != s.selectedAddress {
                    print("  其他地址: \(addr)")
                }
                if s.activeTasks > 0 {
                    print("  活跃上传: \(s.activeTasks)")
                }
            } else {
                print("局域网手机快传：未开启")
                if let err = s.error {
                    print("  提示: \(err)")
                }
            }

        case .updateStatus(let u):
            print("DeskFuse 版本与对端更新")
            print("  本机版本:     \(u.localVersion)（通道: \(u.channel)\(u.allowsPeerSharing ? "，支持推送" : "，不支持推送")）")
            print("  自动更新对端: \(u.automaticPeerUpdate ? "已开启" : "未开启")")
            if u.peers.isEmpty {
                print("  已配对设备:   无")
            } else {
                for peer in u.peers {
                    let online = peer.online ? "在线" : "离线"
                    let ver = peer.version ?? "未知版本"
                    let pushing = peer.pushing ? " [推送中]" : ""
                    print("  [\(online)] \(peer.name)  \(ver)  关系:\(peer.relation)\(pushing)")
                    if let msg = peer.message, !msg.isEmpty {
                        print("         \(msg)")
                    }
                }
            }

        case .updatePush(let p):
            print(p.message)
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

exit(DeskFuseCLI.run(arguments: CommandLine.arguments))
