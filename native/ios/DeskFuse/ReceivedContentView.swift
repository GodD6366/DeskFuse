import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ReceivedContentView: View {
    let content: SharedContent
    @State private var copied = false
    @State private var exporting = false
    @State private var exportStatus: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                switch content {
                case .text(let text):
                    HStack {
                        Button {
                            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
                                                         options: [.localOnly: true])
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制全文", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        ShareLink(item: text)
                    }
                    .buttonStyle(.bordered)
                    Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                case .file(let file):
                    AttachmentPreview(file: file)
                    Button("存储到「文件」", systemImage: "square.and.arrow.down") { exporting = true }
                        .buttonStyle(.bordered)
                        .fileExporter(isPresented: $exporting, document: TransferDocument(data: file.data),
                                      contentType: .data, defaultFilename: file.name) { result in
                            switch result {
                            case .success: exportStatus = "已保存。"
                            case .failure: exportStatus = "保存未完成，请重新选择位置。"
                            }
                        }
                    if let exportStatus { Text(exportStatus).foregroundStyle(.secondary) }
                }
            }
            .frame(maxWidth: 720).padding(24).frame(maxWidth: .infinity)
        }
    }
}

private struct TransferDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw QuickShareError.invalidFile }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Keep the preview bounded while preserving the original bytes for export.
struct AttachmentPreview: View {
    let file: Attachment
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 8) {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFit().frame(maxHeight: 480)
                    .clipShape(.rect(cornerRadius: 16))
            } else {
                Image(systemName: "doc").font(.largeTitle).foregroundStyle(.secondary)
            }
            Text(file.name).font(.headline).multilineTextAlignment(.center)
            Text(ByteCountFormatter.string(fromByteCount: Int64(file.data.count), countStyle: .file))
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .task {
            let ext = (file.name as NSString).pathExtension
            guard UTType(filenameExtension: ext)?.conforms(to: .image) == true else { return }
            let thumbnail = await Self.thumbnail(file.data)
            if !Task.isCancelled { image = thumbnail }
        }
    }

    @concurrent static func thumbnail(_ data: Data, maxPixelSize: Int = 1600) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
