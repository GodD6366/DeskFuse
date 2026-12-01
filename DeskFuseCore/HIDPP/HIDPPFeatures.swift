import Foundation

public enum HIDPPFeatureError: Error, Sendable, Equatable {
    case featureUnavailable(HIDPPFeatureID)
    case unsupportedVersion(
        feature: HIDPPFeatureID,
        supported: ClosedRange<UInt8>,
        actual: UInt8
    )
    case malformedResponse(HIDPPFeatureID)
    case sensorIndexOutOfRange(index: UInt8, sensorCount: UInt8)
    case dpiOutOfRange(UInt16)
    case dpiNotSupported(UInt16)
    case invalidDPIList
    case invalidSmartShiftValue(field: String, value: UInt8)
    case readbackMismatch(expected: String, actual: String)
    case malformedReceiverResponse
    case receiverSlotOutOfRange(UInt8)
    case hiResInvertUnsupported
    case hiResRatchetSwitchUnavailable
    case hiResSoftwareTargetRequiresRecoveryEvidence(HIDPPGateError)
}

// MARK: - Adjustable DPI (0x2201)

public struct HIDPPDPILevels: Sendable, Equatable {
    public struct Range: Sendable, Equatable {
        public let low: UInt16
        public let step: UInt16
        public let high: UInt16
    }

    private enum Storage: Sendable, Equatable {
        case list([UInt16])
        case range(Range)
    }

    private let storage: Storage

    public init(list values: [UInt16]) throws {
        guard !values.isEmpty,
              values.count <= 6,
              values.allSatisfy({ (1...0xdfff).contains($0) }),
              zip(values, values.dropFirst()).allSatisfy({ $0 < $1 })
        else {
            throw HIDPPFeatureError.invalidDPIList
        }
        storage = .list(values)
    }

    public init(rangeLow low: UInt16, step: UInt16, high: UInt16) throws {
        guard (1...0xdfff).contains(low),
              (1...0x1fff).contains(step),
              (low...0xdfff).contains(high),
              (high - low).isMultiple(of: step)
        else {
            throw HIDPPFeatureError.invalidDPIList
        }
        storage = .range(Range(low: low, step: step, high: high))
    }

    public var list: [UInt16]? {
        guard case let .list(values) = storage else { return nil }
        return values
    }

    public var range: Range? {
        guard case let .range(range) = storage else { return nil }
        return range
    }

    public func contains(_ dpi: UInt16) -> Bool {
        switch storage {
        case let .list(values):
            return values.contains(dpi)
        case let .range(range):
            guard dpi >= range.low, dpi <= range.high else { return false }
            return (dpi - range.low).isMultiple(of: range.step)
        }
    }
}

public struct HIDPPDPISetting: Sendable, Equatable {
    public let sensorIndex: UInt8
    public let dpi: UInt16
    /// Version 0 devices do not report a default DPI value.
    public let defaultDPI: UInt16?

    public init(sensorIndex: UInt8, dpi: UInt16, defaultDPI: UInt16?) throws {
        guard (1...0xdfff).contains(dpi) else {
            throw HIDPPFeatureError.dpiOutOfRange(dpi)
        }
        if let defaultDPI, !(1...0xdfff).contains(defaultDPI) {
            throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
        }
        self.sensorIndex = sensorIndex
        self.dpi = dpi
        self.defaultDPI = defaultDPI
    }
}

public struct HIDPPDPIWriteResult: Sendable, Equatable {
    public let requestedDPI: UInt16
    public let readback: HIDPPDPISetting

    public init(requestedDPI: UInt16, readback: HIDPPDPISetting) {
        self.requestedDPI = requestedDPI
        self.readback = readback
    }
}

