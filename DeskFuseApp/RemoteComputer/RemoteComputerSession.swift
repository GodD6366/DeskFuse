import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
struct RemoteViewerCallbacks {
    var onSurface: (RemoteSurfaceMetadata) -> Void
    var onVideoFrame: (RemoteStreamFrame) -> Void
    var onCursor: (RemoteCursorKind) -> Void
    var onCrossAppActivated: (RemoteCrossAppHint) -> Void
    var onAppWindowDragged: () -> Void = {}
    var onFailure: (String, RemoteFailureCode) -> Void
    var onStopped: () -> Void
}

/// Process-wide 30-second grace-period park for host virtual-display sessions after
/// unexpected network drops. Lets a fast peer reconnect resume the exact virtual display
/// without flicker or window scatter, while guaranteeing deterministic window restoration
/// and virtual-display destruction on timeout or app termination.
@MainActor
final class RemoteHostParkedStreams {
    static let shared = RemoteHostParkedStreams()

    struct Entry {
        let sessionID: UUID
        let peerID: DeviceID
        let kind: RemoteViewKind
        let appKey: String?
        let stream: RemoteCaptureStreamSession
        let cleanupTask: Task<Void, Never>
    }

    private var entries: [UUID: Entry] = [:]
    private let gracePeriod: Duration = .seconds(30)

    private init() {}

    func park(
        sessionID: UUID,
        peerID: DeviceID,
        kind: RemoteViewKind,
        appKey: String?,
        stream: RemoteCaptureStreamSession,
        onExpired: @escaping @MainActor (UUID) -> Void
    ) {
        if let old = entries.removeValue(forKey: sessionID) {
            old.cleanupTask.cancel()
            Task { await old.stream.stop(restoreWindows: true) }
        }
        Task { await stream.setPaused(true) }
        let task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: self?.gracePeriod ?? .seconds(30)) } catch { return }
            guard let self, let expired = self.entries.removeValue(forKey: sessionID) else { return }
            await expired.stream.stop(restoreWindows: true)
            onExpired(sessionID)
        }
        entries[sessionID] = Entry(
            sessionID: sessionID,
            peerID: peerID,
            kind: kind,
            appKey: appKey,
            stream: stream,
            cleanupTask: task
        )
    }

    func claim(sessionID: UUID, peerID: DeviceID) -> RemoteCaptureStreamSession? {
        if let direct = entries.removeValue(forKey: sessionID), direct.peerID == peerID {
            direct.cleanupTask.cancel()
            return direct.stream
        }
        return nil
    }

    func evict(peerID: DeviceID, appKey: String) {
        let matching = entries.filter { $0.value.peerID == peerID && $0.value.appKey == appKey }
        for (id, entry) in matching {
            entries.removeValue(forKey: id)
            entry.cleanupTask.cancel()
            Task { await entry.stream.stop(restoreWindows: true) }
        }
    }

    func destroy(for peerID: DeviceID) {
        let matching = entries.filter { $0.value.peerID == peerID }
        for (id, entry) in matching {
            entries.removeValue(forKey: id)
            entry.cleanupTask.cancel()
            Task { await entry.stream.stop(restoreWindows: true) }
        }
    }

    func destroyAll() {
        let all = Array(entries.values)
        entries.removeAll()
        for entry in all {
            entry.cleanupTask.cancel()
            Task { await entry.stream.stop(restoreWindows: true) }
        }
    }
}

/// Per-peer bidirectional remote desktop (physical + virtual display) & remote application
/// (dedicated per-app `CGVirtualDisplay`) session multiplexer running over the isolated
/// `.remoteView` data stream on `NativeMainNode`.
@MainActor
final class RemoteComputerSession: ObservableObject {
    let peerID: DeviceID
    let peerName: String

    @Published private(set) var displays: [RemoteDisplayInfo] = []
    @Published private(set) var applications: [RemoteAppInfo] = []
    @Published private(set) var loadingDisplays = false
    @Published private(set) var loadingApplications = false
    @Published private(set) var displaysNotice: String?
    @Published private(set) var applicationsNotice: String?
    @Published private(set) var lastDisplaysUpdatedAt: Date?
    @Published private(set) var sharing = false
    @Published private(set) var sharingCount = 0
    @Published private(set) var sharingPaused = false
    @Published private(set) var featureEnabled: Bool

    var notice: String? { displaysNotice ?? applicationsNotice }

    private var allowsHostSharing: Bool { featureEnabled && !sharingPaused }
    private var hostRequestsBlockedReason: String? {
        if !featureEnabled {
            return "对方已关闭远程控制功能。"
        }
        if sharingPaused {
            return "对方已暂停远程共享。"
        }
        return nil
    }

    private weak var main: NativeMainNode?
    private let catalog = RemoteApplicationCatalog()
    private let injector = RemoteHostInputInjector()
    private let sleepGuard = RemoteHostSleepGuard()
    private var decoder = RemoteViewDecoder()

    private var viewerCallbacks: [UUID: RemoteViewerCallbacks] = [:]
    private var hostStreams: [UUID: RemoteCaptureStreamSession] = [:]
    private var hostStreamKinds: [UUID: RemoteViewKind] = [:]
    private var hostStreamAppKeys: [UUID: String] = [:]
    private var hostCursorTask: Task<Void, Never>?
    private var lastReportedCursor: RemoteCursorKind = .arrow

    // Cross-app activation tracking (detects links/Finder reveals launched from an active remote app)
    private var workspaceObserver: NSObjectProtocol?
    private var lastInteractedSessionID: UUID?
    private var lastInteractedAt: CFAbsoluteTime = 0
    private var lastCrossAppHintAt: [String: CFAbsoluteTime] = [:]

