import CoreGraphics

/// Trackpad system gestures never reach the key/mouse stream. While a peer is
/// controlled they are swallowed locally and replayed there as that OS's
/// keyboard shortcut, so no wire change is needed and older peers work too.
public enum MacTrackpadGesture: Equatable, Sendable {
    case spaceLeft, spaceRight, missionControl, appExpose, zoomIn, zoomOut
    case showDesktop, launcher, notificationCenter, lookUp

    /// Keyboard-page HID usages, pressed in order and released in reverse.
    /// nil: the peer OS has no equivalent.
    public func chord(macPeer: Bool) -> [UInt16]? {
        let ctrl: UInt16 = 224, gui: UInt16 = 227
        let right: UInt16 = 79, left: UInt16 = 80, down: UInt16 = 81, up: UInt16 = 82
        let tab: UInt16 = 43, minus: UInt16 = 45, equal: UInt16 = 46
        let d: UInt16 = 7, n: UInt16 = 17, f11: UInt16 = 68
        switch (self, macPeer) {
        case (.spaceLeft, true): return [ctrl, left]
        case (.spaceRight, true): return [ctrl, right]
        case (.missionControl, true): return [ctrl, up]
        case (.appExpose, true): return [ctrl, down]
        case (.zoomIn, true): return [gui, equal]
        case (.zoomOut, true): return [gui, minus]
        case (.showDesktop, true): return [f11]
        case (.lookUp, true): return [ctrl, gui, d]
        // Launchpad/Apps and Notification Center have no default shortcut on macOS.
        case (.launcher, true), (.notificationCenter, true): return nil
        case (.spaceLeft, false): return [gui, ctrl, left]
        case (.spaceRight, false): return [gui, ctrl, right]
        case (.missionControl, false): return [gui, tab]
        case (.appExpose, false): return nil
        case (.zoomIn, false): return [ctrl, equal]
        case (.zoomOut, false): return [ctrl, minus]
        case (.showDesktop, false): return [gui, d]
        case (.launcher, false): return [gui]
        case (.notificationCenter, false): return [gui, n]
        case (.lookUp, false): return nil
        }
    }
}

/// Turns dock-swipe phases plus finger positions into one gesture per swipe,
/// and pinch magnification into zoom steps.
///
/// Direction comes from the fingers' own travel, not the dock swipe progress
/// sign: that sign flipped between macOS 26 and 27 (see joshuarli/iss).
public struct MacTrackpadGestureTracker: Sendable {
    /// IOHIDGestureMotion (field 123): scale is thumb plus three fingers.
    public enum Motion: Int64, Sendable { case horizontal = 1, vertical = 2, scale = 3, fromRightEdge = 9 }
    /// Private CGS gesture phase values (field 132).
    public enum Phase: Int64, Sendable { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    static let travelThreshold = 0.04  // normalized trackpad width/height
    static let zoomStep = 0.25          // accumulated magnification per zoom key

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

    private var swipe: (motion: Motion, start: Fingers?, last: Fingers?)?
    private var magnification = 0.0

    public init() {}

    public var isSwiping: Bool { swipe != nil }

    public mutating func dockSwipe(phase: Phase, motion: Motion?) -> MacTrackpadGesture? {
        switch phase {
        case .began:
            swipe = motion.map { ($0, nil, nil) }
            return nil
        case .changed:
            return nil
        case .cancelled:
            swipe = nil
            return nil
        case .ended:
            defer { swipe = nil }
            guard let swipe else { return nil }
            if swipe.motion == .fromRightEdge { return .notificationCenter }
            guard let start = swipe.start, let last = swipe.last else { return nil }
            let dx = last.centroid.x - start.centroid.x, dy = last.centroid.y - start.centroid.y
            switch swipe.motion {
            case .horizontal:
                guard abs(dx) >= Self.travelThreshold else { return nil }
                // Fingers moving left reveal the space on the right.
                return dx < 0 ? .spaceRight : .spaceLeft
            case .vertical:
                guard abs(dy) >= Self.travelThreshold else { return nil }
                // NSTouch normalized positions grow upwards.
                return dy > 0 ? .missionControl : .appExpose
            case .scale:
                let change = last.spread - start.spread
                guard abs(change) >= Self.travelThreshold / 2 else { return nil }
                return change > 0 ? .showDesktop : .launcher
            case .fromRightEdge:
                return .notificationCenter
            }
        }
    }

    /// Touching fingers from a companion gesture event.
    public mutating func touches(_ points: [CGPoint]) {
        guard swipe != nil, !points.isEmpty else { return }
        let fingers = Fingers(points)
        if swipe?.start == nil { swipe?.start = fingers }
        swipe?.last = fingers
    }

    public mutating func magnify(_ delta: Double, began: Bool, ended: Bool) -> [MacTrackpadGesture] {
        if began { magnification = 0 }
        magnification += delta
        var steps: [MacTrackpadGesture] = []
        while abs(magnification) >= Self.zoomStep {
            steps.append(magnification > 0 ? .zoomIn : .zoomOut)
            magnification -= magnification > 0 ? Self.zoomStep : -Self.zoomStep
        }
        if ended { magnification = 0 }
        return steps
    }
}
