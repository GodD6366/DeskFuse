@testable import DeskFuseCore
import Foundation
import Testing

@Suite struct HIDPPMouseButtonSpyTests {
    @Test func capabilityDiscoveryFindsMouseButtonSpyFeature() async throws {
        let deviceIndex = HIDPPDeviceIndex(1)
        let spyFeatureIndex = HIDPPFeatureIndex(9)
        let box = Mutex<HIDPPTransactionChannel?>(nil)
        let channel = HIDPPTransactionChannel(sender: HIDPPReportSender { report in
            guard report.header.featureIndex == .root, report.header.function == .getFeature,
                  report.parameters.count >= 2 else { return }
            let featureID = UInt16(report.parameters[0]) << 8 | UInt16(report.parameters[1])
            let replyIndex: UInt8 = featureID == HIDPPFeatureID.mouseButtonSpy.rawValue ? spyFeatureIndex.rawValue : 0
            let reply = try HIDPPReport(
                reportID: .short,
                header: report.header,
                parameters: [replyIndex, 0x00, 0x00]
            )
            if let ch = box.withLock({ $0 }) {
                Task { await ch.receive(reply) }
            }
        })
        box.withLock { $0 = channel }

        let capabilities = try await HIDPPCapabilityDiscovery(channel: channel, deviceIndex: deviceIndex).discover()
        #expect(capabilities.mouseButtonSpyAvailable)
        #expect(capabilities.mouseButtonSpy?.index == spyFeatureIndex)
        #expect(capabilities.mouseButtonSpy?.id == .mouseButtonSpy)
    }

    @Test func notificationDecoderExtractsG502BitmaskControls() throws {
        let deviceIndex = HIDPPDeviceIndex(1)
        let featureIndex = HIDPPFeatureIndex(9)
        let header = HIDPPHeader(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            function: try HIDPPFunction(0),
            softwareID: try #require(HIDPPSoftwareID(rawValue: 0))
        )
        // Bits 5 (213=G6), 7 (215=G8), 9 (217=wheel left), 10 (218=wheel right):
        // (1<<5) | (1<<7) | (1<<9) | (1<<10) = 0x06A0
        let report = try HIDPPReport(reportID: .long, header: header, parameters: [0x06, 0xA0])
        let pressed = HIDPPMouseButtonSpyNotificationDecoder.decode(
            report,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            buttonCount: 11
        )
        #expect(pressed == [213, 215, 217, 218])

        // Non-notification software ID must be ignored.
        let nonNotification = try HIDPPReport(
            reportID: .long,
            header: HIDPPHeader(
                deviceIndex: deviceIndex,
                featureIndex: featureIndex,
                function: try HIDPPFunction(0),
                softwareID: .deskFuse
            ),
            parameters: [0x06, 0xA0]
        )
        #expect(
            HIDPPMouseButtonSpyNotificationDecoder.decode(
                nonNotification,
                deviceIndex: deviceIndex,
                featureIndex: featureIndex,
                buttonCount: 11
            ) == nil
        )
    }

    @Test func buttonSpySessionFiltersMonitoredControlsAndCancelsHeldOnStop() async throws {
        let deviceIndex = HIDPPDeviceIndex(1)
        let featureIndex = HIDPPFeatureIndex(9)
        let sentFunctions = Mutex<[UInt8]>([])
        let box = Mutex<HIDPPTransactionChannel?>(nil)
        let channel = HIDPPTransactionChannel(sender: HIDPPReportSender { report in
            guard report.header.featureIndex == featureIndex else { return }
            let fn = report.header.function.rawValue
            sentFunctions.withLock { $0.append(fn) }
            let params: [UInt8] = fn == 0 ? [11] : []
            let reply = try HIDPPReport(reportID: .short, header: report.header, parameters: params)
            if let ch = box.withLock({ $0 }) {
                Task { await ch.receive(reply) }
            }
        })
        box.withLock { $0 = channel }

        let feature = try #require(
            HIDPPMouseButtonSpyFeature(
                channel: channel,
                deviceIndex: deviceIndex,
                feature: HIDPPFeatureInfo(id: .mouseButtonSpy, index: featureIndex, type: 0, version: 0)
            )
        )
        struct RecordedEvent: Equatable, Sendable {
            let controlID: UInt16
            let phase: HIDPPDivertPhase
        }
        let recorded = Mutex<[RecordedEvent]>([])
        let session = try HIDPPMouseButtonSpySession<RecordedEvent>(
            feature: feature,
            controlIDs: [213, 217],
            eventBuilder: { controlID, phase in RecordedEvent(controlID: controlID, phase: phase) },
            onEvent: { event in recorded.withLock { $0.append(event) } }
        )

        let count = try await session.start()
        #expect(count == 11)
        #expect(session.isActive)
        #expect(session.monitoredControls == [213, 217])
        #expect(sentFunctions.withLock { $0 } == [0, 1])

        let notifHeader = HIDPPHeader(
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            function: try HIDPPFunction(0),
            softwareID: try #require(HIDPPSoftwareID(rawValue: 0))
        )
        // Press G1 (bit 0 = 208, unmonitored) + G6 (bit 5 = 213, monitored): 0x0021
        await channel.receive(try HIDPPReport(reportID: .long, header: notifHeader, parameters: [0x00, 0x21]))
        // Release G6 and press Wheel Left (bit 9 = 217): 0x0200
        await channel.receive(try HIDPPReport(reportID: .long, header: notifHeader, parameters: [0x02, 0x00]))
        // Stop while Wheel Left is still held -> must emit .cancel and send function 2 (stop).
        try await session.stop()

        #expect(!session.isActive)
        #expect(sentFunctions.withLock { $0 } == [0, 1, 2])
        #expect(
            recorded.withLock { $0 } == [
                RecordedEvent(controlID: 213, phase: .down),
                RecordedEvent(controlID: 213, phase: .up),
                RecordedEvent(controlID: 217, phase: .down),
                RecordedEvent(controlID: 217, phase: .cancel),
            ]
        )
    }
}
