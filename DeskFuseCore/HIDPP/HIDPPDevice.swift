import Foundation

/// HID++ 2.0 feature IDs used by the foundation. The numeric values are part of
/// Logitech's public feature registry; they are not feature indices. A feature
/// index must be obtained from IRoot.GetFeature before any call.
public struct HIDPPFeatureID: RawRepresentable, Sendable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public var wireBytes: [UInt8] {
        [UInt8(rawValue >> 8), UInt8(rawValue & 0xff)]
    }

    public static let root = Self(0x0000)
    public static let featureSet = Self(0x0001)
    public static let deviceInformation = Self(0x0003)
    public static let adjustableDPI = Self(0x2201)
    public static let smartShift = Self(0x2110)
    public static let hiResWheel = Self(0x2121)
    public static let reprogrammableControlsV4 = Self(0x1b04)
    public static let mouseButtonSpy = Self(0x8110)
}

public struct HIDPPFeatureInfo: Sendable, Equatable {
    public let id: HIDPPFeatureID
    public let index: HIDPPFeatureIndex
    public let type: UInt8
    public let version: UInt8

    public init(
        id: HIDPPFeatureID,
        index: HIDPPFeatureIndex,
        type: UInt8,
        version: UInt8
    ) {
        self.id = id
        self.index = index
        self.type = type
        self.version = version
    }

    /// IRoot.GetFeature reports obsolete as bit 7 and hidden as bit 6.
    public var isObsolete: Bool {
        type & 0x80 != 0
    }

    public var isHidden: Bool {
        type & 0x40 != 0
    }
}

public enum HIDPPFeatureLookupResult: Sendable, Equatable {
    case available(HIDPPFeatureInfo)
    case unsupported(HIDPPFeatureID)

    public var feature: HIDPPFeatureInfo? {
        guard case let .available(info) = self else { return nil }
        return info
    }

    public var isAvailable: Bool {
        feature != nil
    }
}

public struct HIDPPProtocolVersion: Sendable, Equatable {
    public let major: UInt8
    public let minor: UInt8
    public let pingData: UInt8?

    public init(major: UInt8, minor: UInt8, pingData: UInt8? = nil) {
        self.major = major
        self.minor = minor
        self.pingData = pingData
    }

    /// 0x02 is HID++ 2.0 on legacy devices; 0x04 is HID++ 2.0 on current
    /// devices. 0x8f identifies HID++ 1.0.
    public var isHIDPP2: Bool {
        major == 0x02 || major == 0x04
    }
}

/// IRoot is always feature index zero. Its GetFeature command translates a
/// feature ID into the device-local feature index.
public struct HIDPPRootFeature: Sendable {
    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex

    public init(channel: HIDPPTransactionChannel, deviceIndex: HIDPPDeviceIndex) {
        self.channel = channel
        self.deviceIndex = deviceIndex
    }

    public func lookup(_ id: HIDPPFeatureID) async throws -> HIDPPFeatureLookupResult {
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: .root,
            function: .getFeature,
            parameters: id.wireBytes
        )
        guard response.parameters.count >= 2 else {
            throw HIDPPProtocolError.malformedRootResponse
        }

        let index = HIDPPFeatureIndex(response.parameters[0])
        if index.rawValue == 0, id != .root {
            return .unsupported(id)
        }

        let version = response.parameters.count >= 3 ? response.parameters[2] : 0
        return .available(
            HIDPPFeatureInfo(
                id: id,
                index: index,
                type: response.parameters[1],
                version: version
            )
        )
    }

    public func protocolVersion(pingData: UInt8 = 0) async throws -> HIDPPProtocolVersion {
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: .root,
            function: .getProtocolVersion,
            parameters: [0, 0, pingData]
        )
        guard response.parameters.count >= 3, response.parameters[2] == pingData else {
            throw HIDPPProtocolError.malformedProtocolVersionResponse
        }
        return HIDPPProtocolVersion(
            major: response.parameters[0],
            minor: response.parameters[1],
            pingData: response.parameters.count >= 3 ? response.parameters[2] : nil
        )
    }
}

/// Evidence required before the Divert write gate may open. The fields describe
/// observed recovery coverage; they do not prove it by themselves. The current
/// phase creates no evidence and exposes no Divert write API.
public struct HIDPPRecoveryEvidence: Sendable, Equatable {
    public enum Scenario: String, Sendable, CaseIterable, Hashable {
        case normalExit
        case sigkill
        case receiverDisconnect
        case systemSleep
        case officialDriverConflict
    }