public struct HIDPPAdjustableDPIFeature: Sendable {
    public static let supportedVersions: ClosedRange<UInt8> = 0...1

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let info = capabilities.dpi, info.id == .adjustableDPI else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public func sensorCount() async throws -> UInt8 {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(0)
        )
        guard let count = response.parameters.first, count > 0 else {
            throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
        }
        return count
    }

    public func levels(sensorIndex: UInt8) async throws -> HIDPPDPILevels {
        let count = try await sensorCount()
        return try await levels(sensorIndex: sensorIndex, sensorCount: count)
    }

    public func currentDPI(sensorIndex: UInt8) async throws -> HIDPPDPISetting {
        let count = try await sensorCount()
        return try await currentDPI(sensorIndex: sensorIndex, sensorCount: count)
    }

    /// Sets DPI only after checking the sensor index, the public 1...57343
    /// range, and the device-reported level list/range. It then performs a
    /// separate GetSensorDpi and rejects a mismatched readback.
    public func setDPI(sensorIndex: UInt8, dpi: UInt16, beforeWrite: @Sendable () async throws -> Void = {}) async throws -> HIDPPDPIWriteResult {
        let count = try await sensorCount()
        try Self.validateSensorIndex(sensorIndex, count: count)
        guard (1...0xdfff).contains(dpi) else {
            throw HIDPPFeatureError.dpiOutOfRange(dpi)
        }
        let supported = try await levels(sensorIndex: sensorIndex, sensorCount: count)
        guard supported.contains(dpi) else {
            throw HIDPPFeatureError.dpiNotSupported(dpi)
        }

        try Task.checkCancellation()
        try await beforeWrite()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(3),
            parameters: [
                sensorIndex,
                UInt8(dpi >> 8),
                UInt8(dpi & 0xff),
            ]
        )
        if info.version >= 1 {
            guard response.parameters.count >= 3,
                  response.parameters[0] == sensorIndex,
                  Self.uint16(response.parameters[1...2]) == dpi
            else {
                throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
            }
        }

        let readback = try await currentDPI(sensorIndex: sensorIndex, sensorCount: count)
        guard readback.dpi == dpi else {
            throw HIDPPFeatureError.readbackMismatch(
                expected: "\(dpi)",
                actual: "\(readback.dpi)"
            )
        }
        return HIDPPDPIWriteResult(requestedDPI: dpi, readback: readback)
    }

    private func levels(sensorIndex: UInt8, sensorCount: UInt8) async throws -> HIDPPDPILevels {
        try Self.validateSensorIndex(sensorIndex, count: sensorCount)
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(1),
            parameters: [sensorIndex]
        )
        guard response.parameters.count >= 2,
              response.parameters[0] == sensorIndex
        else {
            throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
        }

        let bytes = Array(response.parameters.dropFirst())
        var values: [UInt16] = []
        var index = 0
        while index + 1 < bytes.count, values.count < 6 {
            let value = Self.uint16(bytes[index...(index + 1)])
            if value == 0 { break }
            values.append(value)
            index += 2
        }
        guard !values.isEmpty else {
            throw HIDPPFeatureError.invalidDPIList
        }

        if values.count == 3,
           values[1] & 0xe000 == 0xe000
        {
            let step = values[1] & 0x1fff
            return try .init(rangeLow: values[0], step: step, high: values[2])
        }
        guard !values.contains(where: { $0 & 0xe000 == 0xe000 }) else {
            throw HIDPPFeatureError.invalidDPIList
        }
        return try .init(list: values)
    }

    private func currentDPI(sensorIndex: UInt8, sensorCount: UInt8) async throws -> HIDPPDPISetting {
        try Self.validateSensorIndex(sensorIndex, count: sensorCount)
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(2),
            parameters: [sensorIndex]
        )
        let minimumCount = info.version >= 1 ? 5 : 3
        guard response.parameters.count >= minimumCount,
              response.parameters[0] == sensorIndex
        else {
            throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
        }

        let dpi = Self.uint16(response.parameters[1...2])
        guard (1...0xdfff).contains(dpi) else {
            throw HIDPPFeatureError.malformedResponse(.adjustableDPI)
        }
        let defaultDPI = info.version >= 1
            ? Self.uint16(response.parameters[3...4])
            : nil
        return try HIDPPDPISetting(
            sensorIndex: sensorIndex,
            dpi: dpi,
            defaultDPI: defaultDPI
        )
    }

    private func validateVersion() throws {
        guard Self.supportedVersions.contains(info.version) else {
            throw HIDPPFeatureError.unsupportedVersion(
                feature: .adjustableDPI,
                supported: Self.supportedVersions,
                actual: info.version
            )
        }
    }

    private static func validateSensorIndex(_ index: UInt8, count: UInt8) throws {
        guard index < count else {
            throw HIDPPFeatureError.sensorIndexOutOfRange(index: index, sensorCount: count)
        }
    }

    private static func uint16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        UInt16(bytes[bytes.startIndex]) << 8
            | UInt16(bytes[bytes.startIndex + 1])
    }
}

