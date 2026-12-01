import AppKit
import Darwin
import DeskFuseCore
import Foundation

enum HelperError: Error, CustomStringConvertible, Sendable {
    case endpointNotFound(String)
    case endpointAmbiguous(String)
    case missingDeviceIndex
    case notHIDPP2(UInt8, UInt8)
    case featureUnavailable
    case controlNotFound(HIDPPControlID)
    case leaseHeld(String?)
    case leaseMissing
    case leaseMissingManifest
    case noRecovery
    case invalidArguments(String)
    case parentExited
    case heartbeatTimeout
    case cancelled
    case io(String)
    case restorePending

    var description: String {
        switch self {
        case let .endpointNotFound(summary):
            return "no exact HID++ endpoint matched (\(summary))"
        case let .endpointAmbiguous(summary):
            return "multiple HID++ endpoints matched; pass an exact selector (\(summary))"
        case .missingDeviceIndex:
            return "missing --device; this helper never guesses a receiver slot"
        case let .notHIDPP2(major, minor):
            return "device is not HID++ 2.0 (protocol \(major).\(minor))"
        case .featureUnavailable:
            return "REPROG_CONTROLS_V4 (0x1b04) is not available"
        case let .controlNotFound(control):
            return "control \(control) is not in the device control table"
        case let .leaseHeld(detail):
            return "a Divert lease already exists; run --recover first (\(detail ?? "unreadable lease"))"
        case .leaseMissing:
            return "no Divert lease exists for this endpoint"
        case .leaseMissingManifest:
            return "the lease has no manifest path"
        case .noRecovery:
            return "no recovery is pending"
        case let .invalidArguments(detail):
            return "invalid arguments: \(detail)"
        case .parentExited:
            return "the parent process is gone"
        case .heartbeatTimeout:
            return "the lease heartbeat expired"
        case .cancelled:
            return "cancelled"
        case let .io(detail):
            return "I/O error: \(detail)"
        case .restorePending:
            return "restore is pending or unverified; the lease was kept"
        }
    }
}

@MainActor
final class HelperCoordinator {
    private let arguments: HelperArguments
    private let discovery = HIDPPHIDDiscovery()
    private let leaseStore: HIDPPDivertLeaseStore
    private let stateStore: HIDPPDivertStateStore

    private var endpoint: HIDPPHIDEndpoint?
    private var feature: HIDPPReprogControlsFeature?
    private var divertSession: HIDPPDivertSession<MouseIntentEvent>?
    private var lease: HIDPPDivertLeaseHandle?
    private var manifestURL: URL?
    private var lastHeartbeat = Date()
    private var isArmed = false
    private var isArming = false
    private var isShuttingDown = false
    private var watchdogTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?

    init(arguments: HelperArguments) {
        self.arguments = arguments
        leaseStore = HIDPPDivertLeaseStore(directory: arguments.leaseDirectory)
        stateStore = HIDPPDivertStateStore(directory: arguments.stateDirectory)
    }

    func run() async throws {
        discovery.onEndpointRemoved = { [weak self] endpoint in
            self?.endpointRemoved(endpoint)
        }
        discovery.onFailure = { message in
            HelperOutput.error("discovery: \(message)")
        }

        do {
            try discovery.start()
        } catch {
            throw HelperError.io("IOHIDManager start failed: \(error)")
        }
        defer { stopRuntime() }

        switch arguments.mode {
        case .inspect:
            try await runInspect()
        case .devApply:
            try await runDevApply()
        case .recover:
            try await runRecover()
        }
    }

    private func runInspect() async throws {
        let endpoint = try await waitForEndpoint()
        self.endpoint = endpoint
        HelperOutput.event("endpoint", endpointFields(endpoint))
        guard let deviceIndex = arguments.deviceIndex else {
            throw HelperError.missingDeviceIndex
        }
        let feature = try await attach(
            endpoint: endpoint,
            deviceIndex: deviceIndex
        )
        self.feature = feature
        HelperOutput.event(
            "device",
            [
                "deviceIndex": Int(deviceIndex.rawValue),
                "featureIndex": Int(feature.featureIndex.rawValue),
                "featureVersion": Int(feature.featureVersion),
            ]
        )
        _ = try await printControlTable(feature: feature)
    }

