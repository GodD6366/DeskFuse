import Foundation

public enum WorkflowRemoteError: String, Error, Equatable, Sendable {
    case malformed
    case tooLarge
    case unsupported
    case invalidIdentifier
}

public enum WorkflowRemoteLimits {
    /// Bounded Control body. The negotiated Control receive window must still
    /// admit `body + 25` bytes, so this stays far below the 2 MiB window.
    public static let maximumBodyBytes = 128 * 1024
    public static let maximumIdentifierBytes = WorkflowLimits.maximumIdentifierBytes
    public static let maximumRuleNameBytes = 320
    public static let maximumAvailableRules = 64
    /// The receiver must answer a request (accepted or rejected) within this
    /// window. It covers one clipboard capture plus engine admission.
    public static let admissionTimeoutMilliseconds: UInt64 = 3_000
    /// The requester stops waiting for a result after this window. A late
    /// result is ignored rather than retried; the run is never restarted.
    public static let resultTimeoutMilliseconds: UInt64 = 120_000
    public static let requestRetentionMilliseconds: UInt64 = 600_000
    public static let maximumRetainedRequests = 256
    public static let maximumInflightRequests = 8
    /// Inline result text. Anything larger is materialized as `result.txt` on
    /// the receiver and described by digest and byte count only.
    public static let maximumInlineResultBytes = 64 * 1024
    public static let maximumResultFiles = 64
    public static let maximumFailureMessageBytes = 1_024
}

/// What one peer may run locally. Only the locally granted rule identifier and
/// its display name cross the wire; grant identity, expiry, peer and session
/// binding never leave this Mac.
public struct WorkflowRemoteRuleDescriptor: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) throws {
        guard WorkflowIdentifierRules.isValid(id),
              id.utf8.count <= WorkflowRemoteLimits.maximumIdentifierBytes,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= WorkflowRemoteLimits.maximumRuleNameBytes,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkflowRemoteError.invalidIdentifier
        }
        self.id = id
        self.name = name
    }
}

public struct WorkflowRemoteRequest: Equatable, Sendable {
    public let id: UUID
    public let ruleID: String
    public let sentAtMilliseconds: UInt64

    public init(id: UUID = UUID(), ruleID: String, sentAtMilliseconds: UInt64) throws {
        guard WorkflowIdentifierRules.isValid(ruleID),
              ruleID.utf8.count <= WorkflowRemoteLimits.maximumIdentifierBytes else {
            throw WorkflowRemoteError.invalidIdentifier
        }
        self.id = id
        self.ruleID = ruleID
        self.sentAtMilliseconds = sentAtMilliseconds
    }
}

/// Stable failure categories. A response never carries a local path, grant or
/// native shortcut identifier.
public enum WorkflowRemoteRejectionCode: UInt8, CaseIterable, Sendable {
    case unsupported = 1
    case unauthorized = 2
    case notEnabled = 3
    case ruleNotFound = 4
    case ruleNotRemote = 5
    case queueFull = 6
    case duplicate = 7
    case admissionTimeout = 8
    case manualRunActive = 9
    case disabled = 10
    case malformed = 11
    case busy = 12
    case unavailable = 13
    case cancelled = 14
    case inputUnavailable = 15
}

public enum WorkflowRemoteOutcome: Equatable, Sendable {
    case completed(actionCount: Int)
    case cancelled(actionIndex: Int?)
    case failed(actionIndex: Int?, message: String)
}

public struct WorkflowRemoteFileDescriptor: Equatable, Sendable {
    public let name: String
    public let byteCount: UInt64
    public let kind: TransferEntryKind
    /// The file stays on the receiver. Nothing is uploaded implicitly; the
    /// existing transfer channel is only used when a person asks for it.
    public let availableLocally: Bool

    public init(name: String, byteCount: UInt64, kind: TransferEntryKind, availableLocally: Bool) {
        self.name = name
        self.byteCount = byteCount
        self.kind = kind
        self.availableLocally = availableLocally
    }
}

public struct WorkflowRemoteResult: Equatable, Sendable {
    public let runID: UUID
    public let outcome: WorkflowRemoteOutcome
    /// Bounded inline text. Nil means the result text is not inline: either the
    /// run produced none, or it exceeded the inline cap and was materialized as
    /// `result.txt` on the receiver.
    public let text: String?
    public let textByteCount: UInt64
    public let textDigest: String?
    public let truncated: Bool
    public let materializedFileName: String?
    public let files: [WorkflowRemoteFileDescriptor]
    public let inputContentType: WorkflowContentType?
    public let inputByteCount: Int

