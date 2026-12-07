@testable import DeskFuseCore
import Darwin
import Foundation
import Testing

private final class SimulatedMXMouse: @unchecked Sendable {
    struct ControlState {
        let info: HIDPPReprogControlInfo
        var flags: HIDPPReprogReportingFlags
        var remap: HIDPPControlID?
    }

    private let lock = NSLock()
    private var controls: [HIDPPControlID: ControlState]
    private let orderedIDs: [HIDPPControlID]
    let deviceIndex: HIDPPDeviceIndex
    let featureIndex: HIDPPFeatureIndex
    var failNextSetControl: HIDPPControlID?
    var failAllReads = false
    private(set) var sentReports: [HIDPPReport] = []
    private(set) var setCallCount = 0

    init(
        deviceIndex: HIDPPDeviceIndex = HIDPPDeviceIndex(1),
        featureIndex: HIDPPFeatureIndex = HIDPPFeatureIndex(5),
        controlIDs: [UInt16] = [0x00C3, 0x00C4]
    ) {
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        var table: [HIDPPControlID: ControlState] = [:]
        var ids: [HIDPPControlID] = []
        for (idx, raw) in controlIDs.enumerated() {
            let cid = HIDPPControlID(rawValue: raw)!
            ids.append(cid)
            table[cid] = ControlState(
                info: HIDPPReprogControlInfo(
                    index: UInt8(idx),
                    controlID: cid,
                    taskID: raw,
                    flags: [.mouse, .reprogrammable, .divertable],
                    position: 0,
                    group: 1,
                    groupMask: 1
                ),
                flags: [],
                remap: nil
            )
        }
        self.controls = table
        self.orderedIDs = ids
    }

    func setHardwareState(
        _ cid: HIDPPControlID,
        flags: HIDPPReprogReportingFlags,
        remap: HIDPPControlID? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        controls[cid]?.flags = flags
        controls[cid]?.remap = remap
    }

    func isDiverted(_ cid: HIDPPControlID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return controls[cid]?.flags.isDiverted ?? false
    }

    func resetCounters() {
        lock.lock()
        defer { lock.unlock() }
        sentReports.removeAll()
        setCallCount = 0
    }

    func makeChannelAndFeature() throws -> (HIDPPTransactionChannel, HIDPPReprogControlsFeature) {
        let channelRef = Mutex<HIDPPTransactionChannel?>(nil)
        let sender = HIDPPReportSender { [weak self] report in
            guard let self else { return }
            let reply = self.handle(report)
            if let reply, let channel = channelRef.withLock({ $0 }) {
                await channel.receive(reply)
            }
        }
        let channel = HIDPPTransactionChannel(sender: sender)
        channelRef.withLock { $0 = channel }
        let info = HIDPPFeatureInfo(
            id: .reprogrammableControlsV4,
            index: featureIndex,
            type: 0,
            version: 4
        )
        let feature = try HIDPPReprogControlsFeature(
            channel: channel,
            deviceIndex: deviceIndex,
            info: info
        )
        return (channel, feature)
    }

    private func handle(_ report: HIDPPReport) -> HIDPPReport? {
        lock.lock()
        defer { lock.unlock() }
        sentReports.append(report)

        guard report.header.deviceIndex == deviceIndex,
              report.header.featureIndex == featureIndex
        else { return nil }

        let fn = report.header.function.rawValue
        let sw = report.header.softwareID

        if failAllReads {
            return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.hardwareError.rawValue)
        }

