import AppKit
import SwiftUI

// DeskFuse 唯一的设计令牌来源。页面只引用这里的字号、圆角、间距、颜色和动效，
// 不再手写字面量；`scripts/check-ui-tokens.sh` 会拦截目录外的硬编码样式。

enum DFType {
    static let display = Font.system(size: 26, weight: .semibold)
    static let pageTitle = Font.system(size: 21, weight: .semibold)
    static let title = Font.system(size: 15, weight: .semibold)
    static let section = Font.system(size: 12.5, weight: .semibold)
    static let body = Font.system(size: 13)
    static let bodyMedium = Font.system(size: 13, weight: .medium)
    static let detail = Font.system(size: 12)
    static let caption = Font.system(size: 11)
    static let tiny = Font.system(size: 10)
    static let keycap = Font.system(size: 12, weight: .medium, design: .rounded)
    static let mono = Font.system(size: 11.5, design: .monospaced)
    static let monoStrong = Font.system(size: 11.5, weight: .medium, design: .monospaced)
    static let metric = Font.system(size: 24, weight: .semibold).monospacedDigit()
    static let metricSmall = Font.system(size: 17, weight: .semibold).monospacedDigit()
    /// Hero read-out in the devices inspector (latency).
    static let heroMetric = Font.system(size: 40, weight: .semibold).monospacedDigit()
    static let onboardingTitle = Font.system(size: 28, weight: .semibold)

    static func icon(_ size: DFIconSize, weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight)
    }

    static func scaledIcon(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
}

enum DFIconSize: CGFloat {
    case micro = 10
    case small = 12
    case regular = 14
    case circled = 16
    case medium = 18
    case large = 22
    case hero = 28
    case display = 40
}

enum DFRadius {
    static let small: CGFloat = 4
    static let badge: CGFloat = 6
    static let control: CGFloat = 8
    static let row: CGFloat = 9
    static let card: CGFloat = 12
    static let panel: CGFloat = 16
    static let block: CGFloat = 16
    static let window: CGFloat = 18
    static let glassInner: CGFloat = 18
    static let glassShell: CGFloat = 24
}

enum DFSpace {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    static let xxxl: CGFloat = 48
}

enum DFMetrics {
    static let controlHeight: CGFloat = 32
    static let compactControlHeight: CGFloat = 26
    static let controlInset: CGFloat = 11
    static let iconButton: CGFloat = 28
    static let rowHeight: CGFloat = 34
    static let cardRowHeight: CGFloat = 48
    static let sidebarWidth: CGFloat = 212
    static let titlebarHeight: CGFloat = 46
    static let topBarHeight: CGFloat = 44
    static let shellInset: CGFloat = 8
    static let trafficLightsInset: CGFloat = 84
    static let pageInset: CGFloat = 20
    static let pageTopInset: CGFloat = 8
    static let pageBottomInset: CGFloat = 24
    static let formMaxWidth: CGFloat = 720
    static let sideColumnWidth: CGFloat = 340
    static let mainColumnMinWidth: CGFloat = 480
    static let wideSideColumnWidth: CGFloat = 380
    static let focusMaxWidth: CGFloat = 880
    static let cardPadding: CGFloat = 16
    static let hairline: CGFloat = 0.5
    static let selectionStroke: CGFloat = 1.5
    static let windowDefault = NSSize(width: 1180, height: 820)
    static let windowMinimum = NSSize(width: 1000, height: 660)
    static let fileShelfSize = NSSize(width: 240, height: 240)
    static let fileShelfExpandedSize = NSSize(width: 480, height: 420)
    /// Transparent canvas margin around the floating glass tray so cutout ambient shadow never clips.
    static let fileShelfShadowPad: CGFloat = 24
    static let fileShelfStackIcon: CGFloat = 82
    static let clipboardRail: CGFloat = 196
    static let clipboardList: CGFloat = 330
    static let clipboardGridList: CGFloat = 360
}