    public init(
        runID: UUID,
        outcome: WorkflowRemoteOutcome,
        text: String? = nil,
        textByteCount: UInt64 = 0,
        textDigest: String? = nil,
        truncated: Bool = false,
        materializedFileName: String? = nil,
        files: [WorkflowRemoteFileDescriptor] = [],
        inputContentType: WorkflowContentType? = nil,
        inputByteCount: Int = 0
    ) {
        self.runID = runID
        self.outcome = outcome
        self.text = text
        self.textByteCount = textByteCount
        self.textDigest = textDigest
        self.truncated = truncated
        self.materializedFileName = materializedFileName
        self.files = files
        self.inputContentType = inputContentType
        self.inputByteCount = inputByteCount
    }
}

public enum WorkflowRemoteResponse: Equatable, Sendable {
    /// The request was admitted by the local automation engine.
    case accepted(requestID: UUID, runID: UUID)
    case rejected(requestID: UUID, code: WorkflowRemoteRejectionCode, detail: String)
    case result(requestID: UUID, result: WorkflowRemoteResult)
    case cancelled(requestID: UUID, runID: UUID, actionIndex: Int?)

    public var requestID: UUID {
        switch self {
        case let .accepted(requestID, _), let .rejected(requestID, _, _),
             let .result(requestID, _), let .cancelled(requestID, _, _):
            requestID
        }
    }
}

/// Remote workflow trigger dialect. It is domain separated from definition
/// replication: a peer that may sync definitions is not thereby allowed to run
/// anything, and a grant is never transported.
public enum WorkflowRemoteMessage: Equatable, Sendable {
    private static let magic = Data("DF2WFR01".utf8)

    /// Sent by the receiver after activation and after any local grant change.
    case available([WorkflowRemoteRuleDescriptor])
    case request(WorkflowRemoteRequest)
    case cancel(requestID: UUID)
    case response(WorkflowRemoteResponse)

    public func encoded() throws -> Data {
        var body = Data([Self.tag(for: self)])
        body.append(Self.magic)
        switch self {
        case let .available(rules):
            guard rules.count <= WorkflowRemoteLimits.maximumAvailableRules else {
                throw WorkflowRemoteError.tooLarge
            }
            body.append(UInt8(rules.count))
            for rule in rules {
                body.append(UInt8(rule.id.utf8.count))
                body.append(Data(rule.id.utf8))
                let name = Data(rule.name.utf8)
                guard name.count <= Int(UInt16.max) else { throw WorkflowRemoteError.tooLarge }
                body.append(UInt16(name.count).littleEndianBytes)
                body.append(name)
            }
        case let .request(request):
            body.append(request.id.bytes)
            body.append(UInt8(request.ruleID.utf8.count))
            body.append(Data(request.ruleID.utf8))
            body.append(request.sentAtMilliseconds.littleEndianBytes)
        case let .cancel(requestID):
            body.append(requestID.bytes)
        case let .response(response):
            try Self.append(response, to: &body)
        }
        guard body.count <= WorkflowRemoteLimits.maximumBodyBytes else {
            throw WorkflowRemoteError.tooLarge
        }
        return body
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count >= 9, data.count <= WorkflowRemoteLimits.maximumBodyBytes else {
            throw WorkflowRemoteError.tooLarge
        }
        var reader = Reader(Data(data.dropFirst()))
        guard Data(try reader.bytes(count: 8)) == magic else { throw WorkflowRemoteError.malformed }
        return try decode(tag: data[data.startIndex], reader: &reader)
    }

    private static func tag(for message: WorkflowRemoteMessage) -> UInt8 {
        switch message {
        case .available: 1
        case .request: 2
        case .cancel: 3
        case .response: 4
        }
    }

