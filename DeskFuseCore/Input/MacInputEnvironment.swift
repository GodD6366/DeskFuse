import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Synchronization

/// A non-prompting snapshot of the local macOS gates that decide whether this
/// process may capture or post input. Construction never requests TCC access.
///
/// `current()` costs ~16 ms (each CGPreflight*EventAccess call is ~8 ms), so
/// per-event paths and 10 ms polls must use `cached()`. The OS still enforces
/// the real gate on every post/tap; the snapshot only decides when we stop.
public struct MacInputEnvironment: Equatable, Sendable {
    private static let cache = Mutex<(value: MacInputEnvironment, expiresAt: ContinuousClock.Instant, refreshing: Bool)?>(nil)

    /// At most 250 ms stale; refreshed off the calling thread so a hot path never blocks.
    public static func cached() -> Self {
        let (value, refresh) = cache.withLock { state -> (Self?, Bool) in
            guard let current = state else { return (nil, false) }
            guard !current.refreshing, ContinuousClock.now >= current.expiresAt else { return (current.value, false) }
            state?.refreshing = true
            return (current.value, true)
        }
        if let value {
            if refresh { DispatchQueue.global(qos: .userInitiated).async { store(current()) } }
            return value
        }
        let fresh = current()
        store(fresh)
        return fresh
    }

    private static func store(_ value: Self) {
        cache.withLock { $0 = (value, ContinuousClock.now + .milliseconds(250), false) }
    }

    public let accessibilityTrusted: Bool
    public let listenAccess: Bool
    public let postAccess: Bool
    public let secureInput: Bool
    public let capsLock: Bool

    public init(
        accessibilityTrusted: Bool,
        listenAccess: Bool,
        postAccess: Bool,
        secureInput: Bool,
        capsLock: Bool
    ) {
        self.accessibilityTrusted = accessibilityTrusted
        self.listenAccess = listenAccess
        self.postAccess = postAccess
        self.secureInput = secureInput
        self.capsLock = capsLock
    }

    public static func current() -> Self {
        Self(
            accessibilityTrusted: AXIsProcessTrusted(),
            listenAccess: CGPreflightListenEventAccess(),
            postAccess: CGPreflightPostEventAccess(),
            secureInput: IsSecureEventInputEnabled(),
            capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
        )
    }

    /// nil only when a session event tap may start. The caller still has to
    /// decide whether a remote lease is active; this is a platform gate, not an
    /// authorization decision.
    public var captureBlocker: MacCaptureError? {
        guard accessibilityTrusted, listenAccess else { return .permissionDenied }
        guard !secureInput else { return .secureInput }
        return nil
    }

    /// nil only when posting a CGEvent is currently permitted.
    public var postBlocker: MacInputError? {
        guard accessibilityTrusted, postAccess else { return .permissionDenied }
        return nil
    }

    public var canCapture: Bool { captureBlocker == nil }
    public var canPost: Bool { postBlocker == nil }
}
