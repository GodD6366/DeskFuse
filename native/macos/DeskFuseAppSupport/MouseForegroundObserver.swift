import AppKit
import DeskFuseCore
import Foundation

@MainActor
public final class MouseForegroundObserver {
    private var token: (any NSObjectProtocol)?
    public init(context: MouseIntentContext) {
        context.setForegroundBundleID(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                context.setForegroundBundleID(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            }
        }
    }
    public func close() {
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        token = nil
    }
}
