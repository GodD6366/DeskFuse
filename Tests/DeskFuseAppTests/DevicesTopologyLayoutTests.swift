import AppKit
import DeskFuseCore
import Foundation
import SwiftUI
import Testing
@testable import DeskFuseApp

struct DevicesTopologyLayoutTests {
    private func makePeer(index: UInt8, name: String) throws -> TrustedPeer {
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = index
        bytes[31] = index ^ 0x5A
        let id = try DeviceID(spkiSHA256: bytes)
        return TrustedPeer(
            deviceID: id,
            pairingContextID: Data(repeating: index, count: 32),
            trustedAt: Date(timeIntervalSince1970: 1_795_968_000),
            displayName: name
        )
    }

    @Test
    func ordersActivePeersBeforeReconnectingAndOffline() {
        let items = ["off-1", "rec-1", "on-1", "off-2", "on-2"]
        let priority: [String: Int] = [
            "on-1": 0,
            "on-2": 0,
            "rec-1": 1,
            "off-1": 2,
            "off-2": 2,
        ]
        let ordered = DevicesTopologyPlanner.orderedPeers(items) { priority[$0] ?? 2 }
        #expect(ordered == ["on-1", "on-2", "rec-1", "off-1", "off-2"])
    }

    @Test
    func paginatesMoreThanSixDevicesWithoutDroppingPeers() throws {
        let peers = try (1...10).map { i in
            try makePeer(index: UInt8(i), name: "Mac \(i)")
        }
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 0) == 1)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 4) == 1)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 5) == 2)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 6) == 2)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 8) == 2)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 10) == 3)

        let page0 = DevicesTopologyPlanner.pageSlice(peers, page: 0)
        let page1 = DevicesTopologyPlanner.pageSlice(peers, page: 1)
        let page2 = DevicesTopologyPlanner.pageSlice(peers, page: 2)
        #expect(page0.map(\.name) == ["Mac 1", "Mac 2", "Mac 3", "Mac 4"])
        #expect(page1.map(\.name) == ["Mac 5", "Mac 6", "Mac 7", "Mac 8"])
        #expect(page2.map(\.name) == ["Mac 9", "Mac 10"])

        // Selecting the 7th or 10th device maps cleanly to its page.
        #expect(DevicesTopologyPlanner.pageIndex(for: peers[6].deviceID.fingerprint, in: peers) == 1)
        #expect(DevicesTopologyPlanner.pageIndex(for: peers[9].deviceID.fingerprint, in: peers) == 2)
        #expect(DevicesTopologyPlanner.clampedPage(99, peerCount: peers.count) == 2)
        #expect(DevicesTopologyPlanner.clampedPage(-3, peerCount: peers.count) == 0)
    }

    @Test
    func archTopologyUsesCubicCurvesAndKeepsCardsNonOverlapping() {
        for count in 1...4 {
            let descriptors = (0..<count).map { idx in
                DevicesTopologyPeerDescriptor(
                    id: "peer-\(idx)",
                    medium: idx == 0 ? .wired : .thunderbolt,
                    badgeText: idx == 0 ? "有线 · 6 ms" : "雷电 · 4 ms",
                    reconnecting: false
                )
            }
            for width in [CGFloat(720), CGFloat(920)] {
                let layout = DevicesTopologyPlanner.layout(width: width, height: 228, peers: descriptors)
                #expect(layout.peerCenters.count == count)
                #expect(layout.segments.count == count)

                for seg in layout.segments {
                    // Every topology segment uses explicit cubic Bezier arch controls (never cramped straight lines).
                    #expect(seg.control1 != nil)
                    #expect(seg.control2 != nil)
                    #expect(abs(seg.to.y - seg.from.y) > 40)
                }

                // Cards stay inside horizontal bounds and never overlap adjacent cards.
                let halfW = layout.cardWidth * 0.5
                for center in layout.peerCenters {
                    #expect(center.x - halfW >= 0)
                    #expect(center.x + halfW <= width)
                }
                for pair in zip(layout.peerCenters, layout.peerCenters.dropFirst()) {
                    #expect(pair.1.x - pair.0.x >= layout.cardWidth - 1)
                }
            }
        }
    }

    @Test
    @MainActor
    func optionalVisualSnapshotHarness() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["DESKFUSE_RENDER_DEVICES_QA"],
              !outputDir.isEmpty else {
            return
        }
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        func snapshot<V: View>(
            _ view: V,
            size: NSSize,
            appearance: NSAppearance.Name,
            filename: String
        ) throws {
            let host = NSHostingView(
                rootView: view
                    .frame(width: size.width, height: size.height)
                    .background(
                        appearance == .darkAqua
                            ? Color(red: 0.11, green: 0.12, blue: 0.15)
                            : Color(red: 0.945, green: 0.955, blue: 0.972)
                    )
            )
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = appearance == .darkAqua
                ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)
                : NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try png.write(to: dirURL.appendingPathComponent(filename))
            window.close()
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("df-devices-qa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Scenario 1: 2 peers (Light & Dark)
        let model2 = DevicesModel(directory: tmpDir.appendingPathComponent("m2"), ephemeral: true)
        let p1 = try makePeer(index: 1, name: "godd 的 Mac mini")
        let p2 = try makePeer(index: 2, name: "godd 的 MBP 14")
        model2.peers = [p1, p2]
        let view2 = DevicesPageView(model: model2, selection: .constant(p2.deviceID.fingerprint))
            .background(Color.clear)
        try snapshot(view2, size: NSSize(width: 960, height: 680), appearance: .aqua, filename: "devices-2peers-light.png")
        try snapshot(view2, size: NSSize(width: 960, height: 680), appearance: .darkAqua, filename: "devices-2peers-dark.png")
        try snapshot(view2, size: NSSize(width: 760, height: 620), appearance: .aqua, filename: "devices-2peers-narrow.png")

        // Scenario 2: 8 peers (> 6 devices!) with Liquid Glass Arch pagination
        let model8 = DevicesModel(directory: tmpDir.appendingPathComponent("m8"), ephemeral: true)
        let names = [
            "godd 的 Mac mini",
            "godd 的 MBP 14",
            "工作室 Mac Studio",
            "客厅 MacBook Air",
            "测试机 iMac 24",
            "剪辑站 Mac Pro",
            "会议室 Mac mini",
            "备用机 MBP 16",
        ]
        model8.peers = try names.enumerated().map { idx, name in
            try makePeer(index: UInt8(idx + 10), name: name)
        }
        let view8 = DevicesPageView(model: model8, selection: .constant("__local__"))
            .background(Color.clear)
        try snapshot(view8, size: NSSize(width: 960, height: 700), appearance: .aqua, filename: "devices-8peers-light.png")
        try snapshot(view8, size: NSSize(width: 960, height: 700), appearance: .darkAqua, filename: "devices-8peers-dark.png")
    }
}
