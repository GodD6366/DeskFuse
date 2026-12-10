import CoreGraphics
import DeskFuseCore
import Foundation
@preconcurrency import ScreenCaptureKit

/// Tracks Screen Recording permission across both `CGPreflightScreenCaptureAccess()`
/// and live `ScreenCaptureKit` probes so granting permission in System Settings takes
/// effect immediately without requiring a full app quit when macOS allows live capture.
public enum ScreenCaptureAccessState {
    private static let liveVerified = Mutex<Bool>(false)

    /// Fast, non-prompting check combining `CGPreflightScreenCaptureAccess()` with any
    /// live `SCShareableContent` verification already confirmed in this process.
    public static var isGranted: Bool {
        CGPreflightScreenCaptureAccess() || liveVerified.withLock { $0 }
    }

    public static func markLiveVerified(_ verified: Bool) {
        liveVerified.withLock { $0 = verified }
    }

    /// Queries `SCShareableContent` directly, which reflects live macOS TCC grants even
    /// while `CGPreflightScreenCaptureAccess()` remains negatively cached in-process.
    /// Call only after a fresh TCC probe confirmed permission or during an active capture.
    public static func probeLive() async -> Bool {
        if CGPreflightScreenCaptureAccess() {
            markLiveVerified(true)
            return true
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let granted = !content.displays.isEmpty
            markLiveVerified(granted)
            return granted
        } catch {
            markLiveVerified(false)
            return false
        }
    }
}
