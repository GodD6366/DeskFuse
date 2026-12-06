import CoreGraphics
import Foundation
import ImageIO

public enum WorkflowImageLimits {
    /// Bound for one encoded input or output image. Ordinary files and folders
    /// use `WorkflowFileRules`, not this value.
    public static let maximumEncodedBytes = 128 * 1024 * 1024
    /// 32 Mi pixels is also a 128 MiB RGBA decode buffer.
    public static let maximumPixels = 32 * 1024 * 1024
    public static let maximumDimension = 16_384
    public static let minimumTargetEdge = 256
    public static let maximumFitAttempts = 32
}

public struct WorkflowImageOutput: Equatable, Sendable {
    public let data: Data
    public let format: WorkflowImageFormat
    public let width: Int
    public let height: Int

    public init(data: Data, format: WorkflowImageFormat, width: Int, height: Int) {
        self.data = data
        self.format = format
        self.width = width
        self.height = height
    }
}

extension WorkflowImageFormat {
    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .webp: "webp"
        case .heic: "heic"
        }
    }

    var uniformTypeIdentifier: String {
        switch self {
        case .png: "public.png"
        case .jpeg: "public.jpeg"
        case .webp: "org.webmproject.webp"
        case .heic: "public.heic"
        }
    }

    init?(sourceType: String) {
        switch sourceType {
        case "public.png": self = .png
        case "public.jpeg": self = .jpeg
        case "org.webmproject.webp": self = .webp
        case "public.heic", "public.heif", "public.heics": self = .heic
        default: return nil
        }
    }
}

/// One image transformation step. Decoding is bounded before any bitmap is
/// materialized, animated inputs are rejected, and a format the system cannot
/// encode fails explicitly instead of returning the source bytes as success.
public enum WorkflowImageProcessor {
    private struct Decoded {
        let image: CGImage
        let format: WorkflowImageFormat?
        let hasAlpha: Bool
    }

