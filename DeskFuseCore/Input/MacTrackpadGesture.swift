import CoreGraphics

/// Turns one dock swipe (begin, changes, end) into one `TrackpadEvent`. Only
/// recognition happens here; the receiver decides what it means.
///
/// Direction comes from the swipe's own signed travel. Finger positions are not
/// usable: a background event tap never receives the companion touch frames.
public struct MacTrackpadGestureTracker: Sendable {
    /// IOHIDGestureMotion (field 123): scale is thumb plus three fingers.
    public enum Motion: Int64, Sendable { case horizontal = 1, vertical = 2, scale = 3, fromRightEdge = 9 }
    /// Private CGS gesture phase values (field 132).
    public enum Phase: Int64, Sendable { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    private var swipe: (motion: Motion, travel: Double)?

    public init() {}

    public var isSwiping: Bool { swipe != nil }

    /// `travel` is the OS-normalized signed distance: negative means fingers
    /// moved left / up / together. Changes carry the cumulative progress; the
    /// end may carry only a velocity (a quick flick skips the changes).
    public mutating func dockSwipe(phase: Phase, motion: Motion?, travel: Double = 0) -> TrackpadEvent? {
        switch phase {
        case .began:
            swipe = motion.map { ($0, 0) }
            return nil
        case .changed:
            if travel != 0, travel.isFinite { swipe?.travel = travel }
            return nil
        case .cancelled:
            swipe = nil
            return nil
        case .ended:
            defer { swipe = nil }
            guard let swipe else { return nil }
            let travel = swipe.travel != 0 ? swipe.travel : travel.isFinite ? travel : 0
            switch swipe.motion {
            case .fromRightEdge: return .swipeFromRightEdge
            case _ where travel == 0: return nil
            case .horizontal: return .swipe(travel < 0 ? .left : .right)
            case .vertical: return .swipe(travel < 0 ? .up : .down)
            case .scale: return travel < 0 ? .pinch : .spread
            }
        }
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
