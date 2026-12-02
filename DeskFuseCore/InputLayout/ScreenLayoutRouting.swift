import Foundation

extension ScreenLayout {
    /// Synthesizes a pre-edge anchor from raw mouse delta when the OS pointer
    /// is already clamped against a screen border so pushing outward still crosses.
    public static func effectivePreviousAnchor(
        previous: InputAnchor?,
        current: InputAnchor,
        deltaX: Double,
        deltaY: Double
    ) -> InputAnchor? {
        if let previous, previous != current {
            return previous
        }
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else {
            return previous
        }
        return InputAnchor(x: current.x - deltaX, y: current.y - deltaY)
    }

    /// Decides which display owns a pointer movement.
    ///
    /// `pointerIsClamped` is true for a local CG pointer, which macOS keeps
    /// inside the display, and false for an integrated remote pointer, which can
    /// report a real overshoot past the edge. The result contains at most one
    /// target; the layout never expresses two simultaneously active peers.
    public func decision(
        active: ScreenLayoutDisplayKey,
        previous: InputAnchor,
        current: InputAnchor,
        pointerIsClamped: Bool,
        unavailable: Set<ScreenLayoutDisplayKey> = [],
        options: ScreenLayoutRoutingOptions = .standard
    ) -> ScreenLayoutDecision {
        guard previous.isValidLayoutPoint, current.isValidLayoutPoint else { return .stay }
        guard let source = display(active) else {
            return .blocked(.unknownDisplay(active))
        }

        let inset = options.localEdgeInset.isFinite ? max(0, options.localEdgeInset) : ScreenLayoutLimits.contactTolerance
        var candidates: [EdgeCandidate] = []
        for edge in ScreenLayoutEdge.allCases {
            let distance: Double
            let outward: Double
            let alongFraction: Double
            switch edge {
            case .right:
                distance = source.nativeBounds.x + source.nativeBounds.width - current.x
                outward = current.x - previous.x
                alongFraction = (current.y - source.nativeBounds.y) / max(source.nativeBounds.height, 1)
            case .left:
                distance = current.x - source.nativeBounds.x
                outward = previous.x - current.x
                alongFraction = (current.y - source.nativeBounds.y) / max(source.nativeBounds.height, 1)
            case .above:
                distance = current.y - source.nativeBounds.y
                outward = previous.y - current.y
                alongFraction = (current.x - source.nativeBounds.x) / max(source.nativeBounds.width, 1)
            case .below:
                distance = source.nativeBounds.y + source.nativeBounds.height - current.y
                outward = current.y - previous.y
                alongFraction = (current.x - source.nativeBounds.x) / max(source.nativeBounds.width, 1)
            }

            let triggered = pointerIsClamped
                ? distance >= 0 && distance <= inset
                : distance < 0
            guard triggered else { continue }
            if options.requiresOutwardMotion, outward <= 0 { continue }

            let layoutAlong = edge.isVertical
                ? source.frame.minY + alongFraction * source.frame.height
                : source.frame.minX + alongFraction * source.frame.width
            let seams = seams(from: active, edge: edge).filter {
                $0.overlap.contains(layoutAlong, tolerance: ScreenLayoutLimits.contactTolerance)
            }
            guard !seams.isEmpty else { continue }
            candidates.append(
                EdgeCandidate(edge: edge, distance: distance, outward: outward, layoutAlong: layoutAlong, seams: seams)
            )
        }

        guard !candidates.isEmpty else { return .stay }
        if candidates.count > 1 {
            candidates.sort { $0.outward > $1.outward }
            let best = candidates[0]
            let runnerUp = candidates[1].outward
            let dominance = max(0.5, best.outward * 0.25)
            guard best.outward > runnerUp + dominance else {
                return .blocked(.cornerAmbiguous(edges: candidates.map(\.edge)))
            }
        }
        let candidate = candidates[0]

        let availableSeams = candidate.seams.filter { !unavailable.contains($0.target) }
        guard !availableSeams.isEmpty else {
            return .blocked(.targetUnavailable(candidate.seams.map(\.target)))
        }
        let chosen: ScreenLayoutSeam
        if availableSeams.count == 1 {
            chosen = availableSeams[0]
        } else {
            let sorted = availableSeams.sorted { $0.overlap.length > $1.overlap.length }
            guard sorted[0].overlap.length > sorted[1].overlap.length + ScreenLayoutLimits.contactTolerance else {
                return .blocked(.ambiguousTargets(edge: candidate.edge, targets: sorted.map(\.target)))
            }
            chosen = sorted[0]
        }
        guard let target = display(chosen.target) else {
            return .blocked(.unknownDisplay(chosen.target))
        }
        if source.isLocal, !target.isLocal {
            // Editing the logical layout must not steal an edge that macOS
            // already uses to move onto another physical local display.
            let bounds = source.nativeBounds
            let outside: InputAnchor
            switch candidate.edge {
            case .left: outside = InputAnchor(x: bounds.x - 1, y: current.y)
            case .right: outside = InputAnchor(x: bounds.x + bounds.width + 1, y: current.y)
            case .above: outside = InputAnchor(x: current.x, y: bounds.y - 1)
            case .below: outside = InputAnchor(x: current.x, y: bounds.y + bounds.height + 1)
            }
            if let neighbor = localDisplay(containing: outside), neighbor.key != source.key {
                return .stay
            }
        }

        // Map the shared layout coordinate onto the target's full edge. The
        // overlap only decides whether the seam is routable; using the overlap
        // fraction here would stretch a partial seam across the whole target.
        let fraction: Double
        if chosen.targetEdge.isVertical {
            fraction = (candidate.layoutAlong - target.frame.minY) / target.frame.height
        } else {
            fraction = (candidate.layoutAlong - target.frame.minX) / target.frame.width
        }
        let clampedFraction = min(1, max(0, fraction))
        let entry = entryPoint(
            for: chosen,
            target: target,
            fraction: clampedFraction,
            overshoot: overshoot(
                candidate: candidate,
                source: source,
                target: target,
                pointerIsClamped: pointerIsClamped,
                options: options
            )
        )
        let intent: ScreenLayoutCrossingIntent
        if source.isLocal {
            intent = target.isLocal ? .localNative : .enterRemote
        } else {
            intent = target.isLocal ? .returnLocal : .switchRemote
        }
        return .cross(
            ScreenLayoutCrossing(
                intent: intent,
                seam: chosen,
                source: source.key,
                target: target,
                entry: entry.point,
                entryFraction: clampedFraction,
                overshoot: entry.overshoot
            )
        )
    }

