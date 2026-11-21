import DeskFuseCore
import Foundation
import ImageIO
import Vision

public enum LocalOCRError: Error, Equatable, Sendable { case unsupported, invalidImage, imageTooLarge, busy, unavailable }

/// One worker; ImageIO/Vision never execute on MainActor. Only verified local
/// bytes enter this path. No URL/network input, background scanning or helper.
public actor LocalImageTextRecognizer {
    public init() {}
    public func recognize(_ bytes: Data) throws -> (text: String, truncated: Bool) {
        try autoreleasepool { try recognizeImage(bytes) }
    }
    private func recognizeImage(_ bytes: Data) throws -> (text: String, truncated: Bool) {
        try Task.checkCancellation()
        guard bytes.count <= PreparedClipboard.maximumCacheBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw LocalOCRError.invalidImage }
        guard width <= 32_768, height <= 32_768, width <= 40_000_000 / height else { throw LocalOCRError.imageTooLarge }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2560,
                       kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw LocalOCRError.invalidImage }
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        try Task.checkCancellation() // Cancelled callers cannot publish a late result.
        let observations = request.results ?? []
        var text = ""
        var size = 0
        var truncated = observations.count > 1024
        for observation in observations.prefix(1024) {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let line = (text.isEmpty ? "" : "\n") + candidate.string
            if size + line.utf8.count > HistoryRecognizedText.maximumUTF8Bytes { truncated = true; break }
            text += line
            size += line.utf8.count
        }
        return (text, truncated)
    }
}
