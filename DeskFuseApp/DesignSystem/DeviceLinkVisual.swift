import SwiftUI

enum DeviceLinkMedium: Hashable, Sendable {
    case thunderbolt
    case wired
    case wifi
    case tailscale
    case offline

    static func resolve(kind: String?, interfaceName: String? = nil, active: Bool) -> DeviceLinkMedium {
        guard active else { return .offline }
        if let kind {
            if kind == "Tailscale" { return .tailscale }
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
        case .tailscale: "Tailscale"
        case .offline: "离线"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .thunderbolt: .zap
        case .wired: .cable
        case .wifi: .wifi
        case .tailscale: .link
        case .offline: .unlink
        }
    }

    var isActive: Bool { self != .offline }
}

/// Link colour means speed, never medium (the medium is told by its icon and stroke style):
/// green fast, yellow middling, red slow.
enum LinkLatency {
    static func level(rtt: UInt64?) -> Int {
        guard let rtt else { return 0 }
        switch rtt {
        case ...2: return 4
        case ...6: return 3
        case ...20: return 2
        default: return 1
        }
    }

    static func tint(level: Int) -> Color {
        switch level {
        case 3...: DFPalette.success
        case 2: DFPalette.caution
        case 1: DFPalette.danger
        default: Color.secondary
        }
    }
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
    /// Optional explicit cubic Bezier control points for sculpted arch/S-curves.
    var control1: CGPoint? = nil
    var control2: CGPoint? = nil
    /// Curve parameter [0, 1] where the floating badge attaches.
    var badgeT: CGFloat = 0.5
    /// Additional offset from the curve point so the badge floats with breathing room.
    var badgeOffset: CGSize = .zero
    /// Selected device: thicker link with a soft glow.
    var highlighted: Bool = false
    var rttMilliseconds: UInt64? = nil

