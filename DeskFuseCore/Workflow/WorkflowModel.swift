import Foundation

public enum WorkflowError: Error, Equatable, Sendable {
    case invalidIdentifier
    case invalidName
    case invalidSchema
    case invalidStepCount
    case invalidStep(index: Int)
    case textStepTypeMismatch(index: Int)
    case fileStepTypeMismatch(index: Int)
    case imageStepTypeMismatch(index: Int)
    case invalidOutput
    case invalidShortcut(index: Int)
    case parameterTooLarge
    case emptyFind
    case invalidRename
    case invalidImageParameters
    case invalidVectorClock
    case invalidRevision
    case invalidRecord
    case invalidDocument
    case recordTooLarge
    case capacityExceeded
    case revisionExhausted
    case equalRevisionDifferentContent
    case conflictNotFound
    case unsupportedInputType
    case unsupportedStep(index: Int, kind: WorkflowStepKind)
    case workflowNotFound
    case workflowDisabled
    case invalidExecutionLimit
    case cancelled
    case recursiveExecution
    case textTooLarge
    case corruptStore
    case unsafeFileName
    case invalidSource
    case sourceChanged
    case fileTooLarge
    case unsafeWorkspace
    case workspaceClosed
    case resultLeaseClosed
    case imageDecodeFailed
    case imageEncodeFailed
    case imageEncodingUnsupported(WorkflowImageFormat)
    case imageTooLarge
    case imageTargetUnreachable
    case shortcutNotBound
    case shortcutNotFound
    case shortcutFailed
    case shortcutTimedOut
    case shortcutOutputMismatch
    case fileOperationFailed
}

public enum WorkflowLimits {
    public static let maximumStepCount = 32
    public static let maximumNameCharacters = 80
    public static let maximumIdentifierBytes = 128
    public static let maximumParameterBytes = 16 * 1024
    public static let maximumTargetBytes: UInt64 = 128 * 1024 * 1024
    public static let maximumRecordBytes = 128 * 1024
    public static let maximumRecords = 2048
    public static let maximumConflicts = 256
    public static let maximumClockEntries = 128
    public static let maximumDocumentBytes = 64 * 1024 * 1024
    public static let defaultTextBytes = 16 * 1024 * 1024
    public static let maximumTextBytes = 64 * 1024 * 1024
    public static let maximumExecutionDepth = 8
    public static let maximumFileTotalBytes = TransferManifest.maximumTotalBytes
    public static let maximumFileEntries = TransferManifest.maximumEntries
    public static let maximumImageBytes = 128 * 1024 * 1024
    public static let maximumImagePixels = 32 * 1024 * 1024
    public static let maximumImageDimension = 16_384
}

public enum WorkflowIdentifierRules {
    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= WorkflowLimits.maximumIdentifierBytes
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

public enum WorkflowContentType: String, Codable, CaseIterable, Sendable {
    case any
    case text
    case image
    case files

    var canonicalCode: UInt8 {
        switch self {
        case .any: 0
        case .text: 1
        case .image: 2
        case .files: 3
        }
    }
}

public enum WorkflowStepKind: String, Codable, CaseIterable, Sendable {
    case compress
    case resize
    case convert
    case systemShortcut
    case textReplace
    case textTrim
    case rename
    case zip
    case copy
    case paste

    var canonicalCode: UInt8 {
        switch self {
        case .compress: 0
        case .resize: 1
        case .convert: 2
        case .systemShortcut: 3
        case .textReplace: 4
        case .textTrim: 5
        case .rename: 6
        case .zip: 7
        case .copy: 8
        case .paste: 9
        }
    }
}

public enum WorkflowImageFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg
    case webp
    case heic

    var canonicalCode: UInt8 {
        switch self {
        case .png: 0
        case .jpeg: 1
        case .webp: 2
        case .heic: 3
        }
    }
}

public enum WorkflowImageOutputShape: String, Codable, CaseIterable, Sendable {
    case followSource
    case image
    case file

    var canonicalCode: UInt8 {
        switch self {
        case .followSource: 0
        case .image: 1
        case .file: 2
        }
    }
}

/// A flat step record keeps persisted JSON and native editors explicit. Only
/// fields that belong to the selected kind are read by the executor.
public struct WorkflowStep: Codable, Equatable, Sendable {
    public var kind: WorkflowStepKind
    public var quality: UInt8
    public var targetBytes: UInt64?
    public var maxEdge: UInt32?
    public var scalePercent: UInt32?
    public var format: WorkflowImageFormat
    public var shortcutID: String
    public var shortcutName: String
    public var outputShape: WorkflowImageOutputShape
    public var shortcutOutput: WorkflowContentType
    public var find: String
    public var replacement: String
    public var prefix: String
    public var suffix: String

