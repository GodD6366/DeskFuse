import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Numbers belong to controls, never to the current camera angle. The schematic
/// includes every binding, including grouped wheel actions and off-camera keys.
struct MouseButtonMap {
    enum Group: String, CaseIterable {
        case side = "侧键"
        case basic = "基本按键"
        case extra = "扩展控制"
    }

    struct Entry: Identifiable {
        let number: Int
        let group: Group
        let pin: MousePhotoModel.Pin?
        let top: CGPoint?
        let side: CGPoint?
        var id: Int { number }

        func anchor(in mode: MousePhotoModel.CanvasMode) -> CGPoint? {
            switch mode {
            case .layout: pin?.anchor ?? CGPoint(x: 0.50, y: 0.64)
            case .top: top
            case .side: side
            }
        }

        func preview(from mode: MousePhotoModel.CanvasMode) -> MousePhotoModel.CanvasMode {
            if anchor(in: mode) != nil { return mode }
            if side != nil { return .side }
            return top != nil ? .top : .layout
        }
    }

    let entries: [Entry]

    init(model: MousePhotoModel?, hasDPI: Bool) {
        let pins = MousePhotoModel.schematicPins(for: model)
        let side = model?.pins(.side) ?? []
        let top = model?.pins(.top) ?? []
        let groups: [(Group, [UInt16])] = [
            (.side, [4, 3]), (.basic, [StandardMouseControl.primaryID, 1, 2])
        ]
        var result: [Entry] = []
        func append(_ pin: MousePhotoModel.Pin, group: Group) {
            result.append(Entry(number: result.count + 1, group: group, pin: pin,
                                top: top.first { $0.id == pin.id }?.anchor,
                                side: side.first { $0.id == pin.id }?.anchor))
        }
        for (group, ids) in groups {
            for id in ids {
                if let pin = pins.first(where: { $0.id == id }) { append(pin, group: group) }
            }
        }
        for pin in pins where !result.contains(where: { $0.pin?.id == pin.id }) {
            append(pin, group: .extra)
        }
        if hasDPI {
            result.append(Entry(number: result.count + 1, group: .extra, pin: nil,
                                top: CGPoint(x: 0.56, y: 0.66), side: nil))
        }
        entries = result
    }
}

struct MouseStageCanvas<Scope: View, Sync: View, ActionEditor: View, DPIEditor: View>: View {
    let model: MousePhotoModel?
    let title: (MousePhotoModel.Control) -> String
    let state: (MousePhotoModel.Control) -> MousePhotoModel.MappingState
    let isInheritedFromGlobal: (MousePhotoModel.Control) -> Bool
    let liveDPI: Int?
    let liveWheelMode: HIDPPWheelMode?
    @ViewBuilder let scope: () -> Scope
    @ViewBuilder let sync: () -> Sync
    @ViewBuilder let actionEditor: ([MousePhotoModel.Control], @escaping () -> Void) -> ActionEditor
    @ViewBuilder let dpiEditor: (@escaping () -> Void) -> DPIEditor

    private struct Trigger: Equatable {
        let number: Int
        let onPhoto: Bool
    }

    private enum ValueKind { case active, defaultValue, inherited, muted, warning }

