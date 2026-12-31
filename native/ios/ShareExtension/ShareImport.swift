import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ShareImport: Sendable {
    case text(OutboxItem)
    case file(StagedFile)

    /// Providers can publish several representations of a single attachment.
    /// Never silently discard other attachments in a multi-item share.
    @MainActor
    static func load(from context: NSExtensionContext, track: (Progress) -> Void) async throws -> ShareImport {
        let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
        guard items.count == 1, let item = items.first else { throw ImportError.singleItem }
        let providers = item.attachments ?? []
        if providers.isEmpty { return try makeText(item.attributedContentText?.string) }
        guard providers.count == 1, let provider = providers.first else { throw ImportError.singleItem }

        let types = provider.registeredContentTypes
        let name = provider.suggestedName
        let fileType = types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        let fileURL = types.contains { $0.conforms(to: .fileURL) }
        let webURL = !fileURL && types.contains { $0.conforms(to: .url) }
        return try await withCheckedThrowingContinuation { continuation in
            if webURL || (fileURL && fileType == nil) {
                track(provider.loadObject(ofClass: URL.self) { url, _ in
                    continuation.resume(with: Result {
                        guard let url, url.isFileURL == fileURL else { throw QuickShareError.invalidFile }
                        if fileURL { return .file(try StagedFile(source: url, suggestedName: name)) }
                        return try makeText(url.absoluteString)
                    })
                })
            } else if !fileURL && types.contains(where: { $0 == .text || $0.conforms(to: .plainText) }) {
                track(provider.loadObject(ofClass: String.self) { text, _ in
                    continuation.resume(with: Result { try makeText(text) })
                })
            } else if let fileType {
                track(provider.loadFileRepresentation(forTypeIdentifier: fileType.identifier) { url, _ in
                    continuation.resume(with: Result {
                        guard let url else { throw QuickShareError.invalidFile }
                        // The provider may delete its temporary file as soon as this callback returns.
                        return .file(try StagedFile(source: url, suggestedName: name))
                    })
                })
            } else {
                continuation.resume(throwing: QuickShareError.invalidFile)
            }
        }
    }

    private static func makeText(_ text: String?) throws -> ShareImport {
        guard let text else { throw ImportError.emptyText }
        guard text.utf8.count <= 1 << 20 else { throw QuickShareError.textSize }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ImportError.emptyText }
        return .text(OutboxItem(content: .text(text)))
    }

    enum ImportError: Error { case singleItem, emptyText }
}

/// Keep the original bytes off the extension heap and use a bounded image preview.
final class StagedFile: Sendable {
    let id = UUID()
    let url: URL
    let name: String
    let length: Int
    let isImage: Bool
    let thumbnail: CGImage?

    init(source: URL, suggestedName: String?) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let size = try Attachment.fileLength(source)
        let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        do {
            try files.copyItem(at: source, to: copy)
            guard try copy.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
                  try Attachment.fileLength(copy) == size else { throw QuickShareError.invalidFile }
            try files.setAttributes([.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600],
                                    ofItemAtPath: copy.path)
        } catch {
            try? files.removeItem(at: copy)
            throw QuickShareError.invalidFile
        }

        let image = CGImageSourceCreateWithURL(copy as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        let type = image.flatMap { CGImageSourceGetType($0) as String? }.flatMap { UTType($0) }
        var filename = suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? source.lastPathComponent
        if (filename as NSString).pathExtension.isEmpty {
            let ext = source.pathExtension.isEmpty ? type?.preferredFilenameExtension : source.pathExtension
            if let ext, !ext.isEmpty { filename += ".\(ext)" }
        }
        url = copy
        length = size
        name = Attachment.safeName(filename)
        let recognizedImage = type?.conforms(to: .image) == true
        isImage = recognizedImage
        if let image, recognizedImage,
           let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           width > 0, height > 0, width <= 40_000_000 / height {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
            ]
            thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary)
        } else {
            thumbnail = nil
        }
    }

    func discard() { try? FileManager.default.removeItem(at: url) }

    deinit { discard() }
}
