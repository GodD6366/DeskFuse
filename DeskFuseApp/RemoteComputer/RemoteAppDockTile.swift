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
    nonisolated static let bundleFormatVersion = 2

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

    nonisolated static func bundleDisplayName(appName: String, peerName: String) -> String {
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseApp = trimmedApp.isEmpty ? "远程应用" : trimmedApp
        let trimmedPeer = peerName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedPeer.isEmpty ? baseApp : "\(baseApp)（\(trimmedPeer)）"
    }

    nonisolated static func sanitizedBundleFilename(for displayName: String) -> String {
        let replaced = displayName.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || scalar == "\\" || CharacterSet.controlCharacters.contains(scalar) {
                return "-"
            }
            return Character(scalar)
        }
        var cleaned = String(replaced).trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return "远程应用"
        }
        return String(cleaned.prefix(80))
    }

    /// One bundle per device and app, reused across sessions so LaunchServices keeps a single entry.
    /// The `.app` bundle itself is named after the formal display name inside a per-key directory,
    /// because macOS Dock tooltips read the bundle filename rather than unlocalized `CFBundleDisplayName`.
    nonisolated private static func prepareBundle(appName: String, peerName: String, bundleIdentifier: String?, iconPNG: Data?) throws -> URL {
        let key = SHA256.hash(data: Data("\(peerName)\n\(bundleIdentifier ?? appName)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let root = NativeAppIdentity.baseDataDirectory().appendingPathComponent("RemoteAppDock", isDirectory: true)
        let keyDir = root.appendingPathComponent(key, isDirectory: true)
        let displayName = bundleDisplayName(appName: appName, peerName: peerName)
        let bundleName = sanitizedBundleFilename(for: displayName)
        let bundle = keyDir.appendingPathComponent("\(bundleName).app", isDirectory: true)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(executableName)")
        let fileManager = FileManager.default

        // Remove legacy flat `<key>.app` bundles so LaunchServices does not retain hash-named entries.
        let legacyBundle = root.appendingPathComponent("\(key).app", isDirectory: true)
        if fileManager.fileExists(atPath: legacyBundle.path) {
            try? fileManager.removeItem(at: legacyBundle)
        }

        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let infoURL = contents.appendingPathComponent("Info.plist")
        let executable = contents.appendingPathComponent("MacOS/\(executableName)")
        // Rebuild when DeskFuse updated the helper, bundle format version, or display name.
        if let info = NSDictionary(contentsOf: infoURL),
           info["CFBundleDisplayName"] as? String == displayName,
           (info["DFRemoteDockTileVersion"] as? Int) == bundleFormatVersion,
           let built = try? executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let shipped = try? helper.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           built >= shipped {
            return bundle
        }

        try fileManager.createDirectory(at: keyDir, withIntermediateDirectories: true)
        let staging = keyDir.appendingPathComponent(".\(key)-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        let stagingContents = staging.appendingPathComponent("Contents", isDirectory: true)
        try fileManager.createDirectory(at: stagingContents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: stagingContents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try fileManager.copyItem(at: helper, to: stagingContents.appendingPathComponent("MacOS/\(executableName)"))

        var info: [String: Any] = [
            "CFBundleIdentifier": "com.deskfuse.remote-app.\(key)",
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundleExecutable": executableName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "DFRemoteDockTileVersion": bundleFormatVersion,
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": true,
        ]
        if writeIcon(iconPNG, to: stagingContents.appendingPathComponent("Resources/AppIcon.icns")) {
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

        if let existingItems = try? fileManager.contentsOfDirectory(at: keyDir, includingPropertiesForKeys: nil) {
            for item in existingItems where item.pathExtension == "app" && item != bundle && item != staging {
                try? fileManager.removeItem(at: item)
            }
        }
        if fileManager.fileExists(atPath: bundle.path) {
            _ = try fileManager.replaceItemAt(bundle, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: bundle)
        }
        return bundle
    }

    nonisolated private static func writeIcon(_ png: Data?, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, 3, nil)
        else { return false }
        let baseImage: CGImage? = png.flatMap { data in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        for side in [128, 256, 512] {
            guard let rendered = renderBadgedIcon(baseImage: baseImage, side: side) else { return false }
            CGImageDestinationAddImage(destination, rendered, nil)
        }
        return CGImageDestinationFinalize(destination)
    }

    nonisolated static func renderBadgedIcon(baseImage: CGImage?, side: Int) -> CGImage? {
        guard side >= 32,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        let s = CGFloat(side)
        context.interpolationQuality = .high

        if let baseImage {
            context.draw(baseImage, in: CGRect(x: 0, y: 0, width: s, height: s))
        } else {
            // Fallback rounded tile when the remote app did not supply a PNG icon.
            let inset = s * 0.10
            let tileRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
            let tilePath = CGPath(roundedRect: tileRect, cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil)
            context.addPath(tilePath)
            context.setFillColor(CGColor(srgbRed: 0.18, green: 0.21, blue: 0.27, alpha: 1.0))
            context.fillPath()
        }

        drawRemoteCornerBadge(in: context, side: s, colorSpace: colorSpace)
        return context.makeImage()
    }

    /// Draws a macOS Continuity-style remote-display badge on the top-right corner of the Dock icon.
    nonisolated private static func drawRemoteCornerBadge(in context: CGContext, side s: CGFloat, colorSpace: CGColorSpace) {
        let diameter = s * 0.34
        let center = CGPoint(x: s * 0.77, y: s * 0.77)
        let badgeRect = CGRect(
            x: center.x - diameter / 2,
            y: center.y - diameter / 2,
            width: diameter,
            height: diameter
        )

        // Subtle drop shadow + crisp white ring so the badge stays legible over any app icon.
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -s * 0.014),
            blur: s * 0.032,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.34)
        )
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
        context.fillEllipse(in: badgeRect)
        context.restoreGState()

        let ringWidth = max(2.0, s * 0.024)
        let innerRect = badgeRect.insetBy(dx: ringWidth, dy: ringWidth)
        context.saveGState()
        context.addEllipse(in: innerRect)
        context.clip()
        let colors = [
            CGColor(srgbRed: 0.31, green: 0.58, blue: 1.0, alpha: 1.0),
            CGColor(srgbRed: 0.15, green: 0.40, blue: 0.92, alpha: 1.0),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: innerRect.midX, y: innerRect.maxY),
                end: CGPoint(x: innerRect.midX, y: innerRect.minY),
                options: []
            )
        }
        context.restoreGState()

        // Crisp white mini display glyph inside the badge.
        let stroke = max(1.8, diameter * 0.082)
        let screenW = diameter * 0.46
        let screenH = diameter * 0.31
        let screenRect = CGRect(
            x: center.x - screenW / 2,
            y: center.y - screenH * 0.36,
            width: screenW,
            height: screenH
        )
        let screenRadius = max(1.5, diameter * 0.055)
        let screenPath = CGPath(roundedRect: screenRect, cornerWidth: screenRadius, cornerHeight: screenRadius, transform: nil)

        context.saveGState()
        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.98))
        context.setLineWidth(stroke)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(screenPath)
        context.strokePath()

        let neckTop = screenRect.minY
        let neckBottom = neckTop - diameter * 0.085
        context.move(to: CGPoint(x: center.x, y: neckTop))
        context.addLine(to: CGPoint(x: center.x, y: neckBottom))
        context.move(to: CGPoint(x: center.x - screenW * 0.28, y: neckBottom))
        context.addLine(to: CGPoint(x: center.x + screenW * 0.28, y: neckBottom))
        context.strokePath()
        context.restoreGState()
    }
}
