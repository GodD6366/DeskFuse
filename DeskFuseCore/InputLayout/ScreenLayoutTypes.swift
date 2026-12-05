import Foundation

/// Bounds for a layout that can be persisted and routed without unbounded work.
///
/// The limits mirror the existing input wire contract (16 displays per device)
/// and the native preferences cap (device keys are bounded), while leaving room
/// for a small multi-device desktop.
public enum ScreenLayoutLimits {
    /// Local device plus the eight simultaneous peer sessions managed by the app.
    public static let maximumDevices = 9
    public static let maximumDisplays = 32
    public static let maximumDisplaysPerDevice = 16
    public static let maximumCoordinate = 1_000_000.0
    public static let minimumDisplaySize = 1.0
    /// Rectangles whose edges are within this distance are treated as touching.
    /// Any real overlap larger than this is rejected.
    public static let contactTolerance = 0.5
    public static let minimumSeamLength = 1.0
    /// Edge crossing stays disarmed this long after control returns. The return
    /// warp already lands the cursor 7 px inside the edge (beyond the 2 px trigger
    /// zone), so this only drops stale pre-warp samples; a longer guard pins the
    /// cursor at the edge when the user immediately crosses back.
    public static let returnRecrossGuardMilliseconds: UInt64 = 100
    public static let maximumPersistedBytes = 512 * 1024
    public static let filePermissions = 0o600
}

/// Geometry violations that do not depend on a display identity.
public enum ScreenLayoutGeometryError: Error, Equatable, Sendable {
    case nonFinite
    case outOfRange
    case tooSmall
}

public enum ScreenLayoutError: Error, Equatable, Sendable {
    case empty
    case unsupportedSchema(Int)
    case tooManyDevices(limit: Int)
    case tooManyDisplays(limit: Int)
    case tooManyDisplaysPerDevice(device: String, limit: Int)
    case duplicateDisplay(ScreenLayoutDisplayKey)
    case invalidDeviceFingerprint(String)
    case invalidDisplayID(String)
    case invalidName
    case invalidRevision
    case geometry(ScreenLayoutGeometryError, ScreenLayoutDisplayKey)
    case invalidNativeBounds(ScreenLayoutDisplayKey)
    case overlap(ScreenLayoutDisplayKey, ScreenLayoutDisplayKey)
    case missingLocalDisplay(device: String)
    case unexpectedLocalDevice(String)
    case roleMismatch(ScreenLayoutDisplayKey)
    case unknownDisplay(ScreenLayoutDisplayKey)
    case duplicatePeerDevice(String)
    case emptyPeerDisplays(String)
    case noAvailablePlacement
}

extension ScreenLayoutError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .empty: "screen layout has no displays"
        case let .unsupportedSchema(schema): "unsupported screen layout schema \(schema)"
        case let .tooManyDevices(limit): "screen layout exceeds \(limit) devices"
        case let .tooManyDisplays(limit): "screen layout exceeds \(limit) displays"
        case let .tooManyDisplaysPerDevice(_, limit): "a device exceeds \(limit) displays"
        case let .duplicateDisplay(key): "duplicate display \(key.displayID)"
        case .invalidDeviceFingerprint: "invalid device fingerprint"
        case .invalidDisplayID: "invalid display identifier"
        case .invalidName: "invalid display name"
        case .invalidRevision: "invalid layout revision"
        case .geometry(.nonFinite, _): "display geometry is not finite"
        case .geometry(.outOfRange, _): "display geometry is out of range"
        case .geometry(.tooSmall, _): "display geometry is too small"
        case .invalidNativeBounds: "invalid native display bounds"
        case let .overlap(first, second): "displays \(first.displayID) and \(second.displayID) overlap"
        case .missingLocalDisplay: "screen layout has no local display"
        case .unexpectedLocalDevice: "screen layout mixes local devices"
        case .roleMismatch: "display role does not match its device"
        case .unknownDisplay: "display is not part of the layout"
        case .duplicatePeerDevice: "peer device is listed twice"
        case .emptyPeerDisplays: "peer has no displays"
        case .noAvailablePlacement: "no non-overlapping place is available for the display"
        }
    }
}

/// An edge of a display in the shared layout space.
public enum ScreenLayoutEdge: String, CaseIterable, Codable, Sendable {
    case left
    case right
    case above
    case below

    public var opposite: ScreenLayoutEdge {
        switch self {
        case .left: .right
        case .right: .left
        case .above: .below
        case .below: .above
        }
    }

