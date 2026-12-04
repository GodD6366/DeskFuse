import DeskFuseCore
import Testing

struct MainReconnectPolicyTests {
    @Test func recoverableReasonsTriggerReconnect() {
        let recoverable = [
            "transport:timeout",
            "transport:heartbeatTimeout",
            "transport:handshakeTimeout",
            "transport:closed",
            "transport: EPROTO Protocol error",
            "transport:network-changed",
            "transport:environment-resumed",
            "transport:retry-failed",
            "transport:interface-binding-invalidated",
            "listen:POSIXErrorCode(rawValue: 48): Address already in use",
            "quic-listen:network-down",
            "quic-listen-no-port",
            "fallback:closed",
            "attach:closed",
            "quic-attach:closed",
            "business-setup-failed:unavailable",
            "input-topology-failed",
            "mouse-profile-sync-failed",
        ]
        for reason in recoverable {
            #expect(MainReconnectPolicy.shouldReconnect(forReason: reason), "Expected reconnect for: \(reason)")
        }
    }

    @Test func explicitUserAndSecurityClosuresDoNotReconnect() {
        let nonRecoverable = [
            "",
            "   ",
            "local-disconnected",
            "route-changed",
            "waiting-window-closed",
            "local-unpaired",
            "app-exit",
            "environment:suspended",
            "trust-record-changed",
            "trust-invalidated:incomplete",
            "transport:identityChanged",
            "transport:bindingMismatch",
            "transport:malformed",
            "transport:protocolViolation",
            "transport:unsupportedCapability",
            "transport:unexpectedMessage",
            "transport:unexpectedStream",
            "listen:incomplete",
        ]
        for reason in nonRecoverable {
            #expect(!MainReconnectPolicy.shouldReconnect(forReason: reason), "Expected no reconnect for: \(reason)")
        }
    }

    @Test func ephemeralPortFallbackAppliesOnlyAfterRepeatedListenerConflicts() {
        let bindConflict = "listen:POSIXErrorCode(rawValue: 48): Address already in use"
        #expect(!MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: true, bindHostPresent: false, attempts: 1, lastReason: bindConflict))
        #expect(!MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: true, bindHostPresent: false, attempts: 2, lastReason: bindConflict))
        #expect(MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: true, bindHostPresent: false, attempts: 3, lastReason: bindConflict))
        #expect(!MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: true, bindHostPresent: true, attempts: 4, lastReason: bindConflict))
        #expect(!MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: false, bindHostPresent: false, attempts: 4, lastReason: bindConflict))
        #expect(!MainReconnectPolicy.shouldFallbackToEphemeralPort(accepting: true, bindHostPresent: false, attempts: 4, lastReason: "transport:heartbeatTimeout"))
    }

    @Test func automaticRetriesPauseAfterTenMinutesOfFailure() {
        let start: UInt64 = 1_000_000
        #expect(!MainReconnectPolicy.shouldPause(failingSince: start, now: start))
        #expect(!MainReconnectPolicy.shouldPause(failingSince: start, now: start + 599_999))
        #expect(MainReconnectPolicy.shouldPause(failingSince: start, now: start + 600_000))
        // A clock that appears to run backwards never pauses.
        #expect(!MainReconnectPolicy.shouldPause(failingSince: start, now: start - 1))
    }

    @Test func exponentialBackoffIsBoundedAndSupportsImmediateRetry() {
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 1, immediate: true) == 0)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 1, immediate: false) == 1)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 2, immediate: false) == 2)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 3, immediate: false) == 4)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 4, immediate: false) == 8)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 5, immediate: false) == 16)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 6, immediate: false) == 30)
        #expect(MainReconnectPolicy.delaySeconds(forAttempt: 20, immediate: false) == 30)
    }
}
