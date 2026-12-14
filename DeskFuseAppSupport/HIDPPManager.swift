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

@MainActor
private final class HIDPPOfficialDriverCache {
    static let shared = HIDPPOfficialDriverCache()
    private var cached: Set<HIDPPOfficialDriver>?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        let invalidate: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cached = nil
            }
        }
        observers = [
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil, using: invalidate),
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil, using: invalidate),
        ]
    }

    func current(scan: () -> Set<HIDPPOfficialDriver>) -> Set<HIDPPOfficialDriver> {
        if let cached { return cached }
        let value = scan()
        cached = value
        return value
    }
}

/// Process inspection happens only when a manager method asks for it. Merely
/// constructing the manager or this detector does not enumerate processes.
@MainActor
public struct HIDPPOfficialDriverDetector {
    public init() {}

    public func detect() -> Set<HIDPPOfficialDriver> {
        HIDPPOfficialDriverCache.shared.current {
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
    case deviceNameChanged
    case divertGateClosed
    case developmentDivertGateNotAllowed
    case divertSessionNotFound(UUID)
    case divertUnavailable
    case divertManifestWriteFailed(String)
    case divertOverflow(String)
    case buttonSpySessionNotFound(UUID)
    case buttonSpyUnavailable
}

public enum HIDPPManagerOperationKind: String, Sendable, Equatable {
    case refresh
    case attachDevice
    case receiverProbe
    case read
    case write
    case divertArm
    case divertRestore
    case divertReassert
    case wheelReconcile
    case buttonSpyStart
    case buttonSpyStop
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

public struct HIDPPManagerDivertStatus: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let endpointID: UUID
    public let deviceIndex: HIDPPDeviceIndex
    public let controlIDs: [HIDPPControlID]
    public let state: HIDPPDivertSessionState
    public let manifestPath: String?
    public let developmentOnly: Bool
    public let lastError: String?

    public init(
        id: UUID,
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        controlIDs: [HIDPPControlID],
        state: HIDPPDivertSessionState,
        manifestPath: String?,
        developmentOnly: Bool,
        lastError: String?
    ) {
        self.id = id
        self.endpointID = endpointID
        self.deviceIndex = deviceIndex
        self.controlIDs = controlIDs
        self.state = state
        self.manifestPath = manifestPath
        self.developmentOnly = developmentOnly
        self.lastError = lastError
    }
}

public struct HIDPPManagerDivertReceipt: Sendable, Equatable {
    public let generation: UInt64
    public let arm: HIDPPDivertArmReceipt

    public init(generation: UInt64, arm: HIDPPDivertArmReceipt) {
        self.generation = generation
        self.arm = arm
    }
}

public struct HIDPPManagerButtonSpyStatus: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let endpointID: UUID
    public let deviceIndex: HIDPPDeviceIndex
    public let buttonCount: Int
    public let controlIDs: [UInt16]
    public let isActive: Bool
    public let lastError: String?

    public init(
        id: UUID,
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        buttonCount: Int,
        controlIDs: [UInt16],
        isActive: Bool,
        lastError: String?
    ) {
        self.id = id
        self.endpointID = endpointID
        self.deviceIndex = deviceIndex
        self.buttonCount = buttonCount
        self.controlIDs = controlIDs
        self.isActive = isActive
        self.lastError = lastError
    }
}

public struct HIDPPManagerButtonSpyReceipt: Sendable, Equatable {
    public let generation: UInt64
    public let sessionID: UUID
    public let buttonCount: Int
    public let controlIDs: [UInt16]

