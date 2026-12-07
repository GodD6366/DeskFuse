import CoreGraphics

/// Turns dock-swipe phases plus finger positions into one `TrackpadEvent` per
/// gesture. Only recognition happens here; the receiver decides what it means.
///
/// Direction comes from the fingers' own travel, not the dock swipe progress
/// sign: that sign flipped between macOS 26 and 27 (see joshuarli/iss).
public struct MacTrackpadGestureTracker: Sendable {
    /// IOHIDGestureMotion (field 123): scale is thumb plus three fingers.
    public enum Motion: Int64, Sendable { case horizontal = 1, vertical = 2, scale = 3, fromRightEdge = 9 }
    /// Private CGS gesture phase values (field 132).
    public enum Phase: Int64, Sendable { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    /// Finger centroid plus mean distance from it (spread), normalized.
    public struct Fingers: Equatable, Sendable {
        public var centroid: CGPoint, spread: Double
        public init(_ points: [CGPoint]) {
            let count = CGFloat(max(points.count, 1))
            let center = CGPoint(x: points.map(\.x).reduce(0, +) / count, y: points.map(\.y).reduce(0, +) / count)
            centroid = center
            spread = points.map { Double(hypot($0.x - center.x, $0.y - center.y)) }.reduce(0, +) / Double(count)
        }
    }

    static let travelThreshold = 0.04  // normalized trackpad width/height

    private var swipe: (motion: Motion, start: Fingers?, last: Fingers?)?

    public init() {}

    public var isSwiping: Bool { swipe != nil }
    /// Touch frames seen in the current swipe; zero means direction was never measurable.
    public private(set) var touchSamples = 0

    public mutating func dockSwipe(phase: Phase, motion: Motion?) -> TrackpadEvent? {
        switch phase {
        case .began:
            swipe = motion.map { ($0, nil, nil) }
            touchSamples = 0
            return nil
        case .changed:
            return nil
        case .cancelled:
            swipe = nil
            return nil
        case .ended:
            defer { swipe = nil }
            guard let swipe else { return nil }
            if swipe.motion == .fromRightEdge { return .swipeFromRightEdge }
            guard let start = swipe.start, let last = swipe.last else { return nil }
            let dx = last.centroid.x - start.centroid.x, dy = last.centroid.y - start.centroid.y
            switch swipe.motion {
            case .horizontal:
                guard abs(dx) >= Self.travelThreshold else { return nil }
                return .swipe(dx < 0 ? .left : .right)
            case .vertical:
                guard abs(dy) >= Self.travelThreshold else { return nil }
                // NSTouch normalized positions grow upwards.
                return .swipe(dy > 0 ? .up : .down)
            case .scale:
                let change = last.spread - start.spread
                guard abs(change) >= Self.travelThreshold / 2 else { return nil }
                return change > 0 ? .spread : .pinch
            case .fromRightEdge:
                return .swipeFromRightEdge
            }
        }
    }

    /// Touching fingers from a companion gesture event.
    public mutating func touches(_ points: [CGPoint]) {
        guard swipe != nil, !points.isEmpty else { return }
        touchSamples += 1
        let fingers = Fingers(points)
        if swipe?.start == nil { swipe?.start = fingers }
        swipe?.last = fingers
    }
}

extension TrackpadEvent {
    /// One diagnostic line per gesture: skips per-frame scroll and pinch updates.
    var isLogWorthy: Bool {
        switch self {
        case .scrollPhase, .magnify(.changed, _): false
        default: true
        }
    }
}
