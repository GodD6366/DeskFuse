import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
enum DeskFuseSupport {
    static weak var devices: DevicesModel?

    static func feedback(error: String? = nil) {
        var components = URLComponents(string: "https://github.com/GodD6366/DeskFuse/issues/new")
        let summary = devices?.diagnostics(includeDetails: false) ?? environment(includePID: false) + "\n" + permissionSummary
        let prompt = error == nil ? "" : "\n请描述看到的错误提示。\n"
        components?.queryItems = [URLQueryItem(name: "body", value: "问题描述：\n\n\(prompt)\n诊断摘要：\n\(summary)")]
        if let url = components?.url { NSWorkspace.shared.open(url) }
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
        copy(deviceReport + "\n" + historyReport)
    }

    @discardableResult
    static func copy(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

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
