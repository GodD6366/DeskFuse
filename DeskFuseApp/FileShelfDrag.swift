import AppKit
import SwiftUI

struct FileShelfDrag: NSViewRepresentable {
    let urls: [URL]
    let onSelect: () -> Void
    let onSuccess: @MainActor @Sendable ([URL]) -> Void
    let onFailure: @MainActor @Sendable (String) -> Void

    func makeNSView(context: Context) -> FileShelfDragView { FileShelfDragView() }
    func updateNSView(_ view: FileShelfDragView, context: Context) {
        view.urls = urls
        view.onSelect = onSelect
        view.onSuccess = onSuccess
        view.onFailure = onFailure
    }
}

final class FileShelfDragView: NSView, NSDraggingSource {
    var urls: [URL] = []
    var onSelect: () -> Void = {}
    var onSuccess: @MainActor @Sendable ([URL]) -> Void = { _ in }
    var onFailure: @MainActor @Sendable (String) -> Void = { _ in }
    private var promises: [FileShelfPromise] = []

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        onSelect()
        window?.makeKey()
    }

    override func mouseDragged(with event: NSEvent) {
        guard promises.isEmpty, !urls.isEmpty else { return }
        promises = urls.map { FileShelfPromise(source: $0, onSuccess: onSuccess, onFailure: onFailure) }
        let point = convert(event.locationInWindow, from: nil)
        let size = DFMetrics.cardRowHeight
        let items = promises.map { promise in
            let item = NSDraggingItem(pasteboardWriter: promise.provider())
            item.setDraggingFrame(NSRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size),
                                  contents: NSWorkspace.shared.icon(forFile: promise.source.path))
            return item
        }
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .stack
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Expose copy/generic/link (never `.move`) so chat inputs, browsers, terminals, editors,
        // and Finder all accept drops without ever moving or deleting the source file.
        [.copy, .generic, .link]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        for promise in promises { promise.ended(operation) }
        promises = []
    }
}
