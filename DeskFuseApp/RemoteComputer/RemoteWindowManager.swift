import AppKit
import DeskFuseCore
import Foundation

/// Central coordinator for all open standalone Remote Desktop (physical + virtual)
/// and Remote Application (per-app virtual display) windows.
@MainActor
final class RemoteWindowManager: ObservableObject {
    static let shared = RemoteWindowManager()

    @Published private(set) var openAppKeysByPeer: [DeviceID: Set<String>] = [:]
    @Published private(set) var openDesktopDisplaysByPeer: [DeviceID: Set<UInt32>] = [:]
    @Published private(set) var openVirtualDesktopPeers: Set<DeviceID> = []

    private var appWindows: [UUID: RemoteApplicationWindowController] = [:]
    private var desktopWindows: [UUID: RemoteDesktopWindowController] = [:]

    private init() {}

    var hasOpenWindows: Bool { !appWindows.isEmpty || !desktopWindows.isEmpty }

    func isApplicationOpen(_ app: RemoteAppInfo, peerID: DeviceID) -> Bool {
        openAppKeysByPeer[peerID]?.contains(app.appKey) == true
    }

    func isDesktopOpen(displayID: UInt32, peerID: DeviceID) -> Bool {
        openDesktopDisplaysByPeer[peerID]?.contains(displayID) == true
    }

    func hasVirtualDesktopOpen(for peerID: DeviceID) -> Bool {
        openVirtualDesktopPeers.contains(peerID)
    }

    func openDesktop(
        display: RemoteDisplayInfo,
        allDisplays: [RemoteDisplayInfo],
        session: RemoteComputerSession,
        startInFullScreen: Bool = false
    ) {
        if let existing = desktopWindows.values.first(where: {
            $0.peerID == session.peerID && !$0.isVirtualSession && $0.activeDisplayID == display.displayID
        }) {
            existing.present()
            if startInFullScreen, existing.window?.styleMask.contains(.fullScreen) == false {
                existing.toggleFullScreen()
            }
            return
        }

        let controller = RemoteDesktopWindowController(
            display: display,
            allDisplays: allDisplays,
            session: session,
            startInFullScreen: startInFullScreen
        )
        let sessionID = controller.sessionID
        controller.onClose = { [weak self] closedID in
            self?.desktopWindows.removeValue(forKey: closedID)
            self?.rebuildOpenIndices()
        }
        desktopWindows[sessionID] = controller
        rebuildOpenIndices()
        controller.present()
    }

    func openVirtualDesktop(
        session: RemoteComputerSession,
        startInFullScreen: Bool = false
    ) {
        if let existing = desktopWindows.values.first(where: {
            $0.peerID == session.peerID && $0.isVirtualSession
        }) {
            existing.present()
            if startInFullScreen, existing.window?.styleMask.contains(.fullScreen) == false {
                existing.toggleFullScreen()
            }
            return
        }

        let controller = RemoteDesktopWindowController(
            virtualFor: session,
            allDisplays: session.displays,
            startInFullScreen: startInFullScreen
        )
        let sessionID = controller.sessionID
        controller.onClose = { [weak self] closedID in
            self?.desktopWindows.removeValue(forKey: closedID)
            self?.rebuildOpenIndices()
        }
        desktopWindows[sessionID] = controller
        rebuildOpenIndices()
        controller.present()
    }

    /// Fallback used when virtual display creation fails for a Remote Application:
    /// opens the host's primary physical display in Remote Desktop instead of falling back to mirroring.
    func openFallbackPhysicalDesktop(session: RemoteComputerSession) {
        if let physical = session.displays.first(where: { !$0.isVirtual }) {
            openDesktop(display: physical, allDisplays: session.displays, session: session, startInFullScreen: false)
            return
        }
        let fallbackPlaceholder = RemoteDisplayInfo(
            displayID: 0,
            name: "主显示器",
            width: 1920,
            height: 1080,
            pixelWidth: 3840,
            pixelHeight: 2160,
            scaleFactor: 2.0,
            refreshHz: 60.0,
            isMain: true,
            isVirtual: false,
            originX: 0,
            originY: 0
        )
        openDesktop(display: fallbackPlaceholder, allDisplays: session.displays, session: session, startInFullScreen: false)
    }