// MARK: - SmartShift (0x2110)

public enum HIDPPWheelMode: UInt8, Sendable, CaseIterable, Equatable {
    case freeSpin = 1
    case ratchet = 2
}

public struct HIDPPSmartShiftConfiguration: Sendable, Equatable {
    public let wheelMode: HIDPPWheelMode
    public let autoDisengage: UInt8
    public let autoDisengageDefault: UInt8

    public init(
        wheelMode: HIDPPWheelMode,
        autoDisengage: UInt8,
        autoDisengageDefault: UInt8
    ) throws {
        guard (1...0xff).contains(autoDisengage) else {
            throw HIDPPFeatureError.invalidSmartShiftValue(
                field: "autoDisengage",
                value: autoDisengage
            )
        }
        guard (1...0xff).contains(autoDisengageDefault) else {
            throw HIDPPFeatureError.invalidSmartShiftValue(
                field: "autoDisengageDefault",
                value: autoDisengageDefault
            )
        }
        self.wheelMode = wheelMode
        self.autoDisengage = autoDisengage
        self.autoDisengageDefault = autoDisengageDefault
    }
}

/// A nonempty SmartShift change. A nil field is encoded as 0x00 ("do not
/// change") and is not exposed as a value callers can set accidentally.
public struct HIDPPSmartShiftPatch: Sendable, Equatable {
    public let wheelMode: HIDPPWheelMode?
    public let autoDisengage: UInt8?
    public let autoDisengageDefault: UInt8?

    public init?(
        wheelMode: HIDPPWheelMode? = nil,
        autoDisengage: UInt8? = nil,
        autoDisengageDefault: UInt8? = nil
    ) {
        if let autoDisengage, !(1...0xff).contains(autoDisengage) { return nil }
        if let autoDisengageDefault, !(1...0xff).contains(autoDisengageDefault) { return nil }
        guard wheelMode != nil || autoDisengage != nil || autoDisengageDefault != nil else {
            return nil
        }
        self.wheelMode = wheelMode
        self.autoDisengage = autoDisengage
        self.autoDisengageDefault = autoDisengageDefault
    }
}

public struct HIDPPSmartShiftWriteResult: Sendable, Equatable {
    public let requested: HIDPPSmartShiftPatch
    public let readback: HIDPPSmartShiftConfiguration

    public init(requested: HIDPPSmartShiftPatch, readback: HIDPPSmartShiftConfiguration) {
        self.requested = requested
        self.readback = readback
    }
}

