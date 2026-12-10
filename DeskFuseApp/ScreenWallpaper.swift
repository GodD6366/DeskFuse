import AppKit
import CoreGraphics
import DeskFuseAppSupport
@preconcurrency import ScreenCaptureKit

/// Per-display wallpaper previews for the screen layout canvas and the peer.
/// The visible wallpaper window is the source of truth: on recent macOS,
/// `desktopImageURL` reports a placeholder for dynamic and aerial wallpapers.
/// The configured image is only the fallback when screen capture is not allowed.
@MainActor
final class ScreenWallpaper: ObservableObject {
    static let shared = ScreenWallpaper()

    struct Preview {
        let image: NSImage
        let jpeg: Data
    }

    @Published private(set) var previews: [String: Preview] = [:]
    @Published private(set) var captureAllowed = ScreenCaptureAccessState.isGranted
    private var refreshing: Task<Void, Never>?
    private var refreshAgain = false
    private var storeMonitor: DispatchSourceFileSystemObject?
    private var distributedObservers: [NSObjectProtocol] = []
    private var changeDebounce: Task<Void, Never>?
    private var onWallpaperChange: (@MainActor () -> Void)?

    static func image(for displayID: String) -> NSImage? { shared.previews[displayID]?.image }

    /// Watches macOS wallpaper changes (Store directory atomic writes + distributed notifications)
    /// and invokes `onChange` only when a captured wallpaper JPEG actually changes.
    func startMonitoring(onChange: @escaping @MainActor () -> Void) {
        stopMonitoring()
        onWallpaperChange = onChange

        let scheduleRefresh: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleWallpaperChangeCheck()
            }
        }

        let storeURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store", isDirectory: true)
        let fd = open(storeURL.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend],
                queue: Self.captureQueue
            )
            source.setEventHandler(handler: scheduleRefresh)
            source.setCancelHandler { @Sendable in close(fd) }
            storeMonitor = source
            source.resume()
        }

        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.desktop", "com.apple.wallpaper.changed"] {
            let token = center.addObserver(
                forName: Notification.Name(name),
                object: nil,
                queue: nil
            ) { @Sendable _ in
                scheduleRefresh()
            }
            distributedObservers.append(token)
        }
    }

    func stopMonitoring() {
        changeDebounce?.cancel()
        changeDebounce = nil
        onWallpaperChange = nil
        storeMonitor?.cancel()
        storeMonitor = nil
        let center = DistributedNotificationCenter.default()
        for token in distributedObservers {
            center.removeObserver(token)
        }
        distributedObservers.removeAll()
    }

    private func scheduleWallpaperChangeCheck() {
        changeDebounce?.cancel()
        changeDebounce = Task { [weak self] in
            // Let macOS finish rendering the new wallpaper surface before capturing.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            let before = self.previews.mapValues(\.jpeg)
            await self.refresh()
            guard !Task.isCancelled else { return }
            if self.previews.mapValues(\.jpeg) != before {
                self.onWallpaperChange?()
            }
        }
    }

    /// Re-captures every display. A request made during a capture schedules one more
    /// pass, so callers always wait for a capture that started after their request.
    func refresh() async {
        if let refreshing { refreshAgain = true; return await refreshing.value }
        let task = Task {
            repeat { refreshAgain = false; await capture() } while refreshAgain
        }
        refreshing = task
        await task.value
        refreshing = nil
    }

    func requestCaptureAccess() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        captureAllowed = ScreenCaptureAccessState.isGranted
    }

    private func capture() async {
        // Never trigger the system screen-recording prompt just to draw a preview.
        captureAllowed = ScreenCaptureAccessState.isGranted
        let content = captureAllowed
            ? try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) : nil
        let wallpaperWindows = (content?.windows ?? []).filter { window in
            guard window.isOnScreen else { return false }
            let owner = window.owningApplication?.bundleIdentifier
            // WindowManager's title varies across macOS releases; its bundle identity is stable.
            return owner == "com.apple.WindowManager"
                || owner == "com.apple.wallpaper.agent"
                || (owner == "com.apple.dock" && window.title == "Desktop Picture")
        }
        var next: [String: Preview] = [:]
        let previous = previews
        for screen in NSScreen.screens {
            guard !Task.isCancelled,
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let displayID = CGDirectDisplayID(number.uint32Value)
            let bounds = CGDisplayBounds(displayID)
            guard bounds.width > 0, bounds.height > 0 else { continue }
            func overlap(_ window: SCWindow) -> CGFloat {
                let area = window.frame.intersection(bounds); return area.width * area.height
            }
            let candidates = wallpaperWindows.filter { window in
                overlap(window) >= bounds.width * bounds.height * 0.9
                    && window.frame.width <= bounds.width * 1.1 && window.frame.height <= bounds.height * 1.1
            }.sorted { overlap($0) > overlap($1) }
            let scale = min(1, 960 / max(bounds.width, bounds.height))
            let width = max(1, Int(bounds.width * scale)), height = max(1, Int(bounds.height * scale))
            var image: CGImage?
            for window in candidates {
                if let captured = await Self.captureWindow(window, width: width, height: height),
                   !Self.isBlankCapture(captured) { image = captured; break }
            }
            if image == nil, let url = NSWorkspace.shared.desktopImageURL(for: screen) {
                image = await Task.detached(priority: .utility) { Self.thumbnail(from: url, maxDimension: 960) }.value
            }
            // A transient miss keeps the display's last good preview.
            guard let image, let jpeg = await Task.detached(priority: .utility, operation: { Self.previewJPEG(image) }).value else {
                next[String(displayID)] = previous[String(displayID)]
                continue
            }
            next[String(displayID)] = Preview(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)),
                                              jpeg: jpeg)
        }
        previews = next
    }

    /// ScreenCaptureKit creates its stream synchronously on the calling thread and can block
    /// on coreaudiod; a dedicated serial queue keeps that off the main thread and the pool.
    private nonisolated static let captureQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.wallpaper-capture", qos: .utility)

    private nonisolated static func captureWindow(_ window: SCWindow, width: Int, height: Int) async -> CGImage? {
        await withCheckedContinuation { continuation in
            captureQueue.async {
                let configuration = SCStreamConfiguration()
                configuration.width = width
                configuration.height = height
                configuration.showsCursor = false
                SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                 configuration: configuration) { image, _ in
                    continuation.resume(returning: image)
                }
            }
        }
    }

    /// Rejects the black surface WindowManager exposes before the wallpaper is ready.
    nonisolated static func isBlankCapture(_ image: CGImage) -> Bool {
        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 16, height: 16, bitsPerComponent: 8,
                                          bytesPerRow: 16 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let samples = bytes.bindMemory(to: UInt8.self)
            return stride(from: 0, to: samples.count, by: 4).allSatisfy {
                samples[$0] <= 3 && samples[$0 + 1] <= 3 && samples[$0 + 2] <= 3
            }
        }
    }

    /// Fits `InputLeaseWireMessage.displayWallpaper` with margin (64 KB).
    nonisolated static func previewJPEG(_ image: CGImage, maxBytes: Int = 64 * 1024) -> Data? {
        for (dimension, quality) in [(480, 0.65), (360, 0.55), (280, 0.45), (200, 0.35)] {
            let ratio = min(1, CGFloat(dimension) / CGFloat(max(image.width, image.height)))
            let width = max(1, Int(CGFloat(image.width) * ratio)), height = max(1, Int(CGFloat(image.height) * ratio))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            if let data = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: quality]),
               data.count <= maxBytes { return data }
        }
        return nil
    }

    private nonisolated static func thumbnail(from url: URL, maxDimension: Int) -> CGImage? {
        let resolvedURL: URL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            let candidates = (try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
            guard let firstImage = candidates.first(where: {
                ["heic", "jpg", "jpeg", "png", "webp", "tiff"].contains($0.pathExtension.lowercased())
            }) else { return nil }
            resolvedURL = firstImage
        } else {
            resolvedURL = url
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let source = CGImageSourceCreateWithURL(resolvedURL as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
