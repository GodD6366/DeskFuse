import AppKit
import SwiftUI

// MARK: - 背景与表面

struct DFVisualEffect: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var isEmphasized = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        view.isEmphasized = isEmphasized
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.isEmphasized = isEmphasized
    }
}

private struct DFWorkspaceStyle: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.background(DFPalette.canvas(scheme))
    }
}

private struct DFSecondaryText: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View { content.foregroundStyle(DFPalette.secondaryText(scheme)) }
}

private struct DFCanvas: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.background(DFPalette.canvas(scheme))
    }
}

private struct DFCardSurface: ViewModifier {
    var radius: CGFloat = DFRadius.block
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(DFPalette.surface(scheme), in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
            }
            .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 6, y: 1.5)
    }
}

private struct DFControlSurface: ViewModifier {
    var radius: CGFloat = DFRadius.control
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(DFPalette.glassStagePillFill(scheme), in: shape)
            .overlay {
                shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
            }
    }
}

private struct DFFloatingStyle: ViewModifier {
    var opaque = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        content
            .background {
                if opaque || reduceTransparency {
                    DFPalette.glassSelectedBlockFill(scheme)
                } else {
                    ZStack {
                        DFVisualEffect(material: .popover)
                        DFPalette.glassFloatingSurface(scheme)
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                if !reduceTransparency {
                    shape.strokeBorder(DFPalette.glassSpecularBorder(scheme), lineWidth: 0.9)
                }
            }
            .overlay {
                shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
            }
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.34 : 0.14), radius: 24, y: 10)
    }
}

private struct DFContentSheet: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        content
            .background(reduceTransparency ? DFPalette.contentCanvas(scheme) : DFPalette.glassSheetFill(scheme))
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
            }
            .shadow(color: DFShadow.sheetShadowColor(scheme), radius: 6, y: 1.5)
    }
}

extension View {
    func dfWorkspace() -> some View { modifier(DFWorkspaceStyle()) }
    func dfCanvas() -> some View { modifier(DFCanvas()) }
    func dfSecondaryText() -> some View { modifier(DFSecondaryText()) }
    func dfCard(radius: CGFloat = DFRadius.block) -> some View { modifier(DFCardSurface(radius: radius)) }
    func dfContentSheet() -> some View { modifier(DFContentSheet()) }
    func dfControlSurface(radius: CGFloat = DFRadius.control) -> some View { modifier(DFControlSurface(radius: radius)) }
    func dfFloating(opaque: Bool = false) -> some View { modifier(DFFloatingStyle(opaque: opaque)) }
}

// MARK: - 基础件

struct DFDivider: View {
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

struct DFVerticalDivider: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        Rectangle()
            .fill(DFPalette.glassDivider(scheme))
            .frame(width: max(pixelLength, DFMetrics.hairline))
    }
}

