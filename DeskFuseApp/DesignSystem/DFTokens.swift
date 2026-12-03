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
    static let pageInset: CGFloat = 24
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

    static func glassSurfaceScrim(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.black.opacity(0.10)
            : Color.black.opacity(0.032)
    }
    static func glassTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.068)
    }
    static func glassPill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.058)
    }
    static func glassActivePill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.27, green: 0.28, blue: 0.33) : .white
    }
    static func glassBlockFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.16, green: 0.17, blue: 0.20).opacity(0.86)
            : Color.white.opacity(0.88)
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
        scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.085)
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
        Color(white: scheme == .dark ? 0.56 : 0.52)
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
