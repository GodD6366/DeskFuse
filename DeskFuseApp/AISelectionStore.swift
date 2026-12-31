import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// One explicitly approved, memory-only selection and the local draft returned for it.
@MainActor
final class AISelectionStore: NSObject, ObservableObject, NSWindowDelegate {
    static let maxBytes = 256 * 1024

    private struct Grant {
        let id = UUID().uuidString
        let text: String
        let token: String?
        let deadline = Date().addingTimeInterval(15 * 60)
    }

    private weak var runtime: AppRuntime?
    private var window: NSWindow?
    private var expiry: Task<Void, Never>?
    @Published private var grant: Grant?
    // Local comparison only. The MCP reader can only access an unexpired grant.
    private(set) var draftSource: String?
    @Published private(set) var draft: String?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var transferID: String?
    @Published private(set) var hasPendingRequest = false

    init(runtime: AppRuntime) {
        self.runtime = runtime
        super.init()
    }

    var selectionID: String? { grant?.id }
    var deadline: Date? { grant?.deadline }
    var restricted: Bool { grant?.token != nil }
    var active: Bool { grant != nil || draft != nil }

    private var current: Grant? {
        guard let grant, grant.deadline > Date(), let runtime, !runtime.isStopping,
              runtime.preferences.isFeatureEnabled(.clipboard),
              runtime.readyAIIntegration?.serviceRunning == true else { return nil }
        return grant
    }

    func scope(for token: String) -> String? {
        guard let current, current.token == token else { return nil }
        return current.id
    }

    func selectionIDs(scope: String?) -> [String] {
        guard let current else { return [] }
        let allowedScope: String? = current.token == nil ? nil : current.id
        return scope == allowedScope ? [current.id] : []
    }

    func text(id: String, scope: String?) -> String? {
        guard selectionIDs(scope: scope).contains(id) else { return nil }
        return grant?.text
    }

    func saveDraft(id: String, text: String, scope: String?) -> Bool {
        guard draft == nil, selectionIDs(scope: scope).contains(id), text.utf8.count <= Self.maxBytes,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        draftSource = grant?.text
        draft = text
        // A retried response must not replace a user's edits.
        revokeAll()
        return true
    }

    func revokeAll() {
        expiry?.cancel()
        expiry = nil
        let wasAuthorized = grant != nil
        grant = nil
        if wasAuthorized && draft == nil { window?.close() }
    }

    func authorize(text: String, allowExisting: Bool) {
        guard !active, text.utf8.count <= Self.maxBytes,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let runtime, !runtime.isStopping, runtime.preferences.isFeatureEnabled(.clipboard),
              runtime.readyAIIntegration?.serviceRunning == true else { return }
        let token = allowExisting ? nil : "df_selection_\(UUID().uuidString)\(UUID().uuidString)"
        let approved = Grant(text: text, token: token)
        grant = approved
        let id = approved.id
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
            guard self?.selectionID == id else { return }
            self?.revokeAll()
        }
    }

    func copyConfiguration(_ format: (String, String, NativeAIIntegrationManager.ServerAlias) -> String) -> Bool {
        guard let token = current?.token, let model = runtime?.readyAIIntegration else { return false }
        return model.copyCredential(format(model.mcpURL, token, .selection))
    }

    func present(ids: [UUID], rows: [HistoryEntry]) {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        present(entries: ids.compactMap { byID[$0] })
    }

    func present(entries: [HistoryEntry] = []) {
        guard let runtime, !runtime.isStopping, let model = runtime.readyAIIntegration else { return }
        hasPendingRequest = !entries.isEmpty && (active || window != nil)
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        guard active || !entries.isEmpty else { return }
        let view = AISelectionWorkspace(runtime: runtime, model: model, store: self, entries: entries)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "DeskFuse · 用 AI 整理"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.contentMinSize = NSSize(width: 520, height: 420)
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, window === closing else { return }
        hasPendingRequest = false
        window = nil
    }

    func dismiss() { window?.close() }

    func discard() {
        guard !busy else { return }
        draftSource = nil
        draft = nil
        message = nil
        transferID = nil
        revokeAll()
        dismiss()
    }

    func editDraft(_ text: String) {
        guard draft != nil, !busy else { return }
        draft = text
        message = nil
    }

    func publish(copy: Bool) async {
        guard !busy, let runtime, !runtime.isStopping, let session = runtime.session, let draft else { return }
        guard runtime.preferences.isFeatureEnabled(.clipboard) else {
            message = "请先启用剪贴板，再复制或存入历史。"
            return
        }
        busy = true
        defer { busy = false }
        let generation = runtime.board.changeCount
        do {
            let id = try await session.insertText(draft, sourceAppID: NativeAppIdentity.currentBundleID)
            runtime.historyChanged()
            if copy {
                do {
                    try await runtime.copy(id, expectedGeneration: generation)
                    message = "已复制并存入历史。"
                } catch {
                    message = "已存入历史，复制未完成。请检查剪贴板后重试。"
                }
            } else {
                message = "已存入历史，未更改系统剪贴板。"
            }
        } catch {
            message = "无法存入历史，请检查本机存储后重试。"
        }
    }

    func send(to fingerprint: String) async {
        guard !busy, let runtime, !runtime.isStopping, let model = runtime.readyAIIntegration, let draft else { return }
        guard runtime.preferences.isFeatureEnabled(.files),
              let session = runtime.peerSession(forFingerprint: fingerprint), session.fileSendUnavailableReason == nil else {
            message = "目标设备暂不可用，草稿已保留。请检查连接后重试。"
            return
        }
        busy = true
        defer { busy = false }
        transferID = nil
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: folder) }
            let file = folder.appendingPathComponent("DeskFuse-草稿.md")
            try Data(draft.utf8).write(to: file, options: .atomic)
            let result = try await model.transferStore.send(urls: [file], target: session, asTask: false)
            transferID = result["transferId"] as? String
            message = result["message"] as? String ?? "已提交发送，请查询接收状态。"
        } catch {
            message = "发送未完成，草稿已保留。请检查目标设备和本机文件权限。"
        }
    }

    func refreshTransfer() {
        guard let transferID else { return }
        let result = runtime?.readyAIIntegration?.transferStore.status(id: transferID)
        message = result?.message ?? "暂时无法确认对端是否收到，请到局域网传输页查看。"
    }
}