public struct HIDPPSmartShiftFeature: Sendable {
    public static let supportedVersions: ClosedRange<UInt8> = 0...0

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let feature = capabilities.smartShift else { return nil }
        self.init(channel: channel, deviceIndex: deviceIndex, feature: feature)
    }

    public init?(channel: HIDPPTransactionChannel, deviceIndex: HIDPPDeviceIndex, feature: HIDPPFeatureInfo) {
        guard feature.id == .smartShift else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = feature
    }

    public func current() async throws -> HIDPPSmartShiftConfiguration {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(0)
        )
        return try Self.decode(response.parameters[...])
    }

    /// Sends only the requested fields, validates the firmware echo, then reads
    /// the complete SmartShift state back and compares the changed fields.
    public func set(_ patch: HIDPPSmartShiftPatch, beforeWrite: @Sendable () async throws -> Void = {}) async throws -> HIDPPSmartShiftWriteResult {
        try validateVersion()
        let encoded = [
            patch.wheelMode?.rawValue ?? 0,
            patch.autoDisengage ?? 0,
            patch.autoDisengageDefault ?? 0,
        ]
        try Task.checkCancellation()
        try await beforeWrite()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(1),
            parameters: encoded
        )
        let changedFields = [patch.wheelMode?.rawValue, patch.autoDisengage, patch.autoDisengageDefault]
        guard response.parameters.count >= changedFields.count,
              changedFields.enumerated().allSatisfy({ index, value in
                  value.map { $0 == response.parameters[index] } ?? true
              })
        else {
            throw HIDPPFeatureError.malformedResponse(.smartShift)
        }

        let readback = try await current()
        if let expected = patch.wheelMode, readback.wheelMode != expected {
            throw HIDPPFeatureError.readbackMismatch(
                expected: "wheelMode=\(expected.rawValue)",
                actual: "wheelMode=\(readback.wheelMode.rawValue)"
            )
        }
        if let expected = patch.autoDisengage, readback.autoDisengage != expected {
            throw HIDPPFeatureError.readbackMismatch(
                expected: "autoDisengage=\(expected)",
                actual: "autoDisengage=\(readback.autoDisengage)"
            )
        }
        if let expected = patch.autoDisengageDefault,
           readback.autoDisengageDefault != expected
        {
            throw HIDPPFeatureError.readbackMismatch(
                expected: "autoDisengageDefault=\(expected)",
                actual: "autoDisengageDefault=\(readback.autoDisengageDefault)"
            )
        }

        return HIDPPSmartShiftWriteResult(requested: patch, readback: readback)
    }

    private static func decode(_ parameters: ArraySlice<UInt8>) throws -> HIDPPSmartShiftConfiguration {
        guard parameters.count >= 3,
              let wheelMode = HIDPPWheelMode(rawValue: parameters[parameters.startIndex])
        else {
            throw HIDPPFeatureError.malformedResponse(.smartShift)
        }
        let autoDisengage = parameters[parameters.startIndex + 1]
        let autoDisengageDefault = parameters[parameters.startIndex + 2]
        guard (1...0xff).contains(autoDisengage),
              (1...0xff).contains(autoDisengageDefault)
        else {
            throw HIDPPFeatureError.malformedResponse(.smartShift)
        }
        return try HIDPPSmartShiftConfiguration(
            wheelMode: wheelMode,
            autoDisengage: autoDisengage,
            autoDisengageDefault: autoDisengageDefault
        )
    }

    private func validateVersion() throws {
        guard Self.supportedVersions.contains(info.version) else {
            throw HIDPPFeatureError.unsupportedVersion(
                feature: .smartShift,
                supported: Self.supportedVersions,
                actual: info.version
            )
        }
    }
}

// MARK: - HiRes Wheel (0x2121)

public struct HIDPPHiResWheelCapability: Sendable, Equatable {
    public let multiplier: UInt8
    public let hasSwitch: Bool
    public let hasInvert: Bool

    public init(multiplier: UInt8, hasSwitch: Bool, hasInvert: Bool) throws {
        guard multiplier > 0 else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }
        self.multiplier = multiplier
        self.hasSwitch = hasSwitch
        self.hasInvert = hasInvert
    }
}

public enum HIDPPHiResWheelTarget: UInt8, Sendable, Equatable {
    case hid = 0
    case software = 1
}

public enum HIDPPWheelResolution: UInt8, Sendable, Equatable {
    case low = 0
    case high = 1
}

public struct HIDPPHiResWheelMode: Sendable, Equatable {
    public let target: HIDPPHiResWheelTarget
    public let resolution: HIDPPWheelResolution
    public let isInverted: Bool

    public init(
        target: HIDPPHiResWheelTarget,
        resolution: HIDPPWheelResolution,
        isInverted: Bool
    ) {
        self.target = target
        self.resolution = resolution
        self.isInverted = isInverted
    }

