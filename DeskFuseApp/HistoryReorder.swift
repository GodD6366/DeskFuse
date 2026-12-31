import AppKit
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

/// Keep the clipboard payload off the drag pasteboard, even for remote entries.
private struct HistoryDragItem: Codable, Transferable {
    let id: UUID
    private static let contentType = UTType(exportedAs: "com.deskfuse.history-item")

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: contentType)
            .visibility(.ownProcess)
    }
}

private struct HistoryReorder: ViewModifier {
    let id: UUID
    let move: @MainActor (UUID, UUID, Bool) -> Bool
    @State private var targeted = false
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .draggable(HistoryDragItem(id: id))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .dropDestination(for: HistoryDragItem.self) { items, point in
                guard let item = items.first, items.count == 1 else { return false }
                return move(item.id, id, point.y > height / 2)
            } isTargeted: { targeted = $0 }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: DFRadius.row)
                        .strokeBorder(DFPalette.accent, lineWidth: DFMetrics.selectionStroke)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func historyReorder(_ id: UUID,
                        move: @escaping @MainActor (UUID, UUID, Bool) -> Bool) -> some View {
        modifier(HistoryReorder(id: id, move: move))
    }
}

enum DockRail {
    static let cardWidth: CGFloat = 252
    static let spacing: CGFloat = 10
    static let inset: CGFloat = 14
    static let step = cardWidth + spacing
}

/// Track a local card move in the scroll content's coordinates, without opening a drag session.
@MainActor
final class HistoryDockReorder: ObservableObject {
    struct Drag {
        let source: Int
        let destination: Int
        let offset: CGFloat
    }

    weak var rail: NSView?
    private var press: (id: UUID, index: Int, x: CGFloat)?
    var isTracking: Bool { press != nil }
    @Published private(set) var drag: Drag?

    func begin(_ event: NSEvent, rows: [HistoryEntry]) {
        cancel()
        guard rows.count > 1, !event.modifierFlags.contains(.control),
              let rail, rail.window === event.window else { return }
        let point = rail.convert(event.locationInWindow, from: nil)
        let x = point.x - DockRail.inset
        guard rail.visibleRect.contains(point), x >= 0,
              x.truncatingRemainder(dividingBy: DockRail.step) < DockRail.cardWidth else { return }
        let index = Int(x / DockRail.step)
        guard rows.indices.contains(index) else { return }
        press = (rows[index].id, index, point.x)
    }

    func update(_ event: NSEvent, count: Int) {
        guard let press, let rail, count > 1 else { return }
        var point = rail.convert(event.locationInWindow, from: nil)
        guard drag != nil || abs(point.x - press.x) >= 5 else { return }
        let visible = rail.visibleRect
        if event.type == .leftMouseDragged, visible.contains(point), let scroll = rail.enclosingScrollView {
            let step: CGFloat = point.x < visible.minX + 30 ? -16 : (point.x > visible.maxX - 30 ? 16 : 0)
            if step != 0 {
                let clip = scroll.contentView
                var bounds = clip.bounds
                bounds.origin.x += step
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(clip)
                point = rail.convert(event.locationInWindow, from: nil)
            }
        }
        let slot = Int((point.x - DockRail.inset + DockRail.spacing / 2) / DockRail.step)
        drag = Drag(source: press.index, destination: min(max(0, slot), count - 1), offset: point.x - press.x)
    }

    func finish(_ event: NSEvent?, rows: [HistoryEntry]) -> Drag? {
        defer { cancel() }
        guard let event, let press, drag != nil, rows.count > 1, let rail,
              rail.visibleRect.contains(rail.convert(event.locationInWindow, from: nil)),
              rows.indices.contains(press.index), rows[press.index].id == press.id else { return nil }
        update(event, count: rows.count)
        return drag
    }

    func cancel() {
        press = nil
        if drag != nil { drag = nil }
    }
}

struct DockCardMotion: ViewModifier {
    @ObservedObject var reorder: HistoryDockReorder
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shift: CGFloat {
        guard let drag = reorder.drag else { return 0 }
        if drag.source < index && index <= drag.destination { return -DockRail.step }
        if drag.source > index && index >= drag.destination { return DockRail.step }
        return 0
    }

    func body(content: Content) -> some View {
        let moving = reorder.drag?.source == index
        content
            .opacity(moving ? 0.85 : 1)
            .offset(x: moving ? (reorder.drag?.offset ?? 0) : shift)
            .animation(reduceMotion || reorder.drag == nil ? nil : DFMotion.snappy, value: shift)
            .overlay {
                if reorder.drag?.destination == index {
                    RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                        .strokeBorder(DFPalette.accent, lineWidth: DFMetrics.selectionStroke)
                        .allowsHitTesting(false)
                }
            }
            .zIndex(moving ? 1 : 0)
    }
}

extension AppRuntime {
    func moveHistoryEntry(_ source: UUID, relativeTo target: UUID, after: Bool,
                          rows: [HistoryEntry], listID: String?, onFailure: @escaping @MainActor () -> Void) -> Bool {
        guard source != target, let session,
              let start = rows.firstIndex(where: { $0.id == source }),
              let end = rows.firstIndex(where: { $0.id == target }) else { return false }
        let destination = end + (after ? 1 : 0) - (start < end ? 1 : 0)
        guard start != destination else { return false }
        let crossed = rows[min(start, destination)...max(start, destination)].map(\.id)
        Task {
            do {
                try await session.moveHistoryEntry(source, across: crossed, listID: listID)
                historyChanged()
            } catch {
                onFailure()
            }
        }
        return true
    }
}
