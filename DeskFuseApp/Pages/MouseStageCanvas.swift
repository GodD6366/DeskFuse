import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Full-stage interactive mouse diagram supporting photo angles (side / top)
/// and the unified top-down schematic ("按钮布局") with floating callout cards,
/// crisp hairline leader lines, and subtle white anchor dots on the mouse.
struct MouseStageCanvas<ActionEditor: View, DPIEditor: View>: View {
    let model: MousePhotoModel?
    let mode: MousePhotoModel.CanvasMode
    let title: (MousePhotoModel.Control) -> String
    let state: (MousePhotoModel.Control) -> MousePhotoModel.MappingState
    let isInheritedFromGlobal: (MousePhotoModel.Control) -> Bool
    let liveDPI: Int?
    let liveWheelMode: HIDPPWheelMode?
    @ViewBuilder let actionEditor: ([MousePhotoModel.Control], @escaping () -> Void) -> ActionEditor
    @ViewBuilder let dpiEditor: (@escaping () -> Void) -> DPIEditor

    @State private var hoveredID: CanvasItemID?
    @State private var openID: CanvasItemID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum CanvasItemID: Hashable {
        case pin(UInt16)
        case dpi
    }

    private struct ResolvedCallout: Identifiable {
        let id: CanvasItemID
        let left: Bool
        let anchor: CGPoint
        let title: String
        let value: String
        let valueKind: ValueKind
        let pin: MousePhotoModel.Pin?

        enum ValueKind {
            case active
            case defaultValue
            case inherited
            case muted
            case warning
        }

        func point(in visual: CGRect) -> CGPoint {
            CGPoint(x: visual.minX + anchor.x * visual.width, y: visual.minY + anchor.y * visual.height)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let callouts = resolvedCallouts()
            let layout = computeLayout(in: size, callouts: callouts)
            let highlightedID = openID ?? hoveredID

            ZStack(alignment: .topLeading) {
                visualCenterpiece(in: layout.visual)
                    .id(VisualTransitionKey(model: model, mode: mode))
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))

                leaderLines(callouts: callouts, layout: layout, highlightedID: highlightedID)
                    .allowsHitTesting(false)