struct DFTopBar: View {
    let icon: DFLucideIcon
    let title: String
    var subtitle: String? = nil
    var badge: String? = nil
    var showSidebarToggle: Bool = false
    var onToggleSidebar: (() -> Void)? = nil
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var onBack: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var trailing: AnyView? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: DFSpace.s) {
            DFGlassCapsuleTrack(padding: 3, luminous: true) {
                HStack(spacing: 1) {
                    if showSidebarToggle {
                        Button {
                            onToggleSidebar?()
                        } label: {
                            DFIcon(.panelLeft, size: 14, lineWidth: 1.7)
                        }
                        .buttonStyle(.dfGlassIcon(size: 26))
                        .accessibilityLabel("显示侧栏")

                        Rectangle()
                            .fill(DFPalette.glassDivider(scheme))
                            .frame(width: DFMetrics.hairline, height: 13)
                            .padding(.horizontal, 2)
                    }

                    Button {
                        onBack?()
                    } label: {
                        DFIcon(.chevronLeft, size: 13.5)
                    }
                    .buttonStyle(.dfGlassIcon(size: 26))
                    .disabled(!canGoBack)
                    .accessibilityLabel("后退")

                    Button {
                        onForward?()
                    } label: {
                        DFIcon(.chevronRight, size: 13.5)
                    }
                    .buttonStyle(.dfGlassIcon(size: 26))
                    .disabled(!canGoForward)
                    .accessibilityLabel("前进")
                }
            }
            .fixedSize()

            HStack(spacing: DFSpace.s - 1) {
                DFIcon(icon, size: 14.5, lineWidth: 1.8)
                    .foregroundStyle(DFPalette.systemAccent)
                Text(title)
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.opacity)
                if let subtitle {
                    DFIcon(.chevronRight, size: 11)
                        .dfSecondaryText()
                        .opacity(0.6)
                    Text(subtitle)
                        .font(DFType.body)
                        .dfSecondaryText()
                        .contentTransition(.opacity)
                }
                if let badge {
                    DFBadge(text: badge, tone: .beta)
                }
            }
            .padding(.leading, 4)
            .animation(reduceMotion ? nil : DFMotion.page, value: title)
            .animation(reduceMotion ? nil : DFMotion.page, value: subtitle)

            Spacer(minLength: DFSpace.s)
            if let trailing { trailing }
        }
        .padding(.leading, showSidebarToggle ? DFMetrics.trafficLightsInset : DFMetrics.pageInset)
        .padding(.trailing, DFMetrics.pageInset)
        .frame(height: DFMetrics.topBarHeight + 2)
        .contentShape(Rectangle())
    }
}

struct DFScrollPage<Content: View>: View {
    var maxWidth: CGFloat? = DFMetrics.formMaxWidth
    var spacing: CGFloat = DFSpace.xl
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                content
            }
            .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: maxWidth == nil ? .leading : .center)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFMetrics.pageTopInset)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
    }
}

struct DFAdaptiveColumns: Layout {
    var sideWidth: CGFloat = DFMetrics.sideColumnWidth
    var mainMinWidth: CGFloat = DFMetrics.mainColumnMinWidth
    var spacing: CGFloat = DFSpace.xl
    var equalHeight = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 900
        if width >= mainMinWidth + sideWidth + spacing {
            let mainWidth = width - sideWidth - spacing
            let mainHeight = subviews.first?.sizeThatFits(.init(width: mainWidth, height: nil)).height ?? 0
            let sideHeight = subviews.last?.sizeThatFits(.init(width: sideWidth, height: nil)).height ?? 0
            return CGSize(width: width, height: equalHeight ? max(mainHeight, sideHeight) : max(mainHeight, sideHeight))
        }
        let mainHeight = subviews.first?.sizeThatFits(.init(width: width, height: nil)).height ?? 0
        let sideHeight = subviews.last?.sizeThatFits(.init(width: width, height: nil)).height ?? 0
        return CGSize(width: width, height: mainHeight + spacing + sideHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 2 else { return }
        if bounds.width >= mainMinWidth + sideWidth + spacing {
            let mainWidth = bounds.width - sideWidth - spacing
            subviews[0].place(at: bounds.origin, proposal: .init(width: mainWidth, height: bounds.height))
            subviews[1].place(at: CGPoint(x: bounds.maxX - sideWidth, y: bounds.minY),
                              proposal: .init(width: sideWidth, height: bounds.height))
        } else {
            let mainHeight = subviews[0].sizeThatFits(.init(width: bounds.width, height: nil)).height
            subviews[0].place(at: bounds.origin, proposal: .init(width: bounds.width, height: mainHeight))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + mainHeight + spacing),
                              proposal: .init(width: bounds.width, height: nil))
        }
    }
}

// MARK: - 标题与卡片

struct DFPageHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .top, spacing: DFSpace.l) {
            if let icon {
                DFIconTile(icon: icon, tone: .accent, size: 38)
                    .padding(.top, 1)
            } else if let symbol {
                DFIconTile(symbol: symbol, tone: .accent, size: 38)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                Text(title).font(DFType.pageTitle)
                if let subtitle {
                    Text(subtitle)
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DFSpace.s)
            trailing
        }
    }
}

extension DFPageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, icon: DFLucideIcon? = nil) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, icon: icon) { EmptyView() }
    }
}

struct DFSectionLabel: View {
    let title: String
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    var trailing: String? = nil

