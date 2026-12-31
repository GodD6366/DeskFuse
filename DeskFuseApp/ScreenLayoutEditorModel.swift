import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class ScreenLayoutEditorModel: ObservableObject {
    let store: ScreenLayoutStore
    var didSave: ((ScreenLayout) -> Void)?

    @Published private(set) var layout: ScreenLayout?
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var error: String? {
        didSet { DFLog.change("screen-layout", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published private(set) var unavailable: Set<ScreenLayoutDisplayKey> = []
    @Published private(set) var deviceNames: [String: String] = [:]
    @Published var selected: ScreenLayoutDisplayKey? {
        didSet {
            guard oldValue != selected else { return }
            syncFields()
        }
    }
    @Published var x = ""
    @Published var y = ""
    @Published var width = ""
    @Published var height = ""

    init(store: ScreenLayoutStore, layout: ScreenLayout? = nil,
         unavailable: Set<ScreenLayoutDisplayKey> = [], deviceNames: [String: String] = [:]) {
        self.store = store
        self.unavailable = unavailable
        self.deviceNames = deviceNames
        apply(layout)
    }

    var filePath: String { store.fileURL.path }

    var selectedDisplay: ScreenLayoutDisplay? {
        guard let layout, let selected else { return nil }
        return layout.display(selected)
    }

    var selectedSeams: [ScreenLayoutSeam] {
        guard let layout, let selected else { return [] }
        return layout.seams(from: selected)
    }

    var neighborCount: Int {
        Set(selectedSeams.map(\.target)).count
    }

    var canEdit: Bool { selectedDisplay != nil && !busy }

    func setUnavailable(_ keys: Set<ScreenLayoutDisplayKey>) {
        unavailable = keys
    }

    func deviceLabel(for display: ScreenLayoutDisplay) -> String {
        if display.isLocal { return "本机" }
        return deviceNames[display.key.deviceFingerprint]
            ?? String(display.key.deviceFingerprint.prefix(8))
    }

    func apply(_ layout: ScreenLayout?) {
        self.layout = layout
        if let selected, layout?.display(selected) == nil {
            self.selected = nil
        }
        if selected == nil {
            selected = layout?.localDisplays.first?.key ?? layout?.displays.first?.key
        }
        syncFields()
    }

    func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let stored = try await store.load() {
                apply(stored)
                status = "已从磁盘载入。"
                error = nil
            } else {
                status = "磁盘上还没有保存的布局。"
                error = nil
            }
        } catch {
            self.error = NativeScreenLayout.message(for: error)
        }
    }

    func save() async {
        guard !busy, layout != nil else { return }
        if let display = selectedDisplay,
           x != String(display.frame.x) || y != String(display.frame.y)
            || width != String(display.frame.width) || height != String(display.frame.height) {
            guard applyEdits() else { return }
        }
        guard let layout else { return }
        busy = true
        defer { busy = false }
        do {
            let now = UInt64(max(1, Int64(Date().timeIntervalSince1970 * 1000)))
            let updated = try layout.updatingDisplays(layout.displays, revision: max(now, layout.revision &+ 1))
            try await store.save(updated)
            apply(updated)
            didSave?(updated)
            status = "已保存到 \(filePath)。"
            error = nil
        } catch {
            self.error = NativeScreenLayout.message(for: error)
        }
    }

    @discardableResult
    func applyEdits() -> Bool {
        guard let layout, let selected else {
            error = "请先选择一台显示器。"
            return false
        }
        guard let parsedX = number(x), let parsedY = number(y),
              let parsedWidth = number(width), let parsedHeight = number(height) else {
            error = "坐标和宽高必须是数字。"
            return false
        }
        do {
            let frame = try ScreenLayoutRect(
                x: parsedX,
                y: parsedY,
                width: parsedWidth,
                height: parsedHeight
            )
            let next = try layout.replacingFrame(of: selected, with: frame)
            self.layout = next
            syncFields()
            status = selectedDisplay?.isLocal == true
                ? "已应用到草稿；本机屏幕坐标只影响布局几何，不改变 macOS 排列。"
                : "已应用到草稿，尚未保存。"
            error = nil
            return true
        } catch {
            self.error = NativeScreenLayout.message(for: error)
            return false
        }
    }

    func revertFields() {
        syncFields()
        error = nil
    }

    private func syncFields() {
        guard let display = selectedDisplay else {
            x = ""
            y = ""
            width = ""
            height = ""
            return
        }
        x = String(display.frame.x)
        y = String(display.frame.y)
        width = String(display.frame.width)
        height = String(display.frame.height)
    }

    private func number(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }
}
