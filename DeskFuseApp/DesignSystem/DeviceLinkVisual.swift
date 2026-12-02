import SwiftUI

enum DeviceLinkMedium: Equatable, Sendable {
    case thunderbolt
    case wired
    case wifi
    case offline

    static func resolve(kind: String?, interfaceName: String? = nil, active: Bool) -> DeviceLinkMedium {
        guard active else { return .offline }
        if let kind {
            if kind.contains("雷电") || kind.localizedCaseInsensitiveContains("thunderbolt") {
                return .thunderbolt
            }
            if kind.contains("有线") || kind.contains("以太网") || kind.localizedCaseInsensitiveContains("ethernet") {
                return .wired
            }
        }
        if let interfaceName, interfaceName.hasPrefix("bridge") {
            return .thunderbolt
        }
        return .wifi
    }

    var label: String {
        switch self {
        case .thunderbolt: "雷电"
        case .wired: "有线"
        case .wifi: "Wi-Fi"
        case .offline: "离线"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .thunderbolt: .zap
        case .wired: .cable
        case .wifi: .wifi
        case .offline: .unlink
        }
    }

    var tint: Color {
        switch self {
        case .thunderbolt: DFPalette.warning
        case .wired: DFPalette.success
        case .wifi: DFPalette.accent
        case .offline: Color.secondary
        }
    }

    var isActive: Bool { self != .offline }
}

struct DeviceLinkSegment: Identifiable, Equatable, Sendable {
    let id: String
    let from: CGPoint
    let to: CGPoint
    let medium: DeviceLinkMedium
    var badgeText: String? = nil
    var reconnecting: Bool = false
    var directional: Bool = false
    var curveSign: CGFloat = 1
    /// De-emphasized when another device is focused in the topology.
    var dimmed: Bool = false
}

