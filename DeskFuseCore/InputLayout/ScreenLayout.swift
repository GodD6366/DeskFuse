import Foundation

/// A validated desktop of local and remote displays in one shared layout space.
///
/// The type carries exactly one local device (the machine that owns the pointer)
/// and any number of peers. A layout never grants input, opens a lease, or
/// captures events; routing only produces a target and an entry point.
public struct ScreenLayout: Equatable, Sendable {
    public static let currentSchema = 1

    public let schema: Int
    /// Canonical full fingerprint of the device that owns the pointer.
    public let localDevice: String
    public let revision: UInt64
    public let displays: [ScreenLayoutDisplay]

    public init(
        localDevice: DeviceID,
        displays: [ScreenLayoutDisplay],
        revision: UInt64 = 1
    ) throws {
        try self.init(
            localDeviceFingerprint: localDevice.fingerprint,
            displays: displays,
            revision: revision
        )
    }

    public init(
        localDeviceFingerprint: String,
        displays: [ScreenLayoutDisplay],
        revision: UInt64 = 1
    ) throws {
        guard let device = try? DeviceID(fullFingerprint: localDeviceFingerprint) else {
            throw ScreenLayoutError.invalidDeviceFingerprint(
                String(localDeviceFingerprint.prefix(96))
            )
        }
        let ordered = displays.sorted(by: Self.displayOrder)
        try Self.validateStructure(
            localDevice: device.fingerprint,
            displays: ordered,
            revision: revision
        )
        self.schema = Self.currentSchema
        self.localDevice = device.fingerprint
        self.revision = revision
        self.displays = ordered
    }

    public var localDeviceID: DeviceID? { try? DeviceID(fullFingerprint: localDevice) }
    public var localDisplays: [ScreenLayoutDisplay] { displays.filter(\.isLocal) }
    public var remoteDisplays: [ScreenLayoutDisplay] { displays.filter { !$0.isLocal } }

    public func display(_ key: ScreenLayoutDisplayKey) -> ScreenLayoutDisplay? {
        displays.first { $0.key == key }
    }

    /// Local display currently containing a CG global point.
    public func localDisplay(containing nativePoint: InputAnchor) -> ScreenLayoutDisplay? {
        localDisplays.first { display in
            let bounds = display.nativeBounds
            return nativePoint.x >= bounds.x && nativePoint.x < bounds.x + bounds.width
                && nativePoint.y >= bounds.y && nativePoint.y < bounds.y + bounds.height
        }
    }

    public func displays(of device: String) -> [ScreenLayoutDisplay] {
        displays.filter { $0.key.deviceFingerprint == device }
    }

    public var peers: [ScreenLayoutPeer] {
        let groups = Dictionary(grouping: displays, by: \.key.deviceFingerprint)
        return groups.keys.sorted().map { device in
            let group = groups[device] ?? []
            return ScreenLayoutPeer(
                deviceFingerprint: device,
                role: device == localDevice ? .local : .remote,
                displays: group.map(\.key).sorted()
            )
        }.sorted { lhs, rhs in
            lhs.isLocal == rhs.isLocal ? lhs.deviceFingerprint < rhs.deviceFingerprint : lhs.isLocal
        }
    }

    public func validated() throws -> ScreenLayout {
        try ScreenLayout(
            localDeviceFingerprint: localDevice,
            displays: displays,
            revision: revision
        )
    }

    /// Returns a layout keeping all local displays and only remote displays
    /// whose device fingerprint is in `includedPeers`.
    public func filteringPeers(_ includedPeers: Set<String>) throws -> ScreenLayout {
        let kept = displays.filter { $0.isLocal || includedPeers.contains($0.deviceFingerprint) }
        return try ScreenLayout(
            localDeviceFingerprint: localDevice,
            displays: kept,
            revision: revision
        )
    }

    /// Re-labels `localDevice` and per-display roles so a layout authored on a
    /// peer can be adopted locally while keeping exact 2D coordinates identical.
    public func retargeted(toLocalDevice device: DeviceID, revision: UInt64? = nil) throws -> ScreenLayout {
        let localFP = device.fingerprint
        let remapped = try displays.map { display in
            try ScreenLayoutDisplay(
                key: display.key,
                name: display.name,
                role: display.key.deviceFingerprint == localFP ? .local : .remote,
                frame: display.frame,
                nativeBounds: display.nativeBounds
            )
        }
        return try ScreenLayout(
            localDeviceFingerprint: localFP,
            displays: remapped,
            revision: revision ?? self.revision
        )
    }

    // MARK: Editing

    public func replacingFrame(
        of key: ScreenLayoutDisplayKey,
        with frame: ScreenLayoutRect
    ) throws -> ScreenLayout {
        guard let index = displays.firstIndex(where: { $0.key == key }) else {
            throw ScreenLayoutError.unknownDisplay(key)
        }
        var next = displays
        next[index] = try displays[index].withFrame(frame)
        return try ScreenLayout(
            localDeviceFingerprint: localDevice,
            displays: next,
            revision: revision &+ 1
        )
    }