    public init(
        generation: UInt64,
        sessionID: UUID,
        buttonCount: Int,
        controlIDs: [UInt16]
    ) {
        self.generation = generation
        self.sessionID = sessionID
        self.buttonCount = buttonCount
        self.controlIDs = controlIDs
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
    public private(set) var divertStatuses: [HIDPPManagerDivertStatus] = []
    public private(set) var buttonSpyStatuses: [HIDPPManagerButtonSpyStatus] = []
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
    private let divertStateDirectory: URL
    private let divertLeaseDirectory: URL
    private let serial = HIDPPManagerSerialGate()
    private var pendingOperations = 0
    private var discovery: HIDPPHIDDiscovery?
    private var endpointObjects: [UUID: HIDPPHIDEndpoint] = [:]
    private var endpointIDs: [ObjectIdentifier: UUID] = [:]
    private var sessions: [DeviceKey: HIDPPDeviceSession] = [:]
    private var capabilitiesByDevice: [DeviceKey: HIDPPCapabilities] = [:]
    private var deviceStatusIDs: [DeviceKey: UUID] = [:]
    private var divertSessions: [UUID: HIDPPDivertSession<MouseIntentEvent>] = [:]
    private var buttonSpySessions: [UUID: HIDPPMouseButtonSpySession<MouseIntentEvent>] = [:]

    public static func defaultDivertStateDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("DeskFuse", isDirectory: true)
            .appendingPathComponent("HIDPPDivert", isDirectory: true)
    }