    fileprivate var encoded: UInt8 {
        target.rawValue | (resolution.rawValue << 1) | (isInverted ? 0x04 : 0)
    }
}

public struct HIDPPHiResWheelWriteResult: Sendable, Equatable {
    public let requested: HIDPPHiResWheelMode
    public let readback: HIDPPHiResWheelMode

    public init(requested: HIDPPHiResWheelMode, readback: HIDPPHiResWheelMode) {
        self.requested = requested
        self.readback = readback
    }
}

public struct HIDPPHiResWheelFeature: Sendable {
    public static let supportedVersions: ClosedRange<UInt8> = 0...0

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let info = capabilities.hiResWheel, info.id == .hiResWheel else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public func capability() async throws -> HIDPPHiResWheelCapability {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(0)
        )
        guard response.parameters.count >= 2,
              response.parameters[1] & 0xf9 == 0
        else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }
        return try HIDPPHiResWheelCapability(
            multiplier: response.parameters[0],
            hasSwitch: response.parameters[1] & 0x02 != 0,
            hasInvert: response.parameters[1] & 0x04 != 0
        )
    }

    public func currentMode() async throws -> HIDPPHiResWheelMode {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(1)
        )
        return try Self.decodeMode(response.parameters[...])
    }

    /// The HID++ notification target redirects wheel motion away from HID.
    /// Until independent crash/SIGKILL recovery evidence exists, selecting it
    /// is gated by the same closed-by-default recovery gate as Divert.
    public func setMode(
        _ mode: HIDPPHiResWheelMode,
        recoveryGate: HIDPPDivertWriteGate = .closed,
        beforeWrite: @Sendable () async throws -> Void = {}
    ) async throws -> HIDPPHiResWheelWriteResult {
        try validateVersion()
        let capability = try await capability()
        guard !mode.isInverted || capability.hasInvert else {
            throw HIDPPFeatureError.hiResInvertUnsupported
        }
        if mode.target == .software {
            do {
                try recoveryGate.requireOpen()
            } catch {
                throw HIDPPFeatureError.hiResSoftwareTargetRequiresRecoveryEvidence(
                    .divertWritesDisabled(.missingRecoveryEvidence)
                )
            }
        }

        let expected = mode.encoded
        try Task.checkCancellation()
        try await beforeWrite()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(2),
            parameters: [expected]
        )
        guard response.parameters.count >= 1,
              response.parameters[0] == expected
        else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }

        let readback = try await currentMode()
        guard readback == mode else {
            throw HIDPPFeatureError.readbackMismatch(
                expected: "\(expected)",
                actual: "\(readback.encoded)"
            )
        }
        return HIDPPHiResWheelWriteResult(requested: mode, readback: readback)
    }

    public func ratchetSwitchState() async throws -> Bool {
        let capability = try await capability()
        guard capability.hasSwitch else {
            throw HIDPPFeatureError.hiResRatchetSwitchUnavailable
        }
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(3)
        )
        guard response.parameters.count >= 1,
              response.parameters[0] & 0xfe == 0
        else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }
        return response.parameters[0] & 0x01 != 0
    }

    private static func decodeMode(_ parameters: ArraySlice<UInt8>) throws -> HIDPPHiResWheelMode {
        guard parameters.count >= 1,
              parameters[parameters.startIndex] & 0xf8 == 0
        else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }
        let value = parameters[parameters.startIndex]
        guard let target = HIDPPHiResWheelTarget(rawValue: value & 0x01),
              let resolution = HIDPPWheelResolution(rawValue: (value >> 1) & 0x01)
        else {
            throw HIDPPFeatureError.malformedResponse(.hiResWheel)
        }
        return HIDPPHiResWheelMode(
            target: target,
            resolution: resolution,
            isInverted: value & 0x04 != 0
        )
    }

    private func validateVersion() throws {
        guard Self.supportedVersions.contains(info.version) else {
            throw HIDPPFeatureError.unsupportedVersion(
                feature: .hiResWheel,
                supported: Self.supportedVersions,
                actual: info.version
            )
        }
    }
}
