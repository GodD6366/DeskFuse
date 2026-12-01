import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite struct MouseInventorySnapshotTests {
    @Test func timeoutAndEndpointHandoffDoNotRemoveAConnectedMouse() throws {
        var snapshot = MouseInventorySnapshot()
        let receiver = MouseInventorySnapshot.PhysicalDevice(id: "receiver", name: "Logi Bolt Receiver",
                                                              vendor: 0x046D, product: 0xC548, location: 1, serial: nil)
        let first = UUID()
        let next = UUID()
        snapshot.updateDevices([receiver])
        snapshot.recordNames([(2, "MX Master 3S"), (5, "MX Anywhere 3")], for: receiver.id, endpoint: first)
        let initial = snapshot.options(openEndpoints: [first])
        let mouse = try #require(initial.first { $0.name == "MX Master 3S" })
        #expect(initial.count == 2)
        #expect(mouse.id == "receiver:2")
        #expect(mouse.address?.endpoint == first)
        snapshot.updateDevices(nil)
        snapshot.recordNames([], for: receiver.id, endpoint: first)
        snapshot.recordNames([(5, "MX Anywhere 3")], for: receiver.id, endpoint: first)
        #expect(snapshot.options(openEndpoints: [first]) == initial)
        let duringHandoff = try #require(snapshot.options(openEndpoints: []).first { $0.id == mouse.id })
        #expect(duringHandoff.name == mouse.name)
        #expect(duringHandoff.address == nil)
        snapshot.recordNames([(2, "MX Master 3S")], for: receiver.id, endpoint: next)
        let reconnected = try #require(snapshot.options(openEndpoints: [next]).first { $0.id == mouse.id })
        #expect(reconnected.address?.endpoint == next)
        snapshot.updateDevices([])
        #expect(snapshot.options(openEndpoints: [next]).isEmpty)
        snapshot.updateDevices([receiver])
        #expect(snapshot.options(openEndpoints: []).map(\.name) == ["Logi Bolt Receiver"])
    }

    @Test func knownReceiverAndDirectMouseKeepTheSameIDBeforeAndAfterNameResolution() throws {
        var snapshot = MouseInventorySnapshot()
        let receiver = MouseInventorySnapshot.PhysicalDevice(id: "lightspeed", name: "USB Receiver",
                                                              vendor: 0x046D, product: 0xC539, location: 1, serial: nil)
        let direct = MouseInventorySnapshot.PhysicalDevice(id: "bluetooth", name: "MX Master 3S",
                                                            vendor: 0x046D, product: 0xB034, location: 0, serial: nil)
        snapshot.updateDevices([receiver, direct])
        let before = snapshot.options(openEndpoints: [])
        let endpoint = UUID()
        snapshot.recordNames([(1, "G502 LIGHTSPEED")], for: receiver.id, endpoint: endpoint)
        snapshot.recordNames([(255, "MX Master 3S")], for: direct.id, endpoint: endpoint)
        let after = snapshot.options(openEndpoints: [endpoint])
        #expect(Set(before.map(\.id)) == Set(after.map(\.id)))
        #expect(after.first { $0.id == receiver.id }?.address?.index == HIDPPDeviceIndex(1))
        #expect(after.first { $0.id == direct.id }?.address?.index == .receiver)
    }
}