    init(_ title: String, symbol: String? = nil, icon: DFLucideIcon? = nil, trailing: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.icon = icon
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: DFSpace.xs + 2) {
            if let icon {
                DFIcon(icon, size: 12)
                    .dfSecondaryText()
            } else if let symbol {
                Image(systemName: symbol)
                    .font(DFType.icon(.small, weight: .semibold))
                    .dfSecondaryText()
            }
            Text(title)
                .font(DFType.section)
                .dfSecondaryText()
            Spacer(minLength: DFSpace.s)
            if let trailing {
                Text(trailing).font(DFType.caption).dfSecondaryText()
            }
        }
        .padding(.leading, 2)
    }
}

struct DFSection<Content: View>: View {
    var title: String? = nil
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    var footer: String? = nil
    var padding: CGFloat = DFMetrics.cardPadding
    @ViewBuilder var content: Content

    init(_ title: String, symbol: String? = nil, icon: DFLucideIcon? = nil, footer: String? = nil,
         padding: CGFloat = DFMetrics.cardPadding, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.icon = icon
        self.footer = footer
        self.padding = padding
        self.content = content()
    }

    init(symbol: String? = nil, icon: DFLucideIcon? = nil, footer: String? = nil,
         padding: CGFloat = DFMetrics.cardPadding, @ViewBuilder content: () -> Content) {
        self.title = nil
        self.symbol = symbol
        self.icon = icon
        self.footer = footer
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            if let title { DFSectionLabel(title, symbol: symbol, icon: icon) }
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .dfCard()
            if let footer {
                Text(footer)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DFSpace.xs)
            }
        }
    }
}

struct DFCardHeader<Trailing: View>: View {
    let title: String
    var symbol: String? = nil
    var detail: String? = nil
    @ViewBuilder var trailing: Trailing

    init(_ title: String, symbol: String? = nil, detail: String? = nil,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            if let symbol {
                DFIconTile(symbol: symbol, tone: .accent, size: 34)
            }
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(title).font(DFType.title)
                if let detail {
                    Text(detail).font(DFType.detail).dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DFSpace.s)
            trailing
        }
    }
}

extension DFCardHeader where Trailing == EmptyView {
    init(_ title: String, symbol: String? = nil, detail: String? = nil) {
        self.init(title, symbol: symbol, detail: detail) { EmptyView() }
    }
}

// MARK: - 行与控件

struct DFSettingRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    var badge: String? = nil
    @ViewBuilder var control: Control

    init(title: String, detail: String? = nil, symbol: String? = nil, badge: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.badge = badge
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            if let symbol {
                Image(systemName: symbol)
                    .font(DFType.icon(.regular, weight: .medium))
                    .dfSecondaryText()
                    .frame(width: 22)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                HStack(spacing: DFSpace.xs) {
                    Text(title).font(DFType.body)
                    if let badge { DFBadge(text: badge, tone: .beta) }
                }
                if let detail {
                    Text(detail).font(DFType.detail).dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DFSpace.s)
            control
        }
        .frame(minHeight: DFMetrics.cardRowHeight)
    }
}

struct DFToggleRow: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    var badge: String? = nil
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, symbol: String? = nil, badge: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.badge = badge
        self._isOn = isOn
    }

    var body: some View {
        DFSettingRow(title: title, detail: detail, symbol: symbol, badge: badge) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(title)
        }
    }
}

struct DFValueRow: View {
    let title: String
    let value: String
    var selectable = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DFSpace.m) {
            Text(title).font(DFType.detail).dfSecondaryText()
            Spacer(minLength: DFSpace.s)
            Text(value)
                .font(DFType.detail)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .frame(minHeight: DFMetrics.rowHeight)
    }
}

