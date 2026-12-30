import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct PermissionFlowTests {
    // MARK: - Preferences Persistence

    @Test func firstLaunchEvaluatesPermissionsOnceAfterOpeningNativeData() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("DeskFuse-v2")
        let old = root.appendingPathComponent("DeskFuse")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let sentinel = old.appendingPathComponent("history.sqlite")
        let contents = Data("untouched".utf8)
        try contents.write(to: sentinel)
        let active = try NativeDataDirectory.active(in: base)
        #expect(active == base)
        #expect(!FileManager.default.fileExists(atPath: base.path))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: active, board: board, ephemeral: true)
        var evaluations = 0
        runtime.onReady = { [weak runtime] in
            #expect(runtime?.isReady == true)
            #expect(runtime?.preferencesLoaded == true)
            #expect(runtime?.preferences.permissionOnboardingCompleted == false)
            evaluations += 1
        }
        runtime.start()
        for _ in 0..<250 where !runtime.isReady && runtime.startupError == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        runtime.start()
        #expect(runtime.startupError == nil)
        #expect(evaluations == 1)
        try await runtime.close()
        #expect(try Data(contentsOf: sentinel) == contents)
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("RuntimeSelection").path))
    }

    @Test("NativePreferences persists permissionOnboardingCompleted and decodes legacy JSON as false")
    func nativePreferencesOnboardingFlagRoundTrip() throws {
        var fresh = NativePreferences()
        #expect(fresh.permissionOnboardingCompleted == false)

        fresh.permissionOnboardingCompleted = true
        let encoded = try JSONEncoder().encode(fresh)
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: encoded)
        #expect(decoded.permissionOnboardingCompleted == true)

        var jsonObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObject.removeValue(forKey: "permissionOnboardingCompleted")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)
        let legacyDecoded = try JSONDecoder().decode(NativePreferences.self, from: legacyData)
        #expect(legacyDecoded.permissionOnboardingCompleted == false)
    }

    // MARK: - Snapshot & Permission Metadata

    @Test("Core onboarding includes accessibility, input monitoring, and screen recording while Wi-Fi and microphone stay on demand")
    func coreAndOptionalPermissionPartitionMatchesProductPolicy() {
        #expect(DeskFusePermission.onboardingCore == [.accessibility, .inputMonitoring, .screenRecording])
        #expect(DeskFusePermission.onboardingOptional == [.location, .microphone])
        #expect(DeskFusePermission.screenRecording.isCoreOnboarding == true)
        #expect(DeskFusePermission.location.isCoreOnboarding == false)
        #expect(DeskFusePermission.microphone.isCoreOnboarding == false)
    }

    @Test("Accessibility requires both AX trust and post event access, and fresh TCC probe surfaces pending relaunch")
    func accessibilityRequiresTrustAndPostAccess() {
        let missingPost = DeskFusePermissionSnapshot.make(
            inputEnvironment: MacInputEnvironment(
                accessibilityTrusted: true,
                listenAccess: true,
                postAccess: false,
                secureInput: false,
                capsLock: false
            ),
            wifiPermission: .granted,
            microphonePermission: .authorized,
            screenCaptureAllowed: true
        )
        #expect(!missingPost.isGranted(.accessibility))
        #expect(missingPost.missingCorePermissions == [.accessibility])

        let grantedAllCore = DeskFusePermissionSnapshot.make(
            inputEnvironment: MacInputEnvironment(
                accessibilityTrusted: true,
                listenAccess: true,
                postAccess: true,
                secureInput: false,
                capsLock: false
            ),
            wifiPermission: .notDetermined,
            microphonePermission: .notDetermined,
            screenCaptureAllowed: true
        )
        #expect(grantedAllCore.isGranted(.accessibility))
        #expect(grantedAllCore.isGranted(.screenRecording))
        #expect(grantedAllCore.corePermissionsReady)
        #expect(grantedAllCore.missingCorePermissions.isEmpty)

        // Fresh TCC probe detects newly granted Input Monitoring & Screen Recording even when
        // in-process CoreGraphics preflight still returns negatively cached false.
        let pendingRelaunch = DeskFusePermissionSnapshot.make(
            inputEnvironment: MacInputEnvironment(
                accessibilityTrusted: true,
                listenAccess: false,
                postAccess: true,
                secureInput: false,
                capsLock: false
            ),
            wifiPermission: .notDetermined,
            microphonePermission: .notDetermined,
            screenCaptureAllowed: false,
            freshTCCProbe: FreshTCCProbeResult(
                accessibility: true,
                post: true,
                listen: true,
                screenRecording: true
            )
        )
        #expect(pendingRelaunch[.accessibility] == .granted)
        #expect(pendingRelaunch[.inputMonitoring] == .grantedPendingRelaunch)
        #expect(pendingRelaunch[.screenRecording] == .grantedPendingRelaunch)
        #expect(pendingRelaunch.permissionsPendingRelaunch == [.inputMonitoring, .screenRecording])
    }

    @Test("Floating guide capabilities, PrivacySecurity extension deeplinks, and Accessibility rename across macOS versions")
    func floatingGuideCapabilitiesMatchSystemSettings() {
        #expect(DeskFusePermission.accessibility.supportsFloatingGuide == true)
        #expect(DeskFusePermission.inputMonitoring.supportsFloatingGuide == true)
        #expect(DeskFusePermission.screenRecording.supportsFloatingGuide == true)
        #expect(DeskFusePermission.location.supportsFloatingGuide == false)
        #expect(DeskFusePermission.microphone.supportsFloatingGuide == false)

        #expect(
            DeskFusePermission.accessibility.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        )
        #expect(
            DeskFusePermission.inputMonitoring.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent"
        )
        #expect(
            DeskFusePermission.screenRecording.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        )
        #expect(
            DeskFusePermission.location.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocationServices"
        )
        #expect(
            DeskFusePermission.microphone.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
        )

        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)
        let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        let macOS272 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        let macOS273 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let macOS28 = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)

        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS15) == "辅助功能")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS26) == "辅助功能")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS27) == "设备控制和数据访问")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS272) == "设备控制和数据访问")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS273) == "系统与App保护覆盖")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS28) == "系统与App保护覆盖")

        #expect(DeskFusePermission.usesDeviceControlAndDataAccessTitle(operatingSystemVersion: macOS26) == false)
        #expect(DeskFusePermission.usesDeviceControlAndDataAccessTitle(operatingSystemVersion: macOS27) == true)
        #expect(DeskFusePermission.usesDeviceControlAndDataAccessTitle(operatingSystemVersion: macOS272) == true)
        #expect(DeskFusePermission.usesDeviceControlAndDataAccessTitle(operatingSystemVersion: macOS273) == false)
        #expect(DeskFusePermission.usesSystemAndAppProtectionOverrideTitle(operatingSystemVersion: macOS272) == false)
        #expect(DeskFusePermission.usesSystemAndAppProtectionOverrideTitle(operatingSystemVersion: macOS273) == true)
        #expect(DeskFusePermission.usesSystemAndAppProtectionOverrideTitle(operatingSystemVersion: macOS28) == true)

        #expect(DeskFusePermission.accessibility.displaySummary(operatingSystemVersion: macOS15) == DeskFusePermission.accessibility.summary)
        #expect(DeskFusePermission.accessibility.displaySummary(operatingSystemVersion: macOS27).contains("设备控制和数据访问"))
        #expect(DeskFusePermission.accessibility.displaySummary(operatingSystemVersion: macOS273).contains("系统与App保护覆盖"))
        #expect(DeskFusePermission.inputMonitoring.displaySummary(operatingSystemVersion: macOS273) == DeskFusePermission.inputMonitoring.summary)
    }

    @Test("Picker guidance activates strictly on macOS 27.3+ for floating-guide permissions", arguments: DeskFusePermission.allCases)
    func pickerGuidanceVersionAndPaneBoundaries(_ permission: DeskFusePermission) {
        func guide(_ major: Int, _ minor: Int, _ patch: Int = 0) -> DeskFusePermission.PickerGuide? {
            permission.pickerGuide(
                operatingSystemVersion: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
            )
        }

        #expect(guide(26, 5) == nil)
        #expect(guide(27, 2, 1) == nil)

        let expectedUsesPicker = permission.supportsFloatingGuide
        #expect((guide(27, 3) != nil) == expectedUsesPicker)
        #expect((guide(27, 4) != nil) == expectedUsesPicker)
        #expect((guide(28, 0) != nil) == expectedUsesPicker)
    }

    @Test("Picker instructions reference the exact macOS 27.3 controls and preserve literal app names")
    func pickerInstructionsIdentifyControlsAndLiteralAppName() throws {
        let macOS273 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let appName = "DeskFuse **测试**"
        let expectedCues: [DeskFusePermission: [String]] = [
            .accessibility: ["系统与App保护覆盖", "最近请求", "选取App…"],
            .inputMonitoring: ["输入监控", "+"],
            .screenRecording: ["上方的录屏列表", "上方的“+”"],
        ]

        for (permission, cues) in expectedCues {
            let guide = try #require(permission.pickerGuide(operatingSystemVersion: macOS273))
            let attributed = guide.instructions(appName: appName)
            for cue in cues {
                #expect(attributed.range(of: cue) != nil, "Missing \(cue) for \(permission)")
            }
            let appRange = try #require(attributed.range(of: appName))
            #expect(attributed[appRange].inlinePresentationIntent == .stronglyEmphasized)
        }
    }

    @Test("Copy App Path writes plain file path to pasteboard and ignores non-file URLs")
    func pickerCopiesPlainAppFilePath() throws {
        let appURL = URL(fileURLWithPath: "/Applications/DeskFuse 测试.app")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        #expect(PermissionGuideAppPathCopyView.copyPath(appURL, to: pasteboard) == true)
        #expect(pasteboard.string(forType: .string) == appURL.path)

        let remoteURL = try #require(URL(string: "https://example.com/DeskFuse.app"))
        #expect(PermissionGuideAppPathCopyView.copyPath(remoteURL, to: pasteboard) == false)
        #expect(pasteboard.string(forType: .string) == appURL.path)
    }

    @Test("Picker floating panel header keeps identical height when System Settings focus changes")
    func pickerHeaderHeightStaysStableOnFocusChange() throws {
        _ = NSApplication.shared
        let macOS273 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let appURL = URL(fileURLWithPath: "/Applications/DeskFuse.app")

        for permission in DeskFusePermission.onboardingCore {
            let guide = try #require(permission.pickerGuide(operatingSystemVersion: macOS273))
            let controller = PermissionFlowGuideController(
                operatingSystemVersion: macOS273,
                appBundleURLResolver: { appURL }
            )
            controller.currentPermission = permission

            for width in [240.0, 340.0, 420.0, 470.0] {
                func measureHeight(frontmost: Bool) -> CGFloat {
                    controller.isSettingsFrontmost = frontmost
                    let header = PermissionGuidePanelView(controller: controller)
                        .guidingHeader(guide: guide)
                        .frame(width: width - (DFSpace.m * 2))
                    let hosting = NSHostingView(rootView: header)
                    hosting.layoutSubtreeIfNeeded()
                    return hosting.fittingSize.height
                }

                let focused = measureHeight(frontmost: true)
                let unfocused = measureHeight(frontmost: false)
                #expect(focused > 0)
                #expect(abs(unfocused - focused) < 0.5, "Header height shifted for \(permission) at \(width)pt")
            }
        }
    }

    @Test("Floating guide panel constrains wrapped height in macOS 27.3 picker mode and retargets launch frames")
    func floatingPanelMeasuresWrappedPickerHeightAndRetargetsLaunch() {
        _ = NSApplication.shared
        let macOS273 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let appURL = URL(fileURLWithPath: "/Applications/DeskFuse.app")
        let controller = PermissionFlowGuideController(
            operatingSystemVersion: macOS273,
            appBundleURLResolver: { appURL }
        )
        controller.currentPermission = .accessibility

        let panel = PermissionGuideFloatingPanel(controller: controller)
        defer { panel.close() }

        let narrowHeight = panel.measuredPanelHeight(for: 250)
        let wideHeight = panel.measuredPanelHeight(for: 520)
        #expect(narrowHeight > wideHeight, "Wrapped narrow picker panel should grow vertically rather than clip")

        let anchor = CGPoint(x: 120, y: 400)
        let initialSettings = CGRect(x: 100, y: 370, width: 700, height: 640)
        let movedSettings = CGRect(x: 100, y: 290, width: 700, height: 640)
        panel.prepareLaunch(from: anchor, to: initialSettings)
        panel.snap(to: movedSettings)
        #expect(panel.launchFrame(at: 1) == panel.targetFrame(for: movedSettings))
    }

    @Test("Floating guide panel renders cleanly in light and dark modes for both drag and picker flows", arguments: [NSAppearance.Name.aqua, .darkAqua])
    func floatingGuidePanelViewRendersInDragAndPickerModes(appearance: NSAppearance.Name) {
        _ = NSApplication.shared
        let appURL = URL(fileURLWithPath: "/Applications/DeskFuse.app")
        let versions = [
            OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0),
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
        ]

        for version in versions {
            for permission in DeskFusePermission.onboardingCore {
                let controller = PermissionFlowGuideController(
                    operatingSystemVersion: version,
                    appBundleURLResolver: { appURL }
                )
                controller.currentPermission = permission
                let hosting = NSHostingView(rootView: PermissionGuidePanelView(controller: controller).frame(width: 440))
                hosting.appearance = NSAppearance(named: appearance)
                hosting.layoutSubtreeIfNeeded()
                #expect(hosting.fittingSize.width >= 400)
                #expect(hosting.fittingSize.height >= 64)
            }
        }
    }

    // MARK: - Onboarding Policy

    @Test("Onboarding triggers on fresh install missing core permissions and skips when blocked or complete")
    func onboardingPolicyDecisions() {
        let missingCore = DeskFusePermissionSnapshot(
            accessibility: .notDetermined,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )
        let coreReadyOnly = DeskFusePermissionSnapshot(
            accessibility: .granted,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .granted
        )
        let missingScreenRecordingOnly = DeskFusePermissionSnapshot(
            accessibility: .granted,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )

        #expect(PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingScreenRecordingOnly,
            isHeadlessCheck: false,
            hasStartupError: false
        ))

        #expect(PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldSilentlyMarkCompleted(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            hasStartupError: false
        ))

        // Core permissions already granted -> mark completed silently without interrupting user.
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: coreReadyOnly,
            isHeadlessCheck: false,
            hasStartupError: false
        ))
        #expect(PermissionOnboardingPolicy.shouldSilentlyMarkCompleted(
            completed: false,
            snapshot: coreReadyOnly,
            isHeadlessCheck: false,
            hasStartupError: false
        ))

        // Completed, headless, or startup error -> never show.
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: true,
            snapshot: missingCore,
            isHeadlessCheck: false,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: true,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            hasStartupError: true
        ))
    }

    // MARK: - Coordinator Onboarding & In-Flow State Machine

    @Test("Coordinator presents onboarding modal when core permissions are missing and marks completed on dismiss")
    func coordinatorOnboardingFlowAndDismiss() {
        var current = DeskFusePermissionSnapshot(
            accessibility: .notDetermined,
            inputMonitoring: .notDetermined,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )
        var completedCount = 0
        let coordinator = PermissionCoordinator(
            snapshotProvider: { current },
            authorizeHandler: { _, _ in }
        )
        coordinator.isMainWindowVisible = { true }
        coordinator.onOnboardingCompleted = { completedCount += 1 }

        coordinator.evaluateOnboardingIfNeeded(
            completed: false,
            hasStartupError: false
        )
        #expect(coordinator.inWindowRequest?.isOnboarding == true)
        #expect(coordinator.standaloneRequest == nil)
        #expect(completedCount == 0)

        coordinator.dismissActivePrompt(markOnboardingCompleted: true)
        #expect(coordinator.activeRequest == nil)
        #expect(completedCount == 1)

        // Core permissions already granted -> silently mark completed without opening modal.
        current = DeskFusePermissionSnapshot(
            accessibility: .granted,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .granted
        )
        coordinator.evaluateOnboardingIfNeeded(
            completed: false,
            hasStartupError: false
        )
        #expect(coordinator.activeRequest == nil)
        #expect(completedCount == 2)
    }

    @Test("Coordinator runs contextual runtime prompt, fires completion once granted, and tracks relaunch hint")
    func coordinatorContextualFlowAndLiveGrant() {
        var current = DeskFusePermissionSnapshot(
            accessibility: .notDetermined,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )
        var authorizedPanes: [DeskFusePermission] = []
        let coordinator = PermissionCoordinator(
            snapshotProvider: { current },
            authorizeHandler: { permission, _ in
                authorizedPanes.append(permission)
            }
        )
        coordinator.isMainWindowVisible = { true }

        var alreadyGrantedCalled = false
        var grantedLaterCount = 0

        let immediate = coordinator.ensurePermissions(
            .inputController,
            onAlreadyGranted: { alreadyGrantedCalled = true },
            onGrantedLater: { grantedLaterCount += 1 }
        )
        #expect(immediate == false)
        #expect(alreadyGrantedCalled == false)
        #expect(grantedLaterCount == 0)
        #expect(coordinator.inWindowRequest?.context == .inputController)

        // Request missing accessibility permission -> records relaunch-sensitive attempt.
        coordinator.requestPermission(.accessibility, sourceFrameInScreen: nil)
        #expect(authorizedPanes == [.accessibility])
        #expect(coordinator.attemptedRelaunchSensitive.contains(.accessibility))

        // Flip permission to granted -> clears relaunch hint and invokes onGrantedLater exactly once.
        current = DeskFusePermissionSnapshot(
            accessibility: .granted,
            inputMonitoring: .granted,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )
        coordinator.refresh()
        #expect(!coordinator.attemptedRelaunchSensitive.contains(.accessibility))
        #expect(grantedLaterCount == 1)

        coordinator.refresh()
        #expect(grantedLaterCount == 1)

        // Subsequent check when already granted runs onAlreadyGranted immediately with no modal.
        coordinator.dismissActivePrompt(markOnboardingCompleted: false)
        let secondImmediate = coordinator.ensurePermissions(
            .inputController,
            onAlreadyGranted: { alreadyGrantedCalled = true },
            onGrantedLater: { grantedLaterCount += 1 }
        )
        #expect(secondImmediate == true)
        #expect(alreadyGrantedCalled == true)
        #expect(coordinator.activeRequest == nil)
        coordinator.teardown()
    }

    @Test("Headless mode suppresses runtime modal presentation")
    func headlessModeSuppressesModals() {
        let missing = DeskFusePermissionSnapshot(
            accessibility: .notDetermined,
            inputMonitoring: .notDetermined,
            location: .notDetermined,
            microphone: .notDetermined,
            screenRecording: .notDetermined
        )
        let coordinator = PermissionCoordinator(
            snapshotProvider: { missing },
            authorizeHandler: { _, _ in }
        )
        coordinator.isHeadlessMode = true
        coordinator.isMainWindowVisible = { true }

        let granted = coordinator.ensurePermissions(.mouseRemapping)
        #expect(granted == false)
        #expect(coordinator.activeRequest == nil)
        coordinator.teardown()
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func permissionPromptViewRendersCleanlyInLightAndDark(appearance: NSAppearance.Name) {
        _ = NSApplication.shared
        let missing = DeskFusePermissionSnapshot(
            accessibility: .notDetermined,
            inputMonitoring: .grantedPendingRelaunch,
            location: .notDetermined,
            microphone: .denied,
            screenRecording: .notDetermined
        )
        let versions = [
            OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0),
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
        ]
        for version in versions {
            let guideController = PermissionFlowGuideController(
                operatingSystemVersion: version,
                appBundleURLResolver: { URL(fileURLWithPath: "/Applications/DeskFuse.app") }
            )
            let coordinator = PermissionCoordinator(
                snapshotProvider: { missing },
                guideController: guideController,
                authorizeHandler: { _, _ in }
            )
            coordinator.canRelaunchApp = { true }
            let request = PermissionPromptRequest(kind: .onboarding(manual: false))
            let hosting = NSHostingView(rootView: PermissionPromptView(coordinator: coordinator, request: request))
            hosting.appearance = NSAppearance(named: appearance)
            hosting.frame = NSRect(x: 0, y: 0, width: 560, height: 564)
            hosting.layoutSubtreeIfNeeded()
            #expect(hosting.fittingSize.width >= 500)
            #expect(hosting.fittingSize.height >= 450)
            coordinator.teardown()
        }
    }
}