    /// A vertical edge runs along the y axis (`left`/`right`).
    public var isVertical: Bool { self == .left || self == .right }
}

/// A closed interval in layout coordinates.
public struct ScreenLayoutInterval: Hashable, Codable, Sendable {
    public let lower: Double
    public let upper: Double

    public init(lower: Double, upper: Double) throws {
        guard lower.isFinite, upper.isFinite else { throw ScreenLayoutGeometryError.nonFinite }
        guard lower <= upper else { throw ScreenLayoutGeometryError.outOfRange }
        guard abs(lower) <= ScreenLayoutLimits.maximumCoordinate,
              abs(upper) <= ScreenLayoutLimits.maximumCoordinate else { throw ScreenLayoutGeometryError.outOfRange }
        self.lower = lower
        self.upper = upper
    }

    public var length: Double { upper - lower }
    public var middle: Double { (lower + upper) / 2 }

    /// Only for values already proven finite and ordered by a validated rect.
    init(uncheckedLower lower: Double, upper: Double) {
        self.lower = lower
        self.upper = upper
    }

    public func contains(_ value: Double, tolerance: Double = 0) -> Bool {
        value >= lower - tolerance && value <= upper + tolerance
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            lower: values.decode(Double.self, forKey: .lower),
            upper: values.decode(Double.self, forKey: .upper)
        )
    }
}

/// A rectangle in the shared layout coordinate space.
///
/// The rectangle is a logical arrangement, not necessarily the native display
/// resolution. Editing the width or height scales movement across that display
/// without changing the native bounds used for pointer injection.
public struct ScreenLayoutRect: Hashable, Codable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard [x, y, width, height].allSatisfy(\.isFinite) else {
            throw ScreenLayoutGeometryError.nonFinite
        }
        guard width >= ScreenLayoutLimits.minimumDisplaySize,
              height >= ScreenLayoutLimits.minimumDisplaySize else {
            throw ScreenLayoutGeometryError.tooSmall
        }
        guard abs(x) <= ScreenLayoutLimits.maximumCoordinate,
              abs(y) <= ScreenLayoutLimits.maximumCoordinate,
              abs(x + width) <= ScreenLayoutLimits.maximumCoordinate,
              abs(y + height) <= ScreenLayoutLimits.maximumCoordinate else {
            throw ScreenLayoutGeometryError.outOfRange
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(origin: InputAnchor, size: (width: Double, height: Double)) throws {
        try self.init(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var middleX: Double { x + width / 2 }
    public var middleY: Double { y + height / 2 }

    public func translated(dx: Double, dy: Double) throws -> ScreenLayoutRect {
        try ScreenLayoutRect(x: x + dx, y: y + dy, width: width, height: height)
    }

    public func intersects(_ other: ScreenLayoutRect, tolerance: Double = ScreenLayoutLimits.contactTolerance) -> Bool {
        let overlapX = min(maxX, other.maxX) - max(minX, other.minX)
        let overlapY = min(maxY, other.maxY) - max(minY, other.minY)
        return overlapX > tolerance && overlapY > tolerance
    }

    public func contains(_ point: InputAnchor) -> Bool {
        point.x >= minX && point.x < maxX && point.y >= minY && point.y < maxY
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: values.decode(Double.self, forKey: .x),
            y: values.decode(Double.self, forKey: .y),
            width: values.decode(Double.self, forKey: .width),
            height: values.decode(Double.self, forKey: .height)
        )
    }
}

/// Stable, bounded identity for one display of one paired device.
public struct ScreenLayoutDisplayKey: Hashable, Codable, Sendable, Comparable {
    public let deviceFingerprint: String
    public let displayID: String

    public init(deviceFingerprint: String, displayID: String) throws {
        let compact = String(deviceFingerprint.filter { !$0.isWhitespace && $0 != ":" })
        guard let device = try? DeviceID(fullFingerprint: compact) else {
            throw ScreenLayoutError.invalidDeviceFingerprint(String(compact.prefix(96)))
        }
        guard !displayID.isEmpty, displayID.utf8.count <= 128,
              !displayID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ScreenLayoutError.invalidDisplayID(String(displayID.prefix(96)))
        }
        self.deviceFingerprint = device.fingerprint
        self.displayID = displayID
    }

    public init(device: DeviceID, displayID: String) throws {
        try self.init(deviceFingerprint: device.fingerprint, displayID: displayID)
    }

    public var deviceID: DeviceID? { try? DeviceID(fullFingerprint: deviceFingerprint) }

    public static func < (lhs: ScreenLayoutDisplayKey, rhs: ScreenLayoutDisplayKey) -> Bool {
        lhs.deviceFingerprint == rhs.deviceFingerprint
            ? lhs.displayID < rhs.displayID
            : lhs.deviceFingerprint < rhs.deviceFingerprint
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            deviceFingerprint: values.decode(String.self, forKey: .deviceFingerprint),
            displayID: values.decode(String.self, forKey: .displayID)
        )
    }
}

