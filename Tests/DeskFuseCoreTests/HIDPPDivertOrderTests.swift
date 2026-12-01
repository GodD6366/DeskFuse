@testable import DeskFuseCore
import Foundation
import Synchronization
import Testing

@Suite struct HIDPPDivertOrderTests {
    @Test func pressAtArmBoundaryPrecedesReleaseAndAbortEmitsNothing() async throws {
        let channel = HIDPPTransactionChannel(sender: HIDPPReportSender { _ in })
        let events = Mutex<[HIDPPDivertPhase]>([])
        let control = try #require(HIDPPControlID(rawValue: 0xC4))
        let endpoint = HIDPPHIDEndpointIdentity(
            registryID: nil, vendorID: 0x046D, productID: 0xC548, product: "Receiver", manufacturer: "Logitech",
            transport: "USB", serialNumber: nil, locationID: 1, primaryUsagePage: 0xFF00, primaryUsage: 1,
            maximumInputReportSize: 20, maximumOutputReportSize: 20,
            reportLayout: HIDPPReportLayout(inputBitsByReportID: [0x11: 152], outputBitsByReportID: [0x11: 152])
        )
        let binding = HIDPPDivertBinding(endpointIdentity: endpoint, deviceIndex: HIDPPDeviceIndex(2),
                                        featureIndex: HIDPPFeatureIndex(5), controlIDs: [control])
        let router = try HIDPPDivertNotificationRouter(
            binding: binding, profileID: UUID(), profileVersion: 1, eventBuilder: { _, phase in phase },
            onIntent: { phase in events.withLock { $0.append(phase) } }
        )
        await channel.addNotificationObserver { router.receive($0) }
        let header = HIDPPHeader(deviceIndex: binding.deviceIndex, featureIndex: binding.featureIndex,
                                 function: .getFeature, softwareID: try #require(HIDPPSoftwareID(rawValue: 0)))
        let down = try HIDPPReport(reportID: .long, header: header, parameters: [0, 0xC4, 0, 0, 0, 0, 0, 0])
        let up = try HIDPPReport(reportID: .long, header: header, parameters: Array(repeating: 0, count: 8))
        await channel.receive(down)
        router.deactivate()
        #expect(events.withLock { $0 }.isEmpty)
        await channel.receive(down)
        await channel.activateDivertNotifications(router)
        await channel.receive(up)
        #expect(events.withLock { $0 } == [.down, .up])
    }
}
