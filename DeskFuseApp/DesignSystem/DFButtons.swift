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
            configuration.label
                .font(compact ? DFType.detail : DFType.bodyMedium)
                .lineLimit(1)
                .padding(.horizontal, compact ? DFSpace.s + 2 : DFMetrics.controlInset)
                .frame(minHeight: compact ? DFMetrics.compactControlHeight : DFMetrics.controlHeight)
                .foregroundStyle(foreground)
                .background(background, in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .overlay {
                    if kind == .secondary || kind == .plain {
                        RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                            .strokeBorder(DFPalette.line(scheme).opacity(hovering ? 1 : 0.8), lineWidth: DFMetrics.hairline)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .opacity(enabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
                .scaleEffect(configuration.isPressed ? 0.985 : 1)
                .animation(DFMotion.snappy, value: hovering)
                .onHover { hovering = $0 }
        }

        private var foreground: Color {
            switch kind {
            case .primary, .destructive: .white
            case .secondary: .primary
            case .plain: DFPalette.accent
            }
        }

        private var background: Color {
            switch kind {
            case .primary:
                hovering ? DFPalette.accentFill.opacity(0.88) : DFPalette.accentFill
            case .destructive:
                hovering ? DFPalette.danger.opacity(0.88) : DFPalette.danger
            case .secondary:
                hovering ? DFPalette.controlPressed(scheme) : DFPalette.elevated(scheme)
            case .plain:
                hovering ? DFPalette.accentFaint : .clear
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
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: size, height: size)
                .background(hovering ? DFPalette.control(scheme) : .clear,
                            in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                .contentShape(Rectangle())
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