    private func runDevApply() async throws {
        guard let deviceIndex = arguments.deviceIndex else {
            throw HelperError.missingDeviceIndex
        }
        guard let profileID = arguments.profileID,
              let profileVersion = arguments.profileVersion,
              !arguments.controlIDs.isEmpty
        else {
            throw HelperError.invalidArguments(
                "--dev-apply needs --profile-id, --profile-version and --cid"
            )
        }

        let endpoint = try await waitForEndpoint()
        self.endpoint = endpoint
        HelperOutput.event("endpoint", endpointFields(endpoint))
        let feature = try await attach(
            endpoint: endpoint,
            deviceIndex: deviceIndex
        )
        self.feature = feature
        HelperOutput.event(
            "device",
            [
                "deviceIndex": Int(deviceIndex.rawValue),
                "featureIndex": Int(feature.featureIndex.rawValue),
                "featureVersion": Int(feature.featureVersion),
            ]
        )
        let controls = try await printControlTable(feature: feature)
        let requested = Set(arguments.controlIDs)
        for controlID in requested.sorted() {
            guard controls.contains(where: { $0.controlID == controlID }) else {
                throw HelperError.controlNotFound(controlID)
            }
        }

        let gate = try HIDPPDivertWriteGate.development(
            reason: "explicit --dev-apply; no hardware recovery evidence"
        )
        let request = HIDPPDivertArmRequest(
            controlIDs: requested,
            profileID: profileID,
            profileVersion: profileVersion,
            gate: gate,
            allowDevelopmentGate: true
        )
        let coordinator = self
        let session = try HIDPPDivertSession(
            channel: feature.channel,
            endpointIdentity: endpoint.identity,
            deviceIndex: deviceIndex,
            feature: feature,
            request: request,
            eventBuilder: Self.mouseIntentEventBuilder(
                profileID: profileID,
                profileVersion: profileVersion
            ),
            onEvent: { event in
                HelperOutput.event("intent", Self.intentFields(event))
            },
            onRawXY: { dx, dy in
                HelperOutput.event(
                    "rawXY",
                    ["dx": Int(dx), "dy": Int(dy)]
                )
            },
            onOverflow: { [weak coordinator] message in
                HelperOutput.error("notification overflow: \(message)")
                Task { @MainActor in
                    await coordinator?.finish(reason: .watchdogTimeout)
                }
            }
        )
        divertSession = session
        HelperOutput.event(
            "waiting-for-arm",
            [
                "controls": requested.sorted().map { Int($0.rawValue) },
                "leaseTimeoutSeconds": arguments.leaseTimeout,
                "hint": "type arm to write; heartbeat before the timeout; stop to restore and exit",
            ]
        )
        startWatchdog()
        startSleepObserver()
        await runControlLoop()
    }