    public init(
        kind: WorkflowStepKind,
        quality: UInt8 = 85,
        targetBytes: UInt64? = nil,
        maxEdge: UInt32? = nil,
        scalePercent: UInt32? = nil,
        format: WorkflowImageFormat = .png,
        shortcutID: String = "",
        shortcutName: String = "",
        outputShape: WorkflowImageOutputShape = .followSource,
        shortcutOutput: WorkflowContentType = .any,
        find: String = "",
        replacement: String = "",
        prefix: String = "",
        suffix: String = ""
    ) {
        self.kind = kind
        self.quality = quality
        self.targetBytes = targetBytes
        self.maxEdge = maxEdge
        self.scalePercent = scalePercent
        self.format = format
        self.shortcutID = shortcutID
        self.shortcutName = shortcutName
        self.outputShape = outputShape
        self.shortcutOutput = shortcutOutput
        self.find = find
        self.replacement = replacement
        self.prefix = prefix
        self.suffix = suffix
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try container.decode(WorkflowStepKind.self, forKey: .kind),
            quality: try container.decodeIfPresent(UInt8.self, forKey: .quality) ?? 85,
            targetBytes: try container.decodeIfPresent(UInt64.self, forKey: .targetBytes),
            maxEdge: try container.decodeIfPresent(UInt32.self, forKey: .maxEdge),
            scalePercent: try container.decodeIfPresent(UInt32.self, forKey: .scalePercent),
            format: try container.decodeIfPresent(WorkflowImageFormat.self, forKey: .format) ?? .png,
            shortcutID: try container.decodeIfPresent(String.self, forKey: .shortcutID) ?? "",
            shortcutName: try container.decodeIfPresent(String.self, forKey: .shortcutName) ?? "",
            outputShape: try container.decodeIfPresent(WorkflowImageOutputShape.self, forKey: .outputShape) ?? .followSource,
            shortcutOutput: try container.decodeIfPresent(WorkflowContentType.self, forKey: .shortcutOutput) ?? .any,
            find: try container.decodeIfPresent(String.self, forKey: .find) ?? "",
            replacement: try container.decodeIfPresent(String.self, forKey: .replacement) ?? "",
            prefix: try container.decodeIfPresent(String.self, forKey: .prefix) ?? "",
            suffix: try container.decodeIfPresent(String.self, forKey: .suffix) ?? ""
        )
    }

    func validate(index: Int) throws {
        let textFields = [find, replacement, prefix, suffix]
        guard textFields.allSatisfy({ $0.utf8.count <= WorkflowLimits.maximumParameterBytes }) else {
            throw WorkflowError.parameterTooLarge
        }
        guard quality >= 1, quality <= 100 else { throw WorkflowError.invalidImageParameters }
        if let targetBytes {
            guard (1024...WorkflowLimits.maximumTargetBytes).contains(targetBytes) else {
                throw WorkflowError.invalidImageParameters
            }
        }
        if let maxEdge, maxEdge < 1 || maxEdge > 16384 { throw WorkflowError.invalidImageParameters }
        if let scalePercent, scalePercent < 1 || scalePercent > 100 { throw WorkflowError.invalidImageParameters }
        if kind == .resize, (maxEdge == nil) == (scalePercent == nil) {
            throw WorkflowError.invalidImageParameters
        }
        if kind == .textReplace, find.isEmpty { throw WorkflowError.emptyFind }
        if kind == .rename,
           textFields.contains(where: {
               $0.contains("/") || $0.contains("\\")
                   || $0.unicodeScalars.contains(where: { $0.value == 0 })
           }) {
            throw WorkflowError.invalidRename
        }
        if kind == .systemShortcut {
            guard !shortcutID.isEmpty,
                  shortcutID.utf8.count <= 256,
                  shortcutName.utf8.count <= 1024 else {
                throw WorkflowError.invalidShortcut(index: index)
            }
        }
    }
}

/// Definition identity is stable across revisions. The catalog stores the
/// definition under this ID and a tombstone keeps the same key after deletion.
public struct WorkflowDefinition: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 2

    public var version: UInt32
    public var id: String
    public var name: String
    public var enabled: Bool
    public var inputType: WorkflowContentType
    public var steps: [WorkflowStep]

    public init(
        id: String,
        name: String,
        enabled: Bool = true,
        inputType: WorkflowContentType = .any,
        steps: [WorkflowStep]
    ) {
        self.version = Self.currentVersion
        self.id = id
        self.name = name
        self.enabled = enabled
        self.inputType = inputType
        self.steps = steps
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
            inputType: try container.decodeIfPresent(WorkflowContentType.self, forKey: .inputType) ?? .any,
            steps: try container.decode([WorkflowStep].self, forKey: .steps)
        )
        version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
    }

    public func validate() throws {
        guard version == Self.currentVersion else { throw WorkflowError.invalidSchema }
        guard WorkflowIdentifierRules.isValid(id) else { throw WorkflowError.invalidIdentifier }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              name.count <= WorkflowLimits.maximumNameCharacters,
              name.utf8.count <= 1024 else {
            throw WorkflowError.invalidName
        }
        guard (1...WorkflowLimits.maximumStepCount).contains(steps.count) else {
            throw WorkflowError.invalidStepCount
        }

        var currentType = inputType
        var shortcutIDs = Set<String>()
        var outputIndex: Int?
        for (index, step) in steps.enumerated() {
            try step.validate(index: index)
            switch step.kind {
            case .textReplace, .textTrim:
                guard currentType == .any || currentType == .text else {
                    throw WorkflowError.textStepTypeMismatch(index: index)
                }
                currentType = .text
            case .rename, .zip:
                guard currentType == .any || currentType == .files else {
                    throw WorkflowError.fileStepTypeMismatch(index: index)
                }
                currentType = .files
            case .compress, .resize, .convert:
                guard currentType == .any || currentType == .image || currentType == .files else {
                    throw WorkflowError.imageStepTypeMismatch(index: index)
                }
            case .systemShortcut:
                guard shortcutIDs.insert(step.shortcutID).inserted else {
                    throw WorkflowError.invalidShortcut(index: index)
                }
                currentType = step.shortcutOutput
            case .copy, .paste:
                guard outputIndex == nil, index == steps.count - 1 else {
                    throw WorkflowError.invalidOutput
                }
                outputIndex = index
            }
        }
        guard outputIndex != nil else { throw WorkflowError.invalidOutput }
    }
}
