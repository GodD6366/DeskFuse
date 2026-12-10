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

    /// Automatic public release check cadence (every 12 hours).
    static let defaultAutomaticCheckInterval: TimeInterval = 12 * 60 * 60
    static let defaultInitialCheckDelay: Duration = .seconds(3)
    static let defaultWakeSettleDelay: Duration = .seconds(5)
    private static let dismissedReleaseDefaultsKey = "df.native.update.dismissedReleaseID"

    struct UpdatePrompt: Equatable {
        enum Source: Equatable {
            case github(GitHubReleaseParser.VerifiedGitHubOffer)
            case lanOffer(PeerUpdateState)
            case lanVersion(peerID: String, peerName: String, info: PeerUpdateVersion)
        }

        let source: Source
        let release: ReleaseVersion
        let releaseNotes: ParsedReleaseNotes
        let packageSize: UInt64?
        let releasePageURL: URL?
        let sourceLabel: String
        let canStartDirectInstall: Bool
        let isManualDownloadOnly: Bool

        var releaseID: String { release.releaseID }
        var versionText: String { "v\(release.version)" }

        var cardHeadline: String {
            if let headline = releaseNotes.headline, !headline.isEmpty {
                return headline
            }
            for block in releaseNotes.blocks {
                let candidate: String? = switch block {
                case let .bullet(text), let .paragraph(text): text
                case .heading, .quote: nil
                }
                if let candidate {
                    let cleaned = candidate
                        .replacingOccurrences(of: "**", with: "")
                        .replacingOccurrences(of: "`", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        return cleaned
                    }
                }
            }
            switch source {
            case .github:
                return "点击查看更新内容"
            case let .lanOffer(peer):
                return "来自「\(peer.peerName)」· 点击更新"
            case let .lanVersion(_, peerName, _):
                return "来自「\(peerName)」· 点击更新"
            }
        }
    }

    let channel: UpdateChannel
    let currentRelease: ReleaseVersion?
    let currentBundleURL: URL?
    let architecture: UpdateArchitecture = .current
    let automaticCheckInterval: TimeInterval

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isBackgroundChecking = false
    @Published private(set) var lastFailureWasInstall = false
    @Published private(set) var dismissedReleaseID: String?
    private(set) var localPackage: NativeUpdateConnection.LocalPackage?
    @Published private(set) var githubOffer: GitHubReleaseParser.VerifiedGitHubOffer?
    @Published private(set) var lastCheckedAt: Date?
    private(set) var lastCheckAttemptAt: Date?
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
    var onWillHandoffToHelper: (@MainActor () -> Void)?

    private(set) var handoffToHelper = false

    private weak var runtime: AppRuntime?
    private var started = false
    private var isEphemeral = false
    private var activeTask: Task<Void, Never>?
    private var activeGitHubCheckTask: Task<Void, Never>?
    private var activeGitHubCheckUserInitiated = false
    private var activePeerDownloadSession: DevicesPeerSession?
    private var localPackageTask: Task<NativeUpdateConnection.LocalPackage, any Error>?
    private var periodicCheckTask: Task<Void, Never>?
    private var wakeCheckTask: Task<Void, Never>?
    private var wakeObserver: (any NSObjectProtocol)?
    private let githubClient: NativeGitHubUpdateClient
    private let initialCheckDelay: Duration
    private let wakeSettleDelay: Duration
    private let now: @MainActor () -> Date
    private let userDefaults: UserDefaults

    init(
        runtime: AppRuntime,
        bundleURL: URL? = try? NativeUpdateInstaller.currentBundle(),
        githubClient: NativeGitHubUpdateClient = NativeGitHubUpdateClient(),
        automaticCheckInterval: TimeInterval = NativeUpdateModel.defaultAutomaticCheckInterval,
        initialCheckDelay: Duration = NativeUpdateModel.defaultInitialCheckDelay,
        wakeSettleDelay: Duration = NativeUpdateModel.defaultWakeSettleDelay,
        now: @escaping @MainActor () -> Date = Date.init,
        userDefaults: UserDefaults = .standard
    ) {
        self.runtime = runtime
        self.currentBundleURL = bundleURL
        self.githubClient = githubClient
        self.automaticCheckInterval = max(0.01, automaticCheckInterval)
        self.initialCheckDelay = initialCheckDelay
        self.wakeSettleDelay = wakeSettleDelay
        self.now = now
        self.userDefaults = userDefaults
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

    /// Primary installable/notifiable update shown by the bottom-left sidebar update card.
    var activeUpdatePrompt: UpdatePrompt? {
        let publicOffer = (channel == .github && hasNewerGitHubOffer) ? githubOffer : nil
        if let peer = newerPeerOffer {
            if let publicOffer, publicOffer.release.isNewer(than: peer.offer.release) {
                return makeGitHubPrompt(publicOffer)
            }
            let matchingNotes = githubOffer.flatMap {
                $0.release.version == peer.offer.release.version ? $0.parsedReleaseNotes : nil
            } ?? ParsedReleaseNotes(headline: nil, publishedDate: nil, blocks: [])
            let matchingURL = githubOffer.flatMap {
                $0.release.version == peer.offer.release.version ? URL(string: $0.releasePageURL) : nil
            }
            return UpdatePrompt(
                source: .lanOffer(peer),
                release: peer.offer.release,
                releaseNotes: matchingNotes,
                packageSize: peer.offer.size,
                releasePageURL: matchingURL,
                sourceLabel: "局域网 · \(peer.peerName)",
                canStartDirectInstall: canAutoInstall && runtime?.peerSession(forFingerprint: peer.peerID) != nil,
                isManualDownloadOnly: false
            )
        }
        if let publicOffer {
            return makeGitHubPrompt(publicOffer)
        }
        if let peer = newerPeerVersion {
            let name = peerName(peer.peerID)
            let session = runtime?.peerSession(forFingerprint: peer.peerID)
            let matchingNotes = githubOffer.flatMap {
                $0.release.version == peer.info.release.version ? $0.parsedReleaseNotes : nil
            } ?? ParsedReleaseNotes(headline: nil, publishedDate: nil, blocks: [])
            let matchingURL = githubOffer.flatMap {
                $0.release.version == peer.info.release.version ? URL(string: $0.releasePageURL) : nil
            }
            return UpdatePrompt(
                source: .lanVersion(peerID: peer.peerID, peerName: name, info: peer.info),
                release: peer.info.release,
                releaseNotes: matchingNotes,
                packageSize: nil,
                releasePageURL: matchingURL,
                sourceLabel: "局域网 · \(name)",
                canStartDirectInstall: canAutoInstall && session?.canRequestPeerOffer == true,
                isManualDownloadOnly: false
            )
        }
        return nil
    }

    /// Update displayed inside the release-notes sheet (also supports viewing a GitHub offer checked manually in dev builds).
    var sheetUpdatePrompt: UpdatePrompt? {
        if let activeUpdatePrompt {
            return activeUpdatePrompt
        }
        if hasNewerGitHubOffer, let offer = githubOffer {
            return makeGitHubPrompt(offer)
        }
        return nil
    }

    var isUpdateInstallActive: Bool {
        switch phase {
        case .downloading, .staging, .waitingForIdle, .launchingHelper:
            return true
        case .idle, .checking, .failed:
            return false
        }
    }

    var shouldShowSidebarUpdateCard: Bool {
        if isUpdateInstallActive {
            return true
        }
        if case .failed = phase, lastFailureWasInstall {
            return true
        }
        guard let prompt = activeUpdatePrompt else { return false }
        return dismissedReleaseID != prompt.releaseID
    }

    private func makeGitHubPrompt(_ offer: GitHubReleaseParser.VerifiedGitHubOffer) -> UpdatePrompt {
        let direct = channel == .github && canAutoInstall
        return UpdatePrompt(
            source: .github(offer),
            release: offer.release,
            releaseNotes: offer.parsedReleaseNotes,
            packageSize: offer.size,
            releasePageURL: URL(string: offer.releasePageURL),
            sourceLabel: "GitHub 发行版",
            canStartDirectInstall: direct,
            isManualDownloadOnly: !direct
        )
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
        isEphemeral = ephemeral
        guard !ephemeral else { return }

        dismissedReleaseID = userDefaults.string(forKey: Self.dismissedReleaseDefaultsKey)

        if let result = NativeUpdateInstaller.recover() {
            recoveryError = result.failureNotice
            updatedNotice = result.successNotice
        }
        if channel == .github {
            startPeriodicGitHubChecks()
            installWakeObserver()
        }
    }

    func stop() {
        periodicCheckTask?.cancel()
        periodicCheckTask = nil
        wakeCheckTask?.cancel()
        wakeCheckTask = nil
        activeGitHubCheckTask?.cancel()
        activeGitHubCheckTask = nil
        activeGitHubCheckUserInitiated = false
        isBackgroundChecking = false
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        for task in autoPushTasks.values { task.cancel() }
        autoPushTasks.removeAll()
        for peerID in Array(pushes.keys) { cancelPush(peerID: peerID) }
        cancelActiveUpdate()
    }

    func dismissUpdateCard() {
        guard !isUpdateInstallActive else { return }
        if case .failed = phase {
            phase = .idle
            lastFailureWasInstall = false
        }
        guard let prompt = activeUpdatePrompt else { return }
        dismissedReleaseID = prompt.releaseID
        if !isEphemeral {
            userDefaults.set(prompt.releaseID, forKey: Self.dismissedReleaseDefaultsKey)
        }
    }

    private func clearDismissedUpdateCard() {
        dismissedReleaseID = nil
        if !isEphemeral {
            userDefaults.removeObject(forKey: Self.dismissedReleaseDefaultsKey)
        }
    }

    /// Runs the standard update flow for the currently prompted release.
    func startPromptedUpdate() {
        guard let prompt = activeUpdatePrompt else { return }
        switch prompt.source {
        case .github:
            installGitHubUpdate()
        case let .lanOffer(peer):
            if let session = runtime?.peerSession(forFingerprint: peer.peerID) {
                installFromPeer(peerID: peer.peerID, session: session)
            } else {
                lastFailureWasInstall = true
                phase = .failed("对端设备「\(peer.peerName)」当前未连接，无法开始局域网更新")
            }
        case let .lanVersion(peerID, peerName, _):
            if let session = runtime?.peerSession(forFingerprint: peerID), session.canRequestPeerOffer {
                requestUpdate(fromPeer: peerID, session: session)
            } else {
                lastFailureWasInstall = true
                phase = .failed("无法向「\(peerName)」请求更新包，请在对方设备上推送")
            }
        }
    }

    /// Triggered after macOS wakes from sleep so long sleeps immediately catch up on the 12-hour schedule.
    func handleSystemWake() {
        guard started, !isEphemeral, channel == .github else { return }
        wakeCheckTask?.cancel()
        let settle = wakeSettleDelay
        wakeCheckTask = Task { [weak self] in
            do {
                try await Task.sleep(for: settle)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.runScheduledGitHubCheckIfDue(forceInitial: false)
        }
    }

    private func startPeriodicGitHubChecks() {
        periodicCheckTask?.cancel()
        let delay = initialCheckDelay
        periodicCheckTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                await self.runScheduledGitHubCheckIfDue(forceInitial: self.lastCheckAttemptAt == nil)
                let waitSeconds = self.secondsUntilNextScheduledCheck()
                do {
                    try await Task.sleep(for: .seconds(waitSeconds))
                } catch {
                    return
                }
            }
        }
    }

    private func installWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
    }

    private func secondsUntilNextScheduledCheck() -> TimeInterval {
        guard let lastAttempt = lastCheckAttemptAt else {
            return automaticCheckInterval
        }
        let elapsed = max(0, now().timeIntervalSince(lastAttempt))
        let remaining = automaticCheckInterval - elapsed
        if remaining > 0.005 {
            return remaining
        }
        // If a scheduled tick was skipped while busy, retry soon instead of spinning tightly.
        return min(60, automaticCheckInterval)
    }

    private func runScheduledGitHubCheckIfDue(forceInitial: Bool) async {
        guard channel == .github, !isBusy, !isBackgroundChecking else { return }
        if !forceInitial, let lastAttempt = lastCheckAttemptAt {
            let elapsed = now().timeIntervalSince(lastAttempt)
            guard elapsed >= automaticCheckInterval else { return }
        }
        await checkGitHubUpdates(userInitiated: false)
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
        clearDismissedUpdateCard()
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
        // If a background check is already running and the user clicks "检查更新",
        // promote the in-flight check to user-initiated and await its real result instead of
        // silently returning and falsely reporting "已是最新版本".
        if let existing = activeGitHubCheckTask {
            if userInitiated, !activeGitHubCheckUserInitiated {
                activeGitHubCheckUserInitiated = true
                clearDismissedUpdateCard()
                lastFailureWasInstall = false
                phase = .checking
                statusNote = nil
            }
            await existing.value
            return
        }
        guard !isBusy else { return }
        lastCheckAttemptAt = now()
        activeGitHubCheckUserInitiated = userInitiated
        if userInitiated {
            clearDismissedUpdateCard()
            lastFailureWasInstall = false
            phase = .checking
            statusNote = nil
        } else {
            isBackgroundChecking = true
        }
        let checkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isBackgroundChecking = false
                self.activeGitHubCheckTask = nil
                self.activeGitHubCheckUserInitiated = false
            }
            let previousOfferID = self.githubOffer?.release.releaseID
            do {
                let latest = try await self.githubClient.checkLatest(architecture: self.architecture)
                let effectiveUserInitiated = userInitiated || self.activeGitHubCheckUserInitiated
                self.lastCheckedAt = self.now()
                self.githubOffer = latest
                if effectiveUserInitiated {
                    self.phase = .idle
                } else if case .failed = self.phase {
                    if !self.lastFailureWasInstall || latest?.release.releaseID != previousOfferID {
                        self.phase = .idle
                        self.lastFailureWasInstall = false
                    }
                }
                if let latest {
                    if NativeUpdateInstaller.isQuarantined(latest.release.releaseID) {
                        if effectiveUserInitiated {
                            self.statusNote = "版本 \(latest.release.displayLabel) 上次验证失败，已跳过"
                        }
                    } else if let currentRelease = self.currentRelease, !latest.release.isNewer(than: currentRelease) {
                        if effectiveUserInitiated {
                            self.statusNote = "已是最新版本"
                        }
                    } else {
                        self.statusNote = "发现新版本 \(latest.release.displayLabel)"
                    }
                } else if effectiveUserInitiated {
                    self.statusNote = "暂未找到适用于当前架构的发行版"
                }
            } catch {
                let effectiveUserInitiated = userInitiated || self.activeGitHubCheckUserInitiated
                DFLog.warning("update", "检查 GitHub 更新失败：\(error.localizedDescription)")
                if effectiveUserInitiated {
                    self.lastFailureWasInstall = false
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }
        activeGitHubCheckTask = checkTask
        await checkTask.value
    }

    func installGitHubUpdate() {
        guard !isBusy, let offer = githubOffer else { return }
        guard channel == .github else {
            lastFailureWasInstall = true
            phase = .failed("当前为\(channel.displayTitle)，请使用对应通道或手动下载安装")
            return
        }
        guard canAutoInstall else {
            lastFailureWasInstall = true
            phase = .failed(installLocationHint)
            return
        }
        guard !NativeUpdateInstaller.isQuarantined(offer.release.releaseID) else {
            lastFailureWasInstall = true
            phase = .failed("该版本上次验证失败，请等待后续版本或手动安装")
            return
        }
        guard let currentRelease, offer.release.isNewer(than: currentRelease) else {
            lastFailureWasInstall = true
            phase = .failed("当前已安装不低于该版本的 DeskFuse")
            return
        }
        DFLog.info("update", "开始从 GitHub 下载更新：\(offer.release.displayLabel)（\(offer.size) 字节）")
        lastFailureWasInstall = false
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
            lastFailureWasInstall = true
            phase = .failed("对端更新通道（\(offer.channel.displayTitle)）与本机不一致")
            return
        }
        guard offer.architecture == architecture else {
            lastFailureWasInstall = true
            phase = .failed("对端安装包架构（\(offer.architecture.rawValue)）与本机不一致")
            return
        }
        guard canAutoInstall else {
            lastFailureWasInstall = true
            phase = .failed(installLocationHint)
            return
        }
        guard !NativeUpdateInstaller.isQuarantined(offer.release.releaseID) else {
            lastFailureWasInstall = true
            phase = .failed("该版本上次验证失败，请等待后续版本或手动安装")
            return
        }
        guard let currentRelease, offer.release.isNewer(than: currentRelease) else {
            lastFailureWasInstall = true
            phase = .failed("本机版本已不低于对端")
            return
        }
        lastFailureWasInstall = false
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
        DFLog.error("update", "安装更新 \(release.displayLabel) 失败", error: error)
        lastFailureWasInstall = true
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
        DFLog.info("update", "开始校验并暂存安装包：\(release.displayLabel)")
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
                DFLog.error("update", "外部更新助手异常退出（code=\(process.terminationStatus)）：\(notice)")
                self.lastFailureWasInstall = true
                self.phase = .failed(notice)
                self.handoffToHelper = false
            }
        }
        launched = true
        handoffToHelper = true
        phase = .launchingHelper
        DFLog.info("update", "外部更新助手已启动，准备退出主程序以替换安装 \(release.displayLabel)")
        // Close open modal sheets (such as UpdateReleaseSheet) before requesting NSApp.terminate:
        // AppKit silently cancels `terminate(nil)` whenever any window has an attached sheet,
        // which otherwise strands DeskFuseUpdateHelper until its 60s parent-exit timeout.
        onWillHandoffToHelper?()
        // Never call terminate from inside this MainActor job: its nested shouldTerminate run loop cannot
        // drain the serial main queue, so the terminateLater reply Task never runs (deadlock seen on 381).
        MainRunLoopTerminationScheduler.scheduleDefaultTerminate()
    }
}