    private static func decode(tag: UInt8, reader: inout Reader) throws -> Self {
        switch tag {
        case 1:
            let count = Int(try reader.u8())
            guard count <= WorkflowRemoteLimits.maximumAvailableRules else {
                throw WorkflowRemoteError.malformed
            }
            var rules: [WorkflowRemoteRuleDescriptor] = []
            var ids = Set<String>()
            for _ in 0..<count {
                let value = try reader.string8(maximum: WorkflowRemoteLimits.maximumIdentifierBytes)
                let name = try reader.string16(maximum: WorkflowRemoteLimits.maximumRuleNameBytes)
                let rule = try WorkflowRemoteRuleDescriptor(id: value, name: name)
                guard ids.insert(rule.id).inserted else { throw WorkflowRemoteError.malformed }
                rules.append(rule)
            }
            guard reader.isAtEnd else { throw WorkflowRemoteError.malformed }
            return .available(rules)
        case 2:
            let id = try reader.uuid()
            let ruleID = try reader.string8(maximum: WorkflowRemoteLimits.maximumIdentifierBytes)
            let sent = try reader.u64()
            let request = try WorkflowRemoteRequest(
                id: id,
                ruleID: ruleID,
                sentAtMilliseconds: sent
            )
            guard reader.isAtEnd else { throw WorkflowRemoteError.malformed }
            return .request(request)
        case 3:
            let id = try reader.uuid()
            guard reader.isAtEnd else { throw WorkflowRemoteError.malformed }
            return .cancel(requestID: id)
        case 4:
            let response = try decodeResponse(reader: &reader)
            guard reader.isAtEnd else { throw WorkflowRemoteError.malformed }
            return .response(response)
        default:
            throw WorkflowRemoteError.malformed
        }
    }

    private static func append(_ response: WorkflowRemoteResponse, to body: inout Data) throws {
        switch response {
        case let .accepted(requestID, runID):
            body.append(1)
            body.append(requestID.bytes)
            body.append(runID.bytes)
        case let .rejected(requestID, code, detail):
            let text = Data(detail.utf8.prefix(WorkflowRemoteLimits.maximumFailureMessageBytes))
            body.append(2)
            body.append(requestID.bytes)
            body.append(code.rawValue)
            body.append(UInt16(text.count).littleEndianBytes)
            body.append(text)
        case let .result(requestID, result):
            body.append(3)
            body.append(requestID.bytes)
            try append(result, to: &body)
        case let .cancelled(requestID, runID, actionIndex):
            body.append(4)
            body.append(requestID.bytes)
            body.append(runID.bytes)
            body.append(actionIndex.map { UInt8(clamping: $0) } ?? 0xFF)
        }
    }

    private static func append(_ result: WorkflowRemoteResult, to body: inout Data) throws {
        body.append(result.runID.bytes)
        switch result.outcome {
        case let .completed(actionCount):
            body.append(1)
            body.append(UInt8(clamping: actionCount))
        case let .cancelled(actionIndex):
            body.append(2)
            body.append(actionIndex.map { UInt8(clamping: $0) } ?? 0xFF)
        case let .failed(actionIndex, message):
            body.append(3)
            body.append(actionIndex.map { UInt8(clamping: $0) } ?? 0xFF)
            let text = Data(message.utf8.prefix(WorkflowRemoteLimits.maximumFailureMessageBytes))
            body.append(UInt16(text.count).littleEndianBytes)
            body.append(text)
        }
        if let text = result.text {
            let data = Data(text.utf8)
            guard data.count <= WorkflowRemoteLimits.maximumInlineResultBytes else {
                throw WorkflowRemoteError.tooLarge
            }
            body.append(1)
            body.append(UInt32(data.count).littleEndianBytes)
            body.append(data)
        } else {
            body.append(0)
        }
        body.append(result.textByteCount.littleEndianBytes)
        if let digest = result.textDigest {
            guard let bytes = Self.digestBytes(digest) else { throw WorkflowRemoteError.malformed }
            body.append(1)
            body.append(contentsOf: bytes)
        } else {
            body.append(0)
        }
        body.append(result.truncated ? 1 : 0)
        if let name = result.materializedFileName {
            let data = Data(name.utf8)
            guard !data.isEmpty,
                  data.count <= WorkflowRemoteLimits.maximumIdentifierBytes,
                  !name.contains("/"),
                  !name.contains("\\") else { throw WorkflowRemoteError.malformed }
            body.append(UInt8(data.count))
            body.append(data)
        } else {
            body.append(0)
        }
        guard result.files.count <= WorkflowRemoteLimits.maximumResultFiles else {
            throw WorkflowRemoteError.tooLarge
        }
        body.append(UInt8(result.files.count))
        for file in result.files {
            let name = Data(file.name.utf8)
            guard !name.isEmpty,
                  name.count <= Int(UInt16.max),
                  !file.name.contains("/"),
                  !file.name.contains("\\"),
                  !name.contains(0) else {
                throw WorkflowRemoteError.malformed
            }
            body.append(UInt16(name.count).littleEndianBytes)
            body.append(name)
            body.append(file.byteCount.littleEndianBytes)
            body.append(file.kind.rawValue)
            body.append(file.availableLocally ? 1 : 0)
        }
        body.append(result.inputContentType?.canonicalCode ?? 0)
        guard result.inputByteCount >= 0,
              result.inputByteCount <= Int(UInt32.max) else {
            throw WorkflowRemoteError.malformed
        }
        body.append(UInt32(result.inputByteCount).littleEndianBytes)
    }