    public static func apply(
        step: WorkflowStep,
        data: Data,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowImageOutput {
        guard [.compress, .resize, .convert].contains(step.kind) else {
            throw WorkflowError.invalidImageParameters
        }
        try cancellation.check()
        guard !data.isEmpty,
              data.count <= WorkflowImageLimits.maximumEncodedBytes else {
            throw WorkflowError.imageTooLarge
        }
        // Fast header-only inspection avoids decoding multi-megapixel bitmaps on no-op passthroughs.
        if let header = inspectHeader(data) {
            try checkDimensions(width: header.width, height: header.height)
            if step.kind == .compress,
               let targetBytes = step.targetBytes,
               let sourceFormat = header.format,
               UInt64(data.count) <= targetBytes {
                return WorkflowImageOutput(
                    data: data,
                    format: sourceFormat,
                    width: header.width,
                    height: header.height
                )
            }
            if step.kind == .resize, let sourceFormat = header.format {
                let longest = max(header.width, header.height)
                let ratio: Double = if let edge = step.maxEdge {
                    min(1, Double(edge) / Double(longest))
                } else {
                    min(1, Double(step.scalePercent ?? 100) / 100)
                }
                if ratio >= 1 {
                    return WorkflowImageOutput(
                        data: data,
                        format: sourceFormat,
                        width: header.width,
                        height: header.height
                    )
                }
            }
        }
        let decoded = try decode(data)
        let fallback = decoded.format ?? (decoded.hasAlpha ? .png : .jpeg)

        var image = decoded.image
        var format: WorkflowImageFormat
        let quality = Int(step.quality)
        var target: UInt64?

        switch step.kind {
        case .convert:
            format = step.format
            try requireEncodable(format)
        case .compress:
            format = decoded.format ?? fallback
            target = step.targetBytes
            if let target, let sourceFormat = decoded.format, UInt64(data.count) <= target {
                // Already within the requested ceiling; keep the original bytes.
                return WorkflowImageOutput(
                    data: data,
                    format: sourceFormat,
                    width: decoded.image.width,
                    height: decoded.image.height
                )
            }
        case .resize, .systemShortcut, .textReplace, .textTrim, .rename, .zip, .copy, .paste:
            format = fallback
        }

        let targetOpaque = format == .jpeg || format == .heic
        var rendered: CGImage
        if step.kind == .resize {
            let width = decoded.image.width
            let height = decoded.image.height
            let longest = max(width, height)
            let ratio: Double
            if let edge = step.maxEdge {
                ratio = min(1, Double(edge) / Double(longest))
            } else {
                ratio = min(1, Double(step.scalePercent ?? 100) / 100)
            }
            if ratio >= 1 {
                if let sourceFormat = decoded.format {
                    // A resize that cannot shrink the image must not re-encode it.
                    return WorkflowImageOutput(
                        data: data,
                        format: sourceFormat,
                        width: width,
                        height: height
                    )
                }
            }
            let targetWidth = max(1, Int((Double(width) * ratio).rounded()))
            let targetHeight = max(1, Int((Double(height) * ratio).rounded()))
            rendered = try rasterize(image, width: targetWidth, height: targetHeight, opaque: targetOpaque)
        } else {
            try cancellation.check()
            rendered = try rasterize(
                image,
                width: image.width,
                height: image.height,
                opaque: targetOpaque
            )
        }

        if let target {
            let fitted = try fit(
                rendered,
                format: format,
                quality: quality,
                target: target,
                cancellation: cancellation
            )
            return WorkflowImageOutput(
                data: fitted.data,
                format: format,
                width: fitted.image.width,
                height: fitted.image.height
            )
        }

        let encoded = try encode(rendered, format: format, quality: quality)
        if step.kind == .compress,
           decoded.format == format,
           encoded.count >= data.count {
            // Re-encoding did not help; keep the smaller original bytes.
            return WorkflowImageOutput(
                data: data,
                format: format,
                width: decoded.image.width,
                height: decoded.image.height
            )
        }
        return WorkflowImageOutput(
            data: encoded,
            format: format,
            width: rendered.width,
            height: rendered.height
        )
    }

    public static func detectFormat(_ data: Data) -> WorkflowImageFormat? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            return nil
        }
        return CGImageSourceGetType(source).flatMap {
            WorkflowImageFormat(sourceType: $0 as String)
        }
    }

    private static func decode(_ data: Data) throws -> Decoded {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            throw WorkflowError.imageDecodeFailed
        }
        guard CGImageSourceGetCount(source) == 1 else {
            throw WorkflowError.imageDecodeFailed
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw WorkflowError.imageDecodeFailed
        }
        try checkDimensions(width: width, height: height)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            throw WorkflowError.imageDecodeFailed
        }
        try checkDimensions(width: image.width, height: image.height)
        let alphaInfo = image.alphaInfo
        let hasAlpha = alphaInfo != .none
            && alphaInfo != .noneSkipFirst
            && alphaInfo != .noneSkipLast
        let type = CGImageSourceGetType(source).flatMap {
            WorkflowImageFormat(sourceType: $0 as String)
        }
        return Decoded(image: image, format: type, hasAlpha: hasAlpha)
    }

    private static func inspectHeader(_ data: Data) -> (width: Int, height: Int, format: WorkflowImageFormat?)? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            return nil
        }
        if let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           orientation >= 5 && orientation <= 8 {
            swap(&width, &height)
        }
        let format = CGImageSourceGetType(source).flatMap {
            WorkflowImageFormat(sourceType: $0 as String)
        }
        return (width, height, format)
    }

    private static func checkDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0,
              width <= WorkflowImageLimits.maximumDimension,
              height <= WorkflowImageLimits.maximumDimension,
              width <= WorkflowImageLimits.maximumPixels / height else {
            throw WorkflowError.imageTooLarge
        }
    }

    private static func requireEncodable(_ format: WorkflowImageFormat) throws {
        let identifiers = (CGImageDestinationCopyTypeIdentifiers() as NSArray)
            .compactMap { $0 as? String }
        guard identifiers.contains(format.uniformTypeIdentifier) else {
            throw WorkflowError.imageEncodingUnsupported(format)
        }
    }

    private static func rasterize(
        _ image: CGImage,
        width: Int,
        height: Int,
        opaque: Bool
    ) throws -> CGImage {
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw WorkflowError.imageEncodeFailed
        }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: alpha.rawValue
        ) else {
            throw WorkflowError.imageEncodeFailed
        }
        if opaque {
            context.setFillColor(
                CGColor(
                    colorSpace: colorSpace,
                    components: [1, 1, 1, 1]
                ) ?? CGColor(gray: 1, alpha: 1)
            )
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw WorkflowError.imageEncodeFailed }
        return result
    }

    private static func encode(
        _ image: CGImage,
        format: WorkflowImageFormat,
        quality: Int
    ) throws -> Data {
        try requireEncodable(format)
        guard let mutable = CFDataCreateMutable(nil, 0) else {
            throw WorkflowError.imageEncodeFailed
        }
        guard let destination = CGImageDestinationCreateWithData(
            mutable,
            format.uniformTypeIdentifier as CFString,
            1,
            nil
        ) else {
            throw WorkflowError.imageEncodingUnsupported(format)
        }
        let properties: CFDictionary?
        switch format {
        case .jpeg, .heic:
            properties = [
                kCGImageDestinationLossyCompressionQuality: Double(quality) / 100
            ] as CFDictionary
        case .png, .webp:
            properties = nil
        }
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw WorkflowError.imageEncodeFailed
        }
        let data = mutable as Data
        guard !data.isEmpty,
              data.count <= WorkflowImageLimits.maximumEncodedBytes else {
            throw WorkflowError.imageTooLarge
        }
        return data
    }

    private static func fit(
        _ image: CGImage,
        format: WorkflowImageFormat,
        quality: Int,
        target: UInt64,
        cancellation: WorkflowCancellationToken
    ) throws -> (image: CGImage, data: Data) {
        try requireEncodable(format)
        let floor = min(max(image.width, image.height), WorkflowImageLimits.minimumTargetEdge)
        var current = image
        for _ in 0..<WorkflowImageLimits.maximumFitAttempts {
            try cancellation.check()
            let first = try encode(current, format: format, quality: quality)
            if UInt64(first.count) <= target { return (current, first) }

            if format != .png, quality > 40 {
                let lowest = try encode(current, format: format, quality: 40)
                if UInt64(lowest.count) <= target {
                    var best = lowest
                    var low = 40
                    var high = quality
                    while low + 1 < high {
                        try cancellation.check()
                        let middle = low + (high - low) / 2
                        let candidate = try encode(current, format: format, quality: middle)
                        if UInt64(candidate.count) <= target {
                            best = candidate
                            low = middle
                        } else {
                            high = middle
                        }
                    }
                    return (current, best)
                }
            }

            let edge = max(current.width, current.height)
            if edge <= floor { break }
            let estimatedScale = sqrt(Double(target) / Double(max(1, first.count))) * 0.92
            let scale = min(0.85, max(0.45, estimatedScale.isFinite ? estimatedScale : 0.8))
            let next = max(floor, min(edge - 1, Int((Double(edge) * scale).rounded(.down))))
            let ratio = Double(next) / Double(edge)
            current = try rasterize(
                current,
                width: max(1, Int((Double(current.width) * ratio).rounded())),
                height: max(1, Int((Double(current.height) * ratio).rounded())),
                opaque: format == .jpeg || format == .heic
            )
        }
        throw WorkflowError.imageTargetUnreachable
    }
}