struct DFSidebarRow: View {
    let title: String
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    var selected = false
    var badge: String? = nil
    var trailingText: String? = nil
    var trailingTone: DFTone? = nil
    var selectionNamespace: Namespace.ID? = nil
    var selectionID: String = "sidebar-selection"
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
        HStack(spacing: 9) {
            if let icon {
                DFIcon(icon, size: 15, lineWidth: selected ? 1.85 : 1.65)
                    .foregroundStyle(selected ? DFPalette.systemAccent : Color.primary.opacity(0.68))
                    .frame(width: 18)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(DFType.icon(.regular, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? DFPalette.systemAccent : Color.secondary)
                    .frame(width: 18)
            }
            Text(title)
                .font(selected ? DFType.bodyMedium.weight(.semibold) : DFType.body)
                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.84))
                .lineLimit(1)
            Spacer(minLength: DFSpace.xs)
            if let badge { DFBadge(text: badge, tone: .beta) }
            if let trailingText {
                Text(trailingText)
                    .font(DFType.caption.monospacedDigit())
                    .foregroundStyle(trailingTone == nil || trailingTone == .neutral ? DFPalette.tertiaryText(scheme) : (trailingTone?.color ?? DFPalette.tertiaryText(scheme)))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background {
            if selected {
                if let selectionNamespace {
                    shape
                        .fill(DFPalette.glassSidebarSelection(scheme))
                        .overlay {
                            shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3, y: 1)
                        .matchedGeometryEffect(id: selectionID, in: selectionNamespace)
                } else {
                    shape
                        .fill(DFPalette.glassSidebarSelection(scheme))
                        .overlay {
                            shape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3, y: 1)
                }
            } else if hovering {
                shape
                    .fill(DFPalette.glassSidebarHover(scheme))
            }
        }
        .contentShape(shape)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hovering = $0 }
    }
}

struct DFBadge: View {
    let text: String
    var tone: DFTone = .beta
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
        Text(text)
            .font(DFType.tiny.weight(.semibold))
            .foregroundStyle(tone == .beta && scheme == .light ? DFPalette.warning.opacity(0.95) : tone.color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(tone.color.opacity(scheme == .dark ? 0.22 : 0.16), in: shape)
            .overlay {
                shape.strokeBorder(tone.color.opacity(scheme == .dark ? 0.28 : 0.30), lineWidth: DFMetrics.hairline)
            }
            .accessibilityLabel(text)
    }
}

struct DFStatusPill: View {
    let text: String
    var tone: DFTone = .neutral
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone == .neutral ? DFPalette.secondaryText(scheme) : tone.color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(DFType.caption.weight(.medium))
                .foregroundStyle(tone == .neutral ? DFPalette.secondaryText(scheme) : tone.color)
        }
        .padding(.horizontal, DFSpace.s + 1)
        .padding(.vertical, 3.5)
        .background(
            tone == .neutral ? DFPalette.glassPill(scheme) : tone.softFill,
            in: Capsule()
        )
        .overlay {
            Capsule().strokeBorder(
                tone == .neutral ? DFPalette.glassBlockBorder(scheme) : tone.color.opacity(0.20),
                lineWidth: DFMetrics.hairline
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }
}

struct DFIconTile: View {
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    var tone: DFTone = .accent
    var size: CGFloat = 34

    init(symbol: String, tone: DFTone = .accent, size: CGFloat = 34) {
        self.symbol = symbol
        self.icon = nil
        self.tone = tone
        self.size = size
    }

    init(icon: DFLucideIcon, tone: DFTone = .accent, size: CGFloat = 34) {
        self.symbol = nil
        self.icon = icon
        self.tone = tone
        self.size = size
    }

    var body: some View {
        Group {
            if let icon {
                DFIcon(icon, size: size < 30 ? 13 : 16, lineWidth: 1.8)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(DFType.icon(size < 30 ? .small : .regular, weight: .semibold))
            }
        }
        .foregroundStyle(tone.color)
        .frame(width: size, height: size)
        .background(tone.softFill, in: RoundedRectangle(cornerRadius: size < 30 ? DFRadius.badge : DFRadius.control, style: .continuous))
        .accessibilityHidden(true)
    }
}

// MARK: - 提示与空态

