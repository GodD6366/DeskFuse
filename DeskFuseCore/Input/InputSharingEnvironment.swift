import CryptoKit
import Foundation

public enum InputSharingEnvironmentRules {
    public static let maximumSSIDBytes = 32
    public static let maximumRules = 64
    public static let peerPresenceTimeoutMs: UInt64 = 12_000
    public static let ssidDebounceMs: UInt64 = 2_000
    public static let thunderboltScenePrefix = "tb:"
    public static let thunderboltDigestHexLength = 16

    public static func isValidSSID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumSSIDBytes
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    public static func sanitizedSSID(_ value: String?) -> String? {
        guard let value, isValidSSID(value) else { return nil }
        return value
    }

    public static func isThunderboltSceneStorageKey(_ value: String) -> Bool {
        guard value.hasPrefix(thunderboltScenePrefix) else { return false }
        let hex = value.dropFirst(thunderboltScenePrefix.count)
        guard hex.count == thunderboltDigestHexLength else { return false }
        return hex.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func isValidSceneStorageKey(_ value: String) -> Bool {
        isThunderboltSceneStorageKey(value) || isValidSSID(value)
    }
}

public enum PeerLinkLocality: String, Equatable, Hashable, Sendable {
    /// Physical Thunderbolt bridge (`bridge0`-`bridge99`) or probe-verified Thunderbolt reachability.
    case thunderboltDirect
    /// Non-virtual physical interface on the same IPv4/LAN subnet.
    case sameLan
    /// Virtual tunnel interface (`utun*`/`ipsec*`/`ppp*`) or cross-subnet/WAN route.
    case remoteTunnel
    /// Default fallback when route/locality information is unavailable (legacy/tests).
    case unknown
}

public enum PeerSameDeskReason: Equatable, Hashable, Sendable {
    case thunderboltDirect
    case sameSSID
    case sameLanWired
    case sameLanIncluded
    case defaultLegacy
}

public enum PeerSceneScope: Equatable, Hashable, Sendable {
    case sameDesk(PeerSameDeskReason)
    case sameLanDifferentSSID(ssid: String)
    case otherLocation(ssid: String?)

    public var isSameDesk: Bool {
        if case .sameDesk = self { return true }
        return false
    }
}

public struct PeerLinkContext: Equatable, Hashable, Sendable {
    public let locality: PeerLinkLocality
    public let includedInCurrentScene: Bool

    public init(locality: PeerLinkLocality = .unknown, includedInCurrentScene: Bool = false) {
        self.locality = locality
        self.includedInCurrentScene = includedInCurrentScene
    }
}

public enum InputSceneKey: Equatable, Hashable, Sendable {
    case wifi(String)
    case thunderbolt([String])
    case defaultScene

