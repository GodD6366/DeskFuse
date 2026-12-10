import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A non-prompting snapshot of the local macOS gates that decide whether this
/// process may capture or post input. Construction never requests TCC access.
///
/// `current()` costs ~16 ms (each CGPreflight*EventAccess call is ~8 ms), so
/// per-event paths and 10 ms polls must use `cached()`. The OS still enforces
/// the real gate on every post/tap; the snapshot only decides when we stop.
public struct MacInputEnvironment: Equatable, Sendable {
    private static let cache = Mutex<(value: MacInputEnvironment, expiresAt: ContinuousClock.Instant, refreshing: Bool)?>(nil)
    private static let liveListenAccess = Mutex<Bool>(false)

    /// Clears the short-lived snapshot cache so subsequent callers sample fresh TCC state.
    public static func invalidateCache() {
        cache.withLock { $0 = nil }
    }

    /// Records whether a live listen-only `CGEventTap` succeeded in this process despite
    /// `CGPreflightListenEventAccess()` returning a stale cached `false`.
    public static func setLiveListenAccessVerified(_ verified: Bool) {
        liveListenAccess.withLock { $0 = verified }
        invalidateCache()
    }

    /// Verifies whether this running process can already open a passive listen-only event tap.
    /// Only invoke after a fresh TCC probe confirmed `kTCCServiceListenEvent` is granted so
    /// this check never triggers an unexpected macOS permission prompt.
    @discardableResult
    public static func probeLiveListenAccessAfterTCCGrant() -> Bool {
        if CGPreflightListenEventAccess() {
            setLiveListenAccessVerified(true)
            return true
        }
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil
        )
        if let tap {
            CFMachPortInvalidate(tap)
            setLiveListenAccessVerified(true)
            return true
        }
        setLiveListenAccessVerified(false)
        return false
    }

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
        let trusted = AXIsProcessTrusted()
        // `CGPreflightPostEventAccess()` caches `false` for the lifetime of the running process on
        // macOS even after Accessibility is granted live in System Settings; `AXIsProcessTrusted()`
        // updates immediately and grants CGEvent posting under `kTCCServiceAccessibility`.
        let post = CGPreflightPostEventAccess() || trusted
        let listen = CGPreflightListenEventAccess() || liveListenAccess.withLock { $0 }
        return Self(
            accessibilityTrusted: trusted,
            listenAccess: listen,
            postAccess: post,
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
