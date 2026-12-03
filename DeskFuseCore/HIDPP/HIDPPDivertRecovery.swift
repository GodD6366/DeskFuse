import Darwin
import Foundation

public struct HIDPPDivertEndpointRecord: Codable, Sendable, Equatable {
    public let registryID: UInt64?
    public let vendorID: UInt16
    public let productID: UInt16
    public let product: String
    public let serialNumber: String?
    public let locationID: UInt32

    public init(identity: HIDPPHIDEndpointIdentity) {
        registryID = identity.registryID
        vendorID = identity.vendorID
        productID = identity.productID
        product = identity.product
        serialNumber = identity.serialNumber
        locationID = identity.locationID
    }

    public init(
        registryID: UInt64?,
        vendorID: UInt16,
        productID: UInt16,
        product: String,
        serialNumber: String?,
        locationID: UInt32
    ) {
        self.registryID = registryID
        self.vendorID = vendorID
        self.productID = productID
        self.product = product
        self.serialNumber = serialNumber
        self.locationID = locationID
    }

    /// A stable, filesystem-safe key. Serial is preferred because it survives
    /// replug/reconnect better than an IORegistry entry ID; registry ID and
    /// location are fallbacks. The result is truncated to keep lease filenames
    /// bounded.
    public var fileKey: String {
        var raw: String
        if let serialNumber, !serialNumber.isEmpty {
            raw = String(format: "v%04x-p%04x", vendorID, productID)
                + "-s-\(serialNumber)"
        } else if let registryID {
            raw = "reg-\(String(registryID, radix: 16))"
        } else {
            raw = String(
                format: "v%04x-p%04x-l%08x",
                vendorID,
                productID,
                locationID
            )
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let sanitized = raw.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        return String(String(sanitized).prefix(96))
    }

    /// Exact endpoint match shared by in-process recovery and the standalone
    /// recovery helper. Prefers hardware serial when present, then IORegistry
    /// entry ID, then vendor/product/location.
    public func matches(_ identity: HIDPPHIDEndpointIdentity) -> Bool {
        if let serial = serialNumber, !serial.isEmpty {
            return identity.serialNumber == serial
                && identity.vendorID == vendorID
                && identity.productID == productID
        }
        if let registry = registryID,
           let endpointRegistry = identity.registryID
        {
            return registry == endpointRegistry
        }
        return identity.vendorID == vendorID
            && identity.productID == productID
            && identity.locationID == locationID
    }
}

public struct HIDPPDivertReportingRecord: Codable, Sendable, Equatable {
    public let rawFlags: UInt16
    public let remap: UInt16

    public init(state: HIDPPReprogReportingState) {
        rawFlags = state.flags.rawValue
        remap = state.remap?.rawValue ?? 0
    }

    public init(rawFlags: UInt16, remap: UInt16) {
        self.rawFlags = rawFlags
        self.remap = remap
    }

    public var flags: HIDPPReprogReportingFlags {
        HIDPPReprogReportingFlags(rawValue: rawFlags)
    }

    public var remapControlID: HIDPPControlID? {
        HIDPPControlID(rawValue: remap)
    }
}

public struct HIDPPDivertControlRecord: Codable, Sendable, Equatable {
    public let controlID: HIDPPControlID
    public let taskID: UInt16
    public let controlFlags: UInt16
    public let originalReporting: HIDPPDivertReportingRecord

    public init(
        controlID: HIDPPControlID,
        taskID: UInt16,
        controlFlags: HIDPPReprogControlFlags,
        originalReporting: HIDPPReprogReportingState
    ) {
        self.controlID = controlID
        self.taskID = taskID
        self.controlFlags = controlFlags.rawValue
        self.originalReporting = HIDPPDivertReportingRecord(state: originalReporting)
    }
}

public enum HIDPPDivertManifestError: Error, Sendable, Equatable {
    case invalidSchema(Int)
    case emptyControls
    case tooManyControls(Int)
    case duplicateControl(HIDPPControlID)
    case invalidDeviceIndex(UInt8)
    case invalidFeatureIndex(UInt8)
    case originalControlNotClean(HIDPPControlID)
}

/// Durable record written before the first divert write. Recovery only needs
/// the temporary divert bit to have been clean; every other reporting field is
/// recorded so evidence shows what was present.
public struct HIDPPDivertRecoveryManifest: Codable, Sendable, Equatable {
    public static let schemaVersion = 1
    public static let maximumControls = 16

