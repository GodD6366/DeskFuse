import AppKit
import ApplicationServices
import DeskFuseCore
import OSAKit

public struct FinderPasteMarker: Equatable, Sendable {
    public static let bundleID = "com.apple.finder"
    public static let pasteboardType = "cc.godd.deskfuse.remote-files"
    private static let nsType = NSPasteboard.PasteboardType(pasteboardType)
    public let id: UUID
    public let changeCount: Int

    public init(id: UUID, changeCount: Int) {
        self.id = id; self.changeCount = changeCount
    }

    public func shouldIntercept(frontmost: String?, changeCount: Int, marker: UUID?, online: Bool) -> Bool {
        frontmost == Self.bundleID && changeCount == self.changeCount && marker == id && online
    }

    @MainActor
    public static func writePlaceholder(to board: NSPasteboard) -> Self? {
        let id = UUID()
        let item = NSPasteboardItem()
        guard item.setString(id.uuidString, forType: nsType) else { return nil }
        board.prepareLocalContents()
        guard board.writeObjects([item]) else { return nil }
        return Self(id: id, changeCount: board.changeCount)
    }

    @MainActor
    public static func readPlaceholder(from board: NSPasteboard) -> UUID? {
        board.string(forType: nsType).flatMap(UUID.init(uuidString:))
    }
}

public enum FinderPasteFailure: LocalizedError, Equatable {
    case automationDenied, cancelled, invalidDestination, finderNotFrontmost, finderTimedOut
    case finderEditing, finderSearch
    case offline, withdrawn, transfer(String)

    public var errorDescription: String? {
        switch self {
        case .automationDenied: "请在系统设置 → 隐私与安全性 → 自动化中允许 DeskFuse 控制 Finder，再让对方重新复制；也可到「剪贴板」页点「下载并复制」。"
        case .cancelled: "已取消，未向 Finder 文件夹写入文件。"
        case .invalidDestination: "无法在当前位置保存文件。请在 Finder 打开可写入的本地文件夹，或到「剪贴板」页点「下载并复制」。"
        case .finderNotFrontmost: "Finder 已不在前台。请回到目标文件夹重新粘贴。"
        case .finderTimedOut: "Finder 未及时响应。请在目标文件夹重试，或到「剪贴板」页点「下载并复制」。"
        case .finderEditing: "Finder 正在编辑文字或显示对话框。请结束编辑后，在目标文件夹重新粘贴。"
        case .finderSearch: "Finder 正在显示搜索结果。请先打开要保存文件的文件夹，再粘贴。"
        case .offline: "对端已离线或已暂停剪贴板同步。请恢复连接和同步后，让对方重新复制文件。"
        case .withdrawn: "这批文件已不可用。请让对方重新复制，或用「局域网传输」发送。"
        case let .transfer(reason): reason
        }
    }

    @MainActor
    public static func message(_ error: any Error) -> String {
        if error is CancellationError { return Self.cancelled.localizedDescription }
        if let failure = error as? Self { return failure.localizedDescription }
        if let failure = error as? POSIXError, [.EACCES, .EPERM, .EROFS, .ENOENT, .ENOTDIR].contains(failure.code) {
            return Self.invalidDestination.localizedDescription
        }
        if error as? TransferError == .unsafeFile { return "无法安全读取或保存这批文件。不支持符号链接或特殊文件，请检查后重试。" }
        if error as? TransferError == .insufficientDiskSpace { return "可用磁盘空间不足，无法粘贴文件。请释放空间后重试。" }
        return TransferConnection.recovery(error)
    }
}

public enum FinderPasteDestination {
    private static let queue = DispatchQueue(label: "cc.godd.deskfuse.finder-paste")