    public let reference: String
    public let scenarios: Set<Scenario>

    public init?(reference: String, scenarios: Set<Scenario>) {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              scenarios.isSuperset(of: Set(Scenario.allCases))
        else { return nil }
        self.reference = trimmed
        self.scenarios = scenarios
    }
}

public struct HIDPPDivertWriteGate: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case missingRecoveryEvidence
    }

    public enum State: Sendable, Equatable {
        case closed(Reason)
        case open(HIDPPRecoveryEvidence)
        /// Opened by an explicit user-facing hardware remap. The caller still
        /// persists a recovery manifest before the first write, and restore is
        /// read back before the session is reported as recovered.
        case openForUserRemap(reason: String)
        /// Explicit development-only entry. This is not recovery evidence and
        /// must never be constructed by production code.
        case openForDevelopment(reason: String)
    }

    public let state: State

    public static let closed = Self(state: .closed(.missingRecoveryEvidence))

    public init(evidence: HIDPPRecoveryEvidence?) {
        state = evidence.map(State.open) ?? .closed(.missingRecoveryEvidence)
    }

    /// Opens the gate for an explicit user-facing remap. The reason is not
    /// evidence; it keeps the trigger visible in receipts and diagnostics.
    public static func userRemap(reason: String) throws -> Self {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HIDPPGateError.emptyDevelopmentReason }
        return Self(state: .openForUserRemap(reason: trimmed))
    }

    /// Opens the gate for an explicit development acceptance run. The reason is
    /// required so a caller cannot silently pass `true`; this still does not
    /// prove recovery and is never production evidence.
    public static func development(reason: String) throws -> Self {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HIDPPGateError.emptyDevelopmentReason }
        return Self(state: .openForDevelopment(reason: trimmed))
    }

    private init(state: State) {
        self.state = state
    }

    public var allowsWrites: Bool {
        switch state {
        case .closed:
            return false
        case .open, .openForUserRemap, .openForDevelopment:
            return true
        }
    }

    public var isDevelopmentOnly: Bool {
        guard case .openForDevelopment = state else { return false }
        return true
    }

    public var isUserRemap: Bool {
        guard case .openForUserRemap = state else { return false }
        return true
    }

    public var recoveryEvidence: HIDPPRecoveryEvidence? {
        guard case let .open(evidence) = state else { return nil }
        return evidence
    }

    public func requireOpen() throws {
        guard allowsWrites else {
            throw HIDPPGateError.divertWritesDisabled(.missingRecoveryEvidence)
        }
    }
}

public enum HIDPPGateError: Error, Sendable, Equatable {
    case divertWritesDisabled(HIDPPDivertWriteGate.Reason)
    case emptyDevelopmentReason
}

/// Capabilities discovered through IRoot.GetFeature. `nil` means the feature was
/// not found; a feature index of zero is never surfaced as an available
/// capability.
public struct HIDPPCapabilities: Sendable, Equatable {
    public let deviceInformation: HIDPPFeatureInfo?
    public let dpi: HIDPPFeatureInfo?
    public let smartShift: HIDPPFeatureInfo?
    public let hiResWheel: HIDPPFeatureInfo?
    public let reprogrammableControlsV4: HIDPPFeatureInfo?
    public let mouseButtonSpy: HIDPPFeatureInfo?
    public let divertWriteGate: HIDPPDivertWriteGate

    public init(
        deviceInformation: HIDPPFeatureInfo? = nil,
        dpi: HIDPPFeatureInfo? = nil,
        smartShift: HIDPPFeatureInfo? = nil,
        hiResWheel: HIDPPFeatureInfo? = nil,
        reprogrammableControlsV4: HIDPPFeatureInfo? = nil,
        mouseButtonSpy: HIDPPFeatureInfo? = nil,
        divertWriteGate: HIDPPDivertWriteGate = .closed
    ) throws {
        try Self.validate(deviceInformation, as: .deviceInformation)
        try Self.validate(dpi, as: .adjustableDPI)
        try Self.validate(smartShift, as: .smartShift)
        try Self.validate(hiResWheel, as: .hiResWheel)
        try Self.validate(reprogrammableControlsV4, as: .reprogrammableControlsV4)
        try Self.validate(mouseButtonSpy, as: .mouseButtonSpy)

        self.deviceInformation = deviceInformation
        self.dpi = dpi
        self.smartShift = smartShift
        self.hiResWheel = hiResWheel
        self.reprogrammableControlsV4 = reprogrammableControlsV4
        self.mouseButtonSpy = mouseButtonSpy
        self.divertWriteGate = divertWriteGate
    }