    public let schemaVersion: Int
    public let leaseID: UUID
    public let createdAt: Date
    public let endpoint: HIDPPDivertEndpointRecord
    public let deviceIndex: UInt8
    public let featureIndex: UInt8
    public let controls: [HIDPPDivertControlRecord]

    public init(
        leaseID: UUID,
        createdAt: Date = Date(),
        endpoint: HIDPPDivertEndpointRecord,
        deviceIndex: UInt8,
        featureIndex: UInt8,
        controls: [HIDPPDivertControlRecord]
    ) throws {
        try Self.validate(
            controls: controls,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex
        )
        self.schemaVersion = Self.schemaVersion
        self.leaseID = leaseID
        self.createdAt = createdAt
        self.endpoint = endpoint
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        self.controls = controls
    }

    public func validate() throws {
        guard schemaVersion == Self.schemaVersion else {
            throw HIDPPDivertManifestError.invalidSchema(schemaVersion)
        }
        try Self.validate(
            controls: controls,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex
        )
    }

    private static func validate(
        controls: [HIDPPDivertControlRecord],
        deviceIndex: UInt8,
        featureIndex: UInt8
    ) throws {
        guard !controls.isEmpty else { throw HIDPPDivertManifestError.emptyControls }
        guard controls.count <= Self.maximumControls else {
            throw HIDPPDivertManifestError.tooManyControls(controls.count)
        }
        guard deviceIndex == 0 || deviceIndex == 255 || (1...6).contains(deviceIndex) else {
            throw HIDPPDivertManifestError.invalidDeviceIndex(deviceIndex)
        }
        guard featureIndex != 0 else {
            throw HIDPPDivertManifestError.invalidFeatureIndex(featureIndex)
        }
        var seen: Set<HIDPPControlID> = []
        for control in controls {
            guard seen.insert(control.controlID).inserted else {
                throw HIDPPDivertManifestError.duplicateControl(control.controlID)
            }
            let flags = control.originalReporting.flags
            guard !flags.isDiverted,
                  flags.intersection(.nonDivertState).isEmpty,
                  control.originalReporting.remap == 0
            else {
                throw HIDPPDivertManifestError.originalControlNotClean(control.controlID)
            }
        }
    }

    public var controlIDs: Set<HIDPPControlID> {
        Set(controls.map(\.controlID))
    }
}

public enum HIDPPDivertLeasePhase: String, Codable, Sendable, Equatable {
    case preparing
    case armed
    case restorePending
    case restored
}

public struct HIDPPDivertLeaseRecord: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public let schemaVersion: Int
    public let leaseID: UUID
    public let ownerPID: Int32
    public let createdAt: Date
    public var updatedAt: Date
    public var phase: HIDPPDivertLeasePhase
    public var manifestPath: String?
    public let endpoint: HIDPPDivertEndpointRecord
    public let deviceIndex: UInt8
    public let controls: [UInt16]

    public init(
        leaseID: UUID,
        ownerPID: Int32,
        createdAt: Date = Date(),
        endpoint: HIDPPDivertEndpointRecord,
        deviceIndex: UInt8,
        controls: [HIDPPControlID]
    ) {
        schemaVersion = Self.schemaVersion
        self.leaseID = leaseID
        self.ownerPID = ownerPID
        self.createdAt = createdAt
        updatedAt = createdAt
        phase = .preparing
        manifestPath = nil
        self.endpoint = endpoint
        self.deviceIndex = deviceIndex
        self.controls = controls.map(\.rawValue).sorted()
    }

    public func validate() throws {
        guard schemaVersion == Self.schemaVersion else {
            throw HIDPPDivertLeaseError.corrupt(
                "unsupported lease schema \(schemaVersion)"
            )
        }
        guard deviceIndex == 0 || deviceIndex == 255 || (1...6).contains(deviceIndex) else {
            throw HIDPPDivertLeaseError.corrupt("invalid device index \(deviceIndex)")
        }
    }
}

public enum HIDPPDivertLeaseError: Error, Sendable, Equatable {
    case held(HIDPPDivertLeaseRecord?)
    case recoveryHeld
    case missing
    case io(String)
    case corrupt(String)
}

