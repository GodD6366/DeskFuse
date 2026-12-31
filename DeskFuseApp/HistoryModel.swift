import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

enum AppActionError: Error, Equatable { case clipboardChanged, sessionUnavailable }
enum AppHistoryPolicyError: LocalizedError {
    case excludedApplication
    var errorDescription: String? { "当前来源应用在历史排除列表中，本次复制未记录。" }
}

struct ObservedClipboard {
    let generation: Int
    let bundleID: String?
    var retryAttempt: Int = 0
    var isSensitive: Bool = false
}

@MainActor
final class AppRuntime: ObservableObject {
    @Published var isReady = false
    @Published var startupError: String? {
        didSet { DFLog.change("runtime", "startupError", from: oldValue, to: startupError, level: .error) }
    }
    @Published private(set) var historyRevision = 0
    @Published private(set) var automaticHistory = false
    @Published private(set) var clipboardSyncDeviceCount = 0
    @Published private(set) var clipboardPausedDeviceCount = 0
    @Published private(set) var historyCaptureNotice: String? {
        didSet { DFLog.change("runtime", "historyCaptureNotice", from: oldValue, to: historyCaptureNotice, level: .info) }
    }
    @Published private(set) var preferences = NativePreferences.appDefaults {
        didSet {
            if preferences.keepAwakeMode != oldValue.keepAwakeMode {
                keepAwake.select(preferences.keepAwakeMode)
            }
        }
    }
    @Published private(set) var preferencesError: String? {
        didSet { DFLog.change("runtime", "preferencesError", from: oldValue, to: preferencesError, level: .warning) }
    }
    @Published private(set) var preferencesLoaded = false
    @Published private(set) var preferencesSaving = false
    @Published private(set) var workflowReady = false
    @Published private(set) var workflowError: String? {
        didSet { DFLog.change("runtime", "workflowError", from: oldValue, to: workflowError, level: .warning) }
    }
    let keepAwake = NativeKeepAwake()
    private var preferencesStore: NativePreferencesStore?
    private var preferencesWriter: Task<Void, Never>?
    private var preferencesDirty = false
    var onLocalClipboardChange: (@MainActor (ObservedClipboard) -> Void)?
    var onReady: (@MainActor () -> Void)?
    var onPairingRequest: (@MainActor () -> Void)?
    private var observedClipboardGeneration: Int?
    private var localClipboardRetryTask: Task<Void, Never>?
    private var localClipboardRetryAttempt = 0
    private var automaticCaptureTask: Task<Void, Never>?
    private struct HistoryCaptureRequest {
        let id: UUID
        let generation: Int
        let bundleID: String?
        let automatic: Bool
        let task: Task<UUID, any Error>
    }
    private var historyCaptureRequest: HistoryCaptureRequest?
    private var pendingHistoryInput: ObservedClipboard?
    private var historyMaintenance: Task<Void, Never>?
    private var automaticOCRTask: Task<Void, Never>?
    private var automaticOCRRescanRequested = false
    private var automaticOCRSkippedIDs: Set<UUID> = []
    private(set) var session: HistorySession?
    @Published private(set) var transfers: TransferLibrary?
    @Published private(set) var transferLibraryError: String? {
        didSet { DFLog.change("runtime", "transferLibraryError", from: oldValue, to: transferLibraryError, level: .warning) }
    }
    @Published private(set) var transferLibraryCanReset = false
    private var transferDirectory: URL { directory.appendingPathComponent("Transfers", isDirectory: true) }
    private static let fileMarker = NSPasteboard.PasteboardType(ClipboardCaptureWire.fileReferenceType)
    private struct FileReference: Codable, Hashable { let transferID: UUID; let token: UUID }
    private var fileReference: FileReference?
    private var fileGeneration: Int?
    private var retiredFiles: Set<FileReference> = []
    private(set) var directory: URL
    let downloadsDirectory: URL
    let board: NSPasteboard
    var canResetPreferences: Bool { preferencesStore != nil }
    let ephemeral: Bool
    private let clipboardReader: ClipboardCaptureWorkerClient
    private var opening = false
    private var startupTask: Task<Void, Never>?
    private var stopping = false
    private var publication: NativeClipboardPublication?
    private var copySequence: UInt64 = 0
    private var workflowPublishing = false
    private var publishedHistoryID: UUID?
    private var currentProtection: UUID?
    private var ownedGeneration: Int?
    private var retiredProtections: Set<UUID> = []
    private var generationMonitor: Task<Void, Never>?
    private var diagnosticError: String? {
        didSet { DFLog.change("runtime", "diagnosticError", from: oldValue, to: diagnosticError, level: .error) }
    }
    @Published private(set) var devices: DevicesModel?
    private(set) var workflows: NativeWorkflowSession?
    private(set) var localDeviceFingerprint: String?
    private var workflowTransition: Task<Void, Never>?
    private(set) var automation: NativeWorkflowAutomationController?
    private var automationBridge: WorkflowAutomationBridge?
    private var automationContexts: [UUID: AutomationRunContext] = [:]
    private var automationContextOrder: [UUID] = []
    private var automationWarnings: [String] = []
    private(set) var manualWorkflowRunActive = false
    let fileShelf = FileShelfController()
    private let finderMenu = FinderMenuController()
    lazy var lanWeb = LanWebSharingModel(runtime: self)
    lazy var aiIntegration = AIIntegrationModel(runtime: self)
    // Creating the model also creates a persistent key in the active directory.
    var readyAIIntegration: AIIntegrationModel? { isReady ? aiIntegration : nil }
    lazy var updates = NativeUpdateModel(runtime: self)
    lazy var remoteClipboardPaste = RemoteClipboardPasteController(
        board: board,
        isInputControlling: { [weak self] in self?.devices?.inputControlling == true }
    )

    struct AutomationRunContext {
        let generation: Int
        let pasteTarget: NativeWorkflowPasteTarget?
    }

