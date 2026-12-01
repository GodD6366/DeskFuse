import Foundation

/// HID++ report IDs are also the first byte of the HID report.
///
/// Logitech's public HID++ 2.0 documentation defines short reports as seven
/// bytes and long reports as twenty bytes, including the report ID.
public enum HIDPPReportID: UInt8, CaseIterable, Sendable {
    case short = 0x10
    case long = 0x11

    public var byteCount: Int {
        switch self {
        case .short: 7
        case .long: 20
        }
    }

    public var parameterCapacity: Int {
        byteCount - 4
    }
}

/// The low nibble of the function byte.
///
/// Request software IDs are 0x01...0x0f. Zero is reserved for HID++ 2.0
/// feature notifications, so it is representable in a received report but is
/// rejected by `HIDPPTransactionChannel`.
public struct HIDPPSoftwareID: Sendable, Hashable {
    public let rawValue: UInt8

    public init?(rawValue: UInt8) {
        guard rawValue <= 0x0f else { return nil }
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt8) throws {
        guard (0x01...0x0f).contains(rawValue) else {
            throw HIDPPProtocolError.invalidSoftwareID(rawValue)
        }
        self.rawValue = rawValue
    }

    private init(known rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Chosen to avoid the values documented by Solaar as used by other
    /// clients (OpenRGB, LGSTrayEx, G HUB, and Logitech firmware).
    public static let deskFuse = Self(known: 0x0b)

    public var isNotification: Bool {
        rawValue == 0
    }
}

/// The one-byte HID++ device index. 0xff addresses the receiver itself or a
/// corded endpoint; receiver slots use 1...6; direct Bluetooth devices may
/// answer on 0xff or 0x00.
public struct HIDPPDeviceIndex: Sendable, Hashable {
    public let rawValue: UInt8

    public init(_ rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let direct = Self(0x00)
    public static let receiver = Self(0xff)

    public static func receiverSlot(_ slot: UInt8) -> Self? {
        guard (1...6).contains(slot) else { return nil }
        return Self(slot)
    }

    /// An address is chosen explicitly by the discovery/probe owner. Never
    /// alias a receiver address to a different device while matching a reply.
    public func matchesResponse(_ other: Self) -> Bool {
        self == other
    }
}

public struct HIDPPFeatureIndex: Sendable, Hashable {
    public let rawValue: UInt8

    public init(_ rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let root = Self(0x00)
}

/// HID++ 1.0 register-access sub IDs. This phase exposes reads only; setter
/// sub IDs deliberately have no public constants.
public struct HIDPPRegisterSubID: RawRepresentable, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let getShort = Self(rawValue: 0x81)
    public static let getLong = Self(rawValue: 0x83)

    public var isRead: Bool {
        self == .getShort || self == .getLong
    }
}

public struct HIDPPFunction: Sendable, Hashable {
    public let rawValue: UInt8

    public init(_ rawValue: UInt8) throws {
        guard rawValue <= 0x0f else {
            throw HIDPPProtocolError.invalidFunction(rawValue)
        }
        self.rawValue = rawValue
    }

    private init(known rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let getFeature = Self(known: 0x00)
    public static let getProtocolVersion = Self(known: 0x01)
}

/// The addressable part of a HID++ packet header. The function and software ID
/// share one byte, so matching compares `functionByte`, not the two fields
/// independently.
public struct HIDPPHeader: Sendable, Hashable {
    public let deviceIndex: HIDPPDeviceIndex
    public let featureIndex: HIDPPFeatureIndex
    public let function: HIDPPFunction
    public let softwareID: HIDPPSoftwareID

    public init(
        deviceIndex: HIDPPDeviceIndex,
        featureIndex: HIDPPFeatureIndex,
        function: HIDPPFunction,
        softwareID: HIDPPSoftwareID
    ) {
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        self.function = function
        self.softwareID = softwareID
    }

    public var functionByte: UInt8 {
        (function.rawValue << 4) | softwareID.rawValue
    }

    public func matches(_ other: Self) -> Bool {
        deviceIndex == other.deviceIndex
            && featureIndex == other.featureIndex
            && functionByte == other.functionByte
    }

    public func matchesResponse(_ other: Self) -> Bool {
        deviceIndex.matchesResponse(other.deviceIndex)
            && featureIndex == other.featureIndex
            && functionByte == other.functionByte
    }
}

public struct HIDPPReport: Sendable, Hashable {
    public let reportID: HIDPPReportID
    public let header: HIDPPHeader
    public let parameters: [UInt8]

    public init(
        reportID: HIDPPReportID,
        header: HIDPPHeader,
        parameters: [UInt8]
    ) throws {
        guard parameters.count <= reportID.parameterCapacity else {
            throw HIDPPProtocolError.parameterOverflow(
                capacity: reportID.parameterCapacity,
                actual: parameters.count
            )
        }
        self.reportID = reportID
        self.header = header
        self.parameters = parameters
    }