    public static func thunderboltDigestHex(for peers: [String]) -> String? {
        let normalized = Array(Set(peers.filter { (try? DeviceID(fullFingerprint: $0)) != nil })).sorted()
        guard !normalized.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(normalized.joined(separator: ",").utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public var storageKey: String? {
        switch self {
        case let .wifi(ssid):
            return InputSharingEnvironmentRules.sanitizedSSID(ssid)
        case let .thunderbolt(peers):
            guard let hex = Self.thunderboltDigestHex(for: peers) else { return nil }
            return "\(InputSharingEnvironmentRules.thunderboltScenePrefix)\(hex)"
        case .defaultScene:
            return nil
        }
    }

    public var wifiSSID: String? {
        switch self {
        case let .wifi(ssid):
            return InputSharingEnvironmentRules.sanitizedSSID(ssid)
        case .thunderbolt, .defaultScene:
            return nil
        }
    }

    public var displayTitle: String? {
        switch self {
        case let .wifi(ssid):
            return InputSharingEnvironmentRules.sanitizedSSID(ssid)
        case let .thunderbolt(peers):
            return Self.thunderboltDigestHex(for: peers) != nil ? "雷电直连" : nil
        case .defaultScene:
            return nil
        }
    }
}

public struct PeerEnvironmentStatus: Equatable, Sendable, Identifiable {
    public var id: String { fingerprint }
    public let fingerprint: String
    public let ssid: String?
    public let locality: PeerLinkLocality
    public let scope: PeerSceneScope
    public let isController: Bool
    public let receiverPaused: Bool

    public init(
        fingerprint: String,
        ssid: String?,
        locality: PeerLinkLocality,
        scope: PeerSceneScope,
        isController: Bool,
        receiverPaused: Bool
    ) {
        self.fingerprint = fingerprint
        self.ssid = ssid
        self.locality = locality
        self.scope = scope
        self.isController = isController
        self.receiverPaused = receiverPaused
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
    public let sceneKey: InputSceneKey
    public let effectiveSSID: String?
    public let observedSSID: String?
    public let adoptedFromPeer: Bool
    public let peerSSIDs: [String: String]
    public let peerReceiverPaused: Set<String>
    public let peerStatuses: [PeerEnvironmentStatus]
    public let sameDeskPeers: Set<String>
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

    public var preferredControllerForCurrentScene: String? {
        sceneKey.storageKey.flatMap { wifiRules[$0] }
    }

    public var preferredControllerForCurrentSSID: String? {
        preferredControllerForCurrentScene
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

/// Pure, deterministic controller-role and desk-scene state machine.
///
/// Environment policy remembers which device is controller per physical desk scene
/// (Wi-Fi SSID or Thunderbolt direct link) without overwriting saved local controller
/// intent or other locations' layouts. Scene keys are strictly a scene-switch index,
/// never a trust or authorization boundary.
public struct InputEnvironmentEngine: Equatable, Sendable {
    public struct PeerPresence: Equatable, Sendable {
        public let isController: Bool
        public let ssid: String?
        public let preferred: String?
        public let claimedAtMs: UInt64?
        public let receiverPaused: Bool
        public let seenMs: UInt64
        public let locality: PeerLinkLocality
        public let includedInCurrentScene: Bool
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
    public private(set) var effectiveSceneKey: InputSceneKey = .defaultScene
    public private(set) var layoutPending = false
    public private(set) var selectedController: String?
    public private(set) var localSuspended = false
    public private(set) var conflict = false
    public private(set) var pausedController: String?
    private var pausedControllerClaimedAtMs: UInt64?
    private var pendingSSID: PendingSSID?
    private var peers: [String: PeerPresence] = [:]
    private var peerContexts: [String: PeerLinkContext] = [:]
    private var lastClaimWinner: String?
    // Physical takeovers select the live controller without rewriting an existing scene preference.
    private var handoffController: String?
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
        for (sceneKey, controller) in input.sorted(by: { $0.key < $1.key }) {
            guard result.count < InputSharingEnvironmentRules.maximumRules,
                  InputSharingEnvironmentRules.isValidSceneStorageKey(sceneKey),
                  (try? DeviceID(fullFingerprint: controller)) != nil else { continue }
            result[sceneKey] = controller
        }
        return result
    }

    public static func classifyPeerScope(
        localSSID: String?,
        peerSSID: String?,
        locality: PeerLinkLocality,
        includedInCurrentScene: Bool
    ) -> PeerSceneScope {
        let cleanLocal = InputSharingEnvironmentRules.sanitizedSSID(localSSID)
        let cleanPeer = InputSharingEnvironmentRules.sanitizedSSID(peerSSID)
        switch locality {
        case .thunderboltDirect:
            return .sameDesk(.thunderboltDirect)
        case .sameLan:
            if let cleanLocal, let cleanPeer {
                if cleanLocal == cleanPeer {
                    return .sameDesk(.sameSSID)
                }
                return includedInCurrentScene
                    ? .sameDesk(.sameLanIncluded)
                    : .sameLanDifferentSSID(ssid: cleanPeer)
            }
            return .sameDesk(.sameLanWired)
        case .remoteTunnel:
            if let cleanLocal, let cleanPeer, cleanLocal == cleanPeer {
                return .sameDesk(.sameSSID)
            }
            return .otherLocation(ssid: cleanPeer)
        case .unknown:
            if let cleanLocal, let cleanPeer {
                return cleanLocal == cleanPeer
                    ? .sameDesk(.sameSSID)
                    : .otherLocation(ssid: cleanPeer)
            }
            return .sameDesk(.defaultLegacy)
        }
    }

    private func scope(for presence: PeerPresence) -> PeerSceneScope {
        Self.classifyPeerScope(
            localSSID: effectiveSSID ?? observedSSID,
            peerSSID: presence.ssid,
            locality: presence.locality,
            includedInCurrentScene: presence.includedInCurrentScene
        )
    }

    public mutating func observeLocalSSID(_ ssid: String?) {
        observedSSID = InputSharingEnvironmentRules.sanitizedSSID(ssid)
    }

    public mutating func updatePeerContext(
        peer: String,
        locality: PeerLinkLocality,
        includedInCurrentScene: Bool
    ) {
        guard peer != localDevice else { return }
        let context = PeerLinkContext(locality: locality, includedInCurrentScene: includedInCurrentScene)
        peerContexts[peer] = context
        if let presence = peers[peer] {
            peers[peer] = PeerPresence(
                isController: presence.isController,
                ssid: presence.ssid,
                preferred: presence.preferred,
                claimedAtMs: presence.claimedAtMs,
                receiverPaused: presence.receiverPaused,
                seenMs: presence.seenMs,
                locality: locality,
                includedInCurrentScene: includedInCurrentScene
            )
        }
    }

    public mutating func receivePresence(
        from peer: String,
        isController: Bool,
        ssid: String?,
        preferred: String?,
        claimedAtMs: UInt64?,
        receiverPaused: Bool,
        nowMs: UInt64,
        trustedPeers: Set<String>,
        locality: PeerLinkLocality? = nil,
        includedInCurrentScene: Bool? = nil
    ) {
        guard peer != localDevice, trustedPeers.contains(peer) else { return }
        let cleanSSID = InputSharingEnvironmentRules.sanitizedSSID(ssid)
        let cleanPreferred: String? = preferred.flatMap { candidate in
            guard candidate == localDevice || trustedPeers.contains(candidate) else { return nil }
            return candidate
        }
        let cleanClaim = isController ? claimedAtMs : nil
        let existingContext = peerContexts[peer]
        let resolvedLocality = locality ?? existingContext?.locality ?? .unknown
        let resolvedIncluded = includedInCurrentScene ?? existingContext?.includedInCurrentScene ?? false
        if locality != nil || includedInCurrentScene != nil {
            peerContexts[peer] = PeerLinkContext(
                locality: resolvedLocality,
                includedInCurrentScene: resolvedIncluded
            )
        }
        let presence = PeerPresence(
            isController: isController,
            ssid: cleanSSID,
            preferred: cleanPreferred,
            claimedAtMs: cleanClaim,
            receiverPaused: receiverPaused,
            seenMs: nowMs,
            locality: resolvedLocality,
            includedInCurrentScene: resolvedIncluded
        )
        peers[peer] = presence
        // A newer same-desk claim outranks an older explicit pick; otherwise the
        // pick counts as a unanimous rule and both Macs stay controller forever.
        // Never allow an other-location or unincluded peer to clear our local pick.
        let peerScope = scope(for: presence)
        if let claim = cleanClaim, let temporary = temporaryController, temporary != peer,
           peerScope.isSameDesk {
            let temporaryClaim: UInt64? = temporary == localDevice
                ? (localControllerEnabled ? localClaimedAtMs : nil)
                : (peers[temporary]?.isController == true ? peers[temporary]?.claimedAtMs : nil)
            if temporaryClaim.map({ claim > $0 || (claim == $0 && peer > temporary) }) ?? true {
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

        let peerIsSameDesk: Bool
        if let presence = peers[peer] {
            peerIsSameDesk = scope(for: presence).isSameDesk
        } else if let ctx = peerContexts[peer] {
            peerIsSameDesk = Self.classifyPeerScope(
                localSSID: effectiveSSID ?? observedSSID,
                peerSSID: cleanSSID,
                locality: ctx.locality,
                includedInCurrentScene: ctx.includedInCurrentScene
            ).isSameDesk
        } else {
            let localSSID = effectiveSSID ?? observedSSID
            peerIsSameDesk = cleanSSID == nil || localSSID == nil || cleanSSID == localSSID
        }
        guard peerIsSameDesk else { return }

        if controller != localDevice, let controllerPresence = peers[controller], !scope(for: controllerPresence).isSameDesk {
            return
        }

        handoffController = remember ? nil : controller
        if controller == localDevice, localControllerEnabled {
            localClaimedAtMs = wallClockMs
            preferencesDirty = true
        }
        // An active local controller is not silently overwritten by a remote selection;
        // handover between two controllers is decided by newest controller claim or local action.
        if localControllerEnabled && !localSuspended {
            return
        }
        temporaryController = controller
        if remember, pendingSSID == nil {
            let targetKey = effectiveSceneKey.storageKey ?? observedSSID ?? cleanSSID
            if let targetKey,
               InputSharingEnvironmentRules.isValidSceneStorageKey(targetKey),
               rules[targetKey] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
                if rules[targetKey] != controller {
                    rules[targetKey] = controller
                    preferencesDirty = true
                }
            }
        }
    }

    public mutating func receiveForgetEnvironment(from peer: String, ssid: String, trustedPeers: Set<String>) {
        guard peer != localDevice, trustedPeers.contains(peer),
              InputSharingEnvironmentRules.isValidSceneStorageKey(ssid) else { return }
        let peerScope: PeerSceneScope? = peers[peer].map { scope(for: $0) }
            ?? peerContexts[peer].map {
                Self.classifyPeerScope(
                    localSSID: effectiveSSID ?? observedSSID,
                    peerSSID: ssid,
                    locality: $0.locality,
                    includedInCurrentScene: $0.includedInCurrentScene
                )
            }
        if let peerScope, !peerScope.isSameDesk, ssid != effectiveSSID, ssid != effectiveSceneKey.storageKey {
            return
        }
        if rules.removeValue(forKey: ssid) != nil {
            preferencesDirty = true
        }
        if effectiveSSID == ssid || effectiveSceneKey.storageKey == ssid {
            temporaryController = nil
        }
        if case .sameDesk(.thunderboltDirect) = peerScope,
           let localKey = effectiveSceneKey.storageKey,
           localKey != ssid,
           rules[localKey] == peer {
            rules.removeValue(forKey: localKey)
            preferencesDirty = true
            if temporaryController == peer {
                temporaryController = nil
            }
        }
    }

    public mutating func removeOfflinePeer(_ peer: String) {
        peers.removeValue(forKey: peer)
        peerContexts.removeValue(forKey: peer)
        if pausedController == peer {
            pausedController = nil
            pausedControllerClaimedAtMs = nil
        }
    }

    public mutating func forgetPeer(_ peer: String) {
        peers.removeValue(forKey: peer)
        peerContexts.removeValue(forKey: peer)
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
    /// refreshing its claim timestamp and remembering the choice for the settled desk scene.
    public mutating func enableLocalController(
        wallClockMs: UInt64,
        nowMs: UInt64,
        trustedPeers: Set<String>,
        connectedPeers: Set<String>,
        activeIncomingPeer: String?,
        isActivelyControlling: Bool,
        peerContexts incomingContexts: [String: PeerLinkContext] = [:],
        rememberSelection: Bool = true
    ) -> [InputLeaseWireMessage] {
        handoffController = rememberSelection ? nil : localDevice
        localControllerEnabled = true
        // Desk clocks need not agree. Advance past the newest observed local-desk
        // claim so a physical handoff does not lose to the previous controller.
        let latest = peers.values.reduce(localClaimedAtMs ?? 0) { value, peer in
            scope(for: peer).isSameDesk ? max(value, peer.claimedAtMs ?? 0) : value
        }
        localClaimedAtMs = max(wallClockMs, latest == .max ? latest : latest + 1)
        temporaryController = localDevice
        pausedController = nil
        pausedControllerClaimedAtMs = nil
        preferencesDirty = true

        var outgoing: [InputLeaseWireMessage] = []
        if rememberSelection, pendingSSID == nil, let storageKey = effectiveSceneKey.storageKey,
           rules[storageKey] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
            rules[storageKey] = localDevice
        }
        tick(
            nowMs: nowMs,
            trustedPeers: trustedPeers,
            connectedPeers: connectedPeers,
            activeIncomingPeer: activeIncomingPeer,
            isActivelyControlling: isActivelyControlling,
            peerContexts: incomingContexts
        )
        if temporaryController != localDevice {
            temporaryController = localDevice
            if rememberSelection, pendingSSID == nil, let storageKey = effectiveSceneKey.storageKey,
               rules[storageKey] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
                rules[storageKey] = localDevice
            }
            tick(
                nowMs: nowMs,
                trustedPeers: trustedPeers,
                connectedPeers: connectedPeers,
                activeIncomingPeer: activeIncomingPeer,
                isActivelyControlling: isActivelyControlling,
                peerContexts: incomingContexts
            )
        }
        let settledSSID = pendingSSID == nil ? effectiveSSID : nil
        let settledStorageKey = pendingSSID == nil ? effectiveSceneKey.storageKey : nil
        outgoing.append(.controllerSelection(
            controller: localDevice,
            ssid: settledSSID,
            remember: rememberSelection && settledStorageKey != nil
        ))
        outgoing.append(presenceMessage())
        return outgoing
    }

    /// Explicitly stops this Mac from acting as controller and forgets the current scene rule if it pointed here.
    public mutating func stopLocalController(
        nowMs: UInt64,
        trustedPeers: Set<String>,
        connectedPeers: Set<String>,
        activeIncomingPeer: String?,
        isActivelyControlling: Bool,
        peerContexts incomingContexts: [String: PeerLinkContext] = [:]
    ) -> [InputLeaseWireMessage] {
        handoffController = nil
        localControllerEnabled = false
        localClaimedAtMs = nil
        if temporaryController == localDevice {
            temporaryController = nil
        }
        var outgoing: [InputLeaseWireMessage] = []
        if let storageKey = effectiveSceneKey.storageKey, pendingSSID == nil, rules[storageKey] == localDevice {
            rules.removeValue(forKey: storageKey)
            if InputSharingEnvironmentRules.isValidSSID(storageKey) {
                outgoing.append(.forgetControllerEnvironment(ssid: storageKey))
            }
        }
        preferencesDirty = true
        tick(
            nowMs: nowMs,
            trustedPeers: trustedPeers,
            connectedPeers: connectedPeers,
            activeIncomingPeer: activeIncomingPeer,
            isActivelyControlling: isActivelyControlling,
            peerContexts: incomingContexts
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
        guard InputSharingEnvironmentRules.isValidSceneStorageKey(ssid) else { return nil }
        if rules.removeValue(forKey: ssid) != nil {
            preferencesDirty = true
        }
        if effectiveSSID == ssid || effectiveSceneKey.storageKey == ssid {
            temporaryController = nil
        }
        return InputSharingEnvironmentRules.isValidSSID(ssid) ? .forgetControllerEnvironment(ssid: ssid) : nil
    }

    public func presenceMessage() -> InputLeaseWireMessage {
        let own = temporaryController ?? effectiveSceneKey.storageKey.flatMap { rules[$0] }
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
        isActivelyControlling: Bool,
        peerContexts incomingContexts: [String: PeerLinkContext] = [:]
    ) {
        peers = peers.filter { peer, presence in
            trustedPeers.contains(peer)
                && connectedPeers.contains(peer)
                && nowMs >= presence.seenMs
                && nowMs - presence.seenMs < InputSharingEnvironmentRules.peerPresenceTimeoutMs
        }
        peerContexts = peerContexts.filter { peer, _ in
            trustedPeers.contains(peer) && connectedPeers.contains(peer)
        }
        for (peer, ctx) in incomingContexts where peer != localDevice && trustedPeers.contains(peer) && connectedPeers.contains(peer) {
            peerContexts[peer] = ctx
        }
        for (peer, presence) in peers {
            if let ctx = peerContexts[peer],
               presence.locality != ctx.locality || presence.includedInCurrentScene != ctx.includedInCurrentScene {
                peers[peer] = PeerPresence(
                    isController: presence.isController,
                    ssid: presence.ssid,
                    preferred: presence.preferred,
                    claimedAtMs: presence.claimedAtMs,
                    receiverPaused: presence.receiverPaused,
                    seenMs: presence.seenMs,
                    locality: ctx.locality,
                    includedInCurrentScene: ctx.includedInCurrentScene
                )
            }
        }

        // Only local peers (never remote tunnel peers) may lend a Wi-Fi SSID to a wired Mac.
        let localCandidateSSIDs = Set(
            peers.values
                .filter { $0.locality != .remoteTunnel }
                .compactMap(\.ssid)
        )
        let ambiguous: Bool = if observedSSID != nil {
            false
        } else {
            localCandidateSSIDs.count > 1
        }
        let candidateSSID: String? = observedSSID ?? (localCandidateSSIDs.count == 1 ? localCandidateSSIDs.first : nil)

        var ssidChanged = false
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
                ssidChanged = true
            }
        } else {
            pendingSSID = nil
        }

        var thunderboltPeerSet: Set<String> = []
        for (peer, presence) in peers where presence.locality == .thunderboltDirect {
            if (try? DeviceID(fullFingerprint: peer)) != nil {
                thunderboltPeerSet.insert(peer)
            }
        }
        for (peer, ctx) in peerContexts where ctx.locality == .thunderboltDirect && trustedPeers.contains(peer) && connectedPeers.contains(peer) {
            if (try? DeviceID(fullFingerprint: peer)) != nil {
                thunderboltPeerSet.insert(peer)
            }
        }
        let thunderboltPeers = thunderboltPeerSet.sorted()
        let candidateSceneKey: InputSceneKey = if let ssid = effectiveSSID {
            .wifi(ssid)
        } else if !thunderboltPeers.isEmpty {
            .thunderbolt(thunderboltPeers)
        } else {
            .defaultScene
        }
        if candidateSceneKey != effectiveSceneKey {
            if ssidChanged || !isActivelyControlling {
                effectiveSceneKey = candidateSceneKey
                handoffController = nil
                if !ssidChanged {
                    temporaryController = nil
                    layoutPending = true
                }
            }
        }

        let scopeByPeer: [String: PeerSceneScope] = peers.reduce(into: [:]) { partial, item in
            partial[item.key] = scope(for: item.value)
        }
        let sameDeskPeers = Set(scopeByPeer.compactMap { $0.value.isSameDesk ? $0.key : nil })

        var candidates = peers.compactMap { peer, presence in
            (presence.isController && sameDeskPeers.contains(peer)) ? peer : nil
        }
        if localControllerEnabled {
            candidates.append(localDevice)
        }
        candidates = Array(Set(candidates)).sorted()

        let sceneStorageKey = effectiveSceneKey.storageKey
        let own = temporaryController ?? sceneStorageKey.flatMap { rules[$0] }
        var votes: Set<String> = []
        if let own {
            votes.insert(own)
        }
        if temporaryController == nil {
            for (peer, presence) in peers where sameDeskPeers.contains(peer) {
                if let preferred = presence.preferred {
                    let preferredIsOtherLocation = scopeByPeer[preferred].map { !$0.isSameDesk } ?? false
                    if !preferredIsOtherLocation {
                        votes.insert(preferred)
                    }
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

        // Multi-controller arbitration (strictly within same-desk peers):
        // - If all same-desk devices unanimously agree on a saved rule for this scene, honor it.
        // - Remote-location or unincluded same-LAN peers never enter candidates or votes.
        // - Otherwise (same-desk conflict, new takeover, or no rule), the most recently claimed
        //   controller on this desk wins, preventing dual-controller deadlocks.
        let unanimousSavedRule = !nextConflict && own != nil && nextSelected == own
        let sameSceneCandidates = candidates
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

                // Silently remember the settled effective controller for the current scene,
                // or clear it if local controller turned off and no replacement is active.
                if let storageKey = sceneStorageKey, !ambiguous {
                    if !localControllerEnabled, temporaryController == nil,
                       nextSelected == nil, rules[storageKey] == localDevice {
                        rules.removeValue(forKey: storageKey)
                        preferencesDirty = true
                    } else if let winner = nextSelected, winner != handoffController,
                              sameSceneCandidates.contains(winner),
                              rules[storageKey] != winner,
                              rules[storageKey] != nil || rules.count < InputSharingEnvironmentRules.maximumRules {
                        rules[storageKey] = winner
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
        var peerStatusMap: [String: PeerEnvironmentStatus] = [:]
        for (peer, presence) in peers {
            let peerScope = scope(for: presence)
            peerStatusMap[peer] = PeerEnvironmentStatus(
                fingerprint: peer,
                ssid: presence.ssid,
                locality: presence.locality,
                scope: peerScope,
                isController: presence.isController,
                receiverPaused: presence.receiverPaused
            )
        }
        for (peer, ctx) in peerContexts where connectedPeers.contains(peer) && peerStatusMap[peer] == nil {
            let peerScope = Self.classifyPeerScope(
                localSSID: effectiveSSID ?? observedSSID,
                peerSSID: nil,
                locality: ctx.locality,
                includedInCurrentScene: ctx.includedInCurrentScene
            )
            peerStatusMap[peer] = PeerEnvironmentStatus(
                fingerprint: peer,
                ssid: nil,
                locality: ctx.locality,
                scope: peerScope,
                isController: false,
                receiverPaused: false
            )
        }
        let peerStatuses = peerStatusMap.keys.sorted().compactMap { peerStatusMap[$0] }
        let sameDeskPeers = Set(peerStatuses.compactMap { $0.scope.isSameDesk ? $0.fingerprint : nil })

        var candidates = peers.compactMap { peer, presence in
            (presence.isController && sameDeskPeers.contains(peer)) ? peer : nil
        }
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
                  sameDeskPeers.contains(selected),
                  peers[selected]?.isController == true {
            roleState = pausedController == selected
                ? .controlledPaused(controller: selected)
                : .controlled(controller: selected)
        } else if localControllerEnabled && localSuspended {
            roleState = .controllerSuspended(elected: selectedController)
        } else {
            roleState = .waitingForController
        }

        let own = temporaryController ?? effectiveSceneKey.storageKey.flatMap { rules[$0] }
        let isThunderboltScene: Bool = if case .thunderbolt = effectiveSceneKey { true } else { false }
        let message: String
        if pendingSSID != nil {
            message = "正在等待 Wi-Fi 场景稳定…"
        } else if conflict {
            message = "检测到多个主控或场景规则冲突，请选择本次主控"
        } else if localControllerEnabled && lastClaimWinner != nil && lastClaimWinner != localDevice {
            message = "另一台设备最近被设为主控，本机已自动转为被控"
        } else if let selected = selectedController, !candidates.contains(selected) {
            message = isThunderboltScene
                ? "该雷电直连场景的首选主控不在线；保留本地操作，可临时选择其他主控"
                : "该 Wi-Fi 的首选主控不在线；保留本地操作，可临时选择其他主控"
        } else if own != nil {
            message = isThunderboltScene
                ? "已应用雷电直连场景主控选择，原有主控设置与布局保持保存"
                : "已应用 Wi-Fi 场景主控选择，原有主控设置与布局保持保存"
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
            sceneKey: effectiveSceneKey,
            effectiveSSID: effectiveSSID,
            observedSSID: observedSSID,
            adoptedFromPeer: effectiveSSID != nil && effectiveSSID != observedSSID,
            peerSSIDs: peerSSIDs,
            peerReceiverPaused: peerReceiverPaused,
            peerStatuses: peerStatuses,
            sameDeskPeers: sameDeskPeers,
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