struct DFNotice: View {
    var tone: DFTone = .neutral
    var title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
        HStack(alignment: .top, spacing: DFSpace.m) {
            DFIcon(icon, size: 15, lineWidth: 1.9)
                .foregroundStyle(tone.color)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(title).font(DFType.bodyMedium)
                if let message {
                    Text(message).font(DFType.detail).dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DFSpace.s)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.df(.secondary, compact: true))
            }
            if let onDismiss {
                Button(action: onDismiss) { DFIcon(.x, size: 13) }
                    .buttonStyle(.dfIcon)
                    .accessibilityLabel("关闭提示")
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .padding(.vertical, DFSpace.m)
        .background {
            ZStack {
                shape.fill(DFPalette.glassBlockFill(scheme))
                shape.fill(tone.softFill.opacity(scheme == .dark ? 0.95 : 0.78))
            }
        }
        .overlay {
            shape.strokeBorder(tone.color.opacity(0.28), lineWidth: 0.75)
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 6, y: 2)
    }

    private var icon: DFLucideIcon {
        switch tone {
        case .success: .checkCircle
        case .warning, .danger: .alert
        case .accent, .neutral, .beta: .info
        }
    }
}

struct DFEmptyState: View {
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    var title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: DFSpace.m) {
            if let icon {
                DFIcon(icon, size: 36, lineWidth: 1.5)
                    .foregroundStyle(DFPalette.secondaryText(scheme).opacity(0.65))
                    .frame(height: 40)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(DFType.icon(.display, weight: .light))
                    .foregroundStyle(DFPalette.secondaryText(scheme).opacity(0.55))
                    .frame(height: 40)
            }
            Text(title).font(DFType.title)
            if let message {
                Text(message)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: DFSpace.s) {
                if let actionTitle, let action {
                    Button(actionTitle, action: action).buttonStyle(.dfPrimary)
                }
                if let secondaryTitle, let secondaryAction {
                    Button(secondaryTitle, action: secondaryAction).buttonStyle(.dfSecondary)
                }
            }
            .padding(.top, DFSpace.xs)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .padding(DFSpace.xl)
        .accessibilityElement(children: .contain)
    }
}

struct DFDisclosure<Content: View>: View {
    let title: String
    var symbol: String? = nil
    var icon: DFLucideIcon? = nil
    @ViewBuilder var content: Content
    let summary: String?
    let onExpand: (() -> Void)?
    @State private var expanded: Bool
    @Environment(\.colorScheme) private var scheme

    init(_ title: String, symbol: String? = nil, icon: DFLucideIcon? = nil, summary: String? = nil,
         initiallyExpanded: Bool = false, onExpand: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.summary = summary
        self.onExpand = onExpand
        self._expanded = State(initialValue: initiallyExpanded)
        self.title = title
        self.symbol = symbol
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withMotion(DFMotion.snappy) {
                    expanded.toggle()
                } completion: {
                    if expanded { onExpand?() }
                }
            } label: {
                HStack(spacing: DFSpace.s) {
                    if let icon {
                        DFIcon(icon, size: 13).dfSecondaryText()
                    } else if let symbol {
                        Image(systemName: symbol).font(DFType.icon(.small)).dfSecondaryText()
                    }
                    Text(title).font(DFType.body)
                    Spacer()
                    if let summary {
                        Text(summary).font(DFType.detail).dfSecondaryText()
                    }
                    DFIcon(.chevronRight, size: 12)
                        .dfSecondaryText()
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .frame(minHeight: DFMetrics.cardRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                content
                    .padding(.bottom, DFSpace.s)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            DFDivider()
        }
    }
}

// MARK: - 选择器

struct DFSegmented<Value: Hashable>: View {
    var options: [(value: Value, title: String)]
    @Binding var selection: Value
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var segmentNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let active = selection == option.value
                Button {
                    withMotion(DFMotion.snappy) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(DFType.caption.weight(active ? .semibold : .medium))
                        .lineLimit(1)
                        .padding(.horizontal, DFSpace.s + 2)
                        .frame(maxWidth: .infinity, minHeight: 26)
                        .foregroundStyle(active ? Color.primary : DFPalette.secondaryText(scheme))
                        .background {
                            if active {
                                Capsule()
                                    .fill(DFPalette.glassActivePill(scheme))
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                                    }
                                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1.5)
                                    .matchedGeometryEffect(id: "df-segmented-pill", in: segmentNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selection)
        .padding(3)
        .background(DFPalette.glassTrack(scheme), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
        }
    }
}

struct DFMenuPicker<Value: Hashable>: View {
    var accessibilityLabel: String
    var options: [(value: Value, title: String)]
    @Binding var selection: Value
    var width: CGFloat = 200
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: DFSpace.s) {
                Text(options.first(where: { $0.value == selection })?.title ?? "—")
                    .font(DFType.detail.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: DFSpace.xs)
                Image(systemName: "chevron.up.chevron.down")
                    .font(DFType.icon(.micro, weight: .semibold))
                    .dfSecondaryText()
            }
            .padding(.horizontal, DFSpace.s + 3)
            .frame(width: width, height: DFMetrics.compactControlHeight + 2)
            .background(DFPalette.glassSecondaryButtonFill(scheme), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
            }
            .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 3.5, y: 1)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - 品牌与视觉小组件

