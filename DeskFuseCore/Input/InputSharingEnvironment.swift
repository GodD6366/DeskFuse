import Foundation

public enum InputSharingEnvironmentRules {
    public static let maximumSSIDBytes = 32
    public static let maximumRules = 64
    public static let peerPresenceTimeoutMs: UInt64 = 12_000
    public static let ssidDebounceMs: UInt64 = 2_000

    public static func isValidSSID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumSSIDBytes
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    public static func sanitizedSSID(_ value: String?) -> String? {
        guard let value, isValidSSID(value) else { return nil }
        return value
    }
}

public enum InputLocalRoleState: Equatable, Sendable {
    /// Local device is the active controller and owns screen layout authoring and edge crossing.
    case activeController
    /// Another online device is the active controller for this Mac; local receiving is allowed.
    case controlled(controller: String)
    /// Local user explicitly closed/paused incoming control from the active remote controller.
    case controlledPaused(controller: String)
    /// Local controller role is saved, but suspended by a Wi-Fi rule or conflict while no
    /// online remote controller is currently managing this Mac.
    case controllerSuspended(elected: String?)
    /// No active controller yet on this machine or among connected peers.
    case waitingForController
}

public struct InputEnvironmentSnapshot: Equatable, Sendable {
    public let localControllerEnabled: Bool
    public let localClaimedAtMs: UInt64?
    public let effectiveSSID: String?
    public let observedSSID: String?
    public let adoptedFromPeer: Bool
    public let peerSSIDs: [String: String]
    public let peerReceiverPaused: Set<String>
    public let wifiRules: [String: String]
    public let candidates: [String]
    public let selectedController: String?
    public let localSuspended: Bool
    public let conflict: Bool
    public let pendingTransition: Bool
    public let layoutPending: Bool
    public let receiverPausedByUser: Bool
    public let roleState: InputLocalRoleState
    public let message: String

    public var canConfigureLayout: Bool {
        roleState == .activeController
    }

    public var preferredControllerForCurrentSSID: String? {
        effectiveSSID.flatMap { wifiRules[$0] }
    }

    public var controlledByPeer: String? {
        switch roleState {
        case let .controlled(controller), let .controlledPaused(controller):
            return controller
        case .activeController, .controllerSuspended, .waitingForController:
            return nil
        }
    }
}

/// Pure, deterministic controller-role and Wi-Fi scene state machine.
///
/// Environment policy remembers which device is controller per Wi-Fi SSID
/// without overwriting saved local controller intent or other networks' layouts.
/// Wi-Fi SSID is strictly a scene switch key, never a trust or authorization boundary.
public struct InputEnvironmentEngine: Equatable, Sendable {
    public struct PeerPresence: Equatable, Sendable {
        public let isController: Bool
        public let ssid: String?
        public let preferred: String?
        public let claimedAtMs: UInt64?
        public let receiverPaused: Bool
        public let seenMs: UInt64
    }

    private struct PendingSSID: Equatable, Sendable {
        let ssid: String?
        let sinceMs: UInt64
    }

    public let localDevice: String
    public private(set) var localControllerEnabled: Bool
    public private(set) var localClaimedAtMs: UInt64?
    public private(set) var rules: [String: String]
    public private(set) var temporaryController: String?
    public private(set) var observedSSID: String?
    public private(set) var effectiveSSID: String?
    public private(set) var layoutPending = false
    public private(set) var selectedController: String?
    public private(set) var localSuspended = false
    public private(set) var conflict = false
    public private(set) var pausedController: String?
    private var pausedControllerClaimedAtMs: UInt64?
    private var pendingSSID: PendingSSID?
    private var peers: [String: PeerPresence] = [:]
    private var lastClaimWinner: String?
    public private(set) var preferencesDirty = false

    public init(
        localDevice: String,
        localControllerEnabled: Bool = false,
        localClaimedAtMs: UInt64? = nil,
        rules: [String: String] = [:]
    ) {
        self.localDevice = localDevice
        self.localControllerEnabled = localControllerEnabled
        self.localClaimedAtMs = localControllerEnabled ? (localClaimedAtMs ?? 0) : nil
        self.rules = Self.sanitizedRules(rules)
    }

    private static func sanitizedRules(_ input: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (ssid, controller) in input.sorted(by: { $0.key < $1.key }) {
            guard result.count < InputSharingEnvironmentRules.maximumRules,
                  InputSharingEnvironmentRules.isValidSSID(ssid),
                  (try? DeviceID(fullFingerprint: controller)) != nil else { continue }
            result[ssid] = controller
        }
        return result
    }

