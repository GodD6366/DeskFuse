import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class AIIntegrationModel: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var serviceRunning = false
    @Published private(set) var mcpURL: String
    @Published private(set) var baseURL: String
    @Published private(set) var activePort: UInt16
    @Published private(set) var serviceError: String?
    @Published private(set) var skillStates: [AIAgentTarget: AISkillInstallState] = [:]
    @Published private(set) var actionError: String?
    @Published private(set) var callTimeline: [CLICallRecord] = []

    let selectionStore: AISelectionStore
    let transferStore: AITransferStore
    private weak var runtime: AppRuntime?
    private let manager: NativeAIIntegrationManager
    private let timelineStore: NativeCLITimelineStore
    private let dataDirectory: URL
    private let endpointDirectory: URL
    private var apiKey: String
    private var server: NativeAIMCPHTTPServer?
    private var service: DeskFuseMCPService?
    private var serverTask: Task<Void, Never>?
    private var timelineLoaded = false
    private var timelineSaveTask: Task<Void, Never>?

    init(
        runtime: AppRuntime,
        manager: NativeAIIntegrationManager = NativeAIIntegrationManager()
    ) {
        self.runtime = runtime
        self.selectionStore = AISelectionStore(runtime: runtime)
        self.transferStore = AITransferStore(runtime: runtime)
        self.manager = manager
        self.dataDirectory = runtime.directory
        self.endpointDirectory = runtime.ephemeral ? runtime.directory : NativeAppIdentity.baseDataDirectory()
        self.timelineStore = NativeCLITimelineStore(directory: runtime.directory)
        self.apiKey = NativeAIEndpointStore.loadOrCreateAPIKey(in: runtime.directory)
        let defaultPort = NativeAIEndpointStore.defaultPort
        self.activePort = defaultPort
        self.baseURL = "http://127.0.0.1:\(defaultPort)"
        self.mcpURL = "http://127.0.0.1:\(defaultPort)/v1/mcp"
        refreshStatus()
        loadTimelineIfNeeded()
    }

    var currentAPIKey: String { apiKey }

    func refreshStatus() {
        var next: [AIAgentTarget: AISkillInstallState] = [:]
        for target in AIAgentTarget.allCases {
            next[target] = manager.skillState(for: target)
        }
        skillStates = next
    }

    func restoreIfEnabled(_ shouldEnable: Bool, preferredPort: UInt16 = NativeAIEndpointStore.defaultPort) {
        manager.syncInstalledSkillsIfNeeded()
        refreshStatus()
        activePort = preferredPort
        baseURL = "http://127.0.0.1:\(preferredPort)"
        mcpURL = "\(baseURL)/v1/mcp"
        guard shouldEnable else {
            enabled = false
            return
        }
        setServiceEnabled(true, persist: false)
    }

    func setServiceEnabled(_ on: Bool, persist: Bool = true) {
        enabled = on
        serviceError = nil
        actionError = nil
        if persist {
            runtime?.updatePreferences { $0.aiMcpEnabled = on }
        }
        if on {
            _ = try? manager.installCLI()
            startServerAsync()
        } else {
            stopServer()
        }
    }

    func setServiceEnabledAndWait(_ on: Bool, persist: Bool = false) async {
        enabled = on
        serviceError = nil
        actionError = nil
        if persist {
            runtime?.updatePreferences { $0.aiMcpEnabled = on }
        }
        if on {
            await startServerNow()
        } else {
            stopServer()
        }
    }

    func installSkill(for target: AIAgentTarget) {
        actionError = nil
        do {
            _ = try manager.installSkill(for: target)
            DFLog.info("cli", "skill installed target=\(target.rawValue)")
            if !enabled {
                setServiceEnabled(true, persist: true)
            }
            refreshStatus()
        } catch {
            DFLog.warning("cli", "skill install failed target=\(target.rawValue) type=\(type(of: error))")
            actionError = error.localizedDescription
            refreshStatus()
        }
    }

    func uninstallSkill(for target: AIAgentTarget) {
        actionError = nil
        do {
            try manager.uninstallSkill(for: target)
            DFLog.info("cli", "skill removed target=\(target.rawValue)")
            refreshStatus()
        } catch {
            DFLog.warning("cli", "skill uninstall failed target=\(target.rawValue) type=\(type(of: error))")
            actionError = error.localizedDescription
            refreshStatus()
        }
    }

    func regenerateAPIKey() {
        selectionStore.revokeAll()
        transferStore.revokeAll()
        apiKey = NativeAIEndpointStore.regenerateAPIKey(in: dataDirectory)
        if enabled {
            stopServer()
            startServerAsync()
        }
    }

    func copyOtherAgentPrompt() {
        writeToSystemPasteboard(manager.otherAgentInstallPrompt())
    }

    func copyMCPURL() {
        writeToSystemPasteboard(mcpURL)
    }

    func copyClaudeCodeMCPConfig() {
        copyCredential(NativeAIIntegrationManager.claudeCodeMCPCommand(mcpURL: mcpURL, apiKey: apiKey))
    }

    func copyCodexMCPConfig() {
        copyCredential(NativeAIIntegrationManager.codexMCPTomlConfig(mcpURL: mcpURL, apiKey: apiKey))
    }

    func copyGenericMCPConfig() {
        copyCredential(NativeAIIntegrationManager.genericMCPJSONConfig(mcpURL: mcpURL, apiKey: apiKey))
    }

    func copyAPIKey() {
        copyCredential(apiKey)
    }

    func shutdown() {
        timelineSaveTask?.cancel()
        timelineSaveTask = nil
        stopServer()
    }

    func loadTimelineIfNeeded() {
        guard !timelineLoaded else { return }
        timelineLoaded = true
        let store = timelineStore
        Task { @MainActor [weak self] in
            let loaded = await store.load()
            guard let self else { return }
            if self.callTimeline.isEmpty {
                self.callTimeline = loaded
            } else {
                let existingIDs = Set(self.callTimeline.map(\.id))
                let merged = self.callTimeline + loaded.filter { !existingIDs.contains($0.id) }
                self.callTimeline = Array(merged.prefix(NativeCLITimelineStore.defaultMaxRecords))
            }
        }
    }

    func recordCall(_ record: CLICallRecord) {
        if !record.ok {
            DFLog.warning("cli", "request failed source=\(record.source.rawValue) category=\(record.category.rawValue) "
                + "durationMs=\(record.durationMs) code=\(record.errorCode?.rawValue ?? "unknown")")
        }
        callTimeline.insert(record, at: 0)
        if callTimeline.count > NativeCLITimelineStore.defaultMaxRecords {
            callTimeline.removeLast(callTimeline.count - NativeCLITimelineStore.defaultMaxRecords)
        }
        let snapshot = callTimeline
        let store = timelineStore
        timelineSaveTask?.cancel()
        timelineSaveTask = Task {
            await store.save(snapshot)
        }
    }

    func clearTimeline() {
        callTimeline.removeAll()
        timelineSaveTask?.cancel()
        let store = timelineStore
        timelineSaveTask = Task {
            await store.clear()
        }
    }

    private func startServerAsync() {
        serverTask?.cancel()
        serverTask = Task { @MainActor [weak self] in
            await self?.startServerNow()
        }
    }

    private func startServerNow() async {
        if server != nil, serviceRunning {
            return
        }
        guard let runtime else { return }
        let preferredPort = runtime.preferences.aiMcpPort
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let currentKey = apiKey

        service?.stop()
        let endpoint = DeskFuseMCPService(runtime: runtime)
        service = endpoint
        let httpServer = NativeAIMCPHTTPServer(
            preferredPort: preferredPort,
            apiKey: currentKey,
            appVersion: appVersion,
            mcpAccess: { token in await endpoint.scope(for: token) },
            mcpHandler: { request in await endpoint.handle(request) }
        ) { [weak runtime, weak self] request, context in
            guard let runtime, await endpoint.active else {
                return .failure(.unavailable, message: "DeskFuse 运行时不可用。")
            }
            let startedAt = ContinuousClock.now
            let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
            let response = await AppCLIRequestHandler.handle(request, runtime: runtime)
            let elapsed = startedAt.duration(to: .now)
            let durationMs = Int((elapsed.components.seconds * 1000) + (elapsed.components.attoseconds / 1_000_000_000_000_000))
            let record = AppCLIRequestHandler.makeCallRecord(
                request: request,
                response: response,
                timestampMs: timestampMs,
                durationMs: durationMs,
                source: context.source,
                caller: context.caller
            )
            await MainActor.run {
                self?.recordCall(record)
            }
            return response
        }

        do {
            let info = try await httpServer.start()
            guard service === endpoint, enabled, !runtime.isStopping else {
                endpoint.stop()
                httpServer.stop()
                return
            }
            server = httpServer
            activePort = info.port
            baseURL = info.baseURL
            mcpURL = info.mcpURL
            serviceRunning = true
            serviceError = nil
            NativeAIEndpointStore.writeEndpoint(
                NativeAIEndpointRecord(baseURL: info.baseURL, mcpURL: info.mcpURL, apiKey: currentKey, port: info.port),
                in: endpointDirectory
            )
            if endpointDirectory.standardizedFileURL != dataDirectory.standardizedFileURL {
                NativeAIEndpointStore.removeEndpoint(in: dataDirectory)
            }
            DFLog.info("cli", "本地 MCP/CLI HTTP 服务已启动")
        } catch {
            httpServer.stop()
            endpoint.stop()
            guard service === endpoint else { return }
            service = nil
            server = nil
            serviceRunning = false
            serviceError = error.localizedDescription
            DFLog.warning("cli", "本地 MCP/CLI HTTP 服务启动失败 type=\(type(of: error))")
        }
    }

    private func stopServer() {
        if serviceRunning { DFLog.info("cli", "本地 MCP/CLI HTTP 服务停止") }
        serverTask?.cancel()
        serverTask = nil
        service?.stop()
        service = nil
        if let runtime { AIWorkflowDraft.dismiss(runtime: runtime) }
        selectionStore.revokeAll()
        server?.stop()
        server = nil
        serviceRunning = false
        NativeAIEndpointStore.removeEndpoint(in: endpointDirectory)
        if endpointDirectory.standardizedFileURL != dataDirectory.standardizedFileURL {
            NativeAIEndpointStore.removeEndpoint(in: dataDirectory)
        }
    }

    @discardableResult
    func copyCredential(_ text: String) -> Bool {
        guard let board = runtime?.board else { return false }
        // Sensitive items can still sync between compatible peers. Mark these
        // as our own publication so the capture worker rejects them entirely.
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: NativeClipboardPublication.originType),
              item.setData(Data(), forType: NativeClipboardPublication.concealedType),
              item.setData(Data(), forType: NativeClipboardPublication.transientType) else {
            actionError = "无法安全复制凭据。"
            return false
        }
        board.prepareLocalContents()
        let copied = board.writeObjects([item])
        actionError = copied ? nil : "无法安全复制凭据。"
        return copied
    }

    private func writeToSystemPasteboard(_ text: String) {
        guard let pb = runtime?.board else { return }
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
