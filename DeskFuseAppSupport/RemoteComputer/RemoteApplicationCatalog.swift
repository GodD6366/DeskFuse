import AppKit
import CoreGraphics
import DeskFuseCore
import Foundation

public enum RemoteApplicationCatalogError: LocalizedError, Sendable {
    case appNotFound
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .appNotFound: "目标应用未找到或已被移除，请刷新应用列表。"
        case let .launchFailed(reason): "无法启动远程应用：\(reason)"
        }
    }
}

/// Host-side macOS application catalog: enumerates installed + running GUI apps
/// with localized names, crisp PNG icons, and live window counts, and launches apps on demand.
@MainActor
public final class RemoteApplicationCatalog {
    private var idByURL: [URL: UUID] = [:]
    private var urlByID: [UUID: URL] = [:]
    private let iconCache = NSCache<NSURL, NSData>()
    private var cachedInstalledApps: (urls: [URL], refreshedAt: CFAbsoluteTime)?

    public init() {
        iconCache.totalCostLimit = 8 * 1024 * 1024
    }

    public func listApplicationsAsync() async -> [RemoteAppInfo] {
        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
        struct RunningSnapshot: Sendable {
            let pid: pid_t
            let bundleURL: URL?
            let bundleIdentifier: String?
            let localizedName: String?
        }
        let runningSnapshots = runningApps.map {
            RunningSnapshot(
                pid: $0.processIdentifier,
                bundleURL: $0.bundleURL?.standardizedFileURL,
                bundleIdentifier: $0.bundleIdentifier,
                localizedName: $0.localizedName
            )
        }
        let selfBundleURL = Bundle.main.bundleURL.standardizedFileURL
        let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")?.standardizedFileURL
        let now = CFAbsoluteTimeGetCurrent()
        let cachedURLs: [URL]? = (cachedInstalledApps.map { now - $0.refreshedAt < 15.0 ? $0.urls : nil }) ?? nil

        let scanned = await Task.detached(priority: .userInitiated) { () -> ([URL], [pid_t: WindowStats]) in
            let discovered: [URL]
            if let cachedURLs {
                discovered = cachedURLs
            } else {
                let fm = FileManager.default
                let roots: [URL] = [
                    URL(fileURLWithPath: "/Applications", isDirectory: true),
                    fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
                    URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                    URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
                ]
                var set: Set<URL> = []
                for root in roots {
                    guard let items = try? fm.contentsOfDirectory(
                        at: root,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    ) else { continue }
                    for url in items where url.pathExtension.lowercased() == "app" {
                        set.insert(url.standardizedFileURL)
                    }
                }
                if let finderURL { set.insert(finderURL) }
                discovered = Array(set)
            }
            let stats = Self.visibleWindowStatsByPID()
            return (discovered, stats)
        }.value

        if cachedURLs == nil {
            cachedInstalledApps = (scanned.0, CFAbsoluteTimeGetCurrent())
        }
        var discoveredURLs = Set(scanned.0)
        for app in runningSnapshots {
            if let url = app.bundleURL, url.pathExtension.lowercased() == "app" {
                discoveredURLs.insert(url)
            }
        }
        discoveredURLs.remove(selfBundleURL)

        let windowStats = scanned.1
        var nextURLByID: [UUID: URL] = [:]
        var iconBudget = 2_400_000

        let items = discoveredURLs.compactMap { url -> RemoteAppInfo? in
            guard let bundle = Bundle(url: url) else { return nil }
            if (bundle.object(forInfoDictionaryKey: "LSUIElement") as? NSNumber)?.boolValue == true { return nil }
            if (bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? NSNumber)?.boolValue == true { return nil }

            let id = idByURL[url] ?? UUID()
            idByURL[url] = id
            nextURLByID[id] = url

            let running = runningSnapshots.first {
                $0.bundleURL == url || ($0.bundleIdentifier != nil && $0.bundleIdentifier == bundle.bundleIdentifier)
            }
            let pid = running?.pid
            let stats = pid.flatMap { windowStats[$0] }
            let count = stats?.count ?? 0
            let name = Self.displayName(for: url, bundle: bundle, runningName: running?.localizedName)
            let icon: Data?
            if iconBudget > 0, let png = iconPNG(for: url) {
                icon = png
                iconBudget -= png.count
            } else {
                icon = nil
            }
            return RemoteAppInfo(
                id: id,
                name: name,
                bundleIdentifier: bundle.bundleIdentifier,
                processID: pid,
                category: bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String,
                windowCount: count,
                primaryWindowWidth: stats.map { Double($0.primarySize.width) },
                primaryWindowHeight: stats.map { Double($0.primarySize.height) },
                iconPNG: icon
            )
        }.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        urlByID = nextURLByID
        return items
    }

