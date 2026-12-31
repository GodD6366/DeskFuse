import AppKit
import CoreFoundation
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Server-side, short-lived, single-use approvals scoped to this listener and its primary credential.
@MainActor
final class MCPSendApprovals: NSObject, NSWindowDelegate {
    /// The original target includes the trust context, not just a user-editable name.
    private struct Target: Equatable {
        /// Identifier passed to the picker.
        let id: String
        /// Display name plus a short disambiguator.
        let label: String
        /// Pairing snapshot at the time of the request.
        let context: Data
    }

    /// A returned state string is only a lookup key. It carries no client-editable decisions.
    private struct Pending {
        /// Original request identity, which must change on MRTR retry.
        let requestID: String
        /// Binds the approval to the exact tool and arguments.
        let operation: Data
        /// Explicitly approved batch, including the current shelf listing.
        let material: Material
        /// Targets offered at the first interaction.
        let targets: [Target]
        /// Upper bound on the user's decision time.
        let deadline: ContinuousClock.Instant
    }

    /// Re-check the selected file roots before asking the transfer layer to snapshot them.
    private struct FileStamp: Equatable, Sendable {
        /// Standardized absolute file URL.
        let url: URL
        /// File identity at the time the confirmation was presented.
        let inode: UInt64
        /// Size of the selected root.
        let size: UInt64
        /// Last change to the selected root.
        let modified: Date
    }

    /// Images refer to immutable clipboard entries, never the current pasteboard.
    private enum Material: Equatable {
        case images([UUID])
        case files([FileStamp])

        var labels: [String] {
            switch self {
            case .images(let ids): ids.map { "图片 · " + String($0.uuidString.prefix(8)) }
            case .files(let files): files.map { $0.url.lastPathComponent }
            }
        }
    }

    private var pending: [String: Pending] = [:]
    private var stopped = false
    private var window: NSWindow?
    private var panelRequest: UUID?
    private var decision: CheckedContinuation<String?, Never>?
    private var timeout: Task<Void, Never>?

    func stop() {
        stopped = true
        pending.removeAll()
        finish(nil)
    }

    static func targets(_ runtime: AppRuntime) -> [DevicesPeerSession] {
        guard runtime.preferences.isFeatureEnabled(.files), let devices = runtime.devices else { return [] }
        return devices.peers.filter { $0.status == .trusted }.compactMap { devices.session(for: $0) }
            .filter { $0.mainActive && $0.filesAvailable && $0.fileSendUnavailableReason == nil }
    }

    private static func target(_ session: DevicesPeerSession) -> Target {
        let id = session.peer.deviceID.fingerprint
        return Target(id: id, label: "\(session.peer.name) · \(id.prefix(8))", context: session.peer.pairingContextID)
    }

