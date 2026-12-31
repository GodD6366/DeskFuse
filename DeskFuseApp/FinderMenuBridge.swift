import AppKit
import Darwin
import FinderSync
import Foundation
import Security

// Built into both the containing app and its Finder extension. Each menu
// queries the current session. Paths and device lists never go on disk.
struct FinderMenuPeer: Codable, Sendable {
    let id: String
    let name: String
    let canOpen: Bool
}

struct FinderMenuState: Codable, Sendable {
    let pasteEnabled: Bool
    let shelfEnabled: Bool
    let peers: [FinderMenuPeer]
}

struct FinderMenuRequest: Codable, Sendable {
    let action: String
    let paths: [String]
    let peerID: String?
    var pasteboardChangeCount: Int? = nil
}

/// Match native, legacy and MIME representations without requesting their bytes.
enum FinderClipboardFormats {
    static func imageExtension(_ type: NSPasteboard.PasteboardType) -> String? {
        switch type.rawValue.lowercased() {
        case "public.jpeg", "jpeg", "jfif", "image/jpeg": "jpg"
        case "com.compuserve.gif", "gif", "image/gif": "gif"
        case "org.webmproject.webp", "public.webp", "webp", "image/webp": "webp"
        case "public.heic", "heic", "image/heic": "heic"
        case "public.heif", "heif", "image/heif": "heif"
        case "public.png", "png", "image/png": "png"
        case "public.avif", "avif", "image/avif": "avif"
        case "com.microsoft.bmp", "bmp", "image/bmp": "bmp"
        case "public.jpeg-2000", "image/jp2": "jp2"
        case "com.apple.icns", "image/icns": "icns"
        case "public.svg-image", "image/svg+xml": "svg"
        case "com.microsoft.ico", "image/x-icon": "ico"
        default: nil
        }
    }
}

enum FinderMenuSocket {
    static let containerReady = Notification.Name("cc.godd.deskfuse.finder.containerReady")

    static var endpoint: URL? {
        let info = Bundle.main.infoDictionary
        if let group = info?["DeskFuseFinderGroup"] as? String {
            return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
                .appendingPathComponent("menu.sock")
        }
        // A file access exception alone does not let a sandboxed extension
        // connect to a Unix socket. Ad-hoc builds use its own container.
        #if DESKFUSE_FINDER_SYNC
        let root = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #else
        guard let identifier = info?["DeskFuseFinderContainer"] as? String else { return nil }
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(identifier)/Data", isDirectory: true)
        #endif
        return root.appendingPathComponent(".dfm")
    }

    // Persist only the presence of this option, never the clipboard or any
    // selection. A click still requires a live, authenticated session.
    static var offlinePasteMarker: URL? {
        endpoint?.deletingLastPathComponent().appendingPathComponent(".deskfuse-paste-enabled")
    }

    static func withAddress(_ url: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(url.path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func configure(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 0, tv_usec: 160_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0
    }

    // Bind each request to the kernel's peer audit token and the designated
    // requirement of the embedded counterpart (including ad-hoc code hashes).
    static func authentic(_ fd: Int32, bundle: URL) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout<audit_token_t>.size else { return false }
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
        var embedded: SecStaticCode?
        var requirement: SecRequirement?
        var guest: SecCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &embedded) == errSecSuccess, let embedded,
              SecCodeCopyDesignatedRequirement(embedded, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    // One bounded JSON value per direction, delimited by half-close.
    static func write(_ value: some Encodable, to fd: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(value), data.count <= 1024 * 1024 else { return false }
        return data.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let sent = Darwin.send(fd, start.advanced(by: offset), buffer.count - offset, 0)
                guard sent > 0 else { return false }
                offset += sent
            }
            return shutdown(fd, SHUT_WR) == 0
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from fd: Int32) -> T? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while data.count <= 1024 * 1024, ContinuousClock.now < deadline {
            let size = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if size == 0 { return try? JSONDecoder().decode(T.self, from: data) }
            guard size > 0 else { break }
            data.append(contentsOf: buffer.prefix(size))
        }
        return nil
    }
}

#if !DESKFUSE_FINDER_SYNC
@MainActor
final class FinderMenuBridge {
    private let queue = DispatchQueue(label: "DeskFuse.FinderMenu", qos: .userInitiated)
    private var listener: DispatchSourceRead?
    private var containerObserver: NSObjectProtocol?
    private var generation = UUID()
    private var readState: (@MainActor () -> FinderMenuState)?
    private var lastPasteEnabled: Bool?

