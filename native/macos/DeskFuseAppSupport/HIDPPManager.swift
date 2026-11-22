import AppKit
import DeskFuseCore
import Foundation

public enum HIDPPOfficialDriver: String, Sendable, CaseIterable, Equatable {
    case logiOptionsPlus = "Logi Options+"
    case gHub = "Logitech G HUB"
    case solaar = "Solaar"
}

public struct HIDPPDriverConflict: Sendable, Equatable {
    public let drivers: Set<HIDPPOfficialDriver>

    public init(drivers: Set<HIDPPOfficialDriver>) {
        self.drivers = drivers
    }

    public var isConflict: Bool {
        !drivers.isEmpty
    }
}

/// Process inspection happens only when a manager method asks for it. Merely
/// constructing the manager or this detector does not enumerate processes.
@MainActor
public struct HIDPPOfficialDriverDetector {
    public init() {}

    public func detect() -> Set<HIDPPOfficialDriver> {
        var result: Set<HIDPPOfficialDriver> = []
        for application in NSWorkspace.shared.runningApplications {
            let values = [
                application.bundleIdentifier,
                application.localizedName,
                application.executableURL?.lastPathComponent,
            ]
            .compactMap { $0?.lowercased() }

            if values.contains(where: Self.isLogiOptionsPlus) {
                result.insert(.logiOptionsPlus)
            }
            if values.contains(where: Self.isGHub) {
                result.insert(.gHub)
            }
            if values.contains(where: Self.isSolaar) {
                result.insert(.solaar)
            }
        }
        return result
    }

    private static func isLogiOptionsPlus(_ value: String) -> Bool {
        [
            "logi options",
            "logitech options",
            "logioptions",
            "logitechoptions",
        ].contains(where: value.contains)
    }

    private static func isGHub(_ value: String) -> Bool {
        [
            "logitech g hub",
            "lghub",
            "com.logitech.gaming",
        ].contains(where: value.contains)
    }

    private static func isSolaar(_ value: String) -> Bool {
        [
            "solaar",
            "io.github.pwr_solaar",
        ].contains(where: value.contains)
    }
}

public enum HIDPPManagerState: Sendable, Equatable {
    case stopped
    case starting
    case running
    case stopping
    case failed(String)
}

public enum HIDPPManagerError: Error, Sendable, Equatable {
    case alreadyRunning
    case notRunning
    case staleGeneration(expected: UInt64, actual: UInt64)
    case endpointNotFound(UUID)
    case deviceNotAttached(HIDPPDeviceIndex)
    case featureUnavailable(HIDPPFeatureID)
    case notHIDPP2(major: UInt8, minor: UInt8)
    case officialDriverConflict(Set<HIDPPOfficialDriver>)
    case queueFull
    case deviceCapacity, invalidDeviceAddress
}

public enum HIDPPManagerOperationKind: String, Sendable, Equatable {
    case refresh
    case attachDevice
    case receiverProbe
    case read
    case write
}

public struct HIDPPManagerOperationRecord: Sendable, Equatable {
    public let kind: HIDPPManagerOperationKind
    public let generation: UInt64
    public let target: String
    public let readback: String?
    public let error: String?

    public init(
        kind: HIDPPManagerOperationKind,
        generation: UInt64,
        target: String,
        readback: String?,
        error: String?
    ) {
        self.kind = kind
        self.generation = generation
        self.target = target
        self.readback = readback
        self.error = error
    }
}

public struct HIDPPManagerWriteReceipt<Value: Sendable & Equatable>: Sendable, Equatable {
    public let generation: UInt64
    public let value: Value

    public init(generation: UInt64, value: Value) {
        self.generation = generation
        self.value = value
    }
}

public struct HIDPPManagerEndpointStatus: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let identity: HIDPPHIDEndpointIdentity
    public let isOpen: Bool
    public let lastError: String?

    public init(
        id: UUID,
        identity: HIDPPHIDEndpointIdentity,
        isOpen: Bool,
        lastError: String?
    ) {
        self.id = id
        self.identity = identity
        self.isOpen = isOpen
        self.lastError = lastError
    }
}