    private static func material(_ name: String, _ args: MCPObject, runtime: AppRuntime) async throws -> Material {
        if name == DeskFuseMCPTool.images.rawValue {
            guard runtime.preferences.isFeatureEnabled(.clipboard), let ids = args["ids"] as? [String] else {
                throw TransferError.closed
            }
            let images = ids.compactMap { UUID(uuidString: $0) }
            guard !images.isEmpty, images.count == ids.count else { throw TransferError.missingTransfer }
            return .images(images)
        }
        let urls: [URL]
        switch try MCPProtocol.parseToolCall(name: name, arguments: args) {
        case .sendFiles(let paths, _):
            urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        case .shelfSend:
            guard runtime.preferences.fileShelfAvailable else { throw TransferError.closed }
            urls = await runtime.fileShelf.shelf.refreshEntries().filter(\.isAvailable).map(\.url)
        default: throw TransferError.closed
        }
        guard (1...TransferSourceStore.defaultRootLimit).contains(urls.count) else { throw TransferError.tooLarge }
        let roots = try await Task.detached(priority: .userInitiated) {
            try urls.map { url in
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let type = attrs[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular,
                      let inode = attrs[.systemFileNumber] as? NSNumber, let size = attrs[.size] as? NSNumber,
                      let modified = attrs[.modificationDate] as? Date else { throw TransferError.unsafeFile }
                return FileStamp(url: url, inode: inode.uint64Value, size: size.uint64Value, modified: modified)
            }
        }.value
        return .files(roots)
    }

    func send(name: String, args: MCPObject, params: MCPObject, features: MCPClientFeatures,
              requestID: String, runtime: AppRuntime) async -> MCPAppReply {
        guard !stopped, !runtime.isStopping, runtime.preferences.isFeatureEnabled(.files) else {
            return .toolFailure("请检查本机服务及局域网传输是否开启。")
        }
        pending = pending.filter { $0.value.deadline > ContinuousClock.now }
        guard let operation = try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": args] as MCPObject,
                                                          options: .sortedKeys) else {
            return .invalid("发送参数不可用。")
        }
        let proposal: Pending
        let selected: String
        if params["requestState"] != nil || params["inputResponses"] != nil {
            guard features.forms, let state = params["requestState"] as? String,
                  let original = pending.removeValue(forKey: state), original.operation == operation,
                  original.requestID != requestID, original.deadline > ContinuousClock.now,
                  let responses = params["inputResponses"] as? MCPObject, let answer = responses["send"] as? MCPObject else {
                return .toolFailure("确认已过期、已使用或与原请求不符，请重新选择。")
            }
            guard answer["action"] as? String == "accept", let fields = answer["content"] as? MCPObject,
                  let confirmation = fields["confirm"] as? NSNumber, CFGetTypeID(confirmation) == CFBooleanGetTypeID(),
                  confirmation.boolValue else { return .toolFailure("用户未确认，未发送文件。") }
            proposal = original
            if let choice = fields["device"] as? String { selected = choice }
            else if original.targets.count == 1, let only = original.targets.first { selected = only.id }
            else { return .toolFailure("请选择一台目标电脑。") }
        } else {
            guard operation.count <= 65_536,
                  let batch = try? await Self.material(name, args, runtime: runtime), !stopped else {
                return .toolFailure("请检查材料是否可用。文件或文件夹每批 1 至 16 项。")
            }
            var candidates = Self.targets(runtime)
            if let to = args["to"] as? String {
                let peers = DeskFuseMCPService.peers(matching: to, runtime: runtime)
                guard peers.count == 1, let peer = peers.first else {
                    return .toolFailure("设备名称不存在或有多个匹配，请指定唯一的设备编号。")
                }
                candidates = candidates.filter { $0.peer.deviceID == peer.deviceID }
            }
            guard !candidates.isEmpty else { return .toolFailure("目标设备离线或文件传输不可用。") }
            proposal = Pending(requestID: requestID, operation: operation, material: batch,
                               targets: candidates.map { Self.target($0) }, deadline: .now.advanced(by: .seconds(90)))
            if features.forms {
                guard pending.count < 16 else { return .toolFailure("待确认的请求过多，请稍后重试。") }
                let state = UUID().uuidString
                pending[state] = proposal
                return Self.form(proposal, state: state)
            }
            guard let choice = await confirmLocally(proposal) else {
                return .toolFailure("未取得本机确认，未发送文件。")
            }
            selected = choice
        }
        guard let approved = proposal.targets.first(where: { $0.id == selected }),
              let current = try? await Self.material(name, args, runtime: runtime), current == proposal.material,
              proposal.deadline > ContinuousClock.now, !stopped, !Task.isCancelled else {
            return .toolFailure("材料、设备或授权已变化，请重新确认。")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var staged = false
        defer { if staged { try? FileManager.default.removeItem(at: directory) } }
        do {
            let urls: [URL]
            switch current {
            case .files(let roots):
                urls = roots.map(\.url)
            case .images(let ids):
                guard let session = runtime.session else { throw TransferError.closed }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                       attributes: [.posixPermissions: 0o700])
                staged = true
                var files: [URL] = []
                for (index, id) in ids.enumerated() {
                    guard !stopped, !runtime.isStopping, runtime.preferences.isFeatureEnabled(.clipboard) else {
                        throw TransferError.closed
                    }
                    try Task.checkCancellation()
                    let payload = try await session.downloadPayload(for: id)
                    guard payload.contentType.hasPrefix("image/"), !payload.filename.contains("/") else {
                        return .toolFailure("选区包含非图片条目，整批未发送。")
                    }
                    let url = directory.appendingPathComponent("\(index + 1)-\(payload.filename)")
                    try await Task.detached(priority: .userInitiated) {
                        try payload.data.write(to: url, options: .atomic)
                    }.value
                    files.append(url)
                }
                guard runtime.preferences.isFeatureEnabled(.clipboard) else { throw TransferError.closed }
                urls = files
            }
            guard !stopped, !runtime.isStopping, !Task.isCancelled,
                  let session = Self.targets(runtime).first(where: { Self.target($0) == approved }) else {
                return .toolFailure("目标已变化或离线，请重新选择。")
            }
            let value = try await runtime.aiIntegration.transferStore.send(urls: urls, target: session, asTask: features.tasksEnabled) {
                [weak self, weak runtime, weak session] in
                guard self?.stopped == false, let runtime, let session, !runtime.isStopping,
                      runtime.preferences.isFeatureEnabled(.files), Self.target(session) == approved else { return false }
                if name == DeskFuseMCPTool.images.rawValue { return runtime.preferences.isFeatureEnabled(.clipboard) }
                return name != "deskfuse_shelf_send" || runtime.preferences.fileShelfAvailable
            }
            return features.tasksEnabled ? .json(value) : .tool(value)
        } catch {
            return .toolFailure("发送未完成，请检查材料是否已下载、目标设备是否在线以及传输队列。")
        }
    }

