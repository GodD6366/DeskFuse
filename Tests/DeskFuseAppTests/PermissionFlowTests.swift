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

    @Test("Floating drag guide applies only to drag-capable privacy panes")
    func floatingGuideCapabilitiesMatchSystemSettings() {
        #expect(DeskFusePermission.accessibility.supportsFloatingGuide == true)
        #expect(DeskFusePermission.inputMonitoring.supportsFloatingGuide == true)
        #expect(DeskFusePermission.screenRecording.supportsFloatingGuide == true)
        #expect(DeskFusePermission.location.supportsFloatingGuide == false)
        #expect(DeskFusePermission.microphone.supportsFloatingGuide == false)

        let macOS15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
        let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS15) == "辅助功能")
        #expect(DeskFusePermission.accessibility.settingsDisplayTitle(operatingSystemVersion: macOS27) == "设备控制与数据访问")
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
            migrationBlocking: false,
            hasStartupError: false
        ))

        #expect(PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            migrationBlocking: false,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldSilentlyMarkCompleted(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            migrationBlocking: false,
            hasStartupError: false
        ))

        // Core permissions already granted -> mark completed silently without interrupting user.
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: coreReadyOnly,
            isHeadlessCheck: false,
            migrationBlocking: false,
            hasStartupError: false
        ))
        #expect(PermissionOnboardingPolicy.shouldSilentlyMarkCompleted(
            completed: false,
            snapshot: coreReadyOnly,
            isHeadlessCheck: false,
            migrationBlocking: false,
            hasStartupError: false
        ))

        // Completed, headless, migration-blocked, or startup error -> never show.
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: true,
            snapshot: missingCore,
            isHeadlessCheck: false,
            migrationBlocking: false,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: true,
            migrationBlocking: false,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            migrationBlocking: true,
            hasStartupError: false
        ))
        #expect(!PermissionOnboardingPolicy.shouldPresentOnboarding(
            completed: false,
            snapshot: missingCore,
            isHeadlessCheck: false,
            migrationBlocking: false,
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
            migrationBlocking: false,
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
            migrationBlocking: false,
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
        let coordinator = PermissionCoordinator(
            snapshotProvider: { missing },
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