    init(directory: URL, board: NSPasteboard, ephemeral: Bool,
         downloadsDirectory: URL = .downloadsDirectory) {
        self.directory = directory
        self.downloadsDirectory = downloadsDirectory
        self.board = board
        self.ephemeral = ephemeral
        clipboardReader = ClipboardCaptureWorkerClient(
            executable: ClipboardCaptureWorkerClient.resolveExecutable(
                near: OCRWorkerClient.bundledExecutable
            )
        )
    }
    func start() {
        guard !opening, !isReady, !stopping else { return }
        // Retry a failed selection from the original base. Once admitted, keep
        // all services and settings bound to the same store for this process.
        if preferencesStore == nil {
            do {
                directory = try NativeDataDirectory.active(in: directory)
            } catch {
                if error is DecodingError || (error as? CocoaError)?.code == .fileReadCorruptFile {
                    startupError = "数据目录记录格式不正确或与完成记录不匹配。请检查记录后重试。"
                } else {
                    startupError = "无法读取数据目录记录或对应的本机数据。请检查文件是否齐全及访问权限后重试。"
                }
                recordFailure(error)
                return
            }
            if !ephemeral { HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: directory) }
            preferencesStore = NativePreferencesStore(directory: directory.appendingPathComponent("Settings"))
        }
        guard let preferencesStore else { return }
        opening = true
        stopping = false
        startupError = nil
        startupTask = Task {
            do {
                let loaded = try await preferencesStore.load()
                preferences = loaded
                automaticHistory = loaded.automaticHistory && loaded.isFeatureEnabled(.clipboard)
                preferencesLoaded = true
                let limits = try HistoryLimits(
                    entries: loaded.historyEntries,
                    unlimitedEntries: true,
                    bytes: loaded.historyPayloadBytes,
                    unlimitedBytes: loaded.historyUnlimitedCapacity,
                    syncBufferBytes: loaded.clipboardSyncBufferBytes,
                    unlimitedSyncBuffer: loaded.clipboardSyncBufferUnlimited
                )
                let opened = try await HistorySession.open(directory: directory, ephemeralIdentity: ephemeral, limits: limits)
                session = opened
                let source = await opened.source
                // Marker reads run in the disposable helper. A timeout, an
                // unknown reply or a generation change skips reconciliation:
                // no materialization or protection token is released on a
                // guess, so published files survive until a later startup.
                let markers: ClipboardMarkerSnapshot?
                do {
                    markers = try await clipboardReader.readMarkers(name: board.name.rawValue)
                } catch {
                    recordFailure(error)
                    markers = nil
                }
                await openTransferLibrary(markers: markers)
                if let markers, board.changeCount == markers.generation {
                    let marker = markers.values[NativeClipboardPublication.originType.rawValue]
                        .flatMap { String(data: $0, encoding: .utf8) }?
                        .split(separator: ":") ?? []
                    let currentOffer = marker.count == 4 && marker[0] == "v2" && marker[1] == source.fingerprint ? UUID(uuidString: String(marker[2])) : nil
                    currentProtection = try await opened.reconcileCurrent(offerID: currentOffer)
                    ownedGeneration = currentProtection == nil ? nil : markers.generation
                } else if markers != nil {
                    recordFailure(ClipboardCaptureError.changedDuringRead)
                }
                // Device sessions negotiate workflow support once, when the main connection opens.
                localDeviceFingerprint = source.fingerprint
                retryWorkflows()
                await workflowTransition?.value
                isReady = true
                onReady?()
                onReady = nil
                DFLog.info("runtime", "运行时已就绪：ephemeral=\(ephemeral)，功能=\(NativeFeature.allCases.filter { loaded.isFeatureEnabled($0) }.map { String(describing: $0) }.joined(separator: ","))")
                updates.start(ephemeral: ephemeral)
                if !ephemeral, loaded.isFeatureEnabled(.files) {
                    lanWeb.restoreIfEnabled(loaded.lanWebEnabled)
                }
                if !ephemeral {
                    aiIntegration.restoreIfEnabled(loaded.aiMcpEnabled, preferredPort: loaded.aiMcpPort)
                }
                if !stopping { monitorOwnership(); startHistoryMaintenance(); scheduleAutomaticOCR() }
                if !stopping, !ephemeral {
                    if loaded.fileShelfAvailable { fileShelf.start(runtime: self) }
                    finderMenu.start(runtime: self)
                    devicesModel().mouseProfilesModel.setFeatureAllowsMapping(loaded.isFeatureEnabled(.mouse))
                    await devicesModel().start()
                }
            } catch {
                try? await session?.close()
                await transfers?.close(); transfers = nil
                localDeviceFingerprint = nil
                session = nil
                recordFailure(error)
                startupError = HistoryPresentation.recovery(error)
            }
            opening = false
        }
    }
    private func openTransferLibrary(markers: ClipboardMarkerSnapshot? = nil) async {
        do {
            let library = try await TransferLibrary.open(directory: transferDirectory, quotaBytes: preferences.transferPayloadBytes)
            do {
                if let markers, board.changeCount == markers.generation {
                    let reference = markers.values[Self.fileMarker.rawValue].flatMap { try? JSONDecoder().decode(FileReference.self, from: $0) }
                    let keep = try await library.receiver.reconcileMaterializations(transferID: reference?.transferID, protection: reference?.token)
                    if keep { fileReference = reference; fileGeneration = markers.generation }
                }
            } catch {
                await library.close(); throw error
            }
            guard !stopping else { await library.close(); return }
            transfers = library; transferLibraryError = nil; transferLibraryCanReset = false
        } catch {
            recordFailure(error)
            transferLibraryCanReset = error as? TransferError != .alreadyOpen
            transferLibraryError = transferLibraryCanReset
                ? "文件传输缓存无法打开。可以移出旧缓存并重建；剪贴板历史不受影响。"
                : "文件传输缓存正在被另一个 DeskFuse 实例使用。请退出另一个实例后重新打开 DeskFuse。"
        }
    }
    func resetTransferLibrary() async {
        guard transferLibraryCanReset, transfers == nil, !stopping else { return }
        transferLibraryCanReset = false
        do {
            let markers = try await clipboardReader.readMarkers(name: board.name.rawValue)
            guard !stopping else { return }
            guard board.changeCount == markers.generation else { throw ClipboardCaptureError.changedDuringRead }
            guard markers.values[Self.fileMarker.rawValue] == nil else {
                transferLibraryError = "当前剪贴板仍引用下载的文件。请先粘贴并复制其他内容，再重建文件缓存。"
                transferLibraryCanReset = true
                return
            }
            try TransferLibrary.setAsideUnavailableCache(directory: transferDirectory)
            await openTransferLibrary()
            guard transfers != nil, !stopping else { return }
            devices?.objectWillChange.send()
            for session in devices?.sessions ?? [] {
                guard !stopping else { return }
                await session.reconnectForFiles(automatic: true)
            }
        } catch {
            recordFailure(error)
            transferLibraryCanReset = !stopping && error as? TransferError != .alreadyOpen
            transferLibraryError = "暂时无法安全重建文件缓存。请确认剪贴板内容未在变化后重试。"
        }
    }
    func devicesModel() -> DevicesModel {
        if let devices { return devices }
        let model = DevicesModel(directory: directory.appendingPathComponent("Peers", isDirectory: true), ephemeral: ephemeral, runtime: self)
        model.onInputActivityChanged = { [weak keepAwake] controlling, controlled in
            keepAwake?.updateInput(isControlling: controlling, isBeingControlled: controlled)
        }
        model.onPairingRequestPresented = { [weak self] in
            self?.onPairingRequest?()
        }
        model.sharedShelf.bind(fileShelf)
        devices = model
        DeskFuseSupport.devices = model
        return model
    }

    func updateClipboardSyncDeviceCount(_ count: Int, paused: Int) {
        if clipboardPausedDeviceCount != paused { clipboardPausedDeviceCount = paused }
        guard clipboardSyncDeviceCount != count else { return }
        clipboardSyncDeviceCount = count
        monitorOwnership()
    }
    var updateActivityInProgress: Bool {
        if lanWeb.tasks.contains(where: \.isActive) { return true }
        guard let devices else { return false }
        return devices.inputControlling || devices.inputReceiving || devices.startingInput || devices.switchingInput ||
            devices.sessions.contains(where: \.updateActivityInProgress)
    }
    func peerSession(forFingerprint fingerprint: String) -> DevicesPeerSession? {
        devices?.session(forFingerprint: fingerprint)
    }
    func retryWorkflows() {
        guard !stopping, preferences.isFeatureEnabled(.workflows), workflows == nil,
              let fingerprint = localDeviceFingerprint else { return }
        workflowError = nil
        let previous = workflowTransition
        workflowTransition = Task {
            await previous?.value
            guard !Task.isCancelled, !stopping, preferences.isFeatureEnabled(.workflows),
                  workflows == nil else { return }
            await openWorkflows(deviceID: fingerprint)
        }
    }

    private func disableWorkflows() {
        let previous = workflowTransition
        previous?.cancel()
        let controller = automation
        let session = workflows
        workflowReady = false
        workflowError = nil
        for peer in devices?.sessions ?? [] { peer.stopWorkflows() }
        automation = nil
        automationBridge = nil
        workflows = nil
        automationContexts.removeAll()
        automationContextOrder.removeAll()
        automationWarnings.removeAll()
        // Reopening must wait for the old store leases, even after a rapid off/on toggle.
        workflowTransition = Task {
            await previous?.value
            await controller?.shutdown()
            await session?.close()
        }
    }

    private func openWorkflows(deviceID: String) async {
        do {
            let opened = try await NativeWorkflowSession.open(
                directory: directory.appendingPathComponent("Workflows", isDirectory: true),
                localDeviceID: deviceID
            )
            guard !stopping, !Task.isCancelled else {
                await opened.close()
                return
            }
            let bridge = WorkflowAutomationBridge(runtime: self)
            let controller = NativeWorkflowAutomationController(
                directory: directory.appendingPathComponent("Workflows/Automation", isDirectory: true),
                hooks: bridge.hooks(),
                pasteboard: board
            )
            if !ephemeral {
                do {
                    try await controller.loadDocument()
                    let snapshot = await controller.snapshot()
                    if !stopping, !Task.isCancelled, snapshot.rules.contains(where: { $0.isEnabled }) {
                        try await controller.start()
                    }
                } catch {
                    if !Task.isCancelled { recordFailure(error) }
                }
            }
            guard !stopping, !Task.isCancelled else {
                await controller.shutdown()
                await opened.close()
                return
            }
            workflows = opened
            automationBridge = bridge
            automation = controller
            workflowReady = true
        } catch {
            guard !stopping, !Task.isCancelled else { return }
            workflowError = "请确认工作流目录可读写，并退出其他 DeskFuse 实例后重试。剪贴板历史和设备连接不受影响。"
            recordFailure(error)
        }
    }
    func setAutomaticHistory(_ enabled: Bool) {
        guard preferencesLoaded, !stopping else { return }
        if !enabled { pendingHistoryInput = nil }
        var next = preferences; next.automaticHistory = enabled; updatePreferences(next)
    }
    func setFeature(_ feature: NativeFeature, enabled: Bool) {
        guard preferencesLoaded, !stopping else { return }
        updatePreferences { $0.setFeature(feature, enabled: enabled) }
    }
    var canChangeKeepAwake: Bool { preferencesLoaded && !stopping }

    func setKeepAwake(_ mode: NativeKeepAwake.Mode) {
        guard canChangeKeepAwake else { return }
        if preferences.keepAwakeMode == mode {
            keepAwake.select(mode) // Retry a failed assertion without rewriting preferences.
        } else {
            updatePreferences { $0.keepAwakeMode = mode }
        }
    }

    func updatePreferences(_ mutate: (inout NativePreferences) -> Void) {
        var next = preferences
        mutate(&next)
        updatePreferences(next)
    }

    func updatePreferences(_ next: NativePreferences) {
        guard let preferencesStore, preferencesLoaded, !stopping else { return }
        let previous = preferences
        do {
            let validated = try next.validated()
            preferences = validated
            automaticHistory = validated.automaticHistory && validated.isFeatureEnabled(.clipboard)
            preferencesDirty = true; preferencesError = nil
            applyFeatureTransitions(from: previous, to: validated)
            monitorOwnership()
        } catch { preferencesError = "设置超出支持范围，请调整后重试。"; return }
        guard preferencesWriter == nil else { return }
        preferencesSaving = true
        preferencesWriter = Task {
            defer { preferencesWriter = nil; preferencesSaving = false }
            while preferencesDirty {
                preferencesDirty = false
                let next = preferences
                do { try await preferencesStore.save(next); preferencesError = nil }
                catch { preferencesError = "设置未能保存。请检查磁盘空间和数据目录权限，再重试。"; recordFailure(error) }
            }
        }
    }

    private func applyFeatureTransitions(from previous: NativePreferences, to current: NativePreferences) {
        if previous.newPairingPaused != current.newPairingPaused {
            devices?.newPairingPreferenceChanged()
        }
        if previous.automaticHistory != current.automaticHistory {
            DFLog.info("settings", "automatic history=\(current.automaticHistory)")
        }
        for feature in NativeFeature.allCases where previous.isFeatureEnabled(feature) != current.isFeatureEnabled(feature) {
            DFLog.info("settings", "feature=\(feature.rawValue) enabled=\(current.isFeatureEnabled(feature))")
        }
        if previous.isFeatureEnabled(.clipboard), !current.isFeatureEnabled(.clipboard) {
            pendingHistoryInput = nil
            readyAIIntegration?.selectionStore.revokeAll()
        }
        let wasAutoOCR = previous.automaticImageOCR && previous.isFeatureEnabled(.clipboard)
        let nowAutoOCR = current.automaticImageOCR && current.isFeatureEnabled(.clipboard)
        if wasAutoOCR, !nowAutoOCR {
            cancelAutomaticOCR()
        } else if !wasAutoOCR, nowAutoOCR {
            automaticOCRSkippedIDs.removeAll()
            scheduleAutomaticOCR()
        }
        if previous.isFeatureEnabled(.clipboard) != current.isFeatureEnabled(.clipboard)
            || previous.clipboardPausedPeers != current.clipboardPausedPeers
            || previous.clipboardDirections != current.clipboardDirections {
            for session in devices?.sessions ?? [] where previous.allowsClipboardSync(for: session.id) != current.allowsClipboardSync(for: session.id)
                || previous.clipboardDirection(for: session.id) != current.clipboardDirection(for: session.id) {
                session.refreshClipboardSyncPreference()
            }
            devices?.clipboardSyncStateChanged()
        }
        if previous.fileShelfAvailable != current.fileShelfAvailable {
            if !current.fileShelfAvailable { fileShelf.stop() }
            else if !ephemeral { fileShelf.start(runtime: self) }
        }
        if previous.isFeatureEnabled(.files), !current.isFeatureEnabled(.files) {
            lanWeb.setEnabled(false, persist: false)
        } else if !previous.isFeatureEnabled(.files), current.isFeatureEnabled(.files), !ephemeral {
            lanWeb.restoreIfEnabled(current.lanWebEnabled)
        }
        if previous.isFeatureEnabled(.input) != current.isFeatureEnabled(.input) {
            devices?.refreshPointerTrail()
        }
        if previous.isFeatureEnabled(.input), !current.isFeatureEnabled(.input) {
            devices?.setScreenCrossing(false)
            devices?.endInputControl()
            devices?.stopInput()
        }
        if previous.isFeatureEnabled(.remoteControl) != current.isFeatureEnabled(.remoteControl) {
            if !current.isFeatureEnabled(.remoteControl) {
                RemoteWindowManager.shared.closeAll()
                RemoteHostParkedStreams.shared.destroyAll()
            }
            devices?.remoteControlFeatureChanged()
        }
        devices?.sharedShelf.reconcile()
        if previous.isFeatureEnabled(.microphone) != current.isFeatureEnabled(.microphone) {
            // Policy turns consent off (stopping both directions) or back on.
            devices?.microphoneDemandChanged()
        }
        if previous.isFeatureEnabled(.mouse), !current.isFeatureEnabled(.mouse) {
            devices?.mouseHardware.stop()
            devices?.mouseProfilesModel.setFeatureAllowsMapping(false)
        } else if !previous.isFeatureEnabled(.mouse), current.isFeatureEnabled(.mouse) {
            devicesModel().mouseProfilesModel.setFeatureAllowsMapping(true)
            devicesModel().mouseHardware.startBackground()
        }
        let limitsChanged = previous.historyEntries != current.historyEntries
            || previous.historyPayloadBytes != current.historyPayloadBytes
            || previous.historyUnlimitedCapacity != current.historyUnlimitedCapacity
            || previous.clipboardSyncBufferBytes != current.clipboardSyncBufferBytes
            || previous.clipboardSyncBufferUnlimited != current.clipboardSyncBufferUnlimited
        let retentionChanged = previous.historyRetentionDays != current.historyRetentionDays
        if (limitsChanged || retentionChanged), let session {
            Task { @MainActor [weak self] in
                guard let self, !self.stopping else { return }
                do {
                    if limitsChanged {
                        let updated = try HistoryLimits(
                            entries: current.historyEntries,
                            unlimitedEntries: true,
                            bytes: current.historyPayloadBytes,
                            unlimitedBytes: current.historyUnlimitedCapacity,
                            syncBufferBytes: current.clipboardSyncBufferBytes,
                            unlimitedSyncBuffer: current.clipboardSyncBufferUnlimited
                        )
                        try await session.updateLimits(updated)
                    }
                    if retentionChanged, let days = current.historyRetentionDays {
                        _ = try await session.pruneHistory(retentionDays: days)
                    }
                    self.historyChanged()
                } catch {
                    self.recordFailure(error)
                }
            }
        }
        if previous.isFeatureEnabled(.workflows) != current.isFeatureEnabled(.workflows) {
            if current.isFeatureEnabled(.workflows) { retryWorkflows() }
            else { disableWorkflows() }
        }
        if previous.automaticPeerUpdate != current.automaticPeerUpdate {
            updates.automaticPeerUpdateChanged(enabled: current.automaticPeerUpdate)
        }
    }
    func resetPreferencesAndRetry() {
        guard let preferencesStore else { return }
        guard !opening, !stopping, !preferencesLoaded else { return }
        opening = true; preferencesSaving = true
        startupTask = Task {
            do {
                let defaults = NativePreferences.appDefaults
                try await preferencesStore.save(defaults)
                preferences = defaults; preferencesLoaded = true; preferencesError = nil
                preferencesSaving = false; opening = false
                if !stopping { start() }
            } catch {
                recordFailure(error); preferencesError = "默认设置未能保存，请检查磁盘空间与数据目录权限。"
                preferencesSaving = false; opening = false
            }
        }
    }
    func saveScreenLayout(peer: DeviceID, layout: PeerScreenLayout) {
        guard isReady, !stopping else { return }
        var next = preferences; next.screenLayouts[peer.fingerprint] = layout; updatePreferences(next)
    }
    func historyChanged() {
        historyRevision += 1
        scheduleAutomaticOCR()
        devices?.notifyClipboardCollectionsChanged()
    }

    func handleHistoryRemoved(_ removedIDs: Set<UUID>) {
        guard !removedIDs.isEmpty else { return }
        if let publishedHistoryID, removedIDs.contains(publishedHistoryID) {
            self.publishedHistoryID = nil
            self.currentProtection = nil
        }
        historyChanged()
    }

    private var allowsAutomaticOCR: Bool {
        !stopping && isReady && !ephemeral
            && preferences.automaticImageOCR
            && preferences.isFeatureEnabled(.clipboard)
    }

    private func cancelAutomaticOCR() {
        automaticOCRRescanRequested = false
        automaticOCRTask?.cancel()
        automaticOCRTask = nil
    }

    func scheduleAutomaticOCR() {
        guard allowsAutomaticOCR else { return }
        automaticOCRRescanRequested = true
        guard automaticOCRTask == nil else { return }
        automaticOCRTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.automaticOCRTask = nil }
            while self.automaticOCRRescanRequested, self.allowsAutomaticOCR, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard self.allowsAutomaticOCR, !Task.isCancelled else { return }
                self.automaticOCRRescanRequested = false
                guard let session = self.session else { return }
                let pending: [UUID]
                do {
                    pending = try await session.pendingOCRHistoryIDs(limit: 48)
                        .filter { !self.automaticOCRSkippedIDs.contains($0) }
                } catch {
                    return
                }
                guard !pending.isEmpty else { continue }
                var completedSinceRefresh = 0
                var lastRefreshAt = ContinuousClock.now
                for id in pending {
                    guard self.allowsAutomaticOCR, !Task.isCancelled else { break }
                    do {
                        _ = try await session.recognizeText(id)
                        guard !Task.isCancelled, !self.stopping else { return }
                        completedSinceRefresh += 1
                        let now = ContinuousClock.now
                        if completedSinceRefresh >= 8 || now - lastRefreshAt >= .seconds(1) {
                            self.historyRevision += 1
                            completedSinceRefresh = 0
                            lastRefreshAt = now
                        }
                    } catch is CancellationError {
                        if completedSinceRefresh > 0, !self.stopping { self.historyRevision += 1 }
                        return
                    } catch LocalOCRError.busy {
                        try? await Task.sleep(for: .milliseconds(350))
                        self.automaticOCRRescanRequested = true
                        break
                    } catch LocalOCRError.unavailable {
                        if completedSinceRefresh > 0, !self.stopping { self.historyRevision += 1 }
                        return
                    } catch {
                        if self.automaticOCRSkippedIDs.count >= 512 {
                            self.automaticOCRSkippedIDs.removeAll(keepingCapacity: true)
                        }
                        self.automaticOCRSkippedIDs.insert(id)
                    }
                }
                if completedSinceRefresh > 0, !Task.isCancelled, !self.stopping {
                    self.historyRevision += 1
                }
                if pending.count == 48 {
                    self.automaticOCRRescanRequested = true
                }
            }
        }
    }
    func capture() async throws -> UUID {
        try await captureHistory(expectedGeneration: board.changeCount,
                                 bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }
    func capture(_ observation: ObservedClipboard) async throws -> UUID {
        do {
            return try await captureHistory(expectedGeneration: observation.generation, bundleID: observation.bundleID,
                                            automatic: true)
        } catch let captureError as ClipboardCaptureError where captureError == .empty || captureError == .unsupported {
            scheduleObservedClipboardRetry(observation)
            throw captureError
        }
    }
    func captureConcealed() async throws -> MaterializedClipboard {
        try await captureConcealedPayload(
            expectedGeneration: board.changeCount,
            bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            automatic: false
        )
    }
    func captureConcealed(_ observation: ObservedClipboard) async throws -> MaterializedClipboard {
        do {
            return try await captureConcealedPayload(
                expectedGeneration: observation.generation,
                bundleID: observation.bundleID,
                automatic: true
            )
        } catch let captureError as ClipboardCaptureError where captureError == .empty || captureError == .unsupported {
            scheduleObservedClipboardRetry(observation)
            throw captureError
        }
    }
    private func captureConcealedPayload(expectedGeneration: Int, bundleID: String?, automatic: Bool) async throws -> MaterializedClipboard {
        try Task.checkCancellation()
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        guard board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
        if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) {
            throw AppHistoryPolicyError.excludedApplication
        }
        let name = board.name.rawValue
        let snapshot = try await session.captureConcealed(
            pasteboardName: name,
            expectedChangeCount: expectedGeneration,
            sourceAppID: bundleID,
            automaticSync: automatic
        )
        try Task.checkCancellation()
        guard !stopping, board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
        return snapshot
    }
    private func captureHistory(expectedGeneration: Int, bundleID: String?, automatic: Bool = false) async throws -> UUID {
        while let request = historyCaptureRequest {
            try Task.checkCancellation()
            guard !stopping else { throw AppActionError.sessionUnavailable }
            if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) {
                throw AppHistoryPolicyError.excludedApplication
            }
            if request.generation == expectedGeneration, request.bundleID == bundleID, request.automatic == automatic {
                defer { if historyCaptureRequest?.id == request.id { historyCaptureRequest = nil } }
                let id = try await request.task.value
                try Task.checkCancellation()
                historyCaptureNotice = nil
                guard !stopping, board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
                return id
            }
            // A new generation waits for the bounded old helper instead of
            // racing its single-client busy gate. Never cancel other consumers.
            _ = try? await request.task.value
            if historyCaptureRequest?.id == request.id { historyCaptureRequest = nil }
        }
        try Task.checkCancellation()
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        guard board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
        if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) {
            throw AppHistoryPolicyError.excludedApplication
        }
        let name = board.name.rawValue
        let request = HistoryCaptureRequest(id: UUID(), generation: expectedGeneration, bundleID: bundleID,
            automatic: automatic, task: Task {
                try await session.capture(pasteboardName: name, expectedChangeCount: expectedGeneration,
                                          sourceAppID: bundleID, automaticSync: automatic)
            })
        historyCaptureRequest = request
        defer { if historyCaptureRequest?.id == request.id { historyCaptureRequest = nil } }
        let id = try await request.task.value
        try Task.checkCancellation()
        historyCaptureNotice = nil
        guard !stopping, board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
        return id
    }
    private func startHistoryMaintenance() {
        historyMaintenance?.cancel()
        historyMaintenance = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, !self.stopping, let session = self.session else { return }
                if let receiver = await self.transfers?.receiver {
                    let evicted = await receiver.takeEvictedHistory()
                    if !evicted.isEmpty {
                        _ = try? await session.remove(evicted, options: .explicitUnprotected)
                        self.historyChanged()
                    }
                    do {
                        for (transferID, historyID) in await receiver.historyReferences() {
                            if try await session.fileReference(historyID) == nil {
                                try await receiver.removeExpiredHistory(transferID: transferID, historyID: historyID)
                            }
                        }
                    } catch { self.recordFailure(error) }
                }
                // Wait for durable preferences; a failed save must not make an
                // uncommitted age policy delete history.
                guard !self.preferencesSaving, self.preferencesError == nil,
                      let days = self.preferences.historyRetentionDays else { continue }
                do {
                    let removed = try await session.pruneHistory(retentionDays: days)
                    if removed > 0 { self.historyChanged() }
                } catch is CancellationError { return }
                catch { self.recordFailure(error) }
            }
        }
    }
    func captureForSharing() async throws -> UUID {
        guard !stopping else { throw AppActionError.sessionUnavailable }
        // An explicit send may re-share our verified current publication. Do
        // not trust an arbitrary origin marker or bypass automatic loop guards.
        if let publication, publication.stillOwnsClipboard, let publishedHistoryID { return publishedHistoryID }
        return try await capture()
    }
    func supersedeClipboardForExplicitWrite() {
        copySequence &+= 1
        remoteClipboardPaste.supersedeByLocalCopy()
    }

    func copyOrdered(_ ids: [UUID], admitted: @MainActor () -> Bool) async throws {
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        let generation = board.changeCount
        let sequence = copySequence
        if ids.count == 1, let id = ids.first {
            try await copy(id, expectedGeneration: generation, admitted: admitted)
            return
        }
        var batch = OrderedClipboard()
        for id in ids {
            try Task.checkCancellation()
            guard admitted(), !stopping, sequence == copySequence, generation == board.changeCount else {
                throw AppActionError.clipboardChanged
            }
            if let reference = try await session.fileReference(id) {
                guard case let .local(urls) = reference else { throw OrderedClipboard.fileError }
                try batch.append(files: urls)
                continue
            }
            let payload: MaterializedClipboard
            do {
                payload = try await session.publication(id)
            } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
                guard admitted(), await devices?.fetchClipboard(historyID: id) == true else { throw original }
                payload = try await session.publication(id)
            }
            try batch.append(payload)
        }
        let items = try batch.items()
        for item in items {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCaptureWire.originType))
        }
        try Task.checkCancellation()
        guard !stopping, admitted(), sequence == copySequence, generation == board.changeCount else {
            throw AppActionError.clipboardChanged
        }
        supersedeClipboardForExplicitWrite()
        board.prepareLocalContents()
        guard board.writeObjects(items) else { throw ClipboardError.publicationFailed }
        publication?.cancel()
        DFLog.info("clipboard", "ordered copy count=\(ids.count)")
        publication = nil
        publishedHistoryID = nil
        if let currentProtection { retiredProtections.insert(currentProtection); self.currentProtection = nil }
        ownedGeneration = board.changeCount
        monitorOwnership()
    }

    func copyPlainText(_ text: String, historyID: UUID) async throws {
        supersedeClipboardForExplicitWrite()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCaptureWire.originType))
        board.prepareLocalContents()
        guard board.writeObjects([item]) else {
            throw ClipboardError.publicationFailed
        }
        publication?.cancel()
        publication = nil
        publishedHistoryID = nil
        ownedGeneration = board.changeCount
        monitorOwnership()
        DFLog.info("clipboard", "plain text copied")
        try? await session?.markUsed(historyID)
        historyChanged()
    }

    func copy(
        _ id: UUID,
        expectedGeneration: Int? = nil,
        isUserInitiated: Bool = true,
        admitted: @MainActor () -> Bool = { true }
    ) async throws {
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        let sequence: UInt64
        if isUserInitiated {
            copySequence &+= 1
            sequence = copySequence
            remoteClipboardPaste.supersedeByLocalCopy()
        } else {
            sequence = copySequence
        }
        if let expectedGeneration {
            guard board.changeCount == expectedGeneration else { throw AppActionError.clipboardChanged }
        }
        guard admitted() else { throw AppActionError.clipboardChanged }
        let fileCopyGeneration = board.changeCount
        if let reference = try await session.fileReference(id) {
            try Task.checkCancellation()
            guard !stopping, sequence == copySequence, admitted(), board.changeCount == fileCopyGeneration else { throw AppActionError.clipboardChanged }
            switch reference {
            case .local(let urls):
                guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw FinderHistoryError.missingOriginal }
                let items = urls.map { url in
                    let item = NSPasteboardItem()
                    item.setString(url.absoluteString, forType: .fileURL)
                    item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCaptureWire.originType))
                    return item
                }
                board.prepareLocalContents()
                guard board.writeObjects(items) else { throw ClipboardError.publicationFailed }
                let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
                board.addTypes([filenamesType], owner: nil)
                _ = board.setPropertyList(urls.map(\.path), forType: filenamesType)
                publication?.cancel(); publication = nil; publishedHistoryID = nil
                ownedGeneration = board.changeCount
                monitorOwnership()
            case .remote(let transferID, let fingerprint, let hash):
                guard let transfers else { throw AppActionError.sessionUnavailable }
                let manifest = try await transfers.receiver.manifest(transferID)
                guard manifest.sha256 == hash else { throw HistoryError.integrityFailure }
                guard sequence == copySequence, admitted() else { throw AppActionError.clipboardChanged }
                try await copyFiles(manifest, source: DeviceID(spkiSHA256: Array(fingerprint)), expectedGeneration: fileCopyGeneration)
            }
            if isUserInitiated {
                try? await session.markUsed(id)
                historyChanged()
            }
            return
        }
        let payload = try await session.publication(id)
        try Task.checkCancellation()
        guard !stopping else { throw AppActionError.sessionUnavailable }
        guard sequence == copySequence, admitted() else { throw AppActionError.clipboardChanged }
        if let expectedGeneration {
            guard board.changeCount == expectedGeneration else { throw AppActionError.clipboardChanged }
        }
        let protection = try await session.protect(id)
        let previousProtection = currentProtection
        do {
            try Task.checkCancellation()
            guard !stopping else { throw AppActionError.sessionUnavailable }
            guard sequence == copySequence, admitted() else { throw AppActionError.clipboardChanged }
            if let expectedGeneration {
                guard board.changeCount == expectedGeneration else { throw AppActionError.clipboardChanged }
            }
            if !isUserInitiated { await session.noteRemoteApply(payload) }
            let next = try NativeClipboardPublication(materialized: payload, pasteboard: board)
            DFLog.info("clipboard", "published userInitiated=\(isUserInitiated) formats=\(payload.offer.representations.count)")
            let old = publication
            publication = next
            publishedHistoryID = id
            currentProtection = protection
            ownedGeneration = next.generation
            monitorOwnership()
            old?.cancel()
        } catch { try? await session.release(protection); throw error }
        if let previousProtection {
            do { try await session.release(previousProtection) }
            catch { retiredProtections.insert(previousProtection) }
        }
        if !retiredProtections.isEmpty {
            for token in Array(retiredProtections) {
                if (try? await session.release(token)) != nil {
                    retiredProtections.remove(token)
                }
            }
        }
        if isUserInitiated {
            try? await session.markUsed(id)
            historyChanged()
        } else if (try? await session.recallDownloadedText(id, snapshot: payload)) == true {
            historyChanged()
        }
    }

    func copyConcealed(
        _ snapshot: MaterializedClipboard,
        expectedGeneration: Int? = nil,
        admitted: @MainActor () -> Bool = { true }
    ) async throws {
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        let sequence = copySequence
        if let expectedGeneration {
            guard board.changeCount == expectedGeneration else { throw AppActionError.clipboardChanged }
        }
        guard admitted() else { throw AppActionError.clipboardChanged }
        await session.noteRemoteApply(snapshot)
        try Task.checkCancellation()
        guard !stopping else { throw AppActionError.sessionUnavailable }
        guard sequence == copySequence, admitted() else { throw AppActionError.clipboardChanged }
        if let expectedGeneration {
            guard board.changeCount == expectedGeneration else { throw AppActionError.clipboardChanged }
        }
        let next = try NativeClipboardPublication(materialized: snapshot, pasteboard: board)
        DFLog.info("clipboard", "published concealed formats=\(snapshot.offer.representations.count)")
        let old = publication
        let previousProtection = currentProtection
        publication = next
        publishedHistoryID = nil
        currentProtection = nil
        ownedGeneration = next.generation
        monitorOwnership()
        old?.cancel()
        if let previousProtection {
            do { try await session.release(previousProtection) }
            catch { retiredProtections.insert(previousProtection) }
        }
        if !retiredProtections.isEmpty {
            for token in Array(retiredProtections) {
                if (try? await session.release(token)) != nil {
                    retiredProtections.remove(token)
                }
            }
        }
    }

    func copyFiles(_ manifest: TransferManifest, source: DeviceID, expectedGeneration: Int? = nil) async throws {
        guard !stopping, let transfers else { throw AppActionError.sessionUnavailable }
        defer { monitorOwnership() }
        let generation = expectedGeneration ?? board.changeCount
        guard board.changeCount == generation else { throw AppActionError.clipboardChanged }
        let result = try await transfers.receiver.materialize(transferID: manifest.transferID, source: source, manifestHash: manifest.sha256)
        let next = FileReference(transferID: result.transferID, token: result.protection)
        do {
            try Task.checkCancellation()
            guard !stopping, board.changeCount == generation else { throw AppActionError.clipboardChanged }
            let marker = try JSONEncoder().encode(next)
            let items = result.roots.map { url -> NSPasteboardItem in
                let item = NSPasteboardItem(); item.setString(url.absoluteString, forType: .fileURL)
                item.setData(marker, forType: Self.fileMarker); return item
            }
            board.prepareLocalContents()
            guard board.writeObjects(items) else { throw ClipboardError.publicationFailed }
            if let old = fileReference { retiredFiles.insert(old) }
            fileReference = next; fileGeneration = board.changeCount
            publication?.cancel(); publication = nil; publishedHistoryID = nil
        } catch {
            let publicationError = error
            // A partial AppKit publication can already expose a URL. Retain its
            // token if our marker is present; otherwise release it explicitly.
            let expected = try? JSONEncoder().encode(next)
            var observed: Data?
            do {
                let snapshot = try await clipboardReader.readMarkers(
                    name: board.name.rawValue
                )
                guard snapshot.generation == board.changeCount else {
                    throw ClipboardCaptureError.changedDuringRead
                }
                observed = snapshot.values[Self.fileMarker.rawValue]
            } catch {
                // Publication outcome is unknown. Keep the token instead of
                // releasing files that may already be visible to another app.
                if let old = fileReference { retiredFiles.insert(old) }
                fileReference = next; fileGeneration = board.changeCount
                throw publicationError
            }
            if observed == expected {
                if let old = fileReference { retiredFiles.insert(old) }
                fileReference = next; fileGeneration = board.changeCount
            } else { try? await transfers.receiver.releaseMaterialization(transferID: next.transferID, protection: next.token) }
            throw publicationError
        }
    }
    func copyRecognizedText(_ text: String) throws {
        guard !stopping, isReady else { throw AppActionError.sessionUnavailable }
        supersedeClipboardForExplicitWrite()
        board.prepareLocalContents()
        guard board.setString(text, forType: .string) else { throw ClipboardError.publicationFailed }
    }
    @MainActor
    func publishWorkflowResult(
        _ result: WorkflowExecutionResult,
        expectedGeneration: Int,
        pasteTarget: NativeWorkflowPasteTarget? = nil
    ) async throws -> NativeWorkflowPublication {
        guard !stopping, let workflowSession = workflows else { throw NativeWorkflowError.closed }
        guard !workflowPublishing else { throw NativeWorkflowError.publicationFailed }
        if result.output == .copy, board.changeCount != expectedGeneration {
            throw NativeWorkflowError.clipboardChanged
        }
        workflowPublishing = true
        defer { workflowPublishing = false }

        let staged = try await NativeWorkflowResultMaterializer.stage(
            result,
            baseDirectory: NativeWorkflowSession.resultsDirectory(under: directory),
            materializeText: result.output != .copy
        )
        do {
            guard !stopping, workflows === workflowSession else { throw NativeWorkflowError.closed }
            if result.output == .returnResult {
                return NativeWorkflowPublication(
                    files: staged.files.map(\.url),
                    copied: false,
                    textFile: staged.textFile
                )
            }
            if board.changeCount != expectedGeneration {
                if result.output == .paste {
                    return NativeWorkflowPublication(files: staged.files.map(\.url), copied: false,
                        paste: .unavailable(.clipboardChanged), textFile: staged.textFile)
                }
                throw NativeWorkflowError.clipboardChanged
            }
            guard result.output == .copy || result.output == .paste else {
                throw NativeWorkflowError.publicationFailed
            }
            let preflightFailure = result.output == .paste
                ? NativeWorkflowPasteController.preflight(pasteTarget)
                : nil
            if result.files.isEmpty {
                board.prepareLocalContents()
                guard board.setString(result.text, forType: .string) else {
                    throw NativeWorkflowError.publicationFailed
                }
            } else {
                var items: [NSPasteboardItem] = []
                for file in staged.files {
                    let item = NSPasteboardItem()
                    if let type = file.imageType, let data = file.imageData {
                        guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else {
                            throw NativeWorkflowError.publicationFailed
                        }
                    }
                    guard item.setString(file.url.absoluteString, forType: .fileURL) else {
                        throw NativeWorkflowError.publicationFailed
                    }
                    items.append(item)
                }
                board.prepareLocalContents()
                guard board.writeObjects(items) else {
                    throw NativeWorkflowError.publicationFailed
                }
            }
            let publishedGeneration = board.changeCount
            guard result.output == .paste else {
                return NativeWorkflowPublication(
                    files: staged.files.map(\.url),
                    copied: true,
                    textFile: staged.textFile
                )
            }
            if let preflightFailure {
                return NativeWorkflowPublication(
                    files: staged.files.map(\.url),
                    copied: true,
                    paste: .unavailable(preflightFailure),
                    textFile: staged.textFile
                )
            }
            guard let pasteTarget else {
                return NativeWorkflowPublication(
                    files: staged.files.map(\.url),
                    copied: true,
                    paste: .unavailable(.targetNotCaptured),
                    textFile: staged.textFile
                )
            }
            if let failure = NativeWorkflowPasteController.paste(
                into: pasteTarget,
                expectedChangeCount: publishedGeneration,
                pasteboard: board
            ) {
                return NativeWorkflowPublication(
                    files: staged.files.map(\.url),
                    copied: true,
                    paste: .unavailable(failure),
                    textFile: staged.textFile
                )
            }
            return NativeWorkflowPublication(
                files: staged.files.map(\.url),
                copied: true,
                paste: .pasted(pasteTarget),
                textFile: staged.textFile
            )
        } catch {
            let publicationError = error
            // Only delete staged results when a verified, bounded file URL
            // read proves nothing on the pasteboard references them. Timeout,
            // unknown reply or a generation change keeps the directory.
            if let snapshot = try? await clipboardReader.readFileReferences(
                name: board.name.rawValue
            ), snapshot.generation == board.changeCount {
                let exposed = snapshot.fileURLs
                let stagedPaths = Set(
                    staged.files.map { $0.url.standardizedFileURL.path.lowercased() }
                )
                let referencesStaged = exposed.contains {
                    stagedPaths.contains($0.standardizedFileURL.path.lowercased())
                }
                if !referencesStaged {
                    staged.remove()
                }
            }
            throw publicationError
        }
    }
    func close() async throws {
        stopping = true
        finderMenu.stop()
        fileShelf.stop()
        // Restore hardware mouse button diversion first so an update timeout or
        // slow network/OCR teardown never leaves physical buttons diverted.
        await devices?.mouseHardware.stopAndWait()
        await remoteClipboardPaste.stop()
        // Quit can arrive before Keychain/SQLite opening has returned. Settle
        // that owner before closing so it cannot publish a live session later.
        await startupTask?.value
        startupTask = nil
        await preferencesWriter?.value
        historyCaptureRequest?.task.cancel()
        _ = try? await historyCaptureRequest?.task.value
        historyCaptureRequest = nil
        historyMaintenance?.cancel(); await historyMaintenance?.value; historyMaintenance = nil
        automaticOCRRescanRequested = false
        automaticOCRTask?.cancel(); await automaticOCRTask?.value; automaticOCRTask = nil
        localClipboardRetryTask?.cancel(); await localClipboardRetryTask?.value; localClipboardRetryTask = nil
        automaticCaptureTask?.cancel(); await automaticCaptureTask?.value; automaticCaptureTask = nil
            onLocalClipboardChange = nil
            updates.stop()
            if preferencesStore != nil { aiIntegration.shutdown() }
            await lanWeb.shutdown()
            await devices?.close()
            if preferencesStore != nil { await aiIntegration.transferStore.drain() }
        do {
            try publication?.materializeBeforeExit()
            generationMonitor?.cancel()
            generationMonitor = nil
            // Materialized bytes no longer depend on a disk protection token.
            if let currentProtection { try await session?.release(currentProtection); self.currentProtection = nil }
            ownedGeneration = nil
            for token in retiredProtections { try await session?.release(token) }
            retiredProtections.removeAll()
            // Automatic rules, Carbon hot keys and clipboard observation are
            // stopped before the workflow session and history database close.
            disableWorkflows()
            await workflowTransition?.value
            workflowTransition = nil
            try await session?.close()
            // File URLs already handed to pasteboard survive quit; their current
            // durable protection is reconciled on the next app startup.
            await transfers?.close(); transfers = nil
            await preferencesStore?.close()
            await clipboardReader.close()
            manualWorkflowRunActive = false
            localDeviceFingerprint = nil
            session = nil
            keepAwake.select(.off)
            isReady = false
        } catch {
            stopping = false
            remoteClipboardPaste.resumeAfterCancelledQuit()
            if !ephemeral, isReady { finderMenu.start(runtime: self) }
            // Device resources have already closed. A cancelled quit may open
            // a fresh Devices model instead of reusing its terminal owner.
            devices = nil
            recordFailure(error)
            if isReady { monitorOwnership(); retryWorkflows() }
            throw error
        }
    }
    func diagnostics(error: String?) async -> String {
        let stats = try? await session?.statistics()
        let attempts = await session?.ocrWorkerAttempts() ?? []
        let workerDiagnostics = (try? JSONEncoder().encode(Array(attempts.suffix(6)))).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let captures = await session?.clipboardWorkerAttempts() ?? []
        let captureDiagnostics = (try? JSONEncoder().encode(Array(captures.suffix(6)))).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return "\(NativeAppIdentity.displayName)\nbundle=\(NativeAppIdentity.currentBundleID)\nOS=\(ProcessInfo.processInfo.operatingSystemVersionString)\nentries=\(stats?.entries ?? 0)\nlocal_payload_bytes=\(stats?.localBytes ?? 0)\nerror=\(error ?? "none")\ndetail=\(diagnosticError ?? "none")\nocr_attempts=\(workerDiagnostics)\nclipboard_attempts=\(captureDiagnostics)\n"
    }
    var automationController: NativeWorkflowAutomationController? { automation }
    var isStopping: Bool { stopping }

    func rememberAutomationRun(
        runID: UUID,
        generation: Int,
        pasteTarget: NativeWorkflowPasteTarget?
    ) {
        if automationContexts[runID] == nil {
            automationContextOrder.append(runID)
        }
        automationContexts[runID] = AutomationRunContext(
            generation: generation,
            pasteTarget: pasteTarget
        )
        while automationContextOrder.count > 64 {
            automationContexts.removeValue(forKey: automationContextOrder.removeFirst())
        }
    }

    func automationContext(for runID: UUID) -> AutomationRunContext? {
        automationContexts[runID]
    }

    func finishAutomationRun(_ runID: UUID) {
        automationContexts.removeValue(forKey: runID)
        automationContextOrder.removeAll { $0 == runID }
    }

    func updateAutomationRun(runID: UUID, generation: Int) {
        guard let context = automationContexts[runID] else { return }
        automationContexts[runID] = AutomationRunContext(
            generation: generation,
            pasteTarget: context.pasteTarget
        )
    }

    func enqueueAutomationWarning(_ message: String) {
        automationWarnings.append(message)
        while automationWarnings.count > 32 {
            automationWarnings.removeFirst()
        }
    }

    func takeAutomationWarnings() -> [String] {
        defer { automationWarnings.removeAll() }
        return automationWarnings
    }

    /// A person-initiated run takes ownership of the single run slot. An
    /// automatic run is cancelled explicitly so it can never look like the
    /// manual run cancelled itself.
    func beginManualWorkflowRun() async -> Bool {
        guard !stopping, !manualWorkflowRunActive, let session = workflows else { return false }
        manualWorkflowRunActive = true
        if let automation { await automation.cancelActive() }
        guard !stopping, workflows === session else { manualWorkflowRunActive = false; return false }
        return true
    }

    func endManualWorkflowRun() {
        manualWorkflowRunActive = false
    }

    func recordFailure(_ error: any Error) { diagnosticError = String(String(describing: error).prefix(4096)) }
    private func observeLocalClipboard(_ generation: Int) {
        guard observedClipboardGeneration != generation else { return }
        let initial = observedClipboardGeneration == nil
        observedClipboardGeneration = generation
        localClipboardRetryTask?.cancel()
        localClipboardRetryTask = nil
        localClipboardRetryAttempt = 0
        guard !initial, !stopping else { return }
        guard generation != ownedGeneration, generation != fileGeneration,
              !remoteClipboardPaste.ownsClipboard,
              automaticHistory || automaticClipboardSyncActive else { return }
        let types = Set((board.types ?? []).map(\.rawValue))
        guard !ClipboardCaptureWire.isUniversalClipboard(types: types) else { return }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) { return }
        let isSensitive = ClipboardCaptureWire.isSensitive(types: types)
        dispatchObservedClipboard(ObservedClipboard(
            generation: generation,
            bundleID: bundleID,
            retryAttempt: 0,
            isSensitive: isSensitive
        ))
    }

    private func scheduleObservedClipboardRetry(_ observation: ObservedClipboard) {
        let delaysMilliseconds = [80, 200, 450]
        guard !stopping,
              observation.generation == observedClipboardGeneration,
              board.changeCount == observation.generation,
              observation.retryAttempt < delaysMilliseconds.count,
              observation.retryAttempt >= localClipboardRetryAttempt else { return }
        let nextAttempt = observation.retryAttempt + 1
        localClipboardRetryAttempt = nextAttempt
        localClipboardRetryTask?.cancel()
        let delay = delaysMilliseconds[observation.retryAttempt]
        localClipboardRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard let self, !self.stopping, !Task.isCancelled,
                  self.observedClipboardGeneration == observation.generation,
                  self.board.changeCount == observation.generation,
                  observation.generation != self.ownedGeneration,
                  observation.generation != self.fileGeneration,
                  !self.remoteClipboardPaste.ownsClipboard,
                  self.automaticHistory || self.automaticClipboardSyncActive else { return }
            self.dispatchObservedClipboard(
                ObservedClipboard(
                    generation: observation.generation,
                    bundleID: observation.bundleID,
                    retryAttempt: nextAttempt,
                    isSensitive: observation.isSensitive
                )
            )
        }
    }

    private func dispatchObservedClipboard(_ observation: ObservedClipboard) {
        onLocalClipboardChange?(observation)
        guard automaticHistory, !observation.isSensitive else { return }
        pendingHistoryInput = observation
        guard automaticCaptureTask == nil else { return }
        automaticCaptureTask = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticCaptureTask = nil }
            while let input = self.pendingHistoryInput, !self.stopping, self.automaticHistory, !Task.isCancelled {
                self.pendingHistoryInput = nil
                guard self.board.changeCount == input.generation else { continue }
                do {
                    _ = try await self.capture(input)
                    self.historyChanged()
                } catch {
                    if ![.empty,.sensitive,.universalClipboard,.ownPublication,.multipleItems,.fileTransferRequired,.unsupported,.changedDuringRead].contains(error as? ClipboardCaptureError ?? .tooLarge) { self.recordFailure(error) }
                    await self.showHistoryCapacityFailure(error)
                }
            }
        }
    }
    private var automaticClipboardSyncActive: Bool {
        clipboardSyncDeviceCount > 0
    }

    private var needsClipboardMonitor: Bool {
        !stopping && (automaticHistory || automaticClipboardSyncActive || fileGeneration != nil || ownedGeneration != nil
                      || remoteClipboardPaste.ownsClipboard || remoteClipboardPaste.active
                      || !retiredFiles.isEmpty || !retiredProtections.isEmpty)
    }

    private func showHistoryCapacityFailure(_ error: any Error) async {
        let failure = error as NSError
        let quota = error as? HistoryError == .protectedCapacity
        let diskFull = (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOSPC))
            || (failure.domain == NSCocoaErrorDomain && failure.code == CocoaError.fileWriteOutOfSpace.rawValue)
        guard quota || diskFull else { return }
        let reason = diskFull ? "磁盘空间不足，最近复制的内容未保存。" : "剪贴板历史已达到条数或空间上限，最近复制的内容未保存。"
        historyCaptureNotice = reason
        let stats = try? await session?.statistics()
        guard !stopping, historyCaptureNotice == reason else { return }
        let size = stats.map { "当前 \($0.entries.formatted()) 条，已用 \(ByteCountFormatter.string(fromByteCount: Int64($0.physicalBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64($0.diskBudgetBytes), countStyle: .file))。" }
        historyCaptureNotice = reason + (size ?? "")
    }

    func monitorOwnership() {
        guard needsClipboardMonitor else { return }
        guard generationMonitor == nil else { return }
        observedClipboardGeneration = board.changeCount
        generationMonitor = Task { [weak self] in
            defer { if !Task.isCancelled { self?.generationMonitor = nil } }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.needsClipboardMonitor else { return }
                let currentGeneration = self.board.changeCount
                self.observeLocalClipboard(currentGeneration)
                self.remoteClipboardPaste.refresh()
                if let generation = self.fileGeneration, currentGeneration != generation {
                    if let reference = self.fileReference { self.retiredFiles.insert(reference) }
                    self.fileReference = nil; self.fileGeneration = nil
                }
                if let generation = self.ownedGeneration, currentGeneration != generation {
                    _ = self.publication?.checkOwnership()
                    self.publication = nil
                    self.publishedHistoryID = nil
                    self.ownedGeneration = nil
                    if let token = self.currentProtection {
                        self.currentProtection = nil
                        self.retiredProtections.insert(token)
                    }
                }
                for reference in self.retiredFiles {
                    do {
                        try await self.transfers?.receiver.releaseMaterialization(transferID: reference.transferID, protection: reference.token)
                        self.retiredFiles.remove(reference)
                    } catch { }
                }
                for token in self.retiredProtections {
                    do { try await self.session?.release(token); self.retiredProtections.remove(token) } catch { }
                }
            }
        }
    }
}