public struct HIDPPManagerDeviceStatus: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let endpointID: UUID
    public let deviceIndex: HIDPPDeviceIndex
    public let protocolVersion: HIDPPProtocolVersion
    public let capabilities: HIDPPCapabilities
    public let identification: HIDPPDeviceIdentification?
    public let identificationError: String?
    public let lastError: String?

    public init(
        id: UUID,
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        protocolVersion: HIDPPProtocolVersion,
        capabilities: HIDPPCapabilities,
        identification: HIDPPDeviceIdentification?,
        identificationError: String?,
        lastError: String?
    ) {
        self.id = id
        self.endpointID = endpointID
        self.deviceIndex = deviceIndex
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.identification = identification
        self.identificationError = identificationError
        self.lastError = lastError
    }
}

public struct HIDPPManagerReceiverStatus: Sendable, Equatable {
    public let endpointID: UUID
    public let snapshot: HIDPPReceiverSnapshot
    public let lastError: String?

    public init(
        endpointID: UUID,
        snapshot: HIDPPReceiverSnapshot,
        lastError: String?
    ) {
        self.endpointID = endpointID
        self.snapshot = snapshot
        self.lastError = lastError
    }
}

/// App-facing HID++ manager. It owns explicit lifecycle, bounded serial reads
/// and writes, generation checks, readback reporting, and the official-driver
/// conflict gate. It does not start IOKit until `start()` is called.
@MainActor
public final class HIDPPManager {
    public private(set) var state: HIDPPManagerState = .stopped
    public private(set) var generation: UInt64 = 0
    public private(set) var driverConflict = HIDPPDriverConflict(drivers: [])
    public private(set) var endpoints: [HIDPPManagerEndpointStatus] = []
    public private(set) var devices: [HIDPPManagerDeviceStatus] = []
    public private(set) var receivers: [HIDPPManagerReceiverStatus] = []
    public private(set) var lastOperation: HIDPPManagerOperationRecord?
    public private(set) var lastError: String?

    public var onChange: @MainActor () -> Void = {}
    public var onFailure: @MainActor (any Error) -> Void = { _ in }

    public var isWriteAllowed: Bool {
        state == .running && !driverConflict.isConflict
    }

    private struct DeviceKey: Hashable {
        let endpointID: UUID
        let deviceIndex: HIDPPDeviceIndex
    }

    private let driverDetector: @MainActor () -> Set<HIDPPOfficialDriver>
    private let serial = HIDPPManagerSerialGate()
    private var pendingOperations = 0
    private var discovery: HIDPPHIDDiscovery?
    private var endpointObjects: [UUID: HIDPPHIDEndpoint] = [:]
    private var endpointIDs: [ObjectIdentifier: UUID] = [:]
    private var sessions: [DeviceKey: HIDPPDeviceSession] = [:]
    private var capabilitiesByDevice: [DeviceKey: HIDPPCapabilities] = [:]
    private var deviceStatusIDs: [DeviceKey: UUID] = [:]

    public init(
        driverDetector: (@MainActor () -> Set<HIDPPOfficialDriver>)? = nil
    ) {
        self.driverDetector = driverDetector ?? {
            HIDPPOfficialDriverDetector().detect()
        }
    }

