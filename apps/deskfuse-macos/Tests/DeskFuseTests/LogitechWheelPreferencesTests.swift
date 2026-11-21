import Foundation
import Testing
@testable import DeskFuse

@MainActor
struct LogitechWheelPreferencesTests {
    private func withPreferences(_ body: @MainActor (UserDefaults, LogitechWheelPreferences) async throws -> Void) async throws {
        let suite = "LogitechWheelPreferencesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults, LogitechWheelPreferences(defaults: defaults))
    }

    @Test func persistsBothModesAndKeepsMouseNamesSeparate() async throws {
        try await withPreferences { defaults, preferences in
            #expect(preferences.isEmpty)
            preferences.save(name: "MX Master 3S", freespin: false)
            preferences.save(name: "MX Anywhere 3", freespin: true)
            let reloaded = LogitechWheelPreferences(defaults: defaults)
            #expect(!reloaded.isEmpty)
            #expect(reloaded.modes["MX Master 3S"] == false)
            #expect(reloaded.modes["MX Anywhere 3"] == true)
            preferences.save(name: "MX Master 3S", freespin: true)
            #expect(reloaded.modes["MX Master 3S"] == true)
            #expect(reloaded.modes["MX Anywhere 3"] == true)
        }
    }

    @Test func noPreferenceLeavesHardwareUntouched() async throws {
        try await withPreferences { _, preferences in
            var writes = 0
            let restored = await preferences.restore(name: "MX Master 3S", current: true) { _ in
                writes += 1
                return true
            }
            #expect(restored)
            #expect(writes == 0)
            #expect(preferences.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func restoresSavedModeAfterReload(freespin: Bool) async throws {
        try await withPreferences { defaults, preferences in
            preferences.save(name: "MX Master 3S", freespin: freespin)
            let reloaded = LogitechWheelPreferences(defaults: defaults)
            var applied: Bool?
            let restored = await reloaded.restore(name: "MX Master 3S", current: !freespin) { value in
                applied = value
                return true
            }
            #expect(restored)
            #expect(applied == freespin)
            #expect(reloaded.modes["MX Master 3S"] == freespin)
        }
    }

    @Test func matchingModeDoesNotWrite() async throws {
        try await withPreferences { _, preferences in
            preferences.save(name: "MX Master 3S", freespin: false)
            var writes = 0
            let restored = await preferences.restore(name: "MX Master 3S", current: false) { _ in
                writes += 1
                return true
            }
            #expect(restored)
            #expect(writes == 0)
        }
    }

    @Test func failedRestoreKeepsPreferenceForRetry() async throws {
        try await withPreferences { _, preferences in
            preferences.save(name: "MX Master 3S", freespin: false)
            let failed = await preferences.restore(name: "MX Master 3S", current: true) { _ in false }
            #expect(!failed)
            #expect(preferences.modes["MX Master 3S"] == false)
            var applied: Bool?
            let retried = await preferences.restore(name: "MX Master 3S", current: true) { value in
                applied = value
                return true
            }
            #expect(retried)
            #expect(applied == false)
        }
    }

    @Test func recognizesReceiverReconnectWithoutConfusingFeatureReports() {
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x41, 0x10, 0x20, 0, 0]) == true)
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x41, 0x10, 0x60, 0, 0]) == false)
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x41, 0x02, 0x40, 0, 0]) == true)
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x41, 0, 0, 0, 0]) == nil)
        #expect(LogitechHIDProtocol.receiverConnection([0xff, 0x41, 0x10, 0, 0, 0]) == nil)
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x04, 0, 0, 0, 0]) == nil)
        #expect(LogitechHIDProtocol.receiverConnection([1, 0x41]) == nil)
    }
}
