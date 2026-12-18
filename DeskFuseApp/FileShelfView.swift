import AppKit
import DeskFuseAppSupport
import SwiftUI

struct FileShelfView: View {
    let controller: FileShelfController
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var devices: DevicesModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var entries: [NativeFileShelf.Entry] = []

    static func surface(controller: FileShelfController, runtime: AppRuntime, rect: NSRect) -> NSView {
        let host = FileShelfDropView(rootView: Self(controller: controller, runtime: runtime, devices: runtime.devicesModel()))
        host.onDrop = { urls in
            controller.add(urls)
            controller.select(controller.shelf.urls.last)
        }
        host.registerForDraggedTypes([.fileURL])
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.isOpaque = false
        let trayView: NSView
        let managesContentFrame: Bool
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .regular
            glass.cornerRadius = DFRadius.glassShell
            glass.contentView = host
            trayView = glass
            managesContentFrame = false
        } else {
            let material = NSVisualEffectView(frame: .zero)
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = DFRadius.glassShell
            material.layer?.cornerCurve = .continuous
            material.layer?.masksToBounds = true
            host.autoresizingMask = [.width, .height]
            material.addSubview(host)
            trayView = material
            managesContentFrame = true
        }
        return FileShelfStageView(
            frame: rect,
            trayView: trayView,
            shadowPad: DFMetrics.fileShelfShadowPad,
            managesContentFrame: managesContentFrame,
            onWindowRepositioned: { [weak controller] panel in controller?.didReposition(panel: panel) }
        )
    }

    private var currentEntries: [NativeFileShelf.Entry] {
        let current = Set(controller.shelf.urls)
        return entries.filter { current.contains($0.url) }
    }

    private var available: [URL] { currentEntries.filter(\.isAvailable).map(\.url) }

    var body: some View {
        VStack(spacing: DFSpace.s) {
            HStack(spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.xs) {
                    Text("暂存抽屉").font(DFType.section)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: DFMetrics.iconButton, alignment: .leading)
                .contentShape(Rectangle())
                .overlay {
                    FileShelfWindowDragHandle { panel in controller.didReposition(panel: panel) }
                }
                if !controller.shelf.urls.isEmpty {
                    sendMenu
                    iconButton(controller.expanded ? "arrow.down.right.and.arrow.up.left" : "square.grid.2x2",
                               label: controller.expanded ? "收起" : "展开全部", action: controller.toggleExpanded)
                    iconButton("trash", label: "清空暂存抽屉", action: controller.clear)
                }
                iconButton("xmark", label: "关闭抽屉", action: controller.close)
            }
            if controller.shelf.urls.isEmpty {
                VStack(spacing: DFSpace.m) {
                    Image(systemName: "tray").font(DFType.icon(.display, weight: .light))
                    Text("将文件拖到这里").font(DFType.bodyMedium)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    FileShelfWindowDragHandle { panel in controller.didReposition(panel: panel) }
                }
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
                    Text(available.isEmpty ? "原文件不可用" : "\(available.count) 项 · 拖出全部 · 空格预览")
                        .font(DFType.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    FileShelfDrag(
                        urls: available, onSelect: { controller.select(controller.shelf.urls.last) },
                        onSuccess: controller.remove, onFailure: controller.report
                    ).accessibilityHidden(true)
                }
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
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.glassShell, style: .continuous))
        .overlay {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: DFRadius.glassShell, style: .continuous)
                    .strokeBorder(DFPalette.border, lineWidth: 1)
                    .allowsHitTesting(false)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: DFRadius.glassShell, style: .continuous)
                        .fill(DFPalette.shelfTopSheen(scheme))
                    RoundedRectangle(cornerRadius: DFRadius.glassShell, style: .continuous)
                        .strokeBorder(DFPalette.shelfInnerBevel(scheme), lineWidth: DFMetrics.hairline)
                        .padding(1)
                    RoundedRectangle(cornerRadius: DFRadius.glassShell, style: .continuous)
                        .strokeBorder(DFPalette.shelfRimGradient(scheme), lineWidth: 1)
                }
                .allowsHitTesting(false)
            }
        }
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
            else if !devices.mainActive { Text("没有在线设备") }
            else {
                ForEach(devices.sessions.filter(\.mainActive)) { session in
                    if let reason = session.fileSendUnavailableReason {
                        Text("\(session.peer.name) · \(reason)")
                    } else {
                        Button(session.peer.name) { Task { await controller.send(to: session) } }
                    }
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
                FileShelfThumbnail(entry: entry, size: DFMetrics.fileShelfStackIcon)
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
            FileShelfThumbnail(entry: entry, size: DFMetrics.cardRowHeight)
            Text(entry.url.lastPathComponent).font(DFType.caption).lineLimit(2).truncationMode(.middle)
            if !entry.isAvailable { Text("原文件不可用").font(DFType.tiny) }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, DFSpace.m)
        .background {
            if controller.selectedURL == entry.url {
                RoundedRectangle(cornerRadius: DFRadius.row).fill(DFPalette.selection)
            }
        }
        .overlay {
            FileShelfDrag(
                urls: entry.isAvailable ? [entry.url] : [], onSelect: { controller.select(entry.url) },
                onSuccess: controller.remove, onFailure: controller.report,
                onMove: { source, after in controller.move(source, relativeTo: entry.url, after: after) }
            ).accessibilityHidden(true)
        }
        .overlay(alignment: .topTrailing) {
            iconButton("minus.circle", label: "移除 \(entry.url.lastPathComponent)") { controller.remove([entry.url]) }
        }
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
        window?.makeKey()
        return true
    }
}