    private struct EdgeCandidate {
        let edge: ScreenLayoutEdge
        let distance: Double
        let outward: Double
        let layoutAlong: Double
        let seams: [ScreenLayoutSeam]
    }

    private func entryPoint(
        for seam: ScreenLayoutSeam,
        target: ScreenLayoutDisplay,
        fraction: Double,
        overshoot: Double
    ) -> (point: InputAnchor, overshoot: Double) {
        let bounds = target.nativeBounds
        let inset = target.isLocal ? 7.0 : 2.0
        let along: Double
        let perpendicular: Double
        if seam.targetEdge.isVertical {
            along = bounds.y + fraction * max(0, bounds.height - 1)
            let lower = bounds.x + inset
            let upper = bounds.x + bounds.width - 1 - inset
            perpendicular = seam.targetEdge == .left
                ? min(upper, max(lower, bounds.x + inset + overshoot))
                : max(lower, min(upper, bounds.x + bounds.width - 1 - inset - overshoot))
            let point = InputAnchor(x: perpendicular, y: along)
            return (bounds.clamped(point), overshoot)
        }
        along = bounds.x + fraction * max(0, bounds.width - 1)
        let lower = bounds.y + inset
        let upper = bounds.y + bounds.height - 1 - inset
        perpendicular = seam.targetEdge == .above
            ? min(upper, max(lower, bounds.y + inset + overshoot))
            : max(lower, min(upper, bounds.y + bounds.height - 1 - inset - overshoot))
        let point = InputAnchor(x: along, y: perpendicular)
        return (bounds.clamped(point), overshoot)
    }

    private func overshoot(
        candidate: EdgeCandidate,
        source: ScreenLayoutDisplay,
        target: ScreenLayoutDisplay,
        pointerIsClamped: Bool,
        options: ScreenLayoutRoutingOptions
    ) -> Double {
        guard options.preservesRemoteOvershoot, !pointerIsClamped, candidate.distance < 0 else { return 0 }
        let sourceScale = candidate.edge.isVertical ? source.scaleX : source.scaleY
        let targetScale = candidate.edge.isVertical ? target.scaleX : target.scaleY
        guard sourceScale.isFinite, targetScale.isFinite, targetScale > 0 else { return 0 }
        let native = (-candidate.distance) * sourceScale / targetScale
        let limit = (candidate.edge.isVertical ? target.nativeBounds.width : target.nativeBounds.height) / 2
        return min(max(0, native), max(0, limit))
    }
}

