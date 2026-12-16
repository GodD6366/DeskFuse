import DeskFuseCore
import Foundation
import UniformTypeIdentifiers

public enum HistoryCardKind: String, Equatable, Sendable {
    case image, code, link, rich, text, file

    public static func classify(_ entry: HistoryEntry) -> HistoryCardKind {
        if entry.formats.contains(FinderHistoryReference.format) { return .file }
        if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") {
            return .image
        }
        let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if linkURL(in: trimmed) != nil {
            return .link
        }
        if looksLikeCode(trimmed) {
            return .code
        }
        if entry.formats.contains("public.rtf") || entry.formats.contains("public.html") {
            return .rich
        }
        return .text
    }

    public static func linkURL(in text: String) -> URL? {
        guard !text.isEmpty,
              !text.contains(where: \.isWhitespace),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    public static func linkParts(in text: String) -> (host: String, path: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = linkURL(in: trimmed), let host = url.host else { return nil }
        let rawPath = url.path.removingPercentEncoding ?? url.path
        let path = rawPath == "/" ? "" : rawPath
        return (host, path)
    }

    /// Conservative code/JSON heuristic matching v1 `ClipboardCardKind.looksLikeCode`,
    /// bounded to a short prefix to avoid splitting 16 KiB previews on every layout pass.
    public static func looksLikeCode(_ text: String) -> Bool {
        let sample = text.utf8.count > 1024 ? String(text.prefix(1024)) : text
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count >= 24 else { return false }
        var lineCount = 0
        var firstLine: Substring?
        var keyValueLines = 0
        var indentedLines = 0
        var hasColon = false
        var hasEquals = false
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            lineCount += 1
            if firstLine == nil { firstLine = line }
            if !hasColon && line.contains(":") { hasColon = true }
            if !hasEquals && line.contains("=") { hasEquals = true }
            let trimmedLine = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmedLine.hasPrefix("\"") && trimmedLine.contains("\":") {
                keyValueLines += 1
            }
            if line.hasPrefix("    ") || line.hasPrefix("\t") {
                indentedLines += 1
            }
            if lineCount >= 32 { break }
        }
        guard lineCount >= 2 else { return false }
        if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) && hasColon {
            return true
        }
        let first = (firstLine ?? "").drop(while: { $0 == " " || $0 == "\t" })
        let keywords = [
            "func ", "def ", "import ", "class ", "struct ", "enum ", "return ",
            "const ", "let ", "var ", "function ", "#include", "public ", "private ",
            "if let ", "for (", "await ",
        ]
        if keywords.contains(where: { first.hasPrefix($0) }) { return true }
        if keyValueLines >= 2 { return true }
        return indentedLines >= 2 && hasEquals
    }

    public var label: String {
        switch self {
        case .image: "图片"
        case .code: "代码"
        case .link: "链接"
        case .rich: "富文本"
        case .text: "文本"
        case .file: "文件"
        }
    }

    public var paletteKey: String {
        switch self {
        case .image: "image"
        case .code: "text"
        case .link: "link"
        case .rich: "rich"
        case .text: "text"
        case .file: "file"
        }
    }
}

/// Shortest-column-first waterfall balancer matching v1 `ClipboardMasonryLayout`.
public enum HistoryMasonryLayout {
    private struct CacheKey: Equatable {
        let panel: Bool
        let columnCount: Int
        let count: Int
        let digest: Int
    }

    private final class LayoutCache: @unchecked Sendable {
        static let shared = LayoutCache()
        private let lock = NSLock()
        private var standardKey: CacheKey?
        private var standardEntries: [HistoryEntry] = []
        private var standardResult: [[HistoryEntry]] = []
        private var panelKey: CacheKey?
        private var panelEntries: [HistoryEntry] = []
        private var panelResult: [[HistoryEntry]] = []

        private static func entriesMatch(_ lhs: [HistoryEntry], _ rhs: [HistoryEntry]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            for i in lhs.indices {
                let a = lhs[i], b = rhs[i]
                if a.id != b.id || a.lastUsedMilliseconds != b.lastUsedMilliseconds || a.title != b.title
                    || a.preview != b.preview || a.favorite != b.favorite || a.availability != b.availability
                    || a.formats != b.formats || a.listIDs != b.listIDs || a.recognizedPreview != b.recognizedPreview
                    || a.sourceAppID != b.sourceAppID {
                    return false
                }
            }
            return true
        }