enum DFOpacity {
    static let faint = 0.05
    static let soft = 0.10
    static let medium = 0.16
    static let strong = 0.22
    static let watermark = 0.07
}

enum DFShadow {
    static let color = Color.black.opacity(0.035)
    static let radius: CGFloat = 4
    static let y: CGFloat = 1.5
    static let hoverColor = Color.black.opacity(0.08)
    static let hoverRadius: CGFloat = 10
    static let hoverY: CGFloat = 3
    static let rowColor = Color.black.opacity(0.07)
    static let rowRadius: CGFloat = 2
    static let rowY: CGFloat = 1

    static func sheetShadowColor(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.28 : 0.045)
    }

    static let shelfAmbientRadius: CGFloat = 18
    static let shelfAmbientYOffset: CGFloat = -8
    static let shelfContactRadius: CGFloat = 4
    static let shelfContactYOffset: CGFloat = -2

    static func shelfAmbientOpacity(isDark: Bool) -> Float { isDark ? 0.38 : 0.16 }
    static func shelfContactOpacity(isDark: Bool) -> Float { isDark ? 0.24 : 0.09 }
}

enum DFTone: Equatable {
    case neutral, accent, success, warning, danger, beta

    var color: Color {
        switch self {
        case .neutral: Color.secondary
        case .accent: DFPalette.accent
        case .success: DFPalette.success
        case .warning: DFPalette.warning
        case .danger: DFPalette.danger
        case .beta: DFPalette.beta
        }
    }

    var softFill: Color {
        switch self {
        case .neutral: Color.primary.opacity(DFOpacity.faint)
        case .accent: DFPalette.accent.opacity(DFOpacity.soft)
        case .success: DFPalette.success.opacity(DFOpacity.soft)
        case .warning: DFPalette.warning.opacity(DFOpacity.soft)
        case .danger: DFPalette.danger.opacity(DFOpacity.soft)
        case .beta: DFPalette.beta.opacity(DFOpacity.soft)
        }
    }
}

