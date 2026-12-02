@testable import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Diagnostic bundle and feedback issue")
struct NativeDiagnosticsTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-diagnostics-tests-\(UUID().uuidString)")
        var logs: URL { root.appendingPathComponent("logs") }
        var reports: URL { root.appendingPathComponent("DiagnosticReports") }
        var output: URL { root.appendingPathComponent("out") }

        init() throws {
            for url in [logs, reports, output] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func writeCrash(_ name: String, age: TimeInterval) throws {
            let url = reports.appendingPathComponent(name)
            try Data("{\"crash\":true}".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }

        func unzip(_ archive: URL) throws -> URL {
            let target = root.appendingPathComponent("unzipped-\(UUID().uuidString)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", archive.path, target.path]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return target.appendingPathComponent(archive.deletingPathExtension().lastPathComponent)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ date: Date) { lock.lock(); value = date; lock.unlock() }
    }

    @Test func logsLiveOutsideTheV1DirectoryRemovedByLegacyCleanup() {
        let home = URL(fileURLWithPath: "/Users/example")
        let logs = NativeAppIdentity.logsDirectory(home: home)
        #expect(logs.path != "/Users/example/Library/Logs/DeskFuse")
        #expect(logs.path.hasPrefix("/Users/example/Library/Logs/DeskFuse-v2"))
    }

    @Test func feedbackBundleCarriesOnlyTheLastThirtyMinutesAndRecentCrashes() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let now = Date()
        let clock = Clock(now.addingTimeInterval(-45 * 60))
        let log = DiagnosticLog(clock: { clock.now })
        try log.configure(directory: fixture.logs, process: "app", mirrorToUnifiedLog: false)
        log.log(.warning, "peer", "stale event forty-five minutes ago")
        clock.set(now.addingTimeInterval(-20 * 60))
        log.log(.error, "peer", "peer#1a2b3c4d main active→closed transport=quic reason=network-path-changed")
        clock.set(now.addingTimeInterval(-1 * 60))
        log.log(.info, "feedback", "用户发起反馈")
        log.flush()
        try fixture.writeCrash("DeskFuse-2026-12-02-213000.ips", age: 3600)
        try fixture.writeCrash("DeskFuseOCRWorker-2026-11-20-101010.ips", age: 5 * 86_400)
        try fixture.writeCrash("Safari-2026-12-02-213000.ips", age: 60)

        let destination = fixture.output.appendingPathComponent(NativeDiagnosticBundle.archiveName(kind: .feedback, now: now))
        let result = try NativeDiagnosticBundle.build(
            .init(kind: .feedback, summary: "DeskFuse 0.9.1 (91)\ncomponent=devices"),
            logDirectory: fixture.logs, crashDirectories: [fixture.reports], destination: destination, now: now)

        #expect(result.recentEntryCount == 2)
        #expect(result.crashReports == ["DeskFuse-2026-12-02-213000.ips"])
        let folder = try fixture.unzip(result.archive)
        let recent = try String(contentsOf: folder.appendingPathComponent(NativeDiagnosticBundle.recentLogsFileName), encoding: .utf8)
        #expect(recent.contains("reason=network-path-changed"))
        #expect(recent.contains("用户发起反馈"))
        #expect(!recent.contains("stale event"))
        let summary = try String(contentsOf: folder.appendingPathComponent(NativeDiagnosticBundle.summaryFileName), encoding: .utf8)
        #expect(summary.contains("component=devices"))
        #expect(summary.contains("bundle_kind=feedback"))
        #expect(summary.contains("recent_window_minutes=30"))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("crash-reports/DeskFuse-2026-12-02-213000.ips").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("logs").path))
    }

    @Test func exportBundleKeepsEveryRetainedLogFile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let log = DiagnosticLog()
        try log.configure(directory: fixture.logs, process: "app", mirrorToUnifiedLog: false)
        log.log(.info, "app", "启动")
        log.flush()
        try Data("2026-11-28T10:00:00.000+08:00 WARN app [peer] rotated\n".utf8)
            .write(to: fixture.logs.appendingPathComponent("app-20261128-100000.log"))
        let destination = fixture.output.appendingPathComponent("export.zip")
        let result = try NativeDiagnosticBundle.build(.init(kind: .export, summary: "summary"), logDirectory: fixture.logs,
                                                      crashDirectories: [fixture.reports], destination: destination)
        let folder = try fixture.unzip(result.archive)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("logs").path).sorted()
        #expect(files == ["app-20261128-100000.log", "app.log"])
        let summary = try String(contentsOf: folder.appendingPathComponent(NativeDiagnosticBundle.summaryFileName), encoding: .utf8)
        #expect(summary.contains("bundle_kind=export") && summary.contains("crash_reports=none"))
    }

    @Test func pruneKeepsTheNewestFeedbackArchives() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for index in 0..<8 {
            let url = fixture.output.appendingPathComponent("f\(index).zip")
            try Data().write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(index) * 60)], ofItemAtPath: url.path)
        }
        NativeDiagnosticBundle.prune(directory: fixture.output, keep: 5)
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).sorted()
        #expect(left == ["f3.zip", "f4.zip", "f5.zip", "f6.zip", "f7.zip"])
    }

    @Test func issueURLStaysWithinBudgetAndPrefersTheNewestProblems() throws {
        let problems = (0..<300).map { "2026-12-02T21:\(String(format: "%02d", $0 % 60)):00.000+08:00 WARN app [peer] 连接未能保持 #\($0)" }
        let draft = NativeFeedbackIssue.Draft(
            error: "连接未能保持。请确认对端正在等待连接。", summary: "DeskFuse 0.9.1 (91)\nmacOS 15.2\nphase=closed",
            minimalSummary: "DeskFuse 0.9.1 (91)", archiveName: "DeskFuse-feedback-20261202-214000.zip",
            archiveFailure: nil, windowMinutes: 30, recentProblems: problems)
        let url = try #require(NativeFeedbackIssue.url(for: draft))
        #expect(url.absoluteString.utf8.count <= NativeFeedbackIssue.maximumURLLength)
        let body = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        #expect(body.contains("DeskFuse-feedback-20261202-214000.zip"))
        #expect(body.contains("请把它拖到此处上传"))
        #expect(body.contains("phase=closed"))
        #expect(body.contains("#299"))
        #expect(!body.contains("#0\n"))
        #expect(body.contains("见附件"))
    }

    @Test func oversizedSummaryFallsBackToAMinimalBody() throws {
        let draft = NativeFeedbackIssue.Draft(
            error: String(repeating: "错", count: 5_000), summary: String(repeating: "很长的诊断", count: 3_000),
            minimalSummary: "DeskFuse 0.9.1 (91)", archiveName: nil, archiveFailure: "磁盘已满",
            windowMinutes: 30, recentProblems: ["WARN one"])
        let url = try #require(NativeFeedbackIssue.url(for: draft))
        #expect(url.absoluteString.utf8.count <= NativeFeedbackIssue.maximumURLLength)
        let body = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        #expect(body.contains("DeskFuse 0.9.1 (91)"))
        #expect(body.contains("磁盘已满"))
        #expect(body.contains("导出诊断日志"))
    }
}