    private static func form(_ proposal: Pending, state: String) -> MCPAppReply {
        let names = proposal.material.labels.joined(separator: "、")
        var message = "确认从本机发送 \(proposal.material.labels.count) 项？\n\(names)"
        var properties: MCPObject = ["confirm": ["type": "boolean", "title": "确认发送", "default": false] as MCPObject]
        var required = ["confirm"]
        if proposal.targets.count > 1 {
            properties["device"] = [
                "type": "string", "title": "接收电脑",
                "oneOf": proposal.targets.map { ["const": $0.id, "title": $0.label] },
            ] as MCPObject
            required.append("device")
        } else if let target = proposal.targets.first {
            message += "\n接收电脑 \(target.label)"
        }
        let schema: MCPObject = ["type": "object", "properties": properties, "required": required]
        let params: MCPObject = ["mode": "form", "message": message, "requestedSchema": schema]
        let request: MCPObject = ["method": "elicitation/create", "params": params]
        return .json(["resultType": "input_required", "inputRequests": ["send": request], "requestState": state])
    }

    /// Legacy and tools-only hosts still need an explicit local decision.
    private func confirmLocally(_ proposal: Pending) async -> String? {
        guard !stopped, !Task.isCancelled, decision == nil, NSApp != nil else { return nil }
        let panelID = UUID()
        return await withTaskCancellationHandler {
            await presentPanel(proposal, id: panelID)
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                guard self?.panelRequest == panelID else { return }
                self?.finish(nil)
            }
        }
    }

    private func presentPanel(_ proposal: Pending, id: UUID) async -> String? {
        guard !stopped, !Task.isCancelled, decision == nil else { return nil }
        return await withCheckedContinuation { continuation in
            panelRequest = id
            decision = continuation
            let choices = proposal.targets.map { MCPSendChoice(id: $0.id, title: $0.label) }
            let view = MCPSendPrompt(labels: proposal.material.labels, choices: choices) { [weak self] id in
                self?.finish(id)
            }
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "DeskFuse · 确认发送"
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.delegate = self
            panel.contentViewController = NSHostingController(rootView: view)
            panel.center()
            window = panel
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                self?.finish(nil)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        finish(nil)
    }

    private func finish(_ id: String?) {
        panelRequest = nil
        let completion = decision
        decision = nil
        timeout?.cancel()
        timeout = nil
        window?.delegate = nil
        window?.close()
        window = nil
        completion?.resume(returning: id)
    }
}

/// An exact device option, never resolved again from a display name.
private struct MCPSendChoice: Identifiable {
    /// Device fingerprint.
    let id: String
    /// User-facing device label.
    let title: String
}

private struct MCPSendPrompt: View {
    let labels: [String]
    let choices: [MCPSendChoice]
    let finish: (String?) -> Void
    @State private var selected = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text("AI 客户端请求发送 \(labels.count) 项").font(DFType.title)
            ScrollView {
                Text(labels.joined(separator: "\n")).font(DFType.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Picker("接收电脑", selection: $selected) {
                Text("请选择").tag("")
                ForEach(choices) { item in Text(item.title).tag(item.id) }
            }
            HStack {
                Text("90 秒未确认将自动取消").font(DFType.detail).dfSecondaryText()
                Spacer()
                Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction).buttonStyle(.df(.secondary))
                Button("发送") { finish(selected) }.disabled(selected.isEmpty).buttonStyle(.df(.primary))
            }
        }
        .padding(DFMetrics.pageInset)
        .frame(width: 460, height: 320)
        .onAppear { if choices.count == 1 { selected = choices[0].id } }
    }
}
