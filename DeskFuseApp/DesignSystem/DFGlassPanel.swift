import SwiftUI

/// 苹果原生液态玻璃悬浮壳修饰器：
/// macOS 26+ 由 `HistoryPanelController` 直接以 AppKit `NSGlassEffectView` 作为面板根视图，
/// 避免 `NSViewRepresentable` 被 `NSHostingController` 折叠高度；此处仅叠加极轻的明度垫层以保持卡片层次。
/// macOS 14–15 自动降级为 `.regularMaterial` / `.thickMaterial` + 镜面高光边。
struct DFGlassPanelChrome: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme

    init(cornerRadius: CGFloat = DFRadius.glassShell) {
        self.cornerRadius = cornerRadius
    }

    func body(content: Content) -> some View {
        let outerShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .background { outerShape.fill(DFPalette.glassSurfaceScrim(scheme)) }
                .clipShape(outerShape)
        } else {
            content
                .background {
                    ZStack {
                        outerShape.fill(scheme == .dark ? AnyShapeStyle(.thickMaterial) : AnyShapeStyle(.regularMaterial))
                        outerShape.fill(DFPalette.glassSurfaceScrim(scheme))
                    }
                }
                .clipShape(outerShape)
                .overlay {
                    outerShape.strokeBorder(
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color.white.opacity(0.28), Color.white.opacity(0.08), Color.white.opacity(0.18)]
                                : [Color.white.opacity(0.92), Color.white.opacity(0.45), Color.white.opacity(0.84)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.25
                    )
                }
                .overlay {
                    outerShape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
        }
    }
}

/// 顶部胶囊轨道底座（用于筛选分段器或组合图标工具岛）。
struct DFGlassCapsuleTrack<Content: View>: View {
    let padding: CGFloat
    let luminous: Bool
    let legible: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var scheme

    init(
        padding: CGFloat = 3,
        luminous: Bool = false,
        legible: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.luminous = luminous
        self.legible = legible
        self.content = content
    }

    private var fill: Color {
        if luminous { return DFPalette.glassStageTrackFill(scheme) }
        if legible { return DFPalette.glassLegibleTrack(scheme) }
        return DFPalette.glassTrack(scheme)
    }

    var body: some View {
        content()
            .padding(padding)
            .background(fill, in: Capsule())
            .overlay {
                if luminous {
                    Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
            }
    }
}

struct DFHorizontalScrollEdges: Equatable {
    var canScrollLeading = false
    var canScrollTrailing = true
}

/// 可横向滚动的胶囊轨道底座：
/// - 内容未溢出时自动收紧到内容宽度，不拉伸空白；
/// - 内容溢出时保持外层完整圆角 `Capsule()` 不被裁成直边，内层在同心 `Capsule()` 内滚动，
///   并按真实可滚动方向动态叠加柔和边缘渐隐。
struct DFScrollableGlassCapsuleTrack<Content: View>: View {
    let padding: CGFloat
    let luminous: Bool
    let legible: Bool
    let alignment: Alignment
    let fadeWidth: CGFloat
    let scrollResetID: AnyHashable?
    let activeScrollTarget: AnyHashable?
    @ViewBuilder let content: () -> Content

    @State private var edges = DFHorizontalScrollEdges()
    @Environment(\.colorScheme) private var scheme

    init(
        padding: CGFloat = 3,
        luminous: Bool = false,
        legible: Bool = false,
        alignment: Alignment = .leading,
        fadeWidth: CGFloat = 20,
        scrollResetID: AnyHashable? = nil,
        activeScrollTarget: AnyHashable? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.luminous = luminous
        self.legible = legible
        self.alignment = alignment
        self.fadeWidth = fadeWidth
        self.scrollResetID = scrollResetID
        self.activeScrollTarget = activeScrollTarget
        self.content = content
    }

