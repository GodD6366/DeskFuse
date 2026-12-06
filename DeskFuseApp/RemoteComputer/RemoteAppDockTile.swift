import AppKit
import CryptoKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Gives one remote application window its own Dock icon and ⌘-Tab entry. Every remote window
/// belongs to DeskFuse's process and the Dock shows one icon per process, so DeskFuse launches the
/// `DeskFuseRemoteAppDock` helper from a bundle named and iconed after the remote app. Activating
/// that stand-in brings the window forward; quitting it closes the window.
@MainActor
final class RemoteAppDockTile {
    // Must match DeskFuseRemoteAppDock/main.swift.
    private static let activateNotification = Notification.Name("com.deskfuse.remote-app-dock.activate")
    private static let quitNotification = Notification.Name("com.deskfuse.remote-app-dock.quit")
    nonisolated private static let executableName = "DeskFuseRemoteAppDock"

    private let sessionID: UUID
    private var observers: [NSObjectProtocol] = []
    private var process: NSRunningApplication?
    private var stopped = false

    init(sessionID: UUID, app: RemoteAppInfo, peerName: String, onActivate: @escaping @MainActor () -> Void, onQuit: @escaping @MainActor () -> Void) {
        self.sessionID = sessionID
        let center = DistributedNotificationCenter.default()
        let object = sessionID.uuidString
        observers = [
            center.addObserver(forName: Self.activateNotification, object: object, queue: .main) { _ in
                MainActor.assumeIsolated { onActivate() }
            },
            center.addObserver(forName: Self.quitNotification, object: object, queue: .main) { _ in
                MainActor.assumeIsolated { onQuit() }
            },
        ]
        let name = app.name
        let iconPNG = app.iconPNG
        Task { [weak self] in
            let bundle = await Task.detached(priority: .utility) {
                try? RemoteAppDockTile.prepareBundle(appName: name, peerName: peerName, bundleIdentifier: app.bundleIdentifier, iconPNG: iconPNG)
            }.value
            guard let bundle, let self, !self.stopped else { return }
            await self.launch(bundle)
        }
    }

    func stop() {
        stopped = true
        observers.forEach(DistributedNotificationCenter.default().removeObserver)
        observers = []
        process?.terminate()
        process = nil
    }

    private func launch(_ bundle: URL) async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--session", sessionID.uuidString, "--owner-pid", String(getpid())]
        let launched = try? await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        if stopped { launched?.terminate() } else { process = launched }
    }

    // MARK: - Bundle

    /// One bundle per device and app, reused across sessions so LaunchServices keeps a single entry.
    nonisolated private static func prepareBundle(appName: String, peerName: String, bundleIdentifier: String?, iconPNG: Data?) throws -> URL {
        let key = SHA256.hash(data: Data("\(peerName)\n\(bundleIdentifier ?? appName)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let root = NativeAppIdentity.baseDataDirectory().appendingPathComponent("RemoteAppDock", isDirectory: true)
        let bundle = root.appendingPathComponent("\(key).app", isDirectory: true)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(executableName)")
        let displayName = "\(appName)（\(peerName)）"
        let fileManager = FileManager.default

        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let infoURL = contents.appendingPathComponent("Info.plist")
        let executable = contents.appendingPathComponent("MacOS/\(executableName)")
        // Rebuild when DeskFuse updated the helper or the name changed; an existing bundle is otherwise reused as is.
        if let info = NSDictionary(contentsOf: infoURL), info["CFBundleDisplayName"] as? String == displayName,
           let built = try? executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let shipped = try? helper.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           built >= shipped {
            return bundle
        }

        let staging = root.appendingPathComponent(".\(key)-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        let stagingContents = staging.appendingPathComponent("Contents", isDirectory: true)
        try fileManager.createDirectory(at: stagingContents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: stagingContents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try fileManager.copyItem(at: helper, to: stagingContents.appendingPathComponent("MacOS/\(executableName)"))

        var info: [String: Any] = [
            "CFBundleIdentifier": "com.deskfuse.remote-app.\(key)",
            "CFBundleName": String(appName.prefix(15)),
            "CFBundleDisplayName": displayName,
            "CFBundleExecutable": executableName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": true,
        ]
        if let iconPNG, writeIcon(iconPNG, to: stagingContents.appendingPathComponent("Resources/AppIcon.icns")) {
            info["CFBundleIconFile"] = "AppIcon"
        }
        try (info as NSDictionary).write(to: stagingContents.appendingPathComponent("Info.plist"))

        // The shipped helper's signature does not cover this Info.plist; seal the bundle locally.
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", staging.path]
        try codesign.run()
        codesign.waitUntilExit()
        guard codesign.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }

        if fileManager.fileExists(atPath: bundle.path) {
            _ = try fileManager.replaceItemAt(bundle, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: bundle)
        }
        return bundle
    }

    nonisolated private static func writeIcon(_ png: Data, to url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, 3, nil)
        else { return false }
        for side in [128, 256, 512] {
            guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            guard let scaled = context.makeImage() else { return false }
            CGImageDestinationAddImage(destination, scaled, nil)
        }
        return CGImageDestinationFinalize(destination)
    }
}
