import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import UniformTypeIdentifiers

@MainActor
enum DeskFuseSupport {
    static weak var devices: DevicesModel?
    static weak var runtime: AppRuntime?

    /// Window of logs attached to a feedback report.
    static let feedbackLogWindow: TimeInterval = 30 * 60
    private static var feedbackInFlight = false
    private static var exportInFlight = false
    private static var logMaintenance: Task<Void, Never>?

    static var logsDirectory: URL { DiagnosticLog.shared.logDirectory ?? NativeAppIdentity.logsDirectory() }
    static var feedbackDirectory: URL { logsDirectory.appendingPathComponent("Feedback", isDirectory: true) }

    /// Opens a prefilled GitHub issue and prepares a zip with the diagnostic
    /// summary, the last 30 minutes of logs and recent crash reports. The zip is
    /// selected in Finder so it can be dragged into the issue.
    static func feedback(error: String? = nil) {
        DFLog.info("feedback", "用户发起反馈 hasError=\(error != nil)")
        guard !feedbackInFlight else { return }
        feedbackInFlight = true
        Task { @MainActor in
            defer { feedbackInFlight = false }
            let summary = await diagnosticSummary(error: error, includeDetails: true)
            let destination = feedbackDirectory.appendingPathComponent(NativeDiagnosticBundle.archiveName(kind: .feedback))
            let request = NativeDiagnosticBundle.Request(kind: .feedback, recentWindow: feedbackLogWindow, summary: summary)
            let logs = logsDirectory
            let feedbackDirectory = feedbackDirectory
            let window = feedbackLogWindow
            let prepared = await Task.detached(priority: .userInitiated) { () -> (NativeDiagnosticBundle.Result?, String?, [String]) in
                var result: NativeDiagnosticBundle.Result?
                var failure: String?
                do {
                    result = try NativeDiagnosticBundle.build(request, logDirectory: logs,
                                                              crashDirectories: NativeDiagnosticBundle.defaultCrashDirectories(),
                                                              destination: destination)
                    NativeDiagnosticBundle.prune(directory: feedbackDirectory, keep: 5, prefix: "DeskFuse-feedback-")
                } catch {
                    failure = error.localizedDescription
                    DFLog.error("feedback", "反馈诊断包生成失败", error: error)
                }
                let problems = DiagnosticLogReader.entries(in: logs, since: Date().addingTimeInterval(-window),
                                                           minimumLevel: .warning, maxBytes: 64 << 10)
                return (result, failure, problems.entries.map(\.text))
            }.value
            let (result, failure, problems) = prepared
            if let result {
                DFLog.info("feedback", "反馈诊断包已生成：\(result.archive.lastPathComponent)，日志 \(result.recentEntryCount) 条，崩溃报告 \(result.crashReports.count) 份")
                NSWorkspace.shared.activateFileViewerSelecting([result.archive])
            }
            let draft = NativeFeedbackIssue.Draft(
                error: error,
                summary: (devices?.diagnostics(includeDetails: false)
                    ?? environment(includePID: false) + "\n" + permissionSummary) + "\n" + logSummary,
                minimalSummary: environment(includePID: false),
                archiveName: result?.archive.lastPathComponent,
                archiveFailure: failure,
                windowMinutes: Int(window / 60),
                recentProblems: problems)
            if let url = NativeFeedbackIssue.url(for: draft) { NSWorkspace.shared.open(url) }
        }
    }

    private enum LogRange: String, CaseIterable {
        case five = "最近 5 分钟"
        case thirty = "最近 30 分钟"
        case fileDrag = "仅跨屏文件拖动（最近 30 分钟）"
        case hour = "最近 1 小时"
        case today = "今天（本地零点起）"
        case all = "近 7 天保留日志及崩溃报告"

        func duration(at now: Date) -> TimeInterval {
            switch self {
            case .five: return 5 * 60
            case .thirty, .fileDrag, .all: return 30 * 60
            case .hour: return 3600
            case .today: return now.timeIntervalSince(Calendar.current.startOfDay(for: now))
            }
        }
    }

