import Foundation
import Testing
@testable import DeskFuseCore

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ date: Date) { lock.lock(); value = date; lock.unlock() }
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-log-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite("Durable diagnostic log")
struct DiagnosticLogTests {
    @Test func writesParseableEntriesWithContinuationLines() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog()
        try log.configure(directory: directory, process: "app", mirrorToUnifiedLog: false)
        log.log(.debug, "devices", "below minimum level is dropped")
        log.log(.info, "devices", "discovery started")
        log.log(.error, "peer", "main closed\nstack line 1\r\nstack line 2")
        log.flush()

        let files = DiagnosticLogReader.logFiles(in: directory)
        #expect(files.map(\.lastPathComponent) == ["app.log"])
        let entries = DiagnosticLogReader.parse(String(decoding: try Data(contentsOf: files[0]), as: UTF8.self))
        #expect(entries.count == 2)
        #expect(entries[0].level == .info && entries[0].category == "devices" && entries[0].process == "app")
        #expect(entries[1].level == .error && entries[1].category == "peer")
        #expect(entries[1].text.hasSuffix("main closed\n  stack line 1\n  stack line 2"))
    }

    @Test func recentWindowMergesProcessesAndFiltersByEntryTime() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let clock = TestClock(now.addingTimeInterval(-60 * 60))
        let app = DiagnosticLog(clock: { clock.now })
        try app.configure(directory: directory, process: "app", mirrorToUnifiedLog: false)
        app.log(.warning, "runtime", "one hour ago")
        clock.set(now.addingTimeInterval(-10 * 60))
        app.log(.info, "runtime", "ten minutes ago")
        clock.set(now.addingTimeInterval(-2 * 60))
        app.log(.error, "runtime", "two minutes ago")
        app.flush()
        let helperClock = TestClock(now.addingTimeInterval(-5 * 60))
        let helper = DiagnosticLog(clock: { helperClock.now })
        try helper.configure(directory: directory, process: "update-helper", mirrorToUnifiedLog: false)
        helper.log(.warning, "install", "five minutes ago")
        helper.flush()

        let recent = DiagnosticLogReader.entries(in: directory, since: now.addingTimeInterval(-30 * 60))
        #expect(recent.truncatedCount == 0)
        #expect(recent.entries.map { $0.text.components(separatedBy: "] ").last ?? "" }
            == ["ten minutes ago", "five minutes ago", "two minutes ago"])
        #expect(recent.entries.map(\.process) == ["app", "update-helper", "app"])

        let problems = DiagnosticLogReader.entries(in: directory, since: now.addingTimeInterval(-30 * 60), minimumLevel: .warning)
        #expect(problems.entries.count == 2)

        let rendered = DiagnosticLogReader.render(recent.entries)
        #expect(rendered.contains("ten minutes ago") && !rendered.contains("one hour ago"))
    }

    @Test func byteBudgetKeepsTheNewestEntries() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog()
        try log.configure(directory: directory, process: "app", limits: .init(duplicateWindow: 0), mirrorToUnifiedLog: false)
        for index in 0..<20 { log.log(.info, "loop", "entry \(index)") }
        log.flush()
        let all = DiagnosticLogReader.entries(in: directory, since: nil)
        // Two-digit indices: every kept entry (15...19) has the same size as the last one.
        let lineBytes = try #require(all.entries.last).text.utf8.count + 1
        let limited = DiagnosticLogReader.entries(in: directory, since: nil, maxBytes: lineBytes * 5 + 2)
        #expect(limited.entries.count == 5)
        #expect(limited.truncatedCount == 15)
        #expect(limited.entries.last?.text.hasSuffix("entry 19") == true)
        #expect(DiagnosticLogReader.render(limited.entries, truncatedCount: limited.truncatedCount).hasPrefix("…（已省略更早的 15 条）"))
    }

    @Test func rotatesBySizeAndPrunesTotalBudget() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = TestClock(Date())
        let log = DiagnosticLog(clock: { clock.now })
        let limits = DiagnosticLogLimits(maxFileBytes: 1_024, maxTotalBytes: 4_096, duplicateWindow: 0)
        try log.configure(directory: directory, process: "app", limits: limits, mirrorToUnifiedLog: false)
        for index in 0..<400 {
            clock.set(clock.now.addingTimeInterval(1))
            log.log(.info, "rotation", "line \(index) " + String(repeating: "x", count: 40))
        }
        log.flush()
        let files = DiagnosticLogReader.logFiles(in: directory)
        let sizes = files.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        #expect(files.count > 1)
        #expect(files.contains { $0.lastPathComponent == "app.log" })
        #expect(sizes.allSatisfy { $0 <= limits.maxFileBytes })
        #expect(sizes.reduce(0, +) <= limits.maxTotalBytes + limits.maxFileBytes)
        let newest = DiagnosticLogReader.entries(in: directory, since: nil).entries.last
        #expect(newest?.text.contains("line 399") == true)
    }

    @Test func foldsRapidDuplicatesIntoARepeatCount() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog()
        try log.configure(directory: directory, process: "app", mirrorToUnifiedLog: false)
        for _ in 0..<50 { log.log(.warning, "input", "tap disabled by timeout") }
        log.log(.info, "input", "tap re-enabled")
        log.flush()
        let texts = DiagnosticLogReader.entries(in: directory, since: nil).entries.map(\.text)
        #expect(texts.count == 3)
        #expect(texts[0].hasSuffix("tap disabled by timeout"))
        #expect(texts[1].contains("重复 49 次"))
        #expect(texts[2].hasSuffix("tap re-enabled"))
    }

    @Test func reportsAnUncleanPreviousRunUntilMarkedClean() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stale = DiagnosticPreviousSession(pid: ProcessInfo.processInfo.processIdentifier &+ 1,
                                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), version: "0.9.0 (90)")
        try DiagnosticLogFormat.encoder.encode(stale).write(to: directory.appendingPathComponent("app.session"))

        let first = DiagnosticLog()
        try first.configure(directory: directory, process: "app", trackSession: true, version: "0.9.1 (91)", mirrorToUnifiedLog: false)
        #expect(first.previousSession == stale)
        first.markCleanExit()
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.session").path))

        let second = DiagnosticLog()
        try second.configure(directory: directory, process: "app", trackSession: true, version: "0.9.1 (91)", mirrorToUnifiedLog: false)
        #expect(second.previousSession == nil)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.session").path))
    }

    @Test func tagsAreStableShortAndDoNotLeakTheInput() {
        let fingerprint = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
        let tag = DFLog.tag(fingerprint)
        #expect(tag.count == 8)
        #expect(tag == DFLog.tag(fingerprint))
        #expect(!fingerprint.contains(tag))
        #expect(DFLog.tag([1, 2, 3]) != DFLog.tag([1, 2, 4]))
    }

    @Test func changeLogsOnlyNewNonEmptyValuesAtTheRequestedLevel() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog()
        try log.configure(directory: directory, process: "app", mirrorToUnifiedLog: false)
        DFLog.change("devices", "error", from: nil, to: "配对未能完成", log: log)
        DFLog.change("devices", "error", from: "配对未能完成", to: "配对未能完成", log: log)
        DFLog.change("devices", "error", from: "配对未能完成", to: nil, log: log)
        DFLog.change("devices", "notice", from: nil, to: "", log: log)
        log.flush()
        let entries = DiagnosticLogReader.entries(in: directory, since: nil).entries
        #expect(entries.count == 1)
        #expect(entries[0].level == .warning && entries[0].text.hasSuffix("error=配对未能完成"))
    }
}