    /// Parses a complete HID report, including its report ID byte.
    public init(bytes: [UInt8]) throws {
        guard let first = bytes.first, let reportID = HIDPPReportID(rawValue: first) else {
            throw HIDPPProtocolError.unsupportedReportID(bytes.first ?? 0)
        }
        guard bytes.count == reportID.byteCount else {
            throw HIDPPProtocolError.invalidReportLength(
                expected: reportID.byteCount,
                actual: bytes.count
            )
        }
        try self.init(body: bytes.dropFirst(), reportID: reportID)
    }

    /// Parses the body after the report ID, or accepts a complete report when
    /// the endpoint callback includes the report ID in `bytes`.
    public init(body bodyBytes: ArraySlice<UInt8>, reportID: HIDPPReportID) throws {
        let payload: ArraySlice<UInt8>
        if bodyBytes.count == reportID.byteCount, bodyBytes.first == reportID.rawValue {
            payload = bodyBytes.dropFirst()
        } else if bodyBytes.count == reportID.byteCount - 1 {
            payload = bodyBytes
        } else {
            throw HIDPPProtocolError.invalidReportLength(
                expected: reportID.byteCount - 1,
                actual: bodyBytes.count
            )
        }
        try self.init(payload: Array(payload), reportID: reportID)
    }

    /// Parses an unpadded payload: device index, feature index, function/software
    /// byte, then zero or more parameters.
    public init(payload: [UInt8], reportID: HIDPPReportID) throws {
        guard payload.count >= 3 else {
            throw HIDPPProtocolError.invalidReportLength(
                expected: 3,
                actual: payload.count
            )
        }
        guard payload.count - 3 <= reportID.parameterCapacity else {
            throw HIDPPProtocolError.parameterOverflow(
                capacity: reportID.parameterCapacity,
                actual: payload.count - 3
            )
        }
        let functionByte = payload[2]
        let function = try HIDPPFunction(functionByte >> 4)
        let softwareValue = functionByte & 0x0f
        guard let softwareID = HIDPPSoftwareID(rawValue: softwareValue) else {
            throw HIDPPProtocolError.invalidSoftwareID(softwareValue)
        }
        self.reportID = reportID
        self.header = HIDPPHeader(
            deviceIndex: HIDPPDeviceIndex(payload[0]),
            featureIndex: HIDPPFeatureIndex(payload[1]),
            function: function,
            softwareID: softwareID
        )
        self.parameters = Array(payload.dropFirst(3))
    }

    public func encoded() -> [UInt8] {
        var bytes = [
            reportID.rawValue,
            header.deviceIndex.rawValue,
            header.featureIndex.rawValue,
            header.functionByte,
        ]
        bytes.append(contentsOf: parameters)
        bytes.append(contentsOf: repeatElement(0, count: reportID.byteCount - bytes.count))
        return bytes
    }

    public var isNotification: Bool {
        header.softwareID.isNotification
    }
}

public enum HIDPPDeviceErrorCode: UInt8, Sendable {
    case unknown = 0x01
    case invalidArgument = 0x02
    case outOfRange = 0x03
    case hardwareError = 0x04
    case logitechError = 0x05
    case invalidFeatureIndex = 0x06
    case invalidFunction = 0x07
    case busy = 0x08
    case unsupported = 0x09
}

/// A HID++ error response. 0xff is the HID++ 2.0 feature-call error feature
/// index; 0x8f is the HID++ 1.0 error response feature index.
public struct HIDPPDeviceError: Error, Sendable, Equatable {
    public let code: UInt8
    public let isLegacy: Bool

    public init(code: UInt8, isLegacy: Bool) {
        self.code = code
        self.isLegacy = isLegacy
    }

    public var knownCode: HIDPPDeviceErrorCode? {
        HIDPPDeviceErrorCode(rawValue: code)
    }
}

public extension HIDPPReport {
    /// Returns the device error carried by this report when it is an error
    /// response for `request`.
    func deviceError(matching request: HIDPPHeader) -> HIDPPDeviceError? {
        guard header.deviceIndex.matchesResponse(request.deviceIndex),
              header.functionByte == request.featureIndex.rawValue,
              parameters.count >= 2,
              parameters[0] == request.functionByte
        else { return nil }

        let feature = header.featureIndex.rawValue
        let isLegacy: Bool
        switch feature {
        case 0xff: isLegacy = false
        case 0x8f: isLegacy = true
        default: return nil
        }
        return HIDPPDeviceError(code: parameters[1], isLegacy: isLegacy)
    }
}

public enum HIDPPProtocolError: Error, Sendable, Equatable {
    case unsupportedReportID(UInt8)
    case invalidReportLength(expected: Int, actual: Int)
    case parameterOverflow(capacity: Int, actual: Int)
    case invalidFunction(UInt8)
    case invalidSoftwareID(UInt8)
    case malformedRootResponse
    case malformedProtocolVersionResponse
    case capabilityIDMismatch(expected: HIDPPFeatureID, actual: HIDPPFeatureID)
    case unsupportedRegisterOperation(UInt8)
    case descriptorTooLarge(Int)
    case malformedDescriptor(offset: Int)
    case numericOverflow
}

/// A bounded view of the HID report descriptor. HID++ endpoints expose report
/// 0x11 in both directions with at least 19 data bytes; 0x10 is recorded when
/// present but is not required to identify a HID++ endpoint.
public struct HIDPPReportLayout: Sendable, Equatable {
    public let inputBitsByReportID: [UInt8: UInt64]
    public let outputBitsByReportID: [UInt8: UInt64]

