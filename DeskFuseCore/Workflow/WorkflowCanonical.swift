import CryptoKit
import Foundation

enum WorkflowUTF8Order {
    static func less(_ left: String, _ right: String) -> Bool {
        left.utf8.lexicographicallyPrecedes(right.utf8)
    }
}

/// Canonical bytes are deliberately independent of Swift's randomized hashing
/// and JSON dictionary ordering. They are used for equality checks, conflict
/// backup IDs and sync digests, not as a frozen cross-stack wire format.
enum WorkflowCanonical {
    struct Writer {
        private(set) var data = Data()

        mutating func u8(_ value: UInt8) {
            data.append(value)
        }

        mutating func u32(_ value: UInt32) {
            var value = value.bigEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }

        mutating func u64(_ value: UInt64) {
            var value = value.bigEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }

        mutating func string(_ value: String) {
            u32(UInt32(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }

        mutating func bytes(_ value: Data) {
            u32(UInt32(value.count))
            data.append(value)
        }

        mutating func optionalU64(_ value: UInt64?) {
            guard let value else {
                u8(0)
                return
            }
            u8(1)
            u64(value)
        }

        mutating func optionalU32(_ value: UInt32?) {
            guard let value else {
                u8(0)
                return
            }
            u8(1)
            u32(value)
        }
    }

    static func definitionBytes(_ definition: WorkflowDefinition) -> Data {
        var writer = Writer()
        writer.string("deskfuse-workflow-definition-v1")
        writer.u32(definition.version)
        writer.string(definition.id)
        writer.string(definition.name)
        writer.u8(definition.enabled ? 1 : 0)
        writer.u8(definition.inputType.canonicalCode)
        writer.u32(UInt32(definition.steps.count))
        for step in definition.steps {
            writer.u8(step.kind.canonicalCode)
            writer.u8(step.quality)
            writer.optionalU64(step.targetBytes)
            writer.optionalU32(step.maxEdge)
            writer.optionalU32(step.scalePercent)
            writer.u8(step.format.canonicalCode)
            writer.string(step.shortcutID)
            writer.string(step.shortcutName)
            writer.u8(step.outputShape.canonicalCode)
            writer.u8(step.shortcutOutput.canonicalCode)
            writer.string(step.find)
            writer.string(step.replacement)
            writer.string(step.prefix)
            writer.string(step.suffix)
        }
        return writer.data
    }

    static func encodedDefinition(_ definition: WorkflowDefinition?) -> Data {
        var writer = Writer()
        guard let definition else {
            writer.u8(0)
            return writer.data
        }
        writer.u8(1)
        writer.bytes(definitionBytes(definition))
        return writer.data
    }

    static func recordBytes(_ record: WorkflowRecord) -> Data {
        var writer = Writer()
        writer.string("deskfuse-workflow-record-v1")
        writer.string(record.key)
        writer.u64(record.revision.counter)
        writer.string(record.revision.author)
        writer.u32(UInt32(record.clock.counters.count))
        for author in record.clock.counters.keys.sorted(by: WorkflowUTF8Order.less) {
            writer.string(author)
            writer.u64(record.clock.counters[author] ?? 0)
        }
        writer.bytes(encodedDefinition(record.definition))
        return writer.data
    }

    static func recordsBytes(_ records: [String: WorkflowRecord]) -> Data {
        var writer = Writer()
        writer.string("deskfuse-workflow-records-v1")
        let keys = records.keys.sorted(by: WorkflowUTF8Order.less)
        writer.u32(UInt32(keys.count))
        for key in keys {
            guard let record = records[key] else { continue }
            writer.bytes(recordBytes(record))
        }
        return writer.data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func recordDigest(_ record: WorkflowRecord) -> String {
        sha256Hex(recordBytes(record))
    }

    static func recordsDigest(_ records: [String: WorkflowRecord]) -> String {
        sha256Hex(recordsBytes(records))
    }
}
