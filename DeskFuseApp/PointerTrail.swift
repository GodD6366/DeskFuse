import AppKit
import DeskFuseCore
import SwiftUI

/// Positions are in AppKit screen coordinates. Keep only a short local history,
/// including motion from a paired mouse when this screen is receiving input.
private struct TrailPoint {
    let position: CGPoint
    let time: TimeInterval
}

@MainActor
final class PointerTrail: ObservableObject {
    enum Mode: Int { case off, gesture, always }

    @Published var mode = Mode(rawValue: UserDefaults.standard.object(forKey: "pointerTrailMode") as? Int
                               ?? Mode.gesture.rawValue) ?? .gesture {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "pointerTrailMode")
            restart()
        }
    }
    @Published var duration = min(1000, max(100, UserDefaults.standard.object(forKey: "pointerTrailMs") as? Int ?? 400)) {
        didSet { UserDefaults.standard.set(duration, forKey: "pointerTrailMs") }
    }

    private var enabled = false
    private var sampling: Task<Void, Never>?
    private var samples: [TrailPoint] = []
    private var overlays: [NSScreen: NSPanel] = [:]
    private var visibleUntil: TimeInterval = 0

    func setEnabled(_ allowed: Bool) {
        guard allowed != enabled else { return }
        enabled = allowed
        restart()
    }

    private func restart() {
        sampling?.cancel()
        sampling = nil
        clear()
        guard enabled, mode != .off else { return }
        sampling = Task { [weak self] in
            while !Task.isCancelled {
                guard let moving = self?.sample() else { return }
                do { try await Task.sleep(for: .milliseconds(moving ? 16 : 50)) }
                catch { return }
            }
        }
    }

    private func clear() {
        samples.removeAll(keepingCapacity: true)
        visibleUntil = 0
        for panel in overlays.values { panel.orderOut(nil) }
        overlays.removeAll()
    }

    private func sample() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let point = NSEvent.mouseLocation
        if NSEvent.pressedMouseButtons != 0 || !MacInputCapture.systemCursorVisible {
            if !samples.isEmpty || !overlays.isEmpty { clear() }
            return false
        }
        // A cursor warp or a long scheduling gap must not draw a line through the desktop.
        if let previous = samples.last, previous.position != point {
            if hypot(point.x - previous.position.x, point.y - previous.position.y) > 460 {
                clear()
            } else if now - previous.time > 0.15 {
                samples.removeAll(keepingCapacity: true)
            }
        }
        let lifetime = Double(duration) / 1000
        if samples.last?.position != point {
            samples.append(TrailPoint(position: point, time: now))
            if mode == .gesture, now >= visibleUntil, recognizesGesture(since: now - 0.66) {
                visibleUntil = now + 2
            }
        }
        let lastTime = samples.last?.time
        samples.removeAll { now - $0.time > max(0.66, lifetime) && $0.time != lastTime }

        if mode == .always || now < visibleUntil {
            let live = samples.drop { now - $0.time >= lifetime }
            if live.count > 1 {
                let fade = mode == .always ? 1 : min(1, (visibleUntil - now) / 0.28)
                render(live, now: now, lifetime: lifetime, fade: CGFloat(fade))
                return true
            }
        }
        if !overlays.isEmpty {
            for panel in overlays.values { panel.orderOut(nil) }
            overlays.removeAll()
        }
        return samples.count > 1
    }

    /// Require deliberate back-and-forth travel or a nearly complete turn.
    /// Accumulate short movements before checking direction to ignore jitter.
    private func recognizesGesture(since cutoff: TimeInterval) -> Bool {
        let recent = samples.drop { $0.time < cutoff }
        guard recent.count >= 5, let first = recent.first else { return false }
        var anchor = first.position
        var horizontal = anchor.x, vertical = anchor.y
        var xDirection = 0, yDirection = 0, xTurns = 0, yTurns = 0
        var lastAngle: CGFloat?
        var turn: CGFloat = 0
        var travel: CGFloat = 0
        for sample in recent.dropFirst() {
            let p = sample.position
            if abs(p.x - horizontal) >= 24 {
                let direction = p.x > horizontal ? 1 : -1
                if xDirection == -direction { xTurns += 1 }
                xDirection = direction
                horizontal = p.x
            }
            if abs(p.y - vertical) >= 24 {
                let direction = p.y > vertical ? 1 : -1
                if yDirection == -direction { yTurns += 1 }
                yDirection = direction
                vertical = p.y
            }
            if xTurns >= 3 || yTurns >= 3 { return true }
            let dx = p.x - anchor.x, dy = p.y - anchor.y
            let distance = hypot(dx, dy)
            guard distance >= 8 else { continue }
            let angle = atan2(dy, dx)
            if let lastAngle {
                let delta = atan2(sin(angle - lastAngle), cos(angle - lastAngle))
                if abs(delta) > .pi * 0.65 { turn = 0; travel = 0 }
                else { turn += delta }
            }
            travel += distance
            lastAngle = angle
            anchor = p
        }
        return abs(turn) > .pi * 1.55 && travel >= 140
    }

    private func render(_ points: ArraySlice<TrailPoint>, now: TimeInterval, lifetime: TimeInterval, fade: CGFloat) {
        var bounds = CGRect.null
        for point in points {
            bounds = bounds.union(NSRect(origin: point.position, size: NSSize(width: 1, height: 1)))
        }
        bounds = bounds.insetBy(dx: -10, dy: -10)
        let screens = NSScreen.screens.filter { $0.frame.intersects(bounds) }
        for screen in overlays.keys.filter({ !screens.contains($0) || $0.frame != overlays[$0]?.frame }) {
            overlays.removeValue(forKey: screen)?.orderOut(nil)
        }
        for screen in screens {
            let frame = screen.frame
            let panel = overlays[screen] ?? makeOverlay(frame: frame)
            overlays[screen] = panel
            guard let view = panel.contentView as? TrailView else { continue }
            view.update(points, origin: frame.origin, bounds: bounds, time: now, lifetime: lifetime, fade: fade)
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    private func makeOverlay(frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.contentView = TrailView(frame: NSRect(origin: .zero, size: frame.size))
        return panel
    }
}

private final class TrailView: NSView {
    private var path: [(CGPoint, CGFloat)] = []
    private var previous = NSRect.zero
    private let tail = NSColor(DFPalette.brandBlue)
    private let head = NSColor(DFPalette.brandCyan)

    func update(_ points: ArraySlice<TrailPoint>, origin: CGPoint, bounds: CGRect,
                time: TimeInterval, lifetime: TimeInterval, fade: CGFloat) {
        path = points.map {
            (CGPoint(x: $0.position.x - origin.x, y: $0.position.y - origin.y),
             CGFloat(1 - (time - $0.time) / lifetime) * fade)
        }
        let next = bounds.offsetBy(dx: -origin.x, dy: -origin.y)
        setNeedsDisplay(previous)
        setNeedsDisplay(next)
        previous = next
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, path.count > 1 else { return }
        context.clear(dirtyRect)
        context.setLineCap(.round)
        for (a, b) in zip(path, path.dropFirst()) {
            let strength = b.1
            let color = tail.blended(withFraction: strength, of: head) ?? head
            let width = 1 + 5 * strength
            let strokes: [(CGFloat, CGFloat)] = [(width + 6, 0.15), (width, 0.86), (width * 0.35, 0.72)]
            for (size, opacity) in strokes {
                context.setStrokeColor((size < width ? NSColor.white : color)
                    .withAlphaComponent(strength * opacity).cgColor)
                context.setLineWidth(size)
                context.move(to: a.0)
                context.addLine(to: b.0)
                context.strokePath()
            }
        }
    }
}
