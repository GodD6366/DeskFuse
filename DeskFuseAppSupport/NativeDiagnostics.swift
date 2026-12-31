import DeskFuseCore
import Foundation

public extension NativeAppIdentity {
    /// `~/Library/Logs/DeskFuse-v2` (or the development variant).
    static func logsDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Logs", isDirectory: true)
            .appendingPathComponent(baseDataDirectoryName, isDirectory: true)
    }
}

/// Builds a zip archive with the diagnostic summary, recent logs and matching
/// system crash reports, so a problem can be analyzed after the fact.
public enum NativeDiagnosticBundle {
    public enum Kind: String, Sendable {
        /// Attached to a feedback issue: only the recent window of logs.
        case feedback
        /// Manual export from the Help menu: every retained log file.
        case export
        /// Manual export restricted to the selected window, without raw files or crash reports.
        case interval
        /// Manual export containing only structured cross-screen drag records.
        case fileDrag
    }

    public struct Request: Sendable {
        public var kind: Kind
        /// Lower bound for `recent-logs.txt`; also the window used for feedback bundles.
        public var recentWindow: TimeInterval
        /// System crash reports modified within this window are included.
        public var crashWindow: TimeInterval
        public var summary: String
        public var maxRecentLogBytes: Int

        public init(kind: Kind, recentWindow: TimeInterval = 30 * 60, crashWindow: TimeInterval? = nil,
                    summary: String, maxRecentLogBytes: Int = 16 << 20) {
            self.kind = kind
            self.recentWindow = recentWindow
            self.crashWindow = crashWindow ?? (kind == .feedback ? 24 * 3600 : 7 * 86_400)
            self.summary = summary
            self.maxRecentLogBytes = maxRecentLogBytes
        }
    }

    public struct Result: Sendable {
        public let archive: URL
        public let recentEntryCount: Int
        public let crashReports: [String]
    }

    public static let recentLogsFileName = "recent-logs.txt"
    public static let summaryFileName = "summary.txt"