public enum HIDPPDurableFile {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encode(value)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    fd,
                    base.advanced(by: offset),
                    buffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    throw HIDPPDivertLeaseError.io(
                        "write failed: \(String(cString: strerror(errno)))"
                    )
                }
                offset += written
            }
        }
    }
}

public final class HIDPPDivertLeaseHandle {
    public let url: URL
    public private(set) var record: HIDPPDivertLeaseRecord

    private let fd: Int32
    private var closed = false

    init(url: URL, fd: Int32, record: HIDPPDivertLeaseRecord) {
        self.url = url
        self.fd = fd
        self.record = record
    }

    deinit {
        if !closed {
            _ = Darwin.close(fd)
        }
    }

    public func update(_ record: HIDPPDivertLeaseRecord) throws {
        guard !closed else { throw HIDPPDivertLeaseError.io("lease is closed") }
        var updated = record
        updated.updatedAt = Date()
        let data = try HIDPPDurableFile.encode(updated)
        guard Darwin.ftruncate(fd, 0) == 0,
              Darwin.lseek(fd, 0, SEEK_SET) >= 0
        else {
            throw HIDPPDivertLeaseError.io(
                "lease truncate failed: \(String(cString: strerror(errno)))"
            )
        }
        try HIDPPDurableFile.writeAll(fd: fd, data: data)
        _ = Darwin.fsync(fd)
        self.record = updated
    }

    public func release(removeFile: Bool = true) {
        guard !closed else { return }
        closed = true
        _ = Darwin.close(fd)
        if removeFile {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

public final class HIDPPDivertRecoveryLock {
    public let url: URL
    private let fd: Int32
    private var closed = false

    init(url: URL, fd: Int32) {
        self.url = url
        self.fd = fd
    }

    deinit {
        if !closed {
            _ = Darwin.close(fd)
        }
    }

    public func release() {
        guard !closed else { return }
        closed = true
        _ = Darwin.close(fd)
        try? FileManager.default.removeItem(at: url)
    }
}

public struct HIDPPDivertLeaseStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func leaseURL(for endpoint: HIDPPDivertEndpointRecord) -> URL {
        directory.appendingPathComponent("\(endpoint.fileKey).lease.json")
    }

    public func recoveryLockURL(for endpoint: HIDPPDivertEndpointRecord) -> URL {
        directory.appendingPathComponent("\(endpoint.fileKey).recover.lock")
    }

    /// Atomically creates the durable lease. An existing lease is never
    /// replaced or broken implicitly; a human must run recovery first.
    public func acquire(_ record: HIDPPDivertLeaseRecord) throws -> HIDPPDivertLeaseHandle {
        try createDirectory()
        let url = leaseURL(for: record.endpoint)
        let fd = url.path.withCString {
            Darwin.open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        }
        guard fd >= 0 else {
            if errno == EEXIST {
                let existing = try? load(for: record.endpoint)
                throw HIDPPDivertLeaseError.held(existing)
            }
            throw HIDPPDivertLeaseError.io(
                "lease open failed: \(String(cString: strerror(errno)))"
            )
        }
        do {
            let data = try HIDPPDurableFile.encode(record)
            try HIDPPDurableFile.writeAll(fd: fd, data: data)
            _ = Darwin.fsync(fd)
            return HIDPPDivertLeaseHandle(url: url, fd: fd, record: record)
        } catch {
            _ = Darwin.close(fd)
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    public func load(for endpoint: HIDPPDivertEndpointRecord) throws -> HIDPPDivertLeaseRecord? {
        let url = leaseURL(for: endpoint)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let record = try HIDPPDurableFile.decode(HIDPPDivertLeaseRecord.self, from: data)
            try record.validate()
            return record
        } catch {
            throw HIDPPDivertLeaseError.corrupt(String(describing: error))
        }
    }

    /// Opens an existing lease for update without creating or breaking it.
    public func openExisting(
        for endpoint: HIDPPDivertEndpointRecord
    ) throws -> HIDPPDivertLeaseHandle {
        let url = leaseURL(for: endpoint)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw HIDPPDivertLeaseError.missing
        }
        let fd = url.path.withCString { Darwin.open($0, O_WRONLY) }
        guard fd >= 0 else {
            throw HIDPPDivertLeaseError.io(
                "lease open failed: \(String(cString: strerror(errno)))"
            )
        }
        do {
            let data = try Data(contentsOf: url)
            let record = try HIDPPDurableFile.decode(
                HIDPPDivertLeaseRecord.self,
                from: data
            )
            try record.validate()
            return HIDPPDivertLeaseHandle(url: url, fd: fd, record: record)
        } catch {
            _ = Darwin.close(fd)
            throw HIDPPDivertLeaseError.corrupt(String(describing: error))
        }
    }

    public func acquireRecoveryLock(
        for endpoint: HIDPPDivertEndpointRecord
    ) throws -> HIDPPDivertRecoveryLock {
        try createDirectory()
        let url = recoveryLockURL(for: endpoint)
        var fd = openExclusive(url)
        if fd < 0, errno == EEXIST,
           let owner = Self.recoveryLockOwner(url),
           !Self.processIsAlive(owner)
        {
            // The recovery process crashed. Its lock is only mutual exclusion
            // for recovery, so a dead owner may be cleared. The Divert lease
            // itself is never cleared here.
            try? FileManager.default.removeItem(at: url)
            fd = openExclusive(url)
        }
        guard fd >= 0 else {
            if errno == EEXIST { throw HIDPPDivertLeaseError.recoveryHeld }
            throw HIDPPDivertLeaseError.io(
                "recovery lock open failed: \(String(cString: strerror(errno)))"
            )
        }
        let marker = "pid=\(getpid())\n"
        try HIDPPDurableFile.writeAll(fd: fd, data: Data(marker.utf8))
        _ = Darwin.fsync(fd)
        return HIDPPDivertRecoveryLock(url: url, fd: fd)
    }

    private func openExclusive(_ url: URL) -> Int32 {
        url.path.withCString {
            Darwin.open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        }
    }

    private static func recoveryLockOwner(_ url: URL) -> Int32? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("pid=") else { continue }
            return Int32(line.dropFirst(4))
        }
        return nil
    }