    private var fill: Color {
        if luminous { return DFPalette.glassStageTrackFill(scheme) }
        if legible { return DFPalette.glassLegibleTrack(scheme) }
        return DFPalette.glassTrack(scheme)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            DFGlassCapsuleTrack(padding: padding, luminous: luminous, legible: legible) {
                content()
            }
            .fixedSize(horizontal: true, vertical: false)

            scrollableTrack
        }
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    private var scrollableTrack: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                content()
                    .padding(padding)
                    .background {
                        DFHorizontalScrollEdgeObserver { next in
                            if edges != next {
                                edges = next
                            }
                        }
                    }
            }
            .id(scrollResetID)
            .scrollIndicators(.never)
            .fixedSize(horizontal: false, vertical: true)
            .mask {
                DFHorizontalEdgeFadeMask(
                    fadeLeading: edges.canScrollLeading,
                    fadeTrailing: edges.canScrollTrailing,
                    fadeWidth: fadeWidth
                )
            }
            .clipShape(Capsule())
            .background(fill, in: Capsule())
            .overlay {
                if luminous {
                    Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
            }
            .onChange(of: scrollResetID) { _, _ in
                edges = DFHorizontalScrollEdges()
            }
            .onChange(of: activeScrollTarget) { _, target in
                guard let target else { return }
                withMotion(DFMotion.snappy) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }
}

private struct DFHorizontalEdgeFadeMask: View {
    let fadeLeading: Bool
    let fadeTrailing: Bool
    let fadeWidth: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let ratio = min(0.24, max(0, fadeWidth / width))
            LinearGradient(
                stops: stops(ratio: ratio),
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    private func stops(ratio: CGFloat) -> [Gradient.Stop] {
        guard ratio > 0, fadeLeading || fadeTrailing else {
            return [.init(color: .black, location: 0), .init(color: .black, location: 1)]
        }
        var result: [Gradient.Stop] = []
        if fadeLeading {
            result.append(.init(color: .black.opacity(0), location: 0))
            result.append(.init(color: .black.opacity(0.75), location: ratio * 0.55))
            result.append(.init(color: .black, location: ratio))
        } else {
            result.append(.init(color: .black, location: 0))
        }
        if fadeTrailing {
            result.append(.init(color: .black, location: 1 - ratio))
            result.append(.init(color: .black.opacity(0.75), location: 1 - ratio * 0.55))
            result.append(.init(color: .black.opacity(0), location: 1))
        } else {
            result.append(.init(color: .black, location: 1))
        }
        return result
    }
}

private struct DFHorizontalScrollEdgeObserver: NSViewRepresentable {
    let onEdgesChanged: @MainActor (DFHorizontalScrollEdges) -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onEdgesChanged = onEdgesChanged
        return view
    }

    func updateNSView(_ view: ObserverNSView, context: Context) {
        view.onEdgesChanged = onEdgesChanged
        view.attachIfNeeded()
        DispatchQueue.main.async { [weak view] in
            view?.syncEdges()
        }
    }

    static func dismantleNSView(_ view: ObserverNSView, coordinator: Void) {
        view.detach()
    }

    @MainActor
    final class ObserverNSView: NSView {
        var onEdgesChanged: (@MainActor (DFHorizontalScrollEdges) -> Void)?

        private weak var observedScrollView: NSScrollView?
        private weak var observedClipView: NSClipView?
        private weak var observedDocumentView: NSView?
        private var lastReported: DFHorizontalScrollEdges?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if superview == nil {
                detach()
            } else {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.syncEdges()
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                detach()
            } else {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.syncEdges()
                }
            }
        }

        func attachIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            let clipView = scrollView.contentView
            let documentView = scrollView.documentView
            if observedScrollView === scrollView,
               observedClipView === clipView,
               observedDocumentView === documentView {
                return
            }
            detach()
            observedScrollView = scrollView
            observedClipView = clipView
            observedDocumentView = documentView

            clipView.postsBoundsChangedNotifications = true
            clipView.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.boundsDidChangeNotification, object: clipView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.frameDidChangeNotification, object: clipView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSScrollView.didLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            if let documentView {
                documentView.postsFrameChangedNotifications = true
                center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.frameDidChangeNotification, object: documentView)
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedScrollView = nil
            observedClipView = nil
            observedDocumentView = nil
            lastReported = nil
        }

        @objc private func handleScrollNotification(_ notification: Notification) {
            syncEdges()
        }

        func syncEdges() {
            guard let scrollView = observedScrollView ?? enclosingScrollView,
                  let documentView = scrollView.documentView else {
                return
            }
            let clipBounds = scrollView.contentView.bounds
            let originX = Double(clipBounds.origin.x + scrollView.contentInsets.left)
            let maxX = max(0.0, Double(documentView.frame.width - clipBounds.width))
            let next = DFHorizontalScrollEdges(
                canScrollLeading: originX > 1.0,
                canScrollTrailing: (maxX - originX) > 1.0
            )
            guard lastReported != next else { return }
            lastReported = next
            onEdgesChanged?(next)
        }
    }
}