    public func replacingDisplay(_ display: ScreenLayoutDisplay) throws -> ScreenLayout {
        guard let index = displays.firstIndex(where: { $0.key == display.key }) else {
            throw ScreenLayoutError.unknownDisplay(display.key)
        }
        guard displays[index].role == display.role else {
            throw ScreenLayoutError.roleMismatch(display.key)
        }
        var next = displays
        next[index] = display
        return try ScreenLayout(
            localDeviceFingerprint: localDevice,
            displays: next,
            revision: revision &+ 1
        )
    }

    public func updatingDisplays(
        _ newDisplays: [ScreenLayoutDisplay],
        revision newRevision: UInt64? = nil
    ) throws -> ScreenLayout {
        try ScreenLayout(
            localDeviceFingerprint: localDevice,
            displays: newDisplays,
            revision: newRevision ?? revision &+ 1
        )
    }

    // MARK: Seams

    public func seams(from source: ScreenLayoutDisplayKey) -> [ScreenLayoutSeam] {
        ScreenLayoutEdge.allCases.flatMap { seams(from: source, edge: $0) }
    }

    public func seams(
        from source: ScreenLayoutDisplayKey,
        edge: ScreenLayoutEdge
    ) -> [ScreenLayoutSeam] {
        guard let sourceDisplay = display(source) else { return [] }
        return displays.compactMap { targetDisplay in
            targetDisplay.key == source ? nil : seam(source: sourceDisplay, target: targetDisplay, edge: edge)
        }.sorted { lhs, rhs in
            lhs.overlap.lower == rhs.overlap.lower
                ? lhs.target < rhs.target
                : lhs.overlap.lower < rhs.overlap.lower
        }
    }

    public func seam(
        between first: ScreenLayoutDisplayKey,
        and second: ScreenLayoutDisplayKey
    ) -> ScreenLayoutSeam? {
        seams(from: first).first { $0.target == second }
    }

    public func allSeams() -> [ScreenLayoutSeam] {
        displays.flatMap { display in seams(from: display.key) }
    }

    public func diagnostics() -> ScreenLayoutDiagnostics {
        let seams = allSeams()
        let corners = cornerContacts(excluding: seams)
        let keys = Set(displays.map(\.key))
        var reachable = Set(localDisplays.map(\.key))
        var frontier = Array(reachable)
        while let current = frontier.popLast() {
            for seam in seams where seam.source == current || seam.target == current {
                let next = seam.source == current ? seam.target : seam.source
                if keys.contains(next), reachable.insert(next).inserted {
                    frontier.append(next)
                }
            }
        }
        return ScreenLayoutDiagnostics(
            seams: seams,
            cornerContacts: corners,
            disconnectedDisplays: keys.subtracting(reachable).sorted(),
            nativeLocalSeams: seams.filter { seam in
                guard let source = display(seam.source), let target = display(seam.target) else { return false }
                return source.isLocal && target.isLocal
            }
        )
    }

    // MARK: Validation

    private static func displayOrder(_ lhs: ScreenLayoutDisplay, _ rhs: ScreenLayoutDisplay) -> Bool {
        if lhs.role != rhs.role { return lhs.role == .local }
        if lhs.key.deviceFingerprint != rhs.key.deviceFingerprint {
            return lhs.key.deviceFingerprint < rhs.key.deviceFingerprint
        }
        return lhs.key.displayID < rhs.key.displayID
    }

    private static func validateStructure(
        localDevice: String,
        displays: [ScreenLayoutDisplay],
        revision: UInt64
    ) throws {
        guard !displays.isEmpty else { throw ScreenLayoutError.empty }
        guard revision > 0 else { throw ScreenLayoutError.invalidRevision }
        guard displays.count <= ScreenLayoutLimits.maximumDisplays else {
            throw ScreenLayoutError.tooManyDisplays(limit: ScreenLayoutLimits.maximumDisplays)
        }

        var seenDisplays = Set<ScreenLayoutDisplayKey>()
        var perDevice: [String: Int] = [:]
        var hasLocal = false
        for display in displays {
            let expectedRole: ScreenLayoutDisplayRole =
                display.key.deviceFingerprint == localDevice ? .local : .remote
            guard display.role == expectedRole else {
                throw ScreenLayoutError.roleMismatch(display.key)
            }
            hasLocal = hasLocal || display.role == .local
            guard seenDisplays.insert(display.key).inserted else {
                throw ScreenLayoutError.duplicateDisplay(display.key)
            }
            perDevice[display.key.deviceFingerprint, default: 0] += 1
            guard perDevice[display.key.deviceFingerprint, default: 0] <= ScreenLayoutLimits.maximumDisplaysPerDevice else {
                throw ScreenLayoutError.tooManyDisplaysPerDevice(
                    device: display.key.deviceFingerprint,
                    limit: ScreenLayoutLimits.maximumDisplaysPerDevice
                )
            }
        }
        guard hasLocal else { throw ScreenLayoutError.missingLocalDisplay(device: localDevice) }
        guard perDevice.count <= ScreenLayoutLimits.maximumDevices else {
            throw ScreenLayoutError.tooManyDevices(limit: ScreenLayoutLimits.maximumDevices)
        }

        for index in displays.indices {
            for other in displays.index(after: index)..<displays.endIndex where
                displays[index].frame.intersects(displays[other].frame) {
                throw ScreenLayoutError.overlap(displays[index].key, displays[other].key)
            }
        }
    }

