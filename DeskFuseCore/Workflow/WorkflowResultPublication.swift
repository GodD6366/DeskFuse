import Foundation

/// The result metadata the host needs before it writes a pasteboard or shares a
/// run. Image steps can explicitly ask for image bytes or a file reference; the
/// executor records that decision here instead of letting the UI infer it from
/// the file extension.
public struct WorkflowResultPresentation: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case text
        case files
    }

    public struct Image: Equatable, Sendable {
        public let relativePath: String
        public let uniformTypeIdentifier: String

        public init(relativePath: String, uniformTypeIdentifier: String) {
            self.relativePath = relativePath
            self.uniformTypeIdentifier = uniformTypeIdentifier
        }
    }

    public let kind: Kind
    public let images: [Image]

    public init(kind: Kind, images: [Image] = []) {
        self.kind = kind
        self.images = images
    }

    public static let text = WorkflowResultPresentation(kind: .text)
    public static let files = WorkflowResultPresentation(kind: .files)

    public var isText: Bool { kind == .text }

    public var inlineImagePaths: Set<String> {
        Set(images.map(\.relativePath))
    }

    public func imageType(for relativePath: String) -> String? {
        images.first { $0.relativePath == relativePath }?.uniformTypeIdentifier
    }
}

enum WorkflowResultImageTypes {
    static func uniformTypeIdentifier(for format: WorkflowImageFormat) -> String {
        format.uniformTypeIdentifier
    }

    static func uniformTypeIdentifier(forFileName name: String) -> String? {
        switch WorkflowNames.split(name).extension.lowercased() {
        case "png": "public.png"
        case "jpg", "jpeg": "public.jpeg"
        case "tif", "tiff": "public.tiff"
        case "gif": "com.compuserve.gif"
        case "bmp": "com.microsoft.bmp"
        case "heic", "heif": "public.heic"
        case "webp": "org.webmproject.webp"
        default: nil
        }
    }

    static func uniformTypeIdentifier(
        forFileName name: String,
        format: WorkflowImageFormat?
    ) -> String? {
        if let format { return uniformTypeIdentifier(for: format) }
        return uniformTypeIdentifier(forFileName: name)
    }
}

public struct WorkflowMaterializedText: Equatable, Sendable {
    public let fileName: String
    public let byteCount: UInt64

    public init(fileName: String, byteCount: UInt64) {
        self.fileName = fileName
        self.byteCount = byteCount
    }
}

/// Materializes a text-only result as `result.txt` in the workspace's private
/// stage. The host can detach it into a durable result directory and hand its
/// URL to another process without keeping the execution lease alive.
public enum WorkflowTextResultWriter {
    public static let fileName = "result.txt"

    public static func write(
        _ text: String,
        to workspace: WorkflowWorkspace
    ) throws -> WorkflowMaterializedText {
        try workspace.ensureOpen()
        let data = Data(text.utf8)
        guard data.count <= WorkflowLimits.maximumTextBytes else {
            throw WorkflowError.textTooLarge
        }
        let temporary = ".result.\(UUID().uuidString.lowercased())"
        do {
            try workspace.stage.write(temporary, data: data)
            do {
                try workspace.stage.moveExclusive(
                    temporary,
                    to: workspace.stage,
                    name: fileName
                )
            } catch {
                try? workspace.stage.removeFile(temporary)
                throw error
            }
            try workspace.stage.synchronize()
            return WorkflowMaterializedText(
                fileName: fileName,
                byteCount: UInt64(data.count)
            )
        } catch let error as WorkflowError {
            throw error
        } catch {
            throw WorkflowError.fileOperationFailed
        }
    }
}