    private func runRecover() async throws {
        let manifestURL: URL
        if let path = arguments.manifestPath {
            manifestURL = URL(fileURLWithPath: path)
        } else {
            let endpoint = try await waitForEndpoint()
            self.endpoint = endpoint
            let record = HIDPPDivertEndpointRecord(identity: endpoint.identity)
            guard let lease = try leaseStore.load(for: record) else {
                throw HelperError.noRecovery
            }
            guard let path = lease.manifestPath
                    ?? stateStore.findManifest(leaseID: lease.leaseID)?.path
            else {
                throw HelperError.leaseMissingManifest
            }
            manifestURL = URL(fileURLWithPath: path)
        }

        let manifest = try stateStore.read(manifestURL)
        let endpoint: HIDPPHIDEndpoint
        if arguments.endpointRegistryID != nil || arguments.endpointSerial != nil {
            endpoint = try await waitForEndpoint()
            guard Self.matches(endpoint.identity, manifest.endpoint) else {
                throw HelperError.endpointNotFound(
                    "selected endpoint does not match the manifest"
                )
            }
        } else {
            endpoint = try await waitForEndpoint(matching: manifest.endpoint)
        }
        self.endpoint = endpoint
        if let existing = try? leaseStore.load(for: manifest.endpoint),
           existing.ownerPID != getpid(),
           Self.processIsAlive(existing.ownerPID)
        {
            throw HelperError.leaseHeld(
                "owner pid \(existing.ownerPID) is still alive; stop it before recovery"
            )
        }
        let lock = try leaseStore.acquireRecoveryLock(for: manifest.endpoint)
        defer { lock.release() }

        let feature = try await attach(
            endpoint: endpoint,
            deviceIndex: HIDPPDeviceIndex(manifest.deviceIndex)
        )
        let receipt = try await HIDPPDivertRecovery().recover(
            manifest: manifest,
            manifestPath: manifestURL.path,
            feature: feature
        )
        let receiptURL = try? stateStore.writeReceipt(
            receipt,
            nextTo: manifestURL
        )
        HelperOutput.event(
            "recovery",
            [
                "manifest": manifestURL.path,
                "restored": receipt.restored,
                "receipt": receiptURL?.path ?? "",
                "results": receipt.results.map {
                    [
                        "cid": Int($0.controlID),
                        "outcome": $0.outcome.rawValue,
                        "detail": $0.detail ?? "",
                    ]
                },
            ]
        )

        if let lease = try? leaseStore.openExisting(for: manifest.endpoint) {
            var record = lease.record
            record.manifestPath = manifestURL.path
            record.phase = receipt.restored ? .restored : .restorePending
            try? lease.update(record)
            lease.release(removeFile: receipt.restored)
        } else if receipt.restored {
            // A corrupt lease cannot be opened for update, but the manifest
            // endpoint was verified and every control read back clear. Removing
            // the stale lock is safe here.
            try? FileManager.default.removeItem(
                at: leaseStore.leaseURL(for: manifest.endpoint)
            )
        }
        guard receipt.restored else {
            throw HelperError.restorePending
        }
    }