    @State private var selectedMode: MousePhotoModel.CanvasMode?
    @State private var hovered: Trigger?
    @State private var editor: Trigger?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let entries = MouseButtonMap(model: model, hasDPI: liveDPI != nil).entries
        let focus = entries.first { $0.number == (editor ?? hovered)?.number }
        let mode = selectedMode ?? MousePhotoModel.defaultMode(for: model)
        GeometryReader { geometry in
            HStack(spacing: DFSpace.l) {
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    scope()
                    mappingList(entries)
                    sync()
                }
                .frame(width: min(460, max(342, geometry.size.width * 0.46)))

                VStack(spacing: 0) {
                    if model != nil {
                        DFSegmented(
                            options: MousePhotoModel.availableModes(for: model).map { ($0, $0.title) },
                            selection: Binding(get: { mode }, set: { selectedMode = $0 })
                        )
                        .frame(maxWidth: 248)
                        .padding(.top, DFSpace.l)
                    }
                    diagram(entries, mode: mode)
                    HStack(spacing: DFSpace.s) {
                        if let focus {
                            Text(name(focus)).font(DFType.bodyMedium)
                            Text(value(focus).0).font(DFType.detail).dfSecondaryText()
                        } else {
                            Text("悬停查看按键位置，点按编号编辑").font(DFType.detail).dfSecondaryText()
                        }
                    }
                    .lineLimit(1)
                    .frame(height: 28)
                    .padding(.horizontal, DFSpace.m)
                    .padding(.bottom, DFSpace.m)
                }
                .background {
                    let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
                    shape.fill(LinearGradient(colors: [DFPalette.accentSoft, DFPalette.glassCanvasWell(scheme),
                                                       DFPalette.accentFaint], startPoint: .topLeading, endPoint: .bottomTrailing))
                    shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous))
            }
        }
        .onChange(of: editor ?? hovered) { _, source in
            // Leave this angle visible when moving from the list to the matching hotspot.
            guard let source, !source.onPhoto,
                  let entry = entries.first(where: { $0.number == source.number }) else { return }
            selectedMode = entry.preview(from: mode)
        }
        .onChange(of: model) { _, _ in
            selectedMode = nil
            hovered = nil
            editor = nil
        }
    }

    private func mappingList(_ entries: [MouseButtonMap.Entry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    ForEach(MouseButtonMap.Group.allCases, id: \.self) { group in
                        let rows = entries.filter { $0.group == group }
                        if !rows.isEmpty {
                            VStack(alignment: .leading, spacing: DFSpace.xs) {
                                Text(group.rawValue).font(DFType.section).dfSecondaryText()
                                    .padding(.leading, DFSpace.xs)
                                VStack(spacing: 0) {
                                    ForEach(rows) { entry in
                                        if entry.id != rows.first?.id { DFDivider().padding(.leading, 46) }
                                        trigger(entry, onPhoto: false).id(entry.id)
                                    }
                                }
                                .dfGlassBlock(cornerRadius: DFRadius.card)
                            }
                        }
                    }
                }
                .padding(.horizontal, DFSpace.xs)
                .padding(.bottom, DFSpace.s)
            }
            .onChange(of: editor ?? hovered) { _, source in
                if let source, source.onPhoto { proxy.scrollTo(source.number) }
            }
        }
    }

    private func diagram(_ entries: [MouseButtonMap.Entry], mode: MousePhotoModel.CanvasMode) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let frame = visualFrame(size, mode: mode)
            let diameter = min(size.width, size.height) * 0.87
            ZStack(alignment: .topLeading) {
                ForEach([0.72, 1.0, 1.28], id: \.self) { ratio in
                    Circle()
                        .stroke(DFPalette.accent.opacity(0.11), lineWidth: 1)
                        .frame(width: diameter * ratio, height: diameter * ratio)
                        .position(x: size.width / 2, y: size.height / 2)
                }
                visualCenterpiece(in: frame, mode: mode)
                    .id(mode)
                    .transition(.opacity)
                ForEach(entries) { entry in
                    if let anchor = entry.anchor(in: mode) {
                        trigger(entry, onPhoto: true)
                            .position(x: frame.minX + anchor.x * frame.width,
                                      y: frame.minY + anchor.y * frame.height)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .animation(reduceMotion ? nil : DFMotion.page, value: mode)
        }
    }

    private func visualFrame(_ size: CGSize, mode: MousePhotoModel.CanvasMode) -> CGRect {
        let source = mode == .layout ? MousePhotoModel.schematicSize : model?.photoSize ?? MousePhotoModel.schematicSize
        // Top photos have transparent horizontal margins. Fit the mouse itself.
        let fraction: CGFloat = mode == .top ? (model == .g502Lightspeed ? 0.46 : 0.58) : 1
        let width = max(1, size.width - 40) / fraction
        let height = max(1, min(460, size.height - 36))
        let box = CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
        return MousePhotoModel.fittedPhoto(in: box, source: source)
    }

    private func trigger(_ entry: MouseButtonMap.Entry, onPhoto: Bool) -> some View {
        let source = Trigger(number: entry.number, onPhoto: onPhoto)
        let highlighted = (editor ?? hovered)?.number == entry.number
        let (action, kind) = value(entry)
        let color = kind == .warning ? DFPalette.warning : DFPalette.accent
        let filled = highlighted || kind == .active || kind == .warning
        let badge = Text(String(entry.number))
            .font(DFType.keycap.weight(.semibold))
            .foregroundStyle(filled ? Color.white : (onPhoto ? Color.black : DFPalette.secondaryText(scheme)))
            .frame(width: 22, height: 22)
            .background(filled ? color : (onPhoto ? Color.white : DFPalette.glassNestedTrack(scheme)), in: Circle())
        return Button {
            editor = source
        } label: {
            if onPhoto {
                badge
                    .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
                    .frame(width: 28, height: 28)
                    .background(highlighted ? color.opacity(0.4) : Color.clear, in: Circle())
                    .contentShape(Circle())
            } else {
                HStack(spacing: DFSpace.s) {
                    badge
                    Text(name(entry)).font(DFType.bodyMedium).layoutPriority(1)
                    Spacer(minLength: DFSpace.xs)
                    Text(action).font(DFType.detail)
                        .foregroundStyle(filled ? color : DFPalette.secondaryText(scheme))
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                    DFIcon(.chevronRight, size: 12).dfSecondaryText()
                }
                .padding(.horizontal, DFSpace.m)
                .frame(maxWidth: .infinity, minHeight: 43)
                .background(highlighted ? DFPalette.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: DFRadius.row))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(entry.number)，\(name(entry))")
        .accessibilityValue(action)
        .onHover { inside in
            if inside { hovered = source }
            else if hovered == source { hovered = nil }
        }
        .popover(isPresented: Binding(
            get: { editor == source },
            set: { if !$0 && editor == source { editor = nil } }
        ), arrowEdge: onPhoto ? .trailing : .leading) {
            if let pin = entry.pin {
                actionEditor(pin.controls) { editor = nil }
            } else {
                dpiEditor { editor = nil }
            }
        }
    }

    private func name(_ entry: MouseButtonMap.Entry) -> String {
        guard let pin = entry.pin else { return "指针速度" }
        return pinTitle(pin)
    }

    private func value(_ entry: MouseButtonMap.Entry) -> (String, ValueKind) {
        guard let pin = entry.pin else { return ("\((liveDPI ?? 0).formatted()) DPI", .defaultValue) }
        return pinSummary(pin)
    }

    private func pinTitle(_ pin: MousePhotoModel.Pin) -> String {
        if pin.controls.count > 1 { return "滚轮" }
        let control = pin.controls[0]
        if control.id == 2 { return "中键" }
        return control.title
    }

    private func pinSummary(_ pin: MousePhotoModel.Pin) -> (String, ValueKind) {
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
            let summaryKind: ValueKind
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
    ) -> ValueKind {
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

    // MARK: - Visual Centerpiece

    @ViewBuilder
    private func visualCenterpiece(in frame: CGRect, mode: MousePhotoModel.CanvasMode) -> some View {
        switch mode {
        case .layout:
            MouseSchematicIllustration(model: model)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        case .top, .side:
            if let model,
               let image = MousePhotoCache.image(model: model, angle: mode == .top ? .top : .side) {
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
}

@MainActor
private enum MousePhotoCache {
    private static let photos = NSCache<NSString, NSImage>()

    static func image(model: MousePhotoModel, angle: MousePhotoModel.Angle) -> NSImage? {
        let name = model.imageName(angle)
        if let cached = photos.object(forKey: name as NSString) { return cached }
        guard let url = Bundle.module.resourceURL?.appendingPathComponent("Resources/Mice/\(name).png"),
              let image = NSImage(contentsOf: url) else { return nil }
        photos.setObject(image, forKey: name as NSString)
        return image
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
