import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Keep keyboard focus independent from the order in which the user checked items.
struct OrderedHistorySelection {
    private(set) var ids: [UUID] = []
    private(set) var members: Set<UUID> = []

    // Only the suffix added by the current Shift gesture changes as its end moves.
    private var range: (anchor: UUID, prefixCount: Int)?

    mutating func endRange() { range = nil }

    mutating func extend(in visible: [UUID], from focus: UUID?, to target: UUID) {
        guard let end = visible.firstIndex(of: target) else { return }
        let start = (range?.anchor ?? focus).flatMap { visible.firstIndex(of: $0) } ?? end
        let prefixCount = range?.prefixCount ?? ids.count
        while ids.count > prefixCount { members.remove(ids.removeLast()) }
        for index in stride(from: start, through: end, by: start <= end ? 1 : -1) {
            insert(visible[index])
        }
        range = (visible[start], prefixCount)
    }

    func number(_ id: UUID) -> Int? {
        guard members.contains(id) else { return nil }
        return ids.firstIndex(of: id).map { $0 + 1 }
    }

    mutating func insert(_ id: UUID) {
        endRange()
        if members.insert(id).inserted { ids.append(id) }
    }

    mutating func toggle(_ id: UUID) {
        endRange()
        if members.remove(id) != nil { ids.removeAll { $0 == id } }
        else { insert(id) }
    }

    mutating func retain(_ visible: Set<UUID>) {
        guard !members.isSubset(of: visible) else { return }
        endRange()
        members.formIntersection(visible)
        ids.removeAll { !visible.contains($0) }
    }
}

struct OrderedClipboardError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Materialize the entire selection before touching the system pasteboard.
@MainActor
struct OrderedClipboard {
    private var text = [String]()
    private var rich: NSMutableAttributedString?
    private var files = [URL]()
    private var size = 0
    private static let limit = 32 * 1024 * 1024

    mutating func append(files urls: [URL]) throws {
        guard rich == nil, text.isEmpty, !urls.isEmpty else { throw Self.fileError }
        files.append(contentsOf: urls)
    }

    static var fileError: OrderedClipboardError {
        OrderedClipboardError(message: "文件请单独多选，远程文件请先下载到本机。")
    }

    mutating func append(_ payload: MaterializedClipboard) throws {
        guard files.isEmpty else { throw Self.fileError }
        if let data = payload.bytes["public.png"] ?? payload.bytes["public.tiff"] {
            try reserve(data.count)
            let content = rich ?? NSMutableAttributedString(string: text.joined(separator: "\n"))
            if content.length > 0 { content.append(NSAttributedString(string: "\n")) }
            let file = FileWrapper(regularFileWithContents: data)
            let ext = payload.bytes["public.png"] == nil ? "tiff" : "png"
            file.preferredFilename = "Image-\(content.length).\(ext)"
            content.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: file)))
            rich = content
            text.removeAll()
        } else {
            guard let bytes = payload.bytes["public.utf8-plain-text"],
                  let value = String(data: bytes, encoding: .utf8), !value.isEmpty else {
                throw OrderedClipboardError(message: "所选记录缺少完整文本，请单独复制或重新选择。")
            }
            try reserve(bytes.count)
            if let rich { rich.append(NSAttributedString(string: "\n" + value)) }
            else { text.append(value) }
        }
    }

    private mutating func reserve(_ bytes: Int) throws {
        size += bytes + 1
        guard size <= Self.limit else { throw OrderedClipboardError(message: "内容超过 32 MB，请分批选择。") }
    }

    func items() throws -> [NSPasteboardItem] {
        if !files.isEmpty {
            return try files.map { url in
                guard FileManager.default.fileExists(atPath: url.path) else { throw FinderHistoryError.missingOriginal }
                let item = NSPasteboardItem()
                guard item.setString(url.absoluteString, forType: .fileURL) else { throw ClipboardError.publicationFailed }
                return item
            }
        }
        let item = NSPasteboardItem()
        if let rich {
            guard let data = rich.rtfd(from: NSRange(location: 0, length: rich.length), documentAttributes: [:]),
                  item.setData(data, forType: .rtfd) else { throw ClipboardError.publicationFailed }
        } else {
            guard !text.isEmpty, item.setString(text.joined(separator: "\n"), forType: .string) else {
                throw ClipboardError.publicationFailed
            }
        }
        return [item]
    }
}