    private func runControlLoop() async {
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                if isShuttingDown { return }
                let command = line
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                switch command {
                case "":
                    continue
                case "arm":
                    do {
                        try await arm()
                    } catch {
                        HelperOutput.error(
                            "arm failed: \(error); restart the helper before retrying"
                        )
                    }
                case "stop", "quit":
                    await finish(reason: .explicitStop)
                    return
                case "heartbeat":
                    lastHeartbeat = Date()
                    HelperOutput.event("heartbeat")
                case "status":
                    await printStatus()
                default:
                    HelperOutput.error("unknown command: \(command)")
                }
            }
        } catch {
            HelperOutput.error("stdin read failed: \(error)")
        }
        await finish(reason: .parentExit)
    }

    private func arm() async throws {
        guard !isArmed, !isArming else {
            HelperOutput.event("already-armed")
            return
        }
        isArming = true
        defer { isArming = false }
        guard let session = divertSession,
              let endpoint,
              let deviceIndex = arguments.deviceIndex
        else {
            throw HelperError.invalidArguments("session is not ready")
        }

        if let expected = arguments.expectedDeviceName {
            let observed = try await endpoint.makeDeviceSession(deviceIndex: deviceIndex).deviceName()
            guard observed == expected, !isShuttingDown else {
                throw HelperError.invalidArguments("mouse in the selected slot changed before arming")
            }
        }

        let endpointRecord = HIDPPDivertEndpointRecord(identity: endpoint.identity)
        let leaseRecord = HIDPPDivertLeaseRecord(
            leaseID: session.sessionID,
            ownerPID: getpid(),
            endpoint: endpointRecord,
            deviceIndex: deviceIndex.rawValue,
            controls: Array(Set(arguments.controlIDs)).sorted()
        )
        do {
            lease = try leaseStore.acquire(leaseRecord)
        } catch {
            if case let HIDPPDivertLeaseError.held(existing) = error {
                throw HelperError.leaseHeld(
                    existing.map { "\($0.phase.rawValue) pid=\($0.ownerPID)" }
                )
            }
            throw HelperError.io("lease acquire failed: \(error)")
        }
        lastHeartbeat = Date()

        do {
            let receipt = try await session.arm(
                beforeManifestWrite: { [weak self] manifest in
                    guard let self else { throw HelperError.cancelled }
                    return try await self.recordManifest(manifest)
                },
                beforeDeviceWrite: { [weak self] in
                    guard let self else { throw HelperError.cancelled }
                    try await self.checkHeartbeatAndParent()
                }
            )
            guard !isShuttingDown else {
                let restore = try? await session.restore(reason: .parentExit)
                if let lease {
                    if restore?.restored == true {
                        lease.release()
                    } else {
                        var record = lease.record
                        record.phase = .restorePending
                        try? lease.update(record)
                        lease.release(removeFile: false)
                    }
                    self.lease = nil
                }
                throw HelperError.cancelled
            }
            guard let lease else {
                throw HelperError.leaseMissing
            }
            var record = lease.record
            record.phase = .armed
            record.manifestPath = receipt.manifestPath
            try lease.update(record)
            isArmed = true
            HelperOutput.event(
                "armed",
                [
                    "session": receipt.sessionID.uuidString,
                    "manifest": receipt.manifestPath,
                    "controls": receipt.controls.map {
                        Int($0.controlID.rawValue)
                    },
                    "developmentOnly": receipt.developmentOnly,
                ]
            )
        } catch {
            let snapshot = await session.snapshot
            let restore = try? await session.restore(reason: .armFailure)
            if snapshot.manifestPath == nil, snapshot.state == .idle {
                // No manifest was written and no device write occurred.
                lease?.release()
                lease = nil
            } else if let restore, restore.restored {
                lease?.release()
                lease = nil
            } else if let lease {
                var record = lease.record
                record.phase = .restorePending
                try? lease.update(record)
                lease.release(removeFile: false)
                self.lease = nil
            }
            throw error
        }
    }

    private func recordManifest(
        _ manifest: HIDPPDivertRecoveryManifest
    ) throws -> String {
        guard let lease else { throw HelperError.leaseMissing }
        let url = try stateStore.write(manifest)
        var record = lease.record
        record.manifestPath = url.path
        record.phase = .preparing
        try lease.update(record)
        manifestURL = url
        HelperOutput.event(
            "manifest",
            [
                "path": url.path,
                "controls": manifest.controls.map {
                    Int($0.controlID.rawValue)
                },
            ]
        )
        return url.path
    }

    private func checkHeartbeatAndParent() throws {
        guard !isShuttingDown else { throw HelperError.cancelled }
        if let pid = arguments.parentPID, !Self.processIsAlive(pid) {
            throw HelperError.parentExited
        }
        guard Date().timeIntervalSince(lastHeartbeat) <= arguments.leaseTimeout else {
            throw HelperError.heartbeatTimeout
        }
        try Task.checkCancellation()
    }

    private func finish(reason: HIDPPDivertRestoreReason) async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        watchdogTask?.cancel()
        sleepTask?.cancel()

        var restored = true
        if let session = divertSession,
           isArming || isArmed || manifestURL != nil
        {
            do {
                let receipt = try await session.restore(reason: reason)
                // An in-flight arm may still have a write on the wire. Keep the
                // lease unless arming has finished, so a later --recover sees
                // the final state instead of trusting a pre-write snapshot.
                restored = receipt.restored && !isArming
                if let recovery = receipt.recovery,
                   let url = manifestURL
                {
                    _ = try? stateStore.writeReceipt(recovery, nextTo: url)
                }
                HelperOutput.event("restore", restoreFields(receipt))
            } catch {
                restored = false
                HelperOutput.error("restore failed: \(error)")
            }
        }

        if let lease {
            if restored {
                lease.release()
            } else {
                var record = lease.record
                record.phase = .restorePending
                try? lease.update(record)
                lease.release(removeFile: false)
            }
            self.lease = nil
        }

        let needsRestore = isArmed || manifestURL != nil
        stopRuntime()
        exit(needsRestore ? (restored ? 0 : 3) : 0)
    }

    private func printStatus() async {
        guard let session = divertSession else {
            HelperOutput.event("status", ["state": "idle"])
            return
        }
        let snapshot = await session.snapshot
        HelperOutput.event(
            "status",
            [
                "state": stateDescription(snapshot.state),
                "manifest": snapshot.manifestPath ?? "",
                "controls": snapshot.controlIDs.map { Int($0.rawValue) },
                "developmentOnly": snapshot.developmentOnly,
                "active": snapshot.notification.isActive,
                "pressed": snapshot.notification.pressedControls
                    .sorted()
                    .map { Int($0.rawValue) },
                "buttonReports": String(snapshot.notification.buttonReports),
                "rawXYReports": String(snapshot.notification.rawXYReports),
                "droppedRawXYReports": String(
                    snapshot.notification.droppedRawXYReports
                ),
                "ignoredForeignControls": String(
                    snapshot.notification.ignoredForeignControls
                ),
                "overflowed": snapshot.notification.overflowed,
            ]
        )
    }

    private func endpointRemoved(_ removed: HIDPPHIDEndpoint) {
        guard !isShuttingDown, let endpoint, endpoint === removed else { return }
        HelperOutput.error("selected endpoint was removed")
        Task { @MainActor [weak self] in
            await self?.finish(reason: .endpointRemoved)
        }
    }

    private func startWatchdog() {
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !self.isShuttingDown else { return }
                if let pid = self.arguments.parentPID,
                   !Self.processIsAlive(pid)
                {
                    await self.finish(reason: .parentExit)
                    return
                }
                if self.isArmed,
                   Date().timeIntervalSince(self.lastHeartbeat)
                    > self.arguments.leaseTimeout
                {
                    HelperOutput.error("lease heartbeat expired")
                    await self.finish(reason: .watchdogTimeout)
                    return
                }
            }
        }
    }

    private func startSleepObserver() {
        sleepTask = Task { @MainActor [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.willSleepNotification
            ) {
                guard let self, !self.isShuttingDown else { return }
                HelperOutput.error("system sleep; restoring")
                await self.finish(reason: .systemSleep)
                return
            }
        }
    }

    private func stopRuntime() {
        isShuttingDown = true
        watchdogTask?.cancel()
        watchdogTask = nil
        sleepTask?.cancel()
        sleepTask = nil
        discovery.stop()
    }

    private func attach(
        endpoint: HIDPPHIDEndpoint,
        deviceIndex: HIDPPDeviceIndex
    ) async throws -> HIDPPReprogControlsFeature {
        let session = endpoint.makeDeviceSession(deviceIndex: deviceIndex)
        let version = try await session.protocolVersion()
        guard version.isHIDPP2 else {
            throw HelperError.notHIDPP2(version.major, version.minor)
        }
        let root = HIDPPRootFeature(
            channel: session.channel,
            deviceIndex: deviceIndex
        )
        let lookup = try await root.lookup(.reprogrammableControlsV4)
        guard let info = lookup.feature else {
            throw HelperError.featureUnavailable
        }
        return try HIDPPReprogControlsFeature(
            channel: session.channel,
            deviceIndex: deviceIndex,
            info: info
        )
    }

    private func printControlTable(
        feature: HIDPPReprogControlsFeature
    ) async throws -> [HIDPPReprogControlInfo] {
        let controls = try await feature.controls()
        HelperOutput.event("controls", ["count": controls.count])
        for info in controls {
            let reporting: HIDPPReprogReportingState? = try? await feature
                .reporting(for: info.controlID)
            HelperOutput.event("control", controlFields(info, reporting: reporting))
        }
        return controls
    }

    private func waitForEndpoint() async throws -> HIDPPHIDEndpoint {
        let deadline = Date().addingTimeInterval(arguments.discoveryTimeout)
        while Date() < deadline {
            if let selected = selectEndpoint() {
                return selected
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw HelperError.endpointNotFound(endpointSummary())
    }

    private func waitForEndpoint(
        matching record: HIDPPDivertEndpointRecord
    ) async throws -> HIDPPHIDEndpoint {
        let deadline = Date().addingTimeInterval(arguments.discoveryTimeout)
        while Date() < deadline {
            let matches = discovery.endpoints.filter {
                Self.matches($0.identity, record)
            }
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw HelperError.endpointAmbiguous(
                    "manifest endpoint matched \(matches.count) interfaces"
                )
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw HelperError.endpointNotFound(
            "manifest endpoint \(record.product)"
        )
    }

    private func selectEndpoint() -> HIDPPHIDEndpoint? {
        if let registryID = arguments.endpointRegistryID {
            let matches = discovery.endpoints.filter {
                $0.identity.registryID == registryID
            }
            return matches.count == 1 ? matches[0] : nil
        }
        if let serial = arguments.endpointSerial {
            let matches = discovery.endpoints.filter {
                $0.identity.serialNumber == serial
            }
            return matches.count == 1 ? matches[0] : nil
        }
        return discovery.endpoints.count == 1 ? discovery.endpoints[0] : nil
    }

    private func endpointSummary() -> String {
        guard !discovery.endpoints.isEmpty else {
            return "none discovered"
        }
        return discovery.endpoints.map { endpoint in
            let registry = endpoint.identity.registryID.map(String.init) ?? "-"
            let serial = endpoint.identity.serialNumber ?? "-"
            return "\(endpoint.identity.product)[registry=\(registry) serial=\(serial)]"
        }
        .joined(separator: ", ")
    }

    private func endpointFields(_ endpoint: HIDPPHIDEndpoint) -> [String: Any] {
        [
            "registryID": endpoint.identity.registryID.map(String.init) ?? "",
            "vendorID": Int(endpoint.identity.vendorID),
            "productID": Int(endpoint.identity.productID),
            "product": endpoint.identity.product,
            "serial": endpoint.identity.serialNumber ?? "",
            "locationID": String(endpoint.identity.locationID),
        ]
    }

    private func controlFields(
        _ info: HIDPPReprogControlInfo,
        reporting: HIDPPReprogReportingState?
    ) -> [String: Any] {
        var fields: [String: Any] = [
            "index": Int(info.index),
            "cid": Int(info.controlID.rawValue),
            "cidHex": info.controlID.description,
            "task": Int(info.taskID),
            "flags": String(format: "0x%04x", info.flags.rawValue),
            "divertable": info.flags.isDivertable,
            "virtual": info.flags.isVirtual,
            "persistent": info.flags.isPersistentlyDivertable,
            "rawXY": info.flags.supportsRawXY,
        ]
        if let reporting {
            fields["diverted"] = reporting.isDiverted
            fields["reporting"] = String(
                format: "0x%04x",
                reporting.flags.rawValue
            )
            fields["remap"] = reporting.remap?.description ?? ""
        }
        return fields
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

    nonisolated private static func intentFields(
        _ event: MouseIntentEvent
    ) -> [String: Any] {
        [
            "profile": event.profileID.uuidString,
            "version": String(event.profileVersion),
            "cid": Int(event.controlID),
            "phase": phaseName(event.phase),
            "dx": event.deltaX,
            "dy": event.deltaY,
        ]
    }

    nonisolated private static func phaseName(
        _ phase: MouseIntentPhase
    ) -> String {
        switch phase {
        case .down: "down"
        case .up: "up"
        case .gesture: "gesture"
        case .cancel: "cancel"
        }
    }

    private func restoreFields(
        _ receipt: HIDPPDivertRestoreReceipt
    ) -> [String: Any] {
        [
            "session": receipt.sessionID.uuidString,
            "reason": receipt.reason.rawValue,
            "restored": receipt.restored,
            "detail": receipt.detail ?? "",
            "results": receipt.recovery?.results.map {
                [
                    "cid": Int($0.controlID),
                    "outcome": $0.outcome.rawValue,
                    "detail": $0.detail ?? "",
                ]
            } ?? [],
        ]
    }

    private func stateDescription(
        _ state: HIDPPDivertSessionState
    ) -> String {
        switch state {
        case .idle: "idle"
        case .armed: "armed"
        case .restoring: "restoring"
        case .restored: "restored"
        case let .failed(detail): "failed: \(detail)"
        case .abandoned: "abandoned"
        }
    }

    private static func matches(
        _ identity: HIDPPHIDEndpointIdentity,
        _ record: HIDPPDivertEndpointRecord
    ) -> Bool {
        if let serial = record.serialNumber, !serial.isEmpty {
            return identity.serialNumber == serial
                && identity.vendorID == record.vendorID
                && identity.productID == record.productID
        }
        if let registry = record.registryID,
           let endpointRegistry = identity.registryID
        {
            return registry == endpointRegistry
        }
        return identity.vendorID == record.vendorID
            && identity.productID == record.productID
            && identity.locationID == record.locationID
    }

    private static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