    private var pendingDisplayRequestID: UUID?
    private var pendingAppRequestID: UUID?
    private var listTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var reopenTask: Task<Void, Never>?

    private struct OutgoingControl {
        let packet: RemoteControlPacket
        let coalescingSessionID: UUID?
    }
    private var controlQueue: [OutgoingControl] = []
    private var videoOutbox = RemoteVideoOutbox(maxPendingPerSession: 4)
    private var lastKeyFrameRequestAt: [UUID: CFAbsoluteTime] = [:]
    private var writerTask: Task<Void, Never>?

    private static let maximumDesktopHostStreams = 2
    private static let maximumControlQueue = 256

    var hasActiveStreams: Bool { !viewerCallbacks.isEmpty || !hostStreams.isEmpty }
    var isConnected: Bool { main?.supportsRemoteView == true }
    var isWindowsHost: Bool { main?.windowsRdpPort != nil }
    var supportsVirtualDisplay: Bool { !isWindowsHost }
    var roundTripMilliseconds: UInt64? { main?.controlRoundTripMilliseconds }

    init(peerID: DeviceID, peerName: String, main: NativeMainNode, featureEnabled: Bool = true) {
        self.peerID = peerID
        self.peerName = peerName
        self.main = main
        self.featureEnabled = featureEnabled
        main.onViewReady = { [weak self] in self?.handleViewReady() }
        main.onViewReadable = { [weak self] in try self?.readAvailable() }
        main.onViewClosed = { [weak self] in self?.handleStreamClosed() }
        injector.onApplicationInteraction = { [weak self] sessionID, _ in
            Task { @MainActor [weak self] in
                self?.lastInteractedSessionID = sessionID
                self?.lastInteractedAt = CFAbsoluteTimeGetCurrent()
            }
        }
    }

    // MARK: - Catalog Discovery

    func refreshDisplays() {
        guard ensureStreamPrepared(forDisplays: true) else { return }
        let requestID = UUID()
        pendingDisplayRequestID = requestID
        loadingDisplays = true
        displaysNotice = nil
        enqueueControl(.listDisplays(requestID: requestID))
        scheduleListTimeout(requestID: requestID, isDesktop: true)
    }

    func refreshApplications() {
        guard ensureStreamPrepared(forDisplays: false) else { return }
        let requestID = UUID()
        pendingAppRequestID = requestID
        loadingApplications = true
        applicationsNotice = nil
        enqueueControl(.listApplications(requestID: requestID))
        scheduleListTimeout(requestID: requestID, isDesktop: false)
    }

    func appInfo(for hint: RemoteCrossAppHint) -> RemoteAppInfo {
        if let bundle = hint.bundleIdentifier?.lowercased(),
           let existing = applications.first(where: { $0.bundleIdentifier?.lowercased() == bundle }) {
            return existing
        }
        if let id = hint.appID,
           let existing = applications.first(where: { $0.id == id }) {
            return existing
        }
        return RemoteAppInfo(
            id: hint.appID ?? UUID(),
            name: hint.appName,
            bundleIdentifier: hint.bundleIdentifier,
            processID: hint.processID,
            category: nil,
            windowCount: 1,
            iconPNG: nil
        )
    }

    // MARK: - Viewer Session Lifecycle

    func startDesktopSession(
        sessionID: UUID,
        displayID: UInt32,
        quality: RemoteQualityPreset,
        callbacks: RemoteViewerCallbacks
    ) {
        guard featureEnabled else {
            callbacks.onFailure("远程控制功能已关闭，请在设置中开启。", .generic)
            return
        }
        viewerCallbacks[sessionID] = callbacks
        guard ensureStreamPrepared() else {
            callbacks.onFailure("远程画面通道尚未就绪，请检查设备连接。", .generic)
            return
        }
        DFLog.info("remote", "viewer request desktop session=\(DFLog.tag(sessionID.uuidString)) quality=\(quality.rawValue)")
        enqueueControl(.startDesktop(sessionID: sessionID, displayID: displayID, quality: quality))
    }

    func startVirtualDesktopSession(
        sessionID: UUID,
        width: Int,
        height: Int,
        scaleFactor: Double,
        quality: RemoteQualityPreset,
        callbacks: RemoteViewerCallbacks
    ) {
        guard featureEnabled else {
            callbacks.onFailure("远程控制功能已关闭，请在设置中开启。", .generic)
            return
        }
        viewerCallbacks[sessionID] = callbacks
        guard ensureStreamPrepared() else {
            callbacks.onFailure("远程画面通道尚未就绪，请检查设备连接。", .generic)
            return
        }
        DFLog.info("remote", "viewer request virtual desktop session=\(DFLog.tag(sessionID.uuidString)) quality=\(quality.rawValue)")
        enqueueControl(.startVirtualDesktop(
            sessionID: sessionID,
            width: width,
            height: height,
            scaleFactor: scaleFactor,
            quality: quality
        ))
    }

