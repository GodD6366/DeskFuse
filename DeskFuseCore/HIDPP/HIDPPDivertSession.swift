import Foundation

public struct HIDPPDivertArmRequest: Sendable, Equatable {
    public let controlIDs: Set<HIDPPControlID>
    public let profileID: UUID
    public let profileVersion: UInt64
    public let gate: HIDPPDivertWriteGate
    public let allowDevelopmentGate: Bool
    public let notificationConfiguration: HIDPPDivertNotificationConfiguration

    public init(
        controlIDs: Set<HIDPPControlID>,
        profileID: UUID,
        profileVersion: UInt64,
        gate: HIDPPDivertWriteGate = .closed,
        allowDevelopmentGate: Bool = false,
        notificationConfiguration: HIDPPDivertNotificationConfiguration = .init()
    ) {
        self.controlIDs = controlIDs
        self.profileID = profileID
        self.profileVersion = profileVersion
        self.gate = gate
        self.allowDevelopmentGate = allowDevelopmentGate
        self.notificationConfiguration = notificationConfiguration
    }
}

public enum HIDPPDivertRestoreReason: String, Sendable, Equatable {
    case explicitStop
    case parentExit
    case watchdogTimeout
    case systemSleep
    case endpointRemoved
    case armFailure
    case managerStop
}

public struct HIDPPDivertArmReceipt: Sendable, Equatable {
    public let sessionID: UUID
    public let manifest: HIDPPDivertRecoveryManifest
    public let manifestPath: String
    public let controls: [HIDPPReprogControlInfo]
    public let developmentOnly: Bool

    public init(
        sessionID: UUID,
        manifest: HIDPPDivertRecoveryManifest,
        manifestPath: String,
        controls: [HIDPPReprogControlInfo],
        developmentOnly: Bool
    ) {
        self.sessionID = sessionID
        self.manifest = manifest
        self.manifestPath = manifestPath
        self.controls = controls
        self.developmentOnly = developmentOnly
    }
}

public struct HIDPPDivertRestoreReceipt: Sendable, Equatable {
    public let sessionID: UUID
    public let reason: HIDPPDivertRestoreReason
    public let recovery: HIDPPDivertRecoveryReceipt?
    public let restored: Bool
    public let detail: String?

    public init(
        sessionID: UUID,
        reason: HIDPPDivertRestoreReason,
        recovery: HIDPPDivertRecoveryReceipt?,
        restored: Bool,
        detail: String?
    ) {
        self.sessionID = sessionID
        self.reason = reason
        self.recovery = recovery
        self.restored = restored
        self.detail = detail
    }
}

public enum HIDPPDivertSessionState: Sendable, Equatable {
    case idle
    case armed
    case restoring
    case restored
    case failed(String)
    case abandoned
}

public struct HIDPPDivertSessionSnapshot: Sendable, Equatable {
    public let sessionID: UUID
    public let state: HIDPPDivertSessionState
    public let manifestPath: String?
    public let controlIDs: [HIDPPControlID]
    public let developmentOnly: Bool
    public let notification: HIDPPDivertNotificationSnapshot

    public init(
        sessionID: UUID,
        state: HIDPPDivertSessionState,
        manifestPath: String?,
        controlIDs: [HIDPPControlID],
        developmentOnly: Bool,
        notification: HIDPPDivertNotificationSnapshot
    ) {
        self.sessionID = sessionID
        self.state = state
        self.manifestPath = manifestPath
        self.controlIDs = controlIDs
        self.developmentOnly = developmentOnly
        self.notification = notification
    }
}

public enum HIDPPDivertSessionError: Error, Sendable, Equatable {
    case noControls
    case tooManyControls(Int)
    case invalidProfileVersion
    case gateClosed
    case developmentGateNotAllowed
    case alreadyArmed
    case notArmed
    case controlNotFound(HIDPPControlID)
    case duplicateControlInTable(HIDPPControlID)
    case controlNotDivertable(HIDPPControlID)
    case armFailed(
        underlying: String,
        rollbackErrors: [HIDPPControlID: String]
    )
    case restoreFailed(String)
    case invalidNotificationBinding(String)
}

