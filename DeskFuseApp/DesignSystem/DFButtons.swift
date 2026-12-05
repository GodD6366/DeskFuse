import SwiftUI

struct DFButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, plain, destructive }

    var kind: Kind = .secondary
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        DFButtonBody(configuration: configuration, kind: kind, compact: compact)
    }

    private struct DFButtonBody: View {
        let configuration: Configuration
        let kind: Kind
        let compact: Bool
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            let pillShape = Capsule()
            configuration.label
                .font(compact ? DFType.caption.weight(.semibold) : DFType.detail.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, compact ? DFSpace.s + 4 : DFMetrics.controlInset + 3)
                .frame(minHeight: compact ? DFMetrics.compactControlHeight : DFMetrics.controlHeight - 2)
                .foregroundStyle(foreground)
                .background(background, in: pillShape)
                .overlay {
                    if kind == .secondary || (kind == .primary && !enabled) {
                        pillShape
                            .strokeBorder(
                                hovering && enabled ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme),
                                lineWidth: 0.75
                            )
                    } else if kind == .plain && hovering {
                        pillShape
                            .strokeBorder(DFPalette.systemAccent.opacity(0.24), lineWidth: DFMetrics.hairline)
                    }
                }
                .shadow(
                    color: enabled ? shadowColor : .clear,
                    radius: kind == .plain ? 0 : (hovering ? 6 : 4),
                    y: kind == .plain ? 0 : 1.5
                )
                .contentShape(pillShape)
                .opacity(enabled ? (configuration.isPressed ? 0.84 : 1) : (kind == .primary ? 1 : 0.45))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(DFMotion.snappy, value: hovering)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary:
                enabled ? DFPalette.glassPrimaryActionFg(scheme) : DFPalette.tertiaryText(scheme)
            case .destructive: .white
            case .secondary: .primary
            case .plain: DFPalette.systemAccent
            }
        }

        private var background: Color {
            switch kind {
            case .primary:
                if !enabled {
                    DFPalette.glassTrack(scheme)
                } else {
                    hovering ? DFPalette.glassPrimaryActionBg(scheme).opacity(0.86) : DFPalette.glassPrimaryActionBg(scheme)
                }
            case .destructive:
                hovering ? DFPalette.danger.opacity(0.88) : DFPalette.danger
            case .secondary:
                hovering ? DFPalette.glassSecondaryButtonHover(scheme) : DFPalette.glassSecondaryButtonFill(scheme)
            case .plain:
                hovering ? DFPalette.accentFaint : .clear
            }
        }

        private var shadowColor: Color {
            switch kind {
            case .primary:
                Color.black.opacity(scheme == .dark ? 0.24 : 0.12)
            case .destructive:
                DFPalette.danger.opacity(0.20)
            case .secondary:
                DFPalette.glassAmbientShadow(scheme)
            case .plain:
                .clear
            }
        }
    }
}

struct DFIconButtonStyle: ButtonStyle {
    var size: CGFloat = DFMetrics.iconButton

    func makeBody(configuration: Configuration) -> some View {
        DFIconBody(configuration: configuration, size: size)
    }

    private struct DFIconBody: View {
        let configuration: Configuration
        let size: CGFloat
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(DFType.icon(.regular, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.primary.opacity(scheme == .dark ? 0.78 : 0.68))
                .frame(width: size, height: size)
                .background(hovering ? DFPalette.glassSidebarHover(scheme) : .clear,
                            in: Circle())
                .contentShape(Circle())
                .opacity(enabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed ? 0.94 : 1)
                .animation(DFMotion.snappy, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == DFButtonStyle {
    static var dfPrimary: DFButtonStyle { DFButtonStyle(kind: .primary) }
    static var dfSecondary: DFButtonStyle { DFButtonStyle(kind: .secondary) }
    static var dfPlain: DFButtonStyle { DFButtonStyle(kind: .plain) }
    static var dfDestructive: DFButtonStyle { DFButtonStyle(kind: .destructive) }
    static func df(_ kind: DFButtonStyle.Kind, compact: Bool = false) -> DFButtonStyle {
        DFButtonStyle(kind: kind, compact: compact)
    }
}

extension ButtonStyle where Self == DFIconButtonStyle {
    static var dfIcon: DFIconButtonStyle { DFIconButtonStyle() }
    static func dfIcon(size: CGFloat) -> DFIconButtonStyle { DFIconButtonStyle(size: size) }
}

struct DFPressScaleButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.985
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .animation(reduceMotion ? nil : DFMotion.snappy, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == DFPressScaleButtonStyle {
    static var dfPressScale: DFPressScaleButtonStyle { DFPressScaleButtonStyle() }
}

struct DFActionButton: View {
    let title: String
    var symbol: String? = nil
    var help: String? = nil
    var kind: DFButtonStyle.Kind = .secondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: DFSpace.xs + 1) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
        }
        .buttonStyle(.df(kind))
        .accessibilityLabel(title)
    }
}

struct DFControlLabel: ViewModifier {
    var compact = false
    func body(content: Content) -> some View {
        content
            .font(compact ? DFType.detail : DFType.bodyMedium)
            .lineLimit(1)
    }
}