        func lookup(panel: Bool, entries: [HistoryEntry], columnCount: Int, compute: () -> [[HistoryEntry]]) -> [[HistoryEntry]] {
            var hasher = Hasher()
            hasher.combine(columnCount)
            hasher.combine(entries.count)
            for entry in entries {
                hasher.combine(entry.id)
                hasher.combine(entry.lastUsedMilliseconds)
                hasher.combine(entry.title)
                hasher.combine(entry.preview.utf8.count)
            }
            let key = CacheKey(panel: panel, columnCount: columnCount, count: entries.count, digest: hasher.finalize())
            lock.lock()
            if panel {
                if panelKey == key, Self.entriesMatch(panelEntries, entries) {
                    let result = panelResult
                    lock.unlock()
                    return result
                }
            } else {
                if standardKey == key, Self.entriesMatch(standardEntries, entries) {
                    let result = standardResult
                    lock.unlock()
                    return result
                }
            }
            lock.unlock()

            let computed = compute()
            lock.lock()
            if panel {
                panelKey = key
                panelEntries = entries
                panelResult = computed
            } else {
                standardKey = key
                standardEntries = entries
                standardResult = computed
            }
            lock.unlock()
            return computed
        }
    }

    public static func columns(for entries: [HistoryEntry], columnCount: Int) -> [[HistoryEntry]] {
        let count = max(1, columnCount)
        return LayoutCache.shared.lookup(panel: false, entries: entries, columnCount: count) {
            var cols = Array(repeating: [HistoryEntry](), count: count)
            var heights = Array(repeating: Double.zero, count: count)

            for entry in entries {
                let target = heights.indices.min { lhs, rhs in
                    if heights[lhs] == heights[rhs] { return lhs < rhs }
                    return heights[lhs] < heights[rhs]
                } ?? 0
                cols[target].append(entry)
                heights[target] += estimatedHeight(entry) + 10
            }
            return cols
        }
    }

    public static func estimatedHeight(_ entry: HistoryEntry) -> Double {
        let hasCustomTitle = entry.title.contains(where: { !$0.isWhitespace })
        let titleBonus = hasCustomTitle ? 28.0 : 0.0
        switch HistoryCardKind.classify(entry) {
        case .image:
            return 156 + titleBonus
        case .link:
            return 92 + titleBonus
        case .code:
            var newlines = 0
            for byte in entry.preview.utf8.prefix(512) where byte == 0x0A {
                newlines += 1
                if newlines >= 3 { break }
            }
            let lines = min(4, max(2, newlines + 1))
            return 78 + Double(lines) * 16 + titleBonus
        case .rich, .text, .file:
            let approxChars = entry.preview.utf8.count > 120 ? 120 : entry.preview.count
            let lines = min(4, max(1, (approxChars + 24) / 28))
            return 64 + Double(lines) * 18 + titleBonus
        }
    }