/// 底部/顶栏高对比纯黑主操作胶囊（暗色模式反转为纯白）。
struct DFGlassPrimaryActionPill: View {
    let title: String
    let icon: DFLucideIcon?
    let keycap: String?
    let compact: Bool
    let disabled: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    init(
        _ title: String,
        icon: DFLucideIcon? = nil,
        keycap: String? = "↵",
        compact: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.keycap = keycap
        self.compact = compact
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    DFIcon(icon, size: compact ? 12 : 13, lineWidth: 2.0)
                }
                Text(title)
                    .font(compact ? DFType.detail.weight(.semibold) : DFType.section)
                    .lineLimit(1)
                if let keycap {
                    Text(keycap)
                        .font(DFType.caption.weight(.medium))
                        .lineLimit(1)
                        .opacity(0.75)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(DFPalette.glassPrimaryActionFg(scheme))
            .padding(.horizontal, compact ? 12 : 14)
            .frame(height: compact ? 28 : 30)
            .background(DFPalette.glassPrimaryActionBg(scheme), in: Capsule())
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.22 : 0.12), radius: 5, y: 2)
            .opacity(disabled ? 0.38 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
    }
}

/// 轻量圆角统计胶囊（如 `记录 128`、`同步 2 台`）。
struct DFGlassStatPill: View {
    let label: String
    let value: String
    var luminous: Bool = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(DFType.caption.weight(.medium))
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Text(value)
                .font(DFType.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .background(
            luminous ? DFPalette.glassStagePillFill(scheme) : DFPalette.glassPill(scheme),
            in: Capsule()
        )
        .overlay {
            if luminous {
                Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
            }
        }
    }
}

/// 卡片内轻量圆角微胶囊（字符数 / 快捷键 / OCR / 来源设备）；支持 `inverted` 反色高对比选中态。
struct DFGlassMicroBadge: View {
    let text: String
    let tint: Color?
    let inverted: Bool
    let luminous: Bool
    @Environment(\.colorScheme) private var scheme

    init(_ text: String, tint: Color? = nil, inverted: Bool = false, luminous: Bool = false) {
        self.text = text
        self.tint = tint
        self.inverted = inverted
        self.luminous = luminous
    }

    var body: some View {
        let fill: Color = if inverted {
            DFPalette.systemAccent
        } else if let tint {
            tint.opacity(scheme == .dark ? 0.20 : 0.11)
        } else if luminous {
            DFPalette.glassStagePillFill(scheme)
        } else {
            DFPalette.glassPill(scheme)
        }
        Text(text)
            .font(DFType.tiny.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(
                inverted ? Color.white : (tint ?? DFPalette.secondaryText(scheme))
            )
            .lineLimit(1)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(
                fill,
                in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
            )
            .overlay {
                if luminous && !inverted && tint == nil {
                    RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                        .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
            }
    }
}

// MARK: - 主窗口液态玻璃舞台、柔雾瓷块与原生悬浮胶囊原语

/// 主窗口底层液态玻璃垫层：
/// macOS 26+ 由 `MainWindowController` 以原生 `NSGlassEffectView` 承接整窗光学折射，
/// 此处仅叠加轻盈明度垫层；macOS 14–15 降级为 `NSVisualEffectView(.sidebar)`；
/// 开启「降低透明度」时自动退回高对比不透明表面。
struct DFGlassWindowChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(DFPalette.sidebar(scheme))
        } else if #available(macOS 26.0, *) {
            content.background(DFPalette.glassWindowScrim(scheme))
        } else {
            content.background {
                ZStack {
                    DFVisualEffect(material: .sidebar, blendingMode: .behindWindow)
                    DFPalette.glassWindowScrim(scheme)
                }
            }
        }
    }
}

/// 主窗口右侧实体内容舞台容器（纯净不透背景 + 柔和边界）。
struct DFGlassStageSheet: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        content
            .background(reduceTransparency ? DFPalette.contentCanvas(scheme) : DFPalette.glassStageFill(scheme))
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    DFPalette.line(scheme),
                    lineWidth: DFMetrics.hairline
                )
            }
            .shadow(color: DFShadow.sheetShadowColor(scheme), radius: 6, y: 1.5)
    }
}

