import ApplicationServices
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
enum AppCLIRequestHandler {
    static func handle(_ request: CLIRequest, runtime: AppRuntime) async -> CLIResponse {
        guard request.version == CLIProtocol.version else {
            return .failure(.invalidRequest, message: "不支持的 CLI 协议版本：\(request.version)")
        }
        guard !runtime.isStopping else {
            return .failure(.unavailable, message: "DeskFuse 正在退出。")
        }

        if !runtime.preferencesLoaded || !runtime.preferences.fileShelfAvailable {
            switch request.action {
            case .shelfList, .shelfAdd, .shelfRemove, .shelfClear, .shelfSend:
                let message = runtime.preferencesLoaded ? "文件暂存抽屉已关闭。请在设置中启用暂存抽屉和局域网传输。" : "正在读取暂存抽屉设置，请稍后再试。"
                return .failure(.unavailable, message: message)
            default: break
            }
        }

        switch request.action {
        case .status:
            return await handleStatus(runtime: runtime)
        case .doctor:
            return await handleDoctor(runtime: runtime)
        case .devicesList:
            return handleDevicesList(runtime: runtime)
        case .clipList(let query, let limit, let offset, let kind, let favoritesOnly, let listID):
            return await handleClipList(
                runtime: runtime,
                query: query,
                limit: limit,
                offset: offset,
                kind: kind,
                favoritesOnly: favoritesOnly,
                listID: listID
            )
        case .clipCategories:
            return await handleClipCategories(runtime: runtime)
        case .clipGet(let id, let includeOCR):
            return await handleClipGet(runtime: runtime, idQuery: id, includeOCR: includeOCR)
        case .clipCopy(let id):
            return await handleClipCopy(runtime: runtime, idQuery: id)
        case .clipPush(let text, let copyToClipboard):
            return await handleClipPush(runtime: runtime, text: text, copyToClipboard: copyToClipboard)
        case .clipExport(let id, let outputPath):
            return await handleClipExport(runtime: runtime, idQuery: id, outputPath: outputPath)
        case .sendFiles(let paths, let device):
            return await handleSendFiles(runtime: runtime, paths: paths, deviceQuery: device)
        case .shelfList:
            return await handleShelfList(runtime: runtime)
        case .shelfAdd(let paths):
            return await handleShelfAdd(runtime: runtime, paths: paths)
        case .shelfRemove(let paths):
            return await handleShelfRemove(runtime: runtime, paths: paths)
        case .shelfClear:
            return await handleShelfClear(runtime: runtime)
        case .shelfSend(let device):
            return await handleShelfSend(runtime: runtime, deviceQuery: device)
        case .shareStatus:
            return handleShareStatus(runtime: runtime)
        case .shareStart:
            return await handleShareToggle(runtime: runtime, enabled: true)
        case .shareStop:
            return await handleShareToggle(runtime: runtime, enabled: false)
        case .updateStatus:
            return handleUpdateStatus(runtime: runtime)
        case .updatePush(let device):
            return handleUpdatePush(runtime: runtime, deviceQuery: device)
        case .updateAuto(let enabled):
            return handleUpdateAuto(runtime: runtime, enabled: enabled)
        }
    }

    // MARK: - Status & Doctor

