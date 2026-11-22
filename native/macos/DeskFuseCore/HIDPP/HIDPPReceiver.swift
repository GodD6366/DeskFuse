import Foundation

// MARK: - Device information (0x0003)

public enum HIDPPFirmwareKind: Sendable, Equatable {
    case mainApplication
    case bootloader
    case hardware
    case other(UInt8)

    init(rawValue: UInt8) {
        switch rawValue & 0x0f {
        case 0: self = .mainApplication
        case 1: self = .bootloader
        case 2: self = .hardware
        default: self = .other(rawValue)
        }
    }
}

public struct HIDPPFirmwareInfo: Sendable, Equatable {
    public let entityIndex: UInt8
    public let typeRawValue: UInt8
    public let kind: HIDPPFirmwareKind
    public let namePrefix: String?
    /// Packed BCD, as defined by the firmware-name field.
    public let firmwareNumber: UInt8
    /// Packed BCD revision.
    public let revision: UInt8
    /// Packed BCD build number.
    public let build: UInt16
    public let isActive: Bool
    public let transportProductID: UInt16
    public let extraVersion: [UInt8]

    public var firmwareNumberDecimal: UInt8? {
        Self.decodeBCD(firmwareNumber)
    }

    public var revisionDecimal: UInt8? {
        Self.decodeBCD(revision)
    }

    public var buildDecimal: UInt16? {
        Self.decodeBCD(build)
    }

    public var name: String? {
        guard kind == .mainApplication || kind == .bootloader,
              let namePrefix,
              let firmwareNumberDecimal
        else { return nil }
        return "\(namePrefix)\(firmwareNumberDecimal)"
    }

    public var displayVersion: String {
        var value = String(format: "%02X.%02X", firmwareNumber, revision)
        if build != 0 {
            value += String(format: ".B%04X", build)
        }
        return value
    }

    private static func decodeBCD(_ value: UInt8) -> UInt8? {
        let high = value >> 4
        let low = value & 0x0f
        guard high <= 9, low <= 9 else { return nil }
        return high * 10 + low
    }

    private static func decodeBCD(_ value: UInt16) -> UInt16? {
        let digits = [
            (value >> 12) & 0x0f,
            (value >> 8) & 0x0f,
            (value >> 4) & 0x0f,
            value & 0x0f,
        ]
        guard digits.allSatisfy({ $0 <= 9 }) else { return nil }
        return digits.reduce(0) { $0 * 10 + $1 }
    }
}

public struct HIDPPDeviceIdentity: Sendable, Equatable {
    public let entityCount: UInt8
    public let unitID: [UInt8]?
    public let transportFlags: UInt16?
    public let modelIDs: [UInt16]

    public init(
        entityCount: UInt8,
        unitID: [UInt8]?,
        transportFlags: UInt16?,
        modelIDs: [UInt16]
    ) {
        self.entityCount = entityCount
        self.unitID = unitID
        self.transportFlags = transportFlags
        self.modelIDs = modelIDs
    }
}

public struct HIDPPDeviceIdentification: Sendable, Equatable {
    public let identity: HIDPPDeviceIdentity
    public let firmware: [HIDPPFirmwareInfo]
    public let firmwareTruncated: Bool

    public init(
        identity: HIDPPDeviceIdentity,
        firmware: [HIDPPFirmwareInfo],
        firmwareTruncated: Bool
    ) {
        self.identity = identity
        self.firmware = firmware
        self.firmwareTruncated = firmwareTruncated
    }
}

