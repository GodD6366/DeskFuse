import Darwin
import Foundation

public struct CLICallCaller: Codable, Sendable, Equatable {
    public let pid: Int32
    public let processName: String
    public let parentProcessName: String?
    public let displayLabel: String

    public init(pid: Int32, processName: String, parentProcessName: String?, displayLabel: String) {
        self.pid = pid
        self.processName = processName
        self.parentProcessName = parentProcessName
        self.displayLabel = displayLabel
    }
}

public struct CLIRequestContext: Sendable, Equatable {
    public let source: CLICallRecord.Source
    public let caller: CLICallCaller?

    public init(source: CLICallRecord.Source = .cli, caller: CLICallCaller? = nil) {
        self.source = source
        self.caller = caller
    }
}

public struct CLICallRecord: Codable, Sendable, Equatable, Identifiable {
    public enum Source: String, Codable, Sendable, Equatable {
        case mcp
        case cli
    }

    public enum Category: String, Codable, Sendable, Equatable {
        case clipboard
        case files
        case share
        case system
    }

    public let id: UUID
    public let timestampMs: Int64
    public let durationMs: Int
    public let source: Source
    public let command: String
    public let category: Category
    public let summary: String
    public let ok: Bool
    public let errorCode: CLIErrorCode?
    public let errorMessage: String?
    public let caller: CLICallCaller?

    public init(
        id: UUID = UUID(),
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        durationMs: Int,
        source: Source = .cli,
        command: String,
        category: Category,
        summary: String,
        ok: Bool,
        errorCode: CLIErrorCode? = nil,
        errorMessage: String? = nil,
        caller: CLICallCaller? = nil
    ) {
        self.id = id
        self.timestampMs = timestampMs
        self.durationMs = max(0, durationMs)
        self.source = source
        self.command = command
        self.category = category
        self.summary = summary
        self.ok = ok
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.caller = caller
    }
}

public enum CLICallerResolver {
    public static func resolve(clientFD: Int32) -> CLICallCaller? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard Darwin.getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else {
            return nil
        }
        return resolve(pid: pid)
    }

    public static func resolve(pid: pid_t) -> CLICallCaller? {
        guard pid > 0 else { return nil }
        let processName = Self.processName(for: pid) ?? "pid:\(pid)"
        var chain: [String] = [processName]
        var cursor = pid
        var immediateParent: String?

        for depth in 0..<5 {
            guard let ppid = Self.parentPID(for: cursor), ppid > 1, ppid != cursor else { break }
            if let name = Self.processName(for: ppid) {
                if depth == 0 {
                    immediateParent = name
                }
                chain.append(name)
            }
            cursor = ppid
        }

        let displayLabel = inferDisplayLabel(processName: processName, parentName: immediateParent, ancestry: chain)
        return CLICallCaller(
            pid: pid,
            processName: processName,
            parentProcessName: immediateParent,
            displayLabel: displayLabel
        )
    }

    public static func inferDisplayLabel(processName: String, parentName: String?, ancestry: [String]) -> String {
        let normalized = ancestry.map { $0.lowercased() }
        for name in normalized {
            if name.contains("claude") { return "Claude Code" }
            if name.contains("codex") { return "Codex" }
            if name.contains("cursor") { return "Cursor" }
            if name.contains("windsurf") { return "Windsurf" }
            if name.contains("cindy") { return "Cindy" }
            if name.contains("antigravity") || name == "agy" { return "Antigravity" }
        }
        if let parentName, !parentName.isEmpty, parentName.lowercased() != processName.lowercased() {
            let lowerParent = parentName.lowercased()
            if ["zsh", "bash", "sh", "fish", "tmux", "terminal", "iterm2", "ghostty", "warp"].contains(lowerParent) {
                return "终端 (\(parentName))"
            }
            return parentName
        }
        return processName
    }

    private static func processName(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let raw = buffer.withUnsafeBufferPointer { ptr -> String in
            let bytes = ptr.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        let name = URL(fileURLWithPath: raw).lastPathComponent
        return name.isEmpty ? nil : name
    }

    private static func parentPID(for pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard written == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}