    public var dpiAvailable: Bool { dpi != nil }
    public var smartShiftAvailable: Bool { smartShift != nil }
    public var hiResWheelAvailable: Bool { hiResWheel != nil }
    public var reprogrammableControlsAvailable: Bool { reprogrammableControlsV4 != nil }
    public var mouseButtonSpyAvailable: Bool { mouseButtonSpy != nil }
    public var deviceInformationAvailable: Bool { deviceInformation != nil }

    private static func validate(
        _ feature: HIDPPFeatureInfo?,
        as expected: HIDPPFeatureID
    ) throws {
        guard let feature else { return }
        guard feature.index.rawValue != 0 else {
            throw HIDPPProtocolError.malformedRootResponse
        }
        guard feature.id == expected else {
            throw HIDPPProtocolError.capabilityIDMismatch(
                expected: expected,
                actual: feature.id
            )
        }
    }
}

public struct HIDPPCapabilityDiscovery: Sendable {
    public let root: HIDPPRootFeature

    public init(root: HIDPPRootFeature) {
        self.root = root
    }

    public init(channel: HIDPPTransactionChannel, deviceIndex: HIDPPDeviceIndex) {
        self.init(root: HIDPPRootFeature(channel: channel, deviceIndex: deviceIndex))
    }

    /// Queries features sequentially on the single transaction channel. No
    /// DPI/SmartShift/HiRes write is attempted here.
    public func discover(divertWriteGate: HIDPPDivertWriteGate = .closed) async throws -> HIDPPCapabilities {
        let deviceInformation = try await available(.deviceInformation)
        let dpi = try await available(.adjustableDPI)
        let smartShift = try await available(.smartShift)
        let hiResWheel = try await available(.hiResWheel)
        let reprogrammable = try await available(.reprogrammableControlsV4)
        let mouseButtonSpy = try await available(.mouseButtonSpy)
        return try HIDPPCapabilities(
            deviceInformation: deviceInformation,
            dpi: dpi,
            smartShift: smartShift,
            hiResWheel: hiResWheel,
            reprogrammableControlsV4: reprogrammable,
            mouseButtonSpy: mouseButtonSpy,
            divertWriteGate: divertWriteGate
        )
    }

    private func available(_ id: HIDPPFeatureID) async throws -> HIDPPFeatureInfo? {
        switch try await root.lookup(id) {
        case let .available(info):
            return info
        case .unsupported:
            return nil
        }
    }
}

public struct HIDPPDeviceSession: Sendable {
    public let deviceIndex: HIDPPDeviceIndex
    public let channel: HIDPPTransactionChannel
    public let root: HIDPPRootFeature
    public let capabilities: HIDPPCapabilityDiscovery

    public init(deviceIndex: HIDPPDeviceIndex, channel: HIDPPTransactionChannel) {
        let root = HIDPPRootFeature(channel: channel, deviceIndex: deviceIndex)
        self.deviceIndex = deviceIndex
        self.channel = channel
        self.root = root
        self.capabilities = HIDPPCapabilityDiscovery(root: root)
    }

    public func protocolVersion() async throws -> HIDPPProtocolVersion {
        try await root.protocolVersion()
    }

    public func deviceName() async throws -> String? {
        guard let feature = try await root.lookup(HIDPPFeatureID(0x0005)).feature else { return nil }
        let length = try await channel.request(deviceIndex: deviceIndex, feature: feature.index,
                                               function: HIDPPFunction(0)).parameters.first ?? 0
        guard (1..<128).contains(length) else { return nil }
        var bytes: [UInt8] = []
        while bytes.count < Int(length) {
            let part = try await channel.request(deviceIndex: deviceIndex, feature: feature.index,
                                                 function: HIDPPFunction(1), parameters: [UInt8(bytes.count)]).parameters
            guard !part.isEmpty else { return nil }
            bytes += part.prefix(Int(length) - bytes.count)
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    public func discoverCapabilities(
        divertWriteGate: HIDPPDivertWriteGate = .closed
    ) async throws -> HIDPPCapabilities {
        try await capabilities.discover(divertWriteGate: divertWriteGate)
    }
}