    private static func decodeResponse(reader: inout Reader) throws -> WorkflowRemoteResponse {
        switch try reader.u8() {
        case 1:
            let requestID = try reader.uuid()
            let runID = try reader.uuid()
            return .accepted(requestID: requestID, runID: runID)
        case 2:
            let requestID = try reader.uuid()
            guard let code = WorkflowRemoteRejectionCode(rawValue: try reader.u8()) else {
                throw WorkflowRemoteError.malformed
            }
            let detail = try reader.string16(maximum: WorkflowRemoteLimits.maximumFailureMessageBytes)
            return .rejected(requestID: requestID, code: code, detail: detail)
        case 3:
            let requestID = try reader.uuid()
            return .result(requestID: requestID, result: try decodeResult(reader: &reader))
        case 4:
            let requestID = try reader.uuid()
            let runID = try reader.uuid()
            let index = try reader.u8()
            return .cancelled(
                requestID: requestID,
                runID: runID,
                actionIndex: index == 0xFF ? nil : Int(index)
            )
        default:
            throw WorkflowRemoteError.malformed
        }
    }

    private static func decodeResult(reader: inout Reader) throws -> WorkflowRemoteResult {
        let runID = try reader.uuid()
        let outcome: WorkflowRemoteOutcome
        switch try reader.u8() {
        case 1:
            outcome = .completed(actionCount: Int(try reader.u8()))
        case 2:
            let index = try reader.u8()
            outcome = .cancelled(actionIndex: index == 0xFF ? nil : Int(index))
        case 3:
            let index = try reader.u8()
            let message = try reader.string16(maximum: WorkflowRemoteLimits.maximumFailureMessageBytes)
            outcome = .failed(
                actionIndex: index == 0xFF ? nil : Int(index),
                message: message
            )
        default:
            throw WorkflowRemoteError.malformed
        }
        var text: String?
        switch try reader.u8() {
        case 0: text = nil
        case 1:
            let count = Int(try reader.u32())
            guard count <= WorkflowRemoteLimits.maximumInlineResultBytes else {
                throw WorkflowRemoteError.tooLarge
            }
            let bytes = try reader.bytes(count: count)
            text = String(decoding: bytes, as: UTF8.self)
        default: throw WorkflowRemoteError.malformed
        }
        let textByteCount = try reader.u64()
        var digest: String?
        switch try reader.u8() {
        case 0: digest = nil
        case 1:
            let bytes = try reader.bytes(count: 32)
            digest = bytes.map { String(format: "%02x", $0) }.joined()
        default: throw WorkflowRemoteError.malformed
        }
        let truncated = try reader.u8() == 1
        let nameLength = Int(try reader.u8())
        let materialized: String?
        if nameLength == 0 {
            materialized = nil
        } else {
            guard nameLength <= WorkflowRemoteLimits.maximumIdentifierBytes else {
                throw WorkflowRemoteError.malformed
            }
            let bytes = try reader.bytes(count: nameLength)
            guard !bytes.contains(0) else { throw WorkflowRemoteError.malformed }
            materialized = String(decoding: bytes, as: UTF8.self)
        }
        let fileCount = Int(try reader.u8())
        guard fileCount <= WorkflowRemoteLimits.maximumResultFiles else {
            throw WorkflowRemoteError.malformed
        }
        var files: [WorkflowRemoteFileDescriptor] = []
        for _ in 0..<fileCount {
            let name = try reader.string16(maximum: Int(UInt16.max))
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\") else {
                throw WorkflowRemoteError.malformed
            }
            let byteCount = try reader.u64()
            guard let kind = TransferEntryKind(rawValue: try reader.u8()) else {
                throw WorkflowRemoteError.malformed
            }
            let available = try reader.u8() == 1
            files.append(
                WorkflowRemoteFileDescriptor(
                    name: name,
                    byteCount: byteCount,
                    kind: kind,
                    availableLocally: available
                )
            )
        }
        let typeCode = try reader.u8()
        let contentType: WorkflowContentType?
        if typeCode == 0 {
            contentType = nil
        } else if let value = WorkflowContentType.allCases.first(where: { $0.canonicalCode == typeCode }) {
            contentType = value
        } else {
            throw WorkflowRemoteError.malformed
        }
        let inputBytes = Int(try reader.u32())
        return WorkflowRemoteResult(
            runID: runID,
            outcome: outcome,
            text: text,
            textByteCount: textByteCount,
            textDigest: digest,
            truncated: truncated,
            materializedFileName: materialized,
            files: files,
            inputContentType: contentType,
            inputByteCount: inputBytes
        )
    }

    private static func digestBytes(_ value: String) -> [UInt8]? {
        guard value.utf8.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var index = value.startIndex
        for _ in 0..<32 {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// Bounded reader. Every accessor validates remaining bytes first.
    struct Reader {
        private let data: [UInt8]
        private var offset = 0

        init(_ data: Data) { self.data = Array(data) }

        var isAtEnd: Bool { offset == data.count }

        mutating func u8() throws -> UInt8 {
            guard offset < data.count else { throw WorkflowRemoteError.malformed }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func u16() throws -> UInt16 {
            let value = try bytes(count: 2)
            return UInt16(value[0]) | UInt16(value[1]) << 8
        }

        mutating func u32() throws -> UInt32 {
            let value = try bytes(count: 4)
            return (0..<4).reduce(0) { $0 | UInt32(value[$1]) << UInt32($1 * 8) }
        }

        mutating func u64() throws -> UInt64 {
            let value = try bytes(count: 8)
            return (0..<8).reduce(0) { $0 | UInt64(value[$1]) << UInt64($1 * 8) }
        }

        mutating func uuid() throws -> UUID {
            let value = try bytes(count: 16)
            return UUID(
                uuid: (
                    value[0], value[1], value[2], value[3],
                    value[4], value[5], value[6], value[7],
                    value[8], value[9], value[10], value[11],
                    value[12], value[13], value[14], value[15]
                )
            )
        }

        mutating func string8(maximum: Int) throws -> String {
            let count = Int(try u8())
            guard count <= maximum else { throw WorkflowRemoteError.tooLarge }
            let value = try bytes(count: count)
            guard !value.contains(0) else { throw WorkflowRemoteError.malformed }
            return String(decoding: value, as: UTF8.self)
        }

        mutating func string16(maximum: Int) throws -> String {
            let count = Int(try u16())
            guard count <= maximum else { throw WorkflowRemoteError.tooLarge }
            let value = try bytes(count: count)
            guard !value.contains(0) else { throw WorkflowRemoteError.malformed }
            return String(decoding: value, as: UTF8.self)
        }

        mutating func bytes(count: Int) throws -> [UInt8] {
            guard count >= 0, offset + count <= data.count else {
                throw WorkflowRemoteError.malformed
            }
            defer { offset += count }
            return Array(data[offset..<(offset + count)])
        }
    }
}

private extension UUID {
    var bytes: Data {
        var value = uuid
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}

private extension UInt16 {
    var littleEndianBytes: Data { Data([UInt8(truncatingIfNeeded: self), UInt8(truncatingIfNeeded: self >> 8)]) }
}

private extension UInt32 {
    var littleEndianBytes: Data { (0..<4).reduce(into: Data()) { $0.append(UInt8(truncatingIfNeeded: self >> ($1 * 8))) } }
}

private extension UInt64 {
    var littleEndianBytes: Data { (0..<8).reduce(into: Data()) { $0.append(UInt8(truncatingIfNeeded: self >> ($1 * 8))) } }
}
