import CryptoKit
import Foundation
import OSLog

/// Severity of a diagnostic log entry. Ordered from least to most severe.
public enum DiagnosticLevel: Int, Sendable, Comparable, CaseIterable {
    case debug = 0, info, warning, error, fault

    public var label: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO"
        case .warning: "WARN"
        case .error: "ERROR"
        case .fault: "FAULT"
        }
    }

    public init?(label: some StringProtocol) {
        guard let level = Self.allCases.first(where: { $0.label == label }) else { return nil }
        self = level
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var osLogType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .warning: .default
        case .error: .error
        case .fault: .fault
        }
    }
}

/// Retention budget for the on-disk log directory.
public struct DiagnosticLogLimits: Sendable, Equatable {
    /// A live file is rotated once it grows past this size.
    public var maxFileBytes: Int
    /// Oldest rotated files are deleted once the directory exceeds this size.
    public var maxTotalBytes: Int
    /// Maximum age of an entry, including entries in the active file.
    public var retention: TimeInterval
    /// A single message is truncated to this many UTF-8 bytes.
    public var maxMessageBytes: Int
    /// Identical messages within this window are folded into a repeat count.
    public var duplicateWindow: TimeInterval

    public init(maxFileBytes: Int = 4 << 20, maxTotalBytes: Int = 48 << 20, retention: TimeInterval = 7 * 86_400,
                maxMessageBytes: Int = 8 << 10, duplicateWindow: TimeInterval = 2) {
        self.maxFileBytes = maxFileBytes
        self.maxTotalBytes = maxTotalBytes
        self.retention = retention
        self.maxMessageBytes = maxMessageBytes
        self.duplicateWindow = duplicateWindow
    }
}

/// A run of the process that did not reach `markCleanExit()`.
public struct DiagnosticPreviousSession: Codable, Sendable, Equatable {
    public let pid: Int32
    public let startedAt: Date
    public let version: String
}

/// Durable, process-wide diagnostic log.
///
/// Every entry is appended synchronously to `<directory>/<process>.log` (so the
/// tail survives a crash) and mirrored to the unified log under
/// `subsystem`. Files rotate by size and are pruned by age and total size.
///
/// Line format (one header line, optional two-space-indented continuation lines):
/// `2026-12-02T21:38:46.123+08:00 WARN app [devices] message`
///
/// Callers must never log clipboard payloads, file contents, identity keys or
/// full device fingerprints. Use `DFLog.tag(_:)` for stable, non-reversible
/// short identifiers.
public final class DiagnosticLog: @unchecked Sendable {
    public static let shared = DiagnosticLog()
    public static let subsystem = "com.deskfuse.app"

    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private let formatter = DiagnosticLogFormat.makeFormatter()
    private var directory: URL?
    private var process = "app"
    private var limits = DiagnosticLogLimits()
    private var minimumLevel: DiagnosticLevel = .info
    private var handle: FileHandle?
    private var currentBytes = 0
    private var oldestEntry: [String: Date] = [:]
    private var mirrors: [String: Logger] = [:]
    private var mirrorToUnifiedLog = true
    private var duplicate: (key: String, level: DiagnosticLevel, category: String, at: Date, count: Int)?
    private var sessionMarker: URL?
    private(set) public var previousSession: DiagnosticPreviousSession?

