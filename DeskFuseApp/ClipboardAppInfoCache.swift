import AppKit

/// Resolves and caches the icon and display name of the application that
/// produced a clipboard entry, keyed by bundle identifier.
@MainActor
final class ClipboardAppInfoCache {
    static let shared = ClipboardAppInfoCache()
    private final class Entry {
        let image: NSImage?
        let name: String?
        init(image: NSImage?, name: String?) { self.image = image; self.name = name }
    }
    private let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 128
        return cache
    }()

    func icon(for bundleID: String?) -> NSImage? {
        entry(for: bundleID)?.image
    }

    func name(for bundleID: String?) -> String? {
        entry(for: bundleID)?.name
    }

    private func entry(for bundleID: String?) -> Entry? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = cache.object(forKey: bundleID as NSString) { return cached }
        let entry: Entry
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let bundle = Bundle(url: url)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            entry = Entry(image: NSWorkspace.shared.icon(forFile: url.path), name: name)
        } else {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
            entry = Entry(image: running?.icon, name: running?.localizedName)
        }
        cache.setObject(entry, forKey: bundleID as NSString)
        return entry
    }
}