    func startApplicationSession(
        sessionID: UUID,
        appID: UUID,
        bundleIdentifier: String?,
        clientMaxWidth: Int,
        clientMaxHeight: Int,
        scaleFactor: Double,
        showsMenuBar: Bool,
        quality: RemoteQualityPreset,
        callbacks: RemoteViewerCallbacks
    ) {
        guard featureEnabled else {
            callbacks.onFailure("远程控制功能已关闭，请在设置中开启。", .generic)
            return
        }
        viewerCallbacks[sessionID] = callbacks
        guard ensureStreamPrepared() else {
            callbacks.onFailure("远程画面通道尚未就绪，请检查设备连接。", .generic)
            return
        }
        DFLog.info("remote", "viewer request application session=\(DFLog.tag(sessionID.uuidString)) quality=\(quality.rawValue)")
        enqueueControl(.startApplication(
            sessionID: sessionID,
            appID: appID,
            bundleIdentifier: bundleIdentifier,
            clientMaxWidth: clientMaxWidth,
            clientMaxHeight: clientMaxHeight,
            scaleFactor: scaleFactor,
            showsMenuBar: showsMenuBar,
            quality: quality
        ))
    }

    func switchDisplay(sessionID: UUID, displayID: UInt32) {
        enqueueControl(.switchDisplay(sessionID: sessionID, displayID: displayID))
    }

    func focusAppWindow(sessionID: UUID, windowID: UInt32) {
        enqueueControl(.focusAppWindow(sessionID: sessionID, windowID: windowID))
    }

    func activateOrNewWindow(sessionID: UUID) {
        enqueueControl(.activateOrNewWindow(sessionID: sessionID))
    }

    func resizeVirtualDisplay(sessionID: UUID, width: Int, height: Int, scaleFactor: Double) {
        enqueueControl(.resizeVirtualDisplay(
            sessionID: sessionID,
            width: width,
            height: height,
            scaleFactor: scaleFactor
        ))
    }

    func setMenuBarVisible(sessionID: UUID, visible: Bool) {
        enqueueControl(.setMenuBarVisible(sessionID: sessionID, visible: visible))
    }

    func setStreamPaused(sessionID: UUID, paused: Bool) {
        enqueueControl(.setStreamPaused(sessionID: sessionID, paused: paused))
    }

    func updateQuality(sessionID: UUID, quality: RemoteQualityPreset) {
        enqueueControl(.updateQuality(sessionID: sessionID, quality: quality))
    }

    func requestKeyFrame(sessionID: UUID) {
        enqueueControl(.requestKeyFrame(sessionID: sessionID))
    }

    func focusWindow(sessionID: UUID) {
        enqueueControl(.focusWindow(sessionID: sessionID))
    }

    func sendMouse(sessionID: UUID, event: RemoteMouseEvent) {
        let coalesceID = (event.action == .move) ? sessionID : nil
        enqueueControl(.mouse(sessionID: sessionID, event: event), coalescingMoveSession: coalesceID)
    }

    func sendScroll(sessionID: UUID, event: RemoteScrollEvent) {
        enqueueControl(.scroll(sessionID: sessionID, event: event))
    }

    func sendKey(sessionID: UUID, event: RemoteKeyEvent) {
        enqueueControl(.key(sessionID: sessionID, event: event))
    }

    func sendTextCommit(sessionID: UUID, text: String) {
        guard !text.isEmpty else { return }
        enqueueControl(.textCommit(sessionID: sessionID, text: text))
    }

    func sendSystemShortcut(sessionID: UUID, shortcut: RemoteSystemShortcut) {
        enqueueControl(.systemShortcut(sessionID: sessionID, shortcut: shortcut))
    }

    func releaseInput(sessionID: UUID) {
        enqueueControl(.releaseInput(sessionID: sessionID))
    }

    func stopViewerSession(sessionID: UUID) {
        let existed = viewerCallbacks.removeValue(forKey: sessionID) != nil
        if existed {
            DFLog.info("remote", "viewer stopped session=\(DFLog.tag(sessionID.uuidString))")
            enqueueControl(.releaseInput(sessionID: sessionID))
            enqueueControl(.stop(sessionID: sessionID))
        }
    }

    // MARK: - Host Local Sharing Controls

    func stopSharing() {
        sharingPaused = true
        let activeIDs = Array(hostStreams.keys)
        for id in activeIDs {
            enqueueControl(.failure(sessionID: id, message: "对方已停止远程共享。", code: .generic))
        }
        RemoteHostParkedStreams.shared.destroy(for: peerID)
        stopAllHostStreams()
    }

    func allowSharing() {
        sharingPaused = false
    }

    func setFeatureEnabled(_ enabled: Bool) {
        guard featureEnabled != enabled else { return }
        featureEnabled = enabled
        if !enabled {
            cancelListTimeouts()
            loadingDisplays = false
            loadingApplications = false
            let pendingViewerSessions = Array(viewerCallbacks)
            viewerCallbacks.removeAll()
            for (sessionID, cb) in pendingViewerSessions {
                enqueueControl(.releaseInput(sessionID: sessionID))
                enqueueControl(.stop(sessionID: sessionID))
                cb.onStopped()
            }
            let activeIDs = Array(hostStreams.keys)
            for id in activeIDs {
                enqueueControl(.failure(sessionID: id, message: "对方已关闭远程控制功能。", code: .generic))
            }
            RemoteHostParkedStreams.shared.destroy(for: peerID)
            stopAllHostStreams()
            injector.releaseAll()
        }
    }

    func disconnect(parkVirtualDisplaysForReconnect: Bool = true) {
        reopenTask?.cancel()
        reopenTask = nil
        cancelListTimeouts()
        loadingDisplays = false
        loadingApplications = false
        let callbacks = Array(viewerCallbacks.values)
        viewerCallbacks.removeAll()
        for cb in callbacks {
            cb.onFailure("与「\(peerName)」的连接已断开。", .generic)
        }
        if parkVirtualDisplaysForReconnect {
            parkAllHostStreamsForReconnect()
        } else {
            RemoteHostParkedStreams.shared.destroy(for: peerID)
            stopAllHostStreams()
        }
        injector.releaseAll()
        writerTask?.cancel()
        writerTask = nil
        controlQueue.removeAll()
        videoOutbox.removeAll()
        decoder = RemoteViewDecoder()
        main = nil
        let disconnectMessage = "远程画面通道已断开，请重新连接设备。"
        displaysNotice = disconnectMessage
        applicationsNotice = disconnectMessage
    }

