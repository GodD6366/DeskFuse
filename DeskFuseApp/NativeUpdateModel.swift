import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// App-level coordinator for GitHub Release updates and peer-to-peer LAN updates.
/// Owns local self-packaging, peer offer tracking, verified download/staging,
/// external helper handoff, and startup recovery.
@MainActor
final class NativeUpdateModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case downloading(source: String, received: UInt64, total: UInt64)
        case staging
        case waitingForIdle
        case launchingHelper
        case failed(String)
    }

    struct PeerUpdateState: Equatable {
        let peerID: String
        let peerName: String
        let offer: PeerUpdateOffer
    }

    enum PeerVersionRelation: Equatable {
        case none
        case peerNewer(PeerUpdateVersion)
        case localNewer(PeerUpdateVersion)
        case same(PeerUpdateVersion)
        case incompatibleChannel(PeerUpdateVersion)
        case incompatibleArchitecture(PeerUpdateVersion)
    }

    private enum PushPhase {
        case preparing, sending, awaitingAck, downloading, awaitingRestart
    }

    private struct Push {
        let id = UUID()
        let release: ReleaseVersion
        var phase: PushPhase = .preparing
        var progress: UInt64 = 0
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?
    }

    let channel: UpdateChannel
    let currentRelease: ReleaseVersion?
    let currentBundleURL: URL?
    let architecture: UpdateArchitecture = .current

    @Published private(set) var phase: Phase = .idle
    private(set) var localPackage: NativeUpdateConnection.LocalPackage?
    @Published private(set) var githubOffer: GitHubReleaseParser.VerifiedGitHubOffer?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var statusNote: String? {
        didSet { DFLog.change("update", "statusNote", from: oldValue, to: statusNote, level: .info) }
    }
    @Published private(set) var recoveryError: String? {
        didSet { DFLog.change("update", "recoveryError", from: oldValue, to: recoveryError, level: .warning) }
    }
    @Published private(set) var updatedNotice: String? {
        didSet { DFLog.change("update", "updatedNotice", from: oldValue, to: updatedNotice, level: .info) }
    }
    @Published private(set) var peerStates: [String: PeerUpdateState] = [:]
    @Published private var peerVersions: [String: PeerUpdateVersion] = [:]
    @Published private(set) var pushMessages: [String: String] = [:]
    @Published private var pushes: [String: Push] = [:]
    /// Peers this Mac is serving a pulled package to; the cached ZIP must outlive them.
    private var pullServes: [String: Task<Void, Never>] = [:]
    private var lastPullServe: [String: ContinuousClock.Instant] = [:]
    @Published private var pendingPulls: [String: Task<Void, Never>] = [:]
    private var autoPushTasks: [String: Task<Void, Never>] = [:]
    /// Guards against infinite automatic retry loops for the exact same (localRelease -> peerRelease) pair.
    private var autoPushedPairs: [String: String] = [:]

    var installationBlocked: @MainActor () -> Bool = { false }

    private(set) var handoffToHelper = false

    private weak var runtime: AppRuntime?
    private var started = false
    private var activeTask: Task<Void, Never>?
    private var activePeerDownloadSession: DevicesPeerSession?
    private var localPackageTask: Task<NativeUpdateConnection.LocalPackage, any Error>?
    private var startupCheckTask: Task<Void, Never>?
    private let githubClient: NativeGitHubUpdateClient

    init(
        runtime: AppRuntime,
        bundleURL: URL? = try? NativeUpdateInstaller.currentBundle(),
        githubClient: NativeGitHubUpdateClient = NativeGitHubUpdateClient()
    ) {
        self.runtime = runtime
        self.currentBundleURL = bundleURL
        self.githubClient = githubClient
        if let bundleURL {
            self.channel = UpdateChannel.read(fromBundle: bundleURL)
            self.currentRelease = try? ReleaseVersion.read(fromBundle: bundleURL)
        } else {
            self.channel = .development
            self.currentRelease = nil
        }
    }

    var canAutoInstall: Bool {
        guard let currentBundleURL, currentRelease != nil else { return false }
        return NativeUpdateInstaller.isApplicationLocation(currentBundleURL)
    }

    var isRunningFromDiskImage: Bool {
        currentBundleURL?.path.hasPrefix("/Volumes/") ?? false
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .staging, .waitingForIdle, .launchingHelper:
            return true
        case .idle, .failed:
            return false
        }
    }

    var hasNewerGitHubOffer: Bool {
        guard let offer = githubOffer else { return false }
        guard !NativeUpdateInstaller.isQuarantined(offer.release.releaseID) else { return false }
        guard let currentRelease else { return true }
        return offer.release.isNewer(than: currentRelease)
    }

    var newerPeerOffer: PeerUpdateState? {
        guard let currentRelease else { return nil }
        return peerStates.values
            .filter { state in
                state.offer.channel == channel
                    && state.offer.architecture == architecture
                    && state.offer.release.isNewer(than: currentRelease)
                    && !NativeUpdateInstaller.isQuarantined(state.offer.release.releaseID)
            }
            .max { lhs, rhs in
                rhs.offer.release.isNewer(than: lhs.offer.release)
            }
    }

    /// Newest compatible connected peer that only reported its version (no offer yet).
    var newerPeerVersion: (peerID: String, info: PeerUpdateVersion)? {
        guard newerPeerOffer == nil else { return nil }
        return peerVersions.compactMap { peerID, info -> (peerID: String, info: PeerUpdateVersion)? in
            guard case .peerNewer = relation(for: peerID),
                  !NativeUpdateInstaller.isQuarantined(info.release.releaseID) else { return nil }
            return (peerID, info)
        }.max { rhs, lhs in lhs.info.release.isNewer(than: rhs.info.release) }
    }

    var olderPeerCount: Int {
        peerVersions.keys.filter { if case .localNewer = relation(for: $0) { true } else { false } }.count
    }

    func isRequestingUpdate(from peerID: String) -> Bool { pendingPulls[peerID] != nil }

    var hasAvailableUpdate: Bool {
        (channel == .github && hasNewerGitHubOffer) || newerPeerOffer != nil || newerPeerVersion != nil
    }

    var currentVersionLabel: String {
        if let currentRelease {
            return currentRelease.displayLabel
        }
        return DeskFuseSupport.version
    }

    func peerVersionInfo(for peerID: String) -> PeerUpdateVersion? {
        peerVersions[peerID]
    }

    func relation(for peerID: String) -> PeerVersionRelation {
        guard let offer = peerVersions[peerID] else { return .none }
        guard offer.channel == channel else { return .incompatibleChannel(offer) }
        guard offer.architecture == architecture else { return .incompatibleArchitecture(offer) }
        guard let currentRelease else { return .peerNewer(offer) }
        if offer.release.isNewer(than: currentRelease) {
            return .peerNewer(offer)
        }
        if currentRelease.isNewer(than: offer.release) {
            return .localNewer(offer)
        }
        return .same(offer)
    }

    func start(ephemeral: Bool) {
        guard !started else { return }
        started = true
        guard !ephemeral else { return }

        if let result = NativeUpdateInstaller.recover() {
            recoveryError = result.failureNotice
            updatedNotice = result.successNotice
        }
        if channel == .github {
            startupCheckTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await self?.checkGitHubUpdates(userInitiated: false)
            }
        }
    }

    func stop() {
        startupCheckTask?.cancel()
        startupCheckTask = nil
        for task in autoPushTasks.values { task.cancel() }
        autoPushTasks.removeAll()
        for peerID in Array(pushes.keys) { cancelPush(peerID: peerID) }
        cancelActiveUpdate()
    }

    func automaticPeerUpdateChanged(enabled: Bool) {
        if !enabled {
            for task in autoPushTasks.values { task.cancel() }
            autoPushTasks.removeAll()
            return
        }
        autoPushedPairs.removeAll()
        for peerID in Array(peerVersions.keys) {
            scheduleAutomaticPeerPushIfEligible(peerID: peerID, delay: .milliseconds(300))
        }
    }

    @discardableResult
    func pushToAllOlderPeers() -> [String] {
        guard channel.allowsPeerSharing, currentRelease != nil else { return [] }
        var startedNames: [String] = []
        for peerID in peerVersions.keys.sorted() {
            guard case .localNewer = relation(for: peerID),
                  pushes[peerID] == nil,
                  let session = runtime?.peerSession(forFingerprint: peerID),
                  session.updatesAvailable else { continue }
            autoPushTasks.removeValue(forKey: peerID)?.cancel()
            pushToPeer(peerID: peerID, session: session)
            startedNames.append(session.peer.name)
        }
        return startedNames
    }

    func dismissRecoveryError() { recoveryError = nil }
    func dismissUpdatedNotice() { updatedNotice = nil }

    private func prepareLocalPackage() async throws -> NativeUpdateConnection.LocalPackage {
        try Task.checkCancellation()
        if let localPackage { return localPackage }
        if let localPackageTask {
            do { return try await localPackageTask.value }
            catch is CancellationError {
                try Task.checkCancellation()
                return try await prepareLocalPackage()
            }
        }
        guard channel.allowsPeerSharing, let bundle = currentBundleURL else {
            throw NativeUpdateError.message("本机安装版本不支持推送更新")
        }
        let arch = architecture
        let task = Task.detached(priority: .utility) {
            let (offer, zipURL) = try NativeUpdateInstaller.packageRunningApp(bundle: bundle, architecture: arch)
            return NativeUpdateConnection.LocalPackage(offer: offer, zipURL: zipURL)
        }
        let preparation = Task {
            defer { self.localPackageTask = nil }
            let local = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            self.localPackage = local
            self.clearUnusedLocalPackage()
            return local
        }
        localPackageTask = preparation
        return try await preparation.value
    }

    private func endPullServe(_ peerID: String) {
        guard let task = pullServes.removeValue(forKey: peerID) else { return }
        task.cancel()
        clearUnusedLocalPackage()
    }

    private func clearUnusedLocalPackage() {
        guard pushes.isEmpty, pullServes.isEmpty else { return }
        localPackageTask?.cancel()
        if let localPackage {
            try? FileManager.default.removeItem(at: localPackage.zipURL)
            self.localPackage = nil
        }
    }

    // MARK: - GitHub Public Updates

    /// GitHub (when this channel uses it) plus every connected peer's reported version.
    func checkForUpdates() async {
        guard !isBusy else { return }
        if channel == .github || channel == .development {
            await checkGitHubUpdates(userInitiated: true)
            if hasNewerGitHubOffer { return }
        }
        if case .failed = phase, newerPeerOffer == nil, newerPeerVersion == nil { return }
        lastCheckedAt = Date()
        if let peer = newerPeerOffer {
            phase = .idle; statusNote = "设备「\(peer.peerName)」有新版本 \(peer.offer.release.displayLabel)"
        } else if let peer = newerPeerVersion {
            phase = .idle; statusNote = "设备「\(peerName(peer.peerID))」有新版本 \(peer.info.release.displayLabel)"
        } else if peerVersions.isEmpty {
            if channel == .lan { statusNote = "没有已连接的设备可比较版本" }
        } else if olderPeerCount > 0 {
            phase = .idle; statusNote = "已是最新版本，\(olderPeerCount) 台已连接设备可在“设备”页推送更新"
        } else if peerVersions.keys.allSatisfy({ if case .same = relation(for: $0) { true } else { false } }) {
            phase = .idle; statusNote = "已是最新版本，已连接设备版本一致"
        } else {
            phase = .idle; statusNote = "已是最新版本；部分已连接设备通道或架构不同，无法比较"
        }
    }

    func peerName(_ peerID: String) -> String {
        runtime?.peerSession(forFingerprint: peerID)?.peer.name ?? "已连接设备"
    }

    func checkGitHubUpdates(userInitiated: Bool = true) async {
        guard !isBusy else { return }
        phase = .checking
        statusNote = nil
        do {
            let latest = try await githubClient.checkLatest(architecture: architecture)
            lastCheckedAt = Date()
            githubOffer = latest
            phase = .idle
            if let latest {
                if NativeUpdateInstaller.isQuarantined(latest.release.releaseID) {
                    statusNote = "版本 \(latest.release.displayLabel) 上次验证失败，已跳过"
                } else if let currentRelease, !latest.release.isNewer(than: currentRelease) {
                    statusNote = "已是最新版本"
                } else {
                    statusNote = "发现新版本 \(latest.release.displayLabel)"
                }
            } else if userInitiated {
                statusNote = "暂未找到适用于当前架构的发行版"
            }
        } catch {
            if userInitiated {
                phase = .failed(error.localizedDescription)
            } else {
                phase = .idle
            }
        }
    }

    func installGitHubUpdate() {
        guard !isBusy, let offer = githubOffer else { return }
        guard channel == .github else {
            phase = .failed("当前为\(channel.displayTitle)，请使用对应通道或手动下载安装")
            return
        }
        guard canAutoInstall else {
            phase = .failed(installLocationHint)
            return
        }
        guard !NativeUpdateInstaller.isQuarantined(offer.release.releaseID) else {
            phase = .failed("该版本上次验证失败，请等待后续版本或手动安装")
            return
        }
        guard let currentRelease, offer.release.isNewer(than: currentRelease) else {
            phase = .failed("当前已安装不低于该版本的 DeskFuse")
            return
        }
        statusNote = nil
        phase = .downloading(source: "GitHub", received: 0, total: offer.size)
        let client = githubClient
        let arch = architecture
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }
            do {
                let downloadsDir = NativeUpdateInstaller.v2UpdateRoot()
                    .appendingPathComponent("downloads", isDirectory: true)
                let destination = downloadsDir.appendingPathComponent(offer.packageName)
                let downloaded = try await client.downloadPackage(
                    offer: offer,
                    destination: destination,
                    onProgress: { [weak self] received, total in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading = self.phase {
                                self.phase = .downloading(source: "GitHub", received: received, total: total)
                            }
                        }
                    }
                )
                defer { try? FileManager.default.removeItem(at: downloaded) }
                try Task.checkCancellation()
                try await self.stageAndLaunchHelper(
                    payload: downloaded,
                    release: offer.release,
                    expectedChannel: .github,
                    fileName: offer.packageName,
                    size: offer.size,
                    sha256: offer.sha256,
                    architecture: arch
                )
            } catch is CancellationError {
                self.phase = .idle
                self.statusNote = "已取消更新下载"
            } catch {
                self.reportInstallFailure(error, release: offer.release)
            }
        }
    }

    // MARK: - Peer LAN Updates

    func registerPeerOffer(_ offer: PeerUpdateOffer, peerID: String, peerName: String) {
        peerStates[peerID] = PeerUpdateState(peerID: peerID, peerName: peerName, offer: offer)
        registerPeerVersion(offer.versionInfo, peerID: peerID)
        if let pending = pendingPulls.removeValue(forKey: peerID) {
            pending.cancel()
            if !isBusy, case .peerNewer = relation(for: peerID), let session = runtime?.peerSession(forFingerprint: peerID) {
                pushMessages[peerID] = nil
                installFromPeer(peerID: peerID, session: session)
            } else {
                pushMessages[peerID] = "已收到对方更新包，本机空闲后可点「从该设备更新」安装"
            }
        }
    }

    func registerPeerVersion(_ info: PeerUpdateVersion, peerID: String) {
        peerVersions[peerID] = info
        if let push = pushes[peerID], push.phase == .awaitingRestart || push.phase == .awaitingAck || push.phase == .downloading,
           info.channel == channel, info.architecture == architecture,
           info.release.supersedes(push.release) {
            autoPushedPairs.removeValue(forKey: peerID)
            finishPush(peerID: peerID, message: "对方已更新到 \(info.release.displayLabel)")
            return
        }
        scheduleAutomaticPeerPushIfEligible(peerID: peerID)
    }

    private func scheduleAutomaticPeerPushIfEligible(peerID: String, delay: Duration = .seconds(2)) {
        guard runtime?.preferences.automaticPeerUpdate == true,
              channel.allowsPeerSharing,
              let currentRelease,
              !isBusy,
              pushes[peerID] == nil,
              autoPushTasks[peerID] == nil,
              case .localNewer(let peerInfo) = relation(for: peerID),
              let session = runtime?.peerSession(forFingerprint: peerID),
              session.updatesAvailable else {
            return
        }
        let pairKey = "\(currentRelease.releaseID)->\(peerInfo.release.releaseID)"
        guard autoPushedPairs[peerID] != pairKey else { return }
        autoPushTasks[peerID] = Task { [weak self] in
            defer { self?.autoPushTasks.removeValue(forKey: peerID) }
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self,
                  self.runtime?.preferences.automaticPeerUpdate == true,
                  !self.isBusy,
                  self.pushes[peerID] == nil,
                  case .localNewer(let latestPeerInfo) = self.relation(for: peerID),
                  let current = self.currentRelease,
                  let liveSession = self.runtime?.peerSession(forFingerprint: peerID),
                  liveSession.updatesAvailable else { return }
            let livePairKey = "\(current.releaseID)->\(latestPeerInfo.release.releaseID)"
            guard self.autoPushedPairs[peerID] != livePairKey else { return }
            self.autoPushedPairs[peerID] = livePairKey
            DFLog.info("update", "自动推送更新到较旧对端「\(liveSession.peer.name)」：\(latestPeerInfo.release.displayLabel) -> \(current.displayLabel)")
            self.pushToPeer(peerID: peerID, session: liveSession)
        }
    }

    func removePeer(peerID: String) {
        peerStates.removeValue(forKey: peerID)
        peerVersions.removeValue(forKey: peerID)
        pendingPulls.removeValue(forKey: peerID)?.cancel()
        autoPushTasks.removeValue(forKey: peerID)?.cancel()
        endPullServe(peerID)
        if let push = pushes[peerID], push.phase != .awaitingRestart {
            finishPush(peerID: peerID, message: "连接中断，请重试")
        }
    }

    func recordTriggerAck(peerID: String, releaseID: UUID, accepted: Bool, message: String) {
        guard let push = pushes[peerID], push.release.releaseUUID == releaseID, push.phase == .awaitingAck else { return }
        if accepted {
            pushes[peerID]?.phase = .downloading
            if push.progress == 0 { pushMessages[peerID] = "对方已接受更新，正在等待下载…" }
            setPushDeadline(peerID: peerID, id: push.id, duration: .seconds(900))
        } else {
            finishPush(peerID: peerID, message: message.isEmpty ? "对方未接受更新" : message)
        }
    }

    func recordServingError(peerID: String, releaseID: UUID, message: String) {
        if releaseID == localPackage?.offer.release.releaseUUID { endPullServe(peerID) }
        failPull(peerID, message)
        guard pushes[peerID]?.release.releaseUUID == releaseID else { return }
        finishPush(peerID: peerID, message: message)
    }

    func recordServingProgress(peerID: String, releaseID: UUID, sent: UInt64, total: UInt64) {
        if total > 0, sent == total, releaseID == localPackage?.offer.release.releaseUUID { endPullServe(peerID) }
        guard let push = pushes[peerID], push.release.releaseUUID == releaseID,
              push.phase == .awaitingAck || push.phase == .downloading,
              total > 0, sent > push.progress else { return }
        pushes[peerID]?.progress = sent
        if sent == total {
            pushes[peerID]?.phase = .awaitingRestart
            pushMessages[peerID] = "已发完更新包，等待对方安装后重新连接…"
            setPushDeadline(peerID: peerID, id: push.id, duration: .seconds(900))
            return
        }
        let percent = sent * 100 / total
        if percent == push.progress * 100 / total, push.progress > 0 { return }
        pushMessages[peerID] = "对方正在下载更新… \(percent)%"
    }

    func installFromPeer(peerID: String, session: DevicesPeerSession) {
        guard !isBusy, let state = peerStates[peerID] else { return }
        let offer = state.offer
        guard offer.channel == channel else {
            phase = .failed("对端更新通道（\(offer.channel.displayTitle)）与本机不一致")
            return
        }
        guard offer.architecture == architecture else {
            phase = .failed("对端安装包架构（\(offer.architecture.rawValue)）与本机不一致")
            return
        }
        guard canAutoInstall else {
            phase = .failed(installLocationHint)
            return
        }
        guard !NativeUpdateInstaller.isQuarantined(offer.release.releaseID) else {
            phase = .failed("该版本上次验证失败，请等待后续版本或手动安装")
            return
        }
        guard let currentRelease, offer.release.isNewer(than: currentRelease) else {
            phase = .failed("本机版本已不低于对端")
            return
        }
        statusNote = nil
        phase = .downloading(source: state.peerName, received: 0, total: offer.size)
        activePeerDownloadSession = session
        let expectedChannel = channel
        let arch = architecture
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeTask = nil
                self.activePeerDownloadSession = nil
            }
            do {
                let peerDir = NativeUpdateInstaller.v2UpdateRoot()
                    .appendingPathComponent("peer-packages", isDirectory: true)
                let destination = peerDir.appendingPathComponent(offer.fileName)
                let downloaded = try await session.downloadPeerUpdate(
                    offer: offer,
                    destination: destination,
                    onProgress: { [weak self] received, total in
                        guard let self else { return }
                        if case .downloading = self.phase {
                            self.phase = .downloading(source: state.peerName, received: received, total: total)
                        }
                    }
                )
                defer { try? FileManager.default.removeItem(at: downloaded) }
                try Task.checkCancellation()
                try await self.stageAndLaunchHelper(
                    payload: downloaded,
                    release: offer.release,
                    expectedChannel: expectedChannel,
                    fileName: offer.fileName,
                    size: offer.size,
                    sha256: offer.sha256,
                    architecture: arch
                )
            } catch is CancellationError {
                self.phase = .idle
                self.statusNote = "已取消局域网更新"
            } catch {
                self.reportInstallFailure(error, release: offer.release)
                if let releaseID = offer.release.releaseUUID {
                    session.reportPeerUpdateFailure(releaseID: releaseID, message: error.localizedDescription)
                }
            }
        }
    }

    func isPushing(to peerID: String) -> Bool { pushes[peerID] != nil }

    /// Older side: ask a newer peer to announce its package, then install it when it arrives.
    func requestUpdate(fromPeer peerID: String, session: DevicesPeerSession) {
        guard pendingPulls[peerID] == nil, !isBusy else { return }
        pushMessages[peerID] = "正在请求对方发送更新包…"
        pendingPulls[peerID] = Task { [weak self, weak session] in
            do {
                guard let session else { throw NativeUpdateError.message("对端连接已断开") }
                try await session.requestPeerOffer()
                try await Task.sleep(for: .seconds(180))
                self?.failPull(peerID, "对方未能提供更新包，请在对方设备上推送")
            } catch is CancellationError {
            } catch {
                self?.failPull(peerID, error.localizedDescription)
            }
        }
    }

    private func failPull(_ peerID: String, _ message: String) {
        guard pendingPulls.removeValue(forKey: peerID) != nil else { return }
        pushMessages[peerID] = message
    }

    /// Newer side: a peer asked for this Mac's package. Announce only; the peer pulls and installs.
    func servePullRequest(peerID: String, session: DevicesPeerSession) {
        guard pullServes[peerID] == nil else { return }
        // The requester ignores the release ID of a cancel while it waits; it only shows the reason.
        let releaseID = currentRelease?.releaseUUID ?? UUID()
        guard channel.allowsPeerSharing, currentRelease != nil else {
            session.reportPeerUpdateFailure(releaseID: releaseID, message: "对方为\(channel.displayTitle)，不能提供更新包")
            return
        }
        // Pairing is not a packaging grant: only serve a peer that reported an older build of this channel/arch.
        guard case .localNewer = relation(for: peerID) else {
            session.reportPeerUpdateFailure(releaseID: releaseID, message: "对方版本不比你新，无需更新")
            return
        }
        if let last = lastPullServe[peerID], ContinuousClock.now - last < .seconds(60) {
            session.reportPeerUpdateFailure(releaseID: releaseID, message: "请求过于频繁，请稍后再试")
            return
        }
        lastPullServe[peerID] = .now
        pullServes[peerID] = Task { [weak self, weak session] in
            guard let self else { return }
            do {
                let local = try await self.prepareLocalPackage()
                guard let session, self.pullServes[peerID] != nil else { throw NativeUpdateError.message("对端连接已断开") }
                try await session.announcePeerUpdate(local)
                // Lease: a peer that never pulls must not pin the package forever.
                try await Task.sleep(for: .seconds(900))
                self.endPullServe(peerID)
            } catch is CancellationError {
            } catch {
                session?.reportPeerUpdateFailure(releaseID: releaseID, message: "对方打包失败：\(error.localizedDescription)")
                self.endPullServe(peerID)
            }
        }
    }

    func pushToPeer(peerID: String, session: DevicesPeerSession) {
        guard pushes[peerID] == nil else { return }
        guard channel.allowsPeerSharing, let currentRelease, session.updatesAvailable else {
            pushMessages[peerID] = "当前连接或安装版本不支持局域网推送更新"
            return
        }
        let push = Push(release: currentRelease)
        pushes[peerID] = push
        pushMessages[peerID] = "正在准备本机更新包…"
        pushes[peerID]?.task = Task { [weak self, weak session] in
            guard let self else { return }
            guard let session else {
                self.finishPush(peerID: peerID, message: "对端连接已断开")
                return
            }
            do {
                try await session.pushUpdate(prepare: {
                    try await self.prepareLocalPackage()
                }, sending: { _ in
                    self.pushes[peerID]?.phase = .sending
                    self.pushMessages[peerID] = "正在通知对方更新…"
                }, awaitingAck: {
                    self.pushes[peerID]?.phase = .awaitingAck
                    self.pushMessages[peerID] = "已通知对方更新，等待回应…"
                    self.setPushDeadline(peerID: peerID, id: push.id, duration: .seconds(15))
                })
            } catch {
                guard let active = self.pushes[peerID], active.id == push.id else { return }
                let step = switch active.phase {
                case .preparing: "准备本机更新包失败"
                case .sending: "发送更新声明失败"
                case .awaitingAck, .downloading, .awaitingRestart: "通知对方开始更新失败"
                }
                self.finishPush(peerID: peerID, message: "\(step)：\(error.localizedDescription)")
            }
        }
        setPushDeadline(peerID: peerID, id: push.id, duration: .seconds(180), timeoutMessage: "准备或发送本机更新包超时，请重试")
    }

    func cancelPush(peerID: String) {
        guard let push = pushes[peerID] else { return }
        let notified = push.phase != .preparing && push.phase != .sending
        finishPush(peerID: peerID, message: notified ? "已取消推送；对方如已开始安装，可能仍会完成" : "已取消推送更新")
        if notified, let releaseID = push.release.releaseUUID {
            runtime?.peerSession(forFingerprint: peerID)?.cancelPushedUpdate(releaseID: releaseID)
        }
    }

    private func finishPush(peerID: String, message: String) {
        guard let push = pushes.removeValue(forKey: peerID) else { return }
        push.task?.cancel()
        push.deadline?.cancel()
        pushMessages[peerID] = message
        clearUnusedLocalPackage()
    }

    private func setPushDeadline(peerID: String, id: UUID, duration: Duration, timeoutMessage: String = "对方没有回应，请检查对方的更新状态") {
        pushes[peerID]?.deadline?.cancel()
        pushes[peerID]?.deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, self.pushes[peerID]?.id == id else { return }
            self.finishPush(peerID: peerID, message: timeoutMessage)
        }
    }

    func handleIncomingTrigger(
        peerID: String,
        peerName: String,
        releaseID: UUID,
        session: DevicesPeerSession
    ) async -> (accepted: Bool, message: String) {
        guard !isBusy else {
            return (false, "本机正在执行其他更新任务")
        }
        guard let state = peerStates[peerID],
              state.offer.release.releaseUUID == releaseID else {
            return (false, "未收到该版本的局域网更新声明")
        }
        guard state.offer.channel == channel else {
            return (false, "更新通道与本机不一致")
        }
        guard state.offer.architecture == architecture else {
            return (false, "处理器架构与本机不一致")
        }
        guard canAutoInstall else {
            return (false, installLocationHint)
        }
        guard !NativeUpdateInstaller.isQuarantined(state.offer.release.releaseID) else {
            return (false, "该版本在本机验证未通过，请手动安装或等待新版本")
        }
        guard let currentRelease, state.offer.release.isNewer(than: currentRelease) else {
            return (false, "本机版本已不低于对端")
        }
        installFromPeer(peerID: peerID, session: session)
        return (true, "已开始从 \(peerName) 下载并安装 \(state.offer.release.displayLabel)")
    }

    func cancelActiveUpdate() {
        guard !handoffToHelper else { return }
        activePeerDownloadSession?.cancelPeerUpdateDownload()
        activeTask?.cancel()
    }

    // MARK: - Staging & External Helper Handoff

    private var installLocationHint: String {
        if isRunningFromDiskImage {
            return "请先将 DeskFuse 拖入“应用程序”目录后再自动更新"
        }
        return "仅当 DeskFuse 位于“应用程序”目录时支持自动安装替换"
    }

    private func reportInstallFailure(_ error: any Error, release: ReleaseVersion) {
        phase = .failed(error.localizedDescription)
        guard let error = error as? NativeUpdateError, error.invalidatesRelease else { return }
        do { try NativeUpdateInstaller.quarantineRelease(release.releaseID) }
        catch { recoveryError = "无法记录该安装包的校验失败：\(error.localizedDescription)" }
    }

    private func stageAndLaunchHelper(
        payload: URL,
        release: ReleaseVersion,
        expectedChannel: UpdateChannel,
        fileName: String,
        size: UInt64,
        sha256: String,
        architecture: UpdateArchitecture
    ) async throws {
        phase = .staging
        let artifact = UpdateArtifactDescriptor(
            target: architecture.artifactTarget,
            kind: "macos_app_zip",
            fileName: fileName,
            size: size,
            sha256: sha256
        )
        let status = UpdateTransactionStatus(
            transactionID: UUID(),
            release: release,
            artifact: artifact,
            phase: "Staged",
            receivedBytes: size
        )
        let targetBundle = currentBundleURL
        let staging = Task.detached(priority: .userInitiated) {
            try NativeUpdateInstaller.stageAppZip(
                payload: payload,
                release: release,
                expectedChannel: expectedChannel,
                status: status,
                targetBundle: targetBundle
            )
        }
        let journal = try await withTaskCancellationHandler { try await staging.value } onCancel: { staging.cancel() }
        var launched = false
        defer {
            if !launched { try? NativeUpdateInstaller.discardPreparedInstall(journal) }
        }
        let deadline = ContinuousClock.now + .seconds(180)
        while installationBlocked() || runtime?.updateActivityInProgress == true || !pushes.isEmpty || !pullServes.isEmpty {
            phase = .waitingForIdle
            guard ContinuousClock.now < deadline else {
                throw NativeUpdateError.message("正在传输文件、共享键鼠或音频，或执行迁移。请结束这些操作后重试更新。")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        try Task.checkCancellation()
        _ = try NativeUpdateInstaller.launchHelper { [weak self] process in
            guard process.terminationStatus != 0 else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let notice = NativeUpdateInstaller.recover()?.failureNotice ?? "更新助手未能完成安装，请重试"
                self.phase = .failed(notice)
                self.handoffToHelper = false
            }
        }
        launched = true
        handoffToHelper = true
        phase = .launchingHelper
        // Never call terminate from inside this MainActor job: its nested shouldTerminate run loop cannot
        // drain the serial main queue, so the terminateLater reply Task never runs (deadlock seen on 381).
        MainRunLoopTerminationScheduler.scheduleDefaultTerminate()
    }
}