        switch fn {
        case 0: // getCount
            return makeReply(sw: sw, fn: fn, params: [UInt8(orderedIDs.count)])
        case 1: // getCidInfo
            let idx = Int(report.parameters.first ?? 0)
            guard idx < orderedIDs.count, let entry = controls[orderedIDs[idx]] else {
                return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.invalidArgument.rawValue)
            }
            let cid = entry.info.controlID.rawValue
            let task = entry.info.taskID
            let flags = entry.info.flags.rawValue
            let params: [UInt8] = [
                UInt8(cid >> 8), UInt8(cid & 0xFF),
                UInt8(task >> 8), UInt8(task & 0xFF),
                UInt8(flags & 0xFF),
                entry.info.position,
                entry.info.group,
                entry.info.groupMask,
                UInt8(flags >> 8),
            ]
            return makeReply(sw: sw, fn: fn, params: params)
        case 2: // getCidReporting
            let rawCID = (UInt16(report.parameters[0]) << 8) | UInt16(report.parameters[1])
            guard let cid = HIDPPControlID(rawValue: rawCID), let entry = controls[cid] else {
                return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.invalidArgument.rawValue)
            }
            let rawFlags = entry.flags.rawValue
            let remap = entry.remap?.rawValue ?? 0
            let params: [UInt8] = [
                UInt8(rawCID >> 8), UInt8(rawCID & 0xFF),
                UInt8(rawFlags & 0xFF),
                UInt8(remap >> 8), UInt8(remap & 0xFF),
                UInt8(rawFlags >> 8),
            ]
            return makeReply(sw: sw, fn: fn, params: params)
        case 3: // setCidReporting
            setCallCount += 1
            let rawCID = (UInt16(report.parameters[0]) << 8) | UInt16(report.parameters[1])
            let reqFlags = report.parameters[2]
            guard let cid = HIDPPControlID(rawValue: rawCID), var entry = controls[cid] else {
                return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.invalidArgument.rawValue)
            }
            if failNextSetControl == cid {
                failNextSetControl = nil
                return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.hardwareError.rawValue)
            }
            if (reqFlags & 0x02) != 0 {
                if (reqFlags & 0x01) != 0 {
                    entry.flags.insert(.diverted)
                } else {
                    entry.flags.remove(.diverted)
                }
                controls[cid] = entry
            }
            return makeReply(sw: sw, fn: fn, params: Array(report.parameters.prefix(5)))
        default:
            return makeErrorReply(report: report, code: HIDPPDeviceErrorCode.invalidFunction.rawValue)
        }
    }

    private func makeReply(sw: HIDPPSoftwareID, fn: UInt8, params: [UInt8]) -> HIDPPReport {
        let header = HIDPPHeader(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            function: try! HIDPPFunction(fn),
            softwareID: sw
        )
        return try! HIDPPReport(reportID: .long, header: header, parameters: params)
    }

    private func makeErrorReply(report: HIDPPReport, code: UInt8) -> HIDPPReport {
        try! HIDPPReport(
            payload: [
                deviceIndex.rawValue,
                0xFF,
                report.header.featureIndex.rawValue,
                report.header.functionByte,
                code,
            ],
            reportID: .long
        )
    }
}

@Suite struct HIDPPDivertRecoveryTests {
    private static func makeEndpoint(serial: String = "MX-SERIAL-001") -> HIDPPHIDEndpointIdentity {
        HIDPPHIDEndpointIdentity(
            registryID: 0x1000_2000,
            vendorID: 0x046D,
            productID: 0xC548,
            product: "USB Receiver",
            manufacturer: "Logitech",
            transport: "USB",
            serialNumber: serial,
            locationID: 0x0212_2100,
            primaryUsagePage: 0xFF00,
            primaryUsage: 1,
            maximumInputReportSize: 20,
            maximumOutputReportSize: 20,
            reportLayout: HIDPPReportLayout(
                inputBitsByReportID: [0x11: 152],
                outputBitsByReportID: [0x11: 152]
            )
        )
    }

    private static func makeTempDir() throws -> URL {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-hidpp-recovery-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw.path, nil) else { return raw }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func makeSession(
        channel: HIDPPTransactionChannel,
        endpoint: HIDPPHIDEndpointIdentity,
        feature: HIDPPReprogControlsFeature,
        controlIDs: Set<HIDPPControlID>
    ) throws -> HIDPPDivertSession<HIDPPDivertPhase> {
        let gate = try HIDPPDivertWriteGate.userRemap(reason: "test")
        let request = HIDPPDivertArmRequest(
            controlIDs: controlIDs,
            profileID: UUID(),
            profileVersion: 1,
            gate: gate
        )
        return try HIDPPDivertSession(
            channel: channel,
            endpointIdentity: endpoint,
            deviceIndex: feature.deviceIndex,
            feature: feature,
            request: request,
            eventBuilder: { _, phase in phase },
            onEvent: { _ in }
        )
    }

