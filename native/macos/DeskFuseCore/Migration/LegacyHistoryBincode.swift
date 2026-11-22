import CSQLite
import Darwin
import Foundation

/// Read-only, random-access bytes.  A single snapshot can come from a v1 file
/// Blob, a SQLite BLOB value or a private temporary file.  No source path is
/// reopened after its descriptor has been verified.
protocol LegacyByteSource: AnyObject {
    var byteCount: Int { get }
    func read(offset: Int, length: Int) throws -> Data
}

final class LegacyDataByteSource: LegacyByteSource {
    let byteCount: Int
    private let data: Data

    init(_ data: Data) {
        self.data = data
        byteCount = data.count
    }

    func read(offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= byteCount, length <= byteCount - offset else {
            throw MigrationError.invalidArgument("Legacy byte range is outside its source")
        }
        return data.subdata(in: offset..<(offset + length))
    }
}

final class LegacyFileByteSource: LegacyByteSource {
    let byteCount: Int
    private let descriptor: Int32

    init(descriptor: Int32, byteCount: Int) {
        self.descriptor = descriptor
        self.byteCount = byteCount
    }

    deinit { close(descriptor) }

    func read(offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= byteCount, length <= byteCount - offset else {
            throw MigrationError.invalidArgument("Legacy file range is outside its source")
        }
        if length == 0 { return Data() }
        var data = Data(count: length)
        var received = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw MigrationError.invalidArgument("empty buffer") }
            while received < length {
                let count = pread(descriptor, base.advanced(by: received), length - received, off_t(offset + received))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw MigrationError.io(operation: "pread v1 blob", code: errno)
                }
                guard count > 0 else {
                    throw MigrationError.sourceChanged("v1 blob became shorter while reading")
                }
                received += count
            }
        }
        return data
    }
}

final class LegacySQLiteBlobByteSource: LegacyByteSource {
    let byteCount: Int
    private var blob: OpaquePointer?

    init(blob: OpaquePointer, byteCount: Int) {
        self.blob = blob
        self.byteCount = byteCount
    }

    deinit {
        if let blob { sqlite3_blob_close(blob) }
    }

    func read(offset: Int, length: Int) throws -> Data {
        guard let blob, offset >= 0, length >= 0, offset <= byteCount, length <= byteCount - offset else {
            throw MigrationError.invalidArgument("Legacy SQLite Blob range is outside its value")
        }
        if length == 0 { return Data() }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            sqlite3_blob_read(blob, raw.baseAddress, Int32(length), Int32(offset))
        }
        guard status == SQLITE_OK else {
            throw MigrationError.unsupportedConversion("v1 SQLite Blob cannot be read (status \(status))")
        }
        return data
    }
}

struct LegacySnapshotBytes {
    let source: LegacyByteSource
    let range: Range<Int>
    var byteCount: Int { range.count }
}

struct LegacySnapshotRepresentation {
    let type: String
    let bytes: LegacySnapshotBytes
}

struct LegacySnapshotItem {
    let representations: [LegacySnapshotRepresentation]
}

struct LegacySnapshot {
    let source: String
    let changeCount: Int64
    let text: LegacySnapshotBytes?
    let png: LegacySnapshotBytes?
    let fileURLs: [String]
    let items: [LegacySnapshotItem]
}

enum LegacySnapshotDecoder {
    static let maxStringBytes = 16 * 1024 * 1024
    static let maxTypeBytes = 4096
    static let maxItems = 512
    static let maxRepresentations = 512
    static let maxFileURLs = 4096
    static let maxArtifactBytes = 1_073_741_824