    public init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    /// Opens (or creates) the live log file. Safe to call again with a new directory.
    /// - Parameter trackSession: records a run marker so the next launch can
    ///   report that this run ended without `markCleanExit()`.
    public func configure(directory: URL, process: String, limits: DiagnosticLogLimits = .init(),
                          minimumLevel: DiagnosticLevel = .info, trackSession: Bool = false,
                          version: String = "", mirrorToUnifiedLog: Bool = true) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
        oldestEntry.removeAll()
        self.directory = directory
        self.process = Self.sanitize(process)
        self.limits = limits
        self.minimumLevel = minimumLevel
        self.mirrorToUnifiedLog = mirrorToUnifiedLog
        pruneLocked(now: clock())
        try openLocked()
        if trackSession {
            let marker = directory.appendingPathComponent("\(self.process).session")
            if let data = try? Data(contentsOf: marker),
               let previous = try? DiagnosticLogFormat.decoder.decode(DiagnosticPreviousSession.self, from: data),
               previous.pid != ProcessInfo.processInfo.processIdentifier {
                previousSession = previous
            }
            let current = DiagnosticPreviousSession(pid: ProcessInfo.processInfo.processIdentifier,
                                                    startedAt: clock(), version: version)
            if let data = try? DiagnosticLogFormat.encoder.encode(current) {
                try? data.write(to: marker, options: .atomic)
            }
            sessionMarker = marker
        }
    }

    /// Removes the run marker; call from the normal termination path only.
    public func markCleanExit() {
        lock.lock()
        defer { lock.unlock() }
        flushDuplicateLocked()
        try? handle?.synchronize()
        if let sessionMarker { try? FileManager.default.removeItem(at: sessionMarker) }
        sessionMarker = nil
    }

    public var logDirectory: URL? {
        lock.lock(); defer { lock.unlock() }
        return directory
    }

    public var isConfigured: Bool { logDirectory != nil }

    public func log(_ level: DiagnosticLevel, _ category: String, _ message: String) {
        let category = Self.sanitize(category)
        var text = message
        lock.lock()
        defer { lock.unlock() }
        if text.utf8.count > limits.maxMessageBytes {
            text = String(decoding: Data(text.utf8).prefix(limits.maxMessageBytes), as: UTF8.self) + "…[truncated]"
        }
        if mirrorToUnifiedLog {
            mirrorLocked(category).log(level: level.osLogType, "\(text, privacy: .public)")
        }
        guard level >= minimumLevel, directory != nil else { return }
        let now = clock()
        let key = "\(level.rawValue)|\(category)|\(text)"
        if let duplicate, duplicate.key == key, now.timeIntervalSince(duplicate.at) < limits.duplicateWindow {
            self.duplicate?.count += 1
            return
        }
        flushDuplicateLocked()
        duplicate = (key, level, category, now, 0)
        appendLocked(level: level, category: category, message: text, at: now)
    }

    /// Flushes pending repeat counters and forces the live file to disk.
    public func flush() {
        lock.lock()
        defer { lock.unlock() }
        flushDuplicateLocked()
        try? handle?.synchronize()
    }

    /// Also run while idle so a small, long-lived file cannot retain stale entries indefinitely.
    public func pruneExpiredEntries() {
        lock.lock()
        defer { lock.unlock() }
        guard directory != nil else { return }
        pruneLocked(now: clock())
        if handle == nil { try? openLocked() }
    }

    /// All log files currently in the directory (live and rotated), oldest first.
    public func logFiles() -> [URL] {
        guard let directory = logDirectory else { return [] }
        return DiagnosticLogReader.logFiles(in: directory)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
        directory = nil
    }

    // MARK: - Private

    private func closeLocked() {
        flushDuplicateLocked()
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        currentBytes = 0
    }

    private var liveURL: URL? { directory?.appendingPathComponent("\(process).log") }

    private func openLocked() throws {
        guard let url = liveURL else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        let next = try FileHandle(forWritingTo: url)
        currentBytes = Int(try next.seekToEnd())
        handle = next
    }

    private func flushDuplicateLocked() {
        guard let pending = duplicate else { return }
        duplicate = nil
        guard pending.count > 0 else { return }
        appendLocked(level: pending.level, category: pending.category,
                     message: "（上一条在 \(Int(limits.duplicateWindow)) 秒内重复 \(pending.count) 次）", at: clock())
    }

    private func appendLocked(level: DiagnosticLevel, category: String, message: String, at date: Date) {
        let line = DiagnosticLogFormat.line(date: formatter.string(from: date), level: level, process: process,
                                            category: category, message: message)
        let data = Data(line.utf8)
        if currentBytes > 0, currentBytes + data.count > limits.maxFileBytes { rotateLocked(now: date) }
        if handle == nil { try? openLocked() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            let name = "\(process).log"
            if currentBytes == 0 || date < (oldestEntry[name] ?? .distantPast) { oldestEntry[name] = date }
            currentBytes += data.count
        } catch {
            // Disk full or revoked access: keep the unified-log mirror only.
        }
    }

    private func rotateLocked(now: Date) {
        guard let directory, let live = liveURL else { return }
        try? handle?.close()
        handle = nil
        let stamp = DiagnosticLogFormat.fileStamp(now)
        var target = directory.appendingPathComponent("\(process)-\(stamp).log")
        var suffix = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(process)-\(stamp)-\(suffix).log")
            suffix += 1
        }
        if (try? FileManager.default.moveItem(at: live, to: target)) != nil {
            oldestEntry[target.lastPathComponent] = oldestEntry.removeValue(forKey: live.lastPathComponent)
        }
        pruneLocked(now: now)
        try? openLocked()
    }

    private func pruneLocked(now: Date) {
        guard let directory else { return }
        let live = liveURL?.standardizedFileURL.path
        let cutoff = now.addingTimeInterval(-limits.retention)
        let files = DiagnosticLogReader.logFiles(in: directory).compactMap { url -> (URL, Date, Int)? in
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = values.contentModificationDate else { return nil }
            let isLive = url.standardizedFileURL.path == live
            var bytes = values.fileSize ?? 0
            // Never rewrite a different process's live file. Track the oldest
            // timestamp, not just the first line, so clock changes are harmless.
            let name = url.lastPathComponent
            let managed = isLive || name.hasPrefix(process + "-")
            if managed, bytes > 0, (oldestEntry[name] ?? .distantPast) < cutoff {
                do {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    let entries = DiagnosticLogReader.parse(String(decoding: data, as: UTF8.self))
                    let kept = entries.filter { $0.date >= cutoff }
                    if kept.count < entries.count || (entries.isEmpty && modified < cutoff) {
                        if kept.isEmpty && !isLive {
                            try FileManager.default.removeItem(at: url)
                            return nil
                        }
                        let retained = Data(DiagnosticLogReader.render(kept).utf8)
                        try retained.write(to: url, options: .atomic)
                        bytes = retained.count
                        try? FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: modified],
                                                               ofItemAtPath: url.path)
                        if isLive, handle != nil {
                            try? handle?.close()
                            handle = nil
                            try openLocked()
                        }
                    }
                    oldestEntry[name] = kept.map(\.date).min() ?? modified
                } catch {
                    // Do not advance the cached cutoff on I/O failure.
                    oldestEntry[name] = nil
                }
            } else if !managed && modified < cutoff {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return (url, modified, bytes)
        }
        let names = Set(files.map { $0.0.lastPathComponent })
        oldestEntry = oldestEntry.filter { names.contains($0.key) }
        var total = files.reduce(0) { $0 + $1.2 }
        for file in files.sorted(by: { $0.1 < $1.1 }) where total > limits.maxTotalBytes {
            guard file.0.standardizedFileURL.path != live else { continue }
            try? FileManager.default.removeItem(at: file.0)
            total -= file.2
        }
    }

    private func mirrorLocked(_ category: String) -> Logger {
        if let logger = mirrors[category] { return logger }
        let logger = Logger(subsystem: Self.subsystem, category: category)
        mirrors[category] = logger
        return logger
    }

    static func sanitize(_ value: String) -> String {
        let allowed = value.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." ? Character($0) : "_" }
        let result = String(allowed.prefix(48))
        return result.isEmpty ? "general" : result
    }
}

