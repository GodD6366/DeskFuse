import AppKit
import DeskFuseCore
import Foundation
import SwiftUI
import Testing
@testable import DeskFuseApp

struct RemoteDisplayStagePlannerTests {
    private func item(
        _ id: String,
        _ width: Double,
        _ height: Double,
        x: Double = 0,
        y: Double = 0,
        groupID: String = ""
    ) -> RemoteDisplayStageItem {
        RemoteDisplayStageItem(id: id, groupID: groupID, width: width, height: height, originX: x, originY: y)
    }

    private func rect(_ frame: RemoteDisplayStageFrame) -> CGRect {
        CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
    }

    @Test
    func emptyInputHasNoFrames() {
        #expect(RemoteDisplayStagePlanner.frames(for: [], in: CGSize(width: 564, height: 604)).isEmpty)
    }

    @Test
    func singleDisplayKeepsAspectRatioAndFitsTheCanvas() {
        let canvas = CGSize(width: 564, height: 604)
        let frames = RemoteDisplayStagePlanner.frames(for: [item("main", 1920, 1080)], in: canvas)
        #expect(frames.count == 1)
        let frame = frames[0]
        #expect(abs(frame.width / frame.height - 1920.0 / 1080.0) < 0.01)
        #expect(frame.height <= RemoteDisplayStagePlanner.maxScreenHeight)
        #expect(frame.x >= 0 && frame.y >= 0)
        #expect(frame.maxX <= canvas.width)
        #expect(frame.maxY <= canvas.height - RemoteDisplayStagePlanner.captionHeight)
    }

    @Test
    func arrangementIsPreservedForSideBySideStackedAndMixedDisplays() {
        let canvas = CGSize(width: 564, height: 604)
        let usableHeight = canvas.height - RemoteDisplayStagePlanner.captionHeight

        let sideBySide = RemoteDisplayStagePlanner.frames(
            for: [item("a", 1920, 1080), item("b", 1920, 1080, x: 1920)],
            in: canvas
        )
        #expect(sideBySide[1].x >= sideBySide[0].maxX)
        #expect(sideBySide[1].y == sideBySide[0].y)

        let stacked = RemoteDisplayStagePlanner.frames(
            for: [item("a", 1920, 1080), item("b", 1920, 1080, y: 1080)],
            in: canvas
        )
        #expect(stacked[1].y >= stacked[0].maxY + RemoteDisplayStagePlanner.captionHeight)
        #expect(stacked[1].x == stacked[0].x)

        // L 形排布：三台屏幕保持比例、互不重叠，且都落在画布内。
        let mixed = RemoteDisplayStagePlanner.frames(
            for: [
                item("a", 1920, 1080),
                item("b", 1920, 1080, x: 1920),
                item("c", 1080, 1920, y: 1080),
            ],
            in: canvas
        )
        #expect(mixed.count == 3)
        for frame in mixed {
            #expect(frame.x >= 0 && frame.y >= 0)
            #expect(frame.maxX <= canvas.width)
            #expect(frame.maxY <= usableHeight)
            let ratio = frame.id == "c" ? 1080.0 / 1920.0 : 1920.0 / 1080.0
            #expect(abs(frame.width / frame.height - ratio) < 0.01)
        }
        for i in mixed.indices {
            for j in mixed.indices where j > i {
                #expect(!rect(mixed[i]).intersects(rect(mixed[j])))
            }
        }
    }

    @Test
    func differentPeersWithSameOriginNeverOverlap() {
        let canvas = CGSize(width: 620, height: 240)
        let frames = RemoteDisplayStagePlanner.frames(
            for: [
                item("mbp:1", 1512, 982, x: 0, y: 0, groupID: "peer-mbp"),
                item("mini:1", 1920, 1080, x: 0, y: 0, groupID: "peer-mini"),
            ],
            in: canvas
        )
        #expect(frames.count == 2)
        #expect(!rect(frames[0]).intersects(rect(frames[1])))
        #expect(frames[1].x >= frames[0].maxX)
        #expect(abs(frames[0].width / frames[0].height - 1512.0 / 982.0) < 0.02)
        #expect(abs(frames[1].width / frames[1].height - 1920.0 / 1080.0) < 0.02)
        for frame in frames {
            #expect(frame.x >= 0 && frame.y >= 0)
            #expect(frame.maxX <= canvas.width)
            #expect(frame.maxY <= canvas.height - RemoteDisplayStagePlanner.captionHeight)
        }
    }

