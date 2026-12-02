import DeskFuseCore
import Foundation
import Testing

struct ScreenLayoutSnapTests {
    private static func makeDevice(seed: UInt8) throws -> DeviceID {
        let hex = String(repeating: String(format: "%02x", seed), count: 32)
        return try DeviceID(fullFingerprint: hex)
    }

    private static func makeLayout(
        localFrames: [(id: String, x: Double, y: Double, w: Double, h: Double)],
        peerFrames: [(seed: UInt8, id: String, x: Double, y: Double, w: Double, h: Double)]
    ) throws -> (layout: ScreenLayout, local: DeviceID, peers: [UInt8: DeviceID]) {
        let local = try makeDevice(seed: 0x11)
        var displays: [ScreenLayoutDisplay] = []
        for f in localFrames {
            let key = try ScreenLayoutDisplayKey(device: local, displayID: f.id)
            let rect = try ScreenLayoutRect(x: f.x, y: f.y, width: f.w, height: f.h)
            let bounds = try InputDisplayBounds(x: f.x, y: f.y, width: f.w, height: f.h)
            displays.append(try ScreenLayoutDisplay(
                key: key, name: "Local \(f.id)", role: .local, frame: rect, nativeBounds: bounds
            ))
        }
        var peers: [UInt8: DeviceID] = [:]
        for f in peerFrames {
            let device = try peers[f.seed] ?? makeDevice(seed: f.seed)
            peers[f.seed] = device
            let key = try ScreenLayoutDisplayKey(device: device, displayID: f.id)
            let rect = try ScreenLayoutRect(x: f.x, y: f.y, width: f.w, height: f.h)
            let bounds = try InputDisplayBounds(x: f.x, y: f.y, width: f.w, height: f.h)
            displays.append(try ScreenLayoutDisplay(
                key: key, name: "Peer \(f.id)", role: .remote, frame: rect, nativeBounds: bounds
            ))
        }
        return (try ScreenLayout(localDevice: local, displays: displays), local, peers)
    }

    @Test func snapsAsymmetricLaptopFlushLeftAndBottomAligned() throws {
        // Local 2048x1152 at (0,0), remote laptop 1512x982 starts at right (2048, 0).
        // Dragging it to the left edge near bottom-alignment should snap flush at (-1512, 170).
        let (layout, _, peers) = try Self.makeLayout(
            localFrames: [("main", 0, 0, 2048, 1152)],
            peerFrames: [(0x22, "mbp", 2048, 0, 1512, 982)]
        )
        let peerFP = try #require(peers[0x22]?.fingerprint)

        // Desired position near (-1512, 170): dx ≈ -3560, dy ≈ 170 (off by 8pt / 10pt).
        let preview = try layout.previewDeviceMove(
            deviceFingerprint: peerFP,
            dx: -3552,
            dy: 162,
            snapDistance: 24
        )
        #expect(preview.snapped)
        #expect(preview.dx == -3560)
        #expect(preview.dy == 170)
        #expect(preview.guideX == 0)
        #expect(preview.guideY == 1152)
        #expect(preview.attachedEdge == .left)

        let moved = try layout.movingDevice(deviceFingerprint: peerFP, dx: -3552, dy: 162)
        let remote = try #require(moved.displays(of: peerFP).first)
        #expect(remote.frame.x == -1512)
        #expect(remote.frame.y == 170)
        #expect(remote.frame.maxX == 0)
        #expect(remote.frame.maxY == 1152)

        // Verify a valid flush seam exists across the entire 982pt shared vertical edge.
        let seams = moved.seams(from: remote.key)
        #expect(seams.count == 1)
        #expect(seams[0].sourceEdge == .right)
        #expect(seams[0].overlap.lower == 170)
        #expect(seams[0].overlap.upper == 1152)
    }

    @Test func freeDragOutsideSnapThresholdDoesNotPull() throws {
        let (layout, _, peers) = try Self.makeLayout(
            localFrames: [("main", 0, 0, 2048, 1152)],
            peerFrames: [(0x22, "mbp", 2048, 0, 1512, 982)]
        )
        let peerFP = try #require(peers[0x22]?.fingerprint)

        // Move far right (+400pt gap) with tight magnetic threshold (20pt): stays unsnapped.
        let preview = try layout.previewDeviceMove(
            deviceFingerprint: peerFP,
            dx: 400,
            dy: 80,
            snapDistance: 20
        )
        #expect(!preview.snapped)
        #expect(preview.dx == 400)
        #expect(preview.dy == 80)
        #expect(preview.guideX == nil)
        #expect(preview.guideY == nil)
    }