    @Test func uncleanExitManifestIsRecoveredAndNextArmSucceeds() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))
        let c4 = try #require(HIDPPControlID(rawValue: 0x00C4))

        // 1. Previous DeskFuse process arms controls and exits abruptly without restoring.
        let (oldChannel, oldFeature) = try mouse.makeChannelAndFeature()
        let oldSession = try Self.makeSession(
            channel: oldChannel,
            endpoint: endpoint,
            feature: oldFeature,
            controlIDs: [c3, c4]
        )
        let oldArm = try await oldSession.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })
        #expect(mouse.isDiverted(c3))
        #expect(mouse.isDiverted(c4))
        #expect(!stateStore.isRestored(URL(fileURLWithPath: oldArm.manifestPath)))

        // 2. Updated DeskFuse launches with the old divert still on the mouse.
        let (newChannel, newFeature) = try mouse.makeChannelAndFeature()

        // 3. Startup stale-manifest recovery verifies and clears our own manifest.
        let result = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: newFeature,
            stateStore: stateStore
        )
        guard case let .recovered(receipts) = result else {
            Issue.record("Expected .recovered, got \(result)")
            return
        }
        #expect(receipts.count == 1)
        #expect(receipts[0].restored)
        #expect(!mouse.isDiverted(c3))
        #expect(!mouse.isDiverted(c4))
        #expect(stateStore.isRestored(URL(fileURLWithPath: oldArm.manifestPath)))
        #expect(stateStore.unrecoveredManifests(matching: endpoint, deviceIndex: mouse.deviceIndex).isEmpty)

        // 4. Subsequent arm succeeds immediately without manual intervention.
        let freshSession = try Self.makeSession(
            channel: newChannel,
            endpoint: endpoint,
            feature: newFeature,
            controlIDs: [c3, c4]
        )
        let freshArm = try await freshSession.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })
        #expect(freshArm.controls.count == 2)
        #expect(mouse.isDiverted(c3))
        #expect(mouse.isDiverted(c4))
    }

    @Test func cleanRestoreWritesReceiptSoNextLaunchSendsNoRecoveryTraffic() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3]
        )
        let arm = try await session.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })
        let restore = try await session.restore(reason: .explicitStop)
        #expect(restore.restored)
        let recovery = try #require(restore.recovery)
        let manifestURL = URL(fileURLWithPath: arm.manifestPath)
        _ = try stateStore.writeReceipt(recovery, nextTo: manifestURL)

        #expect(stateStore.isRestored(manifestURL))
        #expect(stateStore.findManifest(leaseID: arm.manifest.leaseID) == manifestURL)

        mouse.resetCounters()
        let stale = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        #expect(stale == .nonePending)
        #expect(mouse.sentReports.isEmpty)
    }

    @Test func foreignDivertIsNotRecoveredButForcedTakeoverRestoresNative() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))

        // Another app diverted 0xC3; DeskFuse has no manifest on disk.
        mouse.setHardwareState(c3, flags: [.diverted])

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let stale = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        #expect(stale == .nonePending)
        #expect(mouse.setCallCount == 0)
        #expect(mouse.isDiverted(c3))

        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3]
        )
        // Mapping on: DeskFuse takes the control over regardless of the other app.
        _ = try await session.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })
        #expect(mouse.isDiverted(c3))
        // Another app clears it (or the mouse reconnects): reassert re-takes it.
        mouse.setHardwareState(c3, flags: [])
        #expect(try await session.reassert() == [c3])
        #expect(mouse.isDiverted(c3))
        #expect(try await session.reassert().isEmpty)
        // Mapping off: the mouse returns to its native, undiverted state.
        let restore = try await session.restore(reason: .explicitStop)
        #expect(restore.restored)
        #expect(!mouse.isDiverted(c3))
    }

    @Test func staleManifestWithModifiedFlagsIsSupersededWithoutWriting() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))
        let c4 = try #require(HIDPPControlID(rawValue: 0x00C4))

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3]
        )
        let arm = try await session.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })

        // External tool modified remap on 0xC3 after DeskFuse exited.
        mouse.setHardwareState(c3, flags: [.diverted], remap: c4)
        mouse.resetCounters()

        let result = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        guard case let .recovered(receipts) = result, let receipt = receipts.first else {
            Issue.record("Expected .recovered, got \(result)")
            return
        }
        #expect(receipt.manifestPath == arm.manifestPath)
        #expect(receipt.results.map(\.outcome) == [.superseded])
        #expect(mouse.setCallCount == 0)
        #expect(mouse.isDiverted(c3))
        // Retired: the next launch must not block remapping on this manifest again.
        #expect(stateStore.isRestored(URL(fileURLWithPath: arm.manifestPath)))
    }

    @Test func liveHelperLeaseBlocksStaleManifestRecovery() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let leaseStore = HIDPPDivertLeaseStore(directory: dir.appendingPathComponent("leases", isDirectory: true))
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3]
        )
        let arm = try await session.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })

        let aliveOtherPID = getppid()
        var leaseRecord = HIDPPDivertLeaseRecord(
            leaseID: UUID(),
            ownerPID: aliveOtherPID,
            endpoint: HIDPPDivertEndpointRecord(identity: endpoint),
            deviceIndex: mouse.deviceIndex.rawValue,
            controls: [c3]
        )
        leaseRecord.manifestPath = arm.manifestPath
        leaseRecord.phase = .armed
        let handle = try leaseStore.acquire(leaseRecord)
        defer { handle.release() }

        mouse.resetCounters()
        let result = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore,
            leaseStore: leaseStore
        )
        #expect(result == .heldByLiveLease(ownerPID: aliveOtherPID))
        #expect(mouse.sentReports.isEmpty)
        #expect(mouse.isDiverted(c3))
    }

    @Test func transientIOErrorKeepsManifestPendingAndSubsequentRetrySucceeds() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3]
        )
        let arm = try await session.arm(beforeManifestWrite: { manifest in
            try stateStore.write(manifest).path
        })

        // Simulate sleeping mouse / HID error on first startup recovery attempt.
        mouse.failAllReads = true
        let first = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        guard case let .notVerifiable(path, receipt) = first else {
            Issue.record("Expected .notVerifiable, got \(first)")
            return
        }
        #expect(path == arm.manifestPath)
        #expect(!receipt.restored)
        #expect(!stateStore.isRestored(URL(fileURLWithPath: arm.manifestPath)))

        // Mouse wakes up: automatic retry clears and marks manifest restored.
        mouse.failAllReads = false
        let second = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        guard case .recovered = second else {
            Issue.record("Expected .recovered on retry, got \(second)")
            return
        }
        #expect(!mouse.isDiverted(c3))
        #expect(stateStore.isRestored(URL(fileURLWithPath: arm.manifestPath)))
    }

    @Test func armRollbackPersistsCleanReceiptViaCallback() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))
        let c4 = try #require(HIDPPControlID(rawValue: 0x00C4))

        // Fail the second write (0xC4) so arm() rolls back 0xC3.
        mouse.failNextSetControl = c4

        let (channel, feature) = try mouse.makeChannelAndFeature()
        let session = try Self.makeSession(
            channel: channel,
            endpoint: endpoint,
            feature: feature,
            controlIDs: [c3, c4]
        )
        let recorded = Mutex<HIDPPDivertRecoveryReceipt?>(nil)
        await #expect(throws: Error.self) {
            _ = try await session.arm(
                beforeManifestWrite: { manifest in
                    try stateStore.write(manifest).path
                },
                onRollbackReceipt: { rollback in
                    recorded.withLock { $0 = rollback }
                    _ = try? stateStore.writeReceipt(
                        rollback,
                        nextTo: URL(fileURLWithPath: rollback.manifestPath)
                    )
                }
            )
        }
        let receipt = try #require(recorded.withLock { $0 })
        #expect(receipt.restored)
        #expect(!mouse.isDiverted(c3))
        #expect(!mouse.isDiverted(c4))
        #expect(stateStore.unrecoveredManifests(matching: endpoint, deviceIndex: mouse.deviceIndex).isEmpty)
    }

    @Test func multipleOlderUnrecoveredManifestsReuseVerifiedClear() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateStore = HIDPPDivertStateStore(directory: dir)
        let endpoint = Self.makeEndpoint()
        let mouse = SimulatedMXMouse()
        let c3 = try #require(HIDPPControlID(rawValue: 0x00C3))

        let clean = HIDPPReprogReportingState(controlID: c3, flags: [], remap: nil)
        let control = HIDPPDivertControlRecord(
            controlID: c3,
            taskID: c3.rawValue,
            controlFlags: [.mouse, .reprogrammable, .divertable],
            originalReporting: clean
        )
        let older = try HIDPPDivertRecoveryManifest(
            leaseID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            endpoint: HIDPPDivertEndpointRecord(identity: endpoint),
            deviceIndex: mouse.deviceIndex.rawValue,
            featureIndex: mouse.featureIndex.rawValue,
            controls: [control]
        )
        let newer = try HIDPPDivertRecoveryManifest(
            leaseID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_100),
            endpoint: HIDPPDivertEndpointRecord(identity: endpoint),
            deviceIndex: mouse.deviceIndex.rawValue,
            featureIndex: mouse.featureIndex.rawValue,
            controls: [control]
        )
        let olderURL = try stateStore.write(older)
        let newerURL = try stateStore.write(newer)

        mouse.setHardwareState(c3, flags: [.diverted])
        let (_, feature) = try mouse.makeChannelAndFeature()
        let result = try await HIDPPDivertRecovery().recoverUnrecoveredManifests(
            endpoint: endpoint,
            deviceIndex: mouse.deviceIndex,
            feature: feature,
            stateStore: stateStore
        )
        guard case let .recovered(receipts) = result else {
            Issue.record("Expected .recovered, got \(result)")
            return
        }
        #expect(receipts.count == 2)
        #expect(mouse.setCallCount == 1)
        #expect(!mouse.isDiverted(c3))
        #expect(stateStore.isRestored(newerURL))
        #expect(stateStore.isRestored(olderURL))
        #expect(stateStore.unrecoveredManifests(matching: endpoint, deviceIndex: mouse.deviceIndex).isEmpty)
    }
}