    private static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func createDirectory() throws {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw HIDPPDivertLeaseError.io(
                "cannot create lease directory: \(String(describing: error))"
            )
        }
    }
}

public struct HIDPPDivertStateStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func write(_ manifest: HIDPPDivertRecoveryManifest) throws -> URL {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw HIDPPDivertLeaseError.io(
                "cannot create state directory: \(String(describing: error))"
            )
        }
        let stamp = ISO8601DateFormatter().string(from: manifest.createdAt)
            .replacingOccurrences(of: ":", with: "-")
        let name = "manifest-\(stamp)-\(manifest.leaseID.uuidString).json"
        let url = directory.appendingPathComponent(name)
        try HIDPPDurableFile.writeJSON(manifest, to: url)
        return url
    }

    public func read(_ url: URL) throws -> HIDPPDivertRecoveryManifest {
        do {
            let data = try Data(contentsOf: url)
            let manifest = try HIDPPDurableFile.decode(
                HIDPPDivertRecoveryManifest.self,
                from: data
            )
            try manifest.validate()
            return manifest
        } catch {
            throw HIDPPDivertLeaseError.corrupt(String(describing: error))
        }
    }

    /// Recovers the manifest path when a crash occurred after the manifest was
    /// written but before the lease recorded its path. The scan is bounded to
    /// the newest 256 manifest files and only accepts a decoded lease ID match.
    public func findManifest(leaseID: UUID) -> URL? {
        for url in recentManifestURLs(limit: 256) {
            guard let manifest = try? read(url),
                  manifest.leaseID == leaseID
            else { continue }
            return url
        }
        return nil
    }

    public func receiptURL(for manifestURL: URL) -> URL {
        manifestURL
            .deletingPathExtension()
            .appendingPathExtension("restore.json")
    }

    public func readReceipt(nextTo manifestURL: URL) -> HIDPPDivertRecoveryReceipt? {
        let url = receiptURL(for: manifestURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? HIDPPDurableFile.decode(HIDPPDivertRecoveryReceipt.self, from: data)
    }

    public func isRestored(_ manifestURL: URL) -> Bool {
        readReceipt(nextTo: manifestURL)?.restored == true
    }

    public func unrecoveredManifests(
        matching endpoint: HIDPPHIDEndpointIdentity,
        deviceIndex: HIDPPDeviceIndex,
        limit: Int = 256
    ) -> [HIDPPDivertUnrecoveredManifest] {
        var matched: [HIDPPDivertUnrecoveredManifest] = []
        for url in recentManifestURLs(limit: limit) {
            guard !isRestored(url) else { continue }
            guard let manifest = try? read(url),
                  manifest.deviceIndex == deviceIndex.rawValue,
                  manifest.endpoint.matches(endpoint)
            else { continue }
            matched.append(HIDPPDivertUnrecoveredManifest(url: url, manifest: manifest))
        }
        return matched
    }

    public func writeReceipt(
        _ receipt: HIDPPDivertRecoveryReceipt,
        nextTo manifestURL: URL
    ) throws -> URL {
        let url = receiptURL(for: manifestURL)
        try HIDPPDurableFile.writeJSON(receipt, to: url)
        return url
    }

    private func recentManifestURLs(limit: Int) -> [URL] {
        guard limit > 0,
              let urls = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: nil
              )
        else { return [] }
        return Array(
            urls
                .filter {
                    let name = $0.lastPathComponent
                    return name.hasPrefix("manifest-")
                        && name.hasSuffix(".json")
                        && !name.hasSuffix(".restore.json")
                }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
                .prefix(limit)
        )
    }
}