enum DFPalette {
    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0 / 255.0, green: rgb.1 / 255.0, blue: rgb.2 / 255.0, alpha: 1)
        })
    }

    static let accent = dynamic(light: (0x32, 0x76, 0xF3), dark: (0x5C, 0x96, 0xFF))
    /// Slightly deeper accent for filled buttons and active pills carrying white foreground text.
    static let accentFill = dynamic(light: (0x32, 0x76, 0xF3), dark: (0x36, 0x76, 0xEC))
    static let success = dynamic(light: (0x28, 0xA7, 0x45), dark: (0x34, 0xC7, 0x59))
    static let warning = dynamic(light: (0xED, 0x8B, 0x23), dark: (0xF5, 0x9E, 0x38))
    static let danger = dynamic(light: (0xE5, 0x39, 0x35), dark: (0xFF, 0x5E, 0x57))
    /// Yellow middle step of a green/yellow/red quality scale; `warning` is orange like Thunderbolt.
    static let caution = dynamic(light: (0xC9, 0x9A, 0x00), dark: (0xFF, 0xD6, 0x0A))
    static let beta = warning

    static let selection = accent.opacity(DFOpacity.medium)
    static let hover = Color.primary.opacity(DFOpacity.faint)
    static let accentSoft = accent.opacity(DFOpacity.soft)
    static let accentFaint = accent.opacity(DFOpacity.faint)

    static func clipTint(_ kind: String, _ scheme: ColorScheme) -> Color {
        let rgb: (Double, Double, Double) = switch kind {
        case "image":
            scheme == .dark ? (0x96, 0xA8, 0xFF) : (0x3A, 0x4E, 0xC4)
        case "file", "files", "rich":
            scheme == .dark ? (0xF5, 0xA6, 0x4B) : (0xC0, 0x6A, 0x17)
        case "link":
            scheme == .dark ? (0x3E, 0xD8, 0xC8) : (0x00, 0x89, 0x7A)
        default:
            scheme == .dark ? (0x6F, 0xA8, 0xFF) : (0x32, 0x68, 0xE6)
        }
        return Color(red: rgb.0 / 255.0, green: rgb.1 / 255.0, blue: rgb.2 / 255.0)
    }

    static let brandCyan = Color(nsColor: NSColor(srgbRed: 0x22 / 255.0, green: 0xC9 / 255.0, blue: 0xEA / 255.0, alpha: 1))
    static let brandBlue = accent
    static let brandViolet = Color(nsColor: NSColor(srgbRed: 0x82 / 255.0, green: 0x5C / 255.0, blue: 0xFF / 255.0, alpha: 1))
    static let brandGradient = LinearGradient(colors: [brandCyan, accent, brandViolet],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Accent icon tints for the AI Integration capability grid (violet-magenta spectrum).
    static func aiCapabilityTint(_ index: Int, _ scheme: ColorScheme) -> Color {
        let darkPalette: [(Double, Double, Double)] = [
            (0xC0, 0x6C, 0xF5),
            (0xE0, 0x5A, 0xB8),
            (0x9E, 0x7A, 0xFF),
            (0xD2, 0x67, 0xE8),
            (0x7C, 0x9C, 0xFF),
            (0xB3, 0x74, 0xF2),
        ]
        let lightPalette: [(Double, Double, Double)] = [
            (0x8B, 0x3D, 0xCC),
            (0xB8, 0x2F, 0x8F),
            (0x63, 0x45, 0xD9),
            (0x9B, 0x39, 0xB5),
            (0x3B, 0x63, 0xD9),
            (0x7A, 0x42, 0xBD),
        ]
        let palette = scheme == .dark ? darkPalette : lightPalette
        let rgb = palette[abs(index) % palette.count]
        return Color(red: rgb.0 / 255.0, green: rgb.1 / 255.0, blue: rgb.2 / 255.0)
    }

    static let identity: [Color] = [
        accent,
        Color(nsColor: .systemPurple),
        Color(nsColor: .systemTeal),
        Color(nsColor: .systemOrange),
        Color(nsColor: .systemPink),
        Color(nsColor: .systemIndigo),
        Color(nsColor: .systemGreen),
        Color(nsColor: .systemBrown),
    ]

    static let border = Color(nsColor: NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.darkAqua, .aqua]) {
        case .darkAqua: NSColor(white: 1, alpha: 0.11)
        default: NSColor(white: 0, alpha: 0.075)
        }
    })

    static func shelfTopSheen(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(scheme == .dark ? 0.11 : 0.26), location: 0),
                .init(color: Color.white.opacity(scheme == .dark ? 0.03 : 0.07), location: 0.16),
                .init(color: Color.clear, location: 0.34),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func shelfRimGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(scheme == .dark ? 0.36 : 0.78), location: 0),
                .init(color: Color.white.opacity(scheme == .dark ? 0.14 : 0.28), location: 0.35),
                .init(color: Color.white.opacity(scheme == .dark ? 0.06 : 0.12), location: 0.72),
                .init(color: Color.white.opacity(scheme == .dark ? 0.20 : 0.42), location: 1),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func shelfInnerBevel(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.24) : Color.black.opacity(0.06)
    }

    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x1A / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0)
                        : Color(red: 0xF4 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0)
    }
    static func sidebar(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x16 / 255.0, green: 0x16 / 255.0, blue: 0x19 / 255.0)
                        : Color(red: 0xF3 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0)
    }
    static func contentCanvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x23 / 255.0)
                        : .white
    }
    static func surface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x26 / 255.0, green: 0x26 / 255.0, blue: 0x2B / 255.0) : .white
    }
    static func sidebarSelection(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
    }
    static func sidebarHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035)
    }
    /// Opaque accent-tinted surface for selected cards so translucent backdrops never bleed through.
    static func selectedSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x25 / 255.0, green: 0x2E / 255.0, blue: 0x40 / 255.0)
                        : Color(red: 0xEF / 255.0, green: 0xF5 / 255.0, blue: 0xFF / 255.0)
    }
    /// Scrim layered over dock material so dark mode stays deep and crisp even over bright windows.
    static func dockBackdropTint(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x18 / 255.0).opacity(0.76)
                        : Color(red: 0xF5 / 255.0, green: 0xF6 / 255.0, blue: 0xF8 / 255.0).opacity(0.42)
    }

    // MARK: - 剪贴板浮窗「柔雾瓷块」液态玻璃与卡片分层令牌

    /// 剪贴板浮窗外壳垫层：原生玻璃会透出背后壁纸/窗口明暗，垫一层同向明度色把底色稳定在
    /// 已知亮度区间，保证壳体上直接承载的标签与图标在任意背景下都可读。
    static func glassSurfaceScrim(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.black.opacity(0.25)
            : Color.white.opacity(0.40)
    }
    static func glassTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.068)
    }
    static func glassPill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.058)
    }
    /// 直接压在浮窗玻璃上的胶囊轨道（筛选标签、工具岛），自带同向明度底，不依赖背后内容。
    static func glassLegibleTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.22) : Color.white.opacity(0.55)
    }
    /// 浮窗玻璃上未选中标签/图标的文字色，较 `secondaryText` 更高对比（最差背景下 ≥ 4.5:1）。
    static func glassLegibleText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0xDA / 255.0, green: 0xDA / 255.0, blue: 0xDA / 255.0)
            : Color(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3A / 255.0)
    }
    static func glassActivePill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.27, green: 0.28, blue: 0.33) : .white
    }
    /// 嵌套在原生 `.glassEffect`（如悬浮 Dock）内部的凹槽轨道与选中胶囊，避免 `Color.primary` 经 vibrancy 提亮反色。
    static func glassNestedTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.065)
    }
    static func glassNestedActivePill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.20) : Color.white.opacity(0.92)
    }
    static func glassNestedActiveBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.24) : Color.white.opacity(0.75)
    }
    static func glassBlockFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.165, green: 0.175, blue: 0.21).opacity(0.92)
            : Color.white.opacity(0.90)
    }
    static let systemAccent = Color(nsColor: .controlAccentColor)

    static func glassSelectedBlockFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.21, green: 0.225, blue: 0.27).opacity(0.96)
            : Color.white
    }
    static func glassSelectionWash(_ scheme: ColorScheme) -> Color {
        systemAccent.opacity(scheme == .dark ? 0.14 : 0.065)
    }
    static func glassBlockSubtle(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.11)
            : Color(red: 0.902, green: 0.914, blue: 0.935)
    }
    static func glassBlockBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
    }
    static func glassPrimaryActionBg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.96, green: 0.965, blue: 0.98) : Color(red: 0.06, green: 0.065, blue: 0.08)
    }
    static func glassPrimaryActionFg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.07, green: 0.08, blue: 0.10) : .white
    }
    /// 跟随 macOS 系统主题强调色（controlAccentColor）的高饱和选中框与光晕。
    static func glassSelectionBorder(_ scheme: ColorScheme) -> Color {
        systemAccent.opacity(scheme == .dark ? 0.92 : 0.88)
    }
    static func glassSelectionShadow(_ scheme: ColorScheme) -> Color {
        systemAccent.opacity(scheme == .dark ? 0.34 : 0.24)
    }
    static func glassAmbientShadow(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.28 : 0.075)
    }
    static func glassHoverShadow(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.36 : 0.12)
    }

    // MARK: - 主窗口侧栏玻璃与实体内容舞台令牌

    /// 主窗口底层（侧栏与外框）玻璃压暗/提亮垫层：保留 macOS 侧栏通透感，同时避免窗后杂色画面穿透降低可读性。
    static func glassWindowScrim(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.095, green: 0.100, blue: 0.120).opacity(0.48)
            : Color(red: 0.953, green: 0.960, blue: 0.973).opacity(0.76)
    }
    /// 主内容区实体底板（不透窗后背景，避免液态玻璃直接铺在内容区导致文字与层级发糊）。
    static func glassStageFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.110, green: 0.114, blue: 0.133)
            : Color(red: 0.968, green: 0.972, blue: 0.980)
    }
    static func glassSheetFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.118, green: 0.122, blue: 0.141)
            : Color(red: 0.974, green: 0.978, blue: 0.985)
    }
    static func glassCanvasWell(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.082, green: 0.086, blue: 0.106)
            : Color(red: 0.941, green: 0.949, blue: 0.965)
    }
    /// Dot lattice of the devices network canvas.
    static func glassCanvasDot(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.11)
    }
    static func glassFloatingSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.18, green: 0.195, blue: 0.235).opacity(0.86)
            : Color.white.opacity(0.88)
    }
    /// 主窗口实体内容舞台内使用的胶囊/控件填充。
    static func glassStagePillFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.085)
            : Color.white
    }
    static func glassStageTrackFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.085)
            : Color.white.opacity(0.92)
    }
    static func glassSecondaryButtonFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.12)
            : Color(red: 0.965, green: 0.970, blue: 0.982).opacity(0.92)
    }
    static func glassSecondaryButtonHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.18)
            : Color.white
    }
    static func glassSidebarSelection(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.15)
            : Color.white.opacity(0.92)
    }
    static func glassSidebarHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.08)
            : Color.white.opacity(0.52)
    }
    static func glassDivider(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.085)
    }
    static func glassSpecularBorder(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.28), Color.white.opacity(0.08), Color.white.opacity(0.18)]
                : [Color.white.opacity(0.95), Color.white.opacity(0.40), Color.white.opacity(0.76)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
    static func elevated(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0x2E / 255.0, green: 0x2E / 255.0, blue: 0x34 / 255.0) : .white
    }
    static func control(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04)
    }
    static func controlPressed(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.07)
    }
    static func line(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }
    static func secondaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0xBF / 255.0, green: 0xBF / 255.0, blue: 0xBF / 255.0)
                        : Color(red: 0x59 / 255.0, green: 0x59 / 255.0, blue: 0x59 / 255.0)
    }
    static func tertiaryText(_ scheme: ColorScheme) -> Color {
        Color(white: scheme == .dark ? 0.66 : 0.46)
    }

    /// 远程屏幕无截图时的柔光渐变背景令牌（避开纯黑硬块，同时在浅/深模式下保持清晰对比）。
    static func remoteScreenPlaceholderTop(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.11, green: 0.13, blue: 0.19)
            : Color(red: 0.12, green: 0.145, blue: 0.215)
    }
    static func remoteScreenPlaceholderMid(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.13, green: 0.175, blue: 0.28)
            : Color(red: 0.15, green: 0.205, blue: 0.33)
    }
    static func remoteScreenPlaceholderBottom(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.18, green: 0.27, blue: 0.46)
            : Color(red: 0.20, green: 0.31, blue: 0.54)
    }
}

enum DFMotion {
    static let snappy = Animation.spring(response: 0.24, dampingFraction: 0.82)
    static let settle = Animation.spring(response: 0.38, dampingFraction: 0.86)
    static let page = Animation.easeOut(duration: 0.18)
    static let telemetryDuration: Double = 0.9
}

func withMotion<Result>(_ animation: Animation, _ body: () -> Result) -> Result {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        return body()
    }
    return withAnimation(animation, body)
}

func withMotion(_ animation: Animation, _ body: () -> Void, completion: @escaping () -> Void) {
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    withAnimation(reduceMotion ? nil : animation, body, completion: completion)
}