public struct HIDPPDeviceInformationFeature: Sendable {
    public static let maximumFirmwareEntities = 8
    public static let supportedVersions: ClosedRange<UInt8> = 0...1

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let info = capabilities.deviceInformation else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public init(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        info: HIDPPFeatureInfo
    ) throws {
        guard info.id == .deviceInformation, info.index.rawValue != 0 else {
            throw HIDPPFeatureError.featureUnavailable(.deviceInformation)
        }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public func deviceInfo() async throws -> HIDPPDeviceIdentity {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(0)
        )
        guard let entityCount = response.parameters.first else {
            throw HIDPPFeatureError.malformedResponse(.deviceInformation)
        }
        guard info.version >= 1 else {
            return HIDPPDeviceIdentity(
                entityCount: entityCount,
                unitID: nil,
                transportFlags: nil,
                modelIDs: []
            )
        }
        guard response.parameters.count >= 13 else {
            throw HIDPPFeatureError.malformedResponse(.deviceInformation)
        }

        let unitID = Array(response.parameters[1...4])
        let transportFlags = Self.uint16(response.parameters[5...6])
        var modelIDs: [UInt16] = []
        for offset in stride(from: 7, through: 11, by: 2) {
            let modelID = Self.uint16(response.parameters[offset...(offset + 1)])
            if modelID != 0 {
                modelIDs.append(modelID)
            }
        }
        return HIDPPDeviceIdentity(
            entityCount: entityCount,
            unitID: unitID,
            transportFlags: transportFlags,
            modelIDs: modelIDs
        )
    }

    public func firmwareInfo(entityIndex: UInt8) async throws -> HIDPPFirmwareInfo {
        try validateVersion()
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(1),
            parameters: [entityIndex]
        )
        guard response.parameters.count >= 11 else {
            throw HIDPPFeatureError.malformedResponse(.deviceInformation)
        }

        let rawType = response.parameters[0]
        let kind = HIDPPFirmwareKind(rawValue: rawType)
        let namePrefix: String?
        switch kind {
        case .mainApplication, .bootloader:
            let prefixBytes = Array(response.parameters[1...3])
            if prefixBytes.allSatisfy({ $0 == 0 }) {
                namePrefix = nil
            } else {
                guard prefixBytes.allSatisfy({ (0x20...0x7e).contains($0) }),
                      let decoded = String(bytes: prefixBytes, encoding: .ascii)
                else {
                    throw HIDPPFeatureError.malformedResponse(.deviceInformation)
                }
                namePrefix = decoded
            }
        case .hardware, .other:
            namePrefix = nil
        }

        let extraVersion = response.parameters.count > 11
            ? Array(response.parameters[11...])
            : []
        return HIDPPFirmwareInfo(
            entityIndex: entityIndex,
            typeRawValue: rawType,
            kind: kind,
            namePrefix: namePrefix,
            firmwareNumber: response.parameters[4],
            revision: response.parameters[5],
            build: Self.uint16(response.parameters[6...7]),
            isActive: response.parameters[8] & 0x01 != 0,
            transportProductID: Self.uint16(response.parameters[9...10]),
            extraVersion: extraVersion
        )
    }

    public func identify() async throws -> HIDPPDeviceIdentification {
        let identity = try await deviceInfo()
        let count = min(
            Int(identity.entityCount),
            Self.maximumFirmwareEntities
        )
        var firmware: [HIDPPFirmwareInfo] = []
        firmware.reserveCapacity(count)
        for index in 0..<count {
            firmware.append(try await firmwareInfo(entityIndex: UInt8(index)))
        }
        return HIDPPDeviceIdentification(
            identity: identity,
            firmware: firmware,
            firmwareTruncated: Int(identity.entityCount) > count
        )
    }

    private func validateVersion() throws {
        guard Self.supportedVersions.contains(info.version) else {
            throw HIDPPFeatureError.unsupportedVersion(
                feature: .deviceInformation,
                supported: Self.supportedVersions,
                actual: info.version
            )
        }
    }

    private static func uint16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        UInt16(bytes[bytes.startIndex]) << 8
            | UInt16(bytes[bytes.startIndex + 1])
    }
}

// MARK: - Unifying receiver slots (HID++ 1.0 register 0xb5)

public struct HIDPPReceiverConnectionState: Sendable, Equatable {
    public let connectedDeviceCount: UInt8