    @Test
    func mirroredDisplaysInSamePeerNeverOverlap() {
        let canvas = CGSize(width: 620, height: 240)
        let frames = RemoteDisplayStagePlanner.frames(
            for: [
                item("display:1", 1920, 1080, x: 0, y: 0, groupID: "peer-mini"),
                item("display:2", 1920, 1080, x: 0, y: 0, groupID: "peer-mini"),
            ],
            in: canvas
        )
        #expect(frames.count == 2)
        #expect(!rect(frames[0]).intersects(rect(frames[1])))
        #expect(frames[1].x >= frames[0].maxX)
        #expect(frames[1].y == frames[0].y)
    }

    @Test
    func tinyCanvasStillProducesVisibleFrames() {
        let frames = RemoteDisplayStagePlanner.frames(
            for: [item("a", 1920, 1080), item("b", 1920, 1080, x: 1920)],
            in: CGSize(width: 40, height: 40)
        )
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.width >= 1 && $0.height >= 1 })
    }

    // MARK: - 视觉验收（设置 DESKFUSE_RENDER_REMOTE_QA 才会渲染）

    @Test
    @MainActor
    func optionalVisualSnapshotHarness() throws {
        guard let outputDir = ProcessInfo.processInfo.environment["DESKFUSE_RENDER_REMOTE_QA"],
              !outputDir.isEmpty else {
            return
        }
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        func snapshot<V: View>(
            _ view: V,
            size: NSSize,
            appearance: NSAppearance.Name,
            filename: String
        ) throws {
            let root = AnyView(
                view
                    .frame(width: size.width, height: size.height)
                    .background(
                        appearance == .darkAqua
                            ? Color(red: 0.11, green: 0.12, blue: 0.15)
                            : Color(red: 0.945, green: 0.955, blue: 0.972)
                    )
            )
            var hostRef: NSHostingView<AnyView>? = NSHostingView(rootView: root)
            guard let host = hostRef else { return }
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            try png.write(to: dirURL.appendingPathComponent(filename))
            window.contentView = nil
            window.close()
            // 等 .task 收完再释放宿主视图，否则主队列的自动释放池会踩到已释放的对象。
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            hostRef = nil
        }

        // 屏幕预览：一张渐变图，模拟对端传回的 JPEG。
        let previewImage = NSImage(size: NSSize(width: 640, height: 360))
        previewImage.lockFocus()
        NSGradient(colors: [.systemBlue, .systemPurple, .systemOrange])?.draw(in: NSRect(x: 0, y: 0, width: 640, height: 360), angle: 35)
        previewImage.unlockFocus()
        let previewJPEG = previewImage.tiffRepresentation
            .flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .jpeg, properties: [:])

        let main = RemoteDisplayInfo(
            displayID: 1, name: "主显示器", width: 1920, height: 1080,
            pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1, refreshHz: 60,
            isMain: true, isVirtual: false, originX: 0, originY: 0, previewJPEG: previewJPEG
        )
        let virtual = RemoteDisplayInfo(
            displayID: 2, name: "虚拟显示器", width: 1920, height: 1080,
            pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1, refreshHz: 60,
            isMain: false, isVirtual: true, originX: 1920, originY: 0, previewJPEG: nil
        )

        struct StageCase<Controls: View>: View {
            let entries: [RemoteDisplayStageEntry]
            let initialSelection: String?
            @ViewBuilder let controls: () -> Controls
            @State private var selection: String?

            init(
                entries: [RemoteDisplayStageEntry],
                initialSelection: String?,
                @ViewBuilder controls: @escaping () -> Controls
            ) {
                self.entries = entries
                self.initialSelection = initialSelection
                self.controls = controls
                _selection = State(initialValue: initialSelection)
            }

            var body: some View {
                DFGlassCanvasWell {
                    RemoteDisplaysStage(
                        entries: entries,
                        selection: $selection,
                        openWindow: { _ in },
                        openFullScreen: { _ in },
                        statusPrimary: { _ in },
                        statusSecondary: { _ in },
                        controls: controls
                    )
                }
            }
        }

        let controls = HStack(spacing: 8) {
            Text("1 台显示器 · 1 台电脑在线")
                .font(DFType.caption)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(DFPalette.glassStageTrackFill(.light), in: Capsule())
            Circle()
                .fill(DFPalette.glassStageTrackFill(.light))
                .frame(width: 30, height: 30)
            Text("新建虚拟显示器")
                .font(DFType.detail.weight(.medium))
                .padding(.horizontal, 13)
                .frame(height: 30)
                .background(DFPalette.glassSecondaryButtonFill(.light), in: Capsule())
        }

        let one = StageCase(
            entries: [.init(id: "display:1", peerName: "godd的 Mac mini", kind: .display(main, isOpen: false))],
            initialSelection: "display:1",
            controls: { controls }
        )
        let two = StageCase(
            entries: [
                .init(id: "display:1", peerName: "godd的 Mac mini", kind: .display(main, isOpen: true)),
                .init(id: "display:2", peerName: "godd的 Mac mini", kind: .display(virtual, isOpen: false)),
            ],
            initialSelection: "display:1",
            controls: { controls }
        )
        let status = StageCase(
            entries: [
                .init(id: "headless:1", peerName: "godd的 Mac mini", kind: .headless(virtualDesktopOpen: false)),
                .init(id: "error:2", peerName: "godd的 MBP 14", kind: .error("对端拒绝了屏幕录制权限，请在对方「系统设置 › 隐私与安全性 › 屏幕与系统音频录制」中允许 DeskFuse。")),
            ],
            initialSelection: nil,
            controls: { controls }
        )
        let desktopSize = NSSize(width: 912, height: 700)
        try snapshot(one, size: desktopSize, appearance: .aqua, filename: "remote-desktop-1-light.png")
        try snapshot(two, size: desktopSize, appearance: .aqua, filename: "remote-desktop-2-light.png")
        try snapshot(two, size: NSSize(width: 732, height: 560), appearance: .aqua, filename: "remote-desktop-2-min.png")
        try snapshot(status, size: desktopSize, appearance: .aqua, filename: "remote-desktop-status-light.png")
        try snapshot(two, size: desktopSize, appearance: .darkAqua, filename: "remote-desktop-2-dark.png")

        // 远程应用：用本机真实应用图标模拟对端列表。
        func app(_ name: String, _ path: String, running: Bool, category: String) -> RemoteAppInfo {
            // 直接把图标画进位图再导出 PNG；NSWorkspace 图标的 tiffRepresentation 在测试进程里会过度释放。
            let icon = NSWorkspace.shared.icon(forFile: path)
            var png: Data?
            if let cgImage = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
            }
            return RemoteAppInfo(
                id: UUID(), name: name, bundleIdentifier: "local.\(name)", processID: running ? 42 : nil,
                category: category, windowCount: running ? 1 : 0, iconPNG: png
            )
        }
        let runningApps = [
            app("访达", "/System/Library/CoreServices/Finder.app", running: true, category: "utilities"),
            app("屏幕共享", "/System/Applications/Utilities/Screen Sharing.app", running: true, category: "utilities"),
            app("Google Chrome", "/Applications/Google Chrome.app", running: true, category: "developer"),
            app("计算器", "/System/Applications/Calculator.app", running: true, category: "utilities"),
        ]
        let installedApps = [
            ("1Password", "/Applications/1Password.app", "productivity"),
            ("安装器", "/System/Library/CoreServices/Installer.app", "utilities"),
            ("备忘录", "/System/Applications/Notes.app", "productivity"),
            ("便笺", "/System/Applications/Stickies.app", "productivity"),
            ("播客", "/System/Applications/Podcasts.app", "entertainment"),
            ("查找", "/System/Applications/FindMy.app", "utilities"),
            ("词典", "/System/Applications/Dictionary.app", "reference"),
            ("磁盘工具", "/System/Applications/Utilities/Disk Utility.app", "utilities"),
            ("打印中心", "/System/Applications/Utilities/Print Center.app", "utilities"),
            ("地图", "/System/Applications/Maps.app", "reference"),
            ("电话", "/System/Applications/Phone.app", "social"),
            ("调度中心", "/System/Applications/Mission Control.app", "utilities"),
            ("放大器", "/System/Applications/Utilities/Magnifier.app", "utilities"),
            ("股市", "/System/Applications/Stocks.app", "finance"),
            ("国际象棋", "/System/Applications/Chess.app", "games"),
            ("活动监视器", "/System/Applications/Utilities/Activity Monitor.app", "utilities"),
            ("脚本编辑器", "/System/Applications/Utilities/Script Editor.app", "developer"),
            ("控制台", "/System/Applications/Utilities/Console.app", "developer"),
            ("快捷指令", "/System/Applications/Shortcuts.app", "productivity"),
            ("蓝牙文件交换", "/System/Applications/Utilities/Bluetooth File Exchange.app", "utilities"),
            ("联系人", "/System/Applications/Contacts.app", "productivity"),
            ("密码", "/System/Applications/Passwords.app", "utilities"),
            ("天气", "/System/Applications/Weather.app", "reference"),
            ("迁移助理", "/System/Applications/Utilities/Migration Assistant.app", "utilities"),
            ("日历", "/System/Applications/Calendar.app", "productivity"),
            ("提醒事项", "/System/Applications/Reminders.app", "productivity"),
            ("照片", "/System/Applications/Photos.app", "photography"),
            ("邮件", "/System/Applications/Mail.app", "productivity"),
            ("信息", "/System/Applications/Messages.app", "social"),
            ("音乐", "/System/Applications/Music.app", "entertainment"),
            ("终端", "/System/Applications/Utilities/Terminal.app", "developer"),
            ("预览", "/System/Applications/Preview.app", "productivity"),
        ].map { app($0.0, $0.1, running: false, category: $0.2) }

        struct CatalogCase: View {
            let running: [RemoteAppInfo]
            let installed: [RemoteAppInfo]
            let initialCategory: RemoteAppCategoryFilter
            let initialQuery: String
            @State private var query: String
            @State private var category: RemoteAppCategoryFilter

            init(
                running: [RemoteAppInfo],
                installed: [RemoteAppInfo],
                initialCategory: RemoteAppCategoryFilter = .all,
                initialQuery: String = ""
            ) {
                self.running = running
                self.installed = installed
                self.initialCategory = initialCategory
                self.initialQuery = initialQuery
                _query = State(initialValue: initialQuery)
                _category = State(initialValue: initialCategory)
            }

            private var visible: [RemoteAppInfo] {
                (running + installed).filter { app in
                    if category == .running, !app.isRunning { return false }
                    if category != .all, category != .running, RemoteAppCategoryFilter.category(for: app) != category { return false }
                    return initialQuery.isEmpty || app.name.localizedCaseInsensitiveContains(initialQuery)
                }
            }

            private var counts: [RemoteAppCategoryFilter: Int] {
                var counts: [RemoteAppCategoryFilter: Int] = [.all: running.count + installed.count]
                for app in running + installed {
                    if app.isRunning { counts[.running, default: 0] += 1 }
                    counts[RemoteAppCategoryFilter.category(for: app), default: 0] += 1
                }
                return counts
            }

            var body: some View {
                DFGlassCanvasWell {
                    RemoteApplicationsCatalog(
                        peerName: "godd的 Mac mini",
                        running: visible.filter(\.isRunning),
                        installed: visible.filter { !$0.isRunning },
                        totalCount: running.count + installed.count,
                        isLoading: false,
                        query: $query,
                        category: $category,
                        counts: counts,
                        refresh: {},
                        isOpen: { $0.name == "Google Chrome" },
                        open: { _ in }
                    )
                }
            }
        }

        struct UnifiedCase: View {
            let entries: [RemoteDisplayStageEntry]
            let running: [RemoteAppInfo]
            let installed: [RemoteAppInfo]
            @State private var selectedDisplayID: String?
            @State private var query = ""
            @State private var category: RemoteAppCategoryFilter = .all

            init(
                entries: [RemoteDisplayStageEntry],
                initialDisplayID: String?,
                running: [RemoteAppInfo],
                installed: [RemoteAppInfo]
            ) {
                self.entries = entries
                self.running = running
                self.installed = installed
                _selectedDisplayID = State(initialValue: initialDisplayID)
            }

            private var counts: [RemoteAppCategoryFilter: Int] {
                var counts: [RemoteAppCategoryFilter: Int] = [.all: running.count + installed.count]
                for app in running + installed {
                    if app.isRunning { counts[.running, default: 0] += 1 }
                    counts[RemoteAppCategoryFilter.category(for: app), default: 0] += 1
                }
                return counts
            }

            var body: some View {
                RemoteUnifiedWorkspace(
                    peerName: "godd 的 Mac mini",
                    displayEntries: entries,
                    selectedDisplayID: $selectedDisplayID,
                    virtualDesktopOpen: false,
                    openDisplayWindow: { _ in },
                    openDisplayFullScreen: { _ in },
                    openVirtualDesktop: {},
                    refreshDisplays: {},
                    runningApps: running,
                    installedApps: installed,
                    totalAppCount: running.count + installed.count,
                    runningAppCount: running.count,
                    loadingApps: false,
                    appsNotice: nil,
                    query: $query,
                    category: $category,
                    categoryCounts: counts,
                    refreshApps: {},
                    isAppOpen: { $0.name == "Google Chrome" },
                    openApp: { _ in }
                )
                .padding(DFMetrics.pageInset)
            }
        }

        let unifiedSingle = UnifiedCase(
            entries: [.init(id: "display:1", groupID: "mini", peerName: "godd 的 Mac mini", kind: .display(main, isOpen: false))],
            initialDisplayID: "display:1",
            running: runningApps,
            installed: installedApps
        )
        let unifiedDual = UnifiedCase(
            entries: [
                .init(id: "display:1", groupID: "mini", peerName: "godd 的 Mac mini", kind: .display(main, isOpen: true)),
                .init(id: "display:2", groupID: "mini", peerName: "godd 的 Mac mini", kind: .display(virtual, isOpen: false)),
            ],
            initialDisplayID: "display:1",
            running: runningApps,
            installed: installedApps
        )
        let unifiedHeadless = UnifiedCase(
            entries: [.init(id: "headless:1", groupID: "mini", peerName: "godd 的 Mac mini", kind: .headless(virtualDesktopOpen: false))],
            initialDisplayID: nil,
            running: runningApps,
            installed: installedApps
        )

        let unifiedDefaultSize = NSSize(width: 960, height: 740)
        let unifiedMinSize = NSSize(width: 780, height: 590)
        try snapshot(unifiedSingle, size: unifiedDefaultSize, appearance: .aqua, filename: "remote-unified-1-light.png")
        try snapshot(unifiedDual, size: unifiedDefaultSize, appearance: .aqua, filename: "remote-unified-2-light.png")
        try snapshot(unifiedDual, size: unifiedDefaultSize, appearance: .darkAqua, filename: "remote-unified-2-dark.png")
        try snapshot(unifiedDual, size: unifiedMinSize, appearance: .aqua, filename: "remote-unified-2-min.png")
        try snapshot(unifiedHeadless, size: unifiedDefaultSize, appearance: .aqua, filename: "remote-unified-headless-light.png")
    }
}