    private func seam(
        source: ScreenLayoutDisplay,
        target: ScreenLayoutDisplay,
        edge: ScreenLayoutEdge
    ) -> ScreenLayoutSeam? {
        let tolerance = ScreenLayoutLimits.contactTolerance
        let sourceFrame = source.frame
        let targetFrame = target.frame

        let gap: Double
        let targetEdge: ScreenLayoutEdge
        let sourceSpan: ScreenLayoutInterval
        let targetSpan: ScreenLayoutInterval
        switch edge {
        case .right:
            gap = targetFrame.minX - sourceFrame.maxX
            targetEdge = .left
            sourceSpan = interval(sourceFrame.minY, sourceFrame.maxY)
            targetSpan = interval(targetFrame.minY, targetFrame.maxY)
        case .left:
            gap = sourceFrame.minX - targetFrame.maxX
            targetEdge = .right
            sourceSpan = interval(sourceFrame.minY, sourceFrame.maxY)
            targetSpan = interval(targetFrame.minY, targetFrame.maxY)
        case .below:
            gap = targetFrame.minY - sourceFrame.maxY
            targetEdge = .above
            sourceSpan = interval(sourceFrame.minX, sourceFrame.maxX)
            targetSpan = interval(targetFrame.minX, targetFrame.maxX)
        case .above:
            gap = sourceFrame.minY - targetFrame.maxY
            targetEdge = .below
            sourceSpan = interval(sourceFrame.minX, sourceFrame.maxX)
            targetSpan = interval(targetFrame.minX, targetFrame.maxX)
        }

        guard abs(gap) <= tolerance else { return nil }
        let overlapLower = max(sourceSpan.lower, targetSpan.lower)
        let overlapUpper = min(sourceSpan.upper, targetSpan.upper)
        guard overlapUpper - overlapLower >= ScreenLayoutLimits.minimumSeamLength,
              let overlap = try? ScreenLayoutInterval(lower: overlapLower, upper: overlapUpper) else {
            return nil
        }
        return ScreenLayoutSeam(
            source: source.key,
            sourceEdge: edge,
            target: target.key,
            targetEdge: targetEdge,
            overlap: overlap,
            sourceSpan: sourceSpan,
            targetSpan: targetSpan,
            gap: gap
        )
    }

    private func interval(_ lower: Double, _ upper: Double) -> ScreenLayoutInterval {
        (try? ScreenLayoutInterval(lower: lower, upper: upper))
            ?? ScreenLayoutInterval(uncheckedLower: lower, upper: upper)
    }

    private func cornerContacts(excluding seams: [ScreenLayoutSeam]) -> [ScreenLayoutCornerContact] {
        let tolerance = ScreenLayoutLimits.contactTolerance
        let seamPairs = Set(seams.map { seam in
            seam.source < seam.target ? [seam.source, seam.target] : [seam.target, seam.source]
        })
        var contacts: [ScreenLayoutCornerContact] = []
        for index in displays.indices {
            for other in displays.index(after: index)..<displays.endIndex {
                let first = displays[index]
                let second = displays[other]
                if first.frame.intersects(second.frame) { continue }
                let pair = first.key < second.key ? [first.key, second.key] : [second.key, first.key]
                if seamPairs.contains(pair) { continue }
                let touchesX = abs(first.frame.maxX - second.frame.minX) <= tolerance
                    || abs(second.frame.maxX - first.frame.minX) <= tolerance
                let touchesY = abs(first.frame.maxY - second.frame.minY) <= tolerance
                    || abs(second.frame.maxY - first.frame.minY) <= tolerance
                if touchesX && touchesY {
                    contacts.append(ScreenLayoutCornerContact(first.key, second.key))
                }
            }
        }
        return contacts.sorted { lhs, rhs in
            lhs.first == rhs.first ? lhs.second < rhs.second : lhs.first < rhs.first
        }
    }
}

public struct ScreenLayoutDiagnostics: Equatable, Sendable {
    public let seams: [ScreenLayoutSeam]
    public let cornerContacts: [ScreenLayoutCornerContact]
    public let disconnectedDisplays: [ScreenLayoutDisplayKey]
    public let nativeLocalSeams: [ScreenLayoutSeam]
}

extension ScreenLayout: Codable {
    private enum CodingKeys: String, CodingKey {
        case schema, localDevice, revision, displays
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try values.decode(Int.self, forKey: .schema)
        guard schema == Self.currentSchema else {
            throw ScreenLayoutError.unsupportedSchema(schema)
        }
        let decoded = try ScreenLayout(
            localDeviceFingerprint: try values.decode(String.self, forKey: .localDevice),
            displays: try values.decode([ScreenLayoutDisplay].self, forKey: .displays),
            revision: try values.decode(UInt64.self, forKey: .revision)
        )
        self = decoded
    }
}