/// 柔雾瓷块卡片修饰器（与剪贴板浮窗卡片同源：纯白/深雾大圆角块 + 细腻镜面边 + 系统强调色选中光晕）。
struct DFGlassBlockSurface: ViewModifier {
    var cornerRadius: CGFloat = DFRadius.block
    var selected: Bool = false
    var hovering: Bool = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    if reduceTransparency {
                        shape.fill(selected ? DFPalette.selectedSurface(scheme) : DFPalette.surface(scheme))
                    } else {
                        shape.fill(selected ? DFPalette.glassSelectedBlockFill(scheme) : DFPalette.glassBlockFill(scheme))
                        if selected {
                            shape.fill(DFPalette.glassSelectionWash(scheme))
                        }
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                if !selected && !reduceTransparency {
                    shape.strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.6)
                }
            }
            .overlay {
                shape.strokeBorder(
                    selected ? DFPalette.glassSelectionBorder(scheme)
                        : (hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme)),
                    lineWidth: selected ? 1.75 : 0.75
                )
            }
            .shadow(
                color: selected ? DFPalette.glassSelectionShadow(scheme)
                    : (hovering ? DFPalette.glassHoverShadow(scheme) : DFPalette.glassAmbientShadow(scheme)),
                radius: selected ? 11 : (hovering ? 9 : 6),
                y: selected ? 3.5 : 2
            )
    }
}

/// 点阵画布：设备网络图、远程屏幕与远程应用共用同一块凹槽底板（底色 + 20pt 点阵 + 细边）。
struct DFGlassCanvasWell<Content: View>: View {
    var cornerRadius: CGFloat = DFRadius.glassInner
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .background {
                ZStack {
                    shape.fill(DFPalette.glassCanvasWell(scheme))
                    Canvas { context, size in
                        let step: CGFloat = 20
                        var y: CGFloat = 10
                        while y < size.height {
                            var x: CGFloat = 10
                            while x < size.width {
                                context.fill(
                                    Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)),
                                    with: .color(DFPalette.glassCanvasDot(scheme))
                                )
                                x += step
                            }
                            y += step
                        }
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
            }
    }
}

/// 浮于彩色壁纸/画布或窗口内容之上的液态玻璃胶囊（macOS 26+ 使用原生 `.glassEffect`）。
struct DFGlassFloatingPill: ViewModifier {
    var interactive: Bool = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(DFPalette.elevated(scheme), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
                .shadow(color: DFShadow.rowColor, radius: 4, y: 1.5)
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 8, y: 2.5)
        } else {
            content
                .background {
                    ZStack {
                        Capsule().fill(.regularMaterial)
                        Capsule().fill(DFPalette.glassFloatingSurface(scheme))
                    }
                }
                .clipShape(Capsule())
                .overlay {
                    Capsule().strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.9)
                }
                .overlay {
                    Capsule().strokeBorder(DFPalette.glassDivider(scheme), lineWidth: DFMetrics.hairline)
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 8, y: 2.5)
        }
    }
}

/// 浮于画布/页面之上的圆角液态玻璃浮片（macOS 26+ 使用原生 `.glassEffect`）。
struct DFGlassFloatingSurface: ViewModifier {
    var cornerRadius: CGFloat = DFRadius.card
    var interactive: Bool = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(DFPalette.elevated(scheme), in: shape)
                .overlay {
                    shape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                }
                .shadow(color: DFShadow.rowColor, radius: 6, y: 2)
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    interactive ? .regular.interactive() : .regular,
                    in: .rect(cornerRadius: cornerRadius)
                )
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 10, y: 3)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.regularMaterial)
                        shape.fill(DFPalette.glassFloatingSurface(scheme))
                    }
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.9)
                }
                .overlay {
                    shape.strokeBorder(DFPalette.glassDivider(scheme), lineWidth: DFMetrics.hairline)
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 10, y: 3)
        }
    }
}

/// 玻璃系柔化发丝水平分割线。
struct DFGlassDivider: View {
    var inset: CGFloat = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        Rectangle()
            .fill(DFPalette.glassDivider(scheme))
            .frame(height: max(pixelLength, DFMetrics.hairline))
            .padding(.leading, inset)
    }
}

