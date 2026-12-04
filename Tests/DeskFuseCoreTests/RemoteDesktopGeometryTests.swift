import DeskFuseCore
import Foundation
import Testing

struct RemoteDesktopGeometryTests {
    @Test func letterboxMapsRetinaVideoToQuartzPointsAndRejectsBars() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: -1600, y: -720, width: 1600, height: 900),
            encodedSize: CGSize(width: 3200, height: 1800),
            viewerSize: CGSize(width: 800, height: 600), generation: 1
        ))

        #expect(geometry.anchor(at: CGPoint(x: 0, y: 75), generation: 1) == InputAnchor(x: -1600, y: -720))
        let fractional = try #require(geometry.anchor(at: CGPoint(x: 400.25, y: 300.25), generation: 1))
        #expect(abs(fractional.x - (-799.5)) < 0.000_001)
        #expect(abs(fractional.y - (-269.5)) < 0.000_001)
        #expect(geometry.anchor(at: CGPoint(x: 799.75, y: 524.75), generation: 1) == InputAnchor(x: -1, y: 179))

        for point in [CGPoint(x: 400, y: 74.75), CGPoint(x: 400, y: 525),
                      CGPoint(x: -0.25, y: 300), CGPoint(x: 800, y: 300)] {
            #expect(geometry.anchor(at: point, generation: 1) == nil)
        }
    }

    @Test func pillarboxUsesEncodedAspectAndIndependentLogicalAxes() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: 1600, y: -1200, width: 1000, height: 1200),
            encodedSize: CGSize(width: 1200, height: 1600),
            viewerSize: CGSize(width: 1000, height: 600), generation: 2
        ))

        #expect(geometry.anchor(at: CGPoint(x: 275, y: 0), generation: 2) == InputAnchor(x: 1600, y: -1200))
        #expect(geometry.anchor(at: CGPoint(x: 387.5, y: 450), generation: 2) == InputAnchor(x: 1850, y: -300))
        #expect(geometry.anchor(at: CGPoint(x: 274.75, y: 300), generation: 2) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 725, y: 300), generation: 2) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 500, y: 600), generation: 2) == nil)
    }

    @Test func onePointDisplayRejectsStaleAndNonfiniteInput() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: -1, y: 0, width: 1, height: 1),
            encodedSize: CGSize(width: 2, height: 2),
            viewerSize: CGSize(width: 8, height: 8), generation: 42
        ))

        let point = CGPoint(x: 7.75, y: 7.75)
        #expect(geometry.anchor(at: point, generation: 42) == InputAnchor(x: -1, y: 0))
        #expect(geometry.anchor(at: point, generation: 41) == nil)
        #expect(geometry.anchor(at: point, generation: 43) == nil)
        #expect(geometry.anchor(at: CGPoint(x: CGFloat.nan, y: 0), generation: 42) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 0, y: CGFloat.infinity), generation: 42) == nil)
    }

    @Test func rejectsMalformedGeometry() {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let encoded = CGSize(width: 1920, height: 1080)
        let viewer = CGSize(width: 800, height: 600)

        for bounds in [CGRect.zero, .null, .infinite,
                       CGRect(x: 0, y: 0, width: -1920, height: 1080),
                       CGRect(x: CGFloat.nan, y: 0, width: 1920, height: 1080),
                       CGRect(x: 999_000, y: 0, width: 1920, height: 1080)] {
            #expect(RemoteDesktopGeometry(displayBounds: bounds, encodedSize: encoded,
                                          viewerSize: viewer, generation: 1) == nil)
        }
        for size in [CGSize.zero, CGSize(width: 100, height: -1),
                     CGSize(width: CGFloat.infinity, height: 100), CGSize(width: 100, height: CGFloat.nan)] {
            #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: size,
                                          viewerSize: viewer, generation: 1) == nil)
            #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: encoded,
                                          viewerSize: size, generation: 1) == nil)
        }
        let unrepresentable = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.leastNonzeroMagnitude)
        #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: unrepresentable,
                                      viewerSize: viewer, generation: 1) == nil)
    }
}