/// One explicit Divert lifecycle for one exact endpoint/device/feature.
///
/// The observer is installed before the first device write so a press during
/// arming is not lost. The manifest is handed to the caller before that first
/// write; the helper persists it and records a lease there. A failed arm rolls
/// back the controls it already changed and never claims that rollback
/// succeeded unless each readback did.
public actor HIDPPDivertSession<Event: Sendable> {
    public typealias ManifestWriter = @Sendable (HIDPPDivertRecoveryManifest) async throws -> String

    public nonisolated let sessionID: UUID
    public nonisolated let request: HIDPPDivertArmRequest

    private let channel: HIDPPTransactionChannel
    private let feature: HIDPPReprogControlsFeature
    private let endpointIdentity: HIDPPHIDEndpointIdentity
    private let router: HIDPPDivertNotificationRouter<Event>
    private let recovery = HIDPPDivertRecovery()

    private var state: HIDPPDivertSessionState = .idle
    private var manifest: HIDPPDivertRecoveryManifest?
    private var manifestPath: String?
    private var observerID: UUID?
    private var lastRestore: HIDPPDivertRestoreReceipt?

    public init(
        sessionID: UUID = UUID(),
        channel: HIDPPTransactionChannel,
        endpointIdentity: HIDPPHIDEndpointIdentity,
        deviceIndex: HIDPPDeviceIndex,
        feature: HIDPPReprogControlsFeature,
        request: HIDPPDivertArmRequest,
        eventBuilder: @escaping HIDPPDivertNotificationRouter<Event>.EventBuilder,
        onEvent: @escaping HIDPPDivertNotificationRouter<Event>.IntentHandler,
        onRawXY: HIDPPDivertNotificationRouter<Event>.RawXYHandler? = nil,
        onOverflow: HIDPPDivertNotificationRouter<Event>.OverflowHandler? = nil
    ) throws {
        guard !request.controlIDs.isEmpty else {
            throw HIDPPDivertSessionError.noControls
        }
        guard request.controlIDs.count <= HIDPPDivertRecoveryManifest.maximumControls else {
            throw HIDPPDivertSessionError.tooManyControls(request.controlIDs.count)
        }
        guard request.profileVersion > 0, request.profileVersion < .max else {
            throw HIDPPDivertSessionError.invalidProfileVersion
        }

        let binding = HIDPPDivertBinding(
            endpointIdentity: endpointIdentity,
            deviceIndex: deviceIndex,
            featureIndex: feature.featureIndex,
            controlIDs: request.controlIDs
        )
        do {
            router = try HIDPPDivertNotificationRouter(
                binding: binding,
                profileID: request.profileID,
                profileVersion: request.profileVersion,
                configuration: request.notificationConfiguration,
                eventBuilder: eventBuilder,
                onIntent: onEvent,
                onRawXY: onRawXY,
                onOverflow: onOverflow
            )
        } catch {
            throw HIDPPDivertSessionError.invalidNotificationBinding(
                String(describing: error)
            )
        }

        self.sessionID = sessionID
        self.request = request
        self.channel = channel
        self.endpointIdentity = endpointIdentity
        self.feature = feature
    }

    public var snapshot: HIDPPDivertSessionSnapshot {
        HIDPPDivertSessionSnapshot(
            sessionID: sessionID,
            state: state,
            manifestPath: manifestPath,
            controlIDs: request.controlIDs.sorted(),
            developmentOnly: request.gate.isDevelopmentOnly,
            notification: router.snapshot()
        )
    }

    public var isDevelopmentOnly: Bool {
        request.gate.isDevelopmentOnly
    }

    /// Records the manifest through `beforeManifestWrite` before any divert
    /// write. The writer must make the manifest durable and return its path.
    public func arm(
        beforeManifestWrite: @escaping ManifestWriter,
        beforeDeviceWrite: @escaping @Sendable () async throws -> Void = {},
        onRollbackReceipt: (@Sendable (HIDPPDivertRecoveryReceipt) async -> Void)? = nil
    ) async throws -> HIDPPDivertArmReceipt {
        guard state == .idle else { throw HIDPPDivertSessionError.alreadyArmed }
        guard request.gate.allowsWrites else {
            throw HIDPPDivertSessionError.gateClosed
        }
        if request.gate.isDevelopmentOnly, !request.allowDevelopmentGate {
            throw HIDPPDivertSessionError.developmentGateNotAllowed
        }

        let table = try await feature.controls()
        var byID: [HIDPPControlID: HIDPPReprogControlInfo] = [:]
        for info in table {
            guard byID.updateValue(info, forKey: info.controlID) == nil else {
                throw HIDPPDivertSessionError.duplicateControlInTable(info.controlID)
            }
        }

        var controlRecords: [HIDPPDivertControlRecord] = []
        var infos: [HIDPPReprogControlInfo] = []
        for controlID in request.controlIDs.sorted() {
            guard let info = byID[controlID] else {
                throw HIDPPDivertSessionError.controlNotFound(controlID)
            }
            guard info.isDivertable else {
                throw HIDPPDivertSessionError.controlNotDivertable(controlID)
            }
            // Forced takeover: whatever another client left on the control, the
            // restore target is the device's native, undiverted state.
            controlRecords.append(
                HIDPPDivertControlRecord(
                    controlID: controlID,
                    taskID: info.taskID,
                    controlFlags: info.flags,
                    originalReporting: HIDPPReprogReportingState(controlID: controlID, flags: [], remap: nil)
                )
            )
            infos.append(info)
        }

        let manifest = try HIDPPDivertRecoveryManifest(
            leaseID: sessionID,
            endpoint: HIDPPDivertEndpointRecord(identity: endpointIdentity),
            deviceIndex: feature.deviceIndex.rawValue,
            featureIndex: feature.featureIndex.rawValue,
            controls: controlRecords
        )
        let path = try await beforeManifestWrite(manifest)
        self.manifest = manifest
        manifestPath = path

        let observer = await channel.addNotificationObserver { [router] report in
            router.receive(report)
        }
        observerID = observer

        do {
            for record in controlRecords {
                _ = try await feature.setTemporaryDivert(
                    true,
                    for: record.controlID,
                    gate: request.gate,
                    beforeWrite: beforeDeviceWrite
                )
            }
        } catch {
            // A set can reach hardware before its readback fails. Roll back
            // from the manifest, not from a list of fully confirmed writes, so
            // that an ambiguous write is also cleared. This rollback is a
            // recovery action and deliberately does not re-check the caller's
            // lifecycle gate.
            let rollback = try? await recovery.recover(
                manifest: manifest,
                manifestPath: path,
                feature: feature
            )
            if let rollback {
                await onRollbackReceipt?(rollback)
            }
            var rollbackErrors: [HIDPPControlID: String] = [:]
            for result in rollback?.results ?? [] {
                guard result.outcome == .notVerifiable,
                      let controlID = HIDPPControlID(rawValue: result.controlID)
                else { continue }
                rollbackErrors[controlID] = result.detail
                    ?? result.outcome.rawValue
            }
            router.deactivate(phase: .cancel)
            await removeObserver()
            state = .failed("arm failed: \(error)")
            if rollback?.restored == true {
                throw error
            }
            throw HIDPPDivertSessionError.armFailed(
                underlying: String(describing: error),
                rollbackErrors: rollbackErrors
            )
        }

        await channel.activateDivertNotifications(router)
        state = .armed
        return HIDPPDivertArmReceipt(
            sessionID: sessionID,
            manifest: manifest,
            manifestPath: path,
            controls: infos,
            developmentOnly: request.gate.isDevelopmentOnly
        )
    }

    /// Re-sets the temporary divert on any control that lost it (device power
    /// cycle, reconnect, or another mouse app clearing it). Returns the controls
    /// that were re-taken.
    @discardableResult
    public func reassert(
        beforeDeviceWrite: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> [HIDPPControlID] {
        guard state == .armed, let manifest else { throw HIDPPDivertSessionError.notArmed }
        var retaken: [HIDPPControlID] = []
        for record in manifest.controls {
            let controlID = record.controlID
            guard try await !feature.reporting(for: controlID).isDiverted else { continue }
            guard state == .armed else { break }
            _ = try await feature.setTemporaryDivert(true, for: controlID, gate: request.gate,
                                                     beforeWrite: beforeDeviceWrite)
            retaken.append(controlID)
        }
        return retaken
    }

    /// Restores only the temporary divert bit. The observer is removed before
    /// the first restore write, and `.cancel`/`.up` is emitted for any held
    /// control. A failed or unverifiable restore is reported as such; it is
    /// never converted into a success claim.
    public func restore(
        reason: HIDPPDivertRestoreReason,
        beforeDeviceWrite: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> HIDPPDivertRestoreReceipt {
        if let lastRestore, state == .restored {
            return lastRestore
        }
        guard let manifest, let manifestPath else {
            throw HIDPPDivertSessionError.notArmed
        }
        state = .restoring
        await removeObserver()
        router.deactivate(phase: reason == .explicitStop ? .up : .cancel)

        let recoveryReceipt: HIDPPDivertRecoveryReceipt
        do {
            recoveryReceipt = try await recovery.recover(
                manifest: manifest,
                manifestPath: manifestPath,
                feature: feature,
                beforeWrite: beforeDeviceWrite
            )
        } catch {
            state = .failed("restore failed: \(error)")
            throw HIDPPDivertSessionError.restoreFailed(String(describing: error))
        }

        let receipt = HIDPPDivertRestoreReceipt(
            sessionID: sessionID,
            reason: reason,
            recovery: recoveryReceipt,
            restored: recoveryReceipt.restored,
            detail: recoveryReceipt.restored
                ? nil
                : "one or more controls could not be verified"
        )
        lastRestore = receipt
        state = recoveryReceipt.restored ? .restored : .failed("restore pending")
        return receipt
    }

    /// Best-effort abnormal release used when the manager stops without an
    /// awaited restore. It emits `.cancel` for held controls but does not
    /// touch hardware and does not claim restoration. The durable manifest and
    /// lease are the recovery path.
    public nonisolated func abandonSynchronously() {
        router.deactivate(phase: .cancel)
    }

    private func removeObserver() async {
        guard let observerID else { return }
        await channel.removeNotificationObserver(observerID)
        self.observerID = nil
    }
}
