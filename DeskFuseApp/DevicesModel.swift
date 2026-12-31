import AppKit
import ApplicationServices
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network
import IOKit.pwr_mgt

struct PairingRequest: Identifiable {
    let contextID: Data
    let name: String
    var id: Data { contextID }
}

@MainActor
final class DevicesModel: ObservableObject {
    let mouseHardware = MouseHardwareModel()
    let mouseProfilesModel: MouseProfilesModel
    @Published var localFingerprint = ""
    @Published var peers: [TrustedPeer] = []
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var discovering = false
    @Published var discoveryReady = false
    @Published var discoveryError: String? {
        didSet { DFLog.change("devices", "discoveryError", from: oldValue, to: discoveryError, level: .warning) }
    }
    var discovery: NativeDiscovery?
    var lanBeacon: NativeLanBeacon?
    private var networkAnnouncement: Task<Void, Never>?
    private var networkRevision = 0
    var bonjourPresence: NativeBonjourPresence?
    var onPairingRequestPresented: (@MainActor () -> Void)?
    private var lastPairWakeGlobalAt: UInt64 = 0
    private var lastPairWakeBySender: [DeviceID: UInt64] = [:]
    private var rejectedPairWakeCooldown: [DeviceID: UInt64] = [:]
    var meshAutoConnectEnabled = true
    private var pendingMeshDeliveries: [(sender: DeviceID, message: NetworkMembershipMessage)] = []
    private enum TrustRemoval {
        case peer(DeviceID)
        case all

