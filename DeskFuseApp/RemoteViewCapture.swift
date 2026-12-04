import AppKit
import DeskFuseCore
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

enum RemoteViewFailure: String, LocalizedError {
    case permission = "请在被控 Mac 的系统设置中允许 DeskFuse 录制屏幕。"
    case locked = "被控 Mac 已锁定或不在当前用户桌面。请先解锁。"
    case unavailable = "所选窗口或显示器已不可用，请刷新列表。"
    case interrupted = "远程画面已断开，请重新打开。"
    var errorDescription: String? { rawValue }
}

actor RemoteViewCapture {
    private struct Entry {
        let filter: SCContentFilter
        let fallbackSize: CGSize
    }

    private var entries: [UUID: Entry] = [:]

    func targets(_ kind: RemoteViewKind) async throws -> [RemoteViewTarget] {
        try Self.checkAccess()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw Self.mapCaptureError(error)
        }
        try Task.checkCancellation()
        try Self.checkAccess()
        entries.removeAll()
        var targets: [RemoteViewTarget] = []
        func add(_ title: String, _ filter: SCContentFilter, size: CGSize) {
            let id = UUID()
            entries[id] = Entry(filter: filter, fallbackSize: size)
            targets.append(.init(id: id, title: String(title.prefix(160))))
        }
        switch kind {
        case .desktop:
            for (index, display) in content.displays.prefix(32).enumerated() {
                add(
                    "显示器 \(index + 1) · \(display.width) × \(display.height)",
                    SCContentFilter(display: display, excludingWindows: []),
                    size: CGSize(width: display.width, height: display.height)
                )
            }
        case .application:
            for window in content.windows where window.isOnScreen && window.windowLayer == 0 && window.frame.width >= 48 && window.frame.height >= 48 {
                guard let app = window.owningApplication, !app.applicationName.isEmpty else { continue }
                let title = window.title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                add(
                    title.map { app.applicationName + " — " + $0 } ?? app.applicationName,
                    SCContentFilter(desktopIndependentWindow: window),
                    size: window.frame.size
                )
                if targets.count == 128 { break }
            }
        }
        return targets
    }

    func frame(_ target: UUID) async throws -> Data {
        try Self.checkAccess()
        guard let entry = entries[target] else { throw RemoteViewFailure.unavailable }
        let contentSize = entry.filter.contentRect.size
        let bounds = (contentSize.width > 0 && contentSize.height > 0) ? contentSize : entry.fallbackSize
        guard bounds.width > 0, bounds.height > 0 else { throw RemoteViewFailure.unavailable }
        let scale = min(1, 1440 / max(bounds.width, bounds.height))
        let config = SCStreamConfiguration()
        config.width = max(2, Int(bounds.width * scale) & ~1)
        config.height = max(2, Int(bounds.height * scale) & ~1)
        config.showsCursor = true
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: entry.filter, configuration: config)
        } catch {
            throw Self.mapCaptureError(error)
        }
        try Task.checkCancellation()
        try Self.checkAccess()
        guard let bytes = Self.encodeJPEG(image, maxBytes: 720_000) else {
            throw RemoteViewFailure.unavailable
        }
        return bytes
    }

    nonisolated static func encodeJPEG(_ image: CGImage, maxBytes: Int = 720_000) -> Data? {
        for quality in [0.62, 0.46, 0.32, 0.22] {
            if let encoded = encodeSingleJPEG(image, quality: quality), encoded.count <= maxBytes {
                return encoded
            }
        }
        var current = image
        for _ in 0..<2 {
            let nextWidth = max(2, Int(Double(current.width) * 0.7) & ~1)
            let nextHeight = max(2, Int(Double(current.height) * 0.7) & ~1)
            guard let scaled = resize(current, width: nextWidth, height: nextHeight) else { break }
            current = scaled
            for quality in [0.42, 0.28] {
                if let encoded = encodeSingleJPEG(current, quality: quality), encoded.count <= maxBytes {
                    return encoded
                }
            }
        }
        return nil
    }

    private nonisolated static func encodeSingleJPEG(_ image: CGImage, quality: Double) -> Data? {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return bytes as Data
    }

    private nonisolated static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func mapCaptureError(_ error: Error) -> Error {
        if error is RemoteViewFailure { return error }
        let nsError = error as NSError
        if nsError.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && nsError.code == -3801 {
            return RemoteViewFailure.permission
        }
        return RemoteViewFailure.unavailable
    }

    private static func checkAccess() throws {
        guard let state = CGSessionCopyCurrentDictionary() as? [String: Any],
              state[kCGSessionOnConsoleKey as String] as? Bool == true,
              state["CGSSessionScreenIsLocked"] as? Bool != true else {
            throw RemoteViewFailure.locked
        }
        guard CGPreflightScreenCaptureAccess() else { throw RemoteViewFailure.permission }
    }
}