public struct HIDPPDivertUnrecoveredManifest: Sendable, Equatable {
    public let url: URL
    public let manifest: HIDPPDivertRecoveryManifest

    public init(url: URL, manifest: HIDPPDivertRecoveryManifest) {
        self.url = url
        self.manifest = manifest
    }
}

public enum HIDPPDivertStaleRecoveryResult: Sendable, Equatable {
    case nonePending
    case recovered([HIDPPDivertRecoveryReceipt])
    case heldByLiveLease(ownerPID: Int32)
    case conflict(manifestPath: String, receipt: HIDPPDivertRecoveryReceipt)
    case notVerifiable(manifestPath: String, receipt: HIDPPDivertRecoveryReceipt)

    public var isClearForArming: Bool {
        switch self {
        case .nonePending, .recovered: true
        case .heldByLiveLease, .conflict, .notVerifiable: false
        }
    }
}

public enum HIDPPDivertRecoveryOutcome: String, Codable, Sendable, Equatable {
    case restored
    case alreadyClear
    case conflict
    case notVerifiable
}

public struct HIDPPDivertRecoveryControlResult: Codable, Sendable, Equatable {
    public let controlID: UInt16
    public let outcome: HIDPPDivertRecoveryOutcome
    public let detail: String?

    public init(
        controlID: HIDPPControlID,
        outcome: HIDPPDivertRecoveryOutcome,
        detail: String? = nil
    ) {
        self.controlID = controlID.rawValue
        self.outcome = outcome
        self.detail = detail
    }
}

public struct HIDPPDivertRecoveryReceipt: Codable, Sendable, Equatable {
    public let manifestPath: String
    public let recoveredAt: Date
    public let results: [HIDPPDivertRecoveryControlResult]

    public var restored: Bool {
        results.allSatisfy {
            $0.outcome == .restored || $0.outcome == .alreadyClear
        }
    }

    public init(
        manifestPath: String,
        recoveredAt: Date = Date(),
        results: [HIDPPDivertRecoveryControlResult]
    ) {
        self.manifestPath = manifestPath
        self.recoveredAt = recoveredAt
        self.results = results
    }
}

/// Restores only the temporary divert bit recorded in the manifest. It never
/// changes persistent diversion, raw XY, analytics, raw wheel or remapping, so
/// a successful receipt does not imply those fields were rewritten.
public struct HIDPPDivertRecovery: Sendable {
    public init() {}