public enum ScreenLayoutDisplayRole: String, Codable, Sendable, CaseIterable {
    case local
    case remote
}

/// One display in the shared desktop.
///
/// `frame` is the editable layout rectangle. `nativeBounds` is the coordinate
/// space that receives injected points: the local CG global desktop for local
/// displays, or the peer-advertised bounds for remote displays.
public struct ScreenLayoutDisplay: Hashable, Codable, Sendable {
    public let key: ScreenLayoutDisplayKey
    public let name: String
    public let role: ScreenLayoutDisplayRole
    public let frame: ScreenLayoutRect
    public let nativeBounds: InputDisplayBounds

    public init(
        key: ScreenLayoutDisplayKey,
        name: String,
        role: ScreenLayoutDisplayRole,
        frame: ScreenLayoutRect,
        nativeBounds: InputDisplayBounds
    ) throws {
        guard !name.isEmpty, name.utf8.count <= 128,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ScreenLayoutError.invalidName
        }
        self.key = key
        self.name = name
        self.role = role
        self.frame = frame
        self.nativeBounds = nativeBounds
    }

    public var deviceFingerprint: String { key.deviceFingerprint }
    public var isLocal: Bool { role == .local }

    /// Layout points per native point. A value below one means the display was
    /// shrunk in the layout and pointer travel across it is compressed.
    public var scaleX: Double { frame.width / nativeBounds.width }
    public var scaleY: Double { frame.height / nativeBounds.height }

    public func withFrame(_ frame: ScreenLayoutRect) throws -> ScreenLayoutDisplay {
        try ScreenLayoutDisplay(key: key, name: name, role: role, frame: frame, nativeBounds: nativeBounds)
    }

    public func updating(name: String, nativeBounds: InputDisplayBounds) throws -> ScreenLayoutDisplay {
        try ScreenLayoutDisplay(key: key, name: name, role: role, frame: frame, nativeBounds: nativeBounds)
    }

    public func layoutPoint(fromNative point: InputAnchor) -> InputAnchor {
        InputAnchor(
            x: frame.minX + (point.x - nativeBounds.x) * scaleX,
            y: frame.minY + (point.y - nativeBounds.y) * scaleY
        )
    }

    public func nativePoint(fromLayout point: InputAnchor) -> InputAnchor {
        InputAnchor(
            x: nativeBounds.x + (point.x - frame.minX) / max(scaleX, .leastNonzeroMagnitude),
            y: nativeBounds.y + (point.y - frame.minY) / max(scaleY, .leastNonzeroMagnitude)
        )
    }

    public func nativeFraction(of point: InputAnchor) -> InputAnchor {
        InputAnchor(
            x: (point.x - nativeBounds.x) / max(nativeBounds.width, 1),
            y: (point.y - nativeBounds.y) / max(nativeBounds.height, 1)
        )
    }

    public func layoutPoint(fraction: InputAnchor) -> InputAnchor {
        InputAnchor(
            x: frame.minX + fraction.x * frame.width,
            y: frame.minY + fraction.y * frame.height
        )
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            key: values.decode(ScreenLayoutDisplayKey.self, forKey: .key),
            name: values.decode(String.self, forKey: .name),
            role: values.decode(ScreenLayoutDisplayRole.self, forKey: .role),
            frame: values.decode(ScreenLayoutRect.self, forKey: .frame),
            nativeBounds: values.decode(InputDisplayBounds.self, forKey: .nativeBounds)
        )
    }
}

/// One paired device and its displays. Exactly one peer entry per fingerprint.
public struct ScreenLayoutPeer: Equatable, Sendable {
    public let deviceFingerprint: String
    public let role: ScreenLayoutDisplayRole
    public let displays: [ScreenLayoutDisplayKey]

    public var isLocal: Bool { role == .local }
}

