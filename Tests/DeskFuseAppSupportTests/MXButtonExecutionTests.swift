import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite struct MXButtonExecutionTests {
    @Test func wheelModePressSubmitsOneCompleteMissionControlChord() throws {
        let profile = try MouseProfile(version: 2, name: "MX", global: [.init(controlID: 0xC4, action: .missionControl)])
        var execution = MXButtonExecution(profile: profile)
        let down = try event(profile, phase: .down)
        let up = try event(profile, phase: .up)
        let control = InputControl.key(page: 7, usage: 224)
        let arrow = InputControl.key(page: 7, usage: 82)
        let systemBinding: [String: Any] = ["32": ["enabled": true, "value": ["type": "standard", "parameters": [65535, 126, 8650752]]]]
        #expect(try execution.next(down, hotKeys: systemBinding) == [.semantic(.press(control)), .semantic(.press(arrow)),
                                             .semantic(.release(arrow)), .semantic(.release(control))])
        #expect(try execution.next(down) == nil)
        #expect(try execution.next(up) == nil)
        #expect(try execution.next(down) != nil)
    }

    @Test func onlyConfiguredMXControlsCanBeDivertedAndStaleEventsAreIgnored() throws {
        let profile = try MouseProfile(version: 2, name: "MX", global: [
            .init(controlID: 0xC4, action: .missionControl), .init(controlID: 0xC3, action: .mouseButton(1)),
            .init(controlID: 2, action: .copy),
        ])
        var execution = MXButtonExecution(profile: profile)
        #expect(MXButtonExecution.configuredControls(profile) == [0xC3, 0xC4])
        #expect(try execution.next(event(profile, phase: .down, id: 2)) == nil)
        #expect(try execution.next(event(profile, phase: .down, id: 0xC3)) == [.semantic(.press(.button(1)))])
        #expect(try execution.next(event(profile, phase: .up, id: 0xC3)) == [.semantic(.release(.button(1)))])
        #expect(try execution.next(event(profile, phase: .down, version: 1)) == nil)
    }

    @Test func disabledMXControlIsSwallowedWithoutInjectingAnything() throws {
        let profile = try MouseProfile(version: 2, name: "MX", global: [.init(controlID: 0xC3, action: .none)])
        var execution = MXButtonExecution(profile: profile)
        #expect(MXButtonExecution.configuredControls(profile) == [0xC3])
        #expect(try execution.next(event(profile, phase: .down, id: 0xC3)) == nil)
        #expect(try execution.next(event(profile, phase: .up, id: 0xC3)) == nil)
    }

    @Test func twoPhysicalButtonsSharingOneActionReleaseOnlyAfterTheLastButton() throws {
        let profile = try MouseProfile(version: 2, name: "MX", global: [
            .init(controlID: 0xC3, action: .mouseButton(1)), .init(controlID: 0xC4, action: .mouseButton(1)),
        ])
        var execution = MXButtonExecution(profile: profile)
        #expect(try execution.next(event(profile, phase: .down, id: 0xC3)) == [.semantic(.press(.button(1)))])
        #expect(try execution.next(event(profile, phase: .down, id: 0xC4)) == nil)
        #expect(try execution.next(event(profile, phase: .up, id: 0xC3)) == nil)
        #expect(try execution.next(event(profile, phase: .cancel, id: 0xC4)) == [.semantic(.release(.button(1)))])
        #expect(try execution.next(event(profile, phase: .up, id: 0xC4)) == nil)
        #expect(try execution.next(event(profile, phase: .down, id: 0xC4)) == [.semantic(.press(.button(1)))])
    }

    @Test func missionControlUsesTheConfiguredMacShortcutAndRejectsADisabledBinding() throws {
        let custom: [String: Any] = ["32": ["enabled": true, "value": ["type": "standard", "parameters": [65535, 103, 0x80000]]]]
        #expect(try MXButtonExecution.keys(for: .missionControl, hotKeys: custom) == [.key(page: 7, usage: 226), .key(page: 7, usage: 68)])
        #expect(throws: MXButtonExecutionError.unsupportedSystemShortcut) {
            try MXButtonExecution.keys(for: .missionControl, hotKeys: ["32": ["enabled": false]])
        }
    }

    @Test func perAppOverrideTakesPrecedenceAndReleasesOriginalActionAcrossAppSwitch() throws {
        let profile = try MouseProfile(
            version: 3,
            name: "MX Apps",
            global: [.init(controlID: 0xC3, action: .missionControl)],
            applications: [
                .init(bundleID: "com.apple.Safari", controls: [.init(controlID: 0xC3, action: .mouseButton(1))]),
            ]
        )
        var execution = MXButtonExecution(profile: profile)
        #expect(try execution.next(event(profile, phase: .down, id: 0xC3), targetBundleID: "com.apple.Safari") == [
            .semantic(.press(.button(1))),
        ])
        // Even if the foreground app changes before button release, release matches the pressed button.
        #expect(try execution.next(event(profile, phase: .up, id: 0xC3), targetBundleID: "com.apple.finder") == [
            .semantic(.release(.button(1))),
        ])
        // Other apps fall back to the global mapping.
        let control = InputControl.key(page: 7, usage: 224)
        let arrow = InputControl.key(page: 7, usage: 82)
        #expect(try execution.next(event(profile, phase: .down, id: 0xC3), targetBundleID: "com.apple.finder") == [
            .semantic(.press(control)), .semantic(.press(arrow)),
            .semantic(.release(arrow)), .semantic(.release(control)),
        ])
    }

    @Test func g502ExecutionSupportsGlobalAndPerAppExtendedKeysAndRejectsDisable() throws {
        let profile = try MouseProfile(
            version: 4,
            name: "G502",
            global: [
                .init(controlID: 213, action: .missionControl),
                .init(controlID: 214, action: .none), // cannot suppress native G502 buttons
                .init(controlID: 4, action: .copy),   // standard button, not G502 spy
            ],
            applications: [
                .init(bundleID: "com.apple.Safari", controls: [
                    .init(controlID: 217, action: .switchDesktopLeft),
                ]),
            ]
        )
        #expect(!MXButtonExecution.supportsG502(.none))
        #expect(MXButtonExecution.supportsG502(.missionControl))
        #expect(MXButtonExecution.configuredG502Controls(profile) == [213, 217])

        var execution = MXButtonExecution(
            profile: profile,
            controls: MXButtonExecution.g502Controls,
            allowsNone: false
        )
        // G7 mapped to .none is ignored.
        #expect(try execution.next(event(profile, phase: .down, id: 214), targetBundleID: "com.apple.Safari") == nil)
        // Standard side button 4 is ignored by G502 spy execution.
        #expect(try execution.next(event(profile, phase: .down, id: 4), targetBundleID: "com.apple.Safari") == nil)
        // Wheel tilt left (217) configured only for Safari triggers in Safari and does nothing in Finder.
        #expect(try execution.next(event(profile, phase: .down, id: 217), targetBundleID: "com.apple.finder") == nil)
        let safariPress = try execution.next(event(profile, phase: .down, id: 217), targetBundleID: "com.apple.Safari")
        #expect(safariPress != nil)
        #expect(try execution.next(event(profile, phase: .up, id: 217), targetBundleID: "com.apple.Safari") == nil)
    }

    private func event(_ profile: MouseProfile, phase: MouseIntentPhase, id: UInt16 = 0xC4, version: UInt64? = nil) throws -> MouseIntentEvent {
        try MouseIntentEvent(profileID: profile.id, profileVersion: version ?? profile.version, controlID: id, phase: phase)
    }
}
