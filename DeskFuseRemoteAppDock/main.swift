import AppKit

// Dock and ⌘-Tab stand-in for one remote application window that DeskFuse draws. DeskFuse copies
// this binary into a bundle carrying the remote app's name and icon; the stand-in has no window of
// its own and only relays activation and Quit back to DeskFuse.
// The notification names match RemoteAppDockTile in DeskFuseApp.
let activateNotification = Notification.Name("com.deskfuse.remote-app-dock.activate")
let quitNotification = Notification.Name("com.deskfuse.remote-app-dock.quit")

let arguments = CommandLine.arguments
func argument(_ flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
    return arguments[index + 1]
}
guard let sessionID = argument("--session"),
      let ownerPID = argument("--owner-pid").flatMap(pid_t.init),
      let owner = NSRunningApplication(processIdentifier: ownerPID) else { exit(64) }

final class DockTileDelegate: NSObject, NSApplicationDelegate {
    private let sessionID: String
    private let owner: NSRunningApplication
    private var ownerExit: DispatchSourceProcess?

    init(sessionID: String, owner: NSRunningApplication) {
        self.sessionID = sessionID
        self.owner = owner
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let source = DispatchSource.makeProcessSource(identifier: owner.processIdentifier, eventMask: .exit, queue: .main)
        source.setEventHandler { exit(0) }
        source.resume()
        ownerExit = source
        if owner.isTerminated { exit(0) }
    }

    // Clicking the Dock icon or ⌘-Tab lands here: hand the focus to DeskFuse's window.
    func applicationDidBecomeActive(_ notification: Notification) {
        NSApp.yieldActivation(to: owner)
        post(activateNotification)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        post(quitNotification)
        return .terminateNow
    }

    private func post(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(name, object: sessionID, userInfo: nil, deliverImmediately: true)
    }
}

let delegate = DockTileDelegate(sessionID: sessionID, owner: owner)
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.run()