    static func manageExtension() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    private func rememberPasteSetting(_ enabled: Bool) {
        guard lastPasteEnabled != enabled, let url = FinderMenuSocket.offlinePasteMarker else { return }
        lastPasteEnabled = enabled
        if enabled {
            try? Data().write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func start(state: @escaping @MainActor () -> FinderMenuState,
               action: @escaping @MainActor (FinderMenuRequest) -> Void) {
        guard listener == nil, containerObserver == nil,
              let plugin = Bundle.main.builtInPlugInsURL?.appendingPathComponent("DeskFuseFinder.appex"),
              let identifier = Bundle(url: plugin)?.bundleIdentifier else { return }
        if Bundle.main.infoDictionary?["DeskFuseFinderContainer"] != nil {
            // Only macOS may create the extension container. On first launch
            // wait for Finder to instantiate the extension after registration.
            containerObserver = DistributedNotificationCenter.default().addObserver(
                forName: FinderMenuSocket.containerReady, object: identifier, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.containerObserver != nil else { return }
                    self.listen(plugin: plugin, state: state, action: action)
                }
            }
        }
        listen(plugin: plugin, state: state, action: action)
        registerExtension(plugin, identifier: identifier)
    }

    private func listen(plugin: URL, state: @escaping @MainActor () -> FinderMenuState,
                        action: @escaping @MainActor (FinderMenuRequest) -> Void) {
        guard listener == nil, let endpoint = FinderMenuSocket.endpoint else { return }
        if Bundle.main.infoDictionary?["DeskFuseFinderGroup"] != nil {
            // The non-sandboxed host may be first to use this App Group.
            do {
                try FileManager.default.createDirectory(at: endpoint.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { return }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = unlink(endpoint.path)
        guard FinderMenuSocket.withAddress(endpoint, { Darwin.bind(fd, $0, $1) }) == 0,
              chmod(endpoint.path, 0o600) == 0, Darwin.listen(fd, 8) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let epoch = generation
        readState = state
        rememberPasteSetting(state().pasteEnabled)
        source.setEventHandler { @Sendable [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            // The extension must keep its socket connected until the kernel
            // peer token has been checked, even for a one-way menu click.
            var ready: UInt8 = 1
            guard fcntl(client, F_SETFL, 0) == 0, FinderMenuSocket.configure(client),
                  FinderMenuSocket.authentic(client, bundle: plugin),
                  Darwin.send(client, &ready, 1, 0) == 1,
                  let request = FinderMenuSocket.read(FinderMenuRequest.self, from: client) else {
                close(client)
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch else { close(client); return }
                if request.action == "state" {
                    let current = state()
                    self.rememberPasteSetting(current.pasteEnabled)
                    self.queue.async {
                        _ = FinderMenuSocket.write(current, to: client)
                        close(client)
                    }
                    return
                }
                close(client)
                if request.action == "paste", request.pasteboardChangeCount != NSPasteboard.general.changeCount {
                    return
                }
                // The controller revalidates the selection, live peer and
                // preferences at click time and reports unavailable targets.
                action(request)
            }
        }
        source.setCancelHandler { @Sendable in close(fd) }
        listener = source
        source.resume()
    }

    private func registerExtension(_ plugin: URL, identifier: String) {
        // Register the current app location on upgrades. A later manual choice
        // to disable the extension must survive subsequent app launches.
        DispatchQueue.global(qos: .utility).async {
            func register(_ arguments: [String]) -> Bool {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
                process.arguments = arguments
                do { try process.run() } catch { return false }
                process.waitUntilExit()
                return process.terminationStatus == 0
            }
            let key = "DeskFuse.FinderMenu.registered.\(identifier)"
            if register(["-a", plugin.path]), !UserDefaults.standard.bool(forKey: key),
               register(["-e", "use", "-i", identifier]) {
                UserDefaults.standard.set(true, forKey: key)
            }
        }
    }

    func stop() {
        generation = UUID()
        if let containerObserver { DistributedNotificationCenter.default().removeObserver(containerObserver) }
        containerObserver = nil
        if let readState { rememberPasteSetting(readState().pasteEnabled) }
        readState = nil
        if listener != nil, let endpoint = FinderMenuSocket.endpoint { unlink(endpoint.path) }
        listener?.cancel()
        listener = nil
    }
}
#endif
