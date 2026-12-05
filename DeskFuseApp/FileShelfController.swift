import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Observation
import SwiftUI

@MainActor @Observable
final class FileShelfController: NSObject, NSWindowDelegate {
    private(set) var shelf = NativeFileShelf()
    private(set) var sending = false
    private(set) var message: String?
    @ObservationIgnored private var panel: NSPanel?

    func toggle(runtime: AppRuntime) {
        if panel != nil { close(); return }
        let size = DFMetrics.fileShelfSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "文件暂存抽屉"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = ShelfDropView(rootView: FileShelfView(controller: self, runtime: runtime, devices: runtime.devicesModel()))
        content.onDrop = { [weak self] urls in self?.add(urls) }
        content.registerForDraggedTypes([.fileURL])
        panel.contentView = content
        panel.delegate = self
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) {
            let visible = screen.visibleFrame.insetBy(dx: DFSpace.m, dy: DFSpace.m)
            let frame = panel.frame
            panel.setFrameOrigin(NSPoint(x: max(visible.minX, min(visible.maxX - frame.width, pointer.x + DFSpace.m)),
                                         y: max(visible.minY, min(visible.maxY - frame.height, pointer.y - frame.height))))
        } else {
            panel.center()
        }
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func close() { panel?.close() }
    func windowWillClose(_ notification: Notification) { panel = nil }

    func add(_ urls: [URL]) {
        shelf.add(urls)
        message = nil
    }

    func remove(_ urls: [URL]) {
        shelf.remove(urls)
        message = nil
    }

    func clear() {
        shelf.remove(shelf.urls)
        message = nil
    }

    func send(to session: DevicesPeerSession) async {
        guard !sending else { return }
        sending = true; message = nil
        defer { sending = false }
        do {
            try await shelf.send(using: session.sendFiles)
        } catch NativeFileShelf.SendError.noAvailableFiles {
            message = "原文件不可用，请确认位置后重新拖入。"
        } catch TransferError.closed {
            message = "设备已断开，请连接后重试。"
        } catch TransferError.inUse {
            message = "该设备正在传输，请稍后重试。"
        } catch {
            message = TransferConnection.recovery(error)
        }
    }
}

private struct FileShelfView: View {
    let controller: FileShelfController
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var devices: DevicesModel
    @Environment(\.colorScheme) private var scheme
    @State private var entries: [NativeFileShelf.Entry] = []

    private var currentEntries: [NativeFileShelf.Entry] {
        let current = Set(controller.shelf.urls)
        return entries.filter { current.contains($0.url) }
    }

    private var available: [URL] { currentEntries.filter(\.isAvailable).map(\.url) }
    private var online: [DevicesPeerSession] {
        runtime.preferences.isFeatureEnabled(.files) ? devices.sessions.filter(\.filesAvailable) : []
    }

    var body: some View {
        VStack(spacing: DFSpace.s) {
            if controller.shelf.urls.isEmpty {
                VStack(spacing: DFSpace.s) {
                    DFIcon(.tray, size: 32).dfSecondaryText()
                    Text("将文件拖到这里").font(DFType.bodyMedium)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: DFSpace.xs) {
                        ForEach(currentEntries) { entry in fileRow(entry) }
                    }
                }
                .frame(maxHeight: .infinity)
                if let message = controller.message {
                    HStack(alignment: .firstTextBaseline, spacing: DFSpace.xs) {
                        Text(message).foregroundStyle(DFPalette.danger)
                        Button("反馈") { DeskFuseSupport.feedback(error: message) }
                            .buttonStyle(.link)
                    }
                    .font(DFType.caption)
                }
                HStack(spacing: DFSpace.s) {
                    ZStack {
                        Label("拖出全部", systemImage: "arrow.up.forward")
                            .font(DFType.caption)
                            .frame(maxWidth: .infinity, minHeight: DFMetrics.compactControlHeight)
                            .background(DFPalette.control(scheme),
                                        in: RoundedRectangle(cornerRadius: DFRadius.control))
                        ShelfBatchDrag(urls: available, onSuccess: controller.remove)
                            .accessibilityHidden(true)
                    }
                    .opacity(available.isEmpty ? 0.5 : 1)
                    Menu(controller.sending ? "准备中…" : "发送到…") {
                        if !runtime.preferences.isFeatureEnabled(.files) {
                            Text("请在设置中打开局域网传输")
                        } else if online.isEmpty {
                            Text("没有在线设备")
                        } else {
                            ForEach(online) { session in
                                Button(session.peer.name) { Task { await controller.send(to: session) } }
                                    .disabled(session.transferBusy)
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(controller.sending || available.isEmpty)
                }
            }
        }
        .padding(DFSpace.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DFPalette.surface(scheme))
        .task(id: controller.shelf.urls) {
            let snapshot = controller.shelf
            while !Task.isCancelled {
                let latest = await snapshot.refreshEntries()
                guard !Task.isCancelled else { return }
                if entries != latest { entries = latest }
                if snapshot.urls.isEmpty { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func fileRow(_ entry: NativeFileShelf.Entry) -> some View {
        HStack(spacing: DFSpace.s) {
            DFIcon(entry.isAvailable ? .doc : .alert, size: 15)
                .foregroundStyle(entry.isAvailable ? DFPalette.secondaryText(scheme) : DFPalette.warning)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(entry.url.lastPathComponent).font(DFType.body).lineLimit(1).truncationMode(.middle)
                if !entry.isAvailable {
                    Text("原文件不可用").font(DFType.caption).dfSecondaryText()
                }
            }
            Spacer(minLength: DFSpace.xs)
            Button { controller.remove([entry.url]) } label: { DFIcon(.x, size: 12) }
                .buttonStyle(.dfIcon(size: DFMetrics.compactControlHeight))
                .accessibilityLabel("移除 \(entry.url.lastPathComponent)")
        }
    }
}

private final class ShelfDropView: NSHostingView<FileShelfView> {
    var onDrop: ([URL]) -> Void = { _ in }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !(sender.draggingSource is ShelfBatchDragView), sender.draggingSourceOperationMask.contains(.copy),
              sender.draggingPasteboard.types?.contains(.fileURL) == true else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard draggingEntered(sender) == .copy,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }
}

private struct ShelfBatchDrag: NSViewRepresentable {
    let urls: [URL]
    let onSuccess: ([URL]) -> Void

    func makeNSView(context: Context) -> ShelfBatchDragView { ShelfBatchDragView() }
    func updateNSView(_ view: ShelfBatchDragView, context: Context) {
        view.urls = urls
        view.onSuccess = onSuccess
    }
}

private final class ShelfBatchDragView: NSView, NSDraggingSource {
    var urls: [URL] = []
    var onSuccess: ([URL]) -> Void = { _ in }
    private var dragged: [URL] = []

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        guard dragged.isEmpty, !urls.isEmpty else { return }
        dragged = urls
        let point = convert(event.locationInWindow, from: nil)
        let size = DFMetrics.cardRowHeight
        let items = dragged.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size),
                                  contents: NSWorkspace.shared.icon(forFile: url.path))
            return item
        }
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .stack
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if !operation.isEmpty, window?.frame.contains(screenPoint) != true { onSuccess(dragged) }
        dragged = []
    }
}
