import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite struct MouseButtonLayoutTests {
    @Test func g502MatchesReferencePositionsAndGroupsThreeWheelActions() throws {
        let model = MousePhotoModel.g502Lightspeed
        #expect(model.imageName(.top) == "g502-lightspeed-top")
        #expect(model.imageName(.side) == "g502-lightspeed-side")
        let top = model.pins(.top)
        let side = model.pins(.side)
        let all = (top + side).flatMap(\.controls)
        #expect(all.count == 11)
        #expect(Set(all.map(\.id)).count == 11)
        #expect(top.flatMap(\.controls).map(\.id) == [StandardMouseControl.primaryID, 215, 214, 1, 2, 217, 218, 216])
        #expect(side.flatMap(\.controls).map(\.id) == [4, 213, 3])
        let wheel = try #require(top.first { $0.id == 2 })
        let point = wheel.point(in: CGRect(origin: .zero, size: model.photoSize))
        #expect(abs(point.x - 735) < 0.001)
        #expect(abs(point.y - 270) < 0.001)
    }

    @Test func mxUsesSemanticControlsAtTheV1Anchors() throws {
        let model = try #require(MousePhotoModel(name: "MX Master 3S"))
        #expect(model.imageName(.top) == "mx-master-3-top")
        #expect(MousePhotoModel.mxMaster4.imageName(.side) == "mx-master-3-side")
        let top = model.pins(.top)
        let side = model.pins(.side)
        #expect(top.map(\.id) == [StandardMouseControl.primaryID, 2, 1, 0xC4])
        #expect(side.map(\.id) == [4, 3, 0xC3])
        let gesture = try #require(side.last)
        let frame = CGRect(x: 100, y: 20, width: 300, height: 350)
        let photo = MousePhotoModel.fittedPhoto(in: frame, source: model.photoSize)
        #expect(photo.width == 300)
        #expect(photo.midY == frame.midY)
        #expect(abs(gesture.point(in: photo).x - 283) < 0.001)
        #expect(gesture.anchor.y == 0.685)
    }

    @Test func exactReceiverIdentifierDoesNotClaimOtherLogitechModels() {
        #expect(MousePhotoModel.receiverLabel(vendor: 0x046D, product: 0xC539) == "G502 LIGHTSPEED 接收器")
        #expect(MousePhotoModel.receiverLabel(vendor: 0x046D, product: 0xC548) == nil)
        #expect(MousePhotoModel(name: "G502 X") == nil)
        #expect(MousePhotoModel(name: "Generic USB mouse") == nil)
    }

    @Test func configuredHardwareKeysNeverAppearActiveOrAcceptNewActions() throws {
        let controls = MousePhotoModel.allCases.flatMap { model in
            MousePhotoModel.Angle.allCases.flatMap { model.pins($0).flatMap(\.controls) }
        }
        let modeButton = try #require(controls.first { $0.id == 0xC4 })
        #expect(!modeButton.standard)
        for control in controls.filter({ !$0.standard }) {
            let state = control.mappingState(configured: true, standardEnabled: true, standardActive: true)
            #expect(state == .hardwareUnavailable)
            #expect(!state.allowsNewMapping)
            #expect(!state.reflectsAppliedMapping)
        }
    }

    @Test func standardMappingRequiresBothEnablementAndAnActiveEventTap() throws {
        let button = try #require(MousePhotoModel.standardControls.first)
        #expect(button.mappingState(configured: false, standardEnabled: true, standardActive: true) == .original)
        #expect(button.mappingState(configured: true, standardEnabled: false, standardActive: false) == .disabled)
        #expect(button.mappingState(configured: true, standardEnabled: true, standardActive: false) == .waitingForInputAccess)
        #expect(button.mappingState(configured: true, standardEnabled: true, standardActive: true).reflectsAppliedMapping)
    }

    @Test func savingOneButtonPreservesOtherMappingsAndDistinguishesDisableFromDefault() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MouseProfileStore(directory: directory)
        let id = try #require(StandardMouseControl.id(forButton: 0))
        let original = try MouseProfile(version: 1, name: "Mouse", global: [.init(controlID: 0xC3, action: .copy)])
        try await store.upsert(original, replacingVersion: nil)
        let changed = try MouseProfile(id: original.id, version: 2, name: original.name,
            global: MouseControlMapping.setting(id, to: MouseActionIntent.none, in: original.global))
        try await store.upsert(changed, replacingVersion: 1)
        await store.close()
        let reopened = MouseProfileStore(directory: directory)
        let loaded = try await reopened.load()
        #expect(loaded.first?.global == [.init(controlID: 0xC3, action: .copy), .init(controlID: id, action: .none)])
        #expect(MouseControlMapping.setting(id, to: nil, in: changed.global) == original.global)
        await reopened.close()
    }

    @Test func schematicLayoutCoversAllControlsAndRespectsAvailableModes() {
        #expect(MousePhotoModel.availableModes(for: nil) == [.layout])
        #expect(MousePhotoModel.defaultMode(for: nil) == .layout)
        #expect(MousePhotoModel.availableModes(for: .mxMaster3) == [.side, .top, .layout])
        #expect(MousePhotoModel.defaultMode(for: .mxMaster3) == .top)

        let generic = MousePhotoModel.schematicPins(for: nil)
        #expect(Set(generic.flatMap(\.controls).map(\.id)) == Set(MousePhotoModel.standardControls.map(\.id)))

        for model in MousePhotoModel.allCases {
            let photoControlIDs = Set(MousePhotoModel.Angle.allCases.flatMap { model.pins($0).flatMap(\.controls).map(\.id) })
            let schematic = MousePhotoModel.schematicPins(for: model)
            let schematicControlIDs = schematic.flatMap(\.controls).map(\.id)
            #expect(Set(schematicControlIDs) == photoControlIDs)
            #expect(schematicControlIDs.count == photoControlIDs.count)
            for pin in schematic {
                #expect((0.0...1.0).contains(pin.anchor.x))
                #expect((0.0...1.0).contains(pin.anchor.y))
            }
        }
    }

    @Test @MainActor func standardMouseMapperResolvesPerAppOverrideBeforeGlobal() throws {
        let profile = try MouseProfile(
            version: 1,
            name: "Per-App",
            global: [
                .init(controlID: 3, action: .back),
                .init(controlID: 4, action: .forward),
            ],
            applications: [
                .init(bundleID: "com.apple.Safari", controls: [
                    .init(controlID: 4, action: .copy),
                    .init(controlID: 3, action: .none),
                ]),
            ]
        )
        #expect(StandardMouseMapper.resolvedAction(controlID: 4, in: profile, bundleID: "com.apple.Safari") == .copy)
        #expect(StandardMouseMapper.resolvedAction(controlID: 3, in: profile, bundleID: "com.apple.Safari") == MouseActionIntent.none)
        #expect(StandardMouseMapper.resolvedAction(controlID: 4, in: profile, bundleID: "com.apple.finder") == .forward)
        #expect(StandardMouseMapper.resolvedAction(controlID: 4, in: profile, bundleID: nil) == .forward)
        #expect(StandardMouseMapper.resolvedAction(controlID: 2, in: profile, bundleID: "com.apple.Safari") == nil)
    }

    @Test @MainActor func standardMouseMapperDistinguishesNoMappingsFromMissingPermissionsAndSecureInput() throws {
        let granted = MacInputEnvironment(
            accessibilityTrusted: true,
            listenAccess: true,
            postAccess: true,
            secureInput: false,
            capsLock: false
        )
        let missingListen = MacInputEnvironment(
            accessibilityTrusted: true,
            listenAccess: false,
            postAccess: true,
            secureInput: false,
            capsLock: false
        )
        let secureInput = MacInputEnvironment(
            accessibilityTrusted: true,
            listenAccess: true,
            postAccess: true,
            secureInput: true,
            capsLock: false
        )
        let mapper = StandardMouseMapper()
        defer { mapper.close() }

        // Disabled state
        mapper.update(profile: nil, enabled: false, environment: granted)
        #expect(mapper.state == .disabled)
        #expect(!mapper.isActive)

        // Enabled with all permissions granted, but no saved profile yet -> idle, NOT missingPermissions!
        mapper.update(profile: nil, enabled: true, environment: granted)
        #expect(mapper.state == .idleNoMappings)
        #expect(!mapper.isActive)

        // Profile containing only G502/MX hardware buttons -> standard mapper stays idle (no unnecessary tap).
        let hardwareOnly = try MouseProfile(
            version: 1,
            name: "G502",
            global: [.init(controlID: 213, action: .missionControl)]
        )
        #expect(!StandardMouseMapper.hasStandardMappings(in: hardwareOnly))
        mapper.update(profile: hardwareOnly, enabled: true, environment: granted)
        #expect(mapper.state == .idleNoMappings)

        // Standard mapping present in profile is detected.
        let standardProfile = try MouseProfile(
            version: 1,
            name: "Standard",
            global: [.init(controlID: 4, action: .switchDesktopLeft)]
        )
        #expect(StandardMouseMapper.hasStandardMappings(in: standardProfile))

        // Missing permissions reported accurately even without profile.
        mapper.update(profile: nil, enabled: true, environment: missingListen)
        #expect(mapper.state == .missingPermissions)

        // Secure input reported separately from missing permissions.
        mapper.update(profile: standardProfile, enabled: true, environment: secureInput)
        #expect(mapper.state == .secureInputBlocked)
    }
}