    @MainActor
    public static func currentDirectory() async throws -> URL {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == FinderPasteMarker.bundleID else {
            throw FinderPasteFailure.finderNotFrontmost
        }
        let pid = app.processIdentifier
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try query(pid: pid) }) }
        }
    }

    private static func query(pid: pid_t) throws -> URL {
        try checkFinderContext(pid: pid)
        guard let language = OSALanguage(forName: "AppleScript") else { throw FinderPasteFailure.invalidDestination }
        let script = OSAScript(source: """
            with timeout of 8 seconds
                tell application id "com.apple.finder"
                    if not frontmost then return {1, ""}
                    if (count of Finder windows) > 0 then
                        set destination to target of front Finder window as alias
                    else
                        set destination to insertion location as alias
                    end if
                    return {0, POSIX path of destination}
                end tell
            end timeout
            """, from: nil, languageInstance: OSALanguageInstance(language: language), using: [])
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            switch (error[OSAScriptErrorNumber] as? NSNumber)?.intValue {
            case -1743: throw FinderPasteFailure.automationDenied
            case -128: throw FinderPasteFailure.cancelled
            case -1712: throw FinderPasteFailure.finderTimedOut
            default: throw FinderPasteFailure.invalidDestination
            }
        }
        if result?.atIndex(1)?.int32Value == 1 { throw FinderPasteFailure.finderNotFrontmost }
        guard let path = result?.atIndex(2)?.stringValue, path.hasPrefix("/") else { throw FinderPasteFailure.invalidDestination }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    private static func checkFinderContext(pid: pid_t) throws {
        let app = AXUIElementCreateApplication(pid)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let focused = try element(attribute(kAXFocusedUIElementAttribute, of: app))
        if let focused, let role = try attribute(kAXRoleAttribute, of: focused) as? String,
           ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) {
            throw FinderPasteFailure.finderEditing
        }
        guard let window = try element(attribute(kAXFocusedWindowAttribute, of: app)) else {
            if let focused, try attribute(kAXSubroleAttribute, of: focused) as? String == "AXDesktop" { return }
            throw FinderPasteFailure.invalidDestination
        }
        if try attribute(kAXSubroleAttribute, of: window) as? String == "AXDialog" { throw FinderPasteFailure.finderEditing }
        var pending = [window]
        var inspected = 0
        let navigation = ["AXWindow", "AXToolbar", "AXGroup", "AXSplitGroup", "AXLayoutArea", "AXUnknown"]
        let content = ["AXScrollArea", "AXOutline", "AXTable", "AXList", "AXBrowser"]
        while let node = pending.popLast() {
            guard ContinuousClock.now < deadline else { throw FinderPasteFailure.finderTimedOut }
            inspected += 1
            guard inspected <= 192 else { throw FinderPasteFailure.invalidDestination }
            let role = try attribute(kAXRoleAttribute, of: node) as? String ?? ""
            if role == "AXSearchField" || (role == "AXTextField" && (try? attribute(kAXSubroleAttribute, of: node)) as? String == "AXSearchField") {
                let value = try attribute(kAXValueAttribute, of: node) as? String
                if value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true { throw FinderPasteFailure.finderSearch }
            }
            guard navigation.contains(role) || content.contains(role) else { continue }
            for key in [kAXIdentifierAttribute, kAXDescriptionAttribute] {
                let value = ((try? attribute(key, of: node)) as? String ?? "").lowercased()
                if ["searchresults", "search-results", "search_results", "search results"].contains(where: { value.contains($0) }) {
                    throw FinderPasteFailure.finderSearch
                }
            }
            if navigation.contains(role) {
                let children = try attribute(kAXChildrenAttribute, of: node) as? [AXUIElement] ?? []
                guard children.count + inspected + pending.count <= 192 else { throw FinderPasteFailure.invalidDestination }
                pending.append(contentsOf: children)
            }
        }
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func attribute(_ key: String, of element: AXUIElement) throws -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.1)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        case .cannotComplete: throw FinderPasteFailure.finderTimedOut
        default: throw FinderPasteFailure.invalidDestination
        }
    }
}

public enum FinderPasteWorkflow {
    public enum Outcome: Equatable, Sendable { case delivered, useManualCopy }

    @MainActor
    public static func run(resolve: @MainActor () async throws -> URL,
                           deliver: @MainActor (URL) async throws -> Void) async throws -> Outcome {
        try Task.checkCancellation()
        let target: URL
        do { target = try await resolve() }
        catch FinderPasteFailure.automationDenied {
            try Task.checkCancellation()
            return .useManualCopy
        }
        try Task.checkCancellation()
        try await deliver(target)
        return .delivered
    }
}