/// Shared log line format, used by both the writer and the reader.
enum DiagnosticLogFormat {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func makeFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
        return formatter
    }

    static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func line(date: String, level: DiagnosticLevel, process: String, category: String, message: String) -> String {
        let body = message
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .map { $0.offset == 0 ? String($0.element) : "  " + $0.element }
            .joined(separator: "\n")
        return "\(date) \(level.label) \(process) [\(category)] \(body)\n"
    }
}

/// One parsed log entry (header line plus any continuation lines).
public struct DiagnosticLogEntry: Sendable, Equatable {
    public let date: Date
    public let level: DiagnosticLevel
    public let process: String
    public let category: String
    /// Raw text of the entry, exactly as written (without trailing newline).
    public let text: String
}

/// Reads and filters log files written by `DiagnosticLog`.
public enum DiagnosticLogReader {
    /// Live and rotated `.log` files in `directory`, oldest modification first.
    public static func logFiles(in directory: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        return urls.filter { url in
            guard url.pathExtension == "log",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
            .sorted {
                let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhs == rhs ? $0.lastPathComponent < $1.lastPathComponent : lhs < rhs
            }
    }

    /// Parses entries from `text`. Lines that do not start with a timestamp are
    /// attached to the preceding entry; leading orphan lines are dropped.
    public static func parse(_ text: String) -> [DiagnosticLogEntry] {
        let formatter = DiagnosticLogFormat.makeFormatter()
        var entries: [DiagnosticLogEntry] = []
        var current: (date: Date, level: DiagnosticLevel, process: String, category: String, lines: [Substring])?
        func finish() {
            guard let value = current else { return }
            entries.append(DiagnosticLogEntry(date: value.date, level: value.level, process: value.process,
                                              category: value.category, text: value.lines.joined(separator: "\n")))
            current = nil
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let header = parseHeader(line, formatter: formatter) {
                finish()
                current = (header.date, header.level, header.process, header.category, [line])
            } else if current != nil, !line.isEmpty {
                current?.lines.append(line)
            }
        }
        finish()
        return entries
    }

    /// Merged entries from every log file in `directory` written at or after
    /// `since` up to and including `through`, sorted chronologically. When the result exceeds `maxBytes`, the
    /// oldest entries are dropped and `truncatedCount` reports how many.
    public static func entries(in directory: URL, since: Date?, through: Date? = nil,
                               minimumLevel: DiagnosticLevel = .debug, maxBytes: Int = .max) -> (entries: [DiagnosticLogEntry], truncatedCount: Int) {
        // Pin the live logs before parsing older files. Rotation renames the
        // current file and creates an empty replacement at the same URL.
        let snapshot = logFiles(in: directory).compactMap { file -> Data? in
            if let since, let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < since { return nil }
            return try? Data(contentsOf: file, options: .mappedIfSafe)
        }
        var all: [DiagnosticLogEntry] = []
        for data in snapshot {
            let parsed = parse(String(decoding: data, as: UTF8.self))
            all.append(contentsOf: parsed.filter { entry in
                entry.level >= minimumLevel && (since.map { entry.date >= $0 } ?? true)
                    && (through.map { entry.date <= $0 } ?? true)
            })
        }
        // Stable sort keeps the original per-file order for identical timestamps.
        let sorted = all.enumerated().sorted { lhs, rhs in
            lhs.element.date == rhs.element.date ? lhs.offset < rhs.offset : lhs.element.date < rhs.element.date
        }.map(\.element)
        var kept: [DiagnosticLogEntry] = []
        var bytes = 0
        for entry in sorted.reversed() {
            let size = entry.text.utf8.count + 1
            if bytes + size > maxBytes { break }
            bytes += size
            kept.append(entry)
        }
        return (kept.reversed(), sorted.count - kept.count)
    }

    /// Plain-text rendering of `entries`, with a note when older entries were dropped.
    public static func render(_ entries: [DiagnosticLogEntry], truncatedCount: Int = 0) -> String {
        var text = truncatedCount > 0 ? "…（已省略更早的 \(truncatedCount) 条）\n" : ""
        text += entries.map(\.text).joined(separator: "\n")
        if !entries.isEmpty { text += "\n" }
        return text
    }

    private static func parseHeader(_ line: Substring, formatter: DateFormatter)
        -> (date: Date, level: DiagnosticLevel, process: String, category: String)? {
        // "<timestamp> <LEVEL> <process> [<category>] <message>"
        let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0].utf8.count >= 24, let first = parts[0].utf8.first, first >= 48 && first <= 57,
              let level = DiagnosticLevel(label: parts[1]),
              parts[3].hasPrefix("["), parts[3].hasSuffix("]"),
              let date = parseISO8601Fast(parts[0]) ?? formatter.date(from: String(parts[0])) else { return nil }
        return (date, level, String(parts[2]), String(parts[3].dropFirst().dropLast()))
    }