@MainActor
final class HistoryModel: ObservableObject {
    struct PendingDeletion {
        let entries: [HistoryEntry]

        var allIDs: [UUID] { entries.map(\.id) }
        var protectedEntries: [HistoryEntry] { entries.filter(\.isCollectionProtected) }
        var unprotectedEntries: [HistoryEntry] { entries.filter { !$0.isCollectionProtected } }
        var unprotectedIDs: [UUID] { unprotectedEntries.map(\.id) }
        var requiresConfirmation: Bool { !protectedEntries.isEmpty }
        var totalCount: Int { entries.count }
        var protectedCount: Int { protectedEntries.count }
        var unprotectedCount: Int { unprotectedEntries.count }
    }

    struct AgeCleanupPlan: Identifiable {
        let days: Int
        let preview: ClipboardHistoryStore.RecentCleanupPreview
        var id: Int { days }
    }

    static func deletionPlan(for entries: [HistoryEntry]) -> PendingDeletion? {
        var seen = Set<UUID>()
        let unique = entries.filter { seen.insert($0.id).inserted }
        guard !unique.isEmpty else { return nil }
        return PendingDeletion(entries: unique)
    }

    @Published var query = ""
    @Published var favorites = false
    @Published var kind: HistoryKind?
    @Published var kindCounts: HistoryKindCounts?
    @Published var lists: [HistoryList] = []
    @Published var listID: String?
    @Published var rows: [HistoryEntry] = []
    @Published var selection: UUID?
    @Published var isSelecting = false
    @Published private(set) var batch = OrderedHistorySelection()
    var selectedIDs: Set<UUID> { batch.members }
    @Published var pendingDeletion: PendingDeletion?
    @Published var pendingAgeCleanup: AgeCleanupPlan?
    @Published var detail: HistoryDetail?
    @Published var thumbnail: NSImage?
    @Published var loading = false
    @Published var loadingDetail = false
    @Published var fetchingRemote = false
    @Published var actionBusy = false
    @Published var recognizingText = false
    @Published var error: String? {
        didSet { DFLog.change("history", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published var confirmation: String?
    let runtime: AppRuntime
    private var searchGeneration = 0
    private var detailGeneration = 0
    private var pendingSelection: UUID?
    private let pageSize = 100
    private var pagination = HistoryPagination()
    var currentSearch: HistoryPagination.Query {
        HistoryPagination.Query(text: query, favorites: favorites, kind: kind, listID: listID)
    }
    @Published private(set) var loadedSearch: HistoryPagination.Query?
    private var loadedRevision: Int?
    private var loadedMetadataRevision: Int?
    private var loadedPages = 0
    private var noticeTask: Task<Void, Never>?
    private var released = false
    var selected: HistoryEntry? { rows.first { $0.id == selection } }
    var selectedEntries: [HistoryEntry] { rows.filter { selectedIDs.contains($0.id) } }
    var selectedProtectedCount: Int { selectedEntries.filter(\.isCollectionProtected).count }
    var allVisibleSelected: Bool { !rows.isEmpty && rows.allSatisfy { selectedIDs.contains($0.id) } }
    func reorder(_ source: UUID, _ target: UUID, _ after: Bool) -> Bool {
        guard loadedSearch == currentSearch, loadedRevision == runtime.historyRevision else { return false }
        return runtime.moveHistoryEntry(source, relativeTo: target, after: after, rows: rows, listID: listID) { [weak self] in
            self?.error = "未能保存剪贴板顺序，请刷新后重试。"
        }
    }

    var nextPage: HistoryPagination.Request? {
        guard loadedSearch == currentSearch, loadedRevision == runtime.historyRevision else { return nil }
        return pagination.next
    }

    init(runtime: AppRuntime) { self.runtime = runtime }

    func refresh(select: UUID? = nil) async {
        guard !released, let session = runtime.session else { return }
        if let select { pendingSelection = select }
        searchGeneration += 1
        let generation = searchGeneration
        let search = currentSearch
        let revision = runtime.historyRevision
        let sameSearch = search == loadedSearch
        let pages = sameSearch ? max(1, loadedPages) : 1
        let previousSelection = sameSearch ? selection : nil
        pagination.reset()
        loading = true
        defer { if generation == searchGeneration { loading = false } }
        do {
            if loadedMetadataRevision != revision || kindCounts == nil {
                let collections = try await session.lists()
                try Task.checkCancellation()
                guard generation == searchGeneration else { return }
                lists = collections
                if let listID = search.listID, !collections.contains(where: { $0.id == listID }) {
                    self.listID = nil
                    await refresh()
                    return
                }
                let counts = try await session.kindCounts()
                try Task.checkCancellation()
                guard generation == searchGeneration else { return }
                kindCounts = counts
                loadedMetadataRevision = revision
            } else if let listID = search.listID, !lists.contains(where: { $0.id == listID }) {
                self.listID = nil
                await refresh()
                return
            }
            var fetched: [HistoryEntry] = []
            var nextOffset: Int? = 0
            var pageCount = 0
            while let offset = nextOffset, pageCount < pages + 1 {
                let keepSelection = previousSelection.map { id in rows.contains { $0.id == id } && !fetched.contains { $0.id == id } } ?? false
                guard pageCount < pages || keepSelection else { break }
                let page = try await search.page(in: session, size: pageSize, offset: offset)
                guard generation == searchGeneration, search == currentSearch, revision == runtime.historyRevision else { return }
                fetched += page.rows
                nextOffset = page.nextOffset
                pageCount += 1
            }
            let sameSearch = search == loadedSearch
            if !sameSearch {
                exitSelectionMode()
                pendingDeletion = nil
            }
            var unique = Set<UUID>()
            loadedSearch = search
            loadedRevision = revision
            loadedPages = pageCount
            pagination.publish(nextOffset: nextOffset, generation: generation)
            rows = fetched.filter { unique.insert($0.id).inserted }
            if !selectedIDs.isEmpty {
                let visibleIDs = Set(rows.map(\.id))
                batch.retain(visibleIDs)
            }
            if let preferred = pendingSelection {
                // A new capture may be folded into the recalled card at the head.
                selection = rows.contains(where: { $0.id == preferred }) ? preferred : rows.first?.id
            } else if !sameSearch || !rows.contains(where: { $0.id == selection }) { selection = rows.first?.id }
            pendingSelection = nil
        } catch is CancellationError { }
        catch { if generation == searchGeneration { runtime.recordFailure(error); self.error = HistoryPresentation.recovery(error) } }
    }

    func loadNextPage(_ request: HistoryPagination.Request) async {
        guard !released, let session = runtime.session, request == nextPage,
              pagination.beginAppend(request) else { return }
        let generation = searchGeneration
        let search = currentSearch
        let revision = runtime.historyRevision
        loading = true
        defer {
            pagination.cancelAppend(request)
            if generation == searchGeneration { loading = false }
        }
        do {
            let page = try await search.page(in: session, size: pageSize, offset: request.offset)
            guard request == nextPage, let updated = pagination.append(page, for: request, to: rows) else { return }
            loadedPages += 1
            rows = updated
        } catch is CancellationError {
        } catch {
            guard generation == searchGeneration, search == currentSearch, revision == runtime.historyRevision else { return }
            runtime.recordFailure(error)
            self.error = HistoryPresentation.recovery(error)
        }
    }

    func loadDetail(force: Bool = false) async {
        // A selection .task can arrive after an explicit load has completed.
        // Keep a current immutable detail instead of clearing/re-reading it.
        if !force, let selection, detail?.historyID == selection { return }
        detailGeneration += 1
        let generation = detailGeneration
        // A forced reload of the current entry must keep the rendered preview
        // until the replacement arrives; only a selection change starts blank.
        if detail?.historyID != selection {
            detail = nil
            thumbnail = nil
        }
        guard let selection, let session = runtime.session else { loadingDetail = false; fetchingRemote = false; return }
        if rows.first(where: { $0.id == selection })?.formats.contains(FinderHistoryReference.format) == true {
            loadingDetail = false; fetchingRemote = false; return
        }
        loadingDetail = true
        fetchingRemote = false
        defer {
            if generation == detailGeneration {
                loadingDetail = false
                fetchingRemote = false
            }
        }
        do {
            let loaded = try await session.detail(selection)
            try Task.checkCancellation()
            guard generation == detailGeneration, self.selection == selection else { return }
            detail = loaded
            thumbnail = loaded.thumbnail.flatMap(NSImage.init(data:))
        } catch is CancellationError { }
        catch let historyError as HistoryError where historyError == .referenceOnly || historyError == .missingBlob {
            guard generation == detailGeneration, self.selection == selection else { return }
            let devices = runtime.devices
            let shouldFetch = force || devices?.canFetchClipboard(historyID: selection) == true
            if shouldFetch, let devices {
                fetchingRemote = true
                let fetched = await devices.fetchClipboard(historyID: selection)
                guard !Task.isCancelled, generation == detailGeneration, self.selection == selection else { return }
                fetchingRemote = false
                switch fetched {
                case true?:
                    do {
                        let loaded = try await session.detail(selection)
                        try Task.checkCancellation()
                        guard generation == detailGeneration, self.selection == selection else { return }
                        detail = loaded
                        thumbnail = loaded.thumbnail.flatMap(NSImage.init(data:))
                        error = nil
                        runtime.historyChanged()
                        await refresh()
                    } catch is CancellationError { }
                    catch {
                        if generation == detailGeneration {
                            runtime.recordFailure(error)
                            self.error = HistoryPresentation.recovery(error)
                        }
                    }
                case false?:
                    runtime.recordFailure(historyError)
                    error = "来源设备未能提供内容，可能已过期。请在对端重新复制。"
                case nil:
                    if force {
                        runtime.recordFailure(historyError)
                        error = "内容尚未保存在本机。来源设备未连接或引用已失效，请在对端重新复制。"
                    }
                }
            }
        }
        catch { if generation == detailGeneration { runtime.recordFailure(error); self.error = HistoryPresentation.recovery(error) } }
    }

    func downloadSelected() async {
        error = nil
        await loadDetail(force: true)
    }

    func capture() async {
        await action {
            let id = try await self.runtime.capture()
            self.query = ""
            self.favorites = false
            self.kind = nil
            self.listID = nil
            await self.refresh(select: id)
            self.showNotice("已记录")
        }
    }
    func copy() async {
        guard let targetID = selection else { return }
        error = nil
        do {
            try await runtime.copy(targetID)
            showNotice("已复制")
        } catch let historyError as HistoryError where historyError == .referenceOnly || historyError == .missingBlob {
            guard let devices = runtime.devices else {
                runtime.recordFailure(historyError)
                error = HistoryPresentation.recovery(historyError)
                return
            }
            fetchingRemote = true
            defer { fetchingRemote = false }
            let fetched = await devices.fetchClipboard(historyID: targetID)
            guard !Task.isCancelled else { return }
            switch fetched {
            case true?:
                runtime.historyChanged()
                do {
                    try await runtime.copy(targetID)
                    await refresh()
                    await loadDetail(force: false)
                    showNotice("已复制")
                } catch is CancellationError {
                } catch AppActionError.clipboardChanged {
                } catch {
                    runtime.recordFailure(error)
                    self.error = HistoryPresentation.recovery(error)
                }
            case false?:
                runtime.recordFailure(historyError)
                error = "来源设备未能提供内容，可能已过期。请在对端重新复制。"
            case nil:
                runtime.recordFailure(historyError)
                error = HistoryPresentation.recovery(historyError)
            }
        } catch is CancellationError {
        } catch AppActionError.clipboardChanged {
        } catch {
            runtime.recordFailure(error)
            self.error = HistoryPresentation.recovery(error)
        }
    }
    func copySelection() async {
        let ids = batch.ids
        guard !ids.isEmpty, !actionBusy else { return }
        actionBusy = true
        defer { actionBusy = false }
        error = nil
        do {
            try await runtime.copyOrdered(ids) { self.batch.ids == ids }
            showNotice("已按顺序复制 \(ids.count) 项")
        } catch let failure as OrderedClipboardError {
            error = failure.message
        } catch AppActionError.clipboardChanged {
            error = "选项或剪贴板已变化，请重新复制。"
        } catch {
            self.error = HistoryPresentation.recovery(error)
        }
    }

    func enterSelectionMode(preselecting id: UUID? = nil) {
        isSelecting = true
        if let id, rows.contains(where: { $0.id == id }) {
            batch.insert(id)
            selection = id
        }
    }

    func exitSelectionMode() {
        isSelecting = false
        batch = OrderedHistorySelection()
    }

    func toggleBatchSelection(_ id: UUID) {
        isSelecting = true
        batch.toggle(id)
        selection = id
    }

    func selectRange(to id: UUID) {
        guard rows.contains(where: { $0.id == id }) else { return }
        batch.extend(in: rows.map(\.id), from: selection, to: id)
        isSelecting = true
        selection = id
    }

    func handleItemClick(_ id: UUID, modifiers: NSEvent.ModifierFlags) {
        let relevant = modifiers.intersection([.command, .shift])
        if relevant.contains(.shift) {
            selectRange(to: id)
            return
        }
        if relevant.contains(.command) {
            if !isSelecting {
                isSelecting = true
                if let current = selection, current != id, rows.contains(where: { $0.id == current }) {
                    batch.insert(current)
                }
            }
            toggleBatchSelection(id)
            return
        }
        if isSelecting {
            toggleBatchSelection(id)
        } else {
            selection = id
        }
    }

    func selectAllVisible() {
        guard !rows.isEmpty else { return }
        isSelecting = true
        for row in rows { batch.insert(row.id) }
        if selection == nil {
            selection = rows.first?.id
        }
    }

    func toggleSelectAllVisible() {
        if allVisibleSelected {
            batch = OrderedHistorySelection()
        } else {
            selectAllVisible()
        }
    }

    func requestDelete(_ entries: [HistoryEntry]) {
        guard !actionBusy, let plan = Self.deletionPlan(for: entries) else { return }
        if plan.requiresConfirmation {
            pendingDeletion = plan
        } else {
            Task { await removeEntries(plan.allIDs, includeProtected: false) }
        }
    }

    func requestDeleteSelected() {
        if isSelecting {
            requestDelete(selectedEntries)
        } else if let entry = selected {
            requestDelete([entry])
        }
    }

    func prepareAgeCleanup(days: Int) async {
        guard let session = runtime.session, days > 0, !actionBusy else { return }
        do {
            let preview = try await session.previewRecentHistory(days: UInt32(days))
            guard preview.count > 0 else {
                showNotice("最近 \(days) 天没有可清理的记录")
                return
            }
            pendingAgeCleanup = AgeCleanupPlan(days: days, preview: preview)
        } catch {
            self.error = HistoryPresentation.recovery(error)
        }
    }

    func performAgeCleanup(_ plan: AgeCleanupPlan) async {
        guard let session = runtime.session, !actionBusy else { return }
        pendingAgeCleanup = nil
        await action {
            guard let removed = try await session.clearRecentHistory(plan.preview) else {
                self.showNotice("清理范围已变化，请重新确认。")
                return
            }
            guard removed > 0 else {
                self.showNotice("最近 \(plan.days) 天没有可清理的记录")
                return
            }
            self.batch = OrderedHistorySelection()
            self.isSelecting = false
            self.selection = nil
            self.detail = nil
            self.thumbnail = nil
            self.runtime.historyChanged()
            await self.refresh()
            self.showNotice("已清理最近 \(plan.days) 天内的 \(removed) 条记录")
        }
    }

    func remove(_ id: UUID, includeProtected: Bool = false) async {
        await removeEntries([id], includeProtected: includeProtected)
    }

    func removeEntries(_ ids: [UUID], includeProtected: Bool) async {
        guard let session = runtime.session, !ids.isEmpty else { return }
        let targetSet = Set(ids)
        let fallbackSelection: UUID? = {
            guard let current = selection, targetSet.contains(current) else { return selection }
            guard let currentIndex = rows.firstIndex(where: { $0.id == current }) else {
                return rows.first(where: { !targetSet.contains($0.id) })?.id
            }
            let after = rows[(currentIndex + 1)...].first { !targetSet.contains($0.id) }
            if let after { return after.id }
            return rows[..<currentIndex].last { !targetSet.contains($0.id) }?.id
        }()
        let options: HistoryRemovalOptions = includeProtected ? .explicitForce : .explicitUnprotected
        await action {
            let result = try await session.remove(ids, options: options.union(.includeFoldedText))
            let removedSet = Set(result.removedIDs)
            if !removedSet.isEmpty {
                self.batch.retain(self.selectedIDs.subtracting(removedSet))
                if self.isSelecting && self.selectedIDs.isEmpty {
                    self.exitSelectionMode()
                }
                if let current = self.selection, removedSet.contains(current) {
                    self.detailGeneration += 1
                    self.detail = nil
                    self.thumbnail = nil
                    self.loadingDetail = false
                    self.selection = nil
                }
                self.runtime.handleHistoryRemoved(removedSet)
                await self.refresh(select: fallbackSelection)
            } else if !result.skippedProtectedIDs.isEmpty {
                await self.refresh()
                let refreshed = self.rows.filter { result.skippedProtectedIDs.contains($0.id) }
                if let plan = Self.deletionPlan(for: refreshed), plan.requiresConfirmation {
                    self.pendingDeletion = plan
                } else {
                    self.error = HistoryPresentation.recovery(HistoryError.protectedEntry)
                }
                return
            }

            let removedCards = removedSet.intersection(targetSet).count
            if removedCards > 0 && !result.skippedProtectedIDs.isEmpty {
                self.showNotice("已删除 \(removedCards) 条，跳过 \(result.skippedProtectedIDs.count) 条受保护记录")
            } else if removedCards == 1 {
                self.showNotice("已删除历史记录")
            } else if removedCards > 1 {
                self.showNotice("已删除 \(removedCards) 条历史记录")
            }
        }
    }
    func favorite(_ mode: HistoryFavorite) async {
        guard let selection, let session = runtime.session else { return }
        await action {
            try await session.favorite(selection, mode: mode)
            self.runtime.historyChanged()
            await self.refresh()
        }
    }
    func recognizeText() async {
        guard let selection, let session = runtime.session else { return }
        await action {
            self.recognizingText = true
            defer { self.recognizingText = false }
            _ = try await session.recognizeText(selection)
            guard !self.released else { return }
            // Recognition can take seconds. Refresh titles/index without taking
            // selection back from a user who has already moved to another row.
            await self.refresh()
            if self.selection == selection { await self.loadDetail(force: true) }
            self.showNotice("识别完成")
        }
    }
    func copyRecognizedText() async {
        guard detail?.historyID == selection, let recognized = detail?.recognized, !recognized.text.isEmpty else { return }
        await action { try self.runtime.copyRecognizedText(recognized.text); self.showNotice("已复制图片文字") }
    }
    func releaseViews() {
        released = true
        searchGeneration += 1
        pagination.reset()
        detailGeneration += 1
        noticeTask?.cancel()
        detail = nil
        thumbnail = nil
        rows = []
        exitSelectionMode()
        pendingDeletion = nil
    }
    private func action(_ work: () async throws -> Void) async {
        guard !actionBusy else { return }
        actionBusy = true
        error = nil
        defer { actionBusy = false }
        do { try await work() }
        catch is CancellationError { }
        catch let policy as AppHistoryPolicyError { error = policy.localizedDescription }
        catch AppActionError.clipboardChanged { error = "准备内容时剪贴板发生变化，未覆盖新复制。请再按一次复制。" }
        catch { runtime.recordFailure(error); self.error = HistoryPresentation.recovery(error) }
    }
    private func showNotice(_ message: String) {
        noticeTask?.cancel()
        confirmation = message
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.confirmation = nil
        }
    }
}
