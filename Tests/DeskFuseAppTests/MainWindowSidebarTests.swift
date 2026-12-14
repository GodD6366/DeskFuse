import AppKit
import DeskFuseCore
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct MainWindowSidebarTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func expandedSettingsCardShadowFadesBeforeDisclosureClipsIt(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SettingsDisclosure("功能管理", initiallyExpanded: true) {
            DFSection { Color.clear.frame(height: 80) }
        }.frame(width: 400))
        host.appearance = NSAppearance(named: appearance)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        // Sample the shadow on a transparent background, away from text and the divider.
        let y = bitmap.pixelsHigh * 2 / 3
        let across = try (0..<bitmap.pixelsWide).map { x in
            try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
        }
        let down = try (0..<bitmap.pixelsHigh).map { y in
            try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)).alphaComponent
        }
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        for samples in [across, Array(across.reversed()), down] {
            let edge = try #require(samples.firstIndex { $0 > 0.5 })
            let near = edge - Int(2 * scale)
            let far = edge - Int(12 * scale)
            try #require(far >= 0)
            #expect(samples[near] > samples[far])
            // A rectangular clip replaces the fade with a hard edge (zero outside, or a
            // full-strength line inside). Dark mode draws a 24 pt shadow at 0.34 opacity,
            // so 12 pt out still holds ~3/255 alpha; compare against the near sample
            // and allow that quantization instead of demanding exact transparency.
            #expect(samples[far] < samples[near] * 0.35)
            #expect(samples[far] <= 0.02)
        }
    }

    @Test func settingsSummariesFollowTheActualPreferences() {
        var prefs = NativePreferences()
        #expect(SettingsPageView.featureSummary(prefs) == "已开启 7 / 7")
        #expect(SettingsPageView.historySummary(prefs) == "自动识别图片文字 · 时间不限 · 容量不限")
        prefs.setFeature(.files, enabled: false)
        prefs.setFeature(.mouse, enabled: false)
        prefs.automaticImageOCR = false
        prefs.historyRetentionDays = 14
        prefs.historyUnlimitedCapacity = false
        prefs.historyPayloadBytes = 1_610_612_736
        #expect(SettingsPageView.featureSummary(prefs) == "已开启 5 / 7")
        #expect(SettingsPageView.historySummary(prefs) == "不自动识别图片文字 · 最近 14 天 · 1.5 GB")
        prefs.setFeature(.clipboard, enabled: false)
        #expect(SettingsPageView.historySummary(prefs) == "剪贴板已关闭")
    }

    @Test func disabledFeatureOpensGeneralOnlyForTheRequestedVisit() {
        let key = "df.native.lastPage"
        let previousPage = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(previousPage, forKey: key) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                 board: board, ephemeral: true)
        let state = MainWindowState(runtime: runtime)
        state.page = .settings
        state.settingsCategory = .about
        state.page = .workflows
        state.openFeatureSettings(.workflows)
        #expect(state.page == .settings)
        #expect(state.settingsCategory == .general)
        #expect(state.settingsFeatureTarget == .workflows)
        state.goBack()
        #expect(state.page == .workflows)
        #expect(state.settingsFeatureTarget == nil)
        state.page = .mouse
        state.openFeatureSettings(.mouse)
        #expect(state.settingsFeatureTarget == .mouse)
        state.settingsCategory = .permissions
        #expect(state.settingsFeatureTarget == nil)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func sidebarHeaderReceivesClicksAboveTheScrollView(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                 board: board, ephemeral: true)
        let controller = MainWindowController(runtime: runtime)
        let window = try #require(controller.window)
        defer { window.close() }
        window.appearance = NSAppearance(named: appearance)
        try #require(controller.state.sidebarVisible)
        let windowFrameView = try #require(window.contentView?.superview)
        windowFrameView.layoutSubtreeIfNeeded()
        windowFrameView.displayIfNeeded()

        let buttonSize = DFMetrics.compactControlHeight
        let toggleX = DFMetrics.sidebarWidth - (DFSpace.s + 2) - buttonSize / 2
        let healthX = toggleX - buttonSize - DFSpace.xs
        for (label, centerX) in [("运行状态", healthX), ("隐藏侧栏", toggleX)] {
            for (offsetX, offsetY): (CGFloat, CGFloat) in [(0, 0), (-10, 0), (10, 0), (0, -10), (0, 10)] {
                let point = NSPoint(x: centerX + offsetX, y: window.frame.height - 15 + offsetY)
                let hitsShell = windowFrameView.hitTest(point) is NSHostingView<MainShellView>
                #expect(hitsShell, "\(label) at offset (\(offsetX), \(offsetY)) must hit the main shell, not the scroll view or title bar")
            }
        }
    }
}
