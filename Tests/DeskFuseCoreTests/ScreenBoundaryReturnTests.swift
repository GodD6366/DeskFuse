import DeskFuseCore
import Testing

struct ScreenBoundaryReturnTests {
    /// The return warp, not a long time cooldown, keeps a tremor from re-crossing;
    /// a long cooldown pinned the cursor at the edge when crossing straight back.
    @Test(arguments: ScreenSide.allCases)
    func returnLandsOutsideTriggerZoneSoRecrossNeedsNoLongCooldown(side: ScreenSide) throws {
        let local = try InputDisplayBounds(x: 0, y: 0, width: 1512, height: 982)
        let remote = try InputDisplayBounds(x: 0, y: 0, width: 2560, height: 1440)
        let boundary = ScreenBoundary(local: local, remote: remote, side: side)
        let landed = boundary.localReturn(from: remote.center)
        let (dx, dy): (Double, Double) = switch side {
        case .right: (1, 0)
        case .left: (-1, 0)
        case .above: (0, -1)
        case .below: (0, 1)
        }
        // A small outward tremor right after landing must not re-enter.
        for step in 1...4 {
            let current = InputAnchor(x: landed.x + dx * Double(step), y: landed.y + dy * Double(step))
            let previous = InputAnchor(x: current.x - dx, y: current.y - dy)
            #expect(!boundary.shouldEnter(previous: previous, current: current, otherLocalDisplays: []))
        }
        // A deliberate push back to the edge re-enters.
        let edge = InputAnchor(x: landed.x + dx * 7, y: landed.y + dy * 7)
        #expect(boundary.shouldEnter(previous: InputAnchor(x: edge.x - dx, y: edge.y - dy), current: edge, otherLocalDisplays: []))
        #expect(ScreenLayoutLimits.returnRecrossGuardMilliseconds <= 150)
    }
}
