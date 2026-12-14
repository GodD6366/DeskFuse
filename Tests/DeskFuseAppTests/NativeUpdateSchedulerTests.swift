import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseApp

@MainActor
@Suite("NativeUpdateModel periodic 12h checks, wake catch-up, and sidebar update card state")
struct NativeUpdateSchedulerTests {
    private actor StubReleaseFeed {
        struct ReleaseFixture: Sendable {
            let version: String
            let buildNumber: UInt64
            let releaseID: String
            let body: String
            let publishedAt: String
        }

        private var fixture: ReleaseFixture?
        private var shouldFail = false
        private(set) var feedRequestCount = 0

        init(fixture: ReleaseFixture?) {
            self.fixture = fixture
        }

        func setFixture(_ next: ReleaseFixture?) {
            fixture = next
        }

        func setShouldFail(_ fail: Bool) {
            shouldFail = fail
        }

        func fetch(_ url: URL) throws -> Data {
            if url.host == "api.github.com" {
                feedRequestCount += 1
            }
            if shouldFail {
                throw NativeUpdateError.message("network offline")
            }
            guard let fixture else {
                return Data("[]".utf8)
            }
            let arch = UpdateArchitecture.current
            let zipName = arch.releaseZipFileName(version: fixture.version)
            let zipHash = String(repeating: "a", count: 64)
            let releaseJSON = Data("""
            {"version":"\(fixture.version)","build_number":\(fixture.buildNumber),"release_id":"\(fixture.releaseID)"}
            """.utf8)
            let buildInfoJSON = Data("""
            {
              "release":{"version":"\(fixture.version)","build_number":\(fixture.buildNumber),"release_id":"\(fixture.releaseID)"},
              "targets":[{"asset":"\(zipName)","target":"\(arch.buildInfoTarget)","sha256":"\(zipHash)","signing":"developer-id","notarized":true}]
            }
            """.utf8)
            let sumsText = """
            \(zipHash)  \(zipName)
            \(NativeUpdateInstaller.sha256Hex(of: releaseJSON))  release.json
            \(NativeUpdateInstaller.sha256Hex(of: buildInfoJSON))  build-info.json
            """

            if url.host == "api.github.com" || url.path == "/api/releases.json" {
                let payload: [[String: Any]] = [[
                    "tag_name": "v\(fixture.version)",
                    "name": "DeskFuse v\(fixture.version)",
                    "body": fixture.body,
                    "published_at": fixture.publishedAt,
                    "draft": false,
                    "html_url": "https://github.com/GodD6366/DeskFuse/releases/tag/v\(fixture.version)",
                    "assets": [
                        ["name": "SHA256SUMS", "state": "uploaded", "size": 200],
                        ["name": "release.json", "state": "uploaded", "size": releaseJSON.count],
                        ["name": "build-info.json", "state": "uploaded", "size": buildInfoJSON.count],
                        [
                            "name": zipName,
                            "state": "uploaded",
                            "size": 16_384,
                            "browser_download_url": "https://github.com/GodD6366/DeskFuse/releases/download/v\(fixture.version)/\(zipName)",
                        ],
                    ],
                ]]
                return try JSONSerialization.data(withJSONObject: payload)
            }

            switch url.lastPathComponent {
            case "SHA256SUMS": return Data(sumsText.utf8)
            case "release.json": return releaseJSON
            case "build-info.json": return buildInfoJSON
            default:
                throw NativeUpdateError.message("unexpected asset \(url.lastPathComponent)")
            }
        }
    }

