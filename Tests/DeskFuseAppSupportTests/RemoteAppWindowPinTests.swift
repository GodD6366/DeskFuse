import CoreGraphics
@testable import DeskFuseAppSupport
import Testing

struct RemoteAppWindowPinTests {
    private let pinned = CGRect(x: 4000, y: 30, width: 1180, height: 760)

    @Test func movedSameSizeWindowIsADrag() {
        #expect(RemoteAppVirtualSpaceCoordinator.isMove(from: pinned, to: pinned.offsetBy(dx: -320, dy: 0)))
        #expect(RemoteAppVirtualSpaceCoordinator.isMove(from: pinned, to: pinned.offsetBy(dx: 0, dy: 12)))
    }

    @Test func unmovedOrResizedWindowIsNotADrag() {
        #expect(!RemoteAppVirtualSpaceCoordinator.isMove(from: pinned, to: pinned.offsetBy(dx: 0.4, dy: -0.4)))
        let leftEdgeResize = CGRect(x: pinned.minX - 80, y: pinned.minY, width: pinned.width + 80, height: pinned.height)
        #expect(!RemoteAppVirtualSpaceCoordinator.isMove(from: pinned, to: leftEdgeResize))
    }
}
