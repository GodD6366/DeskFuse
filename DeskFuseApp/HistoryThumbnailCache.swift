import AppKit
import DeskFuseAppSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// In-memory thumbnail cache shared by the Clipboard masonry grid and the
/// floating History Panel dock cards, avoiding redundant ImageIO decodes and
/// concurrent duplicate loads for the same history entry.
@MainActor
final class HistoryThumbnailCache: NSObject {
    static let shared = HistoryThumbnailCache()

    private let cache: NSCache<NSString, NSImage> = {
        let store = NSCache<NSString, NSImage>()
        store.countLimit = 180
        store.totalCostLimit = 32 * 1024 * 1024
        return store
    }()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private var generation = 0

    private override init() {
        super.init()
    }

    func cached(_ id: UUID, maxPixelSize: Int = 480) -> NSImage? {
        cache.object(forKey: key(id, maxPixelSize: maxPixelSize) as NSString)
    }

    func thumbnail(for id: UUID, session: HistorySession, maxPixelSize: Int = 480) async -> NSImage? {
        let bucket = Self.cacheBucket(for: maxPixelSize)
        let cacheKey = key(id, maxPixelSize: bucket)
        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }
        if let pending = inFlight[cacheKey] {
            return await pending.value
        }
        let generation = self.generation
        let task = Task<NSImage?, Never> {
            var stored = try? await session.renderThumbnailImage(for: id, maxPixelSize: bucket)
            if stored == nil { stored = await Self.imageFileThumbnail(id, session: session, maxPixelSize: bucket) }
            guard let image = stored else {
                return nil
            }
            let result = NSImage(cgImage: image, size: .zero)
            let cost = image.bytesPerRow * image.height
            if generation == self.generation, cost <= self.cache.totalCostLimit {
                self.cache.setObject(result, forKey: cacheKey as NSString, cost: cost)
            }
            return result
        }
        inFlight[cacheKey] = task
        let image = await task.value
        inFlight.removeValue(forKey: cacheKey)
        return image
    }

    @objc func clear() {
        generation += 1
        cache.removeAllObjects()
    }

    /// 以文件形式复制的单张图片：从原文件按需降采样，不复制进历史库。
    private static func imageFileThumbnail(_ id: UUID, session: HistorySession, maxPixelSize: Int) async -> CGImage? {
        guard case .local(let urls) = try? await session.fileReference(id), urls.count == 1, let url = urls.first,
              UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }

    private static func cacheBucket(for maxPixelSize: Int) -> Int {
        maxPixelSize <= 480 ? 480 : max(120, min(maxPixelSize, 2048))
    }

    private func key(_ id: UUID, maxPixelSize: Int) -> String {
        "\(id.uuidString)-\(Self.cacheBucket(for: maxPixelSize))"
    }
}