    public init(
        driverDetector: (@MainActor () -> Set<HIDPPOfficialDriver>)? = nil,
        divertStateDirectory: URL? = nil,
        divertLeaseDirectory: URL? = nil
    ) {
        self.driverDetector = driverDetector ?? {
            HIDPPOfficialDriverDetector().detect()
        }
        let stateDirectory = divertStateDirectory ?? Self.defaultDivertStateDirectory()
        self.divertStateDirectory = stateDirectory
        self.divertLeaseDirectory = divertLeaseDirectory
            ?? stateDirectory.appendingPathComponent("leases", isDirectory: true)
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
    /// Active Divert sessions are abandoned with `.cancel`; this method does not
    /// await a hardware restore. Call `restoreDivert` first for a graceful exit.
    public func stop() {
        guard state != .stopping else { return }
        guard discovery != nil || state != .stopped else { return }
        generation += 1
        state = .stopping
        abandonAllDivertSessions()
        abandonAllButtonSpySessions()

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

    public func mouseNames(endpointID: UUID) async -> [(index: UInt8, name: String)] {
        guard let endpoint = try? endpoint(id: endpointID) else { return [] }
        let receiver = endpoint.identity.product.localizedCaseInsensitiveContains("receiver")
        let addresses: [UInt8] = receiver ? Array(1...6) : [255, 0]
        var names: [(UInt8, String)] = []
        for address in addresses {
            guard !Task.isCancelled, !endpoint.isClosed else { break }
            if let name = try? await perform(kind: .read, target: "mouse name", describe: { $0 ?? "unavailable" }, body: {
                let session = endpoint.makeDeviceSession(deviceIndex: HIDPPDeviceIndex(address))
                return try? await session.deviceName()
            }) {
                names.append((address, name))
                if !receiver { break }
            }
        }
        return names
    }

    private let wheelModes = WheelModeRecovery()
    package var hasWheelSelection: Bool { wheelModes.hasSelection }

    private func wheelDevice(_ endpoint: UUID, _ index: HIDPPDeviceIndex) -> WheelModeRecovery.Device {
        let status = devices.first { $0.endpointID == endpoint && $0.deviceIndex == index }
        return .init(endpoint: endpoint, index: index, unit: status?.identification?.identity.unitID,
                     serial: endpoints.first { $0.id == endpoint }?.identity.serialNumber)
    }

    /// Serialize the read, decision and optional write with explicit user edits.
    /// A true result requests a second sample once a SmartShift fling has settled.
    package func reconcileWheelMode(_ address: MouseDeviceOption.Address) async throws -> Bool {
        let expected = generation
        return try await perform(kind: .wheelReconcile, target: "smartShift.reconcile",
                                 endpointID: address.endpoint, deviceIndex: address.index,
                                 describe: { $0 ? "confirm later" : "checked" }) {
            let device = self.wheelDevice(address.endpoint, address.index)
            let feature = try self.smartShiftFeature(endpointID: address.endpoint, deviceIndex: address.index)
            let current = try await feature.current()
            switch self.wheelModes.check(current, device: device) {
            case .leave: return false
            case .confirmLater: return true
            case let .restore(mode):
                let (session, capabilities) = try self.deviceSession(endpointID: address.endpoint, deviceIndex: address.index)
                guard try await session.deviceName() == address.name else { throw HIDPPManagerError.deviceNameChanged }
                // The receiver may remain connected while a slot changes owners.
                if (1...6).contains(address.index.rawValue), device.persistentID != nil {
                    guard let info = HIDPPDeviceInformationFeature(channel: session.channel, deviceIndex: address.index,
                                                                  capabilities: capabilities) else { return false }
                    let unit = try await info.deviceInfo().unitID
                    guard device == WheelModeRecovery.Device(endpoint: address.endpoint, index: address.index,
                                                           unit: unit, serial: nil) else { return false }
                }
                guard let patch = HIDPPSmartShiftPatch(wheelMode: mode) else { return false }
                let result = try await feature.set(patch) {
                    try await self.ensureRunning(expected, requiresWritePermission: true)
                }
                self.wheelModes.record(result.readback, device: device, explicit: false)
                DFLog.info("mouse-hardware", "重新接管后已恢复滚轮模式 mode=\(mode)")
                return false
            }
        }
    }

    public func mouseWheelMode(endpointID: UUID, deviceIndex: HIDPPDeviceIndex, deviceName: String,
                               setting mode: HIDPPWheelMode? = nil) async throws -> HIDPPWheelMode? {
        let expected = generation
        return try await perform(kind: mode == nil ? .read : .write, target: "mouse wheel mode",
                                 requiresWritePermission: mode != nil,
                                 describe: { (mode: HIDPPWheelMode?) in mode.map { String($0.rawValue) } ?? "unavailable" }) {
            let endpoint = try self.endpoint(id: endpointID)
            let session = endpoint.makeDeviceSession(deviceIndex: deviceIndex)
            if mode != nil {
                guard try await session.deviceName() == deviceName else { throw HIDPPManagerError.deviceNameChanged }
            }
            guard let feature = try await session.root.lookup(.smartShift).feature,
                  let wheel = HIDPPSmartShiftFeature(channel: session.channel, deviceIndex: deviceIndex, feature: feature) else {
                if mode != nil { throw HIDPPManagerError.featureUnavailable(.smartShift) }
                return nil
            }
            if let mode, let patch = HIDPPSmartShiftPatch(wheelMode: mode) {
                let result = try await wheel.set(patch) {
                    try await self.ensureRunning(expected, requiresWritePermission: true)
                }
                self.wheelModes.record(result.readback, device: self.wheelDevice(endpointID, deviceIndex), explicit: true)
                return result.readback.wheelMode
            }
            let current = try await wheel.current()
            self.wheelModes.record(current, device: self.wheelDevice(endpointID, deviceIndex), explicit: false)
            return current.wheelMode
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
            let current = try await feature.current()
            self.wheelModes.record(current, device: self.wheelDevice(endpointID, deviceIndex), explicit: false)
            return current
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
            let result = try await feature.set(patch) {
                try await self.ensureRunning(expected, requiresWritePermission: true)
            }
            self.wheelModes.record(result.readback, device: self.wheelDevice(endpointID, deviceIndex),
                                   explicit: patch.wheelMode != nil)
            return result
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

    // MARK: - REPROG_CONTROLS_V4 / Divert

    /// Reads the bounded control table without writing. Arming still requires an
    /// explicit gate and an exact control list.
    public func reprogControlTable(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> [HIDPPReprogControlInfo] {
        try await perform(
            kind: .read,
            target: "reprog.controls endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (controls: [HIDPPReprogControlInfo]) in
                "controls=\(controls.count)"
            }
        ) {
            try await self.reprogFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            ).controls()
        }
    }

    public func reprogReporting(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        controlID: HIDPPControlID
    ) async throws -> HIDPPReprogReportingState {
        try await perform(
            kind: .read,
            target: "reprog.reporting endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue) cid=\(controlID)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            describe: { (state: HIDPPReprogReportingState) in
                "diverted=\(state.isDiverted) flags=\(String(format: "0x%04x", state.flags.rawValue))"
            }
        ) {
            try await self.reprogFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            ).reporting(for: controlID)
        }
    }

    /// Arms temporary diversion for one exact endpoint/device/control set.
    /// The gate is closed by default and production code must supply real
    /// recovery evidence to open it. A development gate is refused unless
    /// `allowDevelopmentGate` is explicitly true; even then this in-process path
    /// has no lease and is not a substitute for the independent helper.
    /// `onIntent` and `onRawXY` run on the HID++ transaction actor, in report
    /// order. They must not block; hop to the main actor before touching UI.
    /// `onOverflow` is also called from that actor and requests an automatic
    /// restore unless the caller provided its own overflow handler.
    public func armDivert(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        controlIDs: Set<HIDPPControlID>,
        profileID: UUID,
        profileVersion: UInt64,
        recoveryGate: HIDPPDivertWriteGate = .closed,
        allowDevelopmentGate: Bool = false,
        expectedDeviceName: String? = nil,
        onIntent: @escaping @Sendable (MouseIntentEvent) -> Void,
        onRawXY: (@Sendable (Int16, Int16) -> Void)? = nil,
        onOverflow: (@Sendable (String) -> Void)? = nil,
        beforeDeviceWrite: @escaping @MainActor @Sendable () throws -> Void = {},
        onUnverifiedArm: @escaping @MainActor @Sendable (String) -> Void = { _ in }
    ) async throws -> HIDPPManagerDivertReceipt {
        guard recoveryGate.allowsWrites else {
            throw HIDPPManagerError.divertGateClosed
        }
        if recoveryGate.isDevelopmentOnly, !allowDevelopmentGate {
            throw HIDPPManagerError.developmentDivertGateNotAllowed
        }

        let expected = generation
        let arm = try await perform(
            kind: .divertArm,
            target: "divert.arm endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: false,
            describe: { (arm: HIDPPDivertArmReceipt) in
                "controls=\(arm.controls.count) development=\(arm.developmentOnly)"
            }
        ) {
            let manager = self
            guard self.divertSessions.count < 8 else {
                throw HIDPPManagerError.deviceCapacity
            }
            guard !self.divertStatuses.contains(where: {
                $0.endpointID == endpointID && $0.deviceIndex == deviceIndex
            }) else {
                throw HIDPPManagerError.divertUnavailable
            }

            let feature = try self.reprogFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            )
            let endpoint = try self.endpoint(id: endpointID)
            if let expectedDeviceName,
               try await endpoint.makeDeviceSession(deviceIndex: deviceIndex).deviceName() != expectedDeviceName {
                throw HIDPPManagerError.deviceNameChanged
            }
            let request = HIDPPDivertArmRequest(
                controlIDs: controlIDs,
                profileID: profileID,
                profileVersion: profileVersion,
                gate: recoveryGate,
                allowDevelopmentGate: allowDevelopmentGate
            )
            let divertID = UUID()
            let session = try HIDPPDivertSession(
                sessionID: divertID,
                channel: feature.channel,
                endpointIdentity: endpoint.identity,
                deviceIndex: deviceIndex,
                feature: feature,
                request: request,
                eventBuilder: Self.mouseIntentEventBuilder(
                    profileID: profileID,
                    profileVersion: profileVersion
                ),
                onEvent: onIntent,
                onRawXY: onRawXY,
                onOverflow: { [weak manager] message in
                    Task { @MainActor in
                        manager?.handleDivertOverflow(
                            message,
                            sessionID: divertID,
                            automaticallyRestore: onOverflow == nil
                        )
                    }
                    onOverflow?(message)
                }
            )
            let arm: HIDPPDivertArmReceipt
            do {
                arm = try await session.arm(
                    beforeManifestWrite: { manifest in
                        try await self.writeDivertManifest(manifest)
                    },
                    beforeDeviceWrite: {
                        try await self.ensureRunning(expected, requiresWritePermission: false)
                        try await beforeDeviceWrite()
                    },
                    onRollbackReceipt: { rollback in
                        await self.writeDivertRecoveryReceipt(rollback)
                    }
                )
            } catch HIDPPDivertSessionError.armFailed(let underlying, let rollbackErrors) {
                if let path = await session.snapshot.manifestPath { onUnverifiedArm(path) }
                throw HIDPPDivertSessionError.armFailed(underlying: underlying, rollbackErrors: rollbackErrors)
            }

            guard self.generation == expected, self.state == .running else {
                let staleRestore = try? await session.restore(reason: .managerStop)
                if let recovery = staleRestore?.recovery {
                    self.writeDivertRecoveryReceipt(recovery)
                }
                if staleRestore?.restored != true {
                    onUnverifiedArm(arm.manifestPath)
                }
                throw HIDPPManagerError.staleGeneration(
                    expected: expected,
                    actual: self.generation
                )
            }
            guard !endpoint.isClosed else {
                session.abandonSynchronously()
                onUnverifiedArm(arm.manifestPath)
                throw HIDPPIOError.closed
            }

            self.divertSessions[arm.sessionID] = session
            self.divertStatuses.removeAll { $0.id == arm.sessionID }
            self.divertStatuses.append(
                HIDPPManagerDivertStatus(
                    id: arm.sessionID,
                    endpointID: endpointID,
                    deviceIndex: deviceIndex,
                    controlIDs: arm.controls.map(\.controlID).sorted(),
                    state: .armed,
                    manifestPath: arm.manifestPath,
                    developmentOnly: arm.developmentOnly,
                    lastError: nil
                )
            )
            return arm
        }
        return HIDPPManagerDivertReceipt(generation: expected, arm: arm)
    }

