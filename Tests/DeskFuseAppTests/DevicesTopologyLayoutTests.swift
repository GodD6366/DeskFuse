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
    func paginatesBeyondTheRingCapacityWithoutDroppingPeers() throws {
        let peers = try (1...18).map { i in
            try makePeer(index: UInt8(i), name: "Mac \(i)")
        }
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 0) == 1)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 8) == 1)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 9) == 2)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 16) == 2)
        #expect(DevicesTopologyPlanner.pageCount(peerCount: 17) == 3)

        let page0 = DevicesTopologyPlanner.pageSlice(peers, page: 0)
        let page1 = DevicesTopologyPlanner.pageSlice(peers, page: 1)
        let page2 = DevicesTopologyPlanner.pageSlice(peers, page: 2)
        #expect(page0.map(\.name) == (1...8).map { "Mac \($0)" })
        #expect(page1.map(\.name) == (9...16).map { "Mac \($0)" })
        #expect(page2.map(\.name) == ["Mac 17", "Mac 18"])

        // Selecting the 9th or 17th device maps cleanly to its page.
        #expect(DevicesTopologyPlanner.pageIndex(for: peers[8].deviceID.fingerprint, in: peers) == 1)
        #expect(DevicesTopologyPlanner.pageIndex(for: peers[16].deviceID.fingerprint, in: peers) == 2)
        #expect(DevicesTopologyPlanner.clampedPage(99, peerCount: peers.count) == 2)
        #expect(DevicesTopologyPlanner.clampedPage(-3, peerCount: peers.count) == 0)
    }

    @Test
    func ringKeepsEveryNodeInsideTheMapAndClearOfTheHubLabel() {
        let nodeWidth = DevicesTopologyPlanner.nodeWidth
        let tile = DevicesTopologyPlanner.tileSize

        for count in 1...8 {
            let descriptors = (0..<count).map { idx in
                DevicesTopologyPeerDescriptor(
                    id: "peer-\(idx)",
                    medium: idx == 0 ? .wired : .thunderbolt,
                    badgeText: idx == 0 ? "6 ms" : "4 ms",
                    reconnecting: false
                )
            }
            // 最小窗口与默认窗口下的网络图尺寸；满环时再覆盖分页控件占用的底部留白。
            var sizes = [CGSize(width: 456, height: count > 6 ? 420 : 340), CGSize(width: 636, height: 560)]
            if count == 8 { sizes.append(CGSize(width: 456, height: 420)) }
            for size in sizes {
                let layout = DevicesTopologyPlanner.layout(
                    size: size,
                    peers: descriptors,
                    bottomInset: size == sizes.last && count == 8 ? 72 : 40
                )
                #expect(layout.nodes.count == count)
                #expect(layout.segments.count == count)

                let hubLabel = CGRect(
                    x: layout.hubLabelCenter.x - DevicesTopologyPlanner.hubLabelWidth * 0.5,
                    y: layout.hubLabelCenter.y - DevicesTopologyPlanner.hubLabelHeight * 0.5,
                    width: DevicesTopologyPlanner.hubLabelWidth,
                    height: DevicesTopologyPlanner.hubLabelHeight
                )
                let hub = CGRect(x: layout.hubCenter.x - 48, y: layout.hubCenter.y - 48, width: 96, height: 96)

                // 每个节点的可见元素：图标方块与名称文字。
                var elements: [CGRect] = []
                for node in layout.nodes {
                    let tileRect = CGRect(x: node.center.x - tile * 0.5, y: node.center.y - tile * 0.5, width: tile, height: tile)
                    let nameRect = CGRect(
                        x: node.center.x - nodeWidth * 0.5,
                        y: node.labelAbove ? node.center.y - tile * 0.5 - 22 : node.center.y + tile * 0.5 + 6,
                        width: nodeWidth,
                        height: 16
                    )
                    #expect(node.labelAbove == (node.center.y < layout.hubCenter.y - 0.5))
                    for rect in [tileRect, nameRect] {
                        #expect(rect.minX >= 0 && rect.maxX <= size.width)
                        #expect(rect.minY >= 0 && rect.maxY <= size.height)
                        #expect(!rect.intersects(hub))
                        #expect(!rect.intersects(hubLabel))
                    }
                    #expect(!tileRect.intersects(nameRect))
                    elements.append(contentsOf: [tileRect, nameRect])

                    // 连线从中枢出发、走曲线、止于图标边缘之外。
                    #expect(node.segment.from == layout.hubCenter)
                    #expect(node.segment.control1 != nil && node.segment.control2 != nil)
                    let tail = hypot(node.segment.to.x - node.center.x, node.segment.to.y - node.center.y)
                    #expect(tail <= tile * 0.5 + 5.5)

                    // 延迟标签落在图内，且不压住任何节点元素。
                    #expect(node.badgeCenter.x > 0 && node.badgeCenter.x < size.width)
                    #expect(node.badgeCenter.y > 0 && node.badgeCenter.y < size.height)
                    #expect(!elements.contains { $0.insetBy(dx: -10, dy: -10).contains(node.badgeCenter) })
                }

                for i in elements.indices {
                    for j in elements.indices where j > i {
                        #expect(!elements[i].intersects(elements[j]))
                    }
                }
            }
        }
    }

    @Test
    func emptyNetworkOffersASingleAddNodeOnTheRing() {
        let layout = DevicesTopologyPlanner.layout(size: CGSize(width: 636, height: 560), peers: [])
        #expect(layout.nodes.count == 1)
        #expect(layout.nodes[0].id == DevicesTopologyPlanner.addNodeID)
        #expect(layout.nodes[0].segment.medium == .offline)
        #expect(layout.nodes[0].segment.badgeText == nil)
        #expect(layout.nodes[0].center.x > layout.hubCenter.x)
        #expect(layout.nodes[0].center.y == layout.hubCenter.y)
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
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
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

        // Scenario 2: 5 peers (6 devices) around the hub
        let model5 = DevicesModel(directory: tmpDir.appendingPathComponent("m5"), ephemeral: true)
        model5.peers = try [
            "godd 的 Mac mini",
            "godd 的 MBP 14",
            "工作室 Mac Studio",
            "godd 的 MBP 16",
            "测试机 iMac 24",
        ].enumerated().map { idx, name in
            try makePeer(index: UInt8(idx + 10), name: name)
        }
        let view5 = DevicesPageView(model: model5, selection: .constant(model5.peers[1].deviceID.fingerprint))
            .background(Color.clear)
        try snapshot(view5, size: NSSize(width: 1180, height: 820), appearance: .aqua, filename: "devices-5peers-light.png")
        try snapshot(view5, size: NSSize(width: 1180, height: 820), appearance: .darkAqua, filename: "devices-5peers-dark.png")
        try snapshot(view5, size: NSSize(width: 1000, height: 660), appearance: .aqua, filename: "devices-5peers-min.png")

        // Scenario 3: 10 peers (ring capacity 8, second page)
        let model10 = DevicesModel(directory: tmpDir.appendingPathComponent("m10"), ephemeral: true)
        model10.peers = try (0..<10).map { idx in
            try makePeer(index: UInt8(idx + 20), name: "设备 \(idx + 1)")
        }
        let view10 = DevicesPageView(model: model10, selection: .constant("__local__"))
            .background(Color.clear)
        try snapshot(view10, size: NSSize(width: 1180, height: 820), appearance: .aqua, filename: "devices-10peers-light.png")

        // Scenario 4: no peers yet
        let model0 = DevicesModel(directory: tmpDir.appendingPathComponent("m0"), ephemeral: true)
        let view0 = DevicesPageView(model: model0, selection: .constant("__local__"))
            .background(Color.clear)
        try snapshot(view0, size: NSSize(width: 1180, height: 820), appearance: .aqua, filename: "devices-0peers-light.png")
    }
}
