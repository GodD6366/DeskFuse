import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

enum AppActionError: Error { case clipboardChanged, sessionUnavailable }
enum AppHistoryPolicyError: LocalizedError {
    case excludedApplication
    var errorDescription: String? { "当前来源应用在历史排除列表中，未记录。可在设置中调整。" }
}

@MainActor
final class AppRuntime: ObservableObject {
    @Published var isReady = false
    @Published var startupError: String?
    @Published private(set) var historyRevision = 0
    @Published private(set) var automaticHistory = false
    @Published private(set) var preferences = NativePreferences()
    @Published private(set) var preferencesError: String?
    @Published private(set) var preferencesLoaded = false
    @Published private(set) var preferencesSaving = false
    @Published private(set) var workflowReady = false
    @Published private(set) var workflowError: String?
    private let preferencesStore: NativePreferencesStore
    private var preferencesWriter: Task<Void, Never>?
    private var preferencesDirty = false
    var onLocalClipboardChange: (@MainActor (Int) -> Void)?
    private var observedClipboardGeneration: Int?
    private var automaticCaptureTask: Task<Void, Never>?
    private struct HistoryCaptureRequest {
        let id: UUID
        let generation: Int
        let bundleID: String?
        let task: Task<UUID, any Error>
    }
    private var historyCaptureRequest: HistoryCaptureRequest?
    private struct AutomaticHistoryInput { let generation: Int; let bundleID: String? }
    private var pendingHistoryInput: AutomaticHistoryInput?
    private var historyMaintenance: Task<Void, Never>?
    private(set) var session: HistorySession?
    private(set) var transfers: TransferLibrary?
    private static let fileMarker = NSPasteboard.PasteboardType(ClipboardCaptureWire.fileReferenceType)
    private struct FileReference: Codable, Hashable { let transferID: UUID; let token: UUID }
    private var fileReference: FileReference?
    private var fileGeneration: Int?
    private var retiredFiles: Set<FileReference> = []
    let directory: URL
    let board: NSPasteboard
    var canResetPreferences: Bool { locationFailure == nil }
    private let locationFailure: String?
    private let ephemeral: Bool
    private let clipboardReader: ClipboardCaptureWorkerClient
    private var opening = false
    private var startupTask: Task<Void, Never>?
    private var stopping = false
    private var publication: NativeClipboardPublication?
    private var preparingPublication = false
    private var publishedHistoryID: UUID?
    private var currentProtection: UUID?
    private var ownedGeneration: Int?
    private var retiredProtections: Set<UUID> = []
    private var generationMonitor: Task<Void, Never>?
    private var diagnosticError: String?
    private var devices: DevicesModel?
    private(set) var workflows: NativeWorkflowSession?
    private var localWorkflowFingerprint: String?
    private var workflowOpening = false
    private(set) var automation: NativeWorkflowAutomationController?
    private var automationBridge: WorkflowAutomationBridge?
    private var automationContexts: [UUID: AutomationRunContext] = [:]
    private var automationContextOrder: [UUID] = []
    private var automationWarnings: [String] = []
    private(set) var manualWorkflowRunActive = false

    struct AutomationRunContext {
        let generation: Int
        let pasteTarget: NativeWorkflowPasteTarget?
    }

