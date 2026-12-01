import DeskFuseCore
import Testing

@Suite struct HIDPPSmartShiftTests {
    @Test func modeOnlyWritePreservesThresholdsAndConfirmsReadback() async throws {
        let transport = WheelTransport(mode: .freeSpin)
        let wheel = try await makeWheel(transport)
        let patch = try #require(HIDPPSmartShiftPatch(wheelMode: .freeSpin))
        let result = try await wheel.set(patch)
        #expect(result.readback.wheelMode == .freeSpin)
        #expect(result.readback.autoDisengage == 48)
        #expect(result.readback.autoDisengageDefault == 61)
        #expect(await transport.functions == [1, 0])
        #expect(await transport.writePayload == [1, 0, 0])
    }

    @Test func echoDoesNotCountAsASuccessfulModeChange() async throws {
        let transport = WheelTransport(mode: .ratchet)
        let wheel = try await makeWheel(transport)
        let patch = try #require(HIDPPSmartShiftPatch(wheelMode: .freeSpin))
        await #expect(throws: HIDPPFeatureError.readbackMismatch(expected: "wheelMode=1", actual: "wheelMode=2")) {
            try await wheel.set(patch)
        }
    }

    private func makeWheel(_ transport: WheelTransport) async throws -> HIDPPSmartShiftFeature {
        let channel = HIDPPTransactionChannel(sender: HIDPPReportSender { try await transport.reply(to: $0) })
        await transport.bind(channel)
        return try #require(HIDPPSmartShiftFeature(channel: channel, deviceIndex: HIDPPDeviceIndex(1),
            feature: HIDPPFeatureInfo(id: .smartShift, index: HIDPPFeatureIndex(6), type: 0, version: 0)))
    }
}

private actor WheelTransport {
    private let mode: HIDPPWheelMode
    private weak var channel: HIDPPTransactionChannel?
    private(set) var functions: [UInt8] = []
    private(set) var writePayload: [UInt8] = []

    init(mode: HIDPPWheelMode) { self.mode = mode }
    func bind(_ channel: HIDPPTransactionChannel) { self.channel = channel }

    func reply(to request: HIDPPReport) async throws {
        let function = request.header.function.rawValue
        functions.append(function)
        if function == 1 { writePayload = request.parameters }
        let echoedMode = function == 1 ? request.parameters[0] : mode.rawValue
        let response = try HIDPPReport(reportID: request.reportID, header: request.header, parameters: [echoedMode, 48, 61])
        await channel?.receive(response)
    }
}