    /// Starts IOHIDManager discovery. Starting does not probe or write a device;
    /// `probeReceiver` and `attachDevice` are separate explicit calls.
    public func start() throws {
        switch state {
        case .running, .starting:
            throw HIDPPManagerError.alreadyRunning
        case .stopping:
            throw HIDPPManagerError.notRunning
        case .stopped, .failed:
            break
        }

        generation += 1
        let expected = generation
        state = .starting
        lastError = nil
        refreshDriverConflict(notifyChange: false)
        clearRuntimeState()

        let discovery = HIDPPHIDDiscovery()
        self.discovery = discovery
        discovery.onEndpoint = { [weak self] endpoint in
            self?.endpointAdded(endpoint)
        }
        discovery.onEndpointRemoved = { [weak self] endpoint in
            self?.endpointRemoved(endpoint)
        }
        discovery.onFailure = { [weak self] message in
            self?.lastError = message
            self?.notify()
        }
        do {
            try discovery.start()
        } catch {
            guard generation == expected else { throw error }
            self.discovery = nil
            self.clearRuntimeState()
            state = .failed(String(describing: error))
            lastError = String(describing: error)
            onFailure(error)
            notify()
            throw error
        }

        guard generation == expected, state == .starting else { return }
        state = .running
        notify()
    }

    /// Invalidates the lifecycle before closing endpoints. A queued or active
    /// operation cannot begin another configuration write after this call.
    public func stop() {
        guard state != .stopping else { return }
        guard discovery != nil || state != .stopped else { return }
        generation += 1
        state = .stopping

        let currentDiscovery = self.discovery
        self.discovery = nil
        currentDiscovery?.stop()
        clearRuntimeState()
        state = .stopped
        notify()
    }

    /// Rechecks official-driver processes and reconciles endpoint status with
    /// the explicit discovery owner. No device probing or writing occurs.
    public func refresh() async throws {
        let expected = generation
        _ = try await perform(
            kind: .refresh,
            target: "hidpp",
            describe: { (count: Int) in "endpoints=\(count)" }
        ) {
            guard let discovery = self.discovery else {
                throw HIDPPManagerError.notRunning
            }
            self.refreshDriverConflict()
            let current = discovery.endpoints
            let currentIdentities = Set(current.map(ObjectIdentifier.init))
            for endpoint in current {
                self.endpointAdded(endpoint)
                if let id = self.endpointIDs[ObjectIdentifier(endpoint)],
                   let index = self.endpoints.firstIndex(where: { $0.id == id })
                {
                    let existing = self.endpoints[index]
                    self.endpoints[index] = HIDPPManagerEndpointStatus(
                        id: existing.id,
                        identity: existing.identity,
                        isOpen: !endpoint.isClosed,
                        lastError: existing.lastError
                    )
                }
            }
            let staleIDs = self.endpointIDs.compactMap { key, value in
                currentIdentities.contains(key) ? nil : value
            }
            for id in staleIDs {
                self.removeEndpoint(id: id)
            }
            if self.generation != expected {
                throw HIDPPManagerError.staleGeneration(
                    expected: expected,
                    actual: self.generation
                )
            }
            return current.count
        }
    }

    /// Probes all six Unifying slots through HID++ 1.0 reads and, for present
    /// slots, reads the receiver-stored name and 0x0003 firmware identity.
    public func probeReceiver(
        endpointID: UUID,
        includeDeviceIdentities: Bool = true
    ) async throws -> HIDPPReceiverSnapshot {
        let expected = generation
        return try await perform(
            kind: .receiverProbe,
            target: "endpoint=\(endpointID.uuidString)",
            endpointID: endpointID,
            describe: { (snapshot: HIDPPReceiverSnapshot) in
                "slots=\(snapshot.slots.count)"
            }
        ) {
            let endpoint = try self.endpoint(id: endpointID)
            let snapshot = try await HIDPPReceiverProbe(
                channel: endpoint.makeTransactionChannel()
            ).probe(includeDeviceIdentities: includeDeviceIdentities)
            try self.ensureRunning(expected, requiresWritePermission: false)
            self.receivers.removeAll { $0.endpointID == endpointID }
            self.receivers.append(
                HIDPPManagerReceiverStatus(
                    endpointID: endpointID,
                    snapshot: snapshot,
                    lastError: nil
                )
            )
            return snapshot
        }
    }

