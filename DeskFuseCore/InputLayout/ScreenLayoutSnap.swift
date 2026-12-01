import Foundation

/// Preview or drop-attach result for dragging a whole device's displays in 2D layout space.
public struct ScreenLayoutSnapResult: Equatable, Sendable {
    public let dx: Double
    public let dy: Double
    public let snapped: Bool
    /// Exact vertical seam coordinate in layout `pt` when horizontally touching a neighbor.
    public let guideX: Double?
    /// Exact horizontal seam coordinate in layout `pt` when vertically touching a neighbor.
    public let guideY: Double?
    /// Side of the stationary neighbor to which the moved device attached, when snapped.
    public let attachedEdge: ScreenLayoutEdge?

    public init(
        dx: Double,
        dy: Double,
        snapped: Bool,
        guideX: Double? = nil,
        guideY: Double? = nil,
        attachedEdge: ScreenLayoutEdge? = nil
    ) {
        self.dx = dx
        self.dy = dy
        self.snapped = snapped
        self.guideX = guideX
        self.guideY = guideY
        self.attachedEdge = attachedEdge
    }
}

extension ScreenLayout {
    /// Computes magnetic snapping for translating all displays belonging to `deviceFingerprint`
    /// as a rigid group while keeping that device's internal native screen arrangement intact.
    ///
    /// - Parameters:
    ///   - deviceFingerprint: Canonical device fingerprint of the device being dragged.
    ///   - dx: Desired horizontal translation in layout `pt`.
    ///   - dy: Desired vertical translation in layout `pt`.
    ///   - snapDistance: Maximum magnetic pull distance in layout `pt` during live dragging,
    ///     or `nil` on drop to force attachment to the nearest non-overlapping shared edge.
    public func previewDeviceMove(
        deviceFingerprint: String,
        dx: Double,
        dy: Double,
        snapDistance: Double?,
        ignoring ignoredKeys: Set<ScreenLayoutDisplayKey> = []
    ) throws -> ScreenLayoutSnapResult {
        guard dx.isFinite, dy.isFinite else {
            throw ScreenLayoutGeometryError.nonFinite
        }
        if let snapDistance, !snapDistance.isFinite || snapDistance < 0 {
            throw ScreenLayoutGeometryError.outOfRange
        }

        let moving = displays.filter { $0.key.deviceFingerprint == deviceFingerprint && !ignoredKeys.contains($0.key) }
        let stationary = displays.filter { $0.key.deviceFingerprint != deviceFingerprint && !ignoredKeys.contains($0.key) }
        guard !moving.isEmpty else {
            throw ScreenLayoutError.invalidDeviceFingerprint(String(deviceFingerprint.prefix(96)))
        }
        guard !stationary.isEmpty else {
            return ScreenLayoutSnapResult(dx: dx, dy: dy, snapped: false)
        }

        let alignmentThreshold = snapDistance ?? 48.0
        let tolerance = ScreenLayoutLimits.contactTolerance

        // When the raw drop position overlaps a stationary screen, prefer sliding out
        // along the axis of smaller overlap (matching desktop layout expectations).
        var maxOverlapArea = 0.0
        var overlapPrefersHorizontal: Bool?
        for a in moving {
            for b in stationary {
                let ox = min(a.frame.maxX + dx, b.frame.maxX) - max(a.frame.minX + dx, b.frame.minX)
                let oy = min(a.frame.maxY + dy, b.frame.maxY) - max(a.frame.minY + dy, b.frame.minY)
                if ox > tolerance, oy > tolerance {
                    let area = ox * oy
                    if area > maxOverlapArea {
                        maxOverlapArea = area
                        overlapPrefersHorizontal = ox <= oy
                    }
                }
            }
        }

        struct Candidate {
            let cost: Double
            let correction: Double
            let x: Double
            let y: Double
            let edge: ScreenLayoutEdge
            let guideX: Double?
            let guideY: Double?
        }

        var candidates: [Candidate] = []
        let axes = [true, false] // true = horizontal seam (left/right), false = vertical seam (above/below)

        for a in moving {
            let af = a.frame
            for b in stationary {
                let bf = b.frame
                for horizontal in axes {
                    let aStart = horizontal ? af.minY : af.minX
                    let aSize = horizontal ? af.height : af.width
                    let bStart = horizontal ? bf.minY : bf.minX
                    let bSize = horizontal ? bf.height : bf.width
                    let desired = horizontal ? dy : dx

                    let minOverlap = max(
                        ScreenLayoutLimits.minimumSeamLength,
                        min(32.0, min(aSize / 2.0, bSize / 2.0))
                    )
                    let low = bStart - aStart - aSize + minOverlap
                    let high = bStart + bSize - aStart - minOverlap
                    guard low <= high else { continue }

                    let alignedPositions: [(pos: Double, guide: Double)] = [
                        (bStart - aStart, bStart),
                        (bStart + bSize - aStart - aSize, bStart + bSize),
                        (bStart + bSize / 2.0 - aStart - aSize / 2.0, bStart + bSize / 2.0),
                    ]

                    var along = min(high, max(low, desired))
                    var crossGuide: Double?
                    if let bestAlign = alignedPositions.min(by: { abs($0.pos - desired) < abs($1.pos - desired) }),
                       abs(bestAlign.pos - desired) <= alignmentThreshold,
                       bestAlign.pos >= low - tolerance,
                       bestAlign.pos <= high + tolerance {
                        along = min(high, max(low, bestAlign.pos))
                        crossGuide = bestAlign.guide
                    }

                    let crossValues: [(value: Double, guide: Double?)] = [
                        (along, crossGuide),
                        (low, nil),
                        (high, nil),
                    ]

                    let seams: [(delta: Double, edge: ScreenLayoutEdge, guide: Double)] = horizontal
                        ? [
                            (bf.minX - af.maxX, .left, bf.minX),
                            (bf.maxX - af.minX, .right, bf.maxX),
                        ]
                        : [
                            (bf.minY - af.maxY, .above, bf.minY),
                            (bf.maxY - af.minY, .below, bf.maxY),
                        ]

                    for cross in crossValues {
                        for seam in seams {
                            let candX = horizontal ? seam.delta : cross.value
                            let candY = horizontal ? cross.value : seam.delta
                            let correction = hypot(candX - dx, candY - dy)

                            if let limit = snapDistance, correction > limit {
                                continue
                            }

                            if Self.translatedMovingOverlaps(moving: moving, stationary: stationary, dx: candX, dy: candY) {
                                continue
                            }

                            // When overlapping directly on drop, softly favor the axis of smaller overlap
                            // so nudging vertically/horizontally feels deterministic.
                            var cost = correction
                            if let preferred = overlapPrefersHorizontal, preferred != horizontal {
                                cost += 12.0
                            }

                            let guideX: Double? = horizontal ? seam.guide : cross.guide
                            let guideY: Double? = horizontal ? cross.guide : seam.guide
                            candidates.append(Candidate(
                                cost: cost,
                                correction: correction,
                                x: candX,
                                y: candY,
                                edge: seam.edge,
                                guideX: guideX,
                                guideY: guideY
                            ))
                        }
                    }
                }
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
            if lhs.correction != rhs.correction { return lhs.correction < rhs.correction }
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.y < rhs.y
        }

        if let best = candidates.first {
            return ScreenLayoutSnapResult(
                dx: best.x,
                dy: best.y,
                snapped: true,
                guideX: best.guideX,
                guideY: best.guideY,
                attachedEdge: best.edge
            )
        }

        if snapDistance != nil {
            return ScreenLayoutSnapResult(dx: dx, dy: dy, snapped: false)
        }
        throw ScreenLayoutError.noAvailablePlacement
    }

    /// Translates all displays of `deviceFingerprint` as a rigid group, attaching cleanly to the
    /// nearest non-overlapping shared edge and returning a validated updated `ScreenLayout`.
    public func movingDevice(
        deviceFingerprint: String,
        dx: Double,
        dy: Double,
        ignoring ignoredKeys: Set<ScreenLayoutDisplayKey> = []
    ) throws -> ScreenLayout {
        let snapped = try previewDeviceMove(
            deviceFingerprint: deviceFingerprint,
            dx: dx,
            dy: dy,
            snapDistance: nil,
            ignoring: ignoredKeys
        )
        let movedDisplays = try displays.map { display -> ScreenLayoutDisplay in
            guard display.key.deviceFingerprint == deviceFingerprint else { return display }
            let moved = try display.frame.translated(
                dx: Self.cleanCoordinate(snapped.dx),
                dy: Self.cleanCoordinate(snapped.dy)
            )
            return try display.withFrame(moved)
        }
        // Drop any hidden/offline peer devices that now collide with the moved online device
        // so dragging online screens is never blocked by invisible offline entries.
        let movedGroup = movedDisplays.filter { $0.key.deviceFingerprint == deviceFingerprint }
        let collidingOfflineDevices = Set(
            movedDisplays
                .filter { display in
                    display.key.deviceFingerprint != deviceFingerprint
                        && ignoredKeys.contains(display.key)
                        && movedGroup.contains { $0.frame.intersects(display.frame) }
                }
                .map(\.key.deviceFingerprint)
        )
        let nextDisplays = movedDisplays.filter { !collidingOfflineDevices.contains($0.key.deviceFingerprint) }
        return try updatingDisplays(nextDisplays)
    }

    private static func cleanCoordinate(_ value: Double) -> Double {
        let rounded = value.rounded()
        return abs(value - rounded) < 1e-6 ? rounded : (value * 2).rounded() / 2
    }

    private static func translatedMovingOverlaps(
        moving: [ScreenLayoutDisplay],
        stationary: [ScreenLayoutDisplay],
        dx: Double,
        dy: Double
    ) -> Bool {
        for m in moving {
            guard let moved = try? m.frame.translated(dx: dx, dy: dy) else { return true }
            for s in stationary {
                if moved.intersects(s.frame) {
                    return true
                }
            }
        }
        return false
    }
}