    public static let maximumDescriptorBytes = 64 * 1024
    public static let maximumItemCount = 4_096
    public static let maximumBitsPerReport = 1 << 20

    public init(
        inputBitsByReportID: [UInt8: UInt64],
        outputBitsByReportID: [UInt8: UInt64]
    ) {
        self.inputBitsByReportID = inputBitsByReportID
        self.outputBitsByReportID = outputBitsByReportID
    }

    public var supportsShortReports: Bool {
        (inputBitsByReportID[HIDPPReportID.short.rawValue] ?? 0) >= 6 * 8
            && (outputBitsByReportID[HIDPPReportID.short.rawValue] ?? 0) >= 6 * 8
    }

    public var supportsLongReports: Bool {
        (inputBitsByReportID[HIDPPReportID.long.rawValue] ?? 0) >= 19 * 8
            && (outputBitsByReportID[HIDPPReportID.long.rawValue] ?? 0) >= 19 * 8
    }

    public var isHIDPPEndpoint: Bool {
        supportsLongReports
    }

    public static func parse(_ descriptor: [UInt8]) throws -> Self {
        guard descriptor.count <= maximumDescriptorBytes else {
            throw HIDPPProtocolError.descriptorTooLarge(descriptor.count)
        }

        var input: [UInt8: UInt64] = [:]
        var output: [UInt8: UInt64] = [:]
        var reportID: UInt64 = 0
        var reportSize: UInt64 = 0
        var reportCount: UInt64 = 0
        var globals: [(UInt64, UInt64, UInt64)] = []

        var index = 0
        var items = 0
        while index < descriptor.count {
            items += 1
            guard items <= maximumItemCount else {
                throw HIDPPProtocolError.descriptorTooLarge(descriptor.count)
            }

            let prefix = descriptor[index]
            index += 1

            if prefix == 0xfe {
                guard index + 2 <= descriptor.count else {
                    throw HIDPPProtocolError.malformedDescriptor(offset: index - 1)
                }
                let length = Int(descriptor[index])
                index += 2
                guard index + length <= descriptor.count else {
                    throw HIDPPProtocolError.malformedDescriptor(offset: index)
                }
                index += length
                continue
            }

            let sizeCode = Int(prefix & 0x03)
            let length = [0, 1, 2, 4][sizeCode]
            guard index + length <= descriptor.count else {
                throw HIDPPProtocolError.malformedDescriptor(offset: index - 1)
            }

            var value: UInt64 = 0
            for offset in 0..<length {
                value |= UInt64(descriptor[index + offset]) << UInt64(8 * offset)
            }
            index += length

            let type = (prefix >> 2) & 0x03
            let tag = prefix >> 4
            switch (type, tag) {
            case (1, 0x7): // Report Size
                reportSize = value
            case (1, 0x8): // Report ID
                guard value <= 0xff else {
                    throw HIDPPProtocolError.malformedDescriptor(offset: index - length - 1)
                }
                reportID = value
            case (1, 0x9): // Report Count
                reportCount = value
            case (1, 0xa): // Push
                guard globals.count < maximumItemCount else {
                    throw HIDPPProtocolError.numericOverflow
                }
                globals.append((reportID, reportSize, reportCount))
            case (1, 0xb): // Pop
                guard let saved = globals.popLast() else {
                    throw HIDPPProtocolError.malformedDescriptor(offset: index - length - 1)
                }
                reportID = saved.0
                reportSize = saved.1
                reportCount = saved.2
            case (0, 0x8): // Input
                try add(
                    bits: reportSize,
                    count: reportCount,
                    reportID: reportID,
                    to: &input
                )
            case (0, 0x9): // Output
                try add(
                    bits: reportSize,
                    count: reportCount,
                    reportID: reportID,
                    to: &output
                )
            default:
                break
            }
        }
        return Self(inputBitsByReportID: input, outputBitsByReportID: output)
    }

    private static func add(
        bits: UInt64,
        count: UInt64,
        reportID: UInt64,
        to reports: inout [UInt8: UInt64]
    ) throws {
        guard reportID <= 0xff else {
            throw HIDPPProtocolError.numericOverflow
        }
        let (product, overflow) = bits.multipliedReportingOverflow(by: count)
        guard !overflow else { throw HIDPPProtocolError.numericOverflow }
        let (sum, overflowed) = (reports[UInt8(reportID)] ?? 0).addingReportingOverflow(product)
        guard !overflowed, sum <= maximumBitsPerReport else {
            throw HIDPPProtocolError.numericOverflow
        }
        reports[UInt8(reportID)] = sum
    }
}
