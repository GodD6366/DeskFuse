import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@MainActor
struct WheelModeRecoveryTests {
    typealias Device = WheelModeRecovery.Device

    private func config(_ mode: HIDPPWheelMode, auto: UInt8 = 255) throws -> HIDPPSmartShiftConfiguration {
        try .init(wheelMode: mode, autoDisengage: auto, autoDisengageDefault: 40)
    }

    private func device(_ unit: [UInt8]?) -> Device {
        .init(endpoint: UUID(), index: HIDPPDeviceIndex(1), unit: unit, serial: "receiver")
    }

    @Test func onlyExplicitReadbackFollowsTheSameMouseAcrossReconnections() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = WheelModeRecovery(defaults: defaults)
        let original = device([1, 2, 3, 4])
        let ratchet = try config(.ratchet), free = try config(.freeSpin)
        recovery.record(ratchet, device: original, explicit: false)
        #expect(!recovery.hasSelection)
        #expect(recovery.check(free, device: original) == .leave)
        recovery.record(ratchet, device: original, explicit: true)
        recovery.record(free, device: original, explicit: false)
        let restarted = WheelModeRecovery(defaults: defaults)
        let reattached = device([1, 2, 3, 4])
        #expect(restarted.check(free, device: reattached) == .restore(.ratchet))
        #expect(restarted.check(ratchet, device: reattached) == .leave)
        #expect(restarted.check(free, device: device([1, 2, 3, 5])) == .leave)
        restarted.record(free, device: reattached, explicit: true)
        #expect(restarted.check(ratchet, device: reattached) == .restore(.freeSpin))
    }

    @Test func temporarySmartShiftAndNewManualSelectionCancelRecovery() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = WheelModeRecovery(defaults: defaults)
        let mouse = device([1, 2, 3, 4]), start = ContinuousClock.now
        let ratchet = try config(.ratchet, auto: 20), free = try config(.freeSpin, auto: 20)
        recovery.record(ratchet, device: mouse, explicit: true)
        #expect(recovery.check(free, device: mouse, now: start) == .confirmLater)
        #expect(recovery.check(ratchet, device: mouse, now: start + .seconds(3)) == .leave)
        #expect(recovery.check(free, device: mouse, now: start + .seconds(4)) == .confirmLater)
        #expect(recovery.check(free, device: mouse, now: start + .seconds(7)) == .restore(.ratchet))
        #expect(recovery.check(free, device: mouse, now: start + .seconds(8)) == .confirmLater)
        recovery.record(free, device: mouse, explicit: true)
        #expect(recovery.check(free, device: mouse, now: start + .seconds(11)) == .leave)
    }

    @Test func anonymousReceiverSlotCannotTransferPreferenceToAnotherConnection() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recovery = WheelModeRecovery(defaults: defaults)
        let mouse = device(nil), free = try config(.freeSpin)
        recovery.record(try config(.ratchet), device: mouse, explicit: true)
        #expect(recovery.check(free, device: mouse) == .restore(.ratchet))
        #expect(recovery.check(free, device: device(nil)) == .leave)
        recovery.forget(endpoint: mouse.endpoint)
        #expect(!recovery.hasSelection)
        #expect(recovery.check(free, device: mouse) == .leave)
    }
}