    public mutating func observeLocalSSID(_ ssid: String?) {
        observedSSID = InputSharingEnvironmentRules.sanitizedSSID(ssid)
    }

    public mutating func receivePresence(
        from peer: String,
        isController: Bool,
        ssid: String?,
        preferred: String?,
        claimedAtMs: UInt64?,
        receiverPaused: Bool,
        nowMs: UInt64,
        trustedPeers: Set<String>
    ) {
        guard peer != localDevice, trustedPeers.contains(peer) else { return }
        let cleanSSID = InputSharingEnvironmentRules.sanitizedSSID(ssid)
        let cleanPreferred: String? = preferred.flatMap { candidate in
            guard candidate == localDevice || trustedPeers.contains(candidate) else { return nil }
            return candidate
        }
        let cleanClaim = isController ? claimedAtMs : nil
        peers[peer] = PeerPresence(
            isController: isController,
            ssid: cleanSSID,
            preferred: cleanPreferred,
            claimedAtMs: cleanClaim,
            receiverPaused: receiverPaused,
            seenMs: nowMs
        )
        // A newer same-scene claim outranks an older explicit pick; otherwise the
        // pick counts as a unanimous rule and both Macs stay controller forever.
        if let claim = cleanClaim, let temporary = temporaryController, temporary != peer,
           cleanSSID == nil || cleanSSID == effectiveSSID {
            let temporaryClaim: UInt64? = temporary == localDevice
                ? (localControllerEnabled ? localClaimedAtMs : nil)
                : (peers[temporary]?.isController == true ? peers[temporary]?.claimedAtMs : nil)
            if temporaryClaim.map({ claim > $0 }) ?? true {
                temporaryController = nil
            }
        }
        // If a paused remote controller starts a fresh enable cycle (newer claim timestamp),
        // lift the pause for the old cycle just like v1 activation intents.
        if pausedController == peer,
           !isController || (cleanClaim != nil && pausedControllerClaimedAtMs != nil && cleanClaim! > pausedControllerClaimedAtMs!) {
            pausedController = nil
            pausedControllerClaimedAtMs = nil
        }
    }

