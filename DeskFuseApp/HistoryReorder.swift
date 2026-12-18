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
    let axis: Axis
    let move: @MainActor (UUID, UUID, Bool) -> Bool
    @State private var targeted = false
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content
            .draggable(HistoryDragItem(id: id))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .dropDestination(for: HistoryDragItem.self) { items, point in
                guard let item = items.first, items.count == 1 else { return false }
                let after = axis == .horizontal ? point.x > size.width / 2 : point.y > size.height / 2
                return move(item.id, id, after)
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
    func historyReorder(_ id: UUID, axis: Axis = .vertical,
                        move: @escaping @MainActor (UUID, UUID, Bool) -> Bool) -> some View {
        modifier(HistoryReorder(id: id, axis: axis, move: move))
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
