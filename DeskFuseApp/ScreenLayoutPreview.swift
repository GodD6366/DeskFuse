import AppKit
import DeskFuseCore
import SwiftUI

/// Lives with the input sessions so a receiver doesn't have to open the layout editor.
/// A preview never enters the routing layout, undo history or persistent layout store.
@MainActor
final class ScreenLayoutPreview {
    private struct Frame {
        let layout: ScreenLayout
        let scene: InputSceneKey
        let topology: UInt64
        let sender: DevicesPeerSession?
        var expires: ContinuousClock.Instant?
    }

    private var frame: Frame?
    private var ticker: Task<Void, Never>?
    private var recipients: [DevicesPeerSession] = []
    private var lastSent: ContinuousClock.Instant?
    private var rendered: ScreenLayout?
    private var panels: [String: NSPanel] = [:]

    func update(_ layout: ScreenLayout?, in model: DevicesModel) {
        guard let layout, model.canMoveInputScreens else { cancelEditing(); return }
        if frame?.sender != nil { reset() }
        frame = Frame(layout: layout, scene: model.currentInputSceneKey,
                      topology: model.inputTopologyGeneration, sender: nil, expires: nil)
        start(in: model)
    }

    func finish() {
        guard frame?.sender == nil else { return }
        frame?.expires = ContinuousClock.now.advanced(by: .milliseconds(1200))
    }

    func cancelEditing() {
        if frame?.sender == nil { reset() }
    }

    func receive(_ payload: Data, from peer: DevicesPeerSession, in model: DevicesModel) {
        // A new edit may replace a released local preview, never an active drag.
        let released = frame?.sender == nil && frame?.expires != nil
        guard frame == nil || frame?.sender === peer || released else { return }
        guard !payload.isEmpty, model.canReceiveLayoutPreview(from: peer), let identity = model.identity,
              let remote = try? ScreenLayoutStore.decode(payload), remote.localDevice == peer.id.fingerprint,
              let layout = try? remote.retargeted(toLocalDevice: identity.deviceID),
              layout.matchesDisplays(of: layout.localDevice, model.inputLocalDisplays),
              layout.matchesDisplays(of: peer.id.fingerprint, peer.inputRemoteDisplays)
        else {
            if frame?.sender === peer { reset() }
            return
        }
        if released { reset() }
        frame = Frame(layout: layout, scene: model.currentInputSceneKey,
                      topology: model.inputTopologyGeneration, sender: peer,
                      expires: ContinuousClock.now.advanced(by: .milliseconds(1800)))
        start(in: model)
    }

    func disconnected(_ peer: DevicesPeerSession) {
        if frame?.sender === peer { reset() }
        recipients.removeAll { $0 === peer }
    }

    func reset() {
        ticker?.cancel()
        ticker = nil
        if let frame {
            for peer in recipients { peer.sendLayoutPreview(Data(), scene: frame.scene) }
        }
        recipients.removeAll()
        lastSent = nil
        frame = nil
        rendered = nil
        for panel in panels.values { panel.orderOut(nil) }
        panels.removeAll()
    }