    var tint: Color { medium.isActive ? LinkLatency.tint(level: LinkLatency.level(rtt: rttMilliseconds)) : Color.secondary }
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
                        draw(segment: segment, phase: phase, in: &context)
                    }
                }
                .allowsHitTesting(false)

                if showsBadges {
                    ForEach(segments) { segment in
                        if let badge = segment.badgeText, !badge.isEmpty {
                            let anchor = bezierPoint(t: segment.badgeT, segment: segment)
                            let position = CGPoint(
                                x: anchor.x + segment.badgeOffset.width,
                                y: anchor.y + segment.badgeOffset.height
                            )
                            DeviceLinkBadge(
                                text: badge,
                                icon: segment.medium.icon,
                                tint: segment.tint,
                                active: segment.medium.isActive
                            )
                            .position(position)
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
        let curvature: CGFloat = abs(dy) < 10
            ? min(22, length * 0.14) * (segment.curveSign == 0 ? 0 : -abs(segment.curveSign))
            : min(28, length * 0.14) * segment.curveSign
        return CGPoint(
            x: mid.x - (dy / length) * curvature,
            y: mid.y + (dx / length) * curvature
        )
    }

    private func path(for segment: DeviceLinkSegment) -> Path {
        var p = Path()
        p.move(to: segment.from)
        if let c1 = segment.control1, let c2 = segment.control2 {
            p.addCurve(to: segment.to, control1: c1, control2: c2)
            return p
        }
        let ctrl = controlPoint(for: segment)
        if ctrl == segment.from || segment.curveSign == 0 {
            p.addLine(to: segment.to)
        } else {
            p.addQuadCurve(to: segment.to, control: ctrl)
        }
        return p
    }

    private func bezierPoint(t: CGFloat, segment: DeviceLinkSegment) -> CGPoint {
        let u = 1 - t
        if let c1 = segment.control1, let c2 = segment.control2 {
            let u2 = u * u
            let t2 = t * t
            return CGPoint(
                x: u2 * u * segment.from.x + 3 * u2 * t * c1.x + 3 * u * t2 * c2.x + t2 * t * segment.to.x,
                y: u2 * u * segment.from.y + 3 * u2 * t * c1.y + 3 * u * t2 * c2.y + t2 * t * segment.to.y
            )
        }
        let ctrl = controlPoint(for: segment)
        if segment.curveSign == 0 {
            return CGPoint(
                x: segment.from.x + (segment.to.x - segment.from.x) * t,
                y: segment.from.y + (segment.to.y - segment.from.y) * t
            )
        }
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
        // 离线链路没有介质色，选中时只靠节点光圈表达，不再加粗。
        let emphasized = segment.highlighted && segment.medium.isActive
        let weight: CGFloat = emphasized ? 1.6 : 1
        if emphasized {
            context.stroke(linkPath, with: .color(segment.tint.opacity(0.24)), style: StrokeStyle(lineWidth: 11, lineCap: .round))
        }
        let tint = segment.tint
        switch segment.medium {
        case .thunderbolt:
            let sheath = tint.opacity(scheme == .dark ? 0.24 : 0.16)
            context.stroke(linkPath, with: .color(sheath), style: StrokeStyle(lineWidth: 6.0 * weight, lineCap: .round))
            context.stroke(linkPath, with: .color(tint.opacity(scheme == .dark ? 0.88 : 0.82)), style: StrokeStyle(lineWidth: 2.0 * weight, lineCap: .round))
            drawTerminalNode(at: segment.from, tint: tint, in: &context)
            drawTerminalNode(at: segment.to, tint: tint, in: &context)
            if !reduceMotion {
                let progress = CGFloat((phase * 0.56).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: tint, in: &context)
            }
        case .wired:
            let sheath = tint.opacity(scheme == .dark ? 0.22 : 0.14)
            context.stroke(linkPath, with: .color(sheath), style: StrokeStyle(lineWidth: 5.2 * weight, lineCap: .round))
            context.stroke(linkPath, with: .color(tint.opacity(scheme == .dark ? 0.84 : 0.78)), style: StrokeStyle(lineWidth: 1.85 * weight, lineCap: .round))
            drawTerminalNode(at: segment.from, tint: tint, in: &context)
            drawTerminalNode(at: segment.to, tint: tint, in: &context)
            if !reduceMotion {
                let progress = CGFloat((phase * 0.44).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: tint, in: &context)
            }
        case .wifi, .tailscale:
            let dashPhase = reduceMotion ? 0 : CGFloat(-phase * 20)
            let sheath = tint.opacity(scheme == .dark ? 0.16 : 0.10)
            context.stroke(linkPath, with: .color(sheath), style: StrokeStyle(lineWidth: 4.4 * weight, lineCap: .round))
            context.stroke(
                linkPath,
                with: .color(tint.opacity(0.68)),
                style: StrokeStyle(lineWidth: 1.9 * weight, lineCap: .round, dash: [5, 6], dashPhase: dashPhase)
            )
            drawTerminalNode(at: segment.from, tint: tint, in: &context)
            drawTerminalNode(at: segment.to, tint: tint, in: &context)
            if !reduceMotion {
                let progress = CGFloat((phase * 0.38).truncatingRemainder(dividingBy: 1.0))
                drawPulse(along: segment, t: progress, tint: tint, in: &context)
            }
        case .offline:
            let dashPhase = (segment.reconnecting && !reduceMotion) ? CGFloat(-phase * 14) : 0
            context.stroke(
                linkPath,
                with: .color(DFPalette.tertiaryText(scheme).opacity(scheme == .dark ? 0.56 : 0.46)),
                style: StrokeStyle(lineWidth: 1.65, lineCap: .round, dash: [4.5, 5], dashPhase: dashPhase)
            )
            drawTerminalNode(at: segment.from, tint: DFPalette.tertiaryText(scheme), in: &context)
            drawTerminalNode(at: segment.to, tint: DFPalette.tertiaryText(scheme), in: &context)
        }

        if segment.directional && segment.medium.isActive {
            drawDirectionArrow(along: segment, tint: segment.tint, in: &context)
        }
    }

    private func drawTerminalNode(at point: CGPoint, tint: Color, in context: inout GraphicsContext) {
        let outer = CGRect(x: point.x - 4.2, y: point.y - 4.2, width: 8.4, height: 8.4)
        context.fill(Path(ellipseIn: outer), with: .color(DFPalette.surface(scheme)))
        context.stroke(Path(ellipseIn: outer), with: .color(tint.opacity(0.86)), lineWidth: 1.5)
        let inner = CGRect(x: point.x - 1.7, y: point.y - 1.7, width: 3.4, height: 3.4)
        context.fill(Path(ellipseIn: inner), with: .color(tint))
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
    var icon: DFLucideIcon? = nil
    let tint: Color
    var active: Bool = true
    var emphasized: Bool = true
    /// Selected link: label takes the medium color.
    var highlighted: Bool = false
    /// Fill that masks the link underneath; defaults to the floating surface.
    var backdrop: Color? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                DFIcon(icon, size: 11, lineWidth: 1.9)
                    .foregroundStyle(active ? tint : DFPalette.secondaryText(scheme))
            }
            Text(text)
                .font(DFType.tiny.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(highlighted ? tint : (active ? Color.primary : DFPalette.secondaryText(scheme)))
                .lineLimit(1)
        }
        .padding(.horizontal, DFSpace.s + 1)
        .padding(.vertical, 3.5)
        .background(
            backdrop ?? (emphasized ? DFPalette.glassSelectedBlockFill(scheme) : DFPalette.glassFloatingSurface(scheme)),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .strokeBorder(
                    highlighted ? tint.opacity(scheme == .dark ? 0.62 : 0.5) : (active ? tint.opacity(scheme == .dark ? 0.42 : 0.34) : DFPalette.glassBlockBorder(scheme)),
                    lineWidth: 0.75
                )
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: emphasized ? 5 : 2.5, y: 1.5)
    }
}