/// The single active pointer owner inside a layout.
///
/// Exactly one display is active. `activePeer` is nil while the cursor is on a
/// local display, so two peers can never be represented as simultaneously live.
public struct ScreenLayoutRoute: Equatable, Sendable {
    public let layout: ScreenLayout
    public private(set) var active: ScreenLayoutDisplayKey

    public init(layout: ScreenLayout, active: ScreenLayoutDisplayKey) throws {
        guard layout.display(active) != nil else { throw ScreenLayoutError.unknownDisplay(active) }
        self.layout = layout
        self.active = active
    }

    public init(layout: ScreenLayout) throws {
        guard let local = layout.localDisplays.first else {
            throw ScreenLayoutError.missingLocalDisplay(device: layout.localDevice)
        }
        self.layout = layout
        self.active = local.key
    }

    public var activeDisplay: ScreenLayoutDisplay? { layout.display(active) }
    public var isControllingRemote: Bool { activeDisplay?.role == .remote }
    public var activePeer: String? {
        guard let display = activeDisplay, !display.isLocal else { return nil }
        return display.deviceFingerprint
    }

    public func decision(
        previous: InputAnchor,
        current: InputAnchor,
        pointerIsClamped: Bool? = nil,
        unavailable: Set<ScreenLayoutDisplayKey> = [],
        options: ScreenLayoutRoutingOptions = .standard
    ) -> ScreenLayoutDecision {
        let clamped = pointerIsClamped ?? activeDisplay?.isLocal ?? true
        return layout.decision(
            active: active,
            previous: previous,
            current: current,
            pointerIsClamped: clamped,
            unavailable: unavailable,
            options: options
        )
    }

    /// Return-check for an integrated remote pointer: `anchor` is the current
    /// remote anchor and `dx`/`dy` is the incoming motion delta.
    public func decision(
        anchor: InputAnchor,
        dx: Double,
        dy: Double,
        unavailable: Set<ScreenLayoutDisplayKey> = [],
        options: ScreenLayoutRoutingOptions = .standard
    ) -> ScreenLayoutDecision {
        guard dx.isFinite, dy.isFinite else { return .stay }
        return decision(
            previous: anchor,
            current: InputAnchor(x: anchor.x + dx, y: anchor.y + dy),
            unavailable: unavailable,
            options: options
        )
    }

    /// Moves the single active owner to the crossing target.
    ///
    /// The transition is rejected unless it starts at the current active
    /// display, so a stale decision cannot silently activate a second peer.
    @discardableResult
    public mutating func commit(_ crossing: ScreenLayoutCrossing) -> Bool {
        guard crossing.source == active,
              let target = layout.display(crossing.targetKey),
              target == crossing.target else { return false }
        active = crossing.targetKey
        return true
    }

    /// Manual selection for a picker or a menu. Callers must still release the
    /// old lease before requesting the new one.
    @discardableResult
    public mutating func select(_ key: ScreenLayoutDisplayKey) -> Bool {
        guard layout.display(key) != nil else { return false }
        active = key
        return true
    }

    /// Keeps the route's local owner in sync with the real cursor while no
    /// remote display is controlled. Returns true when the display changed.
    @discardableResult
    public mutating func followLocalPointer(_ nativePoint: InputAnchor) -> Bool {
        guard !isControllingRemote,
              let display = layout.localDisplay(containing: nativePoint),
              display.key != active else { return false }
        active = display.key
        return true
    }

    /// Returns to a local display without producing a crossing.
    @discardableResult
    public mutating func resetToLocal(preferring key: ScreenLayoutDisplayKey? = nil) -> Bool {
        if let key, let display = layout.display(key), display.isLocal {
            active = key
            return true
        }
        guard let local = layout.localDisplays.first else { return false }
        active = local.key
        return true
    }
}

private extension InputAnchor {
    var isValidLayoutPoint: Bool {
        x.isFinite && y.isFinite
            && abs(x) <= ScreenLayoutLimits.maximumCoordinate * 2
            && abs(y) <= ScreenLayoutLimits.maximumCoordinate * 2
    }
}