/// 玻璃系柔化发丝垂直分割线。
struct DFGlassVerticalDivider: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        Rectangle()
            .fill(DFPalette.glassDivider(scheme))
            .frame(width: max(pixelLength, DFMetrics.hairline))
    }
}

/// 浮窗同款胶囊瓷块搜索栏（用于主窗口液态玻璃页面）。
struct DFGlassSearchField: View {
    var placeholder: String
    @Binding var text: String
    var shortcut: String? = "⌘ F"
    var height: CGFloat = 34
    /// 非空时页面首次出现和每次请求变化都会聚焦搜索框。
    var focusRequest: Bool? = nil
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            DFIcon(.search, size: 13)
                .foregroundStyle(DFPalette.secondaryText(scheme))
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(DFType.body)
                .focused($focused)
            if text.isEmpty, let shortcut {
                Text(shortcut)
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.glassPill(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
            } else if !text.isEmpty {
                Button { text = "" } label: {
                    DFIcon(.xCircle, size: 13)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .background(DFPalette.glassBlockFill(scheme), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    focused ? DFPalette.glassSelectionBorder(scheme) : DFPalette.glassBlockBorder(scheme),
                    lineWidth: focused ? 1.25 : 0.75
                )
        }
        .shadow(
            color: focused ? DFPalette.glassSelectionShadow(scheme) : DFPalette.glassAmbientShadow(scheme),
            radius: focused ? 8 : 5,
            y: 1.5
        )
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .onChange(of: focusRequest, initial: true) { _, request in
            if request != nil { focused = true }
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: focused)
    }
}

/// 玻璃系次级胶囊按钮样式（清亮柔雾胶囊 + 细腻镜面描边 + 完整热区）。
struct DFGlassSecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, compact: compact)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let compact: Bool
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(compact ? DFType.caption.weight(.medium) : DFType.detail.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(Color.primary)
                .padding(.horizontal, compact ? 11 : 13)
                .frame(minHeight: compact ? 26 : 30)
                .background(
                    hovering ? DFPalette.glassSecondaryButtonHover(scheme) : DFPalette.glassSecondaryButtonFill(scheme),
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .strokeBorder(
                            hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: hovering ? 6 : 3.5, y: 1.5)
                .contentShape(Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.84 : 1) : 0.42)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// 玻璃系圆形图标按钮（热区 ≥ 26pt，悬停柔和提亮）。
struct DFGlassIconButtonStyle: ButtonStyle {
    var size: CGFloat = DFMetrics.iconButton

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, size: size)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let size: CGFloat
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(DFType.icon(.regular, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.primary.opacity(scheme == .dark ? 0.78 : 0.68))
                .frame(width: size, height: size)
                .background(
                    hovering ? DFPalette.glassSidebarHover(scheme) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
                .opacity(enabled ? 1 : 0.42)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == DFGlassSecondaryButtonStyle {
    static var dfGlassSecondary: DFGlassSecondaryButtonStyle { DFGlassSecondaryButtonStyle() }
    static func dfGlassSecondary(compact: Bool) -> DFGlassSecondaryButtonStyle {
        DFGlassSecondaryButtonStyle(compact: compact)
    }
}

extension ButtonStyle where Self == DFGlassIconButtonStyle {
    static var dfGlassIcon: DFGlassIconButtonStyle { DFGlassIconButtonStyle() }
    static func dfGlassIcon(size: CGFloat) -> DFGlassIconButtonStyle {
        DFGlassIconButtonStyle(size: size)
    }
}

extension View {
    func dfGlassWindowChrome() -> some View { modifier(DFGlassWindowChrome()) }
    func dfGlassStageSheet() -> some View { modifier(DFGlassStageSheet()) }
    func dfGlassBlock(
        cornerRadius: CGFloat = DFRadius.block,
        selected: Bool = false,
        hovering: Bool = false
    ) -> some View {
        modifier(DFGlassBlockSurface(cornerRadius: cornerRadius, selected: selected, hovering: hovering))
    }
    func dfGlassPill(interactive: Bool = false) -> some View {
        modifier(DFGlassFloatingPill(interactive: interactive))
    }
    func dfGlassFloatingSurface(cornerRadius: CGFloat = DFRadius.card, interactive: Bool = false) -> some View {
        modifier(DFGlassFloatingSurface(cornerRadius: cornerRadius, interactive: interactive))
    }
}
