import Foundation

/// Pure reconnection policy shared by `DevicesPeerSession` and unit tests.
/// Distinguishes transient network/listener/setup failures from explicit user
/// actions and security/trust/protocol-violation closures.
public enum MainReconnectPolicy: Sendable {
    private static let nonRecoverableExact: Set<String> = [
        "local-disconnected",
        "route-changed",
        "waiting-window-closed",
        "local-unpaired",
        "app-exit",
        "environment:suspended",
    ]

    private static let nonRecoverableSubstrings: [String] = [
        "trust",
        "identitychanged",
        "identity",
        "bindingmismatch",
        "malformed",
        "unsupportedcapability",
        "unexpectedmessage",
        "unexpectedstream",
        "protocolviolation",
        "incomplete",
    ]

    private static let recoverablePrefixes: [String] = [
        "transport:",
        "listen:",
        "quic-listen:",
        "fallback:",
        "attach:",
        "quic-attach:",
        "business-setup-failed:",
    ]

    private static let recoverableExact: Set<String> = [
        "quic-listen-no-port",
        "input-topology-failed",
        "mouse-profile-sync-failed",
    ]

    public static func shouldReconnect(forReason reason: String) -> Bool {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        if nonRecoverableExact.contains(lowered) || lowered.hasPrefix("environment:") {
            return false
        }
        if nonRecoverableSubstrings.contains(where: { lowered.contains($0) }) {
            return false
        }
        if recoverableExact.contains(lowered) {
            return true
        }
        return recoverablePrefixes.contains { lowered.hasPrefix($0) }
    }

    public static func delaySeconds(forAttempt attempt: Int, immediate: Bool) -> Int {
        guard !immediate else { return 0 }
        let clamped = min(max(0, attempt - 1), 5)
        return min(30, 1 << clamped)
    }

    /// Automatic retries pause after failing this long (e.g. the peer is on another
    /// network); a local network change or a manual reconnect starts a new window.
    public static let pauseAfterFailingMilliseconds: UInt64 = 10 * 60_000

    public static func shouldPause(failingSince: UInt64, now: UInt64) -> Bool {
        now >= failingSince && now - failingSince >= pauseAfterFailingMilliseconds
    }

    /// After repeated listener bind failures on a saved port (e.g. EADDRINUSE
    /// after sleep/wake), fall back to an ephemeral port advertised via Bonjour.
    public static func shouldFallbackToEphemeralPort(
        accepting: Bool,
        bindHostPresent: Bool,
        attempts: Int,
        lastReason: String
    ) -> Bool {
        guard accepting, !bindHostPresent, attempts >= 3 else { return false }
        let lowered = lastReason.lowercased()
        return lowered.hasPrefix("listen:")
            || lowered.hasPrefix("quic-listen:")
            || lowered.contains("address already in use")
            || lowered.contains("eaddrinuse")
    }
}
