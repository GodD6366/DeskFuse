import DeskFuseAppSupport
import DeskFuseCore
import Foundation

extension DeskFuseMCPService {
    /// Never silently pick a device when names or ID prefixes collide.
    static func peers(matching value: String?, runtime: AppRuntime) -> [TrustedPeer] {
        let peers = (runtime.devices?.peers ?? []).filter { $0.status == .trusted }
        guard let query = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !query.isEmpty else { return peers }
        let exact = peers.filter { $0.name.lowercased() == query || $0.deviceID.fingerprint.lowercased() == query }
        if !exact.isEmpty { return exact }
        return peers.filter {
            $0.name.lowercased().contains(query) || (query.count >= 6 && $0.deviceID.fingerprint.lowercased().hasPrefix(query))
        }
    }

    static func find(_ args: MCPObject, apps: Bool, runtime: AppRuntime) async -> MCPAppReply {
        guard runtime.preferences.isFeatureEnabled(.clipboard), let session = runtime.session else {
            return .toolFailure("剪贴板未开启或历史尚未就绪。")
        }
        let local = await session.source
        let from = args["fromMs"] as? Int64
        let through = args["toMs"] as? Int64
        if let from, let through, through < from { return .toolFailure("结束时间早于开始时间。") }
        var source: DeviceID?
        if let name = args["device"] as? String {
            if name.lowercased() == "local" || name == "本机" {
                source = local
            } else {
                let matches = peers(matching: name, runtime: runtime)
                guard matches.count == 1, let peer = matches.first else {
                    return .toolFailure("来源设备不存在或不唯一，请在设备列表核对名称或编号。")
                }
                source = peer.deviceID
            }
        }
        let rows: [HistoryEntry]
        do {
            rows = try await session.rows(
                query: args["query"] as? String ?? "", favorites: false, limit: args["limit"] as? Int ?? 5,
                kind: (args["category"] as? String).flatMap(HistoryKind.init(rawValue:)),
                sourceDevice: source, usedFrom: from, usedThrough: through
            )
        } catch {
            return .toolFailure("查询历史失败，请检查本机剪贴板是否就绪。")
        }
        let showImages = apps && (args["includeThumbnails"] as? Bool == true)
        var thumbnails: [String: String] = [:]
        var entries: [MCPObject] = []
        for row in rows {
            guard !Task.isCancelled, !runtime.isStopping, runtime.preferences.isFeatureEnabled(.clipboard) else {
                return .toolFailure("剪贴板读取已停止。")
            }
            let id = row.id.uuidString
            let image = HistoryMasonryLayout.hasImage(row)
            if showImages, image, row.availability == .local, thumbnails.count < 10,
               let png = try? await session.thumbnail(for: row.id, maxPixelSize: 200), png.count <= 256 * 1024 {
                thumbnails[id] = png.base64EncodedString()
            }
            let origin: String
            if let fingerprint = row.sourceDeviceFingerprint, fingerprint != local.fingerprint {
                origin = runtime.devices?.peers.first(where: { $0.deviceID.fingerprint == fingerprint })?.name ?? "其他设备"
            } else {
                origin = row.sourceDeviceFingerprint == nil && !row.formats.contains(FinderHistoryReference.format) ? "未知" : "本机"
            }
            let preview = image ? row.recognizedPreview ?? "图片" : row.preview
            entries.append([
                "id": id, "kind": image ? "image" : HistoryCardKind.classify(row).rawValue,
                "preview": String(preview.prefix(100)), "source": origin,
                "lastUsedMs": row.lastUsedMilliseconds, "availability": row.availability.rawValue,
                "ocrMatched": row.ocrMatched,
            ])
        }
        guard runtime.preferences.isFeatureEnabled(.clipboard), !runtime.isStopping else {
            return .toolFailure("剪贴板读取已停止。")
        }
        var metadata: MCPObject = [:]
        if apps && entries.contains(where: { $0["kind"] as? String == "image" }) {
            // View-only payloads stay out of the text/structured result sent to the model.
            metadata["cc.godd.deskfuse/thumbnails"] = thumbnails
            metadata["cc.godd.deskfuse/targets"] = MCPSendApprovals.targets(runtime).map {
                ["name": $0.peer.name, "id": $0.peer.deviceID.fingerprint]
            }
        }
        return .tool(["entries": entries, "timeBasis": "最近使用时间，仅查询本机已有历史。"], metadata: metadata)
    }

    static func diagnose(_ args: MCPObject, runtime: AppRuntime) -> MCPAppReply {
        guard runtime.preferencesLoaded, let devices = runtime.devices else {
            return .toolFailure("设备或设置尚未就绪。")
        }
        let receiving = args["direction"] as? String != "send"
        let matches = peers(matching: args["device"] as? String, runtime: runtime)
        guard !matches.isEmpty else { return .toolFailure("请先在设备页核对配对设备名称。") }
        let checks: [MCPObject] = matches.map { peer in
            let session = devices.session(for: peer)
            let setting = runtime.preferences.clipboardDirection(for: peer.deviceID)
            let online = session?.mainActive == true
            let step: String
            let suggestion: String
            if !runtime.preferences.isFeatureEnabled(.clipboard) {
                step = "disabled"
                suggestion = "请在本机设置的功能管理中开启剪贴板。"
            } else if !online {
                step = "offline"
                suggestion = "请在设备页确认双方在线并已连接。"
            } else if setting == .paused {
                step = "paused"
                suggestion = "本机已暂停此设备的同步，请在设备页恢复。"
            } else if !(receiving ? setting.canReceive : setting.canSend) {
                step = "direction"
                suggestion = receiving ? "本机仅发送，请在设备页改为双向或仅接收。" : "本机仅接收，请在设备页改为双向或仅发送。"
            } else if session?.clipboardAvailable != true {
                step = "channel"
                suggestion = "主连接已建立，剪贴板通道未就绪。请核对对端功能并重新连接。"
            } else if session?.clipboardSyncActive != true || (receiving && session?.receiveClipboard != true) {
                step = "syncInactive"
                suggestion = "当前方向的自动同步尚未运行，请检查双方剪贴板设置。"
            } else if session?.clipboardError != nil {
                step = "clipboardError"
                suggestion = "当前会话报告剪贴板错误，请在设备页查看详情，再用普通短文本确认。"
            } else {
                step = "localReady"
                suggestion = receiving ? "请确认对端允许发送，复制一行普通文字再试。" : "请确认对端允许接收，复制一行普通文字再试。"
            }
            return [
                "device": peer.name, "devicePrefix": String(peer.deviceID.fingerprint.prefix(8)),
                "online": online, "direction": setting.rawValue, "paused": setting == .paused,
                "hasConnectionError": session?.mainError != nil, "hasClipboardError": session?.clipboardError != nil,
                "stage": step, "nextStep": suggestion,
            ]
        }
        return .tool(["localDirection": receiving ? "receive" : "send", "checks": checks,
                      "boundary": "只读本机设置与连接状态，未验证对端设置或实际粘贴结果。"])
    }
}