    // MARK: - Stream Lifecycle

    private func ensureStreamPrepared(forDisplays: Bool? = nil) -> Bool {
        guard featureEnabled else {
            let message = "远程控制功能已关闭，请在设置中开启。"
            switch forDisplays {
            case true: displaysNotice = message
            case false: applicationsNotice = message
            case nil:
                displaysNotice = message
                applicationsNotice = message
            }
            return false
        }
        guard let main, main.supportsRemoteView else {
            let message = "设备尚未建立远程通道，请重新连接设备。"
            switch forDisplays {
            case true: displaysNotice = message
            case false: applicationsNotice = message
            case nil:
                displaysNotice = message
                applicationsNotice = message
            }
            return false
        }
        if !main.isViewOpen {
            try? main.prepareView()
        }
        return true
    }

    private func handleViewReady() {
        reopenTask?.cancel()
        reopenTask = nil
        if (!controlQueue.isEmpty || !videoOutbox.isEmpty), writerTask == nil {
            writerTask = Task { [weak self] in await self?.pumpOutgoing() }
        }
    }

    private func handleStreamClosed() {
        DFLog.warning("remote", "channel closed viewers=\(viewerCallbacks.count) hosted=\(hostStreams.count)")
        cancelListTimeouts()
        let wasLoadingDisplays = loadingDisplays
        let wasLoadingApplications = loadingApplications
        loadingDisplays = false
        loadingApplications = false

        let callbacks = Array(viewerCallbacks.values)
        viewerCallbacks.removeAll()
        for cb in callbacks {
            cb.onFailure("远程画面通道已中断，请点击重新连接。", .generic)
        }
        // Keep virtual displays alive for 30s grace period on unexpected stream drops.
        parkAllHostStreamsForReconnect()
        injector.releaseAll()
        writerTask?.cancel()
        writerTask = nil
        controlQueue.removeAll()
        videoOutbox.removeAll()
        decoder = RemoteViewDecoder()
        if wasLoadingDisplays {
            displaysNotice = "远程画面通道已中断，请点击刷新重试。"
        }
        if wasLoadingApplications {
            applicationsNotice = "远程画面通道已中断，请点击刷新重试。"
        }

        if let main, main.isActive, main.supportsRemoteView, main.isMainInitiator {
            reopenTask?.cancel()
            reopenTask = Task { @MainActor [weak self, weak main] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, let main, self.main === main, main.isActive, !main.isViewOpen else { return }
                try? main.prepareView()
            }
        }
    }

    // MARK: - Outgoing Priority Pump

    private func enqueueControl(_ packet: RemoteControlPacket, coalescingMoveSession: UUID? = nil) {
        guard main != nil else { return }
        if case let .failure(sessionID, _, code) = packet {
            DFLog.warning("remote", "host failure session=\(DFLog.tag(sessionID.uuidString)) code=\(code.rawValue)")
        }
        if let sid = coalescingMoveSession,
           let lastIndex = controlQueue.indices.last,
           controlQueue[lastIndex].coalescingSessionID == sid {
            controlQueue[lastIndex] = OutgoingControl(packet: packet, coalescingSessionID: sid)
        } else {
            if controlQueue.count >= Self.maximumControlQueue {
                if let moveIdx = controlQueue.firstIndex(where: { $0.coalescingSessionID != nil }) {
                    controlQueue.remove(at: moveIdx)
                } else {
                    controlQueue.removeFirst()
                }
            }
            controlQueue.append(OutgoingControl(packet: packet, coalescingSessionID: coalescingMoveSession))
        }
        startWriterIfNeeded()
    }

    private func enqueueVideoFrame(_ frame: RemoteStreamFrame) {
        guard main != nil else { return }
        if videoOutbox.enqueue(frame) {
            let now = CFAbsoluteTimeGetCurrent()
            let last = lastKeyFrameRequestAt[frame.sessionID] ?? 0
            if now - last >= 0.65 {
                lastKeyFrameRequestAt[frame.sessionID] = now
                hostStreams[frame.sessionID]?.requestKeyFrame()
            }
        }
        startWriterIfNeeded()
    }

    private func startWriterIfNeeded() {
        guard writerTask == nil else { return }
        writerTask = Task { [weak self] in await self?.pumpOutgoing() }
    }

    private func nextOutgoingData() -> Data? {
        if !controlQueue.isEmpty {
            let item = controlQueue.removeFirst()
            return try? RemoteViewPacket.control(item.packet).framed()
        }
        return videoOutbox.next().flatMap { try? RemoteViewPacket.video($0).framed() }
    }