    @Test func dropAttachResolvesOverlapWithoutError() throws {
        let (layout, _, peers) = try Self.makeLayout(
            localFrames: [("main", 0, 0, 2048, 1152)],
            peerFrames: [(0x22, "mbp", 2048, 0, 1512, 982)]
        )
        let peerFP = try #require(peers[0x22]?.fingerprint)

        // Drop right on top of the local display (heavy overlap) -> must slide out flush cleanly.
        let moved = try layout.movingDevice(deviceFingerprint: peerFP, dx: -1600, dy: 40)
        let remote = try #require(moved.displays(of: peerFP).first)
        let local = try #require(moved.localDisplays.first)
        #expect(!remote.frame.intersects(local.frame))
        #expect(!moved.seams(from: remote.key).isEmpty)
    }

    @Test func rigidMultiDisplayPeerPreservesRelativeOffsets() throws {
        // Peer has two displays side-by-side: primary 1512x982 + external 1920x1080 at x=1512, y=-98.
        let (layout, _, peers) = try Self.makeLayout(
            localFrames: [("local1", 0, 0, 2048, 1152)],
            peerFrames: [
                (0x33, "p1", 2048, 170, 1512, 982),
                (0x33, "p2", 3560, 72, 1920, 1080),
            ]
        )
        let peerFP = try #require(peers[0x33]?.fingerprint)

        // Move the peer group above the local display.
        let moved = try layout.movingDevice(deviceFingerprint: peerFP, dx: -2048, dy: -1152)
        let p1 = try #require(moved.displays(of: peerFP).first { $0.key.displayID == "p1" })
        let p2 = try #require(moved.displays(of: peerFP).first { $0.key.displayID == "p2" })

        // Internal relative offset between p1 and p2 must stay untouched.
        #expect(p2.frame.x - p1.frame.x == 1512)
        #expect(p2.frame.y - p1.frame.y == -98)
        #expect(!moved.allSeams().isEmpty)
    }

    @Test func moveDeviceIgnoresHiddenOfflineDisplaysAndDropsCollidingOfflinePeer() throws {
        let (layout, _, peers) = try Self.makeLayout(
            localFrames: [("local1", 0, 0, 1512, 982)],
            peerFrames: [
                (0x22, "online", 1512, 0, 2048, 1152),
                (0x44, "offline", -2048, 0, 2048, 1152),
            ]
        )
        let onlineFP = try #require(peers[0x22]?.fingerprint)
        let offlinePeer = try #require(peers[0x44])
        let offlineKey = try ScreenLayoutDisplayKey(device: offlinePeer, displayID: "offline")

        // Dragging online peer to the left of local (right where the hidden offline peer sits)
        // must snap to local's left edge without being blocked by the offline peer.
        let moved = try layout.movingDevice(
            deviceFingerprint: onlineFP,
            dx: -3560,
            dy: 0,
            ignoring: [offlineKey]
        )
        let online = try #require(moved.displays(of: onlineFP).first)
        #expect(online.frame.maxX == 0)
        #expect(moved.display(offlineKey) == nil)
    }

    @Test func clampedEdgeDeltaSynthesizesPreviousAnchorAndCrosses() throws {
        let (layout, local, peers) = try Self.makeLayout(
            localFrames: [(id: "local-1", x: 0, y: 0, w: 1920, h: 1080)],
            peerFrames: [(seed: 0x22, id: "remote-1", x: 1920, y: 0, w: 1920, h: 1080)]
        )
        let localKey = try ScreenLayoutDisplayKey(device: local, displayID: "local-1")
        let remoteFP = try #require(peers[0x22]?.fingerprint)
        let clampedEdge = InputAnchor(x: 1919.5, y: 540)

        let previous = try #require(ScreenLayout.effectivePreviousAnchor(
            previous: clampedEdge,
            current: clampedEdge,
            deltaX: 6,
            deltaY: 0
        ))
        let decision = layout.decision(
            active: localKey,
            previous: previous,
            current: clampedEdge,
            pointerIsClamped: true
        )
        guard case let .cross(crossing) = decision else {
            Issue.record("Expected .cross, got \(decision)")
            return
        }
        #expect(crossing.intent == .enterRemote)
        #expect(crossing.target.deviceFingerprint == remoteFP)
    }
}
