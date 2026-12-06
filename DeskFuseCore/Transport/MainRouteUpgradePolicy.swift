import Foundation

/// Pure policy deciding when an active automatic-route session should upgrade to
/// a strictly higher-priority interface (`雷电 > 有线 > Wi-Fi`) without reconnect loops.
public enum MainRouteUpgradePolicy: Sendable {
    public static func attemptToken(for interface: NativeNetworkInterface) -> String {
        "\(interface.name):\(interface.index)"
    }

    /// Drop tokens whose interface is no longer active/present so unplugging
    /// and re-plugging a cable (e.g. Thunderbolt) re-enables automatic upgrade.
    public static func pruneAttemptedTokens(
        _ tokens: Set<String>,
        availableInterfaces: [NativeNetworkInterface]
    ) -> Set<String> {
        let activeTokens = Set(availableInterfaces.map(attemptToken(for:)))
        return tokens.intersection(activeTokens)
    }

    /// How long a failed/unconfirmed automatic upgrade target stays suppressed.
    /// A permanent blacklist made a route probed later as reachable (e.g. Thunderbolt
    /// attempted before the peer supported `.routeProbe`) never selectable again.
    public static let attemptCooldownMilliseconds: UInt64 = 60_000

    public static func pruneAttemptedTokens(
        _ attempts: [String: UInt64],
        availableInterfaces: [NativeNetworkInterface]
    ) -> [String: UInt64] {
        let activeTokens = Set(availableInterfaces.map(attemptToken(for:)))
        return attempts.filter { activeTokens.contains($0.key) }
    }

    /// Tokens still inside their cooldown window at `now` (milliseconds).
    public static func suppressedTokens(
        _ attempts: [String: UInt64],
        now: UInt64,
        cooldownMilliseconds: UInt64 = attemptCooldownMilliseconds
    ) -> Set<String> {
        Set(attempts.compactMap { token, at in
            now >= at && now - at < cooldownMilliseconds ? token : nil
        })
    }

    /// Milliseconds until the earliest suppressed token becomes eligible again.
    public static func nextCooldownExpiry(
        _ attempts: [String: UInt64],
        now: UInt64,
        cooldownMilliseconds: UInt64 = attemptCooldownMilliseconds
    ) -> UInt64? {
        attempts.values
            .filter { now >= $0 && now - $0 < cooldownMilliseconds }
            .map { cooldownMilliseconds - (now - $0) }
            .min()
    }

    /// How long a session that is busy (input control, transfers, audio) waits before re-checking
    /// for a better route. Busy only defers an upgrade; without a re-check the session stayed on
    /// a slower medium for good once the user had crossed into the peer during evaluation.
    public static let busyRecheckMilliseconds: UInt64 = 10_000

    /// Delay before the next upgrade evaluation, or `nil` when nothing can change it.
    public static func reevaluationDelay(
        _ attempts: [String: UInt64],
        now: UInt64,
        isBusy: Bool
    ) -> UInt64? {
        let cooldown = nextCooldownExpiry(attempts, now: now)
        guard isBusy else { return cooldown }
        return min(cooldown ?? busyRecheckMilliseconds, busyRecheckMilliseconds)
    }

    public static func rank(
        for interfaceName: String,
        in availableInterfaces: [NativeNetworkInterface]
    ) -> Int {
        if let matched = availableInterfaces.first(where: { $0.name == interfaceName }) {
            return matched.rank
        }
        return interfaceName.hasPrefix("bridge") ? 0 : 3
    }

    /// Returns the highest-priority interface to upgrade to when in automatic mode
    /// (`selectedInterfaceName.isEmpty`) and a strictly higher-rank interface is active.
    public static func preferredUpgradeCandidate(
        activeInterfaceName: String?,
        selectedInterfaceName: String,
        canSwitchRoute: Bool,
        isManualEndpoint: Bool,
        isBusyOrStreaming: Bool,
        availableInterfaces: [NativeNetworkInterface],
        attemptedTokens: Set<String>
    ) -> NativeNetworkInterface? {
        guard selectedInterfaceName.isEmpty,
              canSwitchRoute,
              !isManualEndpoint,
              !isBusyOrStreaming,
              let activeInterfaceName,
              !activeInterfaceName.isEmpty else { return nil }

        let currentRank = rank(for: activeInterfaceName, in: availableInterfaces)
        let candidates = availableInterfaces
            .filter { !NativeNetworkInterfaces.isSystemVirtualInterface($0.name) }
            .sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }

        for candidate in candidates {
            guard candidate.rank < currentRank else { break }
            guard candidate.name != activeInterfaceName else { continue }
            guard !attemptedTokens.contains(attemptToken(for: candidate)) else { continue }
            return candidate
        }
        return nil
    }

    /// Selects the preferred reachable route when `.routeProbe` measurements exist.
    /// Medium decides first (`雷电 > 有线 > Wi-Fi`); latency only breaks ties within the
    /// same medium, with hysteresis so minor jitter never causes reconnect flapping.
    /// A reachable higher-priority medium is never abandoned for a faster lower one.
    public static func preferredLowestLatencyCandidate(
        activeInterfaceName: String?,
        activeRTTMilliseconds: UInt64?,
        selectedInterfaceName: String,
        canSwitchRoute: Bool,
        isManualEndpoint: Bool,
        isBusyOrStreaming: Bool,
        probedRoutes: [PeerRouteProbeResult],
        availableInterfaces: [NativeNetworkInterface],
        attemptedTokens: Set<String>
    ) -> PeerRouteProbeResult? {
        guard selectedInterfaceName.isEmpty,
              canSwitchRoute,
              !isManualEndpoint,
              !isBusyOrStreaming,
              let activeInterfaceName,
              !activeInterfaceName.isEmpty else { return nil }

        let reachable = probedRoutes
            .filter { $0.reachable && $0.rttMilliseconds != nil && !NativeNetworkInterfaces.isSystemVirtualInterface($0.interfaceName) }
            .sorted { ($0.rank, $0.rttMilliseconds ?? UInt64.max, $0.interfaceName) < ($1.rank, $1.rttMilliseconds ?? UInt64.max, $1.interfaceName) }

        let currentRank = rank(for: activeInterfaceName, in: availableInterfaces)
        let currentRTT = probedRoutes.first(where: { $0.interfaceName == activeInterfaceName && $0.reachable })?.rttMilliseconds
            ?? activeRTTMilliseconds

        // Walk candidates best-medium-first, fastest within a medium: a suppressed (recently
        // attempted) best route must not hide the next-best route that still beats the active one.
        for candidate in reachable {
            guard let candidateRTT = candidate.rttMilliseconds else { continue }
            if candidate.interfaceName == activeInterfaceName { return nil }
            if candidate.rank > currentRank { return nil }
            let token = "\(candidate.interfaceName):\(candidate.interfaceIndex)"
            if attemptedTokens.contains(token) { continue }
            if candidate.rank < currentRank { return candidate }
            guard let currentRTT else { continue }
            let clearlyFaster = currentRTT >= candidateRTT + 5
            let twiceFaster = currentRTT >= 10 && candidateRTT * 2 <= currentRTT
            if clearlyFaster || twiceFaster { return candidate }
        }
        return nil
    }
}