    public func recover(
        manifest: HIDPPDivertRecoveryManifest,
        manifestPath: String,
        feature: HIDPPReprogControlsFeature,
        beforeWrite: @Sendable () async throws -> Void = {}
    ) async throws -> HIDPPDivertRecoveryReceipt {
        try manifest.validate()
        var results: [HIDPPDivertRecoveryControlResult] = []
        results.reserveCapacity(manifest.controls.count)

        for record in manifest.controls.reversed() {
            do {
                let current = try await feature.reporting(for: record.controlID)
                let expectedNonDivert = record.originalReporting.flags
                    .intersection(.nonDivertState)
                let currentNonDivert = current.flags
                    .intersection(.nonDivertState)
                guard currentNonDivert == expectedNonDivert,
                      current.remap == record.originalReporting.remapControlID
                else {
                    results.append(
                        HIDPPDivertRecoveryControlResult(
                            controlID: record.controlID,
                            outcome: .conflict,
                            detail: String(
                                format: "reporting changed outside this manifest: flags=0x%04x remap=%@",
                                current.flags.rawValue,
                                current.remap?.description ?? "self"
                            )
                        )
                    )
                    continue
                }
                guard current.isDiverted else {
                    results.append(
                        HIDPPDivertRecoveryControlResult(
                            controlID: record.controlID,
                            outcome: .alreadyClear
                        )
                    )
                    continue
                }
                guard !record.originalReporting.flags.isDiverted else {
                    results.append(
                        HIDPPDivertRecoveryControlResult(
                            controlID: record.controlID,
                            outcome: .conflict,
                            detail: "manifest recorded an already-diverted control"
                        )
                    )
                    continue
                }

                _ = try await feature.setTemporaryDivert(
                    false,
                    for: record.controlID,
                    beforeWrite: beforeWrite
                )
                results.append(
                    HIDPPDivertRecoveryControlResult(
                        controlID: record.controlID,
                        outcome: .restored
                    )
                )
            } catch {
                results.append(
                    HIDPPDivertRecoveryControlResult(
                        controlID: record.controlID,
                        outcome: .notVerifiable,
                        detail: String(describing: error)
                    )
                )
            }
        }

        return HIDPPDivertRecoveryReceipt(
            manifestPath: manifestPath,
            results: results
        )
    }

    /// Recovers only unrecovered manifests written by DeskFuse for this exact
    /// endpoint and device index. Third-party diverts (no matching manifest,
    /// or non-divert flags / remap modified outside the manifest) are never
    /// cleared.
    public func recoverUnrecoveredManifests(
        endpoint: HIDPPHIDEndpointIdentity,
        deviceIndex: HIDPPDeviceIndex,
        feature: HIDPPReprogControlsFeature,
        stateStore: HIDPPDivertStateStore,
        leaseStore: HIDPPDivertLeaseStore? = nil,
        beforeWrite: @Sendable () async throws -> Void = {}
    ) async throws -> HIDPPDivertStaleRecoveryResult {
        let endpointRecord = HIDPPDivertEndpointRecord(identity: endpoint)
        if let leaseStore,
           let lease = try? leaseStore.load(for: endpointRecord),
           lease.ownerPID != getpid(),
           Self.processIsAlive(lease.ownerPID)
        {
            return .heldByLiveLease(ownerPID: lease.ownerPID)
        }

        let pending = stateStore.unrecoveredManifests(
            matching: endpoint,
            deviceIndex: deviceIndex
        )
        guard !pending.isEmpty else { return .nonePending }

        var receipts: [HIDPPDivertRecoveryReceipt] = []
        var verifiedClear: [HIDPPControlID: HIDPPDivertReportingRecord] = [:]

        for entry in pending {
            let canReuseVerifiedClear = entry.manifest.controls.allSatisfy { record in
                guard let known = verifiedClear[record.controlID] else { return false }
                let expectedNonDivert = record.originalReporting.flags.intersection(.nonDivertState)
                let knownNonDivert = known.flags.intersection(.nonDivertState)
                return knownNonDivert == expectedNonDivert
                    && known.remapControlID == record.originalReporting.remapControlID
            }

            let receipt: HIDPPDivertRecoveryReceipt
            if canReuseVerifiedClear {
                receipt = HIDPPDivertRecoveryReceipt(
                    manifestPath: entry.url.path,
                    results: entry.manifest.controls.reversed().map {
                        HIDPPDivertRecoveryControlResult(
                            controlID: $0.controlID,
                            outcome: .alreadyClear
                        )
                    }
                )
            } else {
                receipt = try await recover(
                    manifest: entry.manifest,
                    manifestPath: entry.url.path,
                    feature: feature,
                    beforeWrite: beforeWrite
                )
            }

            _ = try? stateStore.writeReceipt(receipt, nextTo: entry.url)

            if receipt.restored {
                receipts.append(receipt)
                for record in entry.manifest.controls {
                    verifiedClear[record.controlID] = record.originalReporting
                }
                continue
            }

            if receipt.results.contains(where: { $0.outcome == .conflict }) {
                return .conflict(manifestPath: entry.url.path, receipt: receipt)
            }
            return .notVerifiable(manifestPath: entry.url.path, receipt: receipt)
        }

        return .recovered(receipts)
    }

    private static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
