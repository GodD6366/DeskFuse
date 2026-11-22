import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A non-prompting snapshot of the local macOS gates that decide whether this
/// process may capture or post input. Construction never requests TCC access.
///
/// The capture owner already polls on its RunLoop timer and the target owner
/// polls on its 10 ms monitor, so this type intentionally has no timer of its
/// own. A gate that disappears between two polls is handled by the next
/// preflight or by the sink's per-batch check.
public struct MacInputEnvironment: Equatable, Sendable {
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
        guard !secureInput else { return .secureInput }
        guard accessibilityTrusted, postAccess else { return .permissionDenied }
        return nil
    }

    public var canCapture: Bool { captureBlocker == nil }
    public var canPost: Bool { postBlocker == nil }
}
