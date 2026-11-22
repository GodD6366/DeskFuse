import Foundation

/// Shared strict reader for v1 JSON documents.  Callers pass only bytes they
/// explicitly exported from the v1 store; a field this stage does not know is
/// either rejected or reported, never silently interpreted.
enum LegacyV1JSON {
    static let maximumBytes = 16 * 1024 * 1024

    static func parse(_ data: Data) throws -> Any {
        guard data.count <= maximumBytes else {
            throw MigrationError.unsupportedConversion("legacy JSON document exceeds 16 MiB")
        }
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MigrationError.unsupportedConversion(
                "legacy document is not valid JSON: \(error.localizedDescription)"
            )
        }
    }

    static func object(
        _ value: Any?,
        path: String,
        required: Set<String>,
        optional: Set<String> = [],
        allowUnknown: Bool = false
    ) throws -> [String: Any] {
        guard let value, !isNull(value), let dictionary = value as? [String: Any] else {
            throw MigrationError.unsupportedConversion("expected an object at \(path)")
        }
        let keys = Set(dictionary.keys)
        if !allowUnknown, let unexpected = keys.subtracting(required.union(optional)).sorted().first {
            throw MigrationError.unsupportedConversion("unexpected field \(unexpected) at \(path)")
        }
        if let missing = required.subtracting(keys).sorted().first {
            throw MigrationError.unsupportedConversion("missing field \(missing) at \(path)")
        }
        return dictionary
    }

    static func array(_ value: Any?, path: String) throws -> [Any] {
        guard let value, !isNull(value), let array = value as? [Any] else {
            throw MigrationError.unsupportedConversion("expected an array at \(path)")
        }
        return array
    }

    static func string(_ value: Any?, path: String) throws -> String {
        guard let value, let string = value as? String else {
            throw MigrationError.unsupportedConversion("expected a string at \(path)")
        }
        return string
    }

    static func bool(_ value: Any?, path: String) throws -> Bool {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw MigrationError.unsupportedConversion("expected a boolean at \(path)")
        }
        return number.boolValue
    }

    static func uint64(_ value: Any?, path: String, maximum: UInt64 = UInt64.max) throws -> UInt64 {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MigrationError.unsupportedConversion("expected an integer at \(path)")
        }
        guard let integer = UInt64(number.stringValue), integer <= maximum else {
            throw MigrationError.unsupportedConversion("integer out of range at \(path)")
        }
        return integer
    }

    static func optionalUInt64(_ value: Any?, path: String, maximum: UInt64 = UInt64.max) throws -> UInt64? {
        guard let value, !isNull(value) else { return nil }
        return try uint64(value, path: path, maximum: maximum)
    }

    static func double(_ value: Any?, path: String) throws -> Double {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MigrationError.unsupportedConversion("expected a number at \(path)")
        }
        let double = number.doubleValue
        guard double.isFinite else {
            throw MigrationError.unsupportedConversion("non-finite number at \(path)")
        }
        return double
    }

    static func enumeration<T: RawRepresentable>(
        _ value: Any?,
        path: String,
        as type: T.Type
    ) throws -> T where T.RawValue == String {
        let string = try string(value, path: path)
        guard let parsed = T(rawValue: string) else {
            throw MigrationError.unsupportedConversion("unknown value \(string) at \(path)")
        }
        return parsed
    }

    static func isNull(_ value: Any?) -> Bool {
        guard let value else { return true }
        return value is NSNull
    }

    static func encode(_ value: some Encodable, pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(value)
        } catch {
            throw MigrationError.unsupportedConversion(
                "could not encode the converted document: \(error.localizedDescription)"
            )
        }
    }
}

/// Per-field accounting that surfaces in the review document.  A reader can
/// tell which v1 field became which v2 field without opening the v2 models.
public struct LegacyFieldMapping: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case carried
        case carriedWithNote
        case unsupported
        case blocked
        case partial
    }

    public let source: String
    public let target: String?
    public let status: Status
    public let reason: String?

    public init(source: String, target: String?, status: Status, reason: String? = nil) {
        self.source = source
        self.target = target
        self.status = status
        self.reason = reason
    }
}

/// Data that was deliberately not converted.  The protected backup still holds
/// the raw v1 bytes; this record explains why the value has no v2 carrier.
public struct LegacyMigrationBlockedItem: Codable, Equatable, Sendable {
    public let source: String
    public let reason: String
    public let severity: MigrationConversionIssue.Severity

    public init(
        source: String,
        reason: String,
        severity: MigrationConversionIssue.Severity
    ) {
        self.source = source
        self.reason = reason
        self.severity = severity
    }
}
