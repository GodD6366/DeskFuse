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
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var scheme

    init(padding: CGFloat = 3, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .background(DFPalette.glassTrack(scheme), in: Capsule())
    }
}

/// 底部/顶栏高对比纯黑主操作胶囊（暗色模式反转为纯白）。
struct DFGlassPrimaryActionPill: View {
    let title: String
    let keycap: String?
    let disabled: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    init(_ title: String, keycap: String? = "↵", disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.keycap = keycap
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(DFType.section)
                if let keycap {
                    Text(keycap)
                        .font(DFType.caption.weight(.medium))
                        .opacity(0.75)
                }
            }
            .foregroundStyle(DFPalette.glassPrimaryActionFg(scheme))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(DFPalette.glassPrimaryActionBg(scheme), in: Capsule())
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.22 : 0.12), radius: 5, y: 2)
            .opacity(disabled ? 0.38 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .disabled(disabled)
    }
}

/// 轻量圆角统计胶囊（如 `记录 128`、`同步 2 台`）。
struct DFGlassStatPill: View {
    let label: String
    let value: String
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
        .background(DFPalette.glassPill(scheme), in: Capsule())
    }
}

/// 卡片内轻量圆角微胶囊（字符数 / 快捷键 / OCR / 来源设备）；支持 `inverted` 反色高对比选中态。
struct DFGlassMicroBadge: View {
    let text: String
    let tint: Color?
    let inverted: Bool
    @Environment(\.colorScheme) private var scheme

    init(_ text: String, tint: Color? = nil, inverted: Bool = false) {
        self.text = text
        self.tint = tint
        self.inverted = inverted
    }

    var body: some View {
        Text(text)
            .font(DFType.tiny.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(
                inverted ? Color.white : (tint ?? DFPalette.secondaryText(scheme))
            )
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                inverted
                    ? DFPalette.systemAccent
                    : ((tint?.opacity(scheme == .dark ? 0.20 : 0.11)) ?? DFPalette.glassPill(scheme)),
                in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
            )
    }
}