    init(directory: URL, board: NSPasteboard, ephemeral: Bool, locationFailure: String? = nil) {
        self.directory = directory
        self.locationFailure = locationFailure
        self.board = board
        self.ephemeral = ephemeral
        preferencesStore = NativePreferencesStore(directory: directory.appendingPathComponent("Settings"))
        clipboardReader = ClipboardCaptureWorkerClient(
            executable: ClipboardCaptureWorkerClient.resolveExecutable(
                near: OCRWorkerClient.bundledExecutable
            )
        )
    }
    func start() {
        if let locationFailure { startupError = locationFailure; return }
        guard !opening, !isReady, !stopping else { return }
        opening = true
        stopping = false
        startupError = nil
        startupTask = Task {
            do {
                let loaded = try await preferencesStore.load()
                preferences = loaded; automaticHistory = loaded.automaticHistory; preferencesLoaded = true
                let limits = try HistoryLimits(entries: loaded.historyEntries, bytes: loaded.historyPayloadBytes)
                let opened = try await HistorySession.open(directory: directory, ephemeralIdentity: ephemeral, limits: limits)
                session = opened
                let source = await opened.source
                let library = try await TransferLibrary.open(directory: directory.appendingPathComponent("Transfers"), quotaBytes: preferences.transferPayloadBytes)
                transfers = library
                localWorkflowFingerprint = source.fingerprint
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
                if let markers, board.changeCount == markers.generation {
                    let reference = markers.values[Self.fileMarker.rawValue].flatMap { try? JSONDecoder().decode(FileReference.self, from: $0) }
                    let keep = try await library.receiver.reconcileMaterializations(transferID: reference?.transferID, protection: reference?.token)
                    if keep { fileReference = reference; fileGeneration = markers.generation }
                    let marker = markers.values[NativeClipboardPublication.originType.rawValue]
                        .flatMap { String(data: $0, encoding: .utf8) }?
                        .split(separator: ":") ?? []
                    let currentOffer = marker.count == 4 && marker[0] == "v2" && marker[1] == source.fingerprint ? UUID(uuidString: String(marker[2])) : nil
                    currentProtection = try await opened.reconcileCurrent(offerID: currentOffer)
                    ownedGeneration = currentProtection == nil ? nil : markers.generation
                } else if markers != nil {
                    recordFailure(ClipboardCaptureError.changedDuringRead)
                }
                isReady = true
                if !stopping { monitorOwnership(); startHistoryMaintenance() }
                await openWorkflows(deviceID: source.fingerprint)
                if !stopping, !ephemeral, preferences.peerConnections.values.contains(where: \.restoreOnLaunch) {
                    await devicesModel().start()
                }
            } catch {
                try? await session?.close()
                await transfers?.close(); transfers = nil
                await workflows?.close(); workflows = nil
                workflowReady = false
                session = nil
                recordFailure(error)
                startupError = HistoryPresentation.recovery(error)
            }
            opening = false
        }
    }
    func devicesModel() -> DevicesModel {
        if let devices { return devices }
        let model = DevicesModel(directory: directory.appendingPathComponent("Peers", isDirectory: true), ephemeral: ephemeral, runtime: self)
        devices = model
        return model
    }
    func retryWorkflows() {
        guard !stopping, workflows == nil, !workflowOpening,
              let fingerprint = localWorkflowFingerprint else { return }
        workflowReady = false
        workflowError = nil
        Task { await openWorkflows(deviceID: fingerprint) }
    }
    private func openWorkflows(deviceID: String) async {
        guard workflows == nil, !workflowOpening, !stopping else { return }
        workflowOpening = true
        defer { workflowOpening = false }
        do {
            let opened = try await NativeWorkflowSession.open(
                directory: directory.appendingPathComponent("Workflows", isDirectory: true),
                localDeviceID: deviceID
            )
            guard !stopping else {
                await opened.close()
                return
            }
            workflows = opened
            let bridge = WorkflowAutomationBridge(runtime: self)
            automationBridge = bridge
            automation = NativeWorkflowAutomationController(
                directory: directory.appendingPathComponent("Workflows/Automation", isDirectory: true),
                hooks: bridge.hooks(),
                pasteboard: board
            )
            automationContexts.removeAll()
            automationContextOrder.removeAll()
            workflowReady = true
            workflowError = nil
        } catch {
            automation = nil
            automationBridge = nil
            workflowReady = false
            workflowError = "工作流目录未能打开：\(String(describing: error))。历史与设备功能不受影响。"
            recordFailure(error)
        }
    }
    func setAutomaticHistory(_ enabled: Bool) {
        guard preferencesLoaded, !stopping else { return }
        if !enabled { pendingHistoryInput = nil }
        var next = preferences; next.automaticHistory = enabled; updatePreferences(next)
    }
    func updatePreferences(_ next: NativePreferences) {
        guard preferencesLoaded, !stopping else { return }
        do {
            preferences = try next.validated(); automaticHistory = next.automaticHistory
            preferencesDirty = true; preferencesError = nil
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
    func resetPreferencesAndRetry() {
        guard locationFailure == nil else { return }
        guard !opening, !stopping, !preferencesLoaded else { return }
        opening = true; preferencesSaving = true
        startupTask = Task {
            do {
                let defaults = NativePreferences()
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
    func historyChanged() { historyRevision += 1 }
    func capture() async throws -> UUID {
        try await captureHistory(expectedGeneration: board.changeCount,
                                 bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }
    private func captureHistory(expectedGeneration: Int, bundleID: String?) async throws -> UUID {
        while let request = historyCaptureRequest {
            try Task.checkCancellation()
            guard !stopping else { throw AppActionError.sessionUnavailable }
            if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) {
                throw AppHistoryPolicyError.excludedApplication
            }
            if request.generation == expectedGeneration, request.bundleID == bundleID {
                defer { if historyCaptureRequest?.id == request.id { historyCaptureRequest = nil } }
                let id = try await request.task.value
                try Task.checkCancellation()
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
            task: Task { try await session.capture(pasteboardName: name, expectedChangeCount: expectedGeneration) })
        historyCaptureRequest = request
        defer { if historyCaptureRequest?.id == request.id { historyCaptureRequest = nil } }
        let id = try await request.task.value
        try Task.checkCancellation()
        guard !stopping, board.changeCount == expectedGeneration else { throw ClipboardCaptureError.changedDuringRead }
        return id
    }
    private func startHistoryMaintenance() {
        historyMaintenance?.cancel()
        historyMaintenance = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, !self.stopping, let session = self.session else { return }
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
    func copy(_ id: UUID, expectedGeneration: Int? = nil, admitted: @MainActor () -> Bool = { true }) async throws {
        guard !stopping, let session else { throw AppActionError.sessionUnavailable }
        guard !preparingPublication else { throw HistoryError.readerLimit }
        preparingPublication = true
        defer { preparingPublication = false }
        let initialGeneration = expectedGeneration ?? board.changeCount
        guard board.changeCount == initialGeneration, admitted() else { throw AppActionError.clipboardChanged }
        let payload = try await session.publication(id)
        try Task.checkCancellation()
        let protection = try await session.protect(id)
        let previousProtection = currentProtection
        do {
            try Task.checkCancellation()
            guard !stopping else { throw AppActionError.sessionUnavailable }
            guard board.changeCount == initialGeneration, admitted() else { throw AppActionError.clipboardChanged }
            let next = try NativeClipboardPublication(materialized: payload, pasteboard: board)
            let old = publication
            publication = next
            publishedHistoryID = id
            currentProtection = protection
            ownedGeneration = next.generation
            old?.cancel()
        } catch { try? await session.release(protection); throw error }
        if let previousProtection {
            do { try await session.release(previousProtection) }
            catch { retiredProtections.insert(previousProtection) }
        }
    }
    func copyFiles(_ manifest: TransferManifest, source: DeviceID) async throws {
        guard !stopping, let transfers else { throw AppActionError.sessionUnavailable }
        let generation = board.changeCount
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
            board.clearContents()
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
        board.clearContents()
        guard board.setString(text, forType: .string) else { throw ClipboardError.publicationFailed }
    }
    @MainActor
    func publishWorkflowResult(
        _ result: WorkflowExecutionResult,
        expectedGeneration: Int,
        pasteTarget: NativeWorkflowPasteTarget? = nil
    ) async throws -> NativeWorkflowPublication {
        guard !stopping else { throw NativeWorkflowError.closed }
        guard !preparingPublication else { throw NativeWorkflowError.publicationFailed }
        if result.output == .copy, board.changeCount != expectedGeneration {
            throw NativeWorkflowError.clipboardChanged
        }
        preparingPublication = true
        defer { preparingPublication = false }

        let staged = try await NativeWorkflowResultMaterializer.stage(
            result,
            baseDirectory: NativeWorkflowSession.resultsDirectory(under: directory),
            materializeText: result.output != .copy
        )
        do {
            guard !stopping else { throw NativeWorkflowError.closed }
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
                board.clearContents()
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
                board.clearContents()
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
        // Quit can arrive before Keychain/SQLite opening has returned. Settle
        // that owner before closing so it cannot publish a live session later.
        await startupTask?.value
        startupTask = nil
        await preferencesWriter?.value
        historyCaptureRequest?.task.cancel()
        _ = try? await historyCaptureRequest?.task.value
        historyCaptureRequest = nil
        historyMaintenance?.cancel(); await historyMaintenance?.value; historyMaintenance = nil
        automaticCaptureTask?.cancel(); await automaticCaptureTask?.value; automaticCaptureTask = nil
        onLocalClipboardChange = nil
        await devices?.close()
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
            if let automation { await automation.shutdown() }
            automation = nil
            automationBridge = nil
            automationContexts.removeAll()
            automationContextOrder.removeAll()
            automationWarnings.removeAll()
            try await session?.close()
            // File URLs already handed to pasteboard survive quit; their current
            // durable protection is reconciled on the next app startup.
            await transfers?.close(); transfers = nil
            await preferencesStore.close()
            await workflows?.close(); workflows = nil
            await clipboardReader.close()
            workflowReady = false
            manualWorkflowRunActive = false
            session = nil
            isReady = false
        } catch {
            stopping = false
            // Device resources have already closed. A cancelled quit may open
            // a fresh Devices model instead of reusing its terminal owner.
            devices = nil
            recordFailure(error)
            if isReady { monitorOwnership() }
            throw error
        }
    }
    func diagnostics(error: String?) async -> String {
        let stats = try? await session?.statistics()
        let attempts = await session?.ocrWorkerAttempts() ?? []
        let workerDiagnostics = (try? JSONEncoder().encode(Array(attempts.suffix(6)))).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let captures = await session?.clipboardWorkerAttempts() ?? []
        let captureDiagnostics = (try? JSONEncoder().encode(Array(captures.suffix(6)))).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return "DeskFuse Native Development\nbundle=cc.godd.deskfuse.v2.development\nOS=\(ProcessInfo.processInfo.operatingSystemVersionString)\nentries=\(stats?.entries ?? 0)\nlocal_payload_bytes=\(stats?.localBytes ?? 0)\nerror=\(error ?? "none")\ndetail=\(diagnosticError ?? "none")\nocr_attempts=\(workerDiagnostics)\nclipboard_attempts=\(captureDiagnostics)\n"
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
        guard !stopping, !manualWorkflowRunActive else { return false }
        manualWorkflowRunActive = true
        if let automation { await automation.cancelActive() }
        guard !stopping else { manualWorkflowRunActive = false; return false }
        return true
    }

    func endManualWorkflowRun() {
        manualWorkflowRunActive = false
    }

    func recordFailure(_ error: any Error) { diagnosticError = String(String(describing: error).prefix(4096)) }
    private func observeLocalClipboard() {
        let generation = board.changeCount
        guard observedClipboardGeneration != generation else { return }
        let initial = observedClipboardGeneration == nil
        observedClipboardGeneration = generation
        guard !initial, !stopping else { return }
        let types = Set((board.types ?? []).map(\.rawValue))
        let ignored: Set<String> = [NativeClipboardPublication.originType.rawValue, Self.fileMarker.rawValue,
                                   "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        guard types.isDisjoint(with: ignored) else { return }
        onLocalClipboardChange?(generation)
        guard automaticHistory else { return }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let bundleID, preferences.historyExcludedBundleIDs.contains(bundleID) { return }
        pendingHistoryInput = AutomaticHistoryInput(generation: generation, bundleID: bundleID)
        guard automaticCaptureTask == nil else { return }
        automaticCaptureTask = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticCaptureTask = nil }
            while let input = self.pendingHistoryInput, !self.stopping, self.automaticHistory, !Task.isCancelled {
                self.pendingHistoryInput = nil
                guard self.board.changeCount == input.generation else { continue }
                do {
                    _ = try await self.captureHistory(expectedGeneration: input.generation, bundleID: input.bundleID)
                    self.historyChanged()
                } catch {
                    if ![.empty,.sensitive,.ownPublication,.multipleItems,.fileTransferRequired,.unsupported,.changedDuringRead].contains(error as? ClipboardCaptureError ?? .tooLarge) { self.recordFailure(error) }
                }
            }
        }
    }
    private func monitorOwnership() {
        generationMonitor?.cancel()
        if observedClipboardGeneration == nil { observedClipboardGeneration = board.changeCount }
        generationMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                self.observeLocalClipboard()
                if let generation = self.fileGeneration, self.board.changeCount != generation {
                    if let reference = self.fileReference { self.retiredFiles.insert(reference) }
                    self.fileReference = nil; self.fileGeneration = nil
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
                let noLongerOwned = self.ownedGeneration.map { self.board.changeCount != $0 } ?? false
                if noLongerOwned || self.publication.map({ !$0.checkOwnership() }) == true {
                    self.publication = nil
                    self.publishedHistoryID = nil
                    self.ownedGeneration = nil
                    if let token = self.currentProtection {
                        self.currentProtection = nil
                        do { try await self.session?.release(token) }
                        catch { self.retiredProtections.insert(token) }
                    }
                }
            }
        }
    }
}

@MainActor
final class HistoryModel: ObservableObject {
    @Published var query = ""
    @Published var favorites = false
    @Published var lists: [HistoryList] = []
    @Published var listID: String?
    @Published var rows: [HistoryEntry] = []
    @Published var selection: UUID?
    @Published var detail: HistoryDetail?
    @Published var thumbnail: NSImage?
    @Published var loading = false
    @Published var loadingDetail = false
    @Published var actionBusy = false
    @Published var recognizingText = false
    @Published var hasMore = false
    @Published var error: String?
    @Published var confirmation: String?
    let runtime: AppRuntime
    private var searchGeneration = 0
    private var detailGeneration = 0
    private var pendingSelection: UUID?
    private var noticeTask: Task<Void, Never>?
    private var released = false
    var selected: HistoryEntry? { rows.first { $0.id == selection } }

    init(runtime: AppRuntime) { self.runtime = runtime }

    func refresh(more: Bool = false, select: UUID? = nil) async {
        guard let session = runtime.session else { return }
        if let select { pendingSelection = select }
        searchGeneration += 1
        let generation = searchGeneration
        let query = query
        let favorites = favorites
        let listID = listID
        let offset = more ? rows.count : 0
        loading = true
        do {
            let collections = try await session.lists()
            try Task.checkCancellation()
            guard generation == searchGeneration else { return }
            lists = collections
            if let listID, !collections.contains(where: { $0.id == listID }) {
                self.listID = nil
                await refresh()
                return
            }
            let found = try await session.rows(query: query, favorites: favorites, offset: offset, listID: listID)
            try Task.checkCancellation()
            guard generation == searchGeneration else { return }
            if more { rows.append(contentsOf: found.filter { row in !rows.contains { $0.id == row.id } }) }
            else { rows = found }
            hasMore = found.count == 100
            if let preferred = pendingSelection, rows.contains(where: { $0.id == preferred }) { selection = preferred }
            else if !rows.contains(where: { $0.id == selection }) { selection = rows.first?.id }
            pendingSelection = nil
        } catch is CancellationError { }
        catch { if generation == searchGeneration { runtime.recordFailure(error); self.error = HistoryPresentation.recovery(error) } }
        if generation == searchGeneration { loading = false }
    }

    func loadDetail(force: Bool = false) async {
        // A selection .task can arrive after an explicit load has completed.
        // Keep a current immutable detail instead of clearing/re-reading it.
        if !force, let selection, detail?.historyID == selection { return }
        detailGeneration += 1
        let generation = detailGeneration
        detail = nil
        thumbnail = nil
        guard let selection, let session = runtime.session else { loadingDetail = false; return }
        loadingDetail = true
        do {
            let loaded = try await session.detail(selection)
            try Task.checkCancellation()
            guard generation == detailGeneration, self.selection == selection else { return }
            detail = loaded
            thumbnail = loaded.thumbnail.flatMap(NSImage.init(data:))
        } catch is CancellationError { }
        catch { if generation == detailGeneration { runtime.recordFailure(error); self.error = HistoryPresentation.recovery(error) } }
        if generation == detailGeneration { loadingDetail = false }
    }

    func capture() async {
        await action {
            let id = try await self.runtime.capture()
            self.query = ""
            self.favorites = false
            self.listID = nil
            await self.refresh(select: id)
            self.showNotice("已记录")
        }
    }
    func copy() async {
        guard let selection else { return }
        await action {
            try await self.runtime.copy(selection)
            self.showNotice("已复制")
        }
    }
    func remove(_ id: UUID) async {
        guard let session = runtime.session else { return }
        await action {
            try await session.remove(id)
            if self.selection == id {
                self.detailGeneration += 1
                self.detail = nil
                self.thumbnail = nil
                self.loadingDetail = false
                self.selection = nil
            }
            self.runtime.historyChanged()
            await self.refresh()
            self.showNotice("已删除历史记录")
        }
    }
    func favorite(_ mode: HistoryFavorite) async {
        guard let selection, let session = runtime.session else { return }
        await action { try await session.favorite(selection, mode: mode); await self.refresh() }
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
        detailGeneration += 1
        noticeTask?.cancel()
        detail = nil
        thumbnail = nil
        rows = []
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