    static func exportDiagnostics(fileDragOnly: Bool = false) {
        guard !exportInFlight else { return }
        exportInFlight = true
        let panel = NSSavePanel()
        panel.title = "导出诊断日志"
        panel.message = "按时间范围导出日志和诊断摘要。选择「仅跨屏文件拖动」可单独导出拖动记录和相关状态。"
        let range = NSPopUpButton(frame: .zero, pullsDown: false)
        range.addItems(withTitles: LogRange.allCases.map(\.rawValue))
        range.selectItem(withTitle: (fileDragOnly ? LogRange.fileDrag : .thirty).rawValue)
        range.setAccessibilityLabel("日志范围")
        let accessory = NSStackView(views: [NSTextField(labelWithString: "日志范围"), range])
        accessory.orientation = .horizontal
        accessory.setFrameSize(accessory.fittingSize)
        panel.accessoryView = accessory
        panel.nameFieldStringValue = NativeDiagnosticBundle.archiveName(kind: .export)
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.directoryURL = .downloadsDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let destination = panel.url,
              let title = range.titleOfSelectedItem, let selection = LogRange(rawValue: title) else {
            exportInFlight = false
            return
        }
        if selection == .fileDrag {
            let permissions = MacInputEnvironment.current()
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let app = version.filter { "0123456789.".contains($0) || $0 == " " }.replacingOccurrences(of: " ", with: "-")
            DFLog.fileDrag(.local, nil, "export",
                           "app=\(app) macOS=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion) " +
                           "accessibility=\(permissions.accessibilityTrusted) listen=\(permissions.listenAccess) " +
                           "post=\(permissions.postAccess) secureInput=\(permissions.secureInput) model=\(devices != nil)")
            devices?.logFileDragSnapshot()
        }
        let now = Date()
        Task { @MainActor in
            defer { exportInFlight = false }
            let summary: String
            let kind: NativeDiagnosticBundle.Kind
            if selection == .fileDrag {
                kind = .fileDrag
                summary = ""
            } else if selection == .all {
                kind = .export
                summary = await diagnosticSummary(error: nil, includeDetails: true)
            } else {
                kind = .interval
                summary = devices?.diagnostics(includeDetails: false) ?? environment(includePID: false) + "\n" + permissionSummary
            }
            let request = NativeDiagnosticBundle.Request(kind: kind,
                                                         recentWindow: selection.duration(at: now), summary: summary)
            let logs = logsDirectory
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try NativeDiagnosticBundle.build(request, logDirectory: logs,
                                                     crashDirectories: NativeDiagnosticBundle.defaultCrashDirectories(),
                                                     destination: destination, now: now)
                }.value
                DFLog.info("diagnostics", "诊断日志已导出 range=\(selection.rawValue) entries=\(result.recentEntryCount)")
                NSWorkspace.shared.activateFileViewerSelecting([result.archive])
            } catch {
                DFLog.error("diagnostics", "诊断日志导出失败", error: error)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "诊断日志没有导出"
                alert.informativeText = "\(error.localizedDescription)\n可以改选其他保存位置重试，或打开日志文件夹手动附上。"
                alert.addButton(withTitle: "好")
                alert.addButton(withTitle: "打开日志文件夹")
                if alert.runModal() == .alertSecondButtonReturn { openLogsFolder() }
            }
        }
    }

    /// Opens the durable log as early as possible in `main()`, before any window
    /// or runtime exists, so startup failures are captured too.
    static func startLogging() {
        do {
            try DiagnosticLog.shared.configure(directory: NativeAppIdentity.logsDirectory(), process: "app",
                                               trackSession: true, version: version)
            logMaintenance?.cancel()
            let cachedFeedback = feedbackDirectory
            logMaintenance = Task.detached(priority: .utility) {
                NativeDiagnosticBundle.prune(directory: cachedFeedback, keep: 5, prefix: "DeskFuse-feedback-")
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
                    DiagnosticLog.shared.pruneExpiredEntries()
                    NativeDiagnosticBundle.prune(directory: cachedFeedback, keep: 5, prefix: "DeskFuse-feedback-")
                }
            }
        } catch {
            DFLog.error("app", "日志文件不可写，只写入系统日志", error: error)
        }
        DiagnosticCrashCapture.install()
        DFLog.info("app", "启动 \(environment().replacingOccurrences(of: "\n", with: "；"))；bundle=\(Bundle.main.bundlePath)")
        if let previous = DiagnosticLog.shared.previousSession {
            DFLog.warning("app", "上次运行未正常退出（pid \(previous.pid)，启动于 \(previous.startedAt.formatted(.iso8601))，版本 \(previous.version)）；可能是崩溃、强制退出或断电，导出诊断时会附上系统崩溃报告")
        }
    }

    static func openLogsFolder() {
        let directory = logsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    /// Full summary for diagnostic bundles (never sent in a URL).
    static func diagnosticSummary(error: String?, includeDetails: Bool) async -> String {
        var text = "# \(NativeAppIdentity.displayName) 诊断摘要\n"
        text += devices?.diagnostics(includeDetails: includeDetails) ?? environment(includePID: includeDetails) + "\n" + permissionSummary + "\n\n"
        if let runtime { text += await runtime.diagnostics(error: error) + "\n" }
        else if let error { text += "error=\(error)\n" }
        text += logSummary
        return text
    }

    static var logSummary: String {
        var lines = ["log_directory=\((logsDirectory.path as NSString).abbreviatingWithTildeInPath)"]
        if let previous = DiagnosticLog.shared.previousSession {
            lines.append("previous_unclean_exit=pid \(previous.pid), started \(previous.startedAt.formatted(.iso8601)), version \(previous.version)")
        } else {
            lines.append("previous_unclean_exit=none")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static var version: String {
        let numbers = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(numbers) (\(build))"
    }

    static func environment(includePID: Bool = true) -> String {
        let text = """
        \(NativeAppIdentity.displayName) \(version)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        \(ProcessInfo.processInfo.machineHardwareName)
        """
        return includePID ? text + "\npid=\(ProcessInfo.processInfo.processIdentifier)" : text
    }

    static var permissionSummary: String {
        let permissions = MacInputEnvironment.current()
        return "accessibility=\(permissions.accessibilityTrusted)\ninput_monitoring=\(permissions.listenAccess)\ninput_posting=\(permissions.postAccess)\nsecure_input=\(permissions.secureInput)"
    }

    static func copyEnvironment(runtime: AppRuntime) async {
        let deviceReport = devices?.diagnostics() ?? environment() + "\n" + permissionSummary
        let historyReport = await runtime.diagnostics(error: nil)
        copy(deviceReport + "\n" + historyReport + "\n" + logSummary)
    }

    @discardableResult
    static func copy(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    static var websiteURL: URL? { URL(string: "https://deskfuse.godd.cc") }
    static var releasesURL: URL? { URL(string: "https://github.com/GodD6366/DeskFuse/releases") }
    static var issuesURL: URL? { URL(string: "https://github.com/GodD6366/DeskFuse/issues") }
}

extension ProcessInfo {
    var machineHardwareName: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

enum HistoryDisplay {
    static func title(_ entry: HistoryEntry) -> String {
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return String(custom.prefix(120)) }
        return HistoryPresentation.title(entry)
    }

    static func time(_ entry: HistoryEntry) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(entry.lastUsedMilliseconds) / 1000)
        return date.formatted(.relative(presentation: .named))
    }

    static func absoluteTime(_ entry: HistoryEntry) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(entry.lastUsedMilliseconds) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func kind(_ entry: HistoryEntry) -> HistoryKind {
        if entry.formats.contains(FinderHistoryReference.format) { return .file }
        if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") { return .image }
        if entry.formats.contains("public.rtf") || entry.formats.contains("public.html") { return .rich }
        let text = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return .link }
        return .text
    }

    static func symbol(_ kind: HistoryKind) -> String {
        switch kind {
        case .text: "text.alignleft"
        case .image: "photo"
        case .rich: "doc.richtext"
        case .file: "doc"
        case .link: "link"
        }
    }

    static func icon(_ kind: HistoryKind) -> DFLucideIcon {
        switch kind {
        case .text: .text
        case .image: .photo
        case .rich, .file: .doc
        case .link: .link
        }
    }

    static func tone(_ availability: HistoryAvailability) -> DFTone {
        switch availability {
        case .local: .success
        case .partial: .warning
        case .referenceOnly: .neutral
        }
    }
}
