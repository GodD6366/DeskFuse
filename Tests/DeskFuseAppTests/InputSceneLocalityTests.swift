import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseApp

struct InputSceneLocalityTests {
    private static func makeLocalIPv4(
        name: String,
        address: String,
        netmask: String = "255.255.255.0",
        kind: String = "Wi-Fi",
        rank: Int = 2,
        index: Int = 1
    ) -> NativeIPv4Interface {
        NativeIPv4Interface(
            name: name,
            index: index,
            address: address,
            netmask: netmask,
            kind: kind,
            rank: rank
        )
    }

    private static func makeProbe(
        name: String,
        reachable: Bool,
        rtt: UInt64? = 1
    ) -> PeerRouteProbeResult {
        PeerRouteProbeResult(
            interfaceName: name,
            interfaceIndex: 1,
            kind: name.hasPrefix("bridge") ? "雷电" : "Wi-Fi",
            rank: name.hasPrefix("bridge") ? 0 : 2,
            localAddress: "169.254.1.1",
            remoteAddress: "169.254.1.2",
            rttMilliseconds: reachable ? rtt : nil,
            reachable: reachable
        )
    }

    @Test("Physical Thunderbolt bridge helper accepts bridge0-99 and rejects VM bridges and other NICs")
    func physicalThunderboltBridgeDetection() {
        #expect(DevicesPeerSession.isPhysicalThunderboltBridge("bridge0"))
        #expect(DevicesPeerSession.isPhysicalThunderboltBridge("bridge1"))
        #expect(DevicesPeerSession.isPhysicalThunderboltBridge("bridge99"))

        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("bridge100"))
        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("bridge101"))
        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("bridge"))
        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("bridge-1"))
        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("en0"))
        #expect(!DevicesPeerSession.isPhysicalThunderboltBridge("utun4"))
    }

    @Test("IPv4 host extraction handles #port, :port, bare IPv4 and rejects IPv6 or hostnames")
    func ipv4HostExtraction() {
        #expect(DevicesPeerSession.extractIPv4Host(from: "192.168.1.42#54321") == "192.168.1.42")
        #expect(DevicesPeerSession.extractIPv4Host(from: "10.0.0.15:8443") == "10.0.0.15")
        #expect(DevicesPeerSession.extractIPv4Host(from: "169.254.8.9") == "169.254.8.9")
        #expect(DevicesPeerSession.extractIPv4Host(from: "[fe80::1]:54321") == nil)
        #expect(DevicesPeerSession.extractIPv4Host(from: "fe80::1#54321") == nil)
        #expect(DevicesPeerSession.extractIPv4Host(from: "example.local:54321") == nil)
        #expect(DevicesPeerSession.extractIPv4Host(from: "") == nil)
        #expect(DevicesPeerSession.extractIPv4Host(from: nil) == nil)
    }

    @Test("PeerLinkLocality resolves thunderboltDirect, sameLan, remoteTunnel, and unknown accurately")
    func resolvePeerLinkLocality() {
        let localEn0 = Self.makeLocalIPv4(name: "en0", address: "192.168.1.10", netmask: "255.255.255.0")
        let localVMBridge = Self.makeLocalIPv4(name: "bridge100", address: "192.168.64.1", netmask: "255.255.255.0")

        // 1. Active physical Thunderbolt bridge -> thunderboltDirect.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["bridge0"],
            probedRoutes: [],
            remoteEndpoint: "169.254.10.2#54321",
            hasConnectionRoute: true,
            routeInterface: "bridge0",
            localIPv4Interfaces: [localEn0]
        ) == .thunderboltDirect)

        // 2. Active Wi-Fi but probe verified physical Thunderbolt bridge reachable -> thunderboltDirect.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["en0"],
            probedRoutes: [Self.makeProbe(name: "bridge0", reachable: true)],
            remoteEndpoint: "192.168.1.25#54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .thunderboltDirect)

        // 3. Unreachable Thunderbolt probe falls back to sameLan when en0 subnet matches.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["en0"],
            probedRoutes: [Self.makeProbe(name: "bridge0", reachable: false)],
            remoteEndpoint: "192.168.1.25#54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .sameLan)

        // 4. VM virtual bridge100 is NOT Thunderbolt direct.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["bridge100"],
            probedRoutes: [Self.makeProbe(name: "bridge100", reachable: true)],
            remoteEndpoint: "192.168.64.2:54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0, localVMBridge]
        ) == .sameLan)

        // 5. Virtual tunnel interface (utun/ipsec/ppp) -> remoteTunnel.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["utun4"],
            probedRoutes: [],
            remoteEndpoint: "100.64.20.5#54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .remoteTunnel)

        // 6. Cross-subnet remote IPv4 over physical interface -> remoteTunnel.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["en0"],
            probedRoutes: [],
            remoteEndpoint: "10.88.1.50#54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .remoteTunnel)

        // 7. Loopback stays local sameLan, never remoteTunnel.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: ["lo0"],
            probedRoutes: [],
            remoteEndpoint: "127.0.0.1#54321",
            hasConnectionRoute: true,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .sameLan)

        // 8. No connectionRoute and no routeInterface -> unknown.
        #expect(DevicesPeerSession.resolveInputPeerLinkLocality(
            activeInterfaceNames: [],
            probedRoutes: [],
            remoteEndpoint: nil,
            hasConnectionRoute: false,
            routeInterface: nil,
            localIPv4Interfaces: [localEn0]
        ) == .unknown)
    }

    @MainActor
    @Test("DevicesModel scopes layout store filename by Wi-Fi and Thunderbolt scene keys")
    func layoutStoreUsesSceneKey() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-scene-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = DevicesModel(directory: dir, ephemeral: true, runtime: nil)
        let peerFP = String(repeating: "a1", count: 32)
        let wifiStore = model.arbitraryLayoutStore(for: .wifi("Office-5G"))
        let tbStore = model.arbitraryLayoutStore(for: .thunderbolt([peerFP]))
        let defaultStore = model.arbitraryLayoutStore(for: .defaultScene)

        #expect(wifiStore.fileURL.lastPathComponent.hasPrefix("screen-layout-wifi-"))
        #expect(tbStore.fileURL.lastPathComponent.hasPrefix("screen-layout-tb-"))
        #expect(defaultStore.fileURL.lastPathComponent == ScreenLayoutStore.fileName)
        #expect(wifiStore.fileURL != tbStore.fileURL)
        #expect(tbStore.fileURL != defaultStore.fileURL)
    }
}