    private static func makeMockGitHubBundle(version: String, buildNumber: UInt64) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-update-model-\(UUID().uuidString.lowercased())", isDirectory: true)
        let bundle = root.appendingPathComponent("DeskFuse.app", isDirectory: true)
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let release = ReleaseVersion(version: version, buildNumber: buildNumber, releaseID: UUID().uuidString.lowercased())
        try JSONEncoder().encode(release).write(to: resources.appendingPathComponent("release.json"))
        try Data("github\n".utf8).write(to: resources.appendingPathComponent("update-channel"))
        return bundle
    }

    private static func makeRuntime() -> (runtime: AppRuntime, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-update-rt-\(UUID().uuidString.lowercased())", isDirectory: true)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: dir, board: board, ephemeral: true)
        return (runtime, {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: dir)
        })
    }

    @Test func defaultAutomaticCheckIntervalIsTwelveHours() {
        #expect(NativeUpdateModel.defaultAutomaticCheckInterval == 12 * 60 * 60)
    }

    @Test func periodicChecksRunRepeatedlyAndStopCleanly() async throws {
        let bundle = try Self.makeMockGitHubBundle(version: "0.12.0", buildNumber: 561)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        let (runtime, cleanupRuntime) = Self.makeRuntime()
        defer { cleanupRuntime() }

        let defaultsSuite = "com.deskfuse.test.updates.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let feed = StubReleaseFeed(fixture: .init(
            version: "0.13.0",
            buildNumber: 570,
            releaseID: UUID().uuidString.lowercased(),
            body: "macOS 14+ · Apple Silicon\n\nThe app zip is not a LAN-signed manifest.\n\n— 2026-12-07 · 定时更新与左下角卡片\n\n- 每 12 小时自动检查更新。",
            publishedAt: "2026-12-07T09:00:00Z"
        ))
        let client = NativeGitHubUpdateClient { url, _ in
            try await feed.fetch(url)
        }

        let model = NativeUpdateModel(
            runtime: runtime,
            bundleURL: bundle,
            githubClient: client,
            automaticCheckInterval: 0.06,
            initialCheckDelay: .milliseconds(10),
            wakeSettleDelay: .milliseconds(10),
            userDefaults: defaults
        )
        model.start(ephemeral: false)
        defer { model.stop() }

        let deadline = ContinuousClock.now + .seconds(3)
        // Stop on the main actor between checks. Awaiting the feed actor between
        // the idle check and stop would allow a third timer tick to start a request.
        while ContinuousClock.now < deadline {
            if await feed.feedRequestCount >= 2, !model.isBackgroundChecking { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!model.isBackgroundChecking)
        model.stop()
        let countAtStop = await feed.feedRequestCount
        #expect(countAtStop >= 2)
        #expect(model.shouldShowSidebarUpdateCard)
        let prompt = try #require(model.activeUpdatePrompt)
        #expect(prompt.versionText == "v0.13.0")
        #expect(prompt.releaseNotes.headline == "定时更新与左下角卡片")
        #expect(prompt.releaseNotes.blocks == [.bullet("每 12 小时自动检查更新。")])

        try await Task.sleep(for: .milliseconds(150))
        #expect(await feed.feedRequestCount == countAtStop)
    }

    @Test func wakeFromSleepOnlyChecksAfterTwelveHoursElapsed() async throws {
        let bundle = try Self.makeMockGitHubBundle(version: "0.12.0", buildNumber: 561)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        let (runtime, cleanupRuntime) = Self.makeRuntime()
        defer { cleanupRuntime() }

        let defaultsSuite = "com.deskfuse.test.updates.wake.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        var simulatedNow = Date(timeIntervalSince1970: 1_796_000_000)
        let feed = StubReleaseFeed(fixture: .init(
            version: "0.12.0",
            buildNumber: 561,
            releaseID: UUID().uuidString.lowercased(),
            body: "",
            publishedAt: "2026-12-06T00:00:00Z"
        ))
        let client = NativeGitHubUpdateClient { url, _ in
            try await feed.fetch(url)
        }

        let model = NativeUpdateModel(
            runtime: runtime,
            bundleURL: bundle,
            githubClient: client,
            automaticCheckInterval: 12 * 60 * 60,
            initialCheckDelay: .milliseconds(10),
            wakeSettleDelay: .milliseconds(10),
            now: { simulatedNow },
            userDefaults: defaults
        )
        model.start(ephemeral: false)
        defer { model.stop() }

        let firstDeadline = ContinuousClock.now + .seconds(2)
        while await feed.feedRequestCount < 1, ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await feed.feedRequestCount == 1)

        // Wake after 6 hours -> not due yet.
        simulatedNow = simulatedNow.addingTimeInterval(6 * 60 * 60)
        model.handleSystemWake()
        try await Task.sleep(for: .milliseconds(60))
        #expect(await feed.feedRequestCount == 1)

        // Wake after 12 hours + 1 minute -> due and catches up immediately.
        simulatedNow = simulatedNow.addingTimeInterval(6 * 60 * 60 + 60)
        model.handleSystemWake()
        let wakeDeadline = ContinuousClock.now + .seconds(2)
        while await feed.feedRequestCount < 2, ContinuousClock.now < wakeDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await feed.feedRequestCount == 2)
    }

    @Test func dismissHidesCurrentReleaseResurfacesForNewerReleaseAndPreservesOfferOnBackgroundError() async throws {
        let bundle = try Self.makeMockGitHubBundle(version: "0.12.0", buildNumber: 561)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        let (runtime, cleanupRuntime) = Self.makeRuntime()
        defer { cleanupRuntime() }

        let defaultsSuite = "com.deskfuse.test.updates.dismiss.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let v13ID = UUID().uuidString.lowercased()
        let v14ID = UUID().uuidString.lowercased()
        let feed = StubReleaseFeed(fixture: .init(
            version: "0.13.0",
            buildNumber: 570,
            releaseID: v13ID,
            body: "- 第一版更新",
            publishedAt: "2026-12-07T00:00:00Z"
        ))
        let client = NativeGitHubUpdateClient { url, _ in
            try await feed.fetch(url)
        }

        let model = NativeUpdateModel(
            runtime: runtime,
            bundleURL: bundle,
            githubClient: client,
            automaticCheckInterval: 12 * 60 * 60,
            initialCheckDelay: .seconds(3600),
            userDefaults: defaults
        )
        model.start(ephemeral: false)
        defer { model.stop() }

        await model.checkGitHubUpdates(userInitiated: false)
        #expect(model.shouldShowSidebarUpdateCard)
        #expect(model.activeUpdatePrompt?.releaseID == v13ID)

        // Background failure must NOT erase the already-discovered offer or switch to failed.
        await feed.setShouldFail(true)
        await model.checkGitHubUpdates(userInitiated: false)
        #expect(model.phase == .idle)
        #expect(model.shouldShowSidebarUpdateCard)
        #expect(model.activeUpdatePrompt?.releaseID == v13ID)
        await feed.setShouldFail(false)

        // Dismissing hides v0.13.0 even across another background check of v0.13.0.
        model.dismissUpdateCard()
        #expect(!model.shouldShowSidebarUpdateCard)
        await model.checkGitHubUpdates(userInitiated: false)
        #expect(!model.shouldShowSidebarUpdateCard)

        // Manual check clears dismissal and restores the card.
        await model.checkGitHubUpdates(userInitiated: true)
        #expect(model.shouldShowSidebarUpdateCard)

        // Dismiss again, then publish v0.14.0 -> card immediately resurfaces.
        model.dismissUpdateCard()
        #expect(!model.shouldShowSidebarUpdateCard)
        await feed.setFixture(.init(
            version: "0.14.0",
            buildNumber: 580,
            releaseID: v14ID,
            body: "- 第二版更新",
            publishedAt: "2026-12-08T00:00:00Z"
        ))
        await model.checkGitHubUpdates(userInitiated: false)
        #expect(model.shouldShowSidebarUpdateCard)
        #expect(model.activeUpdatePrompt?.versionText == "v0.14.0")
    }

    @Test func manualCheckPromotesInFlightBackgroundCheckAndFiltersWindowsCardHeadline() async throws {
        let bundle = try Self.makeMockGitHubBundle(version: "0.13.3", buildNumber: 617)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        let (runtime, cleanupRuntime) = Self.makeRuntime()
        defer { cleanupRuntime() }

        let defaultsSuite = "com.deskfuse.test.updates.promote.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let feed = StubReleaseFeed(fixture: .init(
            version: "0.13.4",
            buildNumber: 620,
            releaseID: UUID().uuidString.lowercased(),
            body: "— 2026-12-09 · Windows 安装包启动失败修复\n\n- 修复 Windows 版装好后启动失败。\n- 设备页去掉多余装饰：本机图标不再带选中圆圈。",
            publishedAt: "2026-12-09T15:41:11Z"
        ))
        let client = NativeGitHubUpdateClient { url, _ in
            try await Task.sleep(for: .milliseconds(80))
            return try await feed.fetch(url)
        }

        let model = NativeUpdateModel(
            runtime: runtime,
            bundleURL: bundle,
            githubClient: client,
            automaticCheckInterval: 12 * 60 * 60,
            initialCheckDelay: .seconds(3600),
            userDefaults: defaults
        )
        model.start(ephemeral: false)
        defer { model.stop() }

        // Start a slow background check, then trigger a manual check while it is still running.
        let bgTask = Task { await model.checkGitHubUpdates(userInitiated: false) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.isBackgroundChecking)

        await model.checkForUpdates()
        await bgTask.value

        #expect(model.phase == .idle)
        #expect(model.hasNewerGitHubOffer)
        #expect(model.statusNote == "发现新版本 0.13.4 (620)")
        let prompt = try #require(model.activeUpdatePrompt)
        #expect(!prompt.cardHeadline.contains("Windows"))
        #expect(prompt.cardHeadline.contains("设备页去掉多余装饰"))
    }

    @Test func terminationSchedulerDismissesAttachedSheetBeforeTerminating() async throws {
        _ = NSApplication.shared
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        host.orderFront(nil)
        defer {
            if let attached = host.attachedSheet {
                host.endSheet(attached)
            }
            sheet.orderOut(nil)
            host.orderOut(nil)
        }
        host.beginSheet(sheet) { _ in }
        #expect(host.attachedSheet != nil)

        var terminated = false
        let scheduler = MainRunLoopTerminationScheduler(performTerminate: {
            #expect(host.attachedSheet == nil)
            terminated = true
        })
        scheduler.schedule()

        let deadline = ContinuousClock.now + .seconds(2)
        while !terminated, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(terminated)
        #expect(host.attachedSheet == nil)
    }
}