/// Two displays whose corners touch without sharing a routable edge segment.
public struct ScreenLayoutCornerContact: Hashable, Sendable {
    public let first: ScreenLayoutDisplayKey
    public let second: ScreenLayoutDisplayKey

    init(_ first: ScreenLayoutDisplayKey, _ second: ScreenLayoutDisplayKey) {
        if first < second {
            self.first = first
            self.second = second
        } else {
            self.first = second
            self.second = first
        }
    }
}

/// A directed, precisely bounded edge segment between two displays.
///
/// Only the overlap interval routes. The rest of the edge is a wall, so a
/// smaller display beside a larger one does not inherit the whole edge.
public struct ScreenLayoutSeam: Hashable, Codable, Sendable {
    public let source: ScreenLayoutDisplayKey
    public let sourceEdge: ScreenLayoutEdge
    public let target: ScreenLayoutDisplayKey
    public let targetEdge: ScreenLayoutEdge
    /// Shared along-edge interval in layout coordinates.
    public let overlap: ScreenLayoutInterval
    public let sourceSpan: ScreenLayoutInterval
    public let targetSpan: ScreenLayoutInterval
    /// Positive is a gap, negative is a tolerated sub-point overlap.
    public let gap: Double
}

/// Why a geometric crossing could not be turned into a route.
public enum ScreenLayoutBlock: Equatable, Sendable {
    case unknownDisplay(ScreenLayoutDisplayKey)
    case targetUnavailable([ScreenLayoutDisplayKey])
    case ambiguousTargets(edge: ScreenLayoutEdge, targets: [ScreenLayoutDisplayKey])
    case cornerAmbiguous(edges: [ScreenLayoutEdge])
}

public enum ScreenLayoutCrossingIntent: String, Equatable, Sendable {
    /// The pointer leaves a local display and should start controlling a peer.
    case enterRemote
    /// The pointer moves between two remote displays. A new display lease is
    /// still required, but the controller does not change.
    case switchRemote
    /// The pointer returns to any local display; stop the remote lease.
    case returnLocal
    /// The pointer moves between local displays. macOS owns this crossing.
    case localNative
}

public struct ScreenLayoutCrossing: Equatable, Sendable {
    public let intent: ScreenLayoutCrossingIntent
    public let seam: ScreenLayoutSeam
    public let source: ScreenLayoutDisplayKey
    public let target: ScreenLayoutDisplay
    public let entry: InputAnchor
    /// The fraction along the target entry edge, before the entry inset.
    public let entryFraction: Double
    /// Overshoot preserved from an unclamped remote pointer, in target points.
    public let overshoot: Double

    public var targetKey: ScreenLayoutDisplayKey { target.key }
    public var targetIsLocal: Bool { target.role == .local }
    public var requiresLeaseChange: Bool { intent != .localNative }
}

public enum ScreenLayoutDecision: Equatable, Sendable {
    case stay
    case blocked(ScreenLayoutBlock)
    case cross(ScreenLayoutCrossing)

    public var crossing: ScreenLayoutCrossing? {
        if case let .cross(crossing) = self { crossing } else { nil }
    }
}

public struct ScreenLayoutRoutingOptions: Equatable, Sendable {
    /// A clamped local pointer must be this close to an edge to hand off.
    public var localEdgeInset: Double
    /// Preserve how far an integrated remote pointer went past the seam.
    public var preservesRemoteOvershoot: Bool
    public var requiresOutwardMotion: Bool

    public init(
        localEdgeInset: Double = 2,
        preservesRemoteOvershoot: Bool = true,
        requiresOutwardMotion: Bool = true
    ) {
        self.localEdgeInset = localEdgeInset
        self.preservesRemoteOvershoot = preservesRemoteOvershoot
        self.requiresOutwardMotion = requiresOutwardMotion
    }

    public static let standard = ScreenLayoutRoutingOptions()
}

extension InputDisplayBounds: Codable {
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: values.decode(Double.self, forKey: .x),
            y: values.decode(Double.self, forKey: .y),
            width: values.decode(Double.self, forKey: .width),
            height: values.decode(Double.self, forKey: .height)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(x, forKey: .x)
        try values.encode(y, forKey: .y)
        try values.encode(width, forKey: .width)
        try values.encode(height, forKey: .height)
    }

    private enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }
}

extension InputDisplayBounds: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(x)
        hasher.combine(y)
        hasher.combine(width)
        hasher.combine(height)
    }
}