    /// Clears only the temporary divert bits recorded by an armed session.
    /// Clearing is recovery, so it is allowed with a closed write gate. A
    /// partial or unverifiable restore stays visible and is never reported as
    /// success.
    public func restoreDivert(
        sessionID: UUID
    ) async throws -> HIDPPDivertRestoreReceipt {
        guard let session = divertSessions[sessionID],
              let status = divertStatuses.first(where: { $0.id == sessionID })
        else {
            throw HIDPPManagerError.divertSessionNotFound(sessionID)
        }
        let expected = generation
        let receipt = try await perform(
            kind: .divertRestore,
            target: "divert.restore session=\(sessionID.uuidString)",
            endpointID: status.endpointID,
            deviceIndex: status.deviceIndex,
            describe: { (receipt: HIDPPDivertRestoreReceipt) in
                "restored=\(receipt.restored) controls=\(receipt.recovery?.results.count ?? 0)"
            }
        ) {
            let receipt = try await session.restore(reason: .explicitStop) {
                try await self.ensureRunning(
                    expected,
                    requiresWritePermission: false
                )
            }
            if let recovery = receipt.recovery {
                self.writeDivertRecoveryReceipt(recovery)
            }
            if receipt.restored {
                self.divertSessions.removeValue(forKey: sessionID)
                self.divertStatuses.removeAll { $0.id == sessionID }
            } else {
                self.updateDivertStatus(
                    sessionID: sessionID,
                    state: .failed("restore pending"),
                    error: receipt.detail
                )
            }
            return receipt
        }
        return receipt
    }