    /// Chinese relative timestamp matching v1 `ClipboardDockCard.relativeTime`,
    /// independent of macOS system locale.
    public static func relativeChineseTime(milliseconds: Int64, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        if seconds < 3_600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3_600)) 小时前" }
        if seconds < 172_800 { return "昨天" }
        if seconds < 2_592_000 { return "\(Int(seconds / 86_400)) 天前" }
        return date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day())
    }

    /// Shared by the floating panel's grid, column balancing and arrow navigation.
    public static let panelSpacing = 9.0

    /// Shortest-column-first balancer for the floating panel's 2-column grid.
    public static func panelColumns(for entries: [HistoryEntry], columnCount: Int) -> [[HistoryEntry]] {
        let count = max(1, columnCount)
        return LayoutCache.shared.lookup(panel: true, entries: entries, columnCount: count) {
            var cols = Array(repeating: [HistoryEntry](), count: count)
            var heights = Array(repeating: Double.zero, count: count)

            for entry in entries {
                let target = heights.indices.min { lhs, rhs in
                    if heights[lhs] == heights[rhs] { return lhs < rhs }
                    return heights[lhs] < heights[rhs]
                } ?? 0
                cols[target].append(entry)
                heights[target] += panelEstimatedHeight(entry) + panelSpacing
            }
            return cols
        }
    }

    public static func panelEstimatedHeight(_ entry: HistoryEntry) -> Double {
        let hasTitle = entry.title.contains(where: { !$0.isWhitespace })
        let titleHeader = hasTitle ? 34.0 : 0.0
        if hasImage(entry) || isImageFile(entry) {
            return 128 + titleHeader
        }
        let approxChars = entry.preview.utf8.count > 160 ? 160 : entry.preview.count
        let lines = min(4, max(1, approxChars / 36))
        return 70 + Double(lines) * 18 + titleHeader
    }

    public static func hasImage(_ entry: HistoryEntry) -> Bool {
        entry.formats.contains("public.png") || entry.formats.contains("public.tiff")
    }

    /// 以文件形式复制的单张图片（如截图工具），卡片显示缩略图而非文件名；多文件预览用「、」连接。
    public static func isImageFile(_ entry: HistoryEntry) -> Bool {
        guard entry.formats.contains(FinderHistoryReference.format), !entry.preview.contains("、") else { return false }
        let ext = (entry.preview as NSString).pathExtension
        return !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .image) == true
    }

    /// Display title matching v1 `HistoryItem.clipboardTitle`.
    public static func panelClipboardTitle(_ entry: HistoryEntry) -> String {
        let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let image = hasImage(entry)
        if image && ["", "图像", "图片"].contains(trimmed) {
            return "剪贴板图片"
        }
        if let url = HistoryCardKind.linkURL(in: trimmed), let host = url.host {
            let path = url.path.removingPercentEncoding ?? url.path
            return String((host + (path == "/" ? "" : path)).prefix(160))
        }
        if !trimmed.isEmpty {
            return String(trimmed.prefix(160))
        }
        return image ? "剪贴板图片" : "剪贴板文字"
    }

    /// Chinese size string matching v1 `ClipboardDockCard.Kind.sizeLabel`.
    public static func chineseSizeLabel(_ bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1_000 { return "\(bytes) 字节" }
        let units: [(String, Double)] = [("KB", 1_000), ("MB", 1_000_000), ("GB", 1_000_000_000)]
        var chosen = units[0]
        for unit in units where Double(bytes) >= unit.1 { chosen = unit }
        let value = Double(bytes) / chosen.1
        let text = value >= 100
            ? String(format: "%.0f", value)
            : String(format: "%.1f", value).replacingOccurrences(of: ".0", with: "")
        return "\(text) \(chosen.0)"
    }

    /// Footer metadata pill label matching v1 `ClipboardDockCard.Kind.metaLabel`.
    public static func dockMetaLabel(for entry: HistoryEntry) -> String {
        if entry.formats.contains(FinderHistoryReference.format) { return "文件" }
        if hasImage(entry) {
            return entry.byteCount > 0 ? chineseSizeLabel(entry.byteCount) : "图片"
        }
        let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if HistoryCardKind.linkURL(in: trimmed) != nil {
            return "URL"
        }
        let preview = entry.preview
        if !preview.isEmpty {
            if entry.textByteCount == 0 || preview.utf8.count == entry.textByteCount {
                return "\(preview.count) 字符"
            }
        }
        if entry.textByteCount > 0 {
            return chineseSizeLabel(entry.textByteCount)
        }
        if entry.byteCount > 0 {
            return chineseSizeLabel(entry.byteCount)
        }
        return preview.isEmpty ? "" : "\(preview.count) 字符"
    }

    /// Whether the popup card's context menu should show "预览", matching v1 `ClipboardPreviewPolicy`.
    public static func shouldPreview(_ entry: HistoryEntry, gridPresentation: Bool) -> Bool {
        if hasImage(entry) { return true }
        let preview = entry.preview
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if preview.count >= 160 { return true }
        let lines = preview.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if gridPresentation {
            return lines.count > 8
        }
        return lines.count > 1 || preview.count > 28
    }
}

/// Spatial 4-direction arrow navigation across masonry columns matching v1 `ClipboardMasonryNavigation`.
public enum HistoryMasonryNavigation {
    public enum Direction: Equatable, Sendable {
        case left, right, up, down
    }

    private struct Position {
        let id: UUID
        let column: Int
        let centerY: Double
    }

    public static func target(
        entries: [HistoryEntry],
        selected: UUID?,
        columnCount: Int,
        direction: Direction,
        panel: Bool = true
    ) -> UUID? {
        let cols = panel
            ? HistoryMasonryLayout.panelColumns(for: entries, columnCount: columnCount)
            : HistoryMasonryLayout.columns(for: entries, columnCount: columnCount)
        var allPositions: [Position] = []
        for (columnIndex, column) in cols.enumerated() {
            var currentY = 0.0
            for entry in column {
                let height = panel ? HistoryMasonryLayout.panelEstimatedHeight(entry) : HistoryMasonryLayout.estimatedHeight(entry)
                allPositions.append(Position(id: entry.id, column: columnIndex, centerY: currentY + height / 2))
                currentY += height + (panel ? HistoryMasonryLayout.panelSpacing : 10)
            }
        }
        guard let selected, let current = allPositions.first(where: { $0.id == selected }) else {
            return entries.first?.id
        }

        switch direction {
        case .left, .right:
            let targetColumn = direction == .left ? current.column - 1 : current.column + 1
            guard cols.indices.contains(targetColumn) else { return nil }
            return allPositions
                .filter { $0.column == targetColumn }
                .min { abs($0.centerY - current.centerY) < abs($1.centerY - current.centerY) }?
                .id
        case .up, .down:
            let sameColumn = allPositions.filter { $0.column == current.column }
            let inDirection: (Position) -> Bool = { pos in
                direction == .up ? pos.centerY < current.centerY : pos.centerY > current.centerY
            }
            return sameColumn
                .filter(inDirection)
                .min { abs($0.centerY - current.centerY) < abs($1.centerY - current.centerY) }?
                .id
        }
    }
}