        func includes(_ id: DeviceID) -> Bool {
            switch self {
            case .peer(let peer): peer == id
            case .all: true
            }
        }
    }
    private var trustRemoval: TrustRemoval?
    private var meshSyncTask: Task<Void, Never>?
    private var meshHintAddressesByPeer: [DeviceID: [String]] = [:]
    @Published var networkInterfaces: [NativeNetworkInterface] = []
    @Published private(set) var ipv4Interfaces: [NativeIPv4Interface] = []
    @Published var selectedNetworkInterface = ""
    let interfaceInventory = NativeNetworkInterfaces()
    var connectionEnvironment: NativeConnectionEnvironmentObserver?
    var environmentCleanup: Task<Void, Never>?
    // Discard the OS lock echo when a paired machine initiated this lock.
    var suppressScreenLockBroadcastUntil: UInt64 = 0
    var suppressNextWakeBroadcast = false
    private var displayActivityID: IOPMAssertionID = 0
    var connectionBlocks: Set<NativeConnectionEnvironmentObserver.Block> = []
    @Published var snapshot: PairingSnapshot?
    @Published var port: UInt16?
    @Published var busy = false
    @Published var status = ""
    @Published var error: String? {
        didSet { DFLog.change("devices", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published var host = ""
    @Published var remotePort = ""
    @Published var pairingRequest: PairingRequest?
    var pairingRole: PairingRole?
    var decidedPairingContext: Data?
    @Published var mainHost = ""
    @Published var mainRemotePort = ""
    @Published var mainTransport: MainTransportMode = .automatic
    @Published var automaticReconnect = true
    @Published var connectionError: String? {
        didSet { DFLog.change("devices", "connectionError", from: oldValue, to: connectionError, level: .warning) }
    }
    @Published var lastClosedMainSnapshot: MainConnectionSnapshot?
    @Published var sessions: [DevicesPeerSession] = [] { didSet { updateLatencyActivity() } }
    private var latencyActivity: NSObjectProtocol?
    let pool = NativePeerSessionPool()
    weak var mouseProfileSession: DevicesPeerSession?
    @Published var audioDevices: [NativeAudioInputDevice] = []
    @Published var audioDeviceUID = "" {
        didSet { if audioDeviceUID != oldValue { selectAudioInput() } }
    }
    var audioPlaybackOwner: DevicesPeerSession?
    static let microphoneSourceKey = "df.native.microphone.source"
    static let microphoneRecentPeersKey = "df.native.microphone.recentPeers"
    private var microphoneUsage: NativeVirtualMicrophoneUsageObserver?
    @Published private(set) var microphoneInUse = false
    @Published private(set) var microphoneRecentPeerIDs: [String] =
        UserDefaults.standard.stringArray(forKey: DevicesModel.microphoneRecentPeersKey) ?? []
    var microphoneEnabled: Bool { runtime?.preferences.isFeatureEnabled(.microphone) ?? true }
    var microphoneSourceSession: DevicesPeerSession? {
        let readyOnline = sessions.filter { $0.mainActive && $0.audioReady }
        guard !readyOnline.isEmpty else { return nil }
        let preferred = UserDefaults.standard.string(forKey: Self.microphoneSourceKey)
        let activeID = audioPlaybackOwner.flatMap { owner in
            (owner.mainActive && owner.audioReady) ? owner.peer.deviceID.fingerprint : nil
        }
        let ordered = OnlinePeerRecencySelector.order(
            onlineIDs: readyOnline.map(\.peer.deviceID.fingerprint),
            activeID: activeID,
            preferredID: preferred,
            recentIDs: microphoneRecentPeerIDs
        )
        guard let firstID = ordered.first else { return readyOnline.first }
        return readyOnline.first { $0.peer.deviceID.fingerprint == firstID }
    }
    private var microphoneRetry: Task<Void, Never>?
    private var microphoneNextRequest = ContinuousClock.now
    private var lastMicrophoneAttemptPeerID: String?
    @Published var inputLocalDisplayID = "" { didSet { persistPrimaryScreenLayout() } }
    @Published var inputLocalDisplays: [InputDisplayDescriptor] = []
    @Published var inputPhase: InputControllerPhase = .idle { didSet { publishInputActivity() } }
    @Published var inputStatus = ""
    @Published var inputError: String? {
        didSet { DFLog.change("devices", "inputError", from: oldValue, to: inputError, level: .warning) }
    }
    var inputRetryDisplay: ScreenLayoutDisplayKey?
    let pointerControls = PointerControls()
    var gameMonitor: ForegroundGameMonitor?
    @Published private(set) var gameActive = false
    @Published var screenCrossing = false {
        didSet {
            guard oldValue != screenCrossing else { return }
            if screenCrossing { pointerControls.register(for: self) } else { pointerControls.stop(preservingLock: gameActive) }
        }
    }
    @Published var usesArbitraryScreenLayout = false
    @Published var inputEnvironment: InputEnvironmentSnapshot?
    @Published var wifiPermissionState: NativeWifiPermissionState = NativeWifiEnvironmentObserver.currentPermissionState()
    var inputEnvironmentEngine: InputEnvironmentEngine?
    var wifiEnvironmentObserver: NativeWifiEnvironmentObserver?
    let groupPauseKey = GroupPauseKey()
    var freeHandoffMonitor: Any?
    var inputEnvironmentTickTask: Task<Void, Never>?
    var lastInputEnvironmentBroadcastMs: UInt64 = 0
    var inputTopology: UInt64 = 1
    var restoringScreenLayout = false
    var boundaryMonitor: Task<Void, Never>?
    var inputEnvironmentMonitor: AnyCancellable?
    var boundaryPoint: InputAnchor?
    /// Foreground gesture only. Each peer retains its own released snapshots.
    var fileDragSource = FileDragSourceCoordinator()
    enum FileDragAccessIssue: String { case read, write }
    @Published var fileDragAccessIssue: FileDragAccessIssue?
    var activeBoundary: ScreenBoundary?
    var boundaryReturn: InputAnchor?
    var boundaryCooldown: UInt64 = 0
    var boundaryEnteredAt: UInt64 = 0
    @Published var routingLayout: ScreenLayout?
    let layoutPreview = ScreenLayoutPreview()
    var routingLayoutScene: InputSceneKey?
    var layoutStores: [InputSceneKey: ScreenLayoutStore] = [:]
    var layoutUndo: [ScreenLayout] = []
    var layoutRedo: [ScreenLayout] = []
    var layoutHistoryScene: InputSceneKey?
    var layoutHistoryRevision: UInt64?
    var savingLayoutMove = false
    var activeLayoutDisplay: ScreenLayoutDisplayKey?
    var layoutController: ScreenLayoutWindowController?
    var layoutLoad: Task<Void, Never>?
    var inputCapture: MacInputCapture?
    var inputCleanup: Task<Void, Never>?
    var inputCleanupToken: UUID?
    var inputGeneration = 0
    var startingInput = false
    var switchingInput = false
    @Published var controlSession: DevicesPeerSession? { didSet { publishInputActivity() } }
    @Published var receiveOwner: DevicesPeerSession? { didSet { publishInputActivity() } }
    lazy var sharedShelf = SharedFileShelf(model: self)
    var onInputActivityChanged: (@MainActor (Bool, Bool) -> Void)?
    enum InputStackOwner: Equatable {
        case armed
        case receive(DeviceID)
        case control(DeviceID)
    }
    enum InputArbiterError: Error {
        case ownerConflict
    }
    var inputStackOwner: InputStackOwner?
    var inputStackLease: NativeInputStackLease?
    weak var runtime: AppRuntime?
    private var restoredConnections = false
    private var connectionPreferencesObserver: AnyCancellable?
    var connectionPreferencesError: String? { runtime?.preferencesError }
    var clipboardObserverInstalled = false
    private struct AutomaticClipboardCapture {
        let observation: ObservedClipboard
        let recipients: [(session: DevicesPeerSession, epoch: UInt64)]
    }
    private var pendingClipboardCapture: AutomaticClipboardCapture?
    private var clipboardCaptureTask: Task<Void, Never>?
    let directory: URL
    let ephemeral: Bool
    var identity: NativeIdentity?
    var node: NativePairingNode?
    var loading: Task<Void, Never>?
    var preparing: Task<NativePairingNode, any Error>?
    var generation = 0
    var stopping = false
    var diagnosticError: String? {
        didSet { DFLog.change("devices", "diagnosticError", from: oldValue, to: diagnosticError, level: .error) }
    }

    var awaitingPeer: Bool { pairingRole == .acceptor && node != nil && snapshot?.phase == .pairingWindow }
    var hasAttempt: Bool { node != nil }
    var identityReady: Bool { identity != nil }
    var peerName: String { snapshot?.peerName ?? "Mac" }
    var localTrustCommitted: Bool { snapshot?.localTrustCommitted == true }
    var connectionBlocksAreEmpty: Bool { connectionBlocks.isEmpty }
    var inputCaptureActive: Bool { inputCapture != nil }
    var inputTopologyGeneration: UInt64 { inputTopology }
    var mainActive: Bool { sessions.contains { $0.mainActive } }
    var hasMainAttempt: Bool { sessions.contains { $0.hasMainAttempt } }
    var canReconnect: Bool { primarySession?.canReconnect == true }
    var reconnecting: Bool { primarySession?.reconnecting == true }
    var recoveryMessage: String? { primarySession?.recoveryMessage }
    var mainSnapshot: MainConnectionSnapshot? {
        if let active = sessions.first(where: \.mainActive) { return active.mainSnapshot }
        if let pending = sessions.first(where: \.hasMainAttempt) { return pending.mainSnapshot }
        if let first = sessions.first { return first.mainSnapshot ?? lastClosedMainSnapshot }
        return lastClosedMainSnapshot
    }
    var mainStatus: String { primarySession?.mainStatus ?? "尚未连接" }
    var inputAvailable: Bool { primarySession?.inputAvailable == true }
    var currentInputSceneKey: InputSceneKey { inputEnvironment?.sceneKey ?? .defaultScene }
    var currentInputSceneStorageKey: String? { currentInputSceneKey.storageKey }
    func isPeerIncludedInScreenLayout(_ fingerprint: String) -> Bool {
        let peerIsSameDesk = inputEnvironment?.sameDeskPeers.contains(fingerprint) ?? true
        return runtime?.preferences.isPeerIncludedInScreenLayout(
            fingerprint,
            sceneKey: currentInputSceneStorageKey,
            peerIsSameDesk: peerIsSameDesk
        ) ?? true
    }
    var includedScreenPeers: [TrustedPeer] {
        peers.filter { isPeerIncludedInScreenLayout($0.deviceID.fingerprint) }
    }
    var offlineIncludedScreenPeers: [TrustedPeer] {
        includedScreenPeers.filter { session(for: $0)?.mainActive != true }
    }
    var availableScreenCandidatePeers: [TrustedPeer] {
        peers
            .filter { !isPeerIncludedInScreenLayout($0.deviceID.fingerprint) }
            .sorted { lhs, rhs in
                let lhsOnline = session(for: lhs)?.mainActive == true
                let rhsOnline = session(for: rhs)?.mainActive == true
                if lhsOnline != rhsOnline { return lhsOnline }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }
    var onlineIncludedScreenSessions: [DevicesPeerSession] {
        let online = sessions.filter { $0.mainActive && isPeerIncludedInScreenLayout($0.peer.deviceID.fingerprint) }
        guard let active = controlSession,
              let index = online.firstIndex(where: { $0 === active }),
              index > 0 else {
            return online
        }
        var reordered = online
        reordered.insert(reordered.remove(at: index), at: 0)
        return reordered
    }
    var primaryScreenSession: DevicesPeerSession? {
        if let control = controlSession,
           control.mainActive,
           isPeerIncludedInScreenLayout(control.peer.deviceID.fingerprint) {
            return control
        }
        return onlineIncludedScreenSessions.first(where: \.inputAvailable)
            ?? onlineIncludedScreenSessions.first
    }
    var screenInputAvailable: Bool {
        onlineIncludedScreenSessions.contains(where: \.inputAvailable)
    }
    var canConfigureInputLayout: Bool { inputEnvironment?.canConfigureLayout ?? false }
    // Editing this Mac's layout does not grant an input lease or authorize a remote layout write.
    var showsInputLayout: Bool { freeHandoffEnabled || canConfigureInputLayout }
    var inputRoleState: InputLocalRoleState { inputEnvironment?.roleState ?? .waitingForController }
    var inputControlling: Bool {
        controlSession != nil && [.requesting, .granted, .controlling, .releasing].contains(inputPhase)
    }
    var inputCanDeliverMouseIntent: Bool {
        guard sharesLocalMouse, let session = controlSession, session.mainActive, let source = session.inputSource else { return false }
        return source.canCapture
    }
    var inputReceiving: Bool { receiveOwner?.inputReceiving == true }
    var inputRemoteDisplays: [InputDisplayDescriptor] {
        controlSession?.inputRemoteDisplays ?? primarySession?.inputRemoteDisplays ?? []
    }
    var clipboardAvailable: Bool { primarySession?.clipboardAvailable == true }
    var receiveClipboard: Bool { primarySession?.receiveClipboard == true }
    var clipboardItems: [IncomingClipboardItem] { primarySession?.clipboardItems ?? [] }
    var clipboardBusy: Bool { primarySession?.clipboardBusy == true }
    var clipboardStatus: String { primarySession?.clipboardStatus ?? "" }
    var clipboardError: String? { primarySession?.clipboardError }
    var primarySession: DevicesPeerSession? {
        controlSession ?? receiveOwner ?? sessions.first(where: \.mainActive) ?? sessions.first
    }

    init(directory: URL, ephemeral: Bool, runtime: AppRuntime? = nil) {
        mouseProfilesModel = MouseProfilesModel(directory: directory.appendingPathComponent("MouseProfiles", isDirectory: true))
        self.directory = directory; self.ephemeral = ephemeral; self.runtime = runtime
        selectedNetworkInterface = runtime?.preferences.networkInterfaceName ?? ""
        automaticReconnect = runtime?.preferences.automaticPeerReconnect ?? true
        mainTransport = runtime?.preferences.defaultMainTransport ?? .automatic
        connectionPreferencesObserver = runtime?.$preferencesError.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        mouseHardware.acknowledgedProfile = { [weak self] in
            guard let self,
                  let session = self.controlSession ?? (self.mouseProfileSession?.mainActive == true ? self.mouseProfileSession : nil)
                    ?? self.primarySession,
                  let connection = session.mouseProfiles,
                  !connection.isStopped,
                  let selected = self.mouseProfilesModel.selected,
                  connection.isAcknowledged(selected)
            else { return nil }
            return selected
        }
        mouseHardware.deliverIntent = { [weak self] event in
            guard let self else { throw InputControllerError.unavailable }
            try self.deliverMouseIntent(event)
        }
        mouseHardware.canDeliverIntents = { [weak self] in
            self?.inputCanDeliverMouseIntent == true
        }
        mouseHardware.remoteMXLease = { [weak self] in
            guard let self, !self.stopping, !self.startingInput, self.inputCanDeliverMouseIntent else { return nil }
            return self.controlSession?.inputSource?.lease?.id
        }
        mouseHardware.canAcceptLocalMXButtons = { [weak self] in
            guard let self else { return false }
            return !self.stopping && self.connectionBlocks.isEmpty && !self.startingInput
                && self.controlSession == nil && self.receiveOwner == nil && self.inputCleanup == nil
                && !self.sessions.contains(where: \.inputReleasePending)
        }
        mouseHardware.localMXProfile = { [weak self] in self?.mouseProfilesModel.selected }
        mouseHardware.localMXMappingEnabled = { [weak self] in
            guard let self else { return false }
            return self.mouseProfilesModel.mappingEnabled && (self.runtime?.preferences.isFeatureEnabled(.mouse) ?? true)
        }
        mouseProfilesModel.onMappingEnabled = { [weak self] enabled in
            if enabled { self?.mouseHardware.startBackground() }
            else {
                self?.mouseHardware.requestLocalMXStop()
                self?.mouseHardware.requestLocalG502Stop()
            }
        }
        if !ephemeral { gameMonitor = ForegroundGameMonitor(self) }
    }

    @concurrent private static func loadIdentity(ephemeral: Bool) async throws -> sending NativeIdentity {
        try ephemeral ? NativeIdentity.ephemeral() : NativeIdentity.loadOrCreate(fileURL: NativeAppIdentity.identityKeyFileURL())
    }

    func start() async {
        guard !stopping else { return }
        if !mouseProfilesModel.loaded { await mouseProfilesModel.refresh() }
        if mouseProfilesModel.featureAllowsMapping { mouseHardware.startBackground() }
        observeConnectionEnvironment()
        refreshPointerTrail()
        interfaceInventory.onInterfaces = { [weak self] interfaces in
            guard let self else { return }
            let previous = self.ipv4Interfaces
            self.networkInterfaces = interfaces
            self.ipv4Interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: interfaces)
            self.wifiEnvironmentObserver?.refreshNow()
            let currentIDs = Set(self.ipv4Interfaces.map(\.id))
            let lostInterfaces = Set(previous.filter { !currentIDs.contains($0.id) }.map(\.name))
            self.networkRevision &+= 1
            for session in self.sessions {
                session.networkInterfacesDidChange(
                    interfaces, lostInterfaces: lostInterfaces,
                    networkRestored: previous.isEmpty && !self.ipv4Interfaces.isEmpty
                )
            }
            self.tickInputEnvironment(broadcastNow: false)
            self.syncLanBeaconAdvertisements()
            self.announceNetworkChange()
        }
        self.ipv4Interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: [])
        interfaceInventory.start()
        installClipboardObserver()
        startInputEnvironmentMonitor()
        startMicrophoneUsage()
        if let loading { await loading.value; return }
        guard identity == nil, !stopping else { return }
        busy = true
        loading = Task {
            defer { busy = false }
            do {
                let loaded = try await Self.loadIdentity(ephemeral: ephemeral)
                guard !stopping else { return }
                identity = loaded
                localFingerprint = loaded.deviceID.displayFingerprint
                peers = try await PeerTrustAdministration.list(directory: directory)
                inputLocalDisplays = try Self.localInputDisplays()
                if inputLocalDisplayID.isEmpty || !inputLocalDisplays.contains(where: { $0.id == inputLocalDisplayID }) {
                    inputLocalDisplayID = inputLocalDisplays.first?.id ?? ""
                }
                initializeInputEnvironment(localDevice: loaded.deviceID)
            } catch { record(error) }
        }
        await loading?.value
        loading = nil
        startPresenceAdvertising()
        await restoreRememberedConnections()
    }

    private func restoreRememberedConnections() async {
        guard !restoredConnections, !stopping, connectionBlocks.isEmpty,
              identity != nil, let runtime else { return }
        restoredConnections = true
        let bookmarks = runtime.preferences.peerConnections
        let ordered = peers.sorted {
            let left = bookmarks[$0.deviceID.fingerprint]?.restoreOnLaunch == true
            let right = bookmarks[$1.deviceID.fingerprint]?.restoreOnLaunch == true
            if left != right { return left }
            return $0.deviceID.fingerprint < $1.deviceID.fingerprint
        }
        // An offline peer's discovery timeout must not delay another peer's listener.
        await withTaskGroup(of: Void.self) { group in
            for peer in ordered where bookmarks[peer.deviceID.fingerprint]?.restoreOnLaunch == true {
                guard !stopping else { group.cancelAll(); return }
                guard let session = pool.session(for: peer.deviceID) ?? createSession(peer),
                      session.restoreOnLaunch else { continue }
                group.addTask { await session.reconnect() }
            }
        }
        // Recover any network-introduced peers whose initial bookmark was not yet saved before exit.
        for peer in ordered where peer.isNetworkIntroduced && bookmarks[peer.deviceID.fingerprint] == nil {
            guard !stopping else { return }
            await ensureMeshSession(for: peer)
        }
    }

    func hasRememberedConnection(_ peer: TrustedPeer) -> Bool {
        runtime?.preferences.peerConnections[peer.deviceID.fingerprint] != nil
    }

    func reconnectRemembered(_ peer: TrustedPeer) async {
        await start()
        guard !stopping, hasRememberedConnection(peer),
              peers.contains(where: { $0.deviceID == peer.deviceID }),
              let session = pool.session(for: peer.deviceID) ?? createSession(peer) else { return }
        await session.reconnect()
    }

    func installClipboardObserver() {
        guard !clipboardObserverInstalled, let runtime else { return }
        clipboardObserverInstalled = true
        runtime.onLocalClipboardChange = { [weak self] observation in
            self?.localClipboardChanged(observation)
        }
    }

    func notifyClipboardCollectionsChanged() {
        for session in sessions {
            session.notifyClipboardCollectionsChanged()
        }
    }

    func localClipboardChanged(_ observation: ObservedClipboard) {
        guard !stopping else { return }
        let recipients = sessions.compactMap { session -> (session: DevicesPeerSession, epoch: UInt64)? in
            guard let epoch = session.handleLocalClipboardChange(observation.generation) else { return nil }
            return (session, epoch)
        }
        guard !recipients.isEmpty else { return }
        pendingClipboardCapture = AutomaticClipboardCapture(observation: observation, recipients: recipients)
        guard clipboardCaptureTask == nil else { return }
        clipboardCaptureTask = Task { [weak self] in
            guard let self else { return }
            defer { self.clipboardCaptureTask = nil }
            while !self.stopping, !Task.isCancelled,
                  let candidate = self.pendingClipboardCapture, let runtime = self.runtime {
                self.pendingClipboardCapture = nil
                let generation = candidate.observation.generation
                guard runtime.board.changeCount == generation else { continue }
                @MainActor func shareConcealedIfSupported() async throws {
                    let concealedRecipients = candidate.recipients.filter { $0.session.clipboardConcealedAvailable }
                    guard !concealedRecipients.isEmpty else { return }
                    let snapshot = try await runtime.captureConcealed(candidate.observation)
                    for recipient in concealedRecipients {
                        guard !self.stopping, !Task.isCancelled,
                              runtime.board.changeCount == generation else { break }
                        await recipient.session.shareAutomaticConcealed(snapshot, generation: generation, epoch: recipient.epoch)
                    }
                }
                do {
                    if candidate.observation.isSensitive {
                        try await shareConcealedIfSupported()
                        continue
                    }
                    let id: UUID
                    do {
                        id = try await runtime.capture(candidate.observation)
                    } catch ClipboardCaptureError.sensitive {
                        try await shareConcealedIfSupported()
                        continue
                    }
                    runtime.historyChanged()
                    if case let .local(urls) = try await runtime.session?.fileReference(id) {
                        let recipients = candidate.recipients.filter { $0.session.canShareClipboardFiles }
                        guard !recipients.isEmpty, let transfers = runtime.transfers else { continue }
                        do {
                            // 一份清单发给所有对端：全员支持大分块才用，否则退回 16 KiB 兼容旧版与 Windows。
                            let chunkBytes = recipients.map(\.session.transferManifestChunkBytes).min() ?? TransferManifest.chunkBytes
                            let manifest = try await transfers.clipboardSource.prepareClipboard(urls, chunkBytes: chunkBytes)
                            for recipient in recipients {
                                guard !self.stopping, !Task.isCancelled, runtime.board.changeCount == generation else { break }
                                await recipient.session.shareClipboardFiles(manifest, generation: generation, epoch: recipient.epoch)
                            }
                        } catch {
                            for recipient in recipients { recipient.session.recordClipboardFileFailure(error, epoch: recipient.epoch) }
                        }
                        continue
                    }
                    for recipient in candidate.recipients {
                        guard !self.stopping, !Task.isCancelled,
                              runtime.board.changeCount == generation else { break }
                        await recipient.session.shareAutomaticCapture(id, generation: generation, epoch: recipient.epoch)
                    }
                } catch {
                    for recipient in candidate.recipients {
                        recipient.session.recordAutomaticCaptureFailure(error, epoch: recipient.epoch)
                    }
                }
            }
        }
    }

    func observeConnectionEnvironment() {
        guard connectionEnvironment == nil else { return }
        let observer = NativeConnectionEnvironmentObserver { [weak self] blocks in
            self?.connectionEnvironmentChanged(blocks)
        }
        connectionEnvironment = observer
        observer.start()
    }

    func refreshPointerTrail() {
        pointerControls.trail.setEnabled(!ephemeral && !stopping && !gameActive && connectionBlocks.isEmpty &&
            runtime?.preferences.isFeatureEnabled(.input) == true)
    }

    func setGameActive(_ active: Bool) {
        guard gameActive != active else { return }
        gameActive = active
        if active {
            // Invalidate a pending grant or cursor return before detaching the taps.
            inputGeneration += 1
            boundaryReturn = nil
            inputCapture?.stopWithoutWarp()
            stopFreeHandoffMonitor()
            setScreenCrossing(false)
            layoutPreview.reset()
            runtime?.fileShelf.stop()
        } else {
            boundaryCooldown = NativePairingClock.milliseconds + ScreenLayoutLimits.returnRecrossGuardMilliseconds
            if let runtime { runtime.fileShelf.start(runtime: runtime) }
        }
        mouseProfilesModel.setGameActive(active)
        mouseHardware.setGameActive(active)
        refreshPointerTrail()
        tickInputEnvironment(broadcastNow: true)
    }

    func connectionEnvironmentChanged(_ blocks: Set<NativeConnectionEnvironmentObserver.Block>) {
        guard !stopping else { return }
        let wasBlocked = !connectionBlocks.isEmpty
        let locking = !wasBlocked && blocks == [.lockedScreen]
        let unlocking = connectionBlocks == [.lockedScreen] && blocks.isEmpty
        connectionBlocks = blocks
        if wasBlocked && blocks.isEmpty { gameMonitor?.refresh() }
        // Reapply the elected controller's normal lock-screen policy before
        // choosing which binding to retain, then restore the foreground policy on unlock.
        if gameActive && (locking || unlocking) { tickInputEnvironment(broadcastNow: true) }
        refreshPointerTrail()
        if locking {
            if NativePairingClock.milliseconds >= suppressScreenLockBroadcastUntil {
                for session in sessions where session.screenLinkEnabled { session.requestScreenAction(.lock) }
            }
            suppressScreenLockBroadcastUntil = 0
        } else if unlocking {
            for session in sessions where session.screenLinkEnabled {
                session.notifyAuthenticated()
                if !suppressNextWakeBroadcast { session.requestScreenAction(.wakeForAuthentication) }
            }
        }
        if blocks != [.lockedScreen] { suppressNextWakeBroadcast = false }
        if !blocks.isEmpty {
            generation += 1
            stopPresenceAdvertising()
            let receiver = sessions.first { session in
                blocks == [.lockedScreen] && session.inputReceiving && session.mainActive &&
                    shouldAllowIncomingInput(from: session)
            }
            // stopInput also tears down the receive owner and its input-stack
            // lease. Only the active, authorized receiver can keep both.
            if receiver?.prepareForScreenLockChange() != true { stopInput() }
            for session in sessions {
                if session === receiver { session.retainLockScreenInput() }
                else if blocks == [.lockedScreen], session.screenLinkEnabled, session.screenLinkAvailable {
                    session.retainScreenWakeOnly()
                } else { session.suspend() }
            }
            let pairing = node
            pairing?.stop(reason: "environment:suspended")
            let previous = environmentCleanup
            environmentCleanup = Task { [weak self] in
                await previous?.value
                await pairing?.close()
                guard let self, self.node === pairing else { return }
                self.node = nil; self.snapshot = nil; self.port = nil
                self.pairingRequest = nil; self.pairingRole = nil
                self.decidedPairingContext = nil
            }
        } else if wasBlocked {
            interfaceInventory.refresh()
            wifiEnvironmentObserver?.refreshNow()
            startPresenceAdvertising()
            if !restoredConnections { Task { await restoreRememberedConnections() } }
            for session in sessions { session.environmentResumed() }
        }
    }

    func environmentSettled() async {
        await environmentCleanup?.value
    }

    func connectionBinding() throws -> NativeInterfaceBinding? {
        try interfaceInventory.binding(named: selectedNetworkInterface)
    }

    static let interfaceUnavailableMessage = "所选网络接口已不可用。请重新选择网卡或改为自动，再重新连接。"

    func startDiscovery(restart: Bool = false) async {
        await start()
        guard !stopping, let identity else { return }
        interfaceInventory.refresh()
        if !restart, discovery?.isRunning == true, discoveryError == nil { return }
        discovery?.stop(); discovery = nil
        let browser = NativeDiscovery(local: identity.deviceID); discovery = browser
        browser.onDevices = { [weak self, weak browser] devices in
            guard let self, self.discovery === browser else { return }
            let previousSummary = self.discoveredDevices.map { "\($0.name)(\($0.purpose.rawValue))" }
            let nextSummary = devices.map { "\($0.name)(\($0.purpose.rawValue))" }
            self.discoveredDevices = devices
            if previousSummary != nextSummary {
                DFLog.info("devices", "discovery changed count=\(devices.count)")
            }
            let known = Set(self.networkInterfaces.map(\.name))
            let hasUnknown = devices.contains { device in
                device.interfaces.contains { !NativeNetworkInterfaces.isSystemVirtualInterface($0) && !known.contains($0) }
            }
            if hasUnknown { self.interfaceInventory.refresh() }
        }
        browser.onReady = { [weak self, weak browser] in
            guard let self, self.discovery === browser else { return }
            self.discoveryError = nil
            self.discoveryReady = true
            self.discovering = browser?.isRunning ?? false
        }
        browser.onFailure = { [weak self, weak browser] error in
            guard let self, self.discovery === browser else { return }
            self.diagnosticError = error
            self.discoveryError = "局域网发现暂不可用，请检查本地网络权限；也可以手动输入地址连接。"
            self.discoveryReady = false
            self.discovering = browser?.isRunning ?? false
        }
        discoveryError = nil; discoveryReady = false; discovering = true; browser.start()
    }

    func stopDiscovery() {
        discovery?.stop(); discovery = nil; discovering = false; discoveryReady = false; discoveredDevices = []
    }

    var newPairingPaused: Bool { runtime?.preferences.newPairingPaused == true }

    func newPairingPreferenceChanged() {
        objectWillChange.send()
        if newPairingPaused {
            bonjourPresence?.stop()
            bonjourPresence = nil
            syncLanBeaconAdvertisements()
            if !localTrustCommitted, let current = node {
                current.stop(reason: "local-window-closed")
                Task { @MainActor [weak self] in
                    guard let self, self.node === current else { return }
                    await self.stopPairing()
                }
            }
        } else {
            startPresenceAdvertising()
            for session in sessions where session.mainActive {
                guard let message = session.deferredNetworkMembership else { continue }
                session.deferredNetworkMembership = nil
                receiveNetworkMembership(message, from: session)
            }
        }
    }

    func startPresenceAdvertising() {
        guard !ephemeral, !stopping, connectionBlocks.isEmpty, let identity else { return }
        if lanBeacon == nil {
            let beacon = NativeLanBeacon(local: identity.deviceID)
            beacon.onPairRequest = { [weak self] sender, host, port, _ in
                self?.handleRemotePairRequest(sender: sender, remoteHost: host, remotePort: port)
            }
            beacon.onPeerSeen = { [weak self] sender, host in
                self?.discovery?.probeHost(host)
                self?.handleKnownPeerSeenOnLan(sender, host: host)
            }
            if beacon.start() {
                lanBeacon = beacon
                DFLog.info("devices", "局域网发现信标已启动，UDP 端口 \(beacon.listeningPort)")
            } else {
                DFLog.warning("devices", "局域网发现信标未能绑定 UDP 端口 \(NativeLanBeacon.defaultPort)")
            }
        }
        if !newPairingPaused, bonjourPresence == nil {
            let presence = NativeBonjourPresence(
                identity: identity.deviceID,
                name: Self.localDeviceName(),
                port: lanBeacon?.listeningPort ?? NativeLanBeacon.defaultPort
            )
            presence.onRegistrationResult = { code in
                if code != 0 {
                    DFLog.warning("devices", "Bonjour 在线通告注册异常：code=\(code)")
                }
            }
            presence.start()
            bonjourPresence = presence
        }
        syncLanBeaconAdvertisements()
    }

    private func announceNetworkChange() {
        networkAnnouncement?.cancel()
        guard !stopping, connectionBlocks.isEmpty, !ipv4Interfaces.isEmpty, let lanBeacon else { return }
        // The peer may be the dialer, asleep in backoff on a network that never changed.
        lanBeacon.broadcastCurrentAdvertisements()
        networkAnnouncement = Task { [weak lanBeacon] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            lanBeacon?.broadcastCurrentAdvertisements()
        }
    }

    func stopPresenceAdvertising() {
        networkAnnouncement?.cancel()
        networkAnnouncement = nil
        lanBeacon?.stop(); lanBeacon = nil
        bonjourPresence?.stop(); bonjourPresence = nil
    }

    func syncLanBeaconAdvertisements() {
        guard let lanBeacon, lanBeacon.isRunning, !stopping, connectionBlocks.isEmpty else { return }
        let localName = Self.localDeviceName()
        var ads: [LanDiscoveryAdvertisement] = []
        if !newPairingPaused, awaitingPeer, let pairingPort = port, pairingPort > 0 {
            ads.append(LanDiscoveryAdvertisement(purpose: .pairing, tcpPort: pairingPort, name: localName))
        } else if !newPairingPaused {
            ads.append(LanDiscoveryAdvertisement(purpose: .presence, tcpPort: 0, name: localName))
        }
        for session in sessions {
            if session.mainSnapshot?.phase == .waiting,
               let mainPort = session.mainSnapshot?.listeningPort ?? session.port,
               mainPort > 0 {
                ads.append(LanDiscoveryAdvertisement(
                    purpose: .main,
                    tcpPort: mainPort,
                    intendedPeer: session.id,
                    name: localName
                ))
            }
        }
        lanBeacon.updateAdvertisements(ads)
    }

    private func handleRemotePairRequest(sender: DeviceID, remoteHost: String, remotePort: UInt16) {
        guard !newPairingPaused, !ephemeral, !stopping, connectionBlocks.isEmpty else { return }
        if awaitingPeer, let pairingPort = port, pairingPort > 0 {
            lanBeacon?.sendAnnounce(
                LanDiscoveryAdvertisement(purpose: .pairing, tcpPort: pairingPort, name: Self.localDeviceName()),
                toHost: remoteHost,
                port: remotePort
            )
            return
        }
        guard !busy, !hasAttempt || snapshot?.phase == .closed else { return }
        guard !peers.contains(where: { $0.deviceID == sender }) else { return }
        let now = NativePairingClock.milliseconds
        if let blockedUntil = rejectedPairWakeCooldown[sender], now < blockedUntil { return }
        if let lastSender = lastPairWakeBySender[sender], now &- lastSender < 8_000 { return }
        if now &- lastPairWakeGlobalAt < 4_000 { return }
        lastPairWakeGlobalAt = now
        lastPairWakeBySender[sender] = now
        DFLog.info("devices", "pairing wake received peer#\(DFLog.tag(sender.spkiSHA256))")
        Task { @MainActor [weak self] in
            guard let self, !self.stopping, self.connectionBlocks.isEmpty else { return }
            if self.snapshot?.phase == .closed { await self.stopPairing() }
            guard !self.busy, !self.hasAttempt else { return }
            await self.beginAccepting(duration: 60_000)
            if !self.newPairingPaused, let pairingPort = self.port, pairingPort > 0 {
                self.lanBeacon?.sendAnnounce(
                    LanDiscoveryAdvertisement(purpose: .pairing, tcpPort: pairingPort, name: Self.localDeviceName()),
                    toHost: remoteHost,
                    port: remotePort
                )
            }
        }
    }

    var pairingAddresses: [(label: String, endpoint: String)] {
        guard let port, awaitingPeer else { return [] }
        return NativeNetworkInterface.ipv4Addresses().compactMap { candidate in
            guard selectedNetworkInterface.isEmpty || candidate.interface == selectedNetworkInterface else { return nil }
            let label = networkInterfaces.first { $0.name == candidate.interface }?.title ?? candidate.interface
            return (label, "\(candidate.address):\(port)")
        }
    }

    func rediscoverEndpoint(for peerID: DeviceID, hintHosts: [String] = [], hasFallback: Bool = false) async -> DiscoveredDevice? {
        guard let identity, !stopping else { return nil }
        interfaceInventory.refresh()
        let browser = NativeDiscovery(local: identity.deviceID)
        var found: DiscoveredDevice?
        var failed = false
        browser.onDevices = { devices in
            found = devices.first {
                $0.purpose == .main && $0.advertisedIdentity == peerID && $0.intendedPeer == identity.deviceID
            } ?? found
        }
        browser.onFailure = { _ in failed = true }
        browser.start()
        defer { browser.stop() }
        let probes = NetworkMeshPlanner.sanitizeHintAddresses(hintHosts + (meshHintAddressesByPeer[peerID] ?? []))
        for host in probes { browser.probeHost(host, force: true) }
        var revision = networkRevision
        let start = ContinuousClock.now
        var nextHintProbeAt = start.advanced(by: .milliseconds(400))
        let deadline = start.advanced(by: hasFallback ? .milliseconds(900) : .seconds(4))
        while found == nil, !failed, !Task.isCancelled, !stopping, ContinuousClock.now < deadline {
            if revision != networkRevision || ContinuousClock.now >= nextHintProbeAt {
                revision = networkRevision
                browser.refreshReachability()
                for host in probes { browser.probeHost(host, force: true) }
                nextHintProbeAt = ContinuousClock.now.advanced(by: .milliseconds(800))
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        // Per-interface results of the same service arrive in separate batches;
        // keep collecting briefly until the highest-priority local interface appears.
        if found != nil {
            let preferredLocalName = networkInterfaces
                .filter { !NativeNetworkInterfaces.isSystemVirtualInterface($0.name) }
                .sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
                .first?.name
            let collectDeadline = ContinuousClock.now.advanced(by: .milliseconds(200))
            while !Task.isCancelled, !stopping, ContinuousClock.now < collectDeadline {
                guard let preferredLocalName, found?.interfaces.contains(preferredLocalName) != true else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return Task.isCancelled || stopping ? nil : found
    }

    /// Automatic route: prefer verified interfaces by medium, then latency, then rank all
    /// candidate interfaces (including active Thunderbolt `bridge*` even when omitted
    /// by Bonjour), rotating on each retry with a system-route fallback slot.
    func automaticRoute(
        seenOn names: [String],
        attempt: Int,
        preferredInterfaces: [String] = []
    ) -> (binding: NativeInterfaceBinding, kind: String)? {
        var ordered: [NativeNetworkInterface] = []
        var seenOrder = Set<String>()
        for name in preferredInterfaces {
            if let matched = networkInterfaces.first(where: { $0.name == name }), seenOrder.insert(matched.name).inserted {
                ordered.append(matched)
            }
        }
        let discoveredPool = networkInterfaces
            .filter { names.contains($0.name) || $0.name.hasPrefix("bridge") }
            .sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
        let fallbackPool = discoveredPool.isEmpty
            ? networkInterfaces.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }
            : discoveredPool
        for iface in fallbackPool where seenOrder.insert(iface.name).inserted {
            ordered.append(iface)
        }
        guard !ordered.isEmpty else { return nil }
        let slot = max(0, attempt) % (ordered.count + 1)
        guard slot < ordered.count else { return nil }
        let choice = ordered[slot]
        guard let binding = try? interfaceInventory.binding(named: choice.name) else { return nil }
        return (binding, choice.kind)
    }

    /// Unpaired nearby devices advertising a pairing window; excludes already-paired peers
    /// while keeping `discoveredDevices` intact for route interface awareness.
    var nearbyAddableDevices: [DiscoveredDevice] {
        discoveredDevices.nearbyAddable(excluding: Set(peers.map(\.deviceID)))
    }

    var nearbyPairingDevices: [DiscoveredDevice] {
        discoveredDevices.filter { $0.isDiscoverableForPairing }
    }

    var canInitiatePairing: Bool {
        !newPairingPaused && !busy && !stopping && (!hasAttempt || snapshot?.phase == .closed
            || (awaitingPeer && snapshot?.peer == nil))
    }

    func interfacesSeen(for peerID: DeviceID) -> [String] {
        discoveredDevices.first { $0.purpose == .main && $0.advertisedIdentity == peerID }?.interfaces ?? []
    }

    func interfaceKind(_ name: String) -> String? {
        networkInterfaces.first { $0.name == name }?.kind
            ?? NativeNetworkInterfaces.fallbackKind(for: name)
    }

    func selectNetworkInterface(_ name: String) {
        // Saved for the next connection attempt; a live connection keeps its route until reconnect.
        guard !busy, !hasAttempt, name != selectedNetworkInterface else { return }
        guard name.isEmpty || networkInterfaces.contains(where: { $0.name == name }) else { return }
        selectedNetworkInterface = name
        if let runtime {
            var next = runtime.preferences; next.networkInterfaceName = name.isEmpty ? nil : name
            runtime.updatePreferences(next)
        }
    }

    func connectDiscovered(_ device: DiscoveredDevice) async {
        guard !busy else { return }
        let matched = discoveredDevices.first(where: { $0.id == device.id && $0.advertisedIdentity == device.advertisedIdentity && $0.purpose == device.purpose })
            ?? (device.isDiscoverableForPairing
                ? discoveredDevices.first(where: { $0.advertisedIdentity == device.advertisedIdentity && $0.isDiscoverableForPairing })
                : nil)
        guard let current = matched else { return }
        guard canInitiatePairing else { return }
        if hasAttempt { await stopPairing() }
        switch current.purpose {
        case .pairing:
            DFLog.info("devices", "pairing start via discovery")
            await begin(role: .initiator, bindHost: nil, duration: 120_000, endpoint: current.endpoint)
        case .presence:
            guard let host = current.discoveryHost, let identity else {
                error = "请在「\(current.name)」上点击「添加电脑」，然后重试。"
                return
            }
            DFLog.info("devices", "pairing wake requested")
            busy = true; error = nil; status = "正在唤醒「\(current.name)」开启配对…"
            let wokenPort = await NativeLanScanner.requestPairingWindow(
                local: identity.deviceID,
                host: host,
                peer: current.advertisedIdentity,
                beaconPort: current.beaconPort
            )
            busy = false
            guard !stopping, !Task.isCancelled else { return }
            guard let wokenPort, let nwPort = NWEndpoint.Port(rawValue: wokenPort) else {
                DFLog.warning("devices", "pairing wake timed out")
                status = ""
                error = "未能唤醒「\(current.name)」的配对窗口。请在对端点击「添加电脑」后重试。"
                return
            }
            DFLog.info("devices", "pairing wake confirmed")
            await begin(role: .initiator, bindHost: nil, duration: 120_000,
                        endpoint: .hostPort(host: NWEndpoint.Host(host), port: nwPort))
        case .main:
            guard let peer = peers.first(where: { $0.deviceID == current.advertisedIdentity }) else {
                discoveryError = "这台设备尚未配对，请先在对端开启配对。"; return
            }
            await openSession(peer, accepting: false, bindHost: nil, endpoint: current.endpoint, mode: mainTransport, automaticAddress: true)
        }
    }

    func beginAccepting(bindHost: NWEndpoint.Host? = nil, duration: UInt64 = 120_000) async {
        await begin(role: .acceptor, bindHost: bindHost, duration: duration)
    }

    func beginConnecting() async {
        guard canInitiatePairing else { return }
        if hasAttempt { await stopPairing() }
        await begin(role: .initiator, bindHost: nil, duration: 120_000)
    }

    func forgetAndResumePairing(_ peer: TrustedPeer) async {
        guard canInitiatePairing, peers.contains(peer), session(for: peer)?.mainActive != true else { return }
        await forget(peer)
        guard !Task.isCancelled, !peers.contains(where: { $0.deviceID == peer.deviceID }) else { return }
        await beginAccepting()
    }

    func begin(role: PairingRole, bindHost: NWEndpoint.Host?, duration: UInt64, endpoint: NWEndpoint? = nil) async {
        await environmentCleanup?.value
        guard !newPairingPaused else { return }
        guard connectionBlocks.isEmpty else { error = "请解锁并恢复当前用户会话后再配对。"; return }
        guard !Task.isCancelled, !busy, !stopping, node == nil, let identity else { return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPort = UInt16(remotePort.trimmingCharacters(in: .whitespacesAndNewlines))
        if role == .initiator, endpoint == nil {
            guard !address.isEmpty, address.utf8.count <= 253,
                  !NativeConnectionRoute.isIPv6Address(address),
                  !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
                  let targetPort, targetPort > 0 else {
                error = "请输入对端的 IPv4 地址或主机名和 1–65535 端口，不支持 IPv6 或网址前缀。"; return
            }
        }
        busy = true; error = nil; diagnosticError = nil; pairingRequest = nil
        decidedPairingContext = nil; pairingRole = role
        generation += 1
        let operation = generation
        defer { busy = false; preparing = nil }
        do {
            let binding = try interfaceInventory.binding(named: selectedNetworkInterface)
            let preparation = Task {
                try await NativePairingNode.open(
                    identity: identity, role: role, directory: directory, bindHost: bindHost,
                    duration: duration, localName: Self.localDeviceName(), interfaceBinding: binding
                )
            }
            preparing = preparation
            let opened = try await preparation.value
            guard operation == generation, !newPairingPaused, !stopping, !Task.isCancelled else { await opened.close(); return }
            node = opened; snapshot = opened.snapshot
            DFLog.info("devices", "pairing opened accepting=\(role == .acceptor) phase=\(opened.snapshot.phase.rawValue)")
            status = role == .acceptor ? "正在开启配对窗口…" : "正在连接对端…"
            opened.onSnapshot = { [weak self, weak opened] value in
                guard let self, self.node === opened else { return }
                if self.snapshot?.phase != value.phase || self.snapshot?.failure != value.failure {
                    DFLog.info("devices", "pairing phase=\(value.phase.rawValue) verified=\(value.localVerified) "
                        + "peerConfirmed=\(value.peerConfirmed) committed=\(value.localTrustCommitted) failed=\(value.failure != nil)")
                }
                self.snapshot = value
                if value.phase == .closed || value.localVerified || value.localTrustCommitted { self.pairingRequest = nil }
                if self.pairingRole == .acceptor, value.phase == .peerObserved, value.peerConfirmed,
                   let context = value.contextID, let name = value.peerName, self.decidedPairingContext != context {
                    self.pairingRequest = PairingRequest(contextID: context, name: name)
                    self.onPairingRequestPresented?()
                    NSApp?.activate(ignoringOtherApps: true)
                }
                if value.phase != .pairingWindow { self.port = nil; self.syncLanBeaconAdvertisements() }
                if let failure = value.failure { self.recordPairing(failure) } else { self.error = nil }
                switch value.phase {
                case .pairingWindow: break
                case .peerObserved: self.status = role == .acceptor ? "收到配对请求，请选择允许或拒绝" : "等待对端允许配对"
                case .localVerified: self.status = role == .initiator ? "已发送请求，等待对端允许" : "已允许，正在保存配对"
                case .pendingPin, .pinnedReconnect: self.status = "正在完成双向配对…"
                case .locallyCommitted: self.status = "配对已保存在本机"
                case .closed:
                    self.status = opened?.stopReason == "expired" ? "配对窗口已到期" : "配对已结束"
                    self.port = nil
                }
            }
            var committedPeer: TrustedPeer?
            opened.onLocalTrustCommitted = { [weak self, weak opened] record in
                guard let self, self.node === opened else { return }
                committedPeer = record
                if let index = self.peers.firstIndex(where: { $0.deviceID == record.deviceID }) {
                    self.peers[index] = record
                } else {
                    self.peers.append(record)
                }
                // Pairing a first computer should put its screen on the canvas
                // without a second trip through the add-screen popover. An
                // explicit scene exclusion is never overridden.
                if self.includedScreenPeers.isEmpty,
                   self.runtime?.preferences.hasExplicitScreenIncludedPeers(
                       forSceneKey: self.currentInputSceneStorageKey
                   ) != true {
                    self.addPeerToScreenLayout(record.deviceID.fingerprint)
                }
                self.broadcastNetworkMembership()
                guard role == .acceptor else { return }
                Task { [weak self, weak opened] in
                    guard let self, self.node === opened, let opened, !opened.isStopped else { return }
                    guard let session = await self.openSession(
                        record, accepting: true, bindHost: bindHost, endpoint: nil,
                        origin: .pairing(opened), mode: .automatic
                    ) else { return }
                    guard self.node === opened, !opened.isStopped, !session.mainActive else { return }
                    guard session.hasMainAttempt, let value = session.mainSnapshot?.listeningPort else {
                        DFLog.warning("devices", "配对后未能开启主监听：phase=\(session.mainSnapshot?.phase.rawValue ?? "-")")
                        if session.mainError == nil { session.reportMainError("配对已保存，但未能开启主连接端口。请重新连接。") }
                        return
                    }
                    opened.announceMainListener(port: value)
                }
            }
            opened.onMainEndpoint = { [weak self, weak opened] host, port in
                guard let self, let opened, self.node === opened, let peer = committedPeer,
                      peer.deviceID == opened.snapshot.peer else { return }
                Task { [weak self, weak opened] in
                    guard let self, let opened, self.node === opened else { return }
                    await self.openSession(
                        peer, accepting: false, bindHost: nil,
                        endpoint: .hostPort(host: host, port: NWEndpoint.Port(rawValue: port)!),
                        origin: .pairing(opened), mode: self.mainTransport, automaticAddress: true
                    )
                }
            }
            if role == .acceptor {
                let listeningPort = try await opened.startAccepting()
                guard operation == generation, !stopping else { await opened.close(); return }
                port = listeningPort; status = "等待对端连接，配对窗口最多开放 2 分钟"
                syncLanBeaconAdvertisements()
            } else if let endpoint {
                try opened.connect(endpoint: endpoint)
            } else if let targetPort {
                try opened.connect(host: NWEndpoint.Host(address), port: targetPort)
            } else {
                throw PairingError.invalidState
            }
        } catch {
            if operation == generation {
                record(error); node?.stop(); node = nil; port = nil
                if error is NetworkInterfaceError {
                    self.error = "所选网络接口已不可用。请重新选择网卡或改为自动，再发起配对。"
                }
            }
        }
    }

    func approvePairing(_ request: PairingRequest) {
        guard let node, !node.isStopped, snapshot?.contextID == request.contextID,
              pairingRequest?.contextID == request.contextID, !localTrustCommitted else { return }
        decidedPairingContext = request.contextID; pairingRequest = nil
        DFLog.info("devices", "pairing approved locally")
        node.approveLocally(contextID: request.contextID)
    }

    func rejectPairing(_ request: PairingRequest) {
        guard let node, !node.isStopped, snapshot?.contextID == request.contextID,
              pairingRequest?.contextID == request.contextID else { return }
        if let peer = snapshot?.peer {
            rejectedPairWakeCooldown[peer] = NativePairingClock.milliseconds + 60_000
        }
        decidedPairingContext = request.contextID; pairingRequest = nil
        DFLog.info("devices", "pairing rejected locally")
        node.cancelLocally()
    }

    private static let cachedLocalDeviceName: String = {
        let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        var name = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 128 { name.removeLast() }
        return PairingMessage.validDeviceName(name) ? name : "Mac"
    }()

    static func localDeviceName() -> String {
        cachedLocalDeviceName
    }

    static func localInputDisplays() throws -> [InputDisplayDescriptor] {
        try NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(number.uint32Value), bounds = CGDisplayBounds(id)
            // 虚拟屏挂在物理屏旁边，若上报进布局，对端划过那段屏幕边缘就会钻进这块看不见的屏。
            guard !RemoteVirtualDisplayManager.isDeskFuseVirtualDisplay(id) else { return nil }
            var name = screen.localizedName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(String.init).joined()
            while name.utf8.count > 128 { name.removeLast() }
            if name.isEmpty { name = "显示器" }
            return try InputDisplayDescriptor(
                id: String(id), name: name,
                bounds: .init(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height)
            )
        }
    }

    func stopPairing() async {
        generation += 1
        let old = node
        old?.stop(reason: "local-window-closed")
        await old?.close()
        if node === old {
            node = nil; snapshot = nil; port = nil; status = ""
            pairingRequest = nil; pairingRole = nil; decidedPairingContext = nil; error = nil
            syncLanBeaconAdvertisements()
        }
    }

    func cancelFromWindow() {
        stopDiscovery()
        generation += 1; node?.stop(reason: "local-window-closed")
        Task { await stopPairing() }
    }

    func session(for peer: TrustedPeer) -> DevicesPeerSession? { pool.session(for: peer.deviceID) }

    func session(forFingerprint fingerprint: String) -> DevicesPeerSession? {
        pool.ordered.first { $0.id.fingerprint == fingerprint }
    }

    func refreshSessions() {
        sessions = pool.ordered
        clipboardSyncStateChanged()
    }

    func clipboardSyncStateChanged() {
        runtime?.updateClipboardSyncDeviceCount(
            sessions.count(where: \.clipboardSyncActive),
            paused: sessions.count { $0.mainActive && $0.clipboardSyncPaused }
        )
    }

    func createSession(_ peer: TrustedPeer) -> DevicesPeerSession? {
        guard let identity else { return nil }
        let session = DevicesPeerSession(
            peer: peer,
            identity: identity,
            directory: directory,
            runtime: runtime,
            automaticReconnect: automaticReconnect,
            savedConnection: runtime?.preferences.peerConnections[peer.deviceID.fingerprint]
        )
        session.coordinator = self
        guard pool.insert(session) else {
            connectionError = "最多同时管理 \(NativePeerSessionPool.maximumSessions) 台设备。请先断开并解除一台已有设备。"
            return nil
        }
        refreshSessions()
        return session
    }

    enum SessionOrigin {
        case manual
        case mesh
        case pairing(NativePairingNode)
    }

    @discardableResult
    func openSession(_ peer: TrustedPeer, accepting: Bool, bindHost: NWEndpoint.Host?,
                     endpoint: NWEndpoint?, origin: SessionOrigin = .manual,
                     mode: MainTransportMode? = nil, listenPort: UInt16? = nil,
                     automaticAddress: Bool = false) async -> DevicesPeerSession? {
        await environmentCleanup?.value
        guard connectionBlocks.isEmpty else {
            connectionError = "请解锁并恢复当前用户会话后再连接。"; return nil
        }
        guard !stopping, identity != nil else { return nil }
        switch origin {
        case .manual:
            if node != nil, snapshot?.peer == peer.deviceID { await stopPairing() }
        case .mesh:
            // Recheck after environment cleanup, which can outlive a leave/rejoin.
            guard canStartMeshSession(for: peer) else { return nil }
        case .pairing(let owner):
            guard node === owner, !owner.isStopped, trustRemoval?.includes(peer.deviceID) != true,
                  owner.snapshot.contextID == peer.pairingContextID, owner.snapshot.localTrustCommitted else { return nil }
            // Direct pairing fixes the roles and endpoint. An earlier discovery or
            // listener cannot service this handoff, even if it has the same ID.
            if let stale = pool.session(for: peer.deviceID), !stale.mainActive {
                await stale.retire(reason: "re-paired-direct")
                guard node === owner, !owner.isStopped, !stopping, trustRemoval?.includes(peer.deviceID) != true,
                      connectionBlocks.isEmpty, pool.session(for: peer.deviceID) === stale else { return nil }
                _ = pool.remove(peer.deviceID)
                refreshSessions()
            }
        }
        let binding: NativeInterfaceBinding?
        do { binding = try interfaceInventory.binding(named: selectedNetworkInterface) }
        catch {
            recordDiagnostic(error)
            reportMainError(peer, Self.interfaceUnavailableMessage)
            return nil
        }
        let session: DevicesPeerSession
        if let existing = pool.session(for: peer.deviceID) {
            existing.update(peer: peer)
            session = existing
            if session.hasMainAttempt { return session }
        } else {
            guard let created = createSession(peer) else { return nil }
            session = created
        }
        connectionError = nil
        await session.begin(
            accepting: accepting,
            bindHost: bindHost,
            endpoint: endpoint,
            mode: mode ?? mainTransport,
            listenPort: listenPort,
            interfaceBinding: binding,
            automaticAddress: automaticAddress
        )
        refreshSessions()
        return session
    }

    func waitForConnection(to peer: TrustedPeer, bindHost: NWEndpoint.Host? = nil) async {
        await openSession(peer, accepting: true, bindHost: bindHost, endpoint: nil)
    }

    func connect(_ peer: TrustedPeer, host: String, port: String, replacingAddress: Bool = false) async {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.utf8.count <= 253,
              !NativeConnectionRoute.isIPv6Address(address),
              !address.contains(where: { $0.isWhitespace || $0.isNewline || "/\\?#@".contains($0) }),
              let value = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0 else {
            reportMainError(peer, "请输入对端的 IPv4 地址或主机名和 1–65535 端口，不支持 IPv6 或网址前缀。")
            return
        }
        if replacingAddress, let session = pool.session(for: peer.deviceID) {
            await session.changeAddress(to: .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: value)!),
                                        defaultMode: mainTransport)
            return
        }
        await openSession(
            peer, accepting: false, bindHost: nil,
            endpoint: .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: value)!),
            mode: mainTransport
        )
    }

    func reportMainError(_ peer: TrustedPeer, _ message: String) {
        if let session = pool.session(for: peer.deviceID) {
            session.reportMainError(message)
        } else {
            connectionError = message
        }
    }

    private func persistPrimaryScreenLayout() {
        guard !restoringScreenLayout, !inputLocalDisplayID.isEmpty else { return }
        for session in sessions where session.mainActive && !session.inputRemoteDisplayID.isEmpty {
            runtime?.saveScreenLayout(
                peer: session.peer.deviceID,
                layout: PeerScreenLayout(
                    localDisplayID: inputLocalDisplayID,
                    remoteDisplayID: session.inputRemoteDisplayID,
                    side: session.remoteScreenSide
                )
            )
        }
    }

    func beginMainWaiting(for peer: TrustedPeer, bindHost: NWEndpoint.Host? = nil) async {
        await waitForConnection(to: peer, bindHost: bindHost)
    }

    func beginMainConnecting(to peer: TrustedPeer) async {
        await connect(peer, host: mainHost, port: mainRemotePort)
    }

    func disconnectMain(reason: String = "local-disconnected") {
        primarySession?.disconnect(reason: reason)
    }

    func setAutomaticReconnect(_ enabled: Bool) {
        automaticReconnect = enabled
        if let runtime {
            var next = runtime.preferences; next.automaticPeerReconnect = enabled
            runtime.updatePreferences(next)
        }
    }

    func setMainTransport(_ mode: MainTransportMode) {
        mainTransport = mode
        if let runtime {
            var next = runtime.preferences; next.defaultMainTransport = mode
            runtime.updatePreferences(next)
        }
    }

    func reconnectMain() async {
        await primarySession?.reconnect()
    }

    func broadcastNetworkMembership() {
        guard !stopping, !peers.isEmpty else { return }
        var hintsByDevice = meshHintAddressesByPeer
        for session in sessions {
            let known = session.knownHintAddresses
            if !known.isEmpty {
                hintsByDevice[session.peer.deviceID] = known
            }
        }
        for session in sessions where session.networkMembershipAvailable {
            let message = NetworkMeshPlanner.outboundMessage(
                from: peers,
                excluding: session.peer.deviceID,
                hintsByDevice: hintsByDevice
            )
            guard !message.members.isEmpty else { continue }
            session.sendNetworkMembershipIfNeeded(message)
        }
    }

    func receiveNetworkMembership(_ message: NetworkMembershipMessage, from session: DevicesPeerSession) {
        guard !stopping, session.mainActive,
              peers.contains(where: { $0.deviceID == session.peer.deviceID }) else { return }
        pendingMeshDeliveries.append((sender: session.peer.deviceID, message: message))
        processPendingMeshDeliveries()
    }

    private func processPendingMeshDeliveries() {
        guard trustRemoval == nil, !pendingMeshDeliveries.isEmpty, meshSyncTask == nil else { return }
        meshSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.meshSyncTask = nil }
            while !self.stopping, self.trustRemoval == nil, !Task.isCancelled, !self.pendingMeshDeliveries.isEmpty {
                let delivery = self.pendingMeshDeliveries.removeFirst()
                await self.processNetworkMembership(
                    delivery.message,
                    from: delivery.sender
                )
            }
        }
    }

    private func processNetworkMembership(
        _ message: NetworkMembershipMessage,
        from sender: DeviceID
    ) async {
        guard !stopping, let identity,
              peers.contains(where: { $0.deviceID == sender }) else { return }
        let candidates = NetworkMeshPlanner.trustRecords(
            from: message,
            local: identity.deviceID,
            sender: sender
        )
        var addedPeers: [TrustedPeer] = []
        if newPairingPaused {
            // Keep only the latest roster on its live binding. Address hints
            // for trusted peers below continue to drive normal reconnection.
            pool.session(for: sender)?.deferredNetworkMembership = message
        } else if !candidates.isEmpty {
            do {
                let result = try await admitNetworkMembersToStore(candidates)
                guard !stopping else { return }
                // A direct commit can reach the main actor while this admission
                // is suspended. Never overwrite it with an older store snapshot.
                let known = Set(peers.map(\.deviceID))
                addedPeers = result.added.filter { !known.contains($0.deviceID) }
                if !addedPeers.isEmpty { peers.append(contentsOf: addedPeers) }
            } catch {
                recordDiagnostic(error)
                DFLog.warning("devices", "mesh store failed peer#\(DFLog.tag(sender.spkiSHA256)) errorType=\(type(of: error))")
            }
        }
        let trustedIDs = Set(peers.map(\.deviceID))
        for member in message.members where trustedIDs.contains(member.deviceID) {
            let sanitized = NetworkMeshPlanner.sanitizeHintAddresses(member.hintAddresses)
            if !sanitized.isEmpty {
                meshHintAddressesByPeer[member.deviceID] = sanitized
            }
        }
        if !addedPeers.isEmpty {
            DFLog.info("devices", "mesh admission peer#\(DFLog.tag(sender.spkiSHA256)) added=\(addedPeers.count)")
            broadcastNetworkMembership()
            loadScreenLayout()
        }
        let addedIDs = Set(addedPeers.map(\.deviceID))
        for peer in addedPeers {
            let hints = meshHintAddressesByPeer[peer.deviceID] ?? []
            Task { @MainActor [weak self] in
                await self?.ensureMeshSession(for: peer, hintAddresses: hints)
            }
        }
        for member in message.members where member.deviceID != identity.deviceID && member.deviceID != sender {
            guard !addedIDs.contains(member.deviceID),
                  let existingPeer = peers.first(where: { $0.deviceID == member.deviceID }) else { continue }
            let hints = meshHintAddressesByPeer[existingPeer.deviceID] ?? []
            if let existingSession = pool.session(for: existingPeer.deviceID) {
                guard node == nil || snapshot?.peer != existingPeer.deviceID else { continue }
                existingSession.wakeDialerIfIdle(hintAddresses: hints)
            } else if !hasRememberedConnection(existingPeer) {
                Task { @MainActor [weak self] in
                    await self?.ensureMeshSession(for: existingPeer, hintAddresses: hints)
                }
            }
        }
    }

    private func admitNetworkMembersToStore(_ candidates: [TrustedPeer]) async throws -> (all: [TrustedPeer], added: [TrustedPeer]) {
        for attempt in 0..<6 {
            if let activeNode = node, !activeNode.isStopped {
                do {
                    return try await activeNode.admitNetworkMembers(candidates)
                } catch PairingError.windowClosed {
                    // Pairing node closed concurrently; fall through to direct store lease.
                }
            }
            do {
                return try await PeerTrustAdministration.admitNetworkMembers(candidates, directory: directory)
            } catch PairingError.trustStoreBusy where attempt < 5 {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        return try await PeerTrustAdministration.admitNetworkMembers(candidates, directory: directory)
    }

    private func canStartMeshSession(for peer: TrustedPeer) -> Bool {
        meshAutoConnectEnabled && !stopping && trustRemoval?.includes(peer.deviceID) != true && connectionBlocks.isEmpty &&
            peers.contains(peer) && (node == nil || snapshot?.peer != peer.deviceID)
    }

    func ensureMeshSession(for peer: TrustedPeer, hintAddresses: [String] = []) async {
        guard canStartMeshSession(for: peer), let identity else { return }
        if let existing = pool.session(for: peer.deviceID) {
            existing.update(peer: peer)
            existing.wakeDialerIfIdle(hintAddresses: hintAddresses)
            return
        }
        guard !pool.isFull else {
            DFLog.warning("devices", "会话池已满(\(NativePeerSessionPool.maximumSessions))，暂不自动连接网络设备 peer#\(DFLog.tag(peer.deviceID.spkiSHA256))")
            return
        }
        if hasRememberedConnection(peer) {
            guard let session = createSession(peer) else { return }
            session.updateMeshHintAddresses(hintAddresses)
            if session.restoreOnLaunch {
                await session.reconnect()
            }
            return
        }
        let shouldDial = NetworkMeshPlanner.shouldDial(local: identity.deviceID, peer: peer.deviceID)
        if !shouldDial {
            DFLog.info("devices", "网络设备 peer#\(DFLog.tag(peer.deviceID.spkiSHA256)) 自动建连（本机监听等待）")
            _ = await openSession(
                peer,
                accepting: true,
                bindHost: nil,
                endpoint: nil,
                origin: .mesh,
                mode: mainTransport
            )
            return
        }
        DFLog.info("devices", "网络设备 peer#\(DFLog.tag(peer.deviceID.spkiSHA256)) 自动建连（本机发现并拨号）")
        let serviceName = NativeDiscovery.serviceName(
            identity: peer.deviceID,
            purpose: .main,
            intendedPeer: identity.deviceID
        )
        let bonjourEndpoint = NWEndpoint.service(
            name: serviceName,
            type: NativeDiscovery.serviceType,
            domain: "local.",
            interface: nil
        )
        guard let session = createSession(peer) else { return }
        session.updateMeshHintAddresses(hintAddresses)
        let binding: NativeInterfaceBinding?
        do { binding = try interfaceInventory.binding(named: selectedNetworkInterface) }
        catch {
            recordDiagnostic(error)
            return
        }
        await session.begin(
            accepting: false,
            bindHost: nil,
            endpoint: bonjourEndpoint,
            mode: mainTransport,
            interfaceBinding: binding,
            discoverFirst: true,
            persistInitialPlan: true
        )
        refreshSessions()
    }

    private func handleKnownPeerSeenOnLan(_ sender: DeviceID, host: String) {
        guard !stopping, peers.contains(where: { $0.deviceID == sender }) else { return }
        let updated = NetworkMeshPlanner.sanitizeHintAddresses([host] + (meshHintAddressesByPeer[sender] ?? []))
        if !updated.isEmpty {
            meshHintAddressesByPeer[sender] = updated
        }
        if let session = pool.session(for: sender), node == nil || snapshot?.peer != sender {
            session.wakeDialerIfIdle(hintAddresses: updated)
        }
    }

    func forget(_ peer: TrustedPeer) async {
        guard !busy else { return }
        busy = true
        trustRemoval = .peer(peer.deviceID)
        defer { busy = false; trustRemoval = nil; processPendingMeshDeliveries() }
        await meshSyncTask?.value
        meshHintAddressesByPeer.removeValue(forKey: peer.deviceID)
        if let session = pool.session(for: peer.deviceID) {
            await session.retire(reason: "local-unpaired")
            lastClosedMainSnapshot = session.mainSnapshot ?? lastClosedMainSnapshot
            _ = pool.remove(peer.deviceID)
            refreshSessions()
        }
        await stopPairing()
        do {
            peers = try await PeerTrustAdministration.forgetLocally(peer.deviceID, directory: directory)
            if let runtime {
                var next = runtime.preferences
                next.peerConnections.removeValue(forKey: peer.deviceID.fingerprint)
                next.setClipboardDirection(.both, for: peer.deviceID)
                next.removePeerFromScreenLayoutPreferences(peer.deviceID.fingerprint)
                next.inputWifiControllerRules = next.inputWifiControllerRules.filter { $0.value != peer.deviceID.fingerprint }
                runtime.updatePreferences(next)
            }
            inputEnvironmentEngine?.forgetPeer(peer.deviceID.fingerprint)
            forgetMicrophonePeerHistory(peer.deviceID.fingerprint)
            tickInputEnvironment(broadcastNow: true)
        }
        catch { record(error) }
        loadScreenLayout()
    }

    func forgetAll() async {
        guard !busy else { return }
        busy = true
        trustRemoval = .all
        defer { busy = false; trustRemoval = nil; pendingMeshDeliveries.removeAll() }
        await meshSyncTask?.value
        let currentPeers = peers
        meshHintAddressesByPeer.removeAll()
        for peer in currentPeers {
            if let session = pool.session(for: peer.deviceID) {
                await session.retire(reason: "local-unpaired")
                lastClosedMainSnapshot = session.mainSnapshot ?? lastClosedMainSnapshot
                _ = pool.remove(peer.deviceID)
            }
        }
        refreshSessions()
        await stopPairing()
        do {
            try await PeerTrustAdministration.forgetAllLocally(directory: directory)
            peers = []
            if let runtime {
                var next = runtime.preferences
                for peer in currentPeers {
                    next.peerConnections.removeValue(forKey: peer.deviceID.fingerprint)
                    next.setClipboardDirection(.both, for: peer.deviceID)
                    next.removePeerFromScreenLayoutPreferences(peer.deviceID.fingerprint)
                }
                next.inputWifiControllerRules.removeAll()
                runtime.updatePreferences(next)
            }
            for peer in currentPeers {
                inputEnvironmentEngine?.forgetPeer(peer.deviceID.fingerprint)
                forgetMicrophonePeerHistory(peer.deviceID.fingerprint)
            }
            tickInputEnvironment(broadcastNow: true)
        } catch { record(error) }
        loadScreenLayout()
    }

    func close() async {
        stopping = true; generation += 1
        gameMonitor = nil
        pointerControls.trail.setEnabled(false)
        pointerControls.stop()
        inputGeneration += 1
        pendingClipboardCapture = nil
        clipboardCaptureTask?.cancel()
        pendingMeshDeliveries.removeAll()
        meshSyncTask?.cancel()
        meshSyncTask = nil
        connectionEnvironment?.stop(); connectionEnvironment = nil
        connectionBlocks.removeAll()
        inputEnvironmentMonitor?.cancel(); inputEnvironmentMonitor = nil
        groupPauseKey.stop()
        stopFreeHandoffMonitor()
        inputEnvironmentTickTask?.cancel(); inputEnvironmentTickTask = nil
        wifiEnvironmentObserver?.stop(); wifiEnvironmentObserver = nil
        ScreenWallpaper.shared.stopMonitoring()
        microphoneUsage?.stop(); microphoneUsage = nil
        microphoneRetry?.cancel(); microphoneRetry = nil
        await mouseHardware.stopAndWait()
        stopPresenceAdvertising()
        stopDiscovery()
        interfaceInventory.stop()
        node?.stop()
        stopInput()
        await inputCleanup?.value
        for session in sessions {
            await session.retire(reason: "app-exit")
        }
        sessions = []
        await clipboardCaptureTask?.value
        clipboardCaptureTask = nil
        await loading?.value
        if let preparing, let opened = try? await preparing.value { await opened.close() }
        await stopPairing()
        await environmentCleanup?.value
        environmentCleanup = nil
        runtime?.onLocalClipboardChange = nil
        await mouseProfilesModel.close()
    }

    func sessionDidActivate(_ session: DevicesPeerSession) {
        focus(session)
        if let owner = node, snapshot?.peer == session.peer.deviceID, localTrustCommitted {
            Task {
                guard node === owner else { return }
                await stopPairing()
            }
        }
        broadcastNetworkMembership()
        tickInputEnvironment(broadcastNow: true)
        loadScreenLayout()
        autoEnableCrossingIfReady()
        microphoneDemandChanged()
    }

    func sessionDidCloseMain(_ session: DevicesPeerSession) {
        lastClosedMainSnapshot = session.mainSnapshot
        if audioPlaybackOwner === session {
            releaseAudioPlayback(session)
            microphoneNextRequest = .now
        }
        inputEnvironmentEngine?.removeOfflinePeer(session.peer.deviceID.fingerprint)
        tickInputEnvironment()
        if !inputControlling { loadScreenLayout() }
        microphoneDemandChanged()
    }

    func sessionWillCloseInput(_ session: DevicesPeerSession) {
        if controlSession === session { endInputControl() }
        releaseReceiveOwner(session)
        inputEnvironmentEngine?.removeOfflinePeer(session.peer.deviceID.fingerprint)
        tickInputEnvironment()
    }

    func remoteTopologyChanged(_ session: DevicesPeerSession) {
        focus(session)
        loadScreenLayout()
        autoEnableCrossingIfReady()
    }

    func inputTargetChanged(_ session: DevicesPeerSession) {
        guard !session.inputLeaseActive else {
            publishInputActivity()
            if freeHandoffEnabled, receiveOwner === session { synchronizeScreenLayouts() }
            return
        }
        let lostPermission = receiveOwner === session && !MacInputEnvironment.current().canPost
        releaseReceiveOwner(session)
        if lostPermission {
            try? session.setInputTargetAllowed(false)
            inputError = "本机辅助功能权限不可用，已停止接收键鼠。请在系统设置恢复权限后重新开启。"
        }
    }

    /// A background menu-bar app gets App Nap: timers and main-actor hops coalesce to ~16 ms+,
    /// which stalls input frames, lease renewals and screen crossing. Opt out while any peer exists.
    private func updateLatencyActivity() {
        if sessions.isEmpty, let activity = latencyActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyActivity = nil
        } else if !sessions.isEmpty, latencyActivity == nil {
            latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "DeskFuse 键鼠与剪贴板共享")
        }
    }

    private func publishInputActivity() {
        onInputActivityChanged?(controlSession?.inputSource?.phase == .controlling, receiveOwner?.inputLeaseActive == true)
    }

    /// Called by the input target right before it grants a remote lease.
    func admitInputReceive(_ session: DevicesPeerSession) -> Bool {
        guard !canConfigureInputLayout else { return false }
        // After unlock only the existing lease may finish on the restricted binding.
        guard !session.isLockScreenConnection || !connectionBlocks.isEmpty else { return false }
        guard shouldAllowIncomingInput(from: session) else { return false }
        if receiveOwner === session { return true }
        guard receiveOwner == nil, controlSession == nil, !startingInput, inputCleanup == nil,
              inputStackOwner == nil || inputStackOwner == .armed,
              !sessions.contains(where: { $0 !== session && $0.inputReleasePending }) else { return false }
        do {
            if inputStackLease == nil { inputStackLease = try NativeInputStackLease() }
        } catch { recordInput(error); return false }
        inputStackOwner = .receive(session.id)
        receiveOwner = session
        IOPMAssertionDeclareUserActivity("DeskFuse keyboard and mouse" as CFString,
                                         kIOPMUserActiveRemote, &displayActivityID)
        mouseHardware.refreshMXRemap()
        mouseHardware.requestLocalG502Stop()
        boundaryPoint = nil
        tickInputEnvironment()
        return true
    }

    func releaseReceiveOwner(_ session: DevicesPeerSession) {
        guard receiveOwner === session else { return }
        receiveOwner = nil
        if inputStackOwner == .receive(session.id) { inputStackOwner = screenCrossing ? .armed : nil }
        Task { await releaseInputStackIfIdle() }
        tickInputEnvironment()
        autoEnableCrossingIfReady()
    }

    func recordDiagnostic(_ error: any Error) {
        diagnosticError = String(String(describing: error).prefix(1024))
    }

    func recordDiagnostic(_ value: String) {
        diagnosticError = String(value.prefix(1024))
    }

    func attachMouseProfiles(_ session: DevicesPeerSession) {
        if let profiles = session.mouseProfiles { mouseProfilesModel.register(profiles) }
        if mouseProfileSession == nil || mouseProfileSession?.mainActive != true || mouseProfileSession === session {
            mouseProfileSession = session
            mouseProfilesModel.attach(session.mouseProfiles)
        }
    }

    func detachMouseProfiles(_ session: DevicesPeerSession) {
        if let profiles = session.mouseProfiles { mouseProfilesModel.unregister(profiles) }
        guard mouseProfileSession === session else { return }
        mouseProfileSession = sessions.first { $0 !== session && $0.mouseProfiles?.isStopped == false }
        mouseProfilesModel.attach(mouseProfileSession?.mouseProfiles)
    }

    func focus(_ session: DevicesPeerSession?) {
        guard let session else { return }
        mouseProfileSession = session
        mouseProfilesModel.attach(session.mouseProfiles)
    }

    func reserveAudioPlayback(_ session: DevicesPeerSession, enabling: Bool) -> Bool {
        guard enabling else { return true }
        if let owner = audioPlaybackOwner, owner !== session {
            session.reportAudio("本机虚拟麦克风正在由“\(owner.peer.name)”接收。请先停止那边，再开启这台设备的接收。")
            return false
        }
        audioPlaybackOwner = session
        return true
    }

    func releaseAudioPlayback(_ session: DevicesPeerSession) {
        if audioPlaybackOwner === session { audioPlaybackOwner = nil }
    }

    func audioStateChanged(_ session: DevicesPeerSession) {
        if session.audioSnapshot?.capture == .active || session.audioSnapshot?.playback == .active {
            recordMicrophonePeerUsed(session.peer.deviceID.fingerprint)
        }
        if session.audioSnapshot?.playback == nil, audioPlaybackOwner === session {
            audioPlaybackOwner = nil
            microphoneDemandChanged()
        }
    }

    func orderedOnlineMicrophoneSessions(forProvider: Bool) -> [DevicesPeerSession] {
        let online = sessions.filter(\.mainActive)
        guard !online.isEmpty else { return [] }
        let activeID: String? = if forProvider {
            online.first(where: { $0.audioSnapshot?.capture != nil })?.peer.deviceID.fingerprint
        } else {
            (audioPlaybackOwner.flatMap { $0.mainActive ? $0 : nil }
                ?? online.first(where: { $0.audioSnapshot?.playback != nil }))?.peer.deviceID.fingerprint
        }
        let preferredID = forProvider ? nil : UserDefaults.standard.string(forKey: Self.microphoneSourceKey)
        let orderedIDs = OnlinePeerRecencySelector.order(
            onlineIDs: online.map(\.peer.deviceID.fingerprint),
            activeID: activeID,
            preferredID: preferredID,
            recentIDs: microphoneRecentPeerIDs
        )
        let byID = Dictionary(uniqueKeysWithValues: online.map { ($0.peer.deviceID.fingerprint, $0) })
        return orderedIDs.compactMap { byID[$0] }
    }

    func recordMicrophonePeerUsed(_ fingerprint: String) {
        guard !fingerprint.isEmpty else { return }
        var next = microphoneRecentPeerIDs.filter { $0 != fingerprint }
        next.insert(fingerprint, at: 0)
        if next.count > 16 {
            next = Array(next.prefix(16))
        }
        if next != microphoneRecentPeerIDs {
            microphoneRecentPeerIDs = next
            UserDefaults.standard.set(next, forKey: Self.microphoneRecentPeersKey)
        }
    }

    func selectMicrophoneSourcePeer(_ fingerprint: String) {
        guard !fingerprint.isEmpty else { return }
        UserDefaults.standard.set(fingerprint, forKey: Self.microphoneSourceKey)
        recordMicrophonePeerUsed(fingerprint)
        sessionForFingerprint(fingerprint)?.clearAudioError()
        microphoneNextRequest = .now
        lastMicrophoneAttemptPeerID = nil
        microphoneDemandChanged()
    }

    func retryMicrophonePlayback(for session: DevicesPeerSession?) {
        session?.clearAudioError()
        microphoneNextRequest = .now
        lastMicrophoneAttemptPeerID = nil
        microphoneDemandChanged()
    }

    private func forgetMicrophonePeerHistory(_ fingerprint: String) {
        if UserDefaults.standard.string(forKey: Self.microphoneSourceKey) == fingerprint {
            UserDefaults.standard.removeObject(forKey: Self.microphoneSourceKey)
        }
        let filtered = microphoneRecentPeerIDs.filter { $0 != fingerprint }
        if filtered != microphoneRecentPeerIDs {
            microphoneRecentPeerIDs = filtered
            UserDefaults.standard.set(filtered, forKey: Self.microphoneRecentPeersKey)
        }
    }

    private func startMicrophoneUsage() {
        guard microphoneUsage == nil else { return }
        let observer = NativeVirtualMicrophoneUsageObserver { [weak self] inUse in
            guard let self else { return }
            self.microphoneInUse = inUse
            self.microphoneDemandChanged()
        }
        microphoneUsage = observer
        observer.start()
    }

    func remoteControlFeatureChanged() {
        let enabled = runtime?.preferences.isFeatureEnabled(.remoteControl) ?? true
        if !enabled {
            RemoteWindowManager.shared.closeAll()
            RemoteHostParkedStreams.shared.destroyAll()
        }
        for session in sessions {
            session.applyRemoteControlPolicy()
        }
    }

    /// Receives remote audio exactly while an app reads the virtual microphone;
    /// the source is the selected online Mac, falling back to the most recent
    /// or first ready online peer.
    func microphoneDemandChanged() {
        for session in sessions { session.applyAudioPolicy() }
        let wanted = !stopping && microphoneInUse && microphoneEnabled
        guard wanted else {
            microphoneRetry?.cancel(); microphoneRetry = nil
            // Back off failures only within one continuous reader demand.
            // The next app opening the mic should be served immediately.
            lastMicrophoneAttemptPeerID = nil
            audioPlaybackOwner?.stopAudio(.playback)
            return
        }
        let source = microphoneSourceSession
        if let owner = audioPlaybackOwner {
            if owner === source { return }
            releaseAudioPlayback(owner)
            owner.stopAudio(.playback)
        }
        guard let source else { return }
        let sourceFP = source.peer.deviceID.fingerprint
        let switchedPeer = lastMicrophoneAttemptPeerID != sourceFP
        let wait = switchedPeer ? .zero : (microphoneNextRequest - .now)
        guard wait <= .zero else {
            guard microphoneRetry == nil else { return }
            microphoneRetry = Task { [weak self] in
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self else { return }
                self.microphoneRetry = nil
                self.microphoneDemandChanged()
            }
            return
        }
        // At most one attempt per 3 s for the same source, so a rejecting or
        // absent source never floods Control, while peer switches act immediately.
        lastMicrophoneAttemptPeerID = sourceFP
        microphoneNextRequest = .now + .seconds(3)
        Task { [weak self] in
            guard let self, !self.stopping, self.microphoneInUse, self.microphoneEnabled,
                  self.microphoneSourceSession === source, self.audioPlaybackOwner == nil else { return }
            await source.requestAudio(.playback)
            self.microphoneDemandChanged()
        }
    }

    func refreshAudioDevices() {
        let devices = NativeAudioCapture.inputDevices()
        audioDevices = devices
        if !audioDeviceUID.isEmpty, !devices.isEmpty,
           !devices.contains(where: { $0.uid == audioDeviceUID }) {
            audioDeviceUID = ""
        }
    }

    func refreshVirtualMicrophone() {
        microphoneUsage?.stop()
        microphoneUsage?.start()
        refreshAudioDevices()
    }

    private func selectAudioInput() {
        for session in sessions { session.selectAudioInput(audioDeviceUID.isEmpty ? nil : audioDeviceUID) }
    }

    func requestMicrophonePermission() async {
        _ = await NativeAudioCapture.requestMicrophonePermission()
        microphoneDemandChanged()
        if NativeAudioCapture.microphonePermission != .authorized {
            connectionError = "麦克风权限未授予，请在系统设置中检查。"
        }
    }

    func sessionForFingerprint(_ fingerprint: String) -> DevicesPeerSession? {
        sessions.first { $0.peer.deviceID.fingerprint == fingerprint }
    }

    static func openInputPermissions(monitoring: Bool = false) {
        PermissionCoordinator.shared.requestPermission(monitoring ? .inputMonitoring : .accessibility)
    }

    /// Snapshot at export time, not a reconstruction of permissions at the drop.
    func logFileDragSnapshot() {
        DFLog.fileDrag(.local, nil, "input-state",
                       "monitor=\(boundaryMonitor != nil) freeHandoff=\(freeHandoffEnabled) crossing=\(screenCrossing) " +
                       "sharingMouse=\(sharesLocalMouse) paused=\(inputEmergencyPaused) blocked=\(!connectionBlocks.isEmpty) " +
                       "controlling=\(inputControlling) receiving=\(receiveOwner != nil) phase=\(inputPhase.rawValue) " +
                       "lastStage=\(fileDragSource.lastStage.rawValue) access=\(fileDragAccessIssue?.rawValue ?? "none")")
        for (index, session) in sessions.enumerated() { session.logFileDragSnapshot(index: index) }
    }

    func diagnostics(includeDetails: Bool = true) -> String {
        var lines = [
            DeskFuseSupport.environment(includePID: includeDetails),
            DeskFuseSupport.permissionSummary,
            "component=devices",
            "phase=\(snapshot?.phase.rawValue ?? "idle")",
            "main_phase=\(mainSnapshot?.phase.rawValue ?? "idle")",
            "main_transport=\(mainSnapshot?.transport.rawValue ?? "none")",
            "locally_saved=\(localTrustCommitted)",
            "known_peers=\(peers.count)",
            "sessions=\(sessions.count)/\(NativePeerSessionPool.maximumSessions)",
            "control_peer_active=\(controlSession != nil)",
            "input_lease_phase=\(inputPhase.rawValue)",
            "file_drag_access_issue=\(fileDragAccessIssue?.rawValue ?? "none")",
            "file_drag_last_stage=\(fileDragSource.lastStage.rawValue)",
            "receive_peer_active=\(receiveOwner != nil)",
            "clipboard_receive=\(receiveClipboard)",
            "local_wallpapers=\(ScreenWallpaper.shared.previews.count)",
        ]
        if includeDetails {
            lines.append("selected_interface=\(selectedNetworkInterface.isEmpty ? "automatic" : selectedNetworkInterface)")
            lines.append("error=\(diagnosticError ?? "none")")
            if let error = mouseProfilesModel.error { lines.append("mouse_profile_error=\(error)") }
            if let error = mouseHardware.message { lines.append("mouse_hardware_status=\(error)") }
        }
        for (index, session) in sessions.enumerated() {
            lines.append("peer_\(index)_main=\(session.mainSnapshot?.phase.rawValue ?? "idle")")
            lines.append("peer_\(index)_transport=\(session.mainSnapshot?.transport.rawValue ?? "none")")
            lines.append("peer_\(index)_input_receiving=\(session.inputReceiving)")
            lines.append("peer_\(index)_file_drag=\(session.fileDragAvailable) receiving_files=\(session.receiveFiles)")
            lines.append("peer_\(index)_clipboard_receive=\(session.receiveClipboard)")
            lines.append("peer_\(index)_control_phase=\(session.controlPhase.rawValue)")
            lines.append("peer_\(index)_receive_lease=\(session.inputLeaseActive)")
            lines.append("peer_\(index)_layout_sync=\(session.screenLayoutSyncAvailable)")
            lines.append("peer_\(index)_layout_included=\(isPeerIncludedInScreenLayout(session.id.fingerprint))")
            lines.append("peer_\(index)_layout_pending=\(session.pendingScreenLayout != nil)")
            lines.append("peer_\(index)_layout_displays=\(routingLayout?.displays(of: session.id.fingerprint).count ?? 0)")
            lines.append("peer_\(index)_remote_wallpapers=\(session.inputRemoteWallpapers.count)")
            if includeDetails { lines.append("peer_\(index)_error=\(session.mainError ?? "none")") }
        }
        return lines.joined(separator: "\n") + "\n\n"
    }

    func record(_ value: any Error) { recordPairing(String(describing: value)) }

    func recordPairing(_ value: String) {
        diagnosticError = String(value.prefix(1024))
        if value.contains("alreadyKnown") {
            error = "这台设备已有配对记录。请先查看已保存设备；需要重配时使用明确的“解除配对”。"
        } else if value.contains("trustStoreBusy") {
            error = "另一个配对窗口正在使用设备记录。结束该窗口后再试。"
        } else if value.contains("expired") {
            error = "配对窗口已到期。重新发起请求后，在对端允许即可。"
        } else {
            error = "配对未能完成。请确认对端仍在等待，地址和端口正确，然后重试。"
        }
    }
}