    /// Re-takes any control of a live session that lost its temporary divert,
    /// even while another mouse app is running.
    @discardableResult
    public func reassertDivert(sessionID: UUID) async throws -> [HIDPPControlID] {
        guard let session = divertSessions[sessionID],
              let status = divertStatuses.first(where: { $0.id == sessionID && $0.state == .armed })
        else {
            throw HIDPPManagerError.divertSessionNotFound(sessionID)
        }
        let expected = generation
        return try await perform(
            kind: .divertReassert,
            target: "divert.reassert session=\(sessionID.uuidString)",
            endpointID: status.endpointID,
            deviceIndex: status.deviceIndex,
            describe: { (controls: [HIDPPControlID]) in "retaken=\(controls.count)" }
        ) {
            try await session.reassert {
                try await self.ensureRunning(expected, requiresWritePermission: false)
            }
        }
    }

    /// Recovers DeskFuse's own unrecovered divert manifests left behind by an
    /// unclean exit (crash, forced termination, or update replacement) for one
    /// exact endpoint and device index. Never clears third-party diverts.
    public func recoverUnrecoveredDiverts(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPDivertStaleRecoveryResult {
        let expected = generation
        return try await perform(
            kind: .divertRestore,
            target: "divert.recover-stale endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: false,
            describe: { (result: HIDPPDivertStaleRecoveryResult) in
                switch result {
                case .nonePending:
                    "none-pending"
                case let .recovered(receipts):
                    "recovered=\(receipts.count)"
                case let .heldByLiveLease(ownerPID):
                    "held-by-pid=\(ownerPID)"
                case .notVerifiable:
                    "not-verifiable"
                }
            }
        ) {
            let feature = try self.reprogFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            )
            let endpoint = try self.endpoint(id: endpointID)
            let stateStore = HIDPPDivertStateStore(directory: self.divertStateDirectory)
            let leaseStore = HIDPPDivertLeaseStore(directory: self.divertLeaseDirectory)
            return try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
                endpoint: endpoint.identity,
                deviceIndex: deviceIndex,
                feature: feature,
                stateStore: stateStore,
                leaseStore: leaseStore,
                beforeWrite: {
                    try await self.ensureRunning(expected, requiresWritePermission: false)
                }
            )
        }
    }