    public init(connectedDeviceCount: UInt8) {
        self.connectedDeviceCount = connectedDeviceCount
    }
}

public enum HIDPPReceiverDeviceKind: Sendable, Equatable {
    case unknown
    case keyboard
    case mouse
    case numpad
    case presenter
    case trackball
    case touchpad
    case other(UInt8)

    init(rawValue: UInt8) {
        switch rawValue {
        case 0x00: self = .unknown
        case 0x01: self = .keyboard
        case 0x02: self = .mouse
        case 0x03: self = .numpad
        case 0x04: self = .presenter
        case 0x08: self = .trackball
        case 0x09: self = .touchpad
        default: self = .other(rawValue)
        }
    }
}

public struct HIDPPReceiverPairingInfo: Sendable, Equatable {
    public let slot: UInt8
    public let destinationID: UInt8
    public let reportIntervalMilliseconds: UInt8
    public let wirelessProductID: UInt16
    public let deviceKind: HIDPPReceiverDeviceKind

    public init(
        slot: UInt8,
        destinationID: UInt8,
        reportIntervalMilliseconds: UInt8,
        wirelessProductID: UInt16,
        deviceKind: HIDPPReceiverDeviceKind
    ) {
        self.slot = slot
        self.destinationID = destinationID
        self.reportIntervalMilliseconds = reportIntervalMilliseconds
        self.wirelessProductID = wirelessProductID
        self.deviceKind = deviceKind
    }
}

public struct HIDPPReceiverSlot: Sendable, Equatable {
    public let slot: UInt8
    public let pairing: HIDPPReceiverPairingInfo
    public let name: String?
    public let identification: HIDPPDeviceIdentification?
    public let nameError: String?
    public let identificationError: String?

    public var deviceIndex: HIDPPDeviceIndex? {
        HIDPPDeviceIndex.receiverSlot(slot)
    }
}

public struct HIDPPReceiverSnapshot: Sendable, Equatable {
    public let connection: HIDPPReceiverConnectionState
    public let slots: [HIDPPReceiverSlot]

    public init(connection: HIDPPReceiverConnectionState, slots: [HIDPPReceiverSlot]) {
        self.connection = connection
        self.slots = slots
    }
}

/// Read-only probing of the six Unifying receiver slots. The public HID++ 1.0
/// receiver excerpt defines register 0x02, pairing information at 0xb5
/// 0x20...0x25, and device names at 0xb5 0x40...0x45.
public struct HIDPPReceiverProbe: Sendable {
    public static let maximumSlots: UInt8 = 6

    public let channel: HIDPPTransactionChannel
    public let receiverIndex: HIDPPDeviceIndex

    public init(
        channel: HIDPPTransactionChannel,
        receiverIndex: HIDPPDeviceIndex = .receiver
    ) {
        self.channel = channel
        self.receiverIndex = receiverIndex
    }

    public func connectionState() async throws -> HIDPPReceiverConnectionState {
        let response = try await channel.requestRegister(
            deviceIndex: receiverIndex,
            subID: .getShort,
            address: 0x02
        )
        guard response.parameters.count >= 2,
              response.parameters[1] <= Self.maximumSlots
        else {
            throw HIDPPFeatureError.malformedReceiverResponse
        }
        return HIDPPReceiverConnectionState(
            connectedDeviceCount: response.parameters[1]
        )
    }

