import AppKit
@testable import DeskFuseApp
import DeskFuseAppSupport
import Testing

@MainActor
struct KeepAwakeMenuTests {
    @Test func statusMenuAndSettingsShareExactlyThreeChoices() {
        let delegate = ApplicationDelegate()
        let menu = delegate.makeKeepAwakeMenu()
        let expected: [NativeKeepAwake.Mode] = [.off, .duringInput, .manual(.untilOff)]
        #expect(menu.items.map(\.title) == ["关闭", "控制时", "永久开启"])
        #expect(menu.items.map(\.title) == KeepAwakeMenu.options.map(\.title))
        #expect(menu.items.compactMap { $0.representedObject as? NativeKeepAwake.Mode } == expected)
        #expect(KeepAwakeMenu.options.map(\.value) == expected)
        for item in menu.items {
            #expect(item.target === delegate)
            #expect(item.action != nil)
            #expect(!delegate.validateMenuItem(item))
        }
        #expect(menu.items.map(\.state) == [.on, .off, .off])
    }
}