    /// `~/Library/Logs/DiagnosticReports` and its `Retired` subfolder.
    public static func defaultCrashDirectories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let reports = home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return [reports, reports.appendingPathComponent("Retired", isDirectory: true)]
    }

    /// Crash, hang and spin reports for any DeskFuse process modified at or after `since`.
    public static func crashReports(in directories: [URL], since: Date) -> [URL] {
        let extensions: Set<String> = ["ips", "crash", "hang", "spin", "diag"]
        var result: [URL] = []
        for directory in directories {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles])) ?? []
            for url in urls where extensions.contains(url.pathExtension.lowercased())
                && url.lastPathComponent.lowercased().contains("deskfuse") {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true, (values?.contentModificationDate ?? .distantPast) >= since else { continue }
                result.append(url)
            }
        }
        return result.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Writes the archive to `destination` (a `.zip` path; replaced if present).
    public static func build(_ request: Request, logDirectory: URL, crashDirectories: [URL],
                             destination: URL, now: Date = Date()) throws -> Result {
        DiagnosticLog.shared.flush()
        let fileManager = FileManager.default
        let name = destination.deletingPathExtension().lastPathComponent
        let workspace = fileManager.temporaryDirectory.appendingPathComponent("deskfuse-diagnostics-\(UUID().uuidString)", isDirectory: true)
        let staging = workspace.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workspace) }

        let cutoff = now.addingTimeInterval(-DiagnosticLogLimits().retention)
        let since = max(cutoff, now.addingTimeInterval(-request.recentWindow))
        let limited = request.kind == .interval || request.kind == .fileDrag
        let recent = DiagnosticLogReader.entries(in: logDirectory, since: since, through: limited ? now : nil,
                                                 maxBytes: limited ? .max : request.maxRecentLogBytes)
        // Keep this branch separate from the general diagnostic archive. No
        // device summary, raw files, crash reports or unrelated events are copied.
        if request.kind == .fileDrag {
            let records = recent.entries.compactMap(DFLog.fileDragRecord)
            let heading = "# DeskFuse 跨屏文件拖动（\(stamp(since)) 至 \(stamp(now))）\n" +
                "# drag 为两端共享的拖动编号，attempt 为本次触边尝试，lease 为键鼠会话编号。权限和设备状态以导出时为准。\n"
            let body = records.isEmpty ? "（该时间段内没有专项日志）" : records.joined(separator: "\n")
            try Data((heading + body + "\n").utf8).write(to: staging.appendingPathComponent("file-drag.txt"))
            return try archiveBundle(staging, at: destination, count: records.count, crashes: [])
        }
        let minutes = Int(request.recentWindow / 60)
        let title = limited ? "诊断日志" : "最近 \(minutes) 分钟日志"
        var recentText = "# DeskFuse \(title)（\(Self.stamp(since)) 至 \(Self.stamp(now))）\n"
        recentText += recent.entries.isEmpty && recent.truncatedCount == 0
            ? "（该时间段内没有日志）\n"
            : DiagnosticLogReader.render(recent.entries, truncatedCount: recent.truncatedCount)
        try Data(recentText.utf8).write(to: staging.appendingPathComponent(recentLogsFileName))

        let categories: Set<String> = ["peer", "devices", "network", "transport", "input", "filedrag"]
        var events = limited ? recent.entries.filter { categories.contains($0.category) } : []
        if request.kind == .export {
            let raw = staging.appendingPathComponent("logs", isDirectory: true)
            try fileManager.createDirectory(at: raw, withIntermediateDirectories: true)
            for file in DiagnosticLogReader.logFiles(in: logDirectory) {
                // The maintenance timer may not have run since an entry expired.
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
                let entries = DiagnosticLogReader.parse(String(decoding: data, as: UTF8.self))
                    .filter { $0.date >= cutoff && $0.date <= now }
                events.append(contentsOf: entries.filter { categories.contains($0.category) })
                try Data(DiagnosticLogReader.render(entries).utf8).write(to: raw.appendingPathComponent(file.lastPathComponent))
            }
        }

        if request.kind != .feedback {
            if !limited { events.sort { $0.date < $1.date } }
            let timeline = events.isEmpty ? "（该时间段内没有连接或键鼠事件）\n" : DiagnosticLogReader.render(events)
            try Data(timeline.utf8).write(to: staging.appendingPathComponent("connection-input.txt"))
        }

        let crashes = limited ? [] : crashReports(in: crashDirectories, since: now.addingTimeInterval(-request.crashWindow))
        if !crashes.isEmpty {
            let target = staging.appendingPathComponent("crash-reports", isDirectory: true)
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            for crash in crashes {
                try? fileManager.copyItem(at: crash, to: target.appendingPathComponent(crash.lastPathComponent))
            }
        }

        var summary = request.summary
        if !summary.hasSuffix("\n") { summary += "\n" }
        summary += """

        bundle_kind=\(request.kind.rawValue)
        generated_at=\(Self.stamp(now))
        recent_from=\(Self.stamp(since))
        time_zone=\(TimeZone.current.identifier)
        recent_window_minutes=\(minutes)
        recent_entries=\(recent.entries.count)
        recent_entries_truncated=\(recent.truncatedCount)
        crash_reports=\(crashes.isEmpty ? "none" : crashes.map(\.lastPathComponent).joined(separator: ","))

        """
        try Data(summary.utf8).write(to: staging.appendingPathComponent(summaryFileName))

        return try archiveBundle(staging, at: destination, count: recent.entries.count, crashes: crashes)
    }

    private static func archiveBundle(_ staging: URL, at destination: URL, count: Int, crashes: [URL]) throws -> Result {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).zip")
        defer { try? fileManager.removeItem(at: archive) }
        try zip(staging, to: archive)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: archive)
        } else {
            try fileManager.moveItem(at: archive, to: destination)
        }
        return Result(archive: destination, recentEntryCount: count,
                      crashReports: crashes.map(\.lastPathComponent))
    }

    /// Keep at most the newest `keep` feedback archives within the log retention window.
    public static func prune(directory: URL, keep: Int, prefix: String = "") {
        let urls = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "zip" && $0.lastPathComponent.hasPrefix(prefix) }
            .sorted {
                let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhs > rhs
            }
        let cutoff = Date().addingTimeInterval(-DiagnosticLogLimits().retention)
        for (index, url) in urls.enumerated() {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            if index >= keep || (values.contentModificationDate ?? .distantFuture) < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    public static func archiveName(kind: Kind, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "DeskFuse-\(kind == .feedback ? "feedback" : "diagnostics")-\(formatter.string(from: now)).zip"
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
        return formatter.string(from: date)
    }

    private static func zip(_ source: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, destination.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NativeDiagnosticBundleError.archiveFailed(status: process.terminationStatus, message: message)
        }
    }
}