    /// Attaches one exact device index to an endpoint and discovers its HID++ 2.0
    /// feature indices. It does not alias 0x00/0xff or guess a receiver slot.
    public func attachDevice(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPManagerDeviceStatus {
        guard deviceIndex.rawValue == 0 || deviceIndex.rawValue == 255 || (1...6).contains(deviceIndex.rawValue) else { throw HIDPPManagerError.invalidDeviceAddress }
        let expected = generation
        return try await perform(
            kind: .attachDevice,
            target: "endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            describe: { (status: HIDPPManagerDeviceStatus) in
                "device=\(status.deviceIndex.rawValue)"
            }
        ) {
            let requestedKey = DeviceKey(endpointID: endpointID, deviceIndex: deviceIndex)
            guard self.sessions[requestedKey] != nil || self.sessions.count < 64 else { throw HIDPPManagerError.deviceCapacity }
            let endpoint = try self.endpoint(id: endpointID)
            let session = endpoint.makeDeviceSession(deviceIndex: deviceIndex)
            let version = try await session.protocolVersion()
            guard version.isHIDPP2 else {
                throw HIDPPManagerError.notHIDPP2(
                    major: version.major,
                    minor: version.minor
                )
            }
            let capabilities = try await session.discoverCapabilities()

            var identification: HIDPPDeviceIdentification?
            var identificationError: String?
            if let feature = HIDPPDeviceInformationFeature(
                channel: session.channel,
                deviceIndex: deviceIndex,
                capabilities: capabilities
            ) {
                do {
                    identification = try await feature.identify()
                } catch {
                    if Self.isFatal(error) { throw error }
                    identificationError = String(describing: error)
                }
            }

            try self.ensureRunning(expected, requiresWritePermission: false)
            let key = DeviceKey(endpointID: endpointID, deviceIndex: deviceIndex)
            let id = self.deviceStatusIDs[key] ?? UUID()
            self.deviceStatusIDs[key] = id
            self.sessions[key] = session
            self.capabilitiesByDevice[key] = capabilities

            let status = HIDPPManagerDeviceStatus(
                id: id,
                endpointID: endpointID,
                deviceIndex: deviceIndex,
                protocolVersion: version,
                capabilities: capabilities,
                identification: identification,
                identificationError: identificationError,
                lastError: identificationError
            )
            self.devices.removeAll {
                $0.endpointID == endpointID && $0.deviceIndex == deviceIndex
            }
            self.devices.append(status)
            return status
        }
    }

    public func dpiSensorCount(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> UInt8 {
        try await perform(
            kind: .read,
            target: "dpi.sensorCount endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (count: UInt8) in "sensors=\(count)" }
        ) {
            let feature = try self.dpiFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.sensorCount()
        }
    }

    public func dpiLevels(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        sensorIndex: UInt8
    ) async throws -> HIDPPDPILevels {
        try await perform(
            kind: .read,
            target: "dpi.levels endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue) sensor=\(sensorIndex)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (levels: HIDPPDPILevels) in String(describing: levels) }
        ) {
            let feature = try self.dpiFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.levels(sensorIndex: sensorIndex)
        }
    }

    public func readDPI(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        sensorIndex: UInt8
    ) async throws -> HIDPPDPISetting {
        try await perform(
            kind: .read,
            target: "dpi.current endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue) sensor=\(sensorIndex)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (setting: HIDPPDPISetting) in "dpi=\(setting.dpi)" }
        ) {
            let feature = try self.dpiFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.currentDPI(sensorIndex: sensorIndex)
        }
    }

    public func writeDPI(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        sensorIndex: UInt8,
        dpi: UInt16
    ) async throws -> HIDPPManagerWriteReceipt<HIDPPDPIWriteResult> {
        let expected = generation
        let value = try await perform(
            kind: .write,
            target: "dpi.set endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue) sensor=\(sensorIndex)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: true,
            describe: { (result: HIDPPDPIWriteResult) in
                "readback=\(result.readback.dpi)"
            }
        ) {
            let feature = try self.dpiFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.setDPI(sensorIndex: sensorIndex, dpi: dpi) {
                try await self.ensureRunning(expected, requiresWritePermission: true)
            }
        }
        return HIDPPManagerWriteReceipt(generation: expected, value: value)
    }

    public func readSmartShift(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPSmartShiftConfiguration {
        try await perform(
            kind: .read,
            target: "smartShift.current endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (configuration: HIDPPSmartShiftConfiguration) in
                "wheelMode=\(configuration.wheelMode.rawValue) auto=\(configuration.autoDisengage)"
            }
        ) {
            let feature = try self.smartShiftFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            )
            return try await feature.current()
        }
    }

