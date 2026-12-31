import Foundation

public enum ScreenSide: String, CaseIterable, Codable, Sendable { case left, right, above, below }
/// Coordinates are CG global points. Each edge maps its tangent proportion onto
/// the peer display; scale differences never become raw pixel offsets.
public struct ScreenBoundary: Sendable {
    public let local: InputDisplayBounds
    public let remote: InputDisplayBounds
    public let side: ScreenSide
    public init(local: InputDisplayBounds, remote: InputDisplayBounds, side: ScreenSide) { self.local = local; self.remote = remote; self.side = side }
    public func shouldEnter(previous: InputAnchor, current: InputAnchor, otherLocalDisplays: [InputDisplayBounds],
                            edgeInset: Double = 2) -> Bool {
        guard current.x >= local.x, current.x < local.x + local.width, current.y >= local.y, current.y < local.y + local.height else { return false }
        let outside: InputAnchor
        let reached: Bool
        switch side {
        case .right: reached = current.x >= local.x + local.width - edgeInset && current.x > previous.x; outside = .init(x: local.x + local.width + 1, y: current.y)
        case .left: reached = current.x <= local.x + edgeInset - 1 && current.x < previous.x; outside = .init(x: local.x - 1, y: current.y)
        case .above: reached = current.y <= local.y + edgeInset - 1 && current.y < previous.y; outside = .init(x: current.x, y: local.y - 1)
        case .below: reached = current.y >= local.y + local.height - edgeInset && current.y > previous.y; outside = .init(x: current.x, y: local.y + local.height + 1)
        }
        return reached && !otherLocalDisplays.contains { outside.x >= $0.x && outside.x < $0.x + $0.width && outside.y >= $0.y && outside.y < $0.y + $0.height }
    }
    public func remoteEntry(from point: InputAnchor) -> InputAnchor {
        let x = min(1, max(0, (point.x - local.x) / max(1, local.width - 1)))
        let y = min(1, max(0, (point.y - local.y) / max(1, local.height - 1)))
        switch side {
        case .right: return remote.clamped(.init(x: remote.x + 2, y: remote.y + y * (remote.height - 1)))
        case .left: return remote.clamped(.init(x: remote.x + remote.width - 3, y: remote.y + y * (remote.height - 1)))
        case .above: return remote.clamped(.init(x: remote.x + x * (remote.width - 1), y: remote.y + remote.height - 3))
        case .below: return remote.clamped(.init(x: remote.x + x * (remote.width - 1), y: remote.y + 2))
        }
    }
    public func shouldReturn(anchor: InputAnchor, dx: Double, dy: Double) -> Bool {
        switch side {
        case .right: dx < 0 && anchor.x + dx <= remote.x
        case .left: dx > 0 && anchor.x + dx >= remote.x + remote.width - 1
        case .above: dy > 0 && anchor.y + dy >= remote.y + remote.height - 1
        case .below: dy < 0 && anchor.y + dy <= remote.y
        }
    }
    public func localReturn(from point: InputAnchor) -> InputAnchor {
        let x = min(1, max(0, (point.x - remote.x) / max(1, remote.width - 1)))
        let y = min(1, max(0, (point.y - remote.y) / max(1, remote.height - 1)))
        switch side {
        case .right: return local.clamped(.init(x: local.x + local.width - 8, y: local.y + y * (local.height - 1)))
        case .left: return local.clamped(.init(x: local.x + 7, y: local.y + y * (local.height - 1)))
        case .above: return local.clamped(.init(x: local.x + x * (local.width - 1), y: local.y + 7))
        case .below: return local.clamped(.init(x: local.x + x * (local.width - 1), y: local.y + local.height - 8))
        }
    }
}