    private func pumpOutgoing() async {
        defer { writerTask = nil }
        do {
            while !Task.isCancelled, let main, let data = nextOutgoingData() {
                let deadline = ContinuousClock.now.advanced(by: .seconds(6))
                var offset = 0
                while offset < data.count {
                    try Task.checkCancellation()
                    let end = min(offset + TCPFrame.maximumPayload, data.count)
                    let chunk = data.subdata(in: offset..<end)
                    do {
                        try main.writeView(chunk)
                        offset = end
                    } catch TCPMuxError.backpressure {
                        guard ContinuousClock.now < deadline else { throw TCPMuxError.backpressure }
                        try await Task.sleep(for: .milliseconds(3))
                    } catch ControlProtocolError.notReady where main.supportsRemoteView && !main.isViewOpen {
                        guard ContinuousClock.now < deadline else { throw ControlProtocolError.notReady }
                        try await Task.sleep(for: .milliseconds(15))
                    }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            main?.closeView()
        }
    }

    // MARK: - Incoming Packet Dispatch

    private func readAvailable() throws {
        guard let main else { return }
        while true {
            let chunk = try main.readView()
            guard !chunk.isEmpty else { return }
            let packets = try decoder.append(chunk)
            for packet in packets {
                switch packet {
                case let .video(frame):
                    viewerCallbacks[frame.sessionID]?.onVideoFrame(frame)
                case let .control(control):
                    handleControl(control)
                }
            }
        }
    }

    private func handleControl(_ packet: RemoteControlPacket) {
        switch packet {
        // MARK: Host Requests
        case let .listDisplays(requestID):
            if let blockedReason = hostRequestsBlockedReason {
                enqueueControl(.failure(sessionID: requestID, message: blockedReason, code: .generic))
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let items = try await RemoteCaptureStreamSession.listDisplays()
                    guard self.allowsHostSharing else {
                        if let blockedReason = self.hostRequestsBlockedReason {
                            self.enqueueControl(.failure(sessionID: requestID, message: blockedReason, code: .generic))
                        }
                        return
                    }
                    self.enqueueControl(.displays(requestID: requestID, items: items))
                } catch let err as RemoteHostCaptureError {
                    self.enqueueControl(.failure(sessionID: requestID, message: err.localizedDescription, code: err.failureCode))
                } catch {
                    self.enqueueControl(.failure(sessionID: requestID, message: error.localizedDescription, code: .generic))
                }
            }

        case let .listApplications(requestID):
            if let blockedReason = hostRequestsBlockedReason {
                enqueueControl(.failure(sessionID: requestID, message: blockedReason, code: .generic))
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let items = await self.catalog.listApplicationsAsync()
                guard self.allowsHostSharing else {
                    if let blockedReason = self.hostRequestsBlockedReason {
                        self.enqueueControl(.failure(sessionID: requestID, message: blockedReason, code: .generic))
                    }
                    return
                }
                self.enqueueControl(.applications(requestID: requestID, items: items))
            }

        case let .startDesktop(sessionID, displayID, quality):
            DFLog.info("remote", "host request desktop session=\(DFLog.tag(sessionID.uuidString))")
            if let blockedReason = hostRequestsBlockedReason {
                enqueueControl(.failure(sessionID: sessionID, message: blockedReason, code: .generic))
                return
            }
            startHostDesktop(sessionID: sessionID, displayID: displayID, quality: quality)

        case let .startVirtualDesktop(sessionID, width, height, scaleFactor, quality):
            DFLog.info("remote", "host request virtual desktop session=\(DFLog.tag(sessionID.uuidString))")
            if let blockedReason = hostRequestsBlockedReason {
                enqueueControl(.failure(sessionID: sessionID, message: blockedReason, code: .generic))
                return
            }
            startHostVirtualDesktop(
                sessionID: sessionID,
                width: width,
                height: height,
                scaleFactor: scaleFactor,
                quality: quality
            )

        case let .startApplication(sessionID, appID, bundleIdentifier, clientMaxWidth, clientMaxHeight, scaleFactor, showsMenuBar, quality):
            DFLog.info("remote", "host request application session=\(DFLog.tag(sessionID.uuidString))")
            if let blockedReason = hostRequestsBlockedReason {
                enqueueControl(.failure(sessionID: sessionID, message: blockedReason, code: .generic))
                return
            }
            startHostApplication(
                sessionID: sessionID,
                appID: appID,
                bundleIdentifier: bundleIdentifier,
                clientMaxWidth: clientMaxWidth,
                clientMaxHeight: clientMaxHeight,
                scaleFactor: scaleFactor,
                showsMenuBar: showsMenuBar,
                quality: quality
            )

        case let .switchDisplay(sessionID, displayID):
            guard allowsHostSharing, let stream = hostStreams[sessionID] else { return }
            Task { @MainActor [weak self] in
                do {
                    try await stream.switchDisplay(displayID)
                } catch let err as RemoteHostCaptureError {
                    self?.enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
                } catch {
                    self?.enqueueControl(.failure(sessionID: sessionID, message: error.localizedDescription, code: .generic))
                }
            }

        case let .focusAppWindow(sessionID, windowID):
            guard allowsHostSharing, let stream = hostStreams[sessionID] else { return }
            Task { await stream.focusAppWindow(windowID) }

        case let .activateOrNewWindow(sessionID):
            guard allowsHostSharing, let stream = hostStreams[sessionID] else { return }
            Task { await stream.activateOrNewWindow() }

        case let .resizeVirtualDisplay(sessionID, width, height, scaleFactor):
            guard allowsHostSharing, let stream = hostStreams[sessionID] else { return }
            Task { await stream.resizeVirtualDisplay(width: width, height: height, scaleFactor: scaleFactor) }

        case let .setMenuBarVisible(sessionID, visible):
            guard allowsHostSharing, let stream = hostStreams[sessionID] else { return }
            Task { await stream.setMenuBarVisible(visible) }

        case let .setStreamPaused(sessionID, paused):
            guard let stream = hostStreams[sessionID] else { return }
            Task { await stream.setPaused(paused) }

        case let .updateQuality(sessionID, quality):
            guard let stream = hostStreams[sessionID] else { return }
            Task { await stream.updateQuality(quality) }

        case let .requestKeyFrame(sessionID):
            hostStreams[sessionID]?.requestKeyFrame()

        case let .focusWindow(sessionID):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.focusWindow(sessionID: sessionID)

        case let .mouse(sessionID, event):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.injectMouse(sessionID: sessionID, event: event)
            if event.action == .drag, event.button == 0, let stream = hostStreams[sessionID] {
                Task { @MainActor [weak self] in
                    if await stream.restoreDraggedPrimaryWindow() {
                        self?.enqueueControl(.appWindowDragged(sessionID: sessionID))
                    }
                }
            }

        case let .scroll(sessionID, event):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.injectScroll(sessionID: sessionID, event: event)

        case let .key(sessionID, event):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.injectKey(sessionID: sessionID, event: event)

        case let .textCommit(sessionID, text):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.injectText(sessionID: sessionID, text: text)

        case let .systemShortcut(sessionID, shortcut):
            guard allowsHostSharing, hostStreams[sessionID] != nil else { return }
            injector.injectSystemShortcut(sessionID: sessionID, shortcut: shortcut)

        case let .releaseInput(sessionID):
            injector.releaseInput(sessionID: sessionID)

        case let .stop(sessionID):
            if hostStreams[sessionID] != nil {
                stopHostStream(sessionID: sessionID)
            } else if let parked = RemoteHostParkedStreams.shared.claim(sessionID: sessionID, peerID: peerID) {
                Task { await parked.stop(restoreWindows: true) }
            } else if let cb = viewerCallbacks.removeValue(forKey: sessionID) {
                cb.onStopped()
            }

        // MARK: Viewer Responses
        case let .displays(requestID, items):
            guard requestID == pendingDisplayRequestID else { return }
            clearListTimeout(requestID: requestID)
            pendingDisplayRequestID = nil
            loadingDisplays = false
            displays = items
            lastDisplaysUpdatedAt = Date()
            displaysNotice = nil

        case let .applications(requestID, items):
            guard requestID == pendingAppRequestID else { return }
            clearListTimeout(requestID: requestID)
            pendingAppRequestID = nil
            loadingApplications = false
            applications = items
            applicationsNotice = items.isEmpty ? "对方没有找到可打开的桌面应用。" : nil

        case let .surface(metadata):
            viewerCallbacks[metadata.sessionID]?.onSurface(metadata)

        case let .crossAppActivated(sessionID, hint):
            viewerCallbacks[sessionID]?.onCrossAppActivated(hint)

        case let .cursor(sessionID, kind):
            viewerCallbacks[sessionID]?.onCursor(kind)

        case let .appWindowDragged(sessionID):
            viewerCallbacks[sessionID]?.onAppWindowDragged()

        case let .failure(sessionID, message, code):
            DFLog.warning("remote", "viewer failure session=\(DFLog.tag(sessionID.uuidString)) code=\(code.rawValue)")
            let trimmed = String(message.prefix(260))
            if sessionID == pendingDisplayRequestID {
                clearListTimeout(requestID: sessionID)
                pendingDisplayRequestID = nil
                loadingDisplays = false
                displaysNotice = trimmed
            } else if sessionID == pendingAppRequestID {
                clearListTimeout(requestID: sessionID)
                pendingAppRequestID = nil
                loadingApplications = false
                applicationsNotice = trimmed
            } else if let cb = viewerCallbacks[sessionID] {
                cb.onFailure(trimmed, code)
            }
        }
    }

    // MARK: - Host Stream Management

    private func startHostDesktop(sessionID: UUID, displayID: UInt32, quality: RemoteQualityPreset) {
        stopHostStream(sessionID: sessionID)
        enforceDesktopStreamLimit()

        let capture = makeHostStream(sessionID: sessionID, kind: .desktop, quality: quality)
        hostStreams[sessionID] = capture
        hostStreamKinds[sessionID] = .desktop
        sleepGuard.beginSession(sessionID)
        updateSharingState()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await capture.startDesktop(displayID: displayID)
                DFLog.info("remote", "host desktop started session=\(DFLog.tag(sessionID.uuidString))")
            } catch let err as RemoteHostCaptureError {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
            } catch {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: error.localizedDescription, code: .generic))
            }
        }
    }

    private func startHostVirtualDesktop(
        sessionID: UUID,
        width: Int,
        height: Int,
        scaleFactor: Double,
        quality: RemoteQualityPreset
    ) {
        if let parked = RemoteHostParkedStreams.shared.claim(sessionID: sessionID, peerID: peerID) {
            hostStreams[sessionID] = parked
            hostStreamKinds[sessionID] = .desktop
            sleepGuard.beginSession(sessionID)
            updateSharingState()
            Task {
                await parked.resumeAfterReconnect(
                    quality: quality,
                    width: width,
                    height: height,
                    scaleFactor: scaleFactor
                )
            }
            return
        }

        stopHostStream(sessionID: sessionID)
        enforceDesktopStreamLimit()

        let capture = makeHostStream(sessionID: sessionID, kind: .desktop, quality: quality)
        hostStreams[sessionID] = capture
        hostStreamKinds[sessionID] = .desktop
        sleepGuard.beginSession(sessionID)
        updateSharingState()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await capture.startVirtualDesktop(
                    requestedWidth: width,
                    requestedHeight: height,
                    scaleFactor: scaleFactor
                )
                DFLog.info("remote", "host virtual desktop started session=\(DFLog.tag(sessionID.uuidString))")
            } catch let err as RemoteHostCaptureError {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
            } catch {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: error.localizedDescription, code: .generic))
            }
        }
    }

    private func startHostApplication(
        sessionID: UUID,
        appID: UUID,
        bundleIdentifier: String?,
        clientMaxWidth: Int,
        clientMaxHeight: Int,
        scaleFactor: Double,
        showsMenuBar: Bool,
        quality: RemoteQualityPreset
    ) {
        let appKey: String
        if let bundle = bundleIdentifier, !bundle.isEmpty {
            appKey = "bundle:\(bundle.lowercased())"
        } else {
            appKey = "id:\(appID.uuidString.lowercased())"
        }

        // Fast-path resume if this exact session's virtual display is parked in the 30s grace window.
        if let parked = RemoteHostParkedStreams.shared.claim(sessionID: sessionID, peerID: peerID) {
            hostStreams[sessionID] = parked
            hostStreamKinds[sessionID] = .application
            hostStreamAppKeys[sessionID] = appKey
            sleepGuard.beginSession(sessionID)
            updateSharingState()
            Task {
                await parked.resumeAfterReconnect(
                    quality: quality,
                    showsMenuBar: showsMenuBar
                )
            }
            return
        }
        // Evict any stale parked display for the same app under a different session ID before counting slots.
        RemoteHostParkedStreams.shared.evict(peerID: peerID, appKey: appKey)

        stopHostStream(sessionID: sessionID)

        // Enforce 4-app virtual display concurrency soft limit without silently killing an existing app.
        if RemoteVirtualDisplayManager.shared.activeApplicationDisplayCount >= RemoteVirtualDisplayLayout.maxConcurrentAppDisplays {
            let err = RemoteVirtualDisplayError.concurrencyLimitReached(
                limit: RemoteVirtualDisplayLayout.maxConcurrentAppDisplays
            )
            enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
            return
        }

        let capture = makeHostStream(sessionID: sessionID, kind: .application, quality: quality)
        hostStreams[sessionID] = capture
        hostStreamKinds[sessionID] = .application
        hostStreamAppKeys[sessionID] = appKey
        sleepGuard.beginSession(sessionID)
        updateSharingState()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try RemoteCaptureStreamSession.checkAccess()
                let process = try await self.catalog.launch(appID: appID, bundleIdentifier: bundleIdentifier)
                guard self.hostStreams[sessionID] === capture else { return }
                let appName = process.localizedName ?? bundleIdentifier ?? "远程应用"
                try await capture.startApplication(
                    pid: process.processIdentifier,
                    bundleIdentifier: process.bundleIdentifier ?? bundleIdentifier,
                    appName: appName,
                    clientMaxWidth: clientMaxWidth,
                    clientMaxHeight: clientMaxHeight,
                    scaleFactor: scaleFactor,
                    showsMenuBar: showsMenuBar
                )
                DFLog.info("remote", "host application started session=\(DFLog.tag(sessionID.uuidString))")
            } catch let err as RemoteHostCaptureError {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
            } catch let err as RemoteVirtualDisplayError {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: err.localizedDescription, code: err.failureCode))
            } catch {
                guard self.hostStreams[sessionID] === capture else { return }
                self.stopHostStream(sessionID: sessionID)
                self.enqueueControl(.failure(sessionID: sessionID, message: error.localizedDescription, code: .generic))
            }
        }
    }

    private func makeHostStream(
        sessionID: UUID,
        kind: RemoteViewKind,
        quality: RemoteQualityPreset
    ) -> RemoteCaptureStreamSession {
        RemoteCaptureStreamSession(
            sessionID: sessionID,
            kind: kind,
            quality: quality,
            onFrame: { [weak self] frame in
                Task { @MainActor [weak self] in
                    guard let self, self.hostStreams[sessionID] != nil, self.allowsHostSharing else { return }
                    self.enqueueVideoFrame(frame)
                }
            },
            onSurface: { [weak self] metadata in
                Task { @MainActor [weak self] in
                    guard let self, self.hostStreams[sessionID] != nil else { return }
                    self.enqueueControl(.surface(metadata))
                }
            },
            onTargetChanged: { [weak self] target in
                self?.injector.registerSession(sessionID, target: target)
            },
            onFailure: { [weak self] reason, code in
                Task { @MainActor [weak self] in
                    guard let self, self.hostStreams[sessionID] != nil else { return }
                    self.stopHostStream(sessionID: sessionID, restoreWindows: code != .appExited)
                    self.enqueueControl(.failure(sessionID: sessionID, message: reason, code: code))
                }
            }
        )
    }

    private func enforceDesktopStreamLimit() {
        let desktopIDs = hostStreamKinds.compactMap { $0.value == .desktop ? $0.key : nil }
        if desktopIDs.count >= Self.maximumDesktopHostStreams, let oldest = desktopIDs.first {
            enqueueControl(.failure(sessionID: oldest, message: "同时打开的远程桌面已达上限，已关闭较早会话。", code: .concurrencyLimitReached))
            stopHostStream(sessionID: oldest)
        }
    }

    private func stopHostStream(sessionID: UUID, restoreWindows: Bool = true) {
        injector.removeSession(sessionID)
        sleepGuard.endSession(sessionID)
        hostStreamKinds.removeValue(forKey: sessionID)
        hostStreamAppKeys.removeValue(forKey: sessionID)
        videoOutbox.remove(sessionID: sessionID)
        if let existing = hostStreams.removeValue(forKey: sessionID) {
            DFLog.info("remote", "host stopped session=\(DFLog.tag(sessionID.uuidString))")
            Task { await existing.stop(restoreWindows: restoreWindows) }
        }
        updateSharingState()
    }

    private func stopAllHostStreams() {
        let streams = Array(hostStreams.values)
        for id in hostStreams.keys {
            injector.removeSession(id)
        }
        sleepGuard.endAll()
        hostStreams.removeAll()
        hostStreamKinds.removeAll()
        hostStreamAppKeys.removeAll()
        videoOutbox.removeAll()
        for stream in streams {
            Task { await stream.stop(restoreWindows: true) }
        }
        updateSharingState()
    }

    /// Parks active virtual-display host streams for 30s on unexpected network drop;
    /// physical desktop streams tear down immediately since they hold no virtual display.
    private func parkAllHostStreamsForReconnect() {
        let snapshot = hostStreams
        let kinds = hostStreamKinds
        let appKeys = hostStreamAppKeys
        for id in snapshot.keys {
            injector.removeSession(id)
        }
        hostStreams.removeAll()
        hostStreamKinds.removeAll()
        hostStreamAppKeys.removeAll()
        videoOutbox.removeAll()

        for (id, stream) in snapshot {
            let kind = kinds[id] ?? .desktop
            let hasVirtualDisplay = RemoteVirtualDisplayManager.shared.handle(for: id) != nil
            if hasVirtualDisplay {
                RemoteHostParkedStreams.shared.park(
                    sessionID: id,
                    peerID: peerID,
                    kind: kind,
                    appKey: appKeys[id],
                    stream: stream,
                    onExpired: { [weak self] expiredID in
                        self?.sleepGuard.endSession(expiredID)
                    }
                )
            } else {
                sleepGuard.endSession(id)
                Task { await stream.stop(restoreWindows: true) }
            }
        }
        updateSharingState()
    }

    private func updateSharingState() {
        sharingCount = hostStreams.count
        sharing = !hostStreams.isEmpty
        let hasAnyStream = !hostStreams.isEmpty
        if hasAnyStream && hostCursorTask == nil {
            hostCursorTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    guard let self else { return }
                    let activeIDs = Array(self.hostStreams.keys)
                    guard !activeIDs.isEmpty else {
                        self.hostCursorTask = nil
                        return
                    }
                    let cursor = RemoteHostInputInjector.currentCursorKind()
                    if cursor != self.lastReportedCursor {
                        self.lastReportedCursor = cursor
                        for id in activeIDs {
                            self.enqueueControl(.cursor(sessionID: id, kind: cursor))
                        }
                    }
                }
            }
        } else if !hasAnyStream {
            hostCursorTask?.cancel()
            hostCursorTask = nil
            lastReportedCursor = .arrow
        }

        let hasAppStream = hostStreamKinds.values.contains(.application)
        if hasAppStream && workspaceObserver == nil {
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.handleWorkspaceApplicationActivated(app)
                }
            }
        } else if !hasAppStream, let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
    }

    private func handleWorkspaceApplicationActivated(_ app: NSRunningApplication) {
        guard allowsHostSharing,
              app.activationPolicy == .regular,
              !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastInteractedAt <= 2.5,
              let sourceSessionID = lastInteractedSessionID,
              let sourceStream = hostStreams[sourceSessionID],
              sourceStream.kind == .application,
              let sourcePID = sourceStream.applicationPID,
              app.processIdentifier != sourcePID else {
            return
        }

        // Ignore if the activated app is already open in another active remote app session.
        let activeHostedPIDs = Set(hostStreams.values.compactMap(\.applicationPID))
        guard !activeHostedPIDs.contains(app.processIdentifier) else { return }

        let throttleKey = "\(sourceSessionID.uuidString):\(app.processIdentifier)"
        if let last = lastCrossAppHintAt[throttleKey], now - last < 6.0 {
            return
        }
        lastCrossAppHintAt[throttleKey] = now

        let info = catalog.appInfo(for: app)
        let hint = RemoteCrossAppHint(
            appName: info?.name ?? app.localizedName ?? "应用",
            bundleIdentifier: info?.bundleIdentifier ?? app.bundleIdentifier,
            appID: info?.id,
            processID: app.processIdentifier
        )
        enqueueControl(.crossAppActivated(sessionID: sourceSessionID, hint: hint))
    }

    // MARK: - List Timeouts

    private func scheduleListTimeout(requestID: UUID, isDesktop: Bool) {
        clearListTimeout(requestID: requestID)
        listTimeoutTasks[requestID] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self else { return }
            self.listTimeoutTasks.removeValue(forKey: requestID)
            if isDesktop, self.pendingDisplayRequestID == requestID {
                self.pendingDisplayRequestID = nil
                self.loadingDisplays = false
                DFLog.warning("remote", "display list timed out")
                self.displaysNotice = "对方没有响应显示器列表请求，请检查连接后重试。"
            } else if !isDesktop, self.pendingAppRequestID == requestID {
                self.pendingAppRequestID = nil
                self.loadingApplications = false
                DFLog.warning("remote", "application list timed out")
                self.applicationsNotice = "对方没有响应应用列表请求，请检查连接后重试。"
            }
        }
    }

    private func clearListTimeout(requestID: UUID) {
        listTimeoutTasks.removeValue(forKey: requestID)?.cancel()
    }

    private func cancelListTimeouts() {
        for task in listTimeoutTasks.values { task.cancel() }
        listTimeoutTasks.removeAll()
        pendingDisplayRequestID = nil
        pendingAppRequestID = nil
    }
}