    public func divertSnapshot(
        sessionID: UUID
    ) async throws -> HIDPPDivertSessionSnapshot {
        guard let session = divertSessions[sessionID] else {
            throw HIDPPManagerError.divertSessionNotFound(sessionID)
        }
        return await session.snapshot
    }

    /// Starts non-destructive HID++ `0x8110` (`MOUSE_BUTTON_SPY`) observation
    /// for one exact endpoint/device/control set (e.g. G502 LIGHTSPEED).
    public func startMouseButtonSpy(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        controlIDs: Set<UInt16>,
        profileID: UUID,
        profileVersion: UInt64,
        expectedDeviceName: String? = nil,
        onIntent: @escaping @Sendable (MouseIntentEvent) -> Void,
        onOverflow: (@Sendable (String) -> Void)? = nil,
        beforeDeviceWrite: @escaping @MainActor @Sendable () throws -> Void = {}
    ) async throws -> HIDPPManagerButtonSpyReceipt {
        let expected = generation
        let result = try await perform(
            kind: .buttonSpyStart,
            target: "buttonSpy.start endpoint=\(endpointID.uuidString) device=\(deviceIndex.rawValue)",
            endpointID: endpointID,
            deviceIndex: deviceIndex,
            requiresWritePermission: true,
            describe: { (receipt: HIDPPManagerButtonSpyReceipt) in
                "buttons=\(receipt.buttonCount) controls=\(receipt.controlIDs.count)"
            }
        ) {
            let manager = self
            guard self.buttonSpySessions.count < 8 else {
                throw HIDPPManagerError.deviceCapacity
            }
            guard !self.buttonSpyStatuses.contains(where: {
                $0.endpointID == endpointID && $0.deviceIndex == deviceIndex
            }) else {
                throw HIDPPManagerError.buttonSpyUnavailable
            }

            let feature = try self.mouseButtonSpyFeature(
                endpointID: endpointID,
                deviceIndex: deviceIndex
            )
            let endpoint = try self.endpoint(id: endpointID)
            if let expectedDeviceName,
               try await endpoint.makeDeviceSession(deviceIndex: deviceIndex).deviceName() != expectedDeviceName {
                throw HIDPPManagerError.deviceNameChanged
            }

            let spyID = UUID()
            let session = try HIDPPMouseButtonSpySession(
                sessionID: spyID,
                feature: feature,
                controlIDs: controlIDs,
                eventBuilder: Self.rawMouseIntentEventBuilder(
                    profileID: profileID,
                    profileVersion: profileVersion
                ),
                onEvent: onIntent,
                onOverflow: { [weak manager] message in
                    Task { @MainActor in
                        manager?.handleButtonSpyOverflow(
                            message,
                            sessionID: spyID,
                            automaticallyStop: onOverflow == nil
                        )
                    }
                    onOverflow?(message)
                }
            )

            let buttonCount = try await session.start {
                try await self.ensureRunning(expected, requiresWritePermission: true)
                try await beforeDeviceWrite()
            }

            guard self.generation == expected, self.state == .running else {
                try? await session.stop()
                throw HIDPPManagerError.staleGeneration(
                    expected: expected,
                    actual: self.generation
                )
            }
            guard !endpoint.isClosed else {
                session.abandonSynchronously()
                throw HIDPPIOError.closed
            }

            let monitored = session.monitoredControls.sorted()
            self.buttonSpySessions[spyID] = session
            self.buttonSpyStatuses.removeAll { $0.id == spyID }
            self.buttonSpyStatuses.append(
                HIDPPManagerButtonSpyStatus(
                    id: spyID,
                    endpointID: endpointID,
                    deviceIndex: deviceIndex,
                    buttonCount: buttonCount,
                    controlIDs: monitored,
                    isActive: true,
                    lastError: nil
                )
            )
            return HIDPPManagerButtonSpyReceipt(
                generation: expected,
                sessionID: spyID,
                buttonCount: buttonCount,
                controlIDs: monitored
            )
        }
        return result
    }