                ForEach(callouts) { callout in
                    if let card = layout.cards[callout.id] {
                        calloutCardTrigger(
                            callout: callout,
                            card: card,
                            highlighted: highlightedID == callout.id
                        )
                        .position(x: card.midX, y: card.midY)
                    }

                    anchorDotTrigger(
                        callout: callout,
                        highlighted: highlightedID == callout.id
                    )
                    .position(callout.point(in: layout.visual))
                }
            }
            .frame(width: size.width, height: size.height)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.snappy, value: mode)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.snappy, value: model)
        }
        .onChange(of: mode) { _, _ in
            hoveredID = nil
            openID = nil
        }
        .onChange(of: model) { _, _ in
            hoveredID = nil
            openID = nil
        }
    }

    private struct VisualTransitionKey: Hashable {
        let model: MousePhotoModel?
        let mode: MousePhotoModel.CanvasMode
    }

    // MARK: - Data Mapping

    private func resolvedCallouts() -> [ResolvedCallout] {
        let pins: [MousePhotoModel.Pin]
        switch mode {
        case .side:
            pins = model?.pins(.side) ?? MousePhotoModel.schematicPins(for: nil)
        case .top:
            pins = model?.pins(.top) ?? MousePhotoModel.schematicPins(for: nil)
        case .layout:
            pins = MousePhotoModel.schematicPins(for: model)
        }

        var items: [ResolvedCallout] = pins.map { pin in
            let label = pinTitle(pin)
            let (value, kind) = pinSummary(pin)
            return ResolvedCallout(
                id: .pin(pin.id),
                left: pin.left,
                anchor: pin.anchor,
                title: label,
                value: value,
                valueKind: kind,
                pin: pin
            )
        }

        if let liveDPI, (mode == .layout || mode == .top) {
            let anchor = mode == .layout ? CGPoint(x: 0.50, y: 0.64) : CGPoint(x: 0.56, y: 0.66)
            items.append(
                ResolvedCallout(
                    id: .dpi,
                    left: false,
                    anchor: anchor,
                    title: "指针",
                    value: "\(liveDPI.formatted()) DPI",
                    valueKind: .defaultValue,
                    pin: nil
                )
            )
        }
        return items
    }

    private func pinTitle(_ pin: MousePhotoModel.Pin) -> String {
        if pin.controls.count > 1 { return "滚轮" }
        let control = pin.controls[0]
        if control.id == 2 { return "中键" }
        return control.title
    }

    private func pinSummary(_ pin: MousePhotoModel.Pin) -> (String, ResolvedCallout.ValueKind) {
        if pin.controls.count > 1 {
            let editable = pin.controls.filter { state($0).allowsNewMapping }
            guard let primary = editable.first else {
                return ("暂不支持改键", .muted)
            }
            let configured = editable.filter { state($0) != .original }
            guard !configured.isEmpty else {
                return (title(primary), valueKind(for: state(primary), inherited: isInheritedFromGlobal(primary)))
            }
            if configured.count == 1, let only = configured.first {
                let onlyState = state(only)
                let label: String
                switch only.id {
                case 217: label = "左拨 · \(title(only))"
                case 218: label = "右拨 · \(title(only))"
                default: label = title(only)
                }
                return (label, valueKind(for: onlyState, inherited: isInheritedFromGlobal(only)))
            }
            let summaryKind: ResolvedCallout.ValueKind
            if configured.contains(where: { state($0) == .waitingForInputAccess }) {
                summaryKind = .warning
            } else if configured.contains(where: { state($0) == .active && !isInheritedFromGlobal($0) }) {
                summaryKind = .active
            } else if configured.contains(where: { state($0) == .active }) {
                summaryKind = .inherited
            } else {
                summaryKind = .muted
            }
            return ("已配置 \(configured.count) 项", summaryKind)
        }

        let control = pin.controls[0]
        let mappingState = state(control)
        if control.id == 0xC4, mappingState == .original, let liveWheelMode {
            let modeLabel = liveWheelMode == .ratchet ? "棘轮" : "自由滚动"
            return ("\(modeLabel) · 默认", .defaultValue)
        }
        return (title(control), valueKind(for: mappingState, inherited: isInheritedFromGlobal(control)))
    }

    private func valueKind(
        for mappingState: MousePhotoModel.MappingState,
        inherited: Bool
    ) -> ResolvedCallout.ValueKind {
        switch mappingState {
        case .active:
            return inherited ? .inherited : .active
        case .original:
            return .defaultValue
        case .disabled:
            return .muted
        case .waitingForInputAccess:
            return .warning
        case .hardwareUnavailable:
            return .muted
        }
    }

    // MARK: - Geometry Layout

    private struct StageLayout {
        let visual: CGRect
        let cards: [CanvasItemID: CGRect]
    }

    private func opaqueWidthFraction() -> CGFloat {
        switch mode {
        case .layout:
            return 0.84
        case .top:
            switch model {
            case .g502Lightspeed: return 0.46
            case .mxMaster3, .mxMaster4: return 0.58
            case .none: return 0.84
            }
        case .side:
            return 0.92
        }
    }

    private func computeLayout(in size: CGSize, callouts: [ResolvedCallout]) -> StageLayout {
        let cardWidth = min(176, max(134, size.width * 0.195))
        let cardHeight: CGFloat = 54
        let edgeInset: CGFloat = max(DFSpace.l, min(40, size.width * 0.04))
        let verticalInset: CGFloat = mode == .layout ? DFSpace.l : DFSpace.m

        let sourceSize: CGSize = switch mode {
        case .layout:
            MousePhotoModel.schematicSize
        case .top, .side:
            model?.photoSize ?? MousePhotoModel.schematicSize
        }

        let opaqueFraction = opaqueWidthFraction()
        let minLeaderGap: CGFloat = max(36, min(68, size.width * 0.055))
        let maxOpaqueWidth = max(140, size.width - 2 * (edgeInset + cardWidth + minLeaderGap))
        // Allow transparent photo side margins to extend behind the leader gap so the physical mouse stays commanding.
        let maxVisualWidth = maxOpaqueWidth / opaqueFraction
        let heightCap: CGFloat = mode == .layout ? 460 : 540
        let maxVisualHeight = min(heightCap, max(180, size.height - 2 * verticalInset))
        let visualBox = CGRect(
            x: (size.width - maxVisualWidth) / 2,
            y: (size.height - maxVisualHeight) / 2,
            width: maxVisualWidth,
            height: maxVisualHeight
        )
        let visual = MousePhotoModel.fittedPhoto(in: visualBox, source: sourceSize)

        // Position cards at a calm visual distance from the opaque mouse silhouette.
        let opaqueHalfWidth = (visual.width * opaqueFraction) / 2
        let opaqueLeft = visual.midX - opaqueHalfWidth
        let opaqueRight = visual.midX + opaqueHalfWidth
        let availableSideSpace = max(0, opaqueLeft - edgeInset - cardWidth)
        let preferredGap = min(84, max(36, availableSideSpace * 0.42))
        let leftCardX = max(edgeInset, opaqueLeft - preferredGap - cardWidth)
        let rightCardX = min(size.width - edgeInset - cardWidth, opaqueRight + preferredGap)

        var frames: [CanvasItemID: CGRect] = [:]
        let verticalSpacing: CGFloat = DFSpace.m
        let step = cardHeight + verticalSpacing

        for isLeft in [true, false] {
            let column = callouts
                .filter { $0.left == isLeft }
                .sorted { $0.anchor.y < $1.anchor.y }
            guard !column.isEmpty else { continue }

            let minY = verticalInset
            let maxY = max(minY, size.height - verticalInset - cardHeight)

            // First pass: ideal Y anchored directly to each dot, nudged downward on overlap.
            var ys: [CGFloat] = []
            for (index, item) in column.enumerated() {
                let ideal = item.point(in: visual).y - cardHeight / 2
                let remaining = CGFloat(column.count - index - 1)
                let upperBound = max(minY, maxY - remaining * step)
                let floorY = index == 0 ? minY : ys[index - 1] + step
                ys.append(max(floorY, min(ideal, upperBound)))
            }

            // Second pass: pull upward if bottom items got pushed down too far while room remains above.
            if let last = ys.last, last > maxY {
                ys[ys.count - 1] = maxY
                for index in stride(from: ys.count - 2, through: 0, by: -1) {
                    ys[index] = min(ys[index], ys[index + 1] - step)
                }
            }

            let columnX = isLeft ? leftCardX : rightCardX
            for (item, y) in zip(column, ys) {
                frames[item.id] = CGRect(x: columnX, y: y, width: cardWidth, height: cardHeight)
            }
        }

        return StageLayout(visual: visual, cards: frames)
    }

    // MARK: - Visual Centerpiece

    @ViewBuilder
    private func visualCenterpiece(in frame: CGRect) -> some View {
        switch mode {
        case .layout:
            MouseSchematicIllustration(model: model)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        case .top, .side:
            if let model,
               let image = Self.mouseImage(model: model, angle: mode == .top ? .top : .side) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: frame.width, height: frame.height)
                    .shadow(
                        color: Color.black.opacity(scheme == .dark ? 0.42 : 0.14),
                        radius: 18,
                        y: 10
                    )
                    .position(x: frame.midX, y: frame.midY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                MouseSchematicIllustration(model: model)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private static func mouseImage(model: MousePhotoModel, angle: MousePhotoModel.Angle) -> NSImage? {
        let name = model.imageName(angle)
        guard let url = Bundle.module.resourceURL?.appendingPathComponent("Resources/Mice/\(name).png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    // MARK: - Leader Lines

    private func leaderLines(
        callouts: [ResolvedCallout],
        layout: StageLayout,
        highlightedID: CanvasItemID?
    ) -> some View {
        Canvas { context, _ in
            for callout in callouts {
                guard let card = layout.cards[callout.id] else { continue }
                let point = callout.point(in: layout.visual)
                let start = CGPoint(x: callout.left ? card.maxX : card.minX, y: card.midY)
                let active = highlightedID == callout.id

                var path = Path()
                path.move(to: start)
                if abs(start.y - point.y) <= 2.5 {
                    path.addLine(to: point)
                } else {
                    let dx = point.x - start.x
                    let stub = min(20, abs(dx) * 0.28) * (dx >= 0 ? 1 : -1)
                    path.addLine(to: CGPoint(x: start.x + stub, y: start.y))
                    path.addLine(to: point)
                }

                let lineColor = active
                    ? DFPalette.accent.opacity(0.92)
                    : DFPalette.secondaryText(scheme).opacity(scheme == .dark ? 0.46 : 0.36)
                context.stroke(
                    path,
                    with: .color(lineColor),
                    style: StrokeStyle(lineWidth: active ? 1.5 : 1, lineCap: .round, lineJoin: .round)
                )
            }
        }
    }

    // MARK: - Callout Card & Anchor Dot Triggers

    private func calloutCardTrigger(
        callout: ResolvedCallout,
        card: CGRect,
        highlighted: Bool
    ) -> some View {
        let presented = Binding(
            get: { openID == callout.id },
            set: { isPresented in
                if isPresented {
                    openID = callout.id
                } else if openID == callout.id {
                    openID = nil
                }
            }
        )
        return Button {
            openID = callout.id
        } label: {
            calloutCardBody(callout: callout, width: card.width, height: card.height, highlighted: highlighted)
        }
        .buttonStyle(MouseCalloutButtonStyle())
        .accessibilityLabel("\(callout.title)，按键卡片")
        .accessibilityValue(callout.value)
        .onHover { inside in
            if inside {
                hoveredID = callout.id
            } else if hoveredID == callout.id {
                hoveredID = nil
            }
        }
        .popover(isPresented: presented, arrowEdge: callout.left ? .trailing : .leading) {
            popoverContent(for: callout) { openID = nil }
        }
    }

    private func anchorDotTrigger(
        callout: ResolvedCallout,
        highlighted: Bool
    ) -> some View {
        Button {
            openID = callout.id
        } label: {
            ZStack {
                if highlighted {
                    Circle()
                        .fill(DFPalette.accent.opacity(0.22))
                        .frame(width: 20, height: 20)
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: highlighted ? 10 : 8.5, height: highlighted ? 10 : 8.5)
                    .overlay {
                        Circle()
                            .strokeBorder(
                                highlighted ? DFPalette.accent : Color.black.opacity(0.28),
                                lineWidth: highlighted ? 1.8 : 1
                            )
                    }
                    .shadow(color: Color.black.opacity(0.28), radius: 3, y: 1)
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
            .animation(reduceMotion ? nil : DFMotion.snappy, value: highlighted)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(callout.title)，鼠标热点")
        .accessibilityValue(callout.value)
        .onHover { inside in
            if inside {
                hoveredID = callout.id
            } else if hoveredID == callout.id {
                hoveredID = nil
            }
        }
    }

    private func calloutCardBody(
        callout: ResolvedCallout,
        width: CGFloat,
        height: CGFloat,
        highlighted: Bool
    ) -> some View {
        let alignment: HorizontalAlignment = callout.left ? .trailing : .leading
        let frameAlignment: Alignment = callout.left ? .trailing : .leading

        let valueColor: Color = switch callout.valueKind {
        case .active:
            DFPalette.accent
        case .defaultValue:
            Color.primary
        case .inherited, .muted:
            DFPalette.secondaryText(scheme)
        case .warning:
            DFPalette.warning
        }

        let cardShape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)

        return VStack(alignment: alignment, spacing: DFSpace.xxs + 1) {
            Text(callout.title)
                .font(DFType.caption)
                .dfSecondaryText()
                .lineLimit(1)

            HStack(spacing: 5) {
                if callout.left {
                    statusDotIfNeeded(for: callout.valueKind)
                }
                Text(callout.value)
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                if !callout.left {
                    statusDotIfNeeded(for: callout.valueKind)
                }
            }
        }
        .padding(.horizontal, DFSpace.m)
        .frame(width: width, height: height, alignment: frameAlignment)
        .dfGlassBlock(cornerRadius: DFRadius.card, selected: highlighted, hovering: highlighted)
        .contentShape(cardShape)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: highlighted)
    }

    @ViewBuilder
    private func statusDotIfNeeded(for kind: ResolvedCallout.ValueKind) -> some View {
        switch kind {
        case .warning:
            Circle()
                .fill(DFPalette.warning)
                .frame(width: 5.5, height: 5.5)
        case .active:
            Circle()
                .fill(DFPalette.accent)
                .frame(width: 5.5, height: 5.5)
        case .defaultValue, .inherited, .muted:
            EmptyView()
        }
    }

    @ViewBuilder
    private func popoverContent(for callout: ResolvedCallout, dismiss: @escaping () -> Void) -> some View {
        if let pin = callout.pin {
            actionEditor(pin.controls, dismiss)
        } else {
            dpiEditor(dismiss)
        }
    }
}

private struct MouseCalloutButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : DFMotion.snappy, value: configuration.isPressed)
    }
}