    private static func appVersionString() -> String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }

    private static func handleStatus(runtime: AppRuntime) async -> CLIResponse {
        let stats = try? await runtime.session?.statistics()
        let peers = runtime.devices?.peers ?? []
        let onlineCount = runtime.devices?.sessions.filter(\.mainActive).count ?? 0
        let result = CLIStatusResult(
            appName: NativeAppIdentity.displayName,
            bundleID: NativeAppIdentity.currentBundleID,
            appVersion: appVersionString(),
            ready: runtime.isReady,
            dataDirectory: runtime.directory.path,
            mcpURL: runtime.aiIntegration.mcpURL,
            historyEntries: stats?.entries ?? 0,
            historyBytes: Int64(stats?.localBytes ?? 0),
            pairedDevices: peers.count,
            onlineDevices: onlineCount,
            lanShareRunning: runtime.lanWeb.running,
            lanShareAddress: runtime.lanWeb.liveAddress,
            shelfCount: runtime.fileShelf.shelf.urls.count
        )
        return .success(.status(result))
    }

    private static func handleDoctor(runtime: AppRuntime) async -> CLIResponse {
        var checks: [CLIDoctorCheck] = []

        if let startupError = runtime.startupError {
            checks.append(.init(id: "runtime", severity: .error, title: "本机数据未能打开", detail: startupError))
        } else if runtime.isReady {
            checks.append(.init(id: "runtime", severity: .ok, title: "本机运行时", detail: "已就绪（\(runtime.directory.path)）"))
        } else {
            checks.append(.init(id: "runtime", severity: .warning, title: "本机运行时", detail: "正在初始化中"))
        }

        if let prefError = runtime.preferencesError {
            checks.append(.init(id: "preferences", severity: .warning, title: "设置持久化", detail: prefError))
        } else {
            checks.append(.init(id: "preferences", severity: .ok, title: "设置持久化", detail: "正常"))
        }

        if let transferError = runtime.transferLibraryError {
            checks.append(.init(id: "transfer_library", severity: .warning, title: "文件传输缓存", detail: transferError))
        } else if runtime.transfers != nil {
            checks.append(.init(id: "transfer_library", severity: .ok, title: "文件传输缓存", detail: "已就绪"))
        }

        let axTrusted = AXIsProcessTrusted()
        checks.append(.init(
            id: "accessibility",
            severity: axTrusted ? .ok : .info,
            title: "辅助功能权限",
            detail: axTrusted ? "已授权" : "未授权（仅键鼠共享与部分自动化需要）"
        ))

        if let devices = runtime.devices {
            if devices.peers.isEmpty {
                checks.append(.init(id: "devices", severity: .info, title: "已配对设备", detail: "尚未配对其他设备"))
            } else {
                let online = devices.sessions.filter(\.mainActive).count
                checks.append(.init(id: "devices", severity: .ok, title: "已配对设备", detail: "共 \(devices.peers.count) 台，在线 \(online) 台"))
            }
            if let error = devices.discoveryError {
                checks.append(.init(id: "discovery", severity: .warning, title: "设备发现", detail: error))
            }
            if let error = devices.connectionError {
                checks.append(.init(id: "connection", severity: .warning, title: "设备连接", detail: error))
            }
            if let error = devices.inputError {
                checks.append(.init(id: "input", severity: .warning, title: "键鼠共享", detail: error))
            }
            for peer in devices.peers {
                guard let session = devices.session(for: peer), session.mainActive,
                      let error = session.clipboardError ?? session.transferError ?? session.inputError ?? session.audioError
                else { continue }
                checks.append(.init(id: "peer.\(peer.deviceID.fingerprint.prefix(8))", severity: .warning, title: "设备 \(peer.name)", detail: error))
            }
        } else {
            checks.append(.init(id: "devices", severity: .info, title: "设备协调器", detail: "尚未启动"))
        }

        if let lanError = runtime.lanWeb.error {
            checks.append(.init(id: "lan_web", severity: .warning, title: "局域网手机快传", detail: lanError))
        } else if runtime.lanWeb.running {
            checks.append(.init(id: "lan_web", severity: .ok, title: "局域网手机快传", detail: runtime.lanWeb.liveAddress ?? "运行中"))
        }

        let healthy = !checks.contains { $0.severity == .error || $0.severity == .warning }
        return .success(.doctor(CLIDoctorResult(
            healthy: healthy,
            appVersion: appVersionString(),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            checks: checks
        )))
    }

    // MARK: - Devices

    private static func handleDevicesList(runtime: AppRuntime) -> CLIResponse {
        let devices = runtime.devices
        let summaries: [CLIDeviceSummary] = (devices?.peers ?? []).map { peer in
            let session = devices?.session(for: peer)
            let transport: String? = if let mode = session?.mainSnapshot?.transport {
                mode == .quic ? "quic" : "tcp"
            } else {
                nil
            }
            let error = session?.mainError ?? session?.transferError ?? session?.clipboardError
            return CLIDeviceSummary(
                id: peer.deviceID.fingerprint,
                name: peer.name,
                online: session?.mainActive == true,
                status: session?.mainStatus ?? "尚未连接",
                transport: transport,
                routeKind: session?.activeRouteDisplayKind,
                remoteEndpoint: session?.activeRemoteEndpoint,
                rttMs: session?.controlRoundTripMilliseconds,
                clipboardSync: session?.clipboardSyncStatus ?? "不可用",
                filesAvailable: session?.filesAvailable == true,
                error: error
            )
        }
        return .success(.devicesList(CLIDevicesListResult(
            localDeviceID: devices?.localFingerprint ?? "",
            devices: summaries
        )))
    }

    // MARK: - Clipboard

    private static func normalizeClipCategory(_ raw: String) -> HistoryKind? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "text", "texts", "txt", "文字", "文本":
            return .text
        case "image", "images", "img", "photo", "photos", "picture", "screenshot", "图片", "截图":
            return .image
        case "rich", "rtf", "html", "富文本":
            return .rich
        case "link", "links", "url", "urls", "链接":
            return .link
        case "file", "files", "文件":
            return .file
        default:
            return HistoryKind(rawValue: key)
        }
    }

    private static func handleClipCategories(runtime: AppRuntime) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        do {
            let counts = try await session.kindCounts()
            let lists = try await session.lists()
            let categories = HistoryKind.allCases.map { kind in
                CLIClipCategoryCount(id: kind.rawValue, title: kind.title, count: counts.count(kind))
            }
            let listSummaries = lists.map {
                CLIClipListSummary(id: $0.id, name: $0.name, count: $0.memberCount)
            }
            return .success(.clipCategories(CLIClipCategoriesResult(
                total: counts.total,
                categories: categories,
                lists: listSummaries
            )))
        } catch {
            return .failure(.internalError, message: "读取剪贴板分类失败：\(HistoryPresentation.recovery(error))")
        }
    }

    private static func handleClipList(
        runtime: AppRuntime,
        query: String?,
        limit: Int,
        offset: Int,
        kind: String?,
        favoritesOnly: Bool,
        listID: String?
    ) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        let parsedKind: HistoryKind?
        if let kind, !kind.isEmpty {
            guard let resolved = normalizeClipCategory(kind) else {
                return .failure(.invalidRequest, message: "不支持的分类：\(kind)。可选值：text（文字）、image（图片）、rich（富文本）、link（链接）、file（文件）。")
            }
            parsedKind = resolved
        } else {
            parsedKind = nil
        }

        let clampedLimit = max(1, min(limit, 100))
        let clampedOffset = max(0, offset)
        let queryText = query ?? ""
        do {
            let total = try await session.rowCount(
                query: queryText,
                favorites: favoritesOnly,
                listID: listID,
                kind: parsedKind
            )
            let rows = try await session.rows(
                query: queryText,
                favorites: favoritesOnly,
                limit: clampedLimit,
                offset: clampedOffset,
                listID: listID,
                kind: parsedKind
            )
            let summaries = rows.map { entry in
                CLIClipEntrySummary(
                    id: entry.id.uuidString,
                    title: entry.title,
                    preview: entry.preview,
                    kind: HistoryCardKind.classify(entry).rawValue,
                    formats: entry.formats,
                    favorite: entry.favorite,
                    availability: entry.availability.rawValue,
                    lastUsedMilliseconds: entry.lastUsedMilliseconds,
                    sourceAppID: entry.sourceAppID,
                    sourceDeviceID: entry.sourceDeviceFingerprint,
                    byteCount: entry.byteCount,
                    textByteCount: entry.textByteCount,
                    recognizedPreview: entry.recognizedPreview,
                    ocrMatched: entry.ocrMatched,
                    listIDs: entry.listIDs
                )
            }
            return .success(.clipList(CLIClipListResult(
                total: total,
                limit: clampedLimit,
                offset: clampedOffset,
                category: parsedKind?.rawValue,
                entries: summaries
            )))
        } catch {
            return .failure(.internalError, message: "查询剪贴板历史失败：\(HistoryPresentation.recovery(error))")
        }
    }

    private static func handleClipGet(runtime: AppRuntime, idQuery: String, includeOCR: Bool) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        let resolved: HistoryEntry
        switch await resolveHistoryEntry(idQuery, session: session) {
        case .success(let entry):
            resolved = entry
        case .failure(let response):
            return response
        }

        do {
            let fileRef = try await session.fileReference(resolved.id)
            var filePaths: [String] = []
            if case .local(let urls) = fileRef {
                filePaths = urls.map(\.path)
            }

            if fileRef != nil {
                return .success(.clipDetail(CLIClipDetailResult(
                    id: resolved.id.uuidString,
                    title: resolved.title,
                    kind: HistoryCardKind.classify(resolved).rawValue,
                    formats: resolved.formats,
                    favorite: resolved.favorite,
                    lastUsedMilliseconds: resolved.lastUsedMilliseconds,
                    sourceAppID: resolved.sourceAppID,
                    sourceDeviceID: resolved.sourceDeviceFingerprint,
                    byteCount: resolved.byteCount,
                    text: resolved.preview,
                    textTruncated: false,
                    recognizedText: nil,
                    recognizedTruncated: false,
                    filePaths: filePaths
                )))
            }

            let detail = try await session.detail(resolved.id)
            return .success(.clipDetail(CLIClipDetailResult(
                id: resolved.id.uuidString,
                title: resolved.title,
                kind: HistoryCardKind.classify(resolved).rawValue,
                formats: resolved.formats,
                favorite: resolved.favorite,
                lastUsedMilliseconds: resolved.lastUsedMilliseconds,
                sourceAppID: resolved.sourceAppID,
                sourceDeviceID: resolved.sourceDeviceFingerprint,
                byteCount: resolved.byteCount,
                text: detail.text,
                textTruncated: detail.textTruncated,
                recognizedText: includeOCR ? detail.recognized?.text : nil,
                recognizedTruncated: includeOCR ? (detail.recognized?.truncated ?? false) : false,
                filePaths: filePaths
            )))
        } catch {
            return .failure(.internalError, message: "读取历史条目失败：\(HistoryPresentation.recovery(error))")
        }
    }

    private static func handleClipCopy(runtime: AppRuntime, idQuery: String) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        let resolved: HistoryEntry
        switch await resolveHistoryEntry(idQuery, session: session) {
        case .success(let entry):
            resolved = entry
        case .failure(let response):
            return response
        }

        do {
            try await runtime.copy(resolved.id)
            return .success(.clipAction(CLIClipActionResult(
                id: resolved.id.uuidString,
                copied: true,
                message: "已将条目 \(resolved.id.uuidString.prefix(8)) 写入剪贴板。"
            )))
        } catch {
            return .failure(.internalError, message: "写入剪贴板失败：\(HistoryPresentation.recovery(error))")
        }
    }

    private static func handleClipPush(runtime: AppRuntime, text: String, copyToClipboard: Bool) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        guard !text.isEmpty else {
            return .failure(.invalidRequest, message: "文本内容不能为空。")
        }
        do {
            let id = try await session.insertText(text, sourceAppID: NativeAppIdentity.currentBundleID)
            runtime.historyChanged()
            var copied = false
            if copyToClipboard {
                try await runtime.copy(id)
                copied = true
            }
            return .success(.clipAction(CLIClipActionResult(
                id: id.uuidString,
                copied: copied,
                byteCount: text.utf8.count,
                message: copied ? "已写入剪贴板并加入历史。" : "已加入剪贴板历史。"
            )))
        } catch {
            return .failure(.internalError, message: "写入剪贴板失败：\(HistoryPresentation.recovery(error))")
        }
    }

    private static func handleClipExport(runtime: AppRuntime, idQuery: String, outputPath: String) async -> CLIResponse {
        guard runtime.isReady, let session = runtime.session else {
            return .failure(.notReady, message: "剪贴板历史尚未就绪。")
        }
        let resolved: HistoryEntry
        switch await resolveHistoryEntry(idQuery, session: session) {
        case .success(let entry):
            resolved = entry
        case .failure(let response):
            return response
        }

        do {
            let payload = try await session.downloadPayload(for: resolved.id)
            let expanded = (outputPath as NSString).expandingTildeInPath
            var destination = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDir), isDir.boolValue {
                destination = destination.appendingPathComponent(payload.filename)
            } else {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try payload.data.write(to: destination, options: .atomic)
            return .success(.clipAction(CLIClipActionResult(
                id: resolved.id.uuidString,
                copied: false,
                outputPath: destination.path,
                byteCount: payload.data.count,
                message: "已导出到 \(destination.path)"
            )))
        } catch {
            return .failure(.ioError, message: "导出条目失败：\(error.localizedDescription)")
        }
    }

    private enum LookupOutcome<Value> {
        case success(Value)
        case failure(CLIResponse)
    }

    private static func resolveHistoryEntry(_ raw: String, session: HistorySession) async -> LookupOutcome<HistoryEntry> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.failure(.invalidRequest, message: "请提供历史条目 ID。"))
        }
        let normalized = trimmed.lowercased()
        let exactUUID = UUID(uuidString: trimmed)

        do {
            var offset = 0
            let pageSize = 200
            var matches: [HistoryEntry] = []
            while offset < 200_000 {
                let page = try await session.rows(query: "", favorites: false, limit: pageSize, offset: offset)
                if page.isEmpty { break }
                for entry in page {
                    if let exactUUID, entry.id == exactUUID {
                        return .success(entry)
                    }
                    if entry.id.uuidString.lowercased().hasPrefix(normalized) {
                        matches.append(entry)
                    }
                }
                if page.count < pageSize { break }
                offset += page.count
            }

            if matches.isEmpty {
                return .failure(.failure(.notFound, message: "未找到 ID 为 \(trimmed) 的剪贴板条目。"))
            }
            if matches.count > 1 {
                let samples = matches.prefix(5).map { String($0.id.uuidString.prefix(12)) }.joined(separator: ", ")
                return .failure(.failure(.ambiguous, message: "前缀 \(trimmed) 命中了多个条目（\(samples)），请提供更长的 ID。"))
            }
            return .success(matches[0])
        } catch {
            return .failure(.failure(.internalError, message: "查找历史条目失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - Files & Shelf

    private static func resolveFileSession(_ deviceQuery: String, runtime: AppRuntime) -> LookupOutcome<DevicesPeerSession> {
        guard runtime.preferences.isFeatureEnabled(.files) else {
            return .failure(.failure(.disabled, message: "文件传输功能已在设置中关闭。"))
        }
        guard let devices = runtime.devices else {
            return .failure(.failure(.notReady, message: "设备模块尚未就绪。"))
        }
        let query = deviceQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .failure(.failure(.invalidRequest, message: "请通过 --to 指定目标设备名称或 ID。"))
        }
        let lower = query.lowercased()

        let exact = devices.sessions.filter {
            $0.peer.deviceID.fingerprint.lowercased() == lower || $0.peer.name.lowercased() == lower
        }
        let candidates: [DevicesPeerSession]
        if !exact.isEmpty {
            candidates = exact
        } else {
            candidates = devices.sessions.filter {
                $0.peer.deviceID.fingerprint.lowercased().hasPrefix(lower) || $0.peer.name.lowercased().contains(lower)
            }
        }

        guard !candidates.isEmpty else {
            return .failure(.failure(.notFound, message: "未找到匹配“\(query)”的已配对设备。请先运行 deskfuse devices list 查看设备列表。"))
        }
        guard candidates.count == 1 else {
            let names = candidates.map { "\($0.peer.name) (\($0.peer.deviceID.fingerprint.prefix(8)))" }.joined(separator: ", ")
            return .failure(.failure(.ambiguous, message: "“\(query)”匹配到多台设备：\(names)。请提供更精确的设备名或 ID。"))
        }

        let target = candidates[0]
        guard target.mainActive, target.filesAvailable else {
            return .failure(.failure(.unavailable, message: "设备“\(target.peer.name)”当前离线或文件传输不可用（状态：\(target.mainStatus)）。"))
        }
        return .success(target)
    }

    private static func resolveLocalFileURLs(_ rawPaths: [String]) -> LookupOutcome<[URL]> {
        guard !rawPaths.isEmpty else {
            return .failure(.failure(.invalidRequest, message: "请至少提供一个文件路径。"))
        }
        let fm = FileManager.default
        var urls: [URL] = []
        for raw in rawPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            guard fm.fileExists(atPath: url.path) else {
                return .failure(.failure(.notFound, message: "文件不存在：\(url.path)"))
            }
            urls.append(url)
        }
        return .success(urls)
    }

    private static func handleSendFiles(runtime: AppRuntime, paths: [String], deviceQuery: String) async -> CLIResponse {
        let urls: [URL]
        switch resolveLocalFileURLs(paths) {
        case .success(let resolved): urls = resolved
        case .failure(let response): return response
        }

        let target: DevicesPeerSession
        switch resolveFileSession(deviceQuery, runtime: runtime) {
        case .success(let session): target = session
        case .failure(let response): return response
        }

        do {
            try await target.sendFiles(urls)
            return .success(.send(CLISendResult(
                deviceID: target.peer.deviceID.fingerprint,
                deviceName: target.peer.name,
                paths: urls.map(\.path),
                message: "已向 \(target.peer.name) 发送 \(urls.count) 项文件。"
            )))
        } catch {
            return .failure(.ioError, message: "发送文件失败：\(TransferConnection.recovery(error))")
        }
    }

    private static func currentShelfEntries(runtime: AppRuntime) async -> [CLIShelfEntry] {
        let entries = await runtime.fileShelf.shelf.refreshEntries()
        let fm = FileManager.default
        return entries.map { entry in
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: entry.url.path, isDirectory: &isDir)
            return CLIShelfEntry(
                path: entry.url.path,
                name: entry.url.lastPathComponent,
                isDirectory: exists && isDir.boolValue,
                isAvailable: entry.isAvailable
            )
        }
    }

    private static func handleShelfList(runtime: AppRuntime) async -> CLIResponse {
        let entries = await currentShelfEntries(runtime: runtime)
        return .success(.shelf(CLIShelfResult(entries: entries)))
    }

    private static func handleShelfAdd(runtime: AppRuntime, paths: [String]) async -> CLIResponse {
        let urls: [URL]
        switch resolveLocalFileURLs(paths) {
        case .success(let resolved): urls = resolved
        case .failure(let response): return response
        }
        runtime.fileShelf.add(urls)
        let entries = await currentShelfEntries(runtime: runtime)
        return .success(.shelf(CLIShelfResult(entries: entries, message: "已添加 \(urls.count) 项到文件暂存抽屉。")))
    }

    private static func handleShelfRemove(runtime: AppRuntime, paths: [String]) async -> CLIResponse {
        guard !paths.isEmpty else {
            return .failure(.invalidRequest, message: "请至少提供一个要移除的文件路径。")
        }
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        runtime.fileShelf.remove(urls)
        let entries = await currentShelfEntries(runtime: runtime)
        return .success(.shelf(CLIShelfResult(entries: entries, message: "已从文件暂存抽屉移除指定项目。")))
    }

    private static func handleShelfClear(runtime: AppRuntime) async -> CLIResponse {
        runtime.fileShelf.clear()
        return .success(.shelf(CLIShelfResult(entries: [], message: "已清空文件暂存抽屉。")))
    }

    private static func handleShelfSend(runtime: AppRuntime, deviceQuery: String) async -> CLIResponse {
        let target: DevicesPeerSession
        switch resolveFileSession(deviceQuery, runtime: runtime) {
        case .success(let session): target = session
        case .failure(let response): return response
        }
        let beforeEntries = await runtime.fileShelf.shelf.refreshEntries()
        let availablePaths = beforeEntries.filter(\.isAvailable).map(\.url.path)
        guard !availablePaths.isEmpty else {
            return .failure(.invalidRequest, message: "文件暂存抽屉为空或原文件不可用。")
        }
        await runtime.fileShelf.send(to: target)
        if let err = runtime.fileShelf.message {
            return .failure(.ioError, message: err)
        }
        return .success(.send(CLISendResult(
            deviceID: target.peer.deviceID.fingerprint,
            deviceName: target.peer.name,
            paths: availablePaths,
            message: "已将暂存抽屉中的 \(availablePaths.count) 项文件发送给 \(target.peer.name)。"
        )))
    }

    // MARK: - LAN Phone Quick Share

    private static func handleShareStatus(runtime: AppRuntime) -> CLIResponse {
        .success(.share(CLIShareStatusResult(
            enabled: runtime.lanWeb.enabled,
            running: runtime.lanWeb.running,
            selectedAddress: runtime.lanWeb.liveAddress,
            addresses: runtime.lanWeb.addresses,
            activeTasks: runtime.lanWeb.tasks.filter(\.isActive).count,
            error: runtime.lanWeb.error
        )))
    }

    private static func handleShareToggle(runtime: AppRuntime, enabled: Bool) async -> CLIResponse {
        guard runtime.preferences.isFeatureEnabled(.files) else {
            return .failure(.disabled, message: "文件传输功能已在设置中关闭，无法开启局域网手机快传。")
        }
        await runtime.lanWeb.setEnabledAndWait(enabled, persist: true)
        if enabled, !runtime.lanWeb.running {
            return .failure(.unavailable, message: runtime.lanWeb.error ?? "局域网手机快传未能启动。")
        }
        return handleShareStatus(runtime: runtime)
    }

    // MARK: - Peer Updates

    private static func handleUpdateStatus(runtime: AppRuntime) -> CLIResponse {
        let updates = runtime.updates
        let devices = runtime.devices
        let peers: [CLIUpdatePeerStatus] = (devices?.peers ?? []).map { peer in
            let peerID = peer.deviceID.fingerprint
            let session = devices?.session(for: peer)
            let relationValue: String
            let versionLabel: String?
            switch updates.relation(for: peerID) {
            case .none:
                relationValue = "unknown"
                versionLabel = nil
            case .peerNewer(let info):
                relationValue = "peer_newer"
                versionLabel = info.release.displayLabel
            case .localNewer(let info):
                relationValue = "local_newer"
                versionLabel = info.release.displayLabel
            case .same(let info):
                relationValue = "same"
                versionLabel = info.release.displayLabel
            case .incompatibleChannel(let info):
                relationValue = "incompatible_channel"
                versionLabel = info.release.displayLabel
            case .incompatibleArchitecture(let info):
                relationValue = "incompatible_architecture"
                versionLabel = info.release.displayLabel
            }
            return CLIUpdatePeerStatus(
                id: peerID,
                name: peer.name,
                online: session?.mainActive == true,
                version: versionLabel,
                relation: relationValue,
                pushing: updates.isPushing(to: peerID),
                message: updates.pushMessages[peerID]
            )
        }
        return .success(.updateStatus(CLIUpdateStatusResult(
            localVersion: updates.currentVersionLabel,
            channel: updates.channel.rawValue,
            allowsPeerSharing: updates.channel.allowsPeerSharing,
            automaticPeerUpdate: runtime.preferences.automaticPeerUpdate,
            olderPeerCount: updates.olderPeerCount,
            peers: peers
        )))
    }

    private static func handleUpdatePush(runtime: AppRuntime, deviceQuery: String?) -> CLIResponse {
        let updates = runtime.updates
        guard updates.channel.allowsPeerSharing, updates.currentRelease != nil else {
            return .failure(.unavailable, message: "当前安装版本（\(updates.channel.displayTitle)）不支持向对端推送更新。")
        }

        if let deviceQuery, !deviceQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let devices = runtime.devices else {
                return .failure(.notReady, message: "设备模块尚未就绪。")
            }
            let query = deviceQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let exact = devices.sessions.filter {
                $0.peer.deviceID.fingerprint.lowercased() == query || $0.peer.name.lowercased() == query
            }
            let candidates = exact.isEmpty
                ? devices.sessions.filter {
                    $0.peer.deviceID.fingerprint.lowercased().hasPrefix(query) || $0.peer.name.lowercased().contains(query)
                }
                : exact
            guard !candidates.isEmpty else {
                return .failure(.notFound, message: "未找到匹配“\(deviceQuery)”的已配对设备。")
            }
            guard candidates.count == 1 else {
                let names = candidates.map(\.peer.name).joined(separator: ", ")
                return .failure(.ambiguous, message: "“\(deviceQuery)”匹配到多台设备：\(names)。")
            }
            let target = candidates[0]
            let peerID = target.peer.deviceID.fingerprint
            guard target.mainActive, target.updatesAvailable else {
                return .failure(.unavailable, message: "设备“\(target.peer.name)”当前离线或不支持局域网更新。")
            }
            guard case .localNewer = updates.relation(for: peerID) else {
                return .failure(.invalidRequest, message: "设备“\(target.peer.name)”当前版本不低于本机，或通道/架构不兼容。")
            }
            updates.pushToPeer(peerID: peerID, session: target)
            return .success(.updatePush(CLIUpdatePushResult(
                triggeredDevices: [target.peer.name],
                message: "已开始向「\(target.peer.name)」推送版本 \(updates.currentVersionLabel)。"
            )))
        }

        let triggered = updates.pushToAllOlderPeers()
        if triggered.isEmpty {
            return .success(.updatePush(CLIUpdatePushResult(
                triggeredDevices: [],
                message: "当前没有可推送的较旧在线设备。"
            )))
        }
        return .success(.updatePush(CLIUpdatePushResult(
            triggeredDevices: triggered,
            message: "已开始向 \(triggered.count) 台较旧设备推送更新：\(triggered.joined(separator: "、"))。"
        )))
    }

    private static func handleUpdateAuto(runtime: AppRuntime, enabled: Bool) -> CLIResponse {
        guard runtime.preferencesLoaded else {
            return .failure(.notReady, message: "应用设置尚未加载完成。")
        }
        runtime.updatePreferences { $0.automaticPeerUpdate = enabled }
        return handleUpdateStatus(runtime: runtime)
    }

    // MARK: - Call Timeline Summary (Privacy-Safe)

    nonisolated static func makeCallRecord(
        request: CLIRequest,
        response: CLIResponse,
        timestampMs: Int64,
        durationMs: Int,
        source: CLICallRecord.Source = .cli,
        caller: CLICallCaller?
    ) -> CLICallRecord {
        let (command, category, summary) = describe(action: request.action, response: response)
        return CLICallRecord(
            timestampMs: timestampMs,
            durationMs: durationMs,
            source: source,
            command: command,
            category: category,
            summary: summary,
            ok: response.ok,
            errorCode: response.error?.code,
            errorMessage: response.error?.message,
            caller: caller
        )
    }

    nonisolated private static func describe(
        action: CLIAction,
        response: CLIResponse
    ) -> (command: String, category: CLICallRecord.Category, summary: String) {
        switch action {
        case .status:
            if case .status(let s) = response.result {
                return ("status", .system, "查看状态（历史 \(s.historyEntries) 条，在线 \(s.onlineDevices)/\(s.pairedDevices) 台）")
            }
            return ("status", .system, "查看运行状态")

        case .doctor:
            if case .doctor(let d) = response.result {
                return ("doctor", .system, "健康诊断（\(d.healthy ? "全部正常" : "发现异常项")，共 \(d.checks.count) 项）")
            }
            return ("doctor", .system, "执行健康诊断")

        case .devicesList:
            if case .devicesList(let d) = response.result {
                let online = d.devices.filter(\.online).count
                return ("devices.list", .system, "查询配对设备（共 \(d.devices.count) 台，在线 \(online) 台）")
            }
            return ("devices.list", .system, "查询配对设备")

        case .clipList(let query, let limit, _, let kind, let favoritesOnly, _):
            let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isSearch = !trimmed.isEmpty
            let cmd = isSearch ? "clip.search" : "clip.list"
            var filters: [String] = []
            if isSearch { filters.append("关键词 \(trimmed.count) 字") }
            if let kind, !kind.isEmpty { filters.append("类型 \(kind)") }
            if favoritesOnly { filters.append("仅收藏") }
            if case .clipList(let list) = response.result {
                let filterDesc = filters.isEmpty ? "上限 \(limit)" : filters.joined(separator: " · ")
                return (cmd, .clipboard, "\(isSearch ? "搜索" : "列出")剪贴板（\(filterDesc)，返回 \(list.entries.count)/\(list.total) 条）")
            }
            return (cmd, .clipboard, isSearch ? "搜索剪贴板（关键词 \(trimmed.count) 字）" : "列出剪贴板历史")

        case .clipCategories:
            if case .clipCategories(let c) = response.result {
                return ("clip.categories", .clipboard, "查看剪贴板分类统计（共 \(c.total) 条，\(c.lists.count) 个列表）")
            }
            return ("clip.categories", .clipboard, "查看剪贴板分类统计")

        case .clipGet(let id, let includeOCR):
            let shortID = String(id.prefix(8))
            return ("clip.get", .clipboard, "读取历史条目 \(shortID)\(includeOCR ? "（含 OCR）" : "")")

        case .clipCopy(let id):
            return ("clip.copy", .clipboard, "将历史条目 \(String(id.prefix(8))) 写入剪贴板")

        case .clipPush(let text, let copyToClipboard):
            return ("clip.push", .clipboard, "写入文本（\(text.utf8.count) 字节\(copyToClipboard ? "，同步复制" : "，仅入库")）")

        case .clipExport(let id, let outputPath):
            let name = URL(fileURLWithPath: outputPath).lastPathComponent
            return ("clip.export", .clipboard, "导出条目 \(String(id.prefix(8))) → \(name)")

        case .sendFiles(let paths, let device):
            if case .send(let s) = response.result {
                return ("send.files", .files, "向 \(s.deviceName) 发送 \(s.paths.count) 项文件")
            }
            return ("send.files", .files, "向 \(device) 发送 \(paths.count) 项文件")

        case .shelfList:
            if case .shelf(let s) = response.result {
                return ("shelf.list", .files, "查看暂存抽屉（当前 \(s.entries.count) 项）")
            }
            return ("shelf.list", .files, "查看暂存抽屉")

        case .shelfAdd(let paths):
            return ("shelf.add", .files, "向暂存抽屉添加 \(paths.count) 项文件")

        case .shelfRemove(let paths):
            return ("shelf.remove", .files, "从暂存抽屉移除 \(paths.count) 项文件")

        case .shelfClear:
            return ("shelf.clear", .files, "清空暂存抽屉")

        case .shelfSend(let device):
            if case .send(let s) = response.result {
                return ("shelf.send", .files, "将暂存抽屉 \(s.paths.count) 项发送给 \(s.deviceName)")
            }
            return ("shelf.send", .files, "发送暂存抽屉文件给 \(device)")

        case .shareStatus:
            if case .share(let s) = response.result {
                return ("share.status", .share, "查看局域网快传（\(s.running ? "运行中" : "未开启")）")
            }
            return ("share.status", .share, "查看局域网快传状态")

        case .shareStart:
            return ("share.start", .share, "开启局域网手机快传")

        case .shareStop:
            return ("share.stop", .share, "关闭局域网手机快传")

        case .updateStatus:
            if case .updateStatus(let u) = response.result {
                return ("update.status", .system, "查看版本与对端更新状态（自动更新：\(u.automaticPeerUpdate ? "开" : "关")，较旧设备 \(u.olderPeerCount) 台）")
            }
            return ("update.status", .system, "查看对端更新状态")

        case .updatePush(let device):
            if case .updatePush(let r) = response.result {
                return ("update.push", .system, r.message)
            }
            return ("update.push", .system, device.map { "推送更新到 \($0)" } ?? "推送更新到全部较旧设备")

        case .updateAuto(let enabled):
            return ("update.auto", .system, enabled ? "开启自动更新对端版本" : "关闭自动更新对端版本")
        }
    }
}
