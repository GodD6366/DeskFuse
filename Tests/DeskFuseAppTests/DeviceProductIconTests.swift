import Foundation
import Testing
@testable import DeskFuseApp

struct DeviceProductIconTests {
    @Test
    func resolvesM4MacMiniToRedesigned2024Icon() {
        let byName = DeviceProductIconResolver.iconURL(for: "godd的Mac Mini (M4)")
        #expect(byName?.lastPathComponent == "com.apple.macmini-2024.icns")

        let byM4Model = DeviceProductIconResolver.iconURL(for: "Mac mini", modelIdentifier: "Mac16,10")
        #expect(byM4Model?.lastPathComponent == "com.apple.macmini-2024.icns")

        let byM4ProModel = DeviceProductIconResolver.iconURL(for: "Mac mini", modelIdentifier: "Mac16,11")
        #expect(byM4ProModel?.lastPathComponent == "com.apple.macmini-2024.icns")
    }

    @Test
    func keepsPreM4MacMiniOnLegacyFlatIcon() {
        let m2Name = DeviceProductIconResolver.iconURL(for: "客厅 Mac mini (M2)")
        #expect(m2Name?.lastPathComponent == "com.apple.macmini-2020.icns")

        let m1Model = DeviceProductIconResolver.iconURL(for: "Mac mini", modelIdentifier: "Macmini9,1")
        #expect(m1Model?.lastPathComponent == "com.apple.macmini-2020.icns")

        let m2Model = DeviceProductIconResolver.iconURL(for: "Mac mini", modelIdentifier: "Mac14,3")
        #expect(m2Model?.lastPathComponent == "com.apple.macmini-2020.icns")
    }

    @Test
    func resolvesWindowsPCNameToBundledIcon() {
        let pc = DeviceProductIconResolver.iconURL(for: "PC")
        #expect(pc?.lastPathComponent == "windows-pc.png")

        let desktop = DeviceProductIconResolver.iconURL(for: "DESKTOP-STUDIO01")
        #expect(desktop?.lastPathComponent == "windows-pc.png")

        let win = DeviceProductIconResolver.iconURL(for: "Windows PC")
        #expect(win?.lastPathComponent == "windows-pc.png")
    }
}