private struct FileShelfWindowDragHandle: NSViewRepresentable {
    let onRepositioned: @MainActor (NSPanel) -> Void

    func makeNSView(context: Context) -> FileShelfWindowDragView {
        let view = FileShelfWindowDragView()
        view.onRepositioned = onRepositioned
        return view
    }

    func updateNSView(_ view: FileShelfWindowDragView, context: Context) {
        view.onRepositioned = onRepositioned
    }
}

private final class FileShelfWindowDragView: NSView {
    var onRepositioned: @MainActor (NSPanel) -> Void = { _ in }
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var moved = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window.frame.origin
        moved = false
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        if abs(dx) >= 1 || abs(dy) >= 1 { moved = true }
        window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if dragStartMouse != nil { NSCursor.pop() }
        let didMove = moved
        dragStartMouse = nil
        dragStartOrigin = nil
        moved = false
        if didMove, let panel = window as? NSPanel {
            onRepositioned(panel)
        }
    }
}

/// Hosts the translucent glass tray inside a transparent outer shadow margin.
/// The shadow container uses an even-odd mask cutting out the tray's rounded rect so
/// the floating drop shadow projects cleanly outside the glass without tinting or darkening
/// the transparent glass interior, and pointer hit-testing passes through the shadow margin.
private final class FileShelfStageView: NSView {
    private let trayView: NSView
    private let shadowPad: CGFloat
    private let managesContentFrame: Bool
    private let onWindowRepositioned: @MainActor (NSPanel) -> Void
    private let shadowContainer = CALayer()
    private let shadowMask = CAShapeLayer()
    private let ambientShadow = CALayer()
    private let contactShadow = CALayer()
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var moved = false

    init(frame: NSRect, trayView: NSView, shadowPad: CGFloat, managesContentFrame: Bool,
         onWindowRepositioned: @escaping @MainActor (NSPanel) -> Void) {
        self.trayView = trayView
        self.shadowPad = shadowPad
        self.managesContentFrame = managesContentFrame
        self.onWindowRepositioned = onWindowRepositioned
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        shadowContainer.masksToBounds = false
        shadowMask.fillRule = .evenOdd
        shadowContainer.mask = shadowMask

        for shadowLayer in [ambientShadow, contactShadow] {
            shadowLayer.backgroundColor = NSColor.clear.cgColor
            shadowLayer.shadowColor = NSColor.black.cgColor
            shadowLayer.masksToBounds = false
            shadowContainer.addSublayer(shadowLayer)
        }
        ambientShadow.shadowRadius = DFShadow.shelfAmbientRadius
        ambientShadow.shadowOffset = CGSize(width: 0, height: DFShadow.shelfAmbientYOffset)
        contactShadow.shadowRadius = DFShadow.shelfContactRadius
        contactShadow.shadowOffset = CGSize(width: 0, height: DFShadow.shelfContactYOffset)

        layer?.addSublayer(shadowContainer)
        addSubview(trayView)
        updateShadowAppearance()
        layout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var trayRect: NSRect {
        bounds.insetBy(dx: shadowPad, dy: shadowPad)
    }

    override func layout() {
        super.layout()
        let tray = trayRect
        trayView.frame = tray
        if managesContentFrame, let sub = trayView.subviews.first {
            sub.frame = trayView.bounds
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowContainer.frame = bounds
        ambientShadow.frame = bounds
        contactShadow.frame = bounds
        let radius = min(DFRadius.glassShell, min(tray.width, tray.height) / 2)
        let trayPath = CGPath(roundedRect: tray, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ambientShadow.shadowPath = trayPath
        contactShadow.shadowPath = trayPath
        let cutout = CGMutablePath()
        cutout.addRect(bounds)
        cutout.addPath(trayPath)
        shadowMask.frame = bounds
        shadowMask.path = cutout
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadowAppearance()
    }

    private func updateShadowAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ambientShadow.shadowOpacity = DFShadow.shelfAmbientOpacity(isDark: isDark)
        contactShadow.shadowOpacity = DFShadow.shelfContactOpacity(isDark: isDark)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard trayRect.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window.frame.origin
        moved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let startMouse = dragStartMouse, let startOrigin = dragStartOrigin else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        if abs(dx) >= 1 || abs(dy) >= 1 { moved = true }
        window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        let didMove = moved
        dragStartMouse = nil
        dragStartOrigin = nil
        moved = false
        if didMove, let panel = window as? NSPanel {
            onWindowRepositioned(panel)
        }
    }
}