    public func pairingInfo(slot: UInt8) async throws -> HIDPPReceiverPairingInfo? {
        try validateSlot(slot)
        let subAddress = UInt8(0x20 + slot - 1)
        do {
            let response = try await channel.requestRegister(
                deviceIndex: receiverIndex,
                subID: .getLong,
                address: 0xb5,
                parameters: [subAddress]
            )
            guard response.parameters.count >= 8,
                  response.parameters[0] == subAddress
            else {
                throw HIDPPFeatureError.malformedReceiverResponse
            }
            let destinationID = response.parameters[1]
            let wirelessProductID = UInt16(response.parameters[3]) << 8
                | UInt16(response.parameters[4])
            guard destinationID != 0 || wirelessProductID != 0 else {
                return nil
            }
            return HIDPPReceiverPairingInfo(
                slot: slot,
                destinationID: destinationID,
                reportIntervalMilliseconds: response.parameters[2],
                wirelessProductID: wirelessProductID,
                deviceKind: HIDPPReceiverDeviceKind(
                    rawValue: response.parameters[7] & 0x0f
                )
            )
        } catch let HIDPPTransactionError.deviceError(error) {
            if error.isLegacy {
                if error.code == 0x02 || error.code == 0x08 { return nil }
            } else if error.code == 0x02 || error.code == 0x03 || error.code == 0x09 {
                return nil
            }
            throw HIDPPTransactionError.deviceError(error)
        }
    }

    public func deviceName(slot: UInt8) async throws -> String? {
        try validateSlot(slot)
        let subAddress = UInt8(0x40 + slot - 1)
        let response = try await channel.requestRegister(
            deviceIndex: receiverIndex,
            subID: .getLong,
            address: 0xb5,
            parameters: [subAddress]
        )
        guard response.parameters.count >= 2,
              response.parameters[0] == subAddress
        else {
            throw HIDPPFeatureError.malformedReceiverResponse
        }
        let length = Int(response.parameters[1])
        guard length <= 14,
              response.parameters.count >= 2 + length
        else {
            throw HIDPPFeatureError.malformedReceiverResponse
        }
        guard length > 0 else { return nil }
        let bytes = Array(response.parameters[2..<(2 + length)])
        guard let name = String(bytes: bytes, encoding: .utf8) else {
            throw HIDPPFeatureError.malformedReceiverResponse
        }
        return name
    }

    public func probe(includeDeviceIdentities: Bool = true) async throws -> HIDPPReceiverSnapshot {
        let connection = try await connectionState()
        var slots: [HIDPPReceiverSlot] = []

        for slot in 1...Self.maximumSlots {
            guard let pairing = try await pairingInfo(slot: slot) else { continue }

            var name: String?
            var nameError: String?
            do {
                name = try await deviceName(slot: slot)
            } catch {
                if Self.isFatal(error) { throw error }
                nameError = String(describing: error)
            }

            var identification: HIDPPDeviceIdentification?
            var identificationError: String?
            if includeDeviceIdentities {
                do {
                    identification = try await identify(slot: slot)
                } catch {
                    if Self.isFatal(error) { throw error }
                    identificationError = String(describing: error)
                }
            }

            slots.append(
                HIDPPReceiverSlot(
                    slot: slot,
                    pairing: pairing,
                    name: name,
                    identification: identification,
                    nameError: nameError,
                    identificationError: identificationError
                )
            )
        }
        return HIDPPReceiverSnapshot(connection: connection, slots: slots)
    }

    private func identify(slot: UInt8) async throws -> HIDPPDeviceIdentification? {
        guard let deviceIndex = HIDPPDeviceIndex.receiverSlot(slot) else {
            throw HIDPPFeatureError.receiverSlotOutOfRange(slot)
        }
        let root = HIDPPRootFeature(channel: channel, deviceIndex: deviceIndex)
        switch try await root.lookup(.deviceInformation) {
        case .unsupported:
            return nil
        case let .available(info):
            let feature = try HIDPPDeviceInformationFeature(
                channel: channel,
                deviceIndex: deviceIndex,
                info: info
            )
            return try await feature.identify()
        }
    }

    private func validateSlot(_ slot: UInt8) throws {
        guard (1...Self.maximumSlots).contains(slot) else {
            throw HIDPPFeatureError.receiverSlotOutOfRange(slot)
        }
    }

    private static func isFatal(_ error: Error) -> Bool {
        guard case HIDPPTransactionError.deviceError = error else {
            return error is HIDPPTransactionError
        }
        return false
    }
}
