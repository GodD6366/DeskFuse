import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseApp

struct RemoteViewAppTests {
    @Test func sidebarPagesIncludeUnifiedRemoteControlAndMigrateLegacyKeys() {
        #expect(NativePage.primary == [.clipboard, .input, .remoteControl, .files])
        #expect(NativePage.extended == [.mouse, .microphone, .workflows, .ai])
        #expect(NativePage.remoteControl.title == "远程控制")
        #expect(NativePage.remoteControl.needsDevices)
        #expect(NativePage.fromStoredRawValue("remoteDesktop") == .remoteControl)
        #expect(NativePage.fromStoredRawValue("remoteApplications") == .remoteControl)
        #expect(NativePage.fromStoredRawValue("remoteControl") == .remoteControl)
        #expect(NativePage.mouse.title == "鼠标")
        #expect(!NativePage.mouse.isBeta)
        #expect(!NativeFeature.mouse.isBeta)
        #expect(NativeFeature.mouse.title == "鼠标")
    }

    @Test func remoteAppKeyNormalizesBundleIdentifierAndQualityPresetsAreOrdered() {
        let appA = RemoteAppInfo(
            id: UUID(),
            name: "WeChat",
            bundleIdentifier: "com.Tencent.xinWeChat",
            processID: 100,
            category: "public.app-category.social-networking",
            windowCount: 1,
            iconPNG: nil
        )
        let appB = RemoteAppInfo(
            id: UUID(),
            name: "微信",
            bundleIdentifier: "com.tencent.xinwechat",
            processID: 100,
            category: nil,
            windowCount: 2,
            iconPNG: nil
        )
        #expect(appA.appKey == appB.appKey)
        #expect(RemoteQualityPreset.ultra.maxLongEdge > RemoteQualityPreset.balanced.maxLongEdge)
        #expect(RemoteQualityPreset.balanced.maxLongEdge > RemoteQualityPreset.smooth.maxLongEdge)
        #expect(RemoteQualityPreset.ultra.targetFPS == 60)
        #expect(RemoteQualityPreset.smooth.targetFPS == 30)
    }
}