    static func decode(_ source: LegacyByteSource) throws -> LegacySnapshot {
        let reader = LegacyBincodeReader(source: source)
        let sourceName = try reader.string(maximum: maxStringBytes)
        let changeCount = try reader.zigzag()
        let text = try reader.optional { reader in
            LegacySnapshotBytes(source: source, range: try reader.range(maximum: maxArtifactBytes))
        }
        let png = try reader.optional { reader in
            LegacySnapshotBytes(source: source, range: try reader.range(maximum: maxArtifactBytes))
        }
        let fileURLCount = try reader.count(maximum: maxFileURLs, minimumBytesPerElement: 1)
        var fileURLs: [String] = []
        fileURLs.reserveCapacity(fileURLCount)
        for _ in 0..<fileURLCount {
            fileURLs.append(try reader.string(maximum: 4096))
        }
        let itemCount = try reader.count(maximum: maxItems, minimumBytesPerElement: 1)
        var items: [LegacySnapshotItem] = []
        items.reserveCapacity(itemCount)
        for _ in 0..<itemCount {
            let representationCount = try reader.count(maximum: maxRepresentations, minimumBytesPerElement: 1)
            var representations: [LegacySnapshotRepresentation] = []
            representations.reserveCapacity(representationCount)
            for _ in 0..<representationCount {
                let type = try reader.string(maximum: maxTypeBytes)
                let range = try reader.range(maximum: maxArtifactBytes)
                representations.append(LegacySnapshotRepresentation(
                    type: type,
                    bytes: LegacySnapshotBytes(source: source, range: range)
                ))
            }
            items.append(LegacySnapshotItem(representations: representations))
        }
        try reader.finish()
        return LegacySnapshot(
            source: sourceName, changeCount: changeCount, text: text, png: png,
            fileURLs: fileURLs, items: items
        )
    }
}

/// bincode 1.3 `DefaultOptions`: little-endian, varint lengths/integers, signed
/// integers zigzagged, trailing bytes rejected.  v1 snapshot payloads and blob
/// files both use this exact encoding.
final class LegacyBincodeReader {
    private let source: LegacyByteSource
    private(set) var offset = 0

    init(source: LegacyByteSource) {
        self.source = source
    }

    func finish() throws {
        guard offset == source.byteCount else {
            throw MigrationError.unsupportedConversion(
                "v1 snapshot has \(source.byteCount - offset) trailing bytes"
            )
        }
    }

    func byte() throws -> UInt8 {
        try require(1)
        let value = try source.read(offset: offset, length: 1)
        offset += 1
        return value[value.startIndex]
    }

    func varint() throws -> UInt64 {
        let first = try byte()
        switch first {
        case 0...250:
            return UInt64(first)
        case 251:
            return UInt64(try literalUInt16())
        case 252:
            return UInt64(try literalUInt32())
        case 253:
            return try literalUInt64()
        default:
            throw MigrationError.unsupportedConversion("v1 snapshot uses an unsupported bincode varint")
        }
    }

    func zigzag() throws -> Int64 {
        let value = try varint()
        return value % 2 == 0 ? Int64(value / 2) : ~Int64(value / 2)
    }

    func count(maximum: Int, minimumBytesPerElement: Int = 1) throws -> Int {
        let value = try varint()
        guard value <= UInt64(maximum),
              value <= UInt64(Int.max),
              minimumBytesPerElement == 0
                || value <= UInt64((source.byteCount - offset) / minimumBytesPerElement) else {
            throw MigrationError.unsupportedConversion("v1 snapshot count exceeds the accepted bound")
        }
        return Int(value)
    }

    func string(maximum: Int) throws -> String {
        let length = try count(maximum: maximum)
        let data = try read(length)
        guard let value = String(data: data, encoding: .utf8) else {
            throw MigrationError.unsupportedConversion("v1 snapshot string is not valid UTF-8")
        }
        return value
    }

    func optional<T>(_ parse: (LegacyBincodeReader) throws -> T) throws -> T? {
        switch try byte() {
        case 0:
            return nil
        case 1:
            return try parse(self)
        default:
            throw MigrationError.unsupportedConversion("v1 snapshot Option tag is invalid")
        }
    }

    func range(maximum: Int) throws -> Range<Int> {
        let length = try count(maximum: maximum)
        guard length <= source.byteCount - offset else {
            throw MigrationError.unsupportedConversion("v1 snapshot byte range exceeds its source")
        }
        let start = offset
        offset += length
        return start..<(start + length)
    }

    func read(_ length: Int) throws -> Data {
        guard length <= source.byteCount - offset else {
            throw MigrationError.unsupportedConversion("v1 snapshot string exceeds its source")
        }
        let value = try source.read(offset: offset, length: length)
        offset += length
        return value
    }

    private func require(_ length: Int) throws {
        guard length <= source.byteCount - offset else {
            throw MigrationError.unsupportedConversion("v1 snapshot ended unexpectedly")
        }
    }

    private func literalUInt16() throws -> UInt16 {
        let data = try read(2)
        return UInt16(data[data.startIndex]) | (UInt16(data[data.startIndex + 1]) << 8)
    }

    private func literalUInt32() throws -> UInt32 {
        let data = try read(4)
        return data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    }

    private func literalUInt64() throws -> UInt64 {
        let data = try read(8)
        return data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    }
}
