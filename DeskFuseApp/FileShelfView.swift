import AppKit
import DeskFuseAppSupport
import SwiftUI

struct FileShelfView: View {
    let controller: FileShelfController
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var devices: DevicesModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var entries: [NativeFileShelf.Entry] = []

    static func surface(controller: FileShelfController, runtime: AppRuntime, rect: NSRect) -> NSView {
        let host = FileShelfDropView(rootView: Self(controller: controller, runtime: runtime, devices: runtime.devicesModel()))
        host.onDrop = controller.add
        host.registerForDraggedTypes([.fileURL])
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.isOpaque = false
        host.frame = rect
        host.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: rect)
            glass.style = .clear
            glass.cornerRadius = DFRadius.glassShell
            glass.contentView = host
            return glass
        }
        let material = NSVisualEffectView(frame: rect)
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = DFRadius.glassShell
        material.layer?.masksToBounds = true
        material.addSubview(host)
        return material
    }

    private var currentEntries: [NativeFileShelf.Entry] {
        let current = Set(controller.shelf.urls)
        return entries.filter { current.contains($0.url) }
    }

    private var available: [URL] { currentEntries.filter(\.isAvailable).map(\.url) }

    var body: some View {
        VStack(spacing: DFSpace.s) {
            HStack(spacing: DFSpace.xs) {
                Text("暂存抽屉").font(DFType.section)
                Spacer()
                if !controller.shelf.urls.isEmpty {
                    sendMenu
                    iconButton(controller.expanded ? "arrow.down.right.and.arrow.up.left" : "square.grid.2x2",
                               label: controller.expanded ? "收起" : "展开全部", action: controller.toggleExpanded)
                }
                iconButton("xmark", label: "关闭抽屉", action: controller.close)
            }
            if controller.shelf.urls.isEmpty {
                VStack(spacing: DFSpace.m) {
                    Image(systemName: "tray").font(DFType.icon(.display, weight: .light))
                    Text("将文件拖到这里").font(DFType.bodyMedium)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.expanded {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: DFSpace.m) {
                        ForEach(currentEntries.reversed()) { entry in tile(entry) }
                    }
                }
            } else {
                VStack(spacing: DFSpace.xs) {
                    stack
                    Text(controller.shelf.urls.last?.lastPathComponent ?? "")
                        .font(DFType.bodyMedium).lineLimit(1).truncationMode(.middle)
                    Text(available.isEmpty ? "原文件不可用" : "\(available.count) 项 · 拖出全部")
                        .font(DFType.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { FileShelfDrag(urls: available, onSuccess: controller.remove, onFailure: controller.report).accessibilityHidden(true) }
            }
            if controller.preparingCount > 0 {
                Text("正在准备 \(controller.preparingCount) 项…").font(DFType.caption).foregroundStyle(.secondary)
            }
            if let message = controller.message {
                HStack(alignment: .firstTextBaseline, spacing: DFSpace.s) {
                    Text(message).font(DFType.caption).foregroundStyle(DFPalette.danger)
                    Button("反馈") { DeskFuseSupport.feedback(error: message) }.buttonStyle(.link)
                }
            }
        }
        .padding(DFSpace.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { if reduceTransparency { Color(nsColor: .windowBackgroundColor) } }
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.glassShell))
        .task(id: controller.shelf.urls) {
            let snapshot = controller.shelf
            while !Task.isCancelled {
                let next = await snapshot.refreshEntries()
                guard !Task.isCancelled else { return }
                if entries != next { entries = next }
                if snapshot.urls.isEmpty { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var sendMenu: some View {
        Menu {
            if !runtime.preferences.isFeatureEnabled(.files) { Text("请在设置中打开局域网传输") }
            else if devices.sessions.filter(\.filesAvailable).isEmpty { Text("没有在线设备") }
            else {
                ForEach(devices.sessions.filter(\.filesAvailable)) { session in
                    Button(session.peer.name) { Task { await controller.send(to: session) } }
                        .disabled(session.transferBusy)
                }
            }
        } label: {
            Image(systemName: "paperplane").frame(width: DFMetrics.iconButton, height: DFMetrics.iconButton)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(controller.sending || available.isEmpty)
        .accessibilityLabel("发送到设备")
    }

    private var stack: some View {
        let recent = Array(currentEntries.suffix(3))
        return ZStack {
            ForEach(Array(recent.enumerated()), id: \.element.url) { index, entry in
                let depth = recent.count - index - 1
                let angle: Double = depth == 0 ? 0 : (depth == 1 ? 12 : -13)
                fileIcon(entry, size: DFMetrics.fileShelfStackIcon)
                    .rotationEffect(.degrees(angle))
                    .scaleEffect(1 - 0.075 * Double(depth))
                    .offset(x: depth == 0 ? 0 : (depth == 1 ? DFSpace.xl : -DFSpace.xl), y: -CGFloat(depth) * DFSpace.xs)
                    .transition(reduceMotion ? .opacity : .offset(y: -DFSpace.m).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : DFMotion.settle, value: recent)
    }

    private func tile(_ entry: NativeFileShelf.Entry) -> some View {
        VStack(spacing: DFSpace.xs) {
            fileIcon(entry, size: DFMetrics.cardRowHeight)
            Text(entry.url.lastPathComponent).font(DFType.caption).lineLimit(2).truncationMode(.middle)
            if !entry.isAvailable { Text("原文件不可用").font(DFType.tiny) }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, DFSpace.m)
        .overlay { FileShelfDrag(urls: entry.isAvailable ? [entry.url] : [], onSuccess: controller.remove, onFailure: controller.report).accessibilityHidden(true) }
        .overlay(alignment: .topTrailing) {
            iconButton("minus.circle", label: "移除 \(entry.url.lastPathComponent)") { controller.remove([entry.url]) }
        }
    }

    private func fileIcon(_ entry: NativeFileShelf.Entry, size: CGFloat) -> some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: entry.url.path))
            .resizable().scaledToFit().frame(width: size, height: size)
            .opacity(entry.isAvailable ? 1 : 0.5)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.dfIcon(size: DFMetrics.iconButton)).accessibilityLabel(label)
    }
}

private final class FileShelfDropView: NSHostingView<FileShelfView> {
    var onDrop: ([URL]) -> Void = { _ in }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !(sender.draggingSource is FileShelfDragView), sender.draggingSourceOperationMask.contains(.copy),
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
