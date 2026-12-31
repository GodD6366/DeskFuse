import AppKit
import FinderSync
import UniformTypeIdentifiers

// Let ExtensionKit own startup; no standalone NSApplication or app delegate.
@_silgen_name("NSExtensionMain")
private func extensionEntry(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

@_cdecl("DeskFuseFinderMain")
func finderEntry(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    extensionEntry(argc, argv)
}

@objc(DeskFuseFinderSync)
final class DeskFuseFinderSync: FIFinderSync {
    private var selection: [String] = []
    private var destination: String?
    private var devices: [String: String] = [:]
    private var offline = false

    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
        if Bundle.main.infoDictionary?["DeskFuseFinderGroup"] == nil {
            DistributedNotificationCenter.default().postNotificationName(
                FinderMenuSocket.containerReady, object: Bundle.main.bundleIdentifier,
                userInfo: nil, deliverImmediately: true
            )
        }
    }

    private var appURL: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func request(_ request: FinderMenuRequest) -> FinderMenuState? {
        guard let url = FinderMenuSocket.endpoint else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var ready: UInt8 = 0
        guard FinderMenuSocket.configure(fd),
              FinderMenuSocket.withAddress(url, { Darwin.connect(fd, $0, $1) }) == 0,
              Darwin.recv(fd, &ready, 1, 0) == 1, ready == 1,
              FinderMenuSocket.authentic(fd, bundle: appURL),
              FinderMenuSocket.write(request, to: fd) else { return nil }
        guard request.action == "state" else { return nil }
        return FinderMenuSocket.read(FinderMenuState.self, from: fd)
    }

    // Don't materialize delayed or remote clipboard data just to display a menu.
    private var canPaste: Bool {
        let types: Set<String> = [
            "public.file-url", "NSFilenamesPboardType", "NSFilesPromisePboardType",
            "com.apple.pasteboard.promised-file-url", "com.apple.filepromise",
            "cc.godd.deskfuse.remote-clipboard", "NSStringPboardType", "NSRTFPboardType",
            "public.utf8-plain-text", "public.utf16-plain-text", "public.utf16-external-plain-text",
            "NSHTMLPboardType", "NSTIFFPboardType", "public.rtf", "public.html"
        ]
        return NSPasteboard.general.types?.contains { type in
            if types.contains(type.rawValue) || FinderClipboardFormats.imageExtension(type) != nil { return true }
            guard let format = UTType(type.rawValue) else { return false }
            return format.conforms(to: .plainText) || format.conforms(to: .image)
        } == true
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        let controller = FIFinderSyncController.default()
        selection.removeAll()
        destination = nil
        devices.removeAll()
        var singleFile = false
        switch menuKind {
        case .contextualMenuForContainer:
            guard let url = controller.targetedURL(), url.isFileURL else { return nil }
            destination = url.path
        case .contextualMenuForItems:
            guard let urls = controller.selectedItemURLs(), (1...4096).contains(urls.count),
                  urls.allSatisfy(\.isFileURL) else { return nil }
            selection = urls.map(\.path)
            if urls.count == 1, let url = urls.first,
               let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
               info.isSymbolicLink != true {
                if info.isDirectory == true { destination = url.path }
                if info.isRegularFile == true {
                    singleFile = true
                    destination = url.deletingLastPathComponent().path
                }
            }
        default: return nil
        }
        let state: FinderMenuState
        if let live = request(.init(action: "state", paths: [], peerID: nil)) {
            state = live
            offline = false
        } else {
            guard destination != nil, let marker = FinderMenuSocket.offlinePasteMarker,
                  FileManager.default.fileExists(atPath: marker.path) else { return nil }
            state = FinderMenuState(pasteEnabled: true, shelfEnabled: false, peers: [])
            offline = true
        }
        let menu = NSMenu(title: "DeskFuse")
        menu.autoenablesItems = false
        if state.pasteEnabled, destination != nil {
            let paste = item("粘贴为文件", action: #selector(pasteFile(_:)), icon: "doc.on.clipboard")
            paste.isEnabled = canPaste
            menu.addItem(paste)
        }
        if !offline, !selection.isEmpty {
            // Finder proxies the NSMenuItem. Keep paths and peer identifiers in
            // this process and resolve even identical machine names uniquely.
            var peers: [(String, Bool)] = []
            for peer in state.peers {
                let name = peer.name.isEmpty ? "电脑" : peer.name
                var title = name
                var number = 2
                while devices[title] != nil {
                    title = "\(name) (\(number))"
                    number += 1
                }
                devices[title] = peer.id
                peers.append((title, peer.canOpen))
            }
            menu.addItem(peerMenu("发送到其他电脑", action: #selector(sendFile(_:)), icon: "paperplane",
                                  names: peers.map { $0.0 }))
            let available = peers.filter { $0.1 }.map { $0.0 }
            menu.addItem(peerMenu("在其他电脑打开", action: #selector(openFile(_:)), icon: "arrow.up.forward.app",
                                  names: singleFile ? available : []))
            if state.shelfEnabled {
                menu.addItem(item("添加到暂存区", action: #selector(addToShelf(_:)), icon: "tray.and.arrow.down"))
            }
        }
        guard !menu.items.isEmpty else { return nil }
        let top = NSMenu()
        top.autoenablesItems = false
        let root = item("DeskFuse", action: nil, icon: "display.2")
        root.submenu = menu
        top.addItem(root)
        return top
    }

    private func item(_ title: String, action: Selector?, icon: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        return item
    }

    private func peerMenu(_ title: String, action: Selector, icon: String, names: [String]) -> NSMenuItem {
        let parent = item(title, action: nil, icon: icon)
        parent.isEnabled = !names.isEmpty
        guard !names.isEmpty else { return parent }
        let peers = NSMenu(title: title)
        peers.autoenablesItems = false
        for name in names { peers.addItem(item(name, action: action, icon: "desktopcomputer")) }
        parent.submenu = peers
        return parent
    }

    @objc private func pasteFile(_ sender: NSMenuItem) {
        guard let destination else { return }
        let paste = FinderMenuRequest(action: "paste", paths: [destination], peerID: nil,
                                      pasteboardChangeCount: NSPasteboard.general.changeCount)
        guard offline else { _ = request(paste); return }
        // Launch only the containing app after a deliberate paste click. Never
        // launch or retry a send/open operation in response to a menu query.
        Task { @MainActor in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.allowsRunningApplicationSubstitution = false
            guard (try? await NSWorkspace.shared.openApplication(at: self.appURL, configuration: config)) != nil else { return }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline, paste.pasteboardChangeCount == NSPasteboard.general.changeCount {
                if let live = self.request(.init(action: "state", paths: [], peerID: nil)) {
                    if live.pasteEnabled { _ = self.request(paste) }
                    return
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }

    @objc private func sendFile(_ sender: NSMenuItem) {
        guard let id = devices[sender.title] else { return }
        _ = request(.init(action: "send", paths: selection, peerID: id))
    }

    @objc private func openFile(_ sender: NSMenuItem) {
        guard let id = devices[sender.title] else { return }
        _ = request(.init(action: "open", paths: selection, peerID: id))
    }

    @objc private func addToShelf(_ sender: NSMenuItem) {
        _ = request(.init(action: "shelf", paths: selection, peerID: nil))
    }
}