    /// Allocation-free fixed-width ISO-8601 parser for `YYYY-MM-DDTHH:MM:SS.mmm(Z|±HH:MM)`.
    private static func parseISO8601Fast(_ s: Substring) -> Date? {
        let utf8 = s.utf8
        let count = utf8.count
        guard count == 24 || count == 29 else { return nil }
        var idx = utf8.startIndex
        @inline(__always) func byte(_ offset: Int) -> UInt8 {
            utf8[utf8.index(idx, offsetBy: offset)]
        }
        @inline(__always) func digits(_ start: Int, _ length: Int) -> Int? {
            var v = 0
            for i in 0..<length {
                let b = byte(start + i)
                guard b >= 48 && b <= 57 else { return nil }
                v = v * 10 + Int(b - 48)
            }
            return v
        }
        guard byte(4) == 45, byte(7) == 45, byte(10) == 84, byte(13) == 58, byte(16) == 58, byte(19) == 46 else {
            return nil
        }
        guard let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
              let millis = digits(20, 3),
              (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }
        var tzOffsetSeconds = 0
        if count == 24 {
            guard byte(23) == 90 else { return nil } // 'Z'
        } else {
            let signByte = byte(23)
            guard (signByte == 43 || signByte == 45), byte(26) == 58,
                  let tzH = digits(24, 2), let tzM = digits(27, 2),
                  tzH <= 23, tzM <= 59 else { return nil }
            let sign = signByte == 43 ? 1 : -1
            tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
        }
        // Howard Hinnant's civil-to-days algorithm (exact Gregorian calendar -> Unix epoch days).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let epochSeconds = Double(days * 86_400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds) + Double(millis) / 1000.0
        return Date(timeIntervalSince1970: epochSeconds)
    }
}