    public func writeSmartShift(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        patch: HIDPPSmartShiftPatch
    ) async throws -> HIDPPManagerWriteReceipt<HIDPPSmartShiftWriteResult> {
        let expected = generation
        let value = try await perform(
            kind: .write,
            target: "smartShift.set endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: true,
            describe: { (result: HIDPPSmartShiftWriteResult) in
                "readback wheelMode=\(result.readback.wheelMode.rawValue) auto=\(result.readback.autoDisengage)"
            }
        ) {
            let feature = try self.smartShiftFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            )
            return try await feature.set(patch) {
                try await self.ensureRunning(expected, requiresWritePermission: true)
            }
        }
        return HIDPPManagerWriteReceipt(generation: expected, value: value)
    }

    public func hiResWheelCapability(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPHiResWheelCapability {
        try await perform(
            kind: .read,
            target: "hiRes.capability endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (capability: HIDPPHiResWheelCapability) in
                "multiplier=\(capability.multiplier) switch=\(capability.hasSwitch) invert=\(capability.hasInvert)"
            }
        ) {
            let feature = try self.hiResFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.capability()
        }
    }

    public func readHiResWheel(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPHiResWheelMode {
        try await perform(
            kind: .read,
            target: "hiRes.mode endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (mode: HIDPPHiResWheelMode) in
                "target=\(mode.target.rawValue) resolution=\(mode.resolution.rawValue) invert=\(mode.isInverted)"
            }
        ) {
            let feature = try self.hiResFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.currentMode()
        }
    }

    public func writeHiResWheel(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        mode: HIDPPHiResWheelMode,
        recoveryGate: HIDPPDivertWriteGate = .closed
    ) async throws -> HIDPPManagerWriteReceipt<HIDPPHiResWheelWriteResult> {
        let expected = generation
        let value = try await perform(
            kind: .write,
            target: "hiRes.set endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: true,
            describe: { (result: HIDPPHiResWheelWriteResult) in
                "readback target=\(result.readback.target.rawValue) resolution=\(result.readback.resolution.rawValue) invert=\(result.readback.isInverted)"
            }
        ) {
            let feature = try self.hiResFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.setMode(mode, recoveryGate: recoveryGate) {
                try await self.ensureRunning(expected, requiresWritePermission: true)
            }
        }
        return HIDPPManagerWriteReceipt(generation: expected, value: value)
    }

    public func readHiResRatchetSwitch(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> Bool {
        try await perform(
            kind: .read,
            target: "hiRes.ratchet endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (engaged: Bool) in "ratchet=\(engaged)" }
        ) {
            let feature = try self.hiResFeature(endpointID: endpointID, deviceIndex: deviceIndex)
            return try await feature.ratchetSwitchState()
        }
    }

    private func perform<T: Sendable>(
        kind: HIDPPManagerOperationKind,
        target: String,
        endpointID: UUID? = nil,
        deviceIndex: HIDPPDeviceIndex? = nil,
        requiresWritePermission: Bool = false,
        describe: @escaping @Sendable (T) -> String,
        body: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        guard pendingOperations < 16 else { throw HIDPPManagerError.queueFull }
        pendingOperations += 1
        defer { pendingOperations -= 1 }
        let expected = generation
        let outcome: Result<T, any Error> = await serial.withLock { [weak self] in
            guard let self else {
                return .failure(HIDPPManagerError.notRunning)
            }
            do {
                try self.ensureRunning(
                    expected,
                    requiresWritePermission: requiresWritePermission
                )
                let value = try await body()
                try self.ensureRunning(expected, requiresWritePermission: false)
                self.lastOperation = HIDPPManagerOperationRecord(
                    kind: kind,
                    generation: expected,
                    target: target,
                    readback: describe(value),
                    error: nil
                )
                self.lastError = nil
                self.updateStatus(
                    endpointID: endpointID,
                    deviceIndex: deviceIndex,
                    error: nil
                )
                return .success(value)
            } catch {
                guard self.generation == expected else { return .failure(error) }
                let message = String(describing: error)
                self.lastOperation = HIDPPManagerOperationRecord(
                    kind: kind,
                    generation: expected,
                    target: target,
                    readback: nil,
                    error: message
                )
                self.lastError = message
                self.updateStatus(
                    endpointID: endpointID,
                    deviceIndex: deviceIndex,
                    error: message
                )
                return .failure(error)
            }
        }

        notify()
        switch outcome {
        case let .success(value):
            return value
        case let .failure(error):
            if !(error is CancellationError) {
                onFailure(error)
            }
            throw error
        }
    }

    private func ensureRunning(
        _ expected: UInt64,
        requiresWritePermission: Bool
    ) throws {
        guard generation == expected else {
            throw HIDPPManagerError.staleGeneration(
                expected: expected,
                actual: generation
            )
        }
        guard state == .running, discovery != nil else {
            throw HIDPPManagerError.notRunning
        }
        guard !Task.isCancelled else { throw CancellationError() }
        if requiresWritePermission {
            refreshDriverConflict(notifyChange: false)
            guard generation == expected else {
                throw HIDPPManagerError.staleGeneration(
                    expected: expected,
                    actual: generation
                )
            }
            guard state == .running, discovery != nil else {
                throw HIDPPManagerError.notRunning
            }
            guard !driverConflict.isConflict else {
                throw HIDPPManagerError.officialDriverConflict(driverConflict.drivers)
            }
        }
    }

    private func refreshDriverConflict(notifyChange: Bool = true) {
        let next = HIDPPDriverConflict(drivers: driverDetector())
        if next != driverConflict {
            driverConflict = next
            if notifyChange { notify() }
        }
    }

    private func updateStatus(
        endpointID: UUID?,
        deviceIndex: HIDPPDeviceIndex?,
        error: String?
    ) {
        guard let endpointID else { return }
        if let index = endpoints.firstIndex(where: { $0.id == endpointID }) {
            let status = endpoints[index]
            endpoints[index] = HIDPPManagerEndpointStatus(
                id: status.id,
                identity: status.identity,
                isOpen: status.isOpen,
                lastError: error
            )
        }
        guard let deviceIndex,
              let index = devices.firstIndex(where: {
                  $0.endpointID == endpointID && $0.deviceIndex == deviceIndex
              })
        else { return }
        let status = devices[index]
        devices[index] = HIDPPManagerDeviceStatus(
            id: status.id,
            endpointID: status.endpointID,
            deviceIndex: status.deviceIndex,
            protocolVersion: status.protocolVersion,
            capabilities: status.capabilities,
            identification: status.identification,
            identificationError: status.identificationError,
            lastError: error
        )
    }

    private func endpoint(id: UUID) throws -> HIDPPHIDEndpoint {
        guard let endpoint = endpointObjects[id], !endpoint.isClosed else {
            throw HIDPPManagerError.endpointNotFound(id)
        }
        return endpoint
    }

    private func deviceSession(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> (HIDPPDeviceSession, HIDPPCapabilities) {
        let key = DeviceKey(endpointID: endpointID, deviceIndex: deviceIndex)
        guard let session = sessions[key],
              let capabilities = capabilitiesByDevice[key]
        else {
            throw HIDPPManagerError.deviceNotAttached(deviceIndex)
        }
        return (session, capabilities)
    }

    private func dpiFeature(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> HIDPPAdjustableDPIFeature {
        let (session, capabilities) = try deviceSession(
            endpointID: endpointID,
            deviceIndex: deviceIndex
        )
        guard let feature = HIDPPAdjustableDPIFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            capabilities: capabilities
        ) else {
            throw HIDPPManagerError.featureUnavailable(.adjustableDPI)
        }
        return feature
    }

    private func smartShiftFeature(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> HIDPPSmartShiftFeature {
        let (session, capabilities) = try deviceSession(
            endpointID: endpointID,
            deviceIndex: deviceIndex
        )
        guard let feature = HIDPPSmartShiftFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            capabilities: capabilities
        ) else {
            throw HIDPPManagerError.featureUnavailable(.smartShift)
        }
        return feature
    }

    private func hiResFeature(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> HIDPPHiResWheelFeature {
        let (session, capabilities) = try deviceSession(
            endpointID: endpointID,
            deviceIndex: deviceIndex
        )
        guard let feature = HIDPPHiResWheelFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            capabilities: capabilities
        ) else {
            throw HIDPPManagerError.featureUnavailable(.hiResWheel)
        }
        return feature
    }

    private func endpointAdded(_ endpoint: HIDPPHIDEndpoint) {
        guard discovery != nil, state == .running || state == .starting,
              !endpoint.isClosed
        else { return }
        let objectID = ObjectIdentifier(endpoint)
        let id = endpointIDs[objectID] ?? UUID()
        endpointIDs[objectID] = id
        endpointObjects[id] = endpoint
        endpoints.removeAll { $0.id == id }
        endpoints.append(
            HIDPPManagerEndpointStatus(
                id: id,
                identity: endpoint.identity,
                isOpen: !endpoint.isClosed,
                lastError: nil
            )
        )
        notify()
    }

    private func endpointRemoved(_ endpoint: HIDPPHIDEndpoint) {
        let objectID = ObjectIdentifier(endpoint)
        guard let id = endpointIDs.removeValue(forKey: objectID) else { return }
        removeEndpoint(id: id)
    }

    private func removeEndpoint(id: UUID) {
        endpointObjects.removeValue(forKey: id)
        endpointIDs = endpointIDs.filter { $0.value != id }
        sessions = sessions.filter { $0.key.endpointID != id }
        capabilitiesByDevice = capabilitiesByDevice.filter { $0.key.endpointID != id }
        deviceStatusIDs = deviceStatusIDs.filter { $0.key.endpointID != id }
        endpoints.removeAll { $0.id == id }
        devices.removeAll { $0.endpointID == id }
        receivers.removeAll { $0.endpointID == id }
        notify()
    }

    private func clearRuntimeState() {
        endpointObjects.removeAll(keepingCapacity: false)
        endpointIDs.removeAll(keepingCapacity: false)
        sessions.removeAll(keepingCapacity: false)
        capabilitiesByDevice.removeAll(keepingCapacity: false)
        deviceStatusIDs.removeAll(keepingCapacity: false)
        endpoints.removeAll(keepingCapacity: false)
        devices.removeAll(keepingCapacity: false)
        receivers.removeAll(keepingCapacity: false)
    }

    private func notify() {
        onChange()
    }

    private static func isFatal(_ error: Error) -> Bool {
        guard case HIDPPTransactionError.deviceError = error else {
            return error is HIDPPTransactionError
        }
        return false
    }
}

@MainActor
private final class HIDPPManagerSerialGate {
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T: Sendable>(
        _ body: @MainActor @Sendable () async -> T
    ) async -> T {
        await acquire()
        defer { release() }
        return await body()
    }

    private func acquire() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isBusy = false
            return
        }
        waiters.removeFirst().resume()
    }
}