    public func stopMouseButtonSpy(sessionID: UUID) async throws {
        guard let session = buttonSpySessions[sessionID],
              let status = buttonSpyStatuses.first(where: { $0.id == sessionID })
        else {
            throw HIDPPManagerError.buttonSpySessionNotFound(sessionID)
        }
        _ = try await perform(
            kind: .buttonSpyStop,
            target: "buttonSpy.stop session=\(sessionID.uuidString)",
            endpointID: status.endpointID,
            deviceIndex: status.deviceIndex,
            requiresWritePermission: false,
            describe: { (_: Bool) in "stopped" }
        ) {
            self.buttonSpySessions.removeValue(forKey: sessionID)
            self.buttonSpyStatuses.removeAll { $0.id == sessionID }
            try await session.stop()
            return true
        }
    }

    nonisolated private static func rawMouseIntentEventBuilder(
        profileID: UUID,
        profileVersion: UInt64
    ) -> @Sendable (UInt16, HIDPPDivertPhase) -> MouseIntentEvent? {
        { controlID, phase in
            let mousePhase: MouseIntentPhase
            switch phase {
            case .down: mousePhase = .down
            case .up: mousePhase = .up
            case .cancel: mousePhase = .cancel
            }
            return try? MouseIntentEvent(
                profileID: profileID,
                profileVersion: profileVersion,
                controlID: controlID,
                phase: mousePhase
            )
        }
    }

    private func handleButtonSpyOverflow(_ message: String, sessionID: UUID, automaticallyStop: Bool) {
        lastError = message
        if let index = buttonSpyStatuses.firstIndex(where: { $0.id == sessionID }) {
            let old = buttonSpyStatuses[index]
            buttonSpyStatuses[index] = HIDPPManagerButtonSpyStatus(
                id: old.id,
                endpointID: old.endpointID,
                deviceIndex: old.deviceIndex,
                buttonCount: old.buttonCount,
                controlIDs: old.controlIDs,
                isActive: false,
                lastError: message
            )
        }
        onFailure(HIDPPManagerError.divertOverflow(message))
        notify()
        guard automaticallyStop else { return }
        Task { @MainActor [weak self] in
            try? await self?.stopMouseButtonSpy(sessionID: sessionID)
        }
    }

    nonisolated private static func mouseIntentEventBuilder(
        profileID: UUID,
        profileVersion: UInt64
    ) -> @Sendable (HIDPPControlID, HIDPPDivertPhase) -> MouseIntentEvent? {
        { control, phase in
            let mousePhase: MouseIntentPhase
            switch phase {
            case .down: mousePhase = .down
            case .up: mousePhase = .up
            case .cancel: mousePhase = .cancel
            }
            return try? MouseIntentEvent(
                profileID: profileID,
                profileVersion: profileVersion,
                controlID: control.rawValue,
                phase: mousePhase
            )
        }
    }

    private func writeDivertManifest(
        _ manifest: HIDPPDivertRecoveryManifest
    ) throws -> String {
        do {
            return try HIDPPDivertStateStore(directory: divertStateDirectory)
                .write(manifest).path
        } catch {
            throw HIDPPManagerError.divertManifestWriteFailed(
                String(describing: error)
            )
        }
    }

    private func writeDivertRecoveryReceipt(_ receipt: HIDPPDivertRecoveryReceipt) {
        guard !receipt.manifestPath.isEmpty else { return }
        _ = try? HIDPPDivertStateStore(directory: divertStateDirectory)
            .writeReceipt(receipt, nextTo: URL(fileURLWithPath: receipt.manifestPath))
    }