/// Short call-site facade over `DiagnosticLog.shared`.
public enum DFLog {
    public static func debug(_ category: String, _ message: @autoclosure () -> String) {
        DiagnosticLog.shared.log(.debug, category, message())
    }
    public static func info(_ category: String, _ message: @autoclosure () -> String) {
        DiagnosticLog.shared.log(.info, category, message())
    }
    public static func warning(_ category: String, _ message: @autoclosure () -> String) {
        DiagnosticLog.shared.log(.warning, category, message())
    }
    public static func error(_ category: String, _ message: @autoclosure () -> String) {
        DiagnosticLog.shared.log(.error, category, message())
    }
    public static func error(_ category: String, _ message: @autoclosure () -> String, error: any Error) {
        DiagnosticLog.shared.log(.error, category, "\(message())：\(describe(error))")
    }
    public static func fault(_ category: String, _ message: @autoclosure () -> String) {
        DiagnosticLog.shared.log(.fault, category, message())
    }

    public enum FileDragSide: String, Sendable { case source, target, local }

    /// One correlation tag per gesture on both peers. Callers supply only
    /// fixed stage/reason codes, flags, counts, timings and short tags.
    public static func fileDrag(_ side: FileDragSide, _ id: UUID?, _ event: String,
                                _ details: String = "", warning: Bool = false) {
        let drag = id.map { tag($0.uuidString) } ?? "-"
        let header = "fd=1 side=\(side.rawValue) drag=\(drag) event=\(event)"
        let message = details.isEmpty ? header : "\(header) \(details)"
        guard validDragRecord(message) else { return }
        DiagnosticLog.shared.log(warning ? .warning : .info, "filedrag", message)
    }

    /// Only current single-line structured events enter the shareable report.
    /// Exclude arbitrary log text, continuation lines and process names.
    public static func fileDragRecord(_ entry: DiagnosticLogEntry) -> String? {
        guard entry.category == "filedrag" else { return nil }
        let parts = entry.text.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5, parts[4].hasPrefix("fd=1 side="), validDragRecord(parts[4]) else { return nil }
        return "\(parts[0]) \(entry.level.label) \(parts[4])"
    }

    private static func validDragRecord(_ message: some StringProtocol) -> Bool {
        message.utf8.count <= 512 && message.utf8.allSatisfy {
            switch $0 {
            case 32, 45, 46, 48...57, 61, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    /// Logs a user-visible or diagnostic message property transition. Setting a
    /// new non-empty value logs at `level`; clearing logs at debug only.
    public static func change(_ category: String, _ field: String, from old: String?, to new: String?,
                              level: DiagnosticLevel = .warning, log: DiagnosticLog = .shared) {
        guard old != new else { return }
        if let new, !new.isEmpty {
            log.log(level, category, "\(field)=\(new)")
        } else if old != nil {
            log.log(.debug, category, "\(field) cleared")
        }
    }

    /// `String(describing:)` plus `localizedDescription` when it adds information.
    public static func describe(_ error: any Error) -> String {
        let raw = String(describing: error)
        let localized = (error as NSError).localizedDescription
        let nsError = error as NSError
        var text = raw
        if !localized.isEmpty, !raw.contains(localized) { text += " (\(localized))" }
        if !raw.contains(nsError.domain) { text += " [\(nsError.domain)#\(nsError.code)]" }
        return text
    }

    /// Stable, non-reversible 8-hex-character tag for identifiers that must not
    /// appear verbatim in logs (device fingerprints, peer IDs).
    public static func tag(_ bytes: some Sequence<UInt8>) -> String {
        SHA256.hash(data: Data(Array(bytes) + Array("deskfuse-log-tag".utf8)))
            .prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    public static func tag(_ string: String) -> String { tag(Array(string.utf8)) }
}

/// Last-chance capture of uncaught Objective-C exceptions. Swift traps and
/// signals are left to the system crash reporter (`DiagnosticReports/*.ips`),
/// which the diagnostic bundle collects.
public enum DiagnosticCrashCapture {
    nonisolated(unsafe) private static var previous: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) private static var installed = false

    public static func install() {
        guard !installed else { return }
        installed = true
        previous = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(64).joined(separator: "\n")
            DiagnosticLog.shared.log(.fault, "crash",
                                     "未捕获异常 \(exception.name.rawValue)：\(exception.reason ?? "unknown")\n\(stack)")
            DiagnosticLog.shared.flush()
            DiagnosticCrashCapture.previous?(exception)
        }
    }
}
