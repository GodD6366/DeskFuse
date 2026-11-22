import Foundation

public struct NativeMaintenanceToolResult: Sendable {
    public let status: Int32
    public let output: Data
    public let diagnostic: String
}

public enum NativeMaintenanceToolError: LocalizedError {
    case outputLimit
    public var errorDescription: String? { "维护工具输出超过 2 MiB，未将截断输出当作成功；请检查事务状态和日志。" }
}

/// Explicit user actions only. Drains both pipes concurrently with fixed memory
/// limits. A write transaction is never killed on UI task cancellation: its
/// receipt/journal, rather than an interrupted pipe, determines the result.
public enum NativeMaintenanceTool {
    @concurrent public static func run(executable: URL, arguments: [String]) async throws -> NativeMaintenanceToolResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do { try process.run() }
        catch {
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            throw error
        }
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        async let stdout = drain(output.fileHandleForReading)
        async let stderr = drain(errors.fileHandleForReading)
        process.waitUntilExit()
        let (out, err) = try await (stdout, stderr)
        guard !out.overflow, !err.overflow else { throw NativeMaintenanceToolError.outputLimit }
        return NativeMaintenanceToolResult(status: process.terminationStatus, output: out.data,
            diagnostic: String(decoding: err.data, as: UTF8.self))
    }

    @concurrent private static func drain(_ handle: FileHandle) async throws -> (data: Data, overflow: Bool) {
        defer { try? handle.close() }
        var data = Data(), overflow = false
        let limit = 2 * 1024 * 1024
        while let bytes = try handle.read(upToCount: 16 * 1024), !bytes.isEmpty {
            let room = limit - data.count
            data.append(bytes.prefix(room))
            if bytes.count > room { overflow = true }
        }
        return (data, overflow)
    }

    public static func shellWord(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Uses the OS authorization dialog; credentials are never read by the App.
    /// All command words are single-quoted before the AppleScript string is encoded.
    public static func administratorArguments(executable: URL, arguments: [String]) throws -> [String] {
        let command = ([executable.path] + arguments).map(shellWord).joined(separator: " ")
        // AppleScript strings accept escaped quotes and backslashes. Reject
        // controls rather than embedding source lines from a selected path.
        guard !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return ["-e", "do shell script \"\(literal)\" with administrator privileges"]
    }
}