    public mutating func receiveSelection(
        from peer: String,
        controller: String,
        ssid: String?,
        remember: Bool,
        trustedPeers: Set<String>,
        wallClockMs: UInt64
    ) {
        guard peer != localDevice, trustedPeers.contains(peer) else { return }
        guard controller == localDevice || trustedPeers.contains(controller) else { return }
        let cleanSSID = InputSharingEnvironmentRules.sanitizedSSID(ssid)
        if controller == localDevice, localControllerEnabled {
            localClaimedAtMs = wallClockMs
            preferencesDirty = true
        }
        // An active local controller is not silently overwritten by a remote selection;
        // handover between two controllers is decided by newest controller claim or local action.
        if localControllerEnabled && !localSuspended {
            return
        }
        if remember, let observed = observedSSID, observed != cleanSSID {
            return
        }
        if remember, cleanSSID != effectiveSSID, observedSSID != nil {
            return
        }
        temporaryController = controller
        if remember, let cleanSSID,
           rules[cleanSSID] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
            if rules[cleanSSID] != controller {
                rules[cleanSSID] = controller
                preferencesDirty = true
            }
        }
    }

    public mutating func receiveForgetEnvironment(from peer: String, ssid: String, trustedPeers: Set<String>) {
        guard peer != localDevice, trustedPeers.contains(peer),
              InputSharingEnvironmentRules.isValidSSID(ssid) else { return }
        if rules.removeValue(forKey: ssid) != nil {
            preferencesDirty = true
        }
        if effectiveSSID == ssid {
            temporaryController = nil
        }
    }

    public mutating func removeOfflinePeer(_ peer: String) {
        peers.removeValue(forKey: peer)
        if pausedController == peer {
            pausedController = nil
            pausedControllerClaimedAtMs = nil
        }
    }

    public mutating func forgetPeer(_ peer: String) {
        peers.removeValue(forKey: peer)
        let before = rules.count
        rules = rules.filter { $0.value != peer }
        if rules.count != before {
            preferencesDirty = true
        }
        if temporaryController == peer {
            temporaryController = nil
        }
        if selectedController == peer {
            selectedController = nil
        }
        if pausedController == peer {
            pausedController = nil
            pausedControllerClaimedAtMs = nil
        }
    }

    /// Explicitly enables this Mac as controller (or takes over if suspended),
    /// refreshing its claim timestamp and remembering the choice for the settled Wi-Fi.
    public mutating func enableLocalController(
        wallClockMs: UInt64,
        nowMs: UInt64,
        trustedPeers: Set<String>,
        connectedPeers: Set<String>,
        activeIncomingPeer: String?,
        isActivelyControlling: Bool
    ) -> [InputLeaseWireMessage] {
        localControllerEnabled = true
        localClaimedAtMs = max(wallClockMs, (localClaimedAtMs ?? 0) &+ 1)
        temporaryController = localDevice
        pausedController = nil
        pausedControllerClaimedAtMs = nil
        preferencesDirty = true

        var outgoing: [InputLeaseWireMessage] = []
        let settledSSID = pendingSSID == nil ? effectiveSSID : nil
        if let ssid = settledSSID,
           rules[ssid] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
            rules[ssid] = localDevice
        }
        tick(
            nowMs: nowMs,
            trustedPeers: trustedPeers,
            connectedPeers: connectedPeers,
            activeIncomingPeer: activeIncomingPeer,
            isActivelyControlling: isActivelyControlling
        )
        outgoing.append(.controllerSelection(controller: localDevice, ssid: settledSSID, remember: settledSSID != nil))
        outgoing.append(presenceMessage())
        return outgoing
    }

    /// Explicitly stops this Mac from acting as controller and forgets the current Wi-Fi rule if it pointed here.
    public mutating func stopLocalController(
        nowMs: UInt64,
        trustedPeers: Set<String>,
        connectedPeers: Set<String>,
        activeIncomingPeer: String?,
        isActivelyControlling: Bool
    ) -> [InputLeaseWireMessage] {
        localControllerEnabled = false
        localClaimedAtMs = nil
        if temporaryController == localDevice {
            temporaryController = nil
        }
        var outgoing: [InputLeaseWireMessage] = []
        if let ssid = effectiveSSID, pendingSSID == nil, rules[ssid] == localDevice {
            rules.removeValue(forKey: ssid)
            outgoing.append(.forgetControllerEnvironment(ssid: ssid))
        }
        preferencesDirty = true
        tick(
            nowMs: nowMs,
            trustedPeers: trustedPeers,
            connectedPeers: connectedPeers,
            activeIncomingPeer: activeIncomingPeer,
            isActivelyControlling: isActivelyControlling
        )
        outgoing.append(presenceMessage())
        return outgoing
    }

    /// Called on the controlled side when the user clicks "关闭控制".
    public mutating func closeIncomingControl(currentController: String?) -> InputLeaseWireMessage {
        if let controller = currentController ?? selectedController, controller != localDevice {
            pausedController = controller
            pausedControllerClaimedAtMs = peers[controller]?.claimedAtMs
        }
        return presenceMessage()
    }

    /// Called on the controlled side when the user clicks "恢复被控".
    public mutating func resumeIncomingControl() -> InputLeaseWireMessage {
        pausedController = nil
        pausedControllerClaimedAtMs = nil
        return presenceMessage()
    }

    public mutating func forgetRule(ssid: String) -> InputLeaseWireMessage? {
        guard InputSharingEnvironmentRules.isValidSSID(ssid) else { return nil }
        if rules.removeValue(forKey: ssid) != nil {
            preferencesDirty = true
        }
        if effectiveSSID == ssid {
            temporaryController = nil
        }
        return .forgetControllerEnvironment(ssid: ssid)
    }

    public func presenceMessage() -> InputLeaseWireMessage {
        let own = temporaryController ?? effectiveSSID.flatMap { rules[$0] }
        return .controllerPresence(
            isController: localControllerEnabled,
            ssid: observedSSID,
            preferredController: own,
            claimedAtMs: localControllerEnabled ? localClaimedAtMs : nil,
            receiverPaused: pausedController != nil
        )
    }

    private func newestControllerClaim(candidates: [String]) -> String? {
        var best: (claimedAtMs: UInt64, device: String)?
        for candidate in candidates {
            let claimed: UInt64? = if candidate == localDevice {
                localControllerEnabled ? localClaimedAtMs : nil
            } else {
                peers[candidate]?.isController == true ? peers[candidate]?.claimedAtMs : nil
            }
            guard let claimed else { continue }
            if let current = best {
                if claimed > current.claimedAtMs || (claimed == current.claimedAtMs && candidate > current.device) {
                    best = (claimed, candidate)
                }
            } else {
                best = (claimed, candidate)
            }
        }
        return best?.device
    }

    public mutating func tick(
        nowMs: UInt64,
        trustedPeers: Set<String>,
        connectedPeers: Set<String>,
        activeIncomingPeer: String?,
        isActivelyControlling: Bool
    ) {
        peers = peers.filter { peer, presence in
            trustedPeers.contains(peer)
                && connectedPeers.contains(peer)
                && nowMs >= presence.seenMs
                && nowMs - presence.seenMs < InputSharingEnvironmentRules.peerPresenceTimeoutMs
        }

        let remoteSSIDs = Set(peers.values.compactMap(\.ssid))
        let ambiguous: Bool = if let observed = observedSSID {
            remoteSSIDs.contains { $0 != observed }
        } else {
            remoteSSIDs.count > 1
        }
        let candidateSSID: String? = observedSSID ?? (remoteSSIDs.count == 1 ? remoteSSIDs.first : nil)

        if candidateSSID != effectiveSSID {
            if pendingSSID == nil || pendingSSID?.ssid != candidateSSID {
                pendingSSID = PendingSSID(ssid: candidateSSID, sinceMs: nowMs)
            }
            let delayMs: UInt64 = observedSSID != nil ? 0 : InputSharingEnvironmentRules.ssidDebounceMs
            if let pending = pendingSSID,
               nowMs >= pending.sinceMs,
               nowMs - pending.sinceMs >= delayMs,
               !isActivelyControlling {
                effectiveSSID = candidateSSID
                temporaryController = nil
                pendingSSID = nil
                layoutPending = true
            }
        } else {
            pendingSSID = nil
        }

        var candidates = peers.compactMap { $0.value.isController ? $0.key : nil }
        if localControllerEnabled {
            candidates.append(localDevice)
        }
        candidates = Array(Set(candidates)).sorted()

        let own = temporaryController ?? effectiveSSID.flatMap { rules[$0] }
        var votes: Set<String> = []
        if let own {
            votes.insert(own)
        }
        if temporaryController == nil {
            for presence in peers.values {
                if presence.ssid == nil || presence.ssid == effectiveSSID,
                   let preferred = presence.preferred {
                    votes.insert(preferred)
                }
            }
        }

        var nextConflict = (ambiguous && temporaryController == nil)
            || votes.count > 1
            || (votes.isEmpty && candidates.count > 1)
        let requested: String? = if nextConflict {
            nil
        } else {
            votes.first ?? (candidates.count == 1 ? candidates[0] : nil)
        }
        var remoteRequest = localControllerEnabled
            && temporaryController == nil
            && own != requested
            && requested != nil
            && requested != localDevice
        nextConflict = nextConflict || remoteRequest
        var nextSelected: String? = remoteRequest ? nil : requested

        // Multi-controller arbitration:
        // - If all devices unanimously agree on a saved Wi-Fi rule for this network, honor it.
        // - If a peer is still reporting a *different* SSID (e.g. mid-transition between Wi-Fis),
        //   never let its stale claim from another network override a saved rule for this SSID.
        // - Otherwise (same-scene conflict, new takeover, or no rule), the most recently claimed
        //   controller on this scene wins, preventing dual-controller deadlocks.
        let unanimousSavedRule = !nextConflict && own != nil && nextSelected == own
        let sameSceneCandidates = candidates.filter { candidate in
            if candidate == localDevice { return true }
            guard let peerSSID = peers[candidate]?.ssid else { return true }
            return peerSSID == effectiveSSID
        }
        var claimWinner: String?
        if sameSceneCandidates.count > 1, !unanimousSavedRule {
            claimWinner = newestControllerClaim(candidates: sameSceneCandidates)
            if let winner = claimWinner {
                nextConflict = false
                remoteRequest = false
                nextSelected = winner
            }
        }
        lastClaimWinner = claimWinner

        let incomingHolds: Bool = if let incoming = activeIncomingPeer {
            nextSelected.map { elected in
                let electedDifferentAndOnline = elected != incoming && (elected == localDevice || candidates.contains(elected))
                return !electedDifferentAndOnline || (candidates.contains(incoming) && claimWinner != elected)
            } ?? true
        } else {
            false
        }

        if !isActivelyControlling, pendingSSID == nil, !incomingHolds {
            if !nextConflict || selectedController == nil || (own == nil && !remoteRequest) {
                selectedController = nextSelected
                localSuspended = nextSelected.map { $0 != localDevice } ?? false

                // Silently remember the settled effective controller for the current Wi-Fi,
                // or clear it if local controller turned off and no replacement is active.
                // Never overwrite a network's saved rule while peer SSIDs are mismatched/in-transition.
                if let ssid = effectiveSSID, !ambiguous {
                    if !localControllerEnabled, temporaryController == nil,
                       nextSelected == nil, rules[ssid] == localDevice {
                        rules.removeValue(forKey: ssid)
                        preferencesDirty = true
                    } else if let winner = nextSelected,
                              sameSceneCandidates.contains(winner),
                              rules[ssid] != winner,
                              rules[ssid] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
                        rules[ssid] = winner
                        preferencesDirty = true
                    }
                }
            }
        }

        if let paused = pausedController, selectedController != paused, activeIncomingPeer != paused {
            pausedController = nil
            pausedControllerClaimedAtMs = nil
        }

        conflict = nextConflict
    }

    public mutating func consumeLayoutPending(
        activeIncomingPeer: String?,
        connectedPeers: Set<String>,
        isActivelyControlling: Bool
    ) -> Bool {
        let current = snapshot(activeIncomingPeer: activeIncomingPeer, connectedPeers: connectedPeers)
        guard layoutPending, pendingSSID == nil, !isActivelyControlling,
              activeIncomingPeer == nil, current.canConfigureLayout else {
            return false
        }
        layoutPending = false
        return true
    }

    public mutating func consumePreferencesDirty() -> Bool {
        defer { preferencesDirty = false }
        return preferencesDirty
    }

    public func snapshot(activeIncomingPeer: String?, connectedPeers: Set<String>) -> InputEnvironmentSnapshot {
        var candidates = peers.compactMap { $0.value.isController ? $0.key : nil }
        if localControllerEnabled {
            candidates.append(localDevice)
        }
        candidates = Array(Set(candidates)).sorted()

        let roleState: InputLocalRoleState
        if let incoming = activeIncomingPeer {
            roleState = pausedController == incoming
                ? .controlledPaused(controller: incoming)
                : .controlled(controller: incoming)
        } else if localControllerEnabled && !localSuspended {
            roleState = .activeController
        } else if let selected = selectedController,
                  selected != localDevice,
                  connectedPeers.contains(selected),
                  peers[selected]?.isController == true {
            roleState = pausedController == selected
                ? .controlledPaused(controller: selected)
                : .controlled(controller: selected)
        } else if localControllerEnabled && localSuspended {
            roleState = .controllerSuspended(elected: selectedController)
        } else {
            roleState = .waitingForController
        }

        let own = temporaryController ?? effectiveSSID.flatMap { rules[$0] }
        let message: String
        if pendingSSID != nil {
            message = "正在等待 Wi-Fi 场景稳定…"
        } else if conflict {
            message = "检测到多个主控或场景规则冲突，请选择本次主控"
        } else if localControllerEnabled && lastClaimWinner != nil && lastClaimWinner != localDevice {
            message = "另一台设备最近被设为主控，本机已自动转为被控"
        } else if let selected = selectedController, !candidates.contains(selected) {
            message = "该 Wi-Fi 的首选主控不在线；保留本地操作，可临时选择其他主控"
        } else if own != nil {
            message = "已应用 Wi-Fi 场景主控选择，原有主控设置与布局保持保存"
        } else {
            message = "沿用当前主控与布局；Wi-Fi 仅用于匹配已保存的场景"
        }

        let peerSSIDs = peers.reduce(into: [String: String]()) { partial, item in
            if let ssid = item.value.ssid {
                partial[item.key] = ssid
            }
        }
        let peerReceiverPaused = Set(peers.compactMap { $0.value.receiverPaused ? $0.key : nil })

        return InputEnvironmentSnapshot(
            localControllerEnabled: localControllerEnabled,
            localClaimedAtMs: localClaimedAtMs,
            effectiveSSID: effectiveSSID,
            observedSSID: observedSSID,
            adoptedFromPeer: effectiveSSID != nil && effectiveSSID != observedSSID,
            peerSSIDs: peerSSIDs,
            peerReceiverPaused: peerReceiverPaused,
            wifiRules: rules,
            candidates: candidates,
            selectedController: selectedController,
            localSuspended: localSuspended,
            conflict: conflict,
            pendingTransition: pendingSSID != nil,
            layoutPending: layoutPending,
            receiverPausedByUser: pausedController != nil,
            roleState: roleState,
            message: message
        )
    }
}