    private func handleDivertOverflow(_ message: String, sessionID: UUID, automaticallyRestore: Bool) {
        lastError = message
        updateDivertStatus(
            sessionID: sessionID,
            state: .failed(message),
            error: message
        )
        onFailure(HIDPPManagerError.divertOverflow(message))
        notify()
        guard automaticallyRestore else { return }
        Task { @MainActor [weak self] in
            _ = try? await self?.restoreDivert(sessionID: sessionID)
        }
    }

    private func updateDivertStatus(
        sessionID: UUID,
        state: HIDPPDivertSessionState,
        error: String?
    ) {
        guard let index = divertStatuses.firstIndex(where: { $0.id == sessionID }) else {
            return
        }
        let old = divertStatuses[index]
        divertStatuses[index] = HIDPPManagerDivertStatus(
            id: old.id,
            endpointID: old.endpointID,
            deviceIndex: old.deviceIndex,
            controlIDs: old.controlIDs,
            state: state,
            manifestPath: old.manifestPath,
            developmentOnly: old.developmentOnly,
            lastError: error
        )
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

    private func reprogFeature(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> HIDPPReprogControlsFeature {
        let (session, capabilities) = try deviceSession(
            endpointID: endpointID,
            deviceIndex: deviceIndex
        )
        guard let feature = HIDPPReprogControlsFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            capabilities: capabilities
        ) else {
            throw HIDPPManagerError.featureUnavailable(
                .reprogrammableControlsV4
            )
        }
        return feature
    }

    private func mouseButtonSpyFeature(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex
    ) throws -> HIDPPMouseButtonSpyFeature {
        let (session, capabilities) = try deviceSession(
            endpointID: endpointID,
            deviceIndex: deviceIndex
        )
        guard let feature = HIDPPMouseButtonSpyFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            capabilities: capabilities
        ) else {
            throw HIDPPManagerError.featureUnavailable(
                .mouseButtonSpy
            )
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
        endpoint.onFailure = { [weak self, weak endpoint] message in
            guard let self, let endpoint else { return }
            self.lastError = message
            if endpoint.isClosed { self.removeEndpoint(id: id) }
            else { self.notify() }
        }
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
        wheelModes.forget(endpoint: id)
        abandonDivertSessions(endpointID: id)
        abandonButtonSpySessions(endpointID: id)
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
        wheelModes.forget()
        divertSessions.removeAll(keepingCapacity: false)
        divertStatuses.removeAll(keepingCapacity: false)
        buttonSpySessions.removeAll(keepingCapacity: false)
        buttonSpyStatuses.removeAll(keepingCapacity: false)
        endpointObjects.removeAll(keepingCapacity: false)
        endpointIDs.removeAll(keepingCapacity: false)
        sessions.removeAll(keepingCapacity: false)
        capabilitiesByDevice.removeAll(keepingCapacity: false)
        deviceStatusIDs.removeAll(keepingCapacity: false)
        endpoints.removeAll(keepingCapacity: false)
        devices.removeAll(keepingCapacity: false)
        receivers.removeAll(keepingCapacity: false)
    }

    private func abandonAllDivertSessions() {
        for session in divertSessions.values {
            session.abandonSynchronously()
        }
        divertSessions.removeAll(keepingCapacity: false)
        divertStatuses.removeAll(keepingCapacity: false)
    }

    private func abandonDivertSessions(endpointID: UUID) {
        let ids = divertStatuses
            .filter { $0.endpointID == endpointID }
            .map(\.id)
        for id in ids {
            divertSessions[id]?.abandonSynchronously()
            divertSessions.removeValue(forKey: id)
        }
        divertStatuses.removeAll { $0.endpointID == endpointID }
    }

    private func abandonAllButtonSpySessions() {
        for session in buttonSpySessions.values {
            session.abandonSynchronously()
        }
        buttonSpySessions.removeAll(keepingCapacity: false)
        buttonSpyStatuses.removeAll(keepingCapacity: false)
    }

    private func abandonButtonSpySessions(endpointID: UUID) {
        let ids = buttonSpyStatuses
            .filter { $0.endpointID == endpointID }
            .map(\.id)
        for id in ids {
            buttonSpySessions[id]?.abandonSynchronously()
            buttonSpySessions.removeValue(forKey: id)
        }
        buttonSpyStatuses.removeAll { $0.endpointID == endpointID }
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