public enum NativeDiagnosticBundleError: LocalizedError, Equatable {
    case archiveFailed(status: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case let .archiveFailed(status, message):
            "诊断压缩包未能生成（ditto 退出码 \(status)）：\(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}

/// Composes the prefilled GitHub issue for "反馈问题". The URL can only carry
/// text, so the full logs travel in the diagnostic zip; the body carries the
/// summary plus as many of the newest warnings/errors as the URL budget allows.
public enum NativeFeedbackIssue {
    public static let newIssueURL = "https://github.com/GodD6366/DeskFuse/issues/new"
    /// GitHub rejects very long `issues/new` URLs; stay well below ~8 KB.
    public static let maximumURLLength = 7_600
    static let maximumProblemLength = 400
    static let maximumErrorLength = 600

    public struct Draft: Sendable {
        public var error: String?
        public var summary: String
        /// Used instead of `summary` when the full body cannot fit at all.
        public var minimalSummary: String
        public var archiveName: String?
        public var archiveFailure: String?
        public var windowMinutes: Int
        /// Oldest first, as rendered by `DiagnosticLogReader`.
        public var recentProblems: [String]

        public init(error: String?, summary: String, minimalSummary: String, archiveName: String?,
                    archiveFailure: String?, windowMinutes: Int, recentProblems: [String]) {
            self.error = error
            self.summary = summary
            self.minimalSummary = minimalSummary
            self.archiveName = archiveName
            self.archiveFailure = archiveFailure
            self.windowMinutes = windowMinutes
            self.recentProblems = recentProblems
        }
    }

    /// A URL no longer than `maximumURLLength`, degrading the body when needed.
    public static func url(for draft: Draft) -> URL? {
        if let url = url(body: body(for: draft)) { return url }
        var minimal = draft
        minimal.summary = draft.minimalSummary
        minimal.error = draft.error.map { String($0.prefix(200)) }
        minimal.recentProblems = []
        return url(body: body(for: minimal)) ?? url(body: "### 问题描述\n\n")
    }

    public static func body(for draft: Draft) -> String {
        var head = "### 问题描述\n\n（请写下操作步骤、期望结果和实际结果）\n\n"
        if let error = draft.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            head += "### 界面提示\n\n```\n\(String(error.prefix(maximumErrorLength)))\n```\n\n"
        }
        head += "### 诊断附件\n\n"
        if let archiveName = draft.archiveName {
            head += "已生成 `\(archiveName)`（最近 \(draft.windowMinutes) 分钟日志、诊断摘要和崩溃报告，不含剪贴板与文件内容），并已在访达中选中。**请把它拖到此处上传。**\n\n"
        } else {
            head += "诊断包未能自动生成（\(draft.archiveFailure ?? "未知原因")）。请通过“帮助 > 导出诊断日志…”导出后拖到此处。\n\n"
        }
        head += "### 诊断摘要\n\n```\n\(draft.summary.trimmingCharacters(in: .whitespacesAndNewlines))\n```\n"
        guard !draft.recentProblems.isEmpty, url(body: head) != nil else { return head }
        // Newest problems matter most: keep the longest tail that fits the URL budget.
        var kept: [String] = []
        for problem in draft.recentProblems.reversed() {
            let candidate = [String(problem.prefix(maximumProblemLength))] + kept
            let section = problems(candidate, minutes: draft.windowMinutes, omitted: draft.recentProblems.count - candidate.count)
            if url(body: head + section) == nil { break }
            kept = candidate
        }
        guard !kept.isEmpty else { return head }
        return head + problems(kept, minutes: draft.windowMinutes, omitted: draft.recentProblems.count - kept.count)
    }

    static func url(body: String) -> URL? {
        var components = URLComponents(string: newIssueURL)
        components?.queryItems = [URLQueryItem(name: "body", value: body)]
        guard let url = components?.url, url.absoluteString.utf8.count <= maximumURLLength else { return nil }
        return url
    }

    private static func problems(_ lines: [String], minutes: Int, omitted: Int) -> String {
        let note = omitted > 0 ? "（较早的 \(omitted) 条见附件）\n" : ""
        return "\n<details><summary>最近 \(minutes) 分钟的告警与错误</summary>\n\n\(note)```\n\(lines.joined(separator: "\n"))\n```\n</details>\n"
    }
}