struct DeviceLinkCanvasView: View {
    let segments: [DeviceLinkSegment]
    var showsBadges: Bool = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasActiveSegment: Bool {
        segments.contains { $0.medium.isActive || $0.reconnecting }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !hasActiveSegment)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for segment in segments {
                        var layer = context
                        layer.opacity = segment.dimmed ? 0.28 : 1
                        draw(segment: segment, phase: phase, in: &layer)
                    }
                }
                .allowsHitTesting(false)

                if showsBadges {
                    ForEach(segments) { segment in
                        if let badge = segment.badgeText, !badge.isEmpty {
                            let midpoint = bezierPoint(t: 0.5, segment: segment)
                            DeviceLinkBadge(
                                text: badge,
                                icon: segment.medium.icon,
                                tint: segment.medium.tint,
                                active: segment.medium.isActive
                            )
                            .position(midpoint)
                            .opacity(segment.dimmed ? 0.4 : 1)
                            .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func controlPoint(for segment: DeviceLinkSegment) -> CGPoint {
        let dx = segment.to.x - segment.from.x
        let dy = segment.to.y - segment.from.y
        let length = hypot(dx, dy)
        guard length > 1 else { return segment.from }
        let mid = CGPoint(x: (segment.from.x + segment.to.x) * 0.5, y: (segment.from.y + segment.to.y) * 0.5)
        let curvature: CGFloat = abs(dy) < 10 ? 0 : min(20, length * 0.08) * segment.curveSign
        return CGPoint(
            x: mid.x - (dy / length) * curvature,
            y: mid.y + (dx / length) * curvature
        )
    }

    private func path(for segment: DeviceLinkSegment) -> Path {
        var p = Path()
        p.move(to: segment.from)
        let ctrl = controlPoint(for: segment)
        if ctrl == segment.from || abs(segment.to.y - segment.from.y) < 10 {
            p.addLine(to: segment.to)
        } else {
            p.addQuadCurve(to: segment.to, control: ctrl)
        }
        return p
    }

    private func bezierPoint(t: CGFloat, segment: DeviceLinkSegment) -> CGPoint {
        let ctrl = controlPoint(for: segment)
        if abs(segment.to.y - segment.from.y) < 10 {
            return CGPoint(
                x: segment.from.x + (segment.to.x - segment.from.x) * t,
                y: segment.from.y + (segment.to.y - segment.from.y) * t
            )
        }
        let u = 1 - t
        return CGPoint(
            x: u * u * segment.from.x + 2 * u * t * ctrl.x + t * t * segment.to.x,
            y: u * u * segment.from.y + 2 * u * t * ctrl.y + t * t * segment.to.y
        )
    }

    private func bezierAngle(t: CGFloat, segment: DeviceLinkSegment) -> Angle {
        let p0 = bezierPoint(t: max(0, t - 0.02), segment: segment)
        let p1 = bezierPoint(t: min(1, t + 0.02), segment: segment)
        return Angle(radians: atan2(p1.y - p0.y, p1.x - p0.x))
    }

    private func draw(segment: DeviceLinkSegment, phase: TimeInterval, in context: inout GraphicsContext) {
        let linkPath = path(for: segment)
        switch segment.medium {
        case .thunderbolt:
            let jacket = scheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.16)
            context.stroke(linkPath, with: .color(jacket), style: StrokeStyle(lineWidth: 4.0, lineCap: .round))
            context.stroke(linkPath, with: .color(DFPalette.warning.opacity(0.75)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            drawPlugCap(at: segment.from, angle: bezierAngle(t: 0.03, segment: segment), tint: DFPalette.warning, rounded: true, in: &context)
            drawPlugCap(at: segment.to, angle: bezierAngle(t: 0.97, segment: segment), tint: DFPalette.warning, rounded: true, in: &context)
            if !reduceMotion {
                let progress = CGFloat((phase * 0.72).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: DFPalette.warning, in: &context)
            }
        case .wired:
            let jacket = scheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.14)
            context.stroke(linkPath, with: .color(jacket), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
            context.stroke(linkPath, with: .color(DFPalette.success.opacity(0.78)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            drawPlugCap(at: segment.from, angle: bezierAngle(t: 0.03, segment: segment), tint: DFPalette.success, rounded: false, in: &context)
            drawPlugCap(at: segment.to, angle: bezierAngle(t: 0.97, segment: segment), tint: DFPalette.success, rounded: false, in: &context)
            if !reduceMotion {
                let progress = CGFloat((phase * 0.55).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: DFPalette.success, in: &context)
            }
        case .wifi:
            let dashPhase = reduceMotion ? 0 : CGFloat(-phase * 22)
            context.stroke(
                linkPath,
                with: .color(DFPalette.accent.opacity(0.55)),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [4, 6], dashPhase: dashPhase)
            )
            if !reduceMotion {
                let progress = CGFloat((phase * 0.48).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: DFPalette.accent, in: &context)
            }
        case .offline:
            let dashPhase = (segment.reconnecting && !reduceMotion) ? CGFloat(-phase * 14) : 0
            context.stroke(
                linkPath,
                with: .color(DFPalette.line(scheme)),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [4, 5], dashPhase: dashPhase)
            )
        }

        if segment.directional && segment.medium.isActive {
            drawDirectionArrow(along: segment, tint: segment.medium.tint, in: &context)
        }
    }

    private func drawPlugCap(at point: CGPoint, angle: Angle, tint: Color, rounded: Bool, in context: inout GraphicsContext) {
        var ctx = context
        ctx.translateBy(x: point.x, y: point.y)
        ctx.rotate(by: angle)
        let size = rounded ? CGSize(width: 9, height: 6) : CGSize(width: 8, height: 7)
        let rect = CGRect(x: -size.width * 0.5, y: -size.height * 0.5, width: size.width, height: size.height)
        let shape = RoundedRectangle(cornerRadius: rounded ? 2.5 : 1.2, style: .continuous).path(in: rect)
        ctx.fill(shape, with: .color(DFPalette.surface(scheme)))
        ctx.stroke(shape, with: .color(tint.opacity(0.85)), lineWidth: 1.2)
    }

    private func drawPulse(along segment: DeviceLinkSegment, t: CGFloat, tint: Color, in context: inout GraphicsContext) {
        let pt = bezierPoint(t: t, segment: segment)
        let haloRect = CGRect(x: pt.x - 6, y: pt.y - 6, width: 12, height: 12)
        context.fill(Path(ellipseIn: haloRect), with: .color(tint.opacity(0.28)))
        let dotRect = CGRect(x: pt.x - 2.8, y: pt.y - 2.8, width: 5.6, height: 5.6)
        context.fill(Path(ellipseIn: dotRect), with: .color(tint))
    }

    private func drawDirectionArrow(along segment: DeviceLinkSegment, tint: Color, in context: inout GraphicsContext) {
        let t: CGFloat = 0.88
        let pt = bezierPoint(t: t, segment: segment)
        let angle = bezierAngle(t: t, segment: segment)
        var ctx = context
        ctx.translateBy(x: pt.x, y: pt.y)
        ctx.rotate(by: angle)
        var arrow = Path()
        arrow.move(to: CGPoint(x: 4, y: 0))
        arrow.addLine(to: CGPoint(x: -3, y: -3.5))
        arrow.addLine(to: CGPoint(x: -3, y: 3.5))
        arrow.closeSubpath()
        ctx.fill(arrow, with: .color(tint))
    }
}

struct DeviceLinkBadge: View {
    let text: String
    let icon: DFLucideIcon
    let tint: Color
    var active: Bool = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 4) {
            DFIcon(icon, size: 11, lineWidth: 1.9)
                .foregroundStyle(active ? tint : DFPalette.secondaryText(scheme))
            Text(text)
                .font(DFType.tiny.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(active ? Color.primary : DFPalette.secondaryText(scheme))
                .lineLimit(1)
        }
        .padding(.horizontal, DFSpace.s)
        .padding(.vertical, 3)
        .background(DFPalette.surface(scheme), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(active ? tint.opacity(0.32) : DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
        .shadow(color: DFShadow.color, radius: 2, y: 1)
    }
}