    public func listApplications() -> [RemoteAppInfo] {
        let fm = FileManager.default
        let selfBundleURL = Bundle.main.bundleURL.standardizedFileURL
        let selfPID = ProcessInfo.processInfo.processIdentifier

        let roots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
        ]

        var discoveredURLs: Set<URL> = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension.lowercased() == "app" {
                discoveredURLs.insert(url.standardizedFileURL)
            }
        }
        if let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            discoveredURLs.insert(finderURL.standardizedFileURL)
        }

        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != selfPID
        }
        for app in runningApps {
            if let url = app.bundleURL?.standardizedFileURL, url.pathExtension.lowercased() == "app" {
                discoveredURLs.insert(url)
            }
        }
        discoveredURLs.remove(selfBundleURL)

        let windowStats = Self.visibleWindowStatsByPID()
        var nextURLByID: [UUID: URL] = [:]
        var iconBudget = 2_400_000

        let items = discoveredURLs.compactMap { url -> RemoteAppInfo? in
            guard let bundle = Bundle(url: url) else { return nil }
            if (bundle.object(forInfoDictionaryKey: "LSUIElement") as? NSNumber)?.boolValue == true { return nil }
            if (bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? NSNumber)?.boolValue == true { return nil }

            let id = idByURL[url] ?? UUID()
            idByURL[url] = id
            nextURLByID[id] = url

            let running = runningApps.first {
                $0.bundleURL?.standardizedFileURL == url
                    || ($0.bundleIdentifier != nil && $0.bundleIdentifier == bundle.bundleIdentifier)
            }
            let pid = running?.processIdentifier
            let stats = pid.flatMap { windowStats[$0] }
            let count = stats?.count ?? 0
            let name = Self.displayName(for: url, bundle: bundle, running: running)
            let icon: Data?
            if iconBudget > 0, let png = iconPNG(for: url) {
                icon = png
                iconBudget -= png.count
            } else {
                icon = nil
            }
            return RemoteAppInfo(
                id: id,
                name: name,
                bundleIdentifier: bundle.bundleIdentifier,
                processID: pid,
                category: bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String,
                windowCount: count,
                primaryWindowWidth: stats.map { Double($0.primarySize.width) },
                primaryWindowHeight: stats.map { Double($0.primarySize.height) },
                iconPNG: icon
            )
        }.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        urlByID = nextURLByID
        return items
    }

    public func appInfo(for running: NSRunningApplication) -> RemoteAppInfo? {
        guard running.activationPolicy == .regular, !running.isTerminated else { return nil }
        guard let url = running.bundleURL?.standardizedFileURL,
              let bundle = Bundle(url: url) else {
            return nil
        }
        let id = idByURL[url] ?? UUID()
        idByURL[url] = id
        urlByID[id] = url
        let name = Self.displayName(for: url, bundle: bundle, running: running)
        let stats = Self.visibleWindowStatsByPID()[running.processIdentifier]
        return RemoteAppInfo(
            id: id,
            name: name,
            bundleIdentifier: running.bundleIdentifier ?? bundle.bundleIdentifier,
            processID: running.processIdentifier,
            category: bundle.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String,
            windowCount: stats?.count ?? 1,
            primaryWindowWidth: stats.map { Double($0.primarySize.width) },
            primaryWindowHeight: stats.map { Double($0.primarySize.height) },
            iconPNG: iconPNG(for: url)
        )
    }

    public func launch(appID: UUID, bundleIdentifier: String?) async throws -> NSRunningApplication {
        let resolvedURL: URL?
        if let known = urlByID[appID], FileManager.default.fileExists(atPath: known.path) {
            resolvedURL = known
        } else if let bundleIdentifier, !bundleIdentifier.isEmpty,
                  let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            resolvedURL = byBundle.standardizedFileURL
        } else {
            _ = listApplications()
            resolvedURL = urlByID[appID]
        }
        guard let url = resolvedURL, FileManager.default.fileExists(atPath: url.path) else {
            throw RemoteApplicationCatalogError.appNotFound
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let process: NSRunningApplication
        do {
            process = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        } catch {
            throw RemoteApplicationCatalogError.launchFailed(error.localizedDescription)
        }

        // If the app is already running with minimized windows and no visible ones,
        // deminiaturize its first window via Accessibility so ScreenCaptureKit sees it immediately.
        if AXIsProcessTrusted() {
            let stats = Self.visibleWindowStatsByPID()
            if (stats[process.processIdentifier]?.count ?? 0) == 0 {
                let appAX = AXUIElementCreateApplication(process.processIdentifier)
                AXUIElementSetMessagingTimeout(appAX, 0.25)
                var ref: CFTypeRef?
                if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
                   let windows = ref as? [AXUIElement], let first = windows.first {
                    AXUIElementSetAttributeValue(first, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    AXUIElementPerformAction(first, kAXRaiseAction as CFString)
                }
            }
        }

        // Finder stays running even with zero document windows; open Home if none exist.
        if process.bundleIdentifier == "com.apple.finder" {
            let stats = Self.visibleWindowStatsByPID()
            if (stats[process.processIdentifier]?.count ?? 0) == 0 {
                let home = FileManager.default.homeDirectoryForCurrentUser
                _ = try? await NSWorkspace.shared.open([home], withApplicationAt: url, configuration: config)
            }
        }
        return process
    }

    private struct WindowStats: Sendable {
        var count: Int
        var primarySize: CGSize
    }

    private nonisolated static func visibleWindowStatsByPID() -> [pid_t: WindowStats] {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return [:]
        }
        var stats: [pid_t: WindowStats] = [:]
        for info in infoList {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 48 else { continue }
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid > 0 else { continue }
            if var existing = stats[pid] {
                existing.count += 1
                if bounds.width * bounds.height > existing.primarySize.width * existing.primarySize.height {
                    existing.primarySize = bounds.size
                }
                stats[pid] = existing
            } else {
                stats[pid] = WindowStats(count: 1, primarySize: bounds.size)
            }
        }
        return stats
    }

    private static func displayName(for url: URL, bundle: Bundle, running: NSRunningApplication?) -> String {
        displayName(for: url, bundle: bundle, runningName: running?.localizedName)
    }

    private static func displayName(for url: URL, bundle: Bundle, runningName: String?) -> String {
        if let name = runningName, !name.isEmpty { return name }
        if let localizedInfo = bundle.localizedInfoDictionary {
            if let display = localizedInfo["CFBundleDisplayName"] as? String, !display.isEmpty {
                return display
            }
            if let name = localizedInfo["CFBundleName"] as? String, !name.isEmpty {
                return name
            }
        }
        let fsName = stripAppExtension(FileManager.default.displayName(atPath: url.path))
        if !fsName.isEmpty { return fsName }
        if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !display.isEmpty {
            return display
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private static func stripAppExtension(_ name: String) -> String {
        guard name.lowercased().hasSuffix(".app") else { return name }
        return String(name.dropLast(4))
    }

    private func iconPNG(for url: URL) -> Data? {
        let key = url as NSURL
        if let cached = iconCache.object(forKey: key) {
            return cached as Data
        }
        let side = 96
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSWorkspace.shared.icon(forFile: url.path).draw(
            in: CGRect(x: 0, y: 0, width: side, height: side),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]),
              data.count <= 32 * 1024 else {
            return nil
        }
        iconCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }
}