    func openApplication(_ app: RemoteAppInfo, session: RemoteComputerSession) {
        if let existing = appWindows.values.first(where: {
            $0.peerID == session.peerID && $0.appKey == app.appKey
        }) {
            existing.focus()
            return
        }

        let controller = RemoteApplicationWindowController(app: app, session: session)
        let sessionID = controller.sessionID
        controller.onClose = { [weak self] closedID in
            self?.appWindows.removeValue(forKey: closedID)
            self?.rebuildOpenIndices()
        }
        appWindows[sessionID] = controller
        rebuildOpenIndices()
        controller.present()
    }

    func closeWindows(for peerID: DeviceID) {
        let matchingApps = appWindows.values.filter { $0.peerID == peerID }
        let matchingDesktops = desktopWindows.values.filter { $0.peerID == peerID }
        for controller in matchingApps { controller.close() }
        for controller in matchingDesktops { controller.close() }
        rebuildOpenIndices()
    }

    func closeAll() {
        let allApps = Array(appWindows.values)
        let allDesktops = Array(desktopWindows.values)
        for controller in allApps { controller.close() }
        for controller in allDesktops { controller.close() }
        appWindows.removeAll()
        desktopWindows.removeAll()
        rebuildOpenIndices()
    }

    /// Dock right-click menu listing active remote desktop & remote application windows.
    func makeDockMenu() -> NSMenu? {
        guard hasOpenWindows else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false

        if !appWindows.isEmpty {
            let heading = NSMenuItem(title: "打开的远程应用", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            for controller in appWindows.values.sorted(by: { $0.displayTitle < $1.displayTitle }) {
                let item = NSMenuItem(
                    title: controller.displayTitle,
                    action: #selector(focusDockWindow(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = controller.sessionID
                if let icon = controller.displayIcon?.copy() as? NSImage {
                    icon.size = NSSize(width: 16, height: 16)
                    item.image = icon
                }
                menu.addItem(item)
            }
        }

        if !desktopWindows.isEmpty {
            if !appWindows.isEmpty { menu.addItem(.separator()) }
            let heading = NSMenuItem(title: "打开的远程桌面", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            for controller in desktopWindows.values.sorted(by: { $0.displayTitle < $1.displayTitle }) {
                let item = NSMenuItem(
                    title: controller.displayTitle,
                    action: #selector(focusDockWindow(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = controller.sessionID
                item.image = NSImage(systemSymbolName: "display", accessibilityDescription: "远程桌面")
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func focusDockWindow(_ sender: NSMenuItem) {
        guard let sessionID = sender.representedObject as? UUID else { return }
        if let appWin = appWindows[sessionID] {
            appWin.focus()
        } else if let deskWin = desktopWindows[sessionID] {
            deskWin.present()
        }
    }

    private func rebuildOpenIndices() {
        var appMap: [DeviceID: Set<String>] = [:]
        for controller in appWindows.values {
            appMap[controller.peerID, default: []].insert(controller.appKey)
        }
        var desktopMap: [DeviceID: Set<UInt32>] = [:]
        var virtualPeers: Set<DeviceID> = []
        for controller in desktopWindows.values {
            if controller.isVirtualSession {
                virtualPeers.insert(controller.peerID)
            } else {
                desktopMap[controller.peerID, default: []].insert(controller.activeDisplayID)
            }
        }
        openAppKeysByPeer = appMap
        openDesktopDisplaysByPeer = desktopMap
        openVirtualDesktopPeers = virtualPeers
    }
}