    private func start(in model: DevicesModel) {
        guard ticker == nil else { return }
        // Keep one latest sample. Refresh a stationary drag even if SwiftUI stops sending events.
        ticker = Task { [weak self, weak model] in
            while !Task.isCancelled {
                guard let self, let model else { return }
                self.tick(in: model)
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private func tick(in model: DevicesModel) {
        let now = ContinuousClock.now
        guard let frame, frame.scene == model.currentInputSceneKey,
              frame.topology == model.inputTopologyGeneration,
              frame.expires.map({ $0 > now }) ?? true,
              frame.layout.matchesDisplays(of: frame.layout.localDevice, model.inputLocalDisplays)
        else { reset(); return }
        if let sender = frame.sender {
            guard model.canReceiveLayoutPreview(from: sender) else { reset(); return }
        } else if !model.showsInputLayout || (frame.expires == nil && !model.canMoveInputScreens) {
            reset()
            return
        }

        let peers = model.sessions.filter { peer in
            (peer === frame.sender || model.canSendLayoutPreview(to: peer)) &&
                frame.layout.matchesDisplays(of: peer.id.fingerprint, peer.inputRemoteDisplays)
        }
        let included = Set(peers.map(\.id.fingerprint))
        guard !included.isEmpty, frame.sender.map({ included.contains($0.id.fingerprint) }) ?? true,
              let shared = try? frame.layout.filteringPeers(included) else { reset(); return }
        let changed = rendered != shared
        if changed {
            render(shared, names: model.screenLayoutDeviceNames())
            rendered = shared
        }
        guard frame.sender == nil else { return }
        let targets = peers.filter(\.layoutPreviewAvailable)
        for old in recipients where !targets.contains(where: { $0 === old }) {
            old.sendLayoutPreview(Data(), scene: frame.scene)
        }
        recipients = targets
        let renew = frame.expires == nil && (lastSent.map({ $0.duration(to: now) >= .milliseconds(500) }) ?? true)
        guard !targets.isEmpty, changed || renew,
              let data = try? ScreenLayoutStore.encode(shared),
              data.count <= InputLeaseWireMessage.maximumLayoutPayloadBytes else { return }
        for peer in targets { peer.sendLayoutPreview(data, scene: frame.scene) }
        lastSent = now
    }

    private func render(_ layout: ScreenLayout, names: [String: String]) {
        var visible = Set<String>()
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let local = layout.localDisplays.first(where: { $0.key.displayID == String(number.uint32Value) })
            else { continue }
            let seams = layout.seams(from: local.key).filter { $0.target.deviceFingerprint != layout.localDevice }
            guard !seams.isEmpty else { continue }
            let id = local.key.displayID
            visible.insert(id)
            let panel = panels[id] ?? makePanel(on: screen)
            panels[id] = panel
            (panel.contentView as? LayoutEdgeView)?.update(seams, names: names, screen: screen)
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        for id in panels.keys.filter({ !visible.contains($0) }) {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }
    }

    private func makePanel(on screen: NSScreen) -> NSPanel {
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.contentView = LayoutEdgeView(frame: NSRect(origin: .zero, size: screen.frame.size))
        return panel
    }
}

private final class LayoutEdgeView: NSView {
    override var isFlipped: Bool { true }
    private var seams: [ScreenLayoutSeam] = []
    private var names: [String: String] = [:]
    private var safe = CGRect.zero

    func update(_ seams: [ScreenLayoutSeam], names: [String: String], screen: NSScreen) {
        let visible = screen.visibleFrame
        let area = CGRect(x: visible.minX - screen.frame.minX, y: screen.frame.maxY - visible.maxY,
                          width: visible.width, height: visible.height).insetBy(dx: 8, dy: 8)
        // Invalidate both the old and new edges, avoiding a full Retina redraw on every sample.
        for edge in Set((self.seams + seams).map(\.sourceEdge)) {
            let dirty: CGRect
            switch edge {
            case .left: dirty = bounds.divided(atDistance: max(safe.minX, area.minX) + 300, from: .minXEdge).slice
            case .right: dirty = bounds.divided(atDistance: bounds.maxX - min(safe.maxX, area.maxX) + 300, from: .maxXEdge).slice
            case .above: dirty = bounds.divided(atDistance: max(safe.minY, area.minY) + 100, from: .minYEdge).slice
            case .below: dirty = bounds.divided(atDistance: bounds.maxY - min(safe.maxY, area.maxY) + 100, from: .maxYEdge).slice
            }
            setNeedsDisplay(dirty)
        }
        self.seams = seams
        self.names = names
        safe = area
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        let blue = NSColor(DFPalette.accentFill)
        var labels: [CGRect] = []
        for seam in seams {
            // Use the full physical edge for the interval. Only the label avoids the Dock/menu bar.
            let edge = seam.sourceEdge
            let span = seam.sourceSpan
            let factor = (edge.isVertical ? bounds.height : bounds.width) / CGFloat(span.length)
            let start = CGFloat(seam.overlap.lower - span.lower) * factor
            let end = CGFloat(seam.overlap.upper - span.lower) * factor
            func point(_ along: CGFloat, _ inset: CGFloat) -> CGPoint {
                switch edge {
                case .left: CGPoint(x: inset, y: along)
                case .right: CGPoint(x: bounds.width - inset, y: along)
                case .above: CGPoint(x: along, y: inset)
                case .below: CGPoint(x: along, y: bounds.height - inset)
                }
            }
            // Offset the ruler below the menu bar. Keep the actual contact
            // visible even if the screen has a notch or an auto-hidden Dock.
            let ruler: CGFloat = edge == .above ? max(38, safe.minY) : 16
            let a = point(start, 0), b = point(end, ruler)
            let band = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                              width: abs(a.x - b.x), height: abs(a.y - b.y))
            blue.withAlphaComponent(0.24).setFill()
            NSBezierPath(rect: band).fill()
            let path = NSBezierPath()
            path.move(to: point(start, ruler))
            path.line(to: point(end, ruler))
            for cap in [start, end] {
                path.move(to: point(cap, 1))
                path.line(to: point(cap, ruler + 5))
                let tip = cap == start ? cap + 8 : cap - 8
                if end - start >= 32 {
                    path.move(to: point(tip, ruler - 4))
                    path.line(to: point(cap, ruler))
                    path.line(to: point(tip, ruler + 4))
                }
            }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for (width, color) in [(CGFloat(5), NSColor.white), (CGFloat(3), blue)] {
                path.lineWidth = width
                color.setStroke()
                path.stroke()
            }

            guard let name = names[seam.target.deviceFingerprint] else { continue }
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
                .paragraphStyle: style, .foregroundColor: NSColor.white
            ]
            let title = name as NSString
            var size = title.size(withAttributes: attributes)
            size.width = min(size.width, 220, max(1, safe.width - 24))
            let center = point((start + end) / 2, ruler + 22 + (edge.isVertical ? size.width : size.height) / 2)
            var rect = CGRect(origin: .zero, size: size).insetBy(dx: -12, dy: -6)
            rect.origin.x = max(safe.minX, min(safe.maxX - rect.width, center.x - rect.width / 2))
            rect.origin.y = max(safe.minY, min(safe.maxY - rect.height, center.y - rect.height / 2))
            guard !labels.contains(where: { $0.intersects(rect) }) else { continue }
            labels.append(rect)
            let background = NSColor.black.withAlphaComponent(0.84)
            background.setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            title.draw(in: rect.insetBy(dx: 12, dy: 6), withAttributes: attributes)
        }
    }
}