struct DeskFuseBrandMark: View {
    var size: CGFloat = 22
    @Environment(\.colorScheme) private var scheme

    static func image(dark: Bool) -> NSImage? {
        let name = dark ? "DeskFuse-icon-1024" : "DeskFuse-icon-light-1024"
        let urls: [URL?] = [
            Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources"),
            Bundle.module.url(forResource: name, withExtension: "png"),
            Bundle.main.url(forResource: name, withExtension: "png"),
        ]
        for url in urls.compactMap({ $0 }) {
            if let image = NSImage(contentsOf: url) {
                return image
            }
        }
        return nil
    }

    static func statusIcon() -> NSImage? {
        let urls: [URL?] = [
            Bundle.module.url(forResource: "deskfuse-status-icon", withExtension: "png", subdirectory: "Resources"),
            Bundle.module.url(forResource: "deskfuse-status-icon", withExtension: "png"),
            Bundle.main.url(forResource: "deskfuse-status-icon", withExtension: "png"),
        ]
        for url in urls.compactMap({ $0 }) {
            if let image = NSImage(contentsOf: url) {
                image.isTemplate = true
                image.size = NSSize(width: 18, height: 18)
                return image
            }
        }
        return nil
    }

    var body: some View {
        Group {
            if let image = Self.image(dark: scheme == .dark) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                DFIcon(.clipboard, size: size * 0.72)
                    .foregroundStyle(DFPalette.accent)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct DFSearchField: View {
    var placeholder: String
    @Binding var text: String
    var shortcut: String? = nil
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DFSpace.s) {
            DFIcon(.search, size: 13)
                .dfSecondaryText()
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(DFType.body)
                .focused($focused)
            if text.isEmpty, let shortcut {
                Text(shortcut)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .opacity(0.65)
            } else if !text.isEmpty {
                Button { text = "" } label: {
                    DFIcon(.xCircle, size: 13)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, DFSpace.m)
        .frame(height: 36)
        .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .strokeBorder(DFPalette.accent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

struct DFStatChip: View {
    let symbol: String
    let text: String
    var tone: DFTone = .neutral

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(DFType.icon(.micro, weight: .semibold))
            Text(text).font(DFType.caption.weight(.medium)).monospacedDigit()
        }
        .foregroundStyle(tone == .neutral ? Color.secondary : tone.color)
        .padding(.horizontal, DFSpace.s)
        .frame(height: 24)
        .background(tone.softFill, in: Capsule())
        .overlay { Capsule().strokeBorder(tone.color.opacity(0.12), lineWidth: DFMetrics.hairline) }
    }
}

struct DFKeyboardHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: DFSpace.xs) {
            Text(keys)
                .font(DFType.keycap)
                .dfSecondaryText()
                .lineLimit(1)
            Text(label).font(DFType.caption).dfSecondaryText().lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct DFHoverCard: ViewModifier {
    var active = false
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .dfGlassBlock(cornerRadius: DFRadius.card, selected: active, hovering: hovering)
            .animation(DFMotion.snappy, value: hovering)
            .onHover { hovering = $0 }
    }
}