// MARK: - Sculpted Vector Top-Down Mouse Schematic ("按钮布局")

/// Matte sculpted top-down mouse illustration drawn in pure vector Canvas so
/// the "按钮布局" view stays razor sharp at every scale in light & dark mode.
struct MouseSchematicIllustration: View {
    let model: MousePhotoModel?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let bodyPath = mouseBodyPath(in: CGRect(origin: .zero, size: size))

            // Grounded ambient drop shadow
            context.drawLayer { layer in
                layer.addFilter(.shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.55 : 0.26),
                    radius: 18,
                    x: 0,
                    y: 12
                ))
                layer.fill(bodyPath, with: .color(Color(white: scheme == .dark ? 0.24 : 0.28)))
            }

            // Sculpted matte body shell
            context.drawLayer { shell in
                shell.clip(to: bodyPath)

                let baseGradient = Gradient(stops: [
                    .init(color: Color(white: scheme == .dark ? 0.36 : 0.40), location: 0.0),
                    .init(color: Color(white: scheme == .dark ? 0.30 : 0.34), location: 0.38),
                    .init(color: Color(white: scheme == .dark ? 0.24 : 0.27), location: 0.78),
                    .init(color: Color(white: scheme == .dark ? 0.19 : 0.21), location: 1.0),
                ])
                shell.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .linearGradient(
                        baseGradient,
                        startPoint: CGPoint(x: w * 0.5, y: 0),
                        endPoint: CGPoint(x: w * 0.5, y: h)
                    )
                )

                // Soft sculptural dome highlight on the palm & crown
                let sheen = Gradient(colors: [
                    Color.white.opacity(scheme == .dark ? 0.13 : 0.16),
                    Color.white.opacity(0.0),
                ])
                shell.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .radialGradient(
                        sheen,
                        center: CGPoint(x: w * 0.50, y: h * 0.34),
                        startRadius: w * 0.04,
                        endRadius: w * 0.54
                    )
                )

                // Darkened sculpted outer contour shading
                let edgeShadow = Gradient(colors: [
                    Color.black.opacity(0.0),
                    Color.black.opacity(0.22),
                ])
                shell.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .radialGradient(
                        edgeShadow,
                        center: CGPoint(x: w * 0.50, y: h * 0.48),
                        startRadius: w * 0.28,
                        endRadius: h * 0.56
                    )
                )

                // Center button split line (from front lip to wheel well)
                var centerSeam = Path()
                centerSeam.move(to: CGPoint(x: w * 0.50, y: h * 0.03))
                centerSeam.addLine(to: CGPoint(x: w * 0.50, y: h * 0.15))
                shell.stroke(centerSeam, with: .color(Color.black.opacity(0.45)), lineWidth: 1.2)

                // Lower seam behind scroll/mode well
                var lowerCenterSeam = Path()
                lowerCenterSeam.move(to: CGPoint(x: w * 0.50, y: h * 0.34))
                lowerCenterSeam.addLine(to: CGPoint(x: w * 0.50, y: h * 0.435))
                shell.stroke(lowerCenterSeam, with: .color(Color.black.opacity(0.32)), lineWidth: 1.0)

                // Curved horizontal paddle seam across the shell (matching Screenshot 3)
                var crossSeam = Path()
                crossSeam.move(to: CGPoint(x: w * 0.06, y: h * 0.405))
                crossSeam.addQuadCurve(
                    to: CGPoint(x: w * 0.94, y: h * 0.405),
                    control: CGPoint(x: w * 0.50, y: h * 0.465)
                )
                shell.stroke(crossSeam, with: .color(Color.black.opacity(0.38)), lineWidth: 1.1)

                var crossHighlight = Path()
                crossHighlight.move(to: CGPoint(x: w * 0.08, y: h * 0.408))
                crossHighlight.addQuadCurve(
                    to: CGPoint(x: w * 0.92, y: h * 0.408),
                    control: CGPoint(x: w * 0.50, y: h * 0.468)
                )
                shell.stroke(crossHighlight, with: .color(Color.white.opacity(0.08)), lineWidth: 0.7)

                // Subtle left-edge hardware features clipped cleanly to shell contour
                drawSideButtons(in: &shell, size: size)
            }

            // Crisp specular rim on mouse outline
            context.stroke(
                bodyPath,
                with: .linearGradient(
                    Gradient(colors: [
                        Color.white.opacity(scheme == .dark ? 0.22 : 0.28),
                        Color.white.opacity(0.06),
                        Color.black.opacity(0.28),
                    ]),
                    startPoint: CGPoint(x: w * 0.5, y: h * 0.03),
                    endPoint: CGPoint(x: w * 0.5, y: h * 0.96)
                ),
                lineWidth: 1.1
            )

            // Machined metallic scroll wheel
            drawScrollWheel(in: &context, size: size)

            // Center mode-shift / G9 button when applicable
            if model != nil {
                drawCenterButton(in: &context, size: size, yCenter: model == .g502Lightspeed ? 0.39 : 0.37)
            }
        }
    }

    private func mouseBodyPath(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var p = Path()
        // Top-left shoulder -> front curve -> top-right shoulder
        p.move(to: CGPoint(x: w * 0.165, y: h * 0.095))
        p.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.035),
            control1: CGPoint(x: w * 0.185, y: h * 0.042),
            control2: CGPoint(x: w * 0.34, y: h * 0.035)
        )
        p.addCurve(
            to: CGPoint(x: w * 0.835, y: h * 0.095),
            control1: CGPoint(x: w * 0.66, y: h * 0.035),
            control2: CGPoint(x: w * 0.815, y: h * 0.042)
        )
        // Right flank: slight waist pinch then smooth palm swell
        p.addCurve(
            to: CGPoint(x: w * 0.87, y: h * 0.44),
            control1: CGPoint(x: w * 0.865, y: h * 0.20),
            control2: CGPoint(x: w * 0.855, y: h * 0.33)
        )
        p.addCurve(
            to: CGPoint(x: w * 0.895, y: h * 0.72),
            control1: CGPoint(x: w * 0.885, y: h * 0.55),
            control2: CGPoint(x: w * 0.92, y: h * 0.63)
        )
        // Rounded tail
        p.addCurve(
            to: CGPoint(x: w * 0.50, y: h * 0.962),
            control1: CGPoint(x: w * 0.865, y: h * 0.875),
            control2: CGPoint(x: w * 0.71, y: h * 0.962)
        )
        p.addCurve(
            to: CGPoint(x: w * 0.105, y: h * 0.72),
            control1: CGPoint(x: w * 0.29, y: h * 0.962),
            control2: CGPoint(x: w * 0.135, y: h * 0.875)
        )
        // Left flank mirroring the right flank
        p.addCurve(
            to: CGPoint(x: w * 0.13, y: h * 0.44),
            control1: CGPoint(x: w * 0.08, y: h * 0.63),
            control2: CGPoint(x: w * 0.115, y: h * 0.55)
        )
        p.addCurve(
            to: CGPoint(x: w * 0.165, y: h * 0.095),
            control1: CGPoint(x: w * 0.145, y: h * 0.33),
            control2: CGPoint(x: w * 0.135, y: h * 0.20)
        )
        p.closeSubpath()
        return p
    }

    private func drawScrollWheel(in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let wellRect = CGRect(
            x: w * 0.44,
            y: h * 0.145,
            width: w * 0.12,
            height: h * 0.20
        )
        let wellPath = Path(roundedRect: wellRect, cornerRadius: wellRect.width * 0.5)
        context.fill(wellPath, with: .color(Color(white: 0.10)))
        context.stroke(wellPath, with: .color(Color.white.opacity(0.10)), lineWidth: 0.8)

        let wheelRect = wellRect.insetBy(dx: w * 0.017, dy: h * 0.014)
        let wheelPath = Path(roundedRect: wheelRect, cornerRadius: wheelRect.width * 0.45)
        let metalGradient = Gradient(stops: [
            .init(color: Color(white: 0.34), location: 0.0),
            .init(color: Color(white: 0.78), location: 0.28),
            .init(color: Color(white: 0.92), location: 0.48),
            .init(color: Color(white: 0.68), location: 0.72),
            .init(color: Color(white: 0.28), location: 1.0),
        ])
        context.fill(
            wheelPath,
            with: .linearGradient(
                metalGradient,
                startPoint: CGPoint(x: wheelRect.midX, y: wheelRect.minY),
                endPoint: CGPoint(x: wheelRect.midX, y: wheelRect.maxY)
            )
        )

        // Fine machined ribs
        context.drawLayer { ribs in
            ribs.clip(to: wheelPath)
            let ribCount = 13
            for i in 1..<ribCount {
                let y = wheelRect.minY + wheelRect.height * CGFloat(i) / CGFloat(ribCount)
                var line = Path()
                line.move(to: CGPoint(x: wheelRect.minX, y: y))
                line.addLine(to: CGPoint(x: wheelRect.maxX, y: y))
                ribs.stroke(line, with: .color(Color.black.opacity(0.32)), lineWidth: 0.9)
            }
        }
    }

    private func drawCenterButton(in context: inout GraphicsContext, size: CGSize, yCenter: CGFloat) {
        let w = size.width
        let h = size.height
        let well = CGRect(
            x: w * 0.464,
            y: h * (yCenter - 0.036),
            width: w * 0.072,
            height: h * 0.072
        )
        let wellPath = Path(roundedRect: well, cornerRadius: well.width * 0.48)
        context.fill(wellPath, with: .color(Color(white: 0.11)))

        let cap = well.insetBy(dx: w * 0.01, dy: h * 0.008)
        let capPath = Path(roundedRect: cap, cornerRadius: cap.width * 0.46)
        context.fill(
            capPath,
            with: .linearGradient(
                Gradient(colors: [Color(white: 0.42), Color(white: 0.24)]),
                startPoint: CGPoint(x: cap.midX, y: cap.minY),
                endPoint: CGPoint(x: cap.midX, y: cap.maxY)
            )
        )
    }

    private func drawSideButtons(in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height

        func drawEdgePill(x: CGFloat, y: CGFloat, pillHeight: CGFloat, metallic: Bool = false) {
            let rect = CGRect(
                x: w * x - w * 0.028,
                y: h * y - h * pillHeight / 2,
                width: w * 0.052,
                height: h * pillHeight
            )
            let pill = Path(roundedRect: rect, cornerRadius: rect.width * 0.48)
            if metallic {
                context.fill(
                    pill,
                    with: .linearGradient(
                        Gradient(colors: [Color(white: 0.45), Color(white: 0.82), Color(white: 0.35)]),
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )
            } else {
                context.fill(pill, with: .color(Color(white: 0.14)))
                context.stroke(pill, with: .color(Color.white.opacity(0.14)), lineWidth: 0.7)
            }
        }

        switch model {
        case .none:
            drawEdgePill(x: 0.132, y: 0.455, pillHeight: 0.092)
            drawEdgePill(x: 0.122, y: 0.585, pillHeight: 0.092)
        case .mxMaster3, .mxMaster4:
            drawEdgePill(x: 0.138, y: 0.35, pillHeight: 0.072, metallic: true)
            drawEdgePill(x: 0.132, y: 0.445, pillHeight: 0.084)
            drawEdgePill(x: 0.122, y: 0.565, pillHeight: 0.084)
            drawEdgePill(x: 0.112, y: 0.695, pillHeight: 0.095)
        case .g502Lightspeed:
            drawEdgePill(x: 0.175, y: 0.265, pillHeight: 0.074)
            drawEdgePill(x: 0.160, y: 0.380, pillHeight: 0.074)
            drawEdgePill(x: 0.136, y: 0.495, pillHeight: 0.082)
            drawEdgePill(x: 0.122, y: 0.615, pillHeight: 0.082)
            drawEdgePill(x: 0.112, y: 0.740, pillHeight: 0.088)
        }
    }
}
