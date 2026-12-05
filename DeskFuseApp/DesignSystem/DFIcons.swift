import AppKit
import SwiftUI

/// Exact Lucide 24×24 stroke icons reused from the shipped v1 DeskFuse desktop UI.
enum DFLucideIcon: String, CaseIterable, Sendable {
    // Shell & navigation
    case clipboard
    case keyboard
    case arrowUpDown
    case mic
    case micOff
    case mouse
    case workflow
    case laptop
    case monitor
    case settings
    case bell
    case panelLeft
    case circleHelp
    case refreshCw
    case chevronLeft
    case chevronRight
    case chevronDown
    case x
    case xCircle

    // Clipboard & lists
    case search
    case list
    case grid
    case tray
    case text
    case photo
    case doc
    case link
    case code
    case star
    case stack
    case folder
    case plus
    case plusCircle
    case ellipsis
    case copy
    case trash
    case pencil
    case eye
    case viewfinder

    // Features & status
    case upload
    case download
    case downloadCircle
    case inbox
    case send
    case shield
    case swap
    case check
    case checkCircle
    case alert
    case info
    case lock
    case wifi
    case sliders
    case command
    case power
    case users
    case userPlus
    case external
    case arrowRight
    case arrowUp
    case arrowDown
    case play
    case square
    case sparkle
    case unlink
    case qr
    case sun
    case moon
    case sunMoon
    case zap
    case cable
    case bot
    case terminal
}

struct DFIcon: View {
    let icon: DFLucideIcon
    var size: CGFloat = 15
    var lineWidth: CGFloat = 1.8
    var filled: Bool = false

    init(_ icon: DFLucideIcon, size: CGFloat = 15, lineWidth: CGFloat = 1.8, filled: Bool = false) {
        self.icon = icon
        self.size = size
        self.lineWidth = lineWidth
        self.filled = filled
    }

    var body: some View {
        Image(nsImage: DFIconCache.image(icon: icon, size: size, lineWidth: lineWidth, filled: filled))
            .renderingMode(.template)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

@MainActor
private enum DFIconCache {
    private struct Key: Hashable {
        let icon: DFLucideIcon
        let sizeTenths: Int
        let strokeTenths: Int
        let filled: Bool
    }

    private static var images: [Key: NSImage] = [:]

    static func image(icon: DFLucideIcon, size: CGFloat, lineWidth: CGFloat, filled: Bool) -> NSImage {
        let key = Key(
            icon: icon,
            sizeTenths: Int((size * 10).rounded()),
            strokeTenths: Int((lineWidth * 10).rounded()),
            filled: filled
        )
        if let cached = images[key] {
            return cached
        }

        let stroke = icon == .ellipsis ? max(lineWidth * 1.4, 2.5) : lineWidth
        let rendered = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let unit = LucideVectorCatalog.path(for: icon)
            let scale = min(rect.width, rect.height) / 24.0
            let dx = rect.minX + (rect.width - 24.0 * scale) / 2.0
            let dy = rect.minY + (rect.height - 24.0 * scale) / 2.0
            let transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
            let scaledPath = unit.applying(transform).cgPath
            ctx.saveGState()
            ctx.addPath(scaledPath)
            if filled {
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fillPath()
            } else {
                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.setLineWidth(stroke * scale)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }
            ctx.restoreGState()
            return true
        }
        rendered.isTemplate = true
        images[key] = rendered
        return rendered
    }
}

private enum LucideVectorCatalog {
    static func path(for icon: DFLucideIcon) -> Path {
        var path = Path()
        switch icon {
        case .clipboard:
            path.addRoundedRect(in: CGRect(x: 8, y: 2, width: 8, height: 4), cornerSize: CGSize(width: 1, height: 1))
            SVGPathParser.append("M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2", to: &path)
        case .keyboard:
            path.addRoundedRect(in: CGRect(x: 2, y: 4, width: 20, height: 16), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M6 8h.01 M10 8h.01 M14 8h.01 M18 8h.01 M8 12h.01 M12 12h.01 M16 12h.01 M7 16h10", to: &path)
        case .arrowUpDown:
            SVGPathParser.append("M21 16l-4 4-4-4 M17 20V4 M3 8l4-4 4 4 M7 4v16", to: &path)
        case .mic:
            SVGPathParser.append("M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3Z M19 10v2a7 7 0 0 1-14 0v-2 M12 19v3", to: &path)
        case .micOff:
            SVGPathParser.append("M2 2l20 20 M18.89 13.23A7 7 0 0 0 19 12v-2 M5 10v2a7 7 0 0 0 12 5 M15 9.34V5a3 3 0 0 0-5.68-1.33 M9 9v3a3 3 0 0 0 5.12 2.12 M12 19v3", to: &path)
        case .mouse:
            path.addRoundedRect(in: CGRect(x: 5, y: 2, width: 14, height: 20), cornerSize: CGSize(width: 7, height: 7))
            SVGPathParser.append("M12 6v4", to: &path)
        case .workflow:
            path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 8, height: 8), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M7 11v4a2 2 0 0 0 2 2h4", to: &path)
            path.addRoundedRect(in: CGRect(x: 13, y: 13, width: 8, height: 8), cornerSize: CGSize(width: 2, height: 2))
        case .laptop:
            SVGPathParser.append("M20 16V7a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v9 M20 16H4 M20 16l1.28 2.55a1 1 0 0 1-.9 1.45H3.62a1 1 0 0 1-.9-1.45L4 16", to: &path)
        case .monitor:
            path.addRoundedRect(in: CGRect(x: 2, y: 3, width: 20, height: 14), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M8 21h8 M12 17v4", to: &path)
        case .settings:
            SVGPathParser.append("M12.22 2h-.44a2 2 0 0 0-2 2v.18a2 2 0 0 1-1 1.73l-.43.25a2 2 0 0 1-2 0l-.15-.08a2 2 0 0 0-2.73.73l-.22.38a2 2 0 0 0 .73 2.73l.15.1a2 2 0 0 1 1 1.72v.51a2 2 0 0 1-1 1.74l-.15.09a2 2 0 0 0-.73 2.73l.22.38a2 2 0 0 0 2.73.73l.15-.08a2 2 0 0 1 2 0l.43.25a2 2 0 0 1 1 1.73V20a2 2 0 0 0 2 2h.44a2 2 0 0 0 2-2v-.18a2 2 0 0 1 1-1.73l.43-.25a2 2 0 0 1 2 0l.15.08a2 2 0 0 0 2.73-.73l.22-.39a2 2 0 0 0-.73-2.73l-.15-.08a2 2 0 0 1-1-1.74v-.5a2 2 0 0 1 1-1.74l.15-.09a2 2 0 0 0 .73-2.73l-.22-.38a2 2 0 0 0-2.73-.73l-.15.08a2 2 0 0 1-2 0l-.43-.25a2 2 0 0 1-1-1.73V4a2 2 0 0 0-2-2z", to: &path)
            path.addEllipse(in: CGRect(x: 9, y: 9, width: 6, height: 6))
        case .bell:
            SVGPathParser.append("M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9 M10.3 21a1.94 1.94 0 0 0 3.4 0", to: &path)
        case .panelLeft:
            path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 18, height: 18), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M9 3v18", to: &path)
        case .circleHelp:
            path.addEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            SVGPathParser.append("M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3 M12 17h.01", to: &path)
        case .refreshCw:
            SVGPathParser.append("M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8 M21 3v5h-5 M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16 M8 16H3v5", to: &path)
        case .chevronLeft:
            SVGPathParser.append("m15 18-6-6 6-6", to: &path)
        case .chevronRight:
            SVGPathParser.append("m9 18 6-6-6-6", to: &path)
        case .chevronDown:
            SVGPathParser.append("m6 9 6 6 6-6", to: &path)
        case .x:
            SVGPathParser.append("M18 6 6 18 M6 6l12 12", to: &path)
        case .xCircle:
            path.addEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            SVGPathParser.append("M15 9l-6 6 M9 9l6 6", to: &path)
        case .search:
            path.addEllipse(in: CGRect(x: 3, y: 3, width: 16, height: 16))
            SVGPathParser.append("m21 21-4.3-4.3", to: &path)
        case .list:
            SVGPathParser.append("M9 6h11 M9 12h11 M9 18h11 M4.5 6h.01 M4.5 12h.01 M4.5 18h.01", to: &path)
        case .grid:
            path.addRoundedRect(in: CGRect(x: 3.5, y: 3.5, width: 7, height: 7), cornerSize: CGSize(width: 1.2, height: 1.2))
            path.addRoundedRect(in: CGRect(x: 13.5, y: 3.5, width: 7, height: 7), cornerSize: CGSize(width: 1.2, height: 1.2))
            path.addRoundedRect(in: CGRect(x: 3.5, y: 13.5, width: 7, height: 7), cornerSize: CGSize(width: 1.2, height: 1.2))
            path.addRoundedRect(in: CGRect(x: 13.5, y: 13.5, width: 7, height: 7), cornerSize: CGSize(width: 1.2, height: 1.2))
        case .tray:
            SVGPathParser.append("M4 14l2-8h12l2 8 M4 14v5h16v-5 M4 14h4.5a3.5 3.5 0 0 0 7 0H20", to: &path)
        case .text:
            SVGPathParser.append("M4 6h16 M4 10h10 M4 14h16 M4 18h10", to: &path)
        case .photo:
            path.addRoundedRect(in: CGRect(x: 3, y: 4, width: 18, height: 16), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M3 16l5-5 4 4 3-3 6 6 M15.5 9.5h.01", to: &path)
        case .doc:
            SVGPathParser.append("M7 3h7l5 5v13H7V3Z M14 3v5h5", to: &path)
        case .link:
            SVGPathParser.append("M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1 M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1", to: &path)
        case .code:
            SVGPathParser.append("M9 8l-4 4 4 4 M15 8l4 4-4 4 M13.5 6l-3 12", to: &path)
        case .star:
            SVGPathParser.append("M12 2l3.09 6.26L22 9.27l-5 4.87 1.18 6.88L12 17.77l-6.18 3.25L7 14.14 2 9.27l6.91-1.01L12 2Z", to: &path)
        case .stack:
            SVGPathParser.append("M5 6h14 M7 3h10 M4 9h16v11H4V9Z", to: &path)
        case .folder:
            SVGPathParser.append("M3 6.5A1.5 1.5 0 0 1 4.5 5H9l2 2.5h8.5A1.5 1.5 0 0 1 21 9v9a1.5 1.5 0 0 1-1.5 1.5h-15A1.5 1.5 0 0 1 3 18V6.5Z", to: &path)
        case .plus:
            SVGPathParser.append("M5 12h14 M12 5v14", to: &path)
        case .plusCircle:
            path.addEllipse(in: CGRect(x: 3, y: 3, width: 18, height: 18))
            SVGPathParser.append("M12 8v8 M8 12h8", to: &path)
        case .ellipsis:
            SVGPathParser.append("M5 12h.01 M12 12h.01 M19 12h.01", to: &path)
        case .copy:
            path.addRoundedRect(in: CGRect(x: 8, y: 8, width: 13, height: 13), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2", to: &path)
        case .trash:
            SVGPathParser.append("M4 7h16 M10 11v6 M14 11v6 M6 7l1 13h10l1-13 M9 7V4h6v3", to: &path)
        case .pencil:
            SVGPathParser.append("M17 3a2.83 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5Z", to: &path)
        case .eye:
            SVGPathParser.append("M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12Z", to: &path)
            path.addEllipse(in: CGRect(x: 9.5, y: 9.5, width: 5, height: 5))
        case .viewfinder:
            SVGPathParser.append("M4 8V5a1 1 0 0 1 1-1h3 M16 4h3a1 1 0 0 1 1 1v3 M20 16v3a1 1 0 0 1-1 1h-3 M8 20H5a1 1 0 0 1-1-1v-3 M8 9h8 M12 9v7", to: &path)
        case .upload:
            SVGPathParser.append("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4 M17 8l-5-5-5 5 M12 3v12", to: &path)
        case .download:
            SVGPathParser.append("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4 M7 10l5 5 5-5 M12 15V3", to: &path)
        case .downloadCircle:
            path.addEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            SVGPathParser.append("M8 12l4 4 4-4 M12 8v8", to: &path)
        case .inbox:
            SVGPathParser.append("M22 12h-6l-2 3h-4l-2-3H2 M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11Z", to: &path)
        case .send:
            SVGPathParser.append("m22 2-7 20-4-9-9-4Z M22 2 11 13", to: &path)
        case .shield:
            SVGPathParser.append("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1Z", to: &path)
        case .swap:
            SVGPathParser.append("M8 3 4 7l4 4 M4 7h16 M16 21l4-4-4-4 M20 17H4", to: &path)
        case .check:
            SVGPathParser.append("M5 12.5l4.5 4.5L19 7.5", to: &path)
        case .checkCircle:
            path.addEllipse(in: CGRect(x: 3, y: 3, width: 18, height: 18))
            SVGPathParser.append("M8.5 12.5l2.5 2.5 4.8-5", to: &path)
        case .alert:
            SVGPathParser.append("M12 4 2.8 20h18.4L12 4Z M12 10v4.5 M12 17.5h.01", to: &path)
        case .info:
            path.addEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            SVGPathParser.append("M12 11v5 M12 7.5h.01", to: &path)
        case .lock:
            path.addRoundedRect(in: CGRect(x: 3, y: 11, width: 18, height: 11), cornerSize: CGSize(width: 2, height: 2))
            SVGPathParser.append("M7 11V7a5 5 0 0 1 10 0v4", to: &path)
        case .wifi:
            SVGPathParser.append("M12 20h.01 M2 8.82a15 15 0 0 1 20 0 M5 12.86a10 10 0 0 1 14 0 M8.5 16.43a5 5 0 0 1 7 0", to: &path)
        case .sliders:
            SVGPathParser.append("M21 4h-7 M10 4H3 M21 12h-9 M8 12H3 M21 20h-5 M12 20H3 M14 2v4 M8 10v4 M16 18v4", to: &path)
        case .command:
            SVGPathParser.append("M15 6v12a3 3 0 1 0 3-3H6a3 3 0 1 0 3 3V6a3 3 0 1 0-3 3h12a3 3 0 1 0-3-3Z", to: &path)
        case .power:
            SVGPathParser.append("M12 2v10 M18.4 6.6a9 9 0 1 1-12.77.04", to: &path)
        case .users:
            SVGPathParser.append("M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2 M22 21v-2a4 4 0 0 0-3-3.87 M16 3.13a4 4 0 0 1 0 7.75", to: &path)
            path.addEllipse(in: CGRect(x: 5, y: 3, width: 8, height: 8))
        case .userPlus:
            SVGPathParser.append("M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2 M19 8v6 M22 11h-6", to: &path)
            path.addEllipse(in: CGRect(x: 5, y: 3, width: 8, height: 8))
        case .external:
            SVGPathParser.append("M15 3h6v6 M10 14 21 3 M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6", to: &path)
        case .arrowRight:
            SVGPathParser.append("M5 12h14 M12 5l7 7-7 7", to: &path)
        case .arrowUp:
            SVGPathParser.append("m5 12 7-7 7 7 M12 19V5", to: &path)
        case .arrowDown:
            SVGPathParser.append("M12 5v14 M19 12l-7 7-7-7", to: &path)
        case .play:
            SVGPathParser.append("M6 3l14 9-14 9V3Z", to: &path)
        case .square:
            path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 18, height: 18), cornerSize: CGSize(width: 2, height: 2))
        case .sparkle:
            SVGPathParser.append("M9.94 15.5A2 2 0 0 0 8.5 14.06l-6.14-1.58a.5.5 0 0 1 0-.96L8.5 9.94A2 2 0 0 0 9.94 8.5l1.58-6.14a.5.5 0 0 1 .96 0L14.06 8.5A2 2 0 0 0 15.5 9.94l6.14 1.58a.5.5 0 0 1 0 .96L15.5 14.06a2 2 0 0 0-1.44 1.44l-1.58 6.14a.5.5 0 0 1-.96 0Z", to: &path)
        case .unlink:
            SVGPathParser.append("m18.84 12.25 1.72-1.71a5 5 0 0 0-.12-7.07 5 5 0 0 0-6.95 0l-1.72 1.71 M5.17 11.75l-1.71 1.71a5 5 0 0 0 .12 7.07 5 5 0 0 0 6.95 0l1.71-1.71 M8 2v3 M2 8h3 M16 22v-3 M22 16h-3", to: &path)
        case .qr:
            path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 7, height: 7), cornerSize: CGSize(width: 1, height: 1))
            path.addRoundedRect(in: CGRect(x: 14, y: 3, width: 7, height: 7), cornerSize: CGSize(width: 1, height: 1))
            path.addRoundedRect(in: CGRect(x: 3, y: 14, width: 7, height: 7), cornerSize: CGSize(width: 1, height: 1))
            SVGPathParser.append("M14 14h3v3h-3Z M20 14v.01 M14 20h.01 M17 17h4v4", to: &path)
        case .sun:
            path.addEllipse(in: CGRect(x: 8, y: 8, width: 8, height: 8))
            SVGPathParser.append("M12 2v2 M12 20v2 M4.93 4.93l1.41 1.41 M17.66 17.66l1.41 1.41 M2 12h2 M20 12h2 M6.34 17.66l-1.41 1.41 M19.07 4.93l-1.41 1.41", to: &path)
        case .moon:
            SVGPathParser.append("M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z", to: &path)
        case .sunMoon:
            SVGPathParser.append(
                "M12 2v2 M14.837 16.385a6 6 0 1 1 -7.223 -7.222c.624 -.147 .97 .66 .715 1.248a4 4 0 0 0 5.26 5.259c.589 -.255 1.396 .09 1.248 .715Z M16 12a4 4 0 0 0 -4 -4 M19 5l-1.256 1.256 M20 12h2",
                to: &path
            )
        case .zap:
            SVGPathParser.append("M13 2 3 14h9l-1 8 10-12h-9l1-8Z", to: &path)
        case .cable:
            SVGPathParser.append("M17 21v-2a1 1 0 0 1-1-1v-1a2 2 0 0 1 2-2h2a2 2 0 0 1 2 2v1a1 1 0 0 1-1 1 M19 15V6.5a1 1 0 0 0-7 0v11a1 1 0 0 1-7 0V9 M21 21v-2h-4 M3 5h4V3 M7 5a1 1 0 0 1 1 1v1a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V6a1 1 0 0 1 1-1V3", to: &path)
        case .bot:
            path.addRoundedRect(in: CGRect(x: 4, y: 8, width: 16, height: 12), cornerSize: CGSize(width: 2.5, height: 2.5))
            SVGPathParser.append("M12 8V4H8 M2 14h2 M20 14h2 M9 13v2 M15 13v2", to: &path)
        case .terminal:
            SVGPathParser.append("M4 17l6-6-6-6 M12 19h8", to: &path)
        }
        return path
    }
}

private enum SVGPathParser {
    static func append(_ data: String, to path: inout Path) {
        let chars = Array(data)
        var index = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastControl = CGPoint.zero
        var lastCommand: Character = "\0"

        func skipSeparators() {
            while index < chars.count && (chars[index].isWhitespace || chars[index] == ",") {
                index += 1
            }
        }

        func hasNumber() -> Bool {
            skipSeparators()
            guard index < chars.count else { return false }
            let ch = chars[index]
            return ch.isNumber || ch == "-" || ch == "+" || ch == "."
        }

        func readNumber() -> CGFloat {
            skipSeparators()
            let start = index
            if index < chars.count && (chars[index] == "-" || chars[index] == "+") {
                index += 1
            }
            var seenDot = false
            while index < chars.count {
                let ch = chars[index]
                if ch.isNumber {
                    index += 1
                } else if ch == "." && !seenDot {
                    seenDot = true
                    index += 1
                } else {
                    break
                }
            }
            if index < chars.count && (chars[index] == "e" || chars[index] == "E") {
                index += 1
                if index < chars.count && (chars[index] == "-" || chars[index] == "+") { index += 1 }
                while index < chars.count && chars[index].isNumber { index += 1 }
            }
            return CGFloat(Double(String(chars[start..<index])) ?? 0)
        }

        func readFlag() -> Bool {
            skipSeparators()
            guard index < chars.count else { return false }
            let value = chars[index] == "1"
            index += 1
            return value
        }

        var command: Character = "\0"
        while index < chars.count {
            skipSeparators()
            guard index < chars.count else { break }
            if chars[index].isLetter {
                command = chars[index]
                index += 1
            } else if command == "\0" {
                break
            }
            switch command {
            case "M", "m":
                let rel = command == "m"
                let first = CGPoint(x: readNumber() + (rel ? current.x : 0),
                                    y: readNumber() + (rel ? current.y : 0))
                path.move(to: first)
                current = first
                subpathStart = first
                lastControl = current
                lastCommand = command
                command = rel ? "l" : "L"
            case "L", "l":
                let rel = command == "l"
                let target = CGPoint(x: readNumber() + (rel ? current.x : 0),
                                     y: readNumber() + (rel ? current.y : 0))
                path.addLine(to: target)
                current = target
                lastControl = current
                lastCommand = command
            case "H", "h":
                let rel = command == "h"
                let target = CGPoint(x: readNumber() + (rel ? current.x : 0), y: current.y)
                path.addLine(to: target)
                current = target
                lastControl = current
                lastCommand = command
            case "V", "v":
                let rel = command == "v"
                let target = CGPoint(x: current.x, y: readNumber() + (rel ? current.y : 0))
                path.addLine(to: target)
                current = target
                lastControl = current
                lastCommand = command
            case "C", "c":
                let rel = command == "c"
                let c1 = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                let c2 = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                let end = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2
                current = end
                lastCommand = command
            case "S", "s":
                let rel = command == "s"
                let c1: CGPoint
                if lastCommand == "C" || lastCommand == "c" || lastCommand == "S" || lastCommand == "s" {
                    c1 = CGPoint(x: 2 * current.x - lastControl.x, y: 2 * current.y - lastControl.y)
                } else {
                    c1 = current
                }
                let c2 = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                let end = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2
                current = end
                lastCommand = command
            case "Q", "q":
                let rel = command == "q"
                let c = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                let end = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                path.addQuadCurve(to: end, control: c)
                lastControl = c
                current = end
                lastCommand = command
            case "A", "a":
                let rel = command == "a"
                let rx = abs(readNumber())
                let ry = abs(readNumber())
                let rotation = readNumber()
                let largeArc = readFlag()
                let sweep = readFlag()
                let end = CGPoint(x: readNumber() + (rel ? current.x : 0), y: readNumber() + (rel ? current.y : 0))
                appendArc(to: &path, from: current, to: end, rx: rx, ry: ry, rotationDegrees: rotation, largeArc: largeArc, sweep: sweep)
                current = end
                lastControl = current
                lastCommand = command
            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                lastControl = current
                lastCommand = command
                command = "\0"
            default:
                break
            }
            if !hasNumber() && command != "\0" {
                command = "\0"
            }
        }
    }

    private static func appendArc(
        to path: inout Path,
        from p1: CGPoint,
        to p2: CGPoint,
        rx initialRx: CGFloat,
        ry initialRy: CGFloat,
        rotationDegrees: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        if p1 == p2 { return }
        if initialRx == 0 || initialRy == 0 {
            path.addLine(to: p2)
            return
        }
        let phi = rotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)
        let dx2 = (p1.x - p2.x) / 2.0
        let dy2 = (p1.y - p2.y) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rx = initialRx
        var ry = initialRy
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1.0 {
            let scale = sqrt(lambda)
            rx *= scale
            ry *= scale
        }

        let rx2 = rx * rx
        let ry2 = ry * ry
        let x1p2 = x1p * x1p
        let y1p2 = y1p * y1p
        let num = max(0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = rx2 * y1p2 + ry2 * x1p2
        let sign: CGFloat = (largeArc == sweep) ? -1.0 : 1.0
        let coef = den == 0 ? 0 : sign * sqrt(num / den)
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * (-ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2.0

        func angle(_ u: CGPoint, _ v: CGPoint) -> CGFloat {
            let dot = u.x * v.x + u.y * v.y
            let len = hypot(u.x, u.y) * hypot(v.x, v.y)
            guard len > 0 else { return 0 }
            let clamped = max(-1.0, min(1.0, dot / len))
            let a = acos(clamped)
            return (u.x * v.y - u.y * v.x) < 0 ? -a : a
        }

        let startVec = CGPoint(x: (x1p - cxp) / rx, y: (y1p - cyp) / ry)
        let endVec = CGPoint(x: (-x1p - cxp) / rx, y: (-y1p - cyp) / ry)
        let theta1 = angle(CGPoint(x: 1, y: 0), startVec)
        var deltaTheta = angle(startVec, endVec)
        if !sweep && deltaTheta > 0 { deltaTheta -= 2 * .pi }
        else if sweep && deltaTheta < 0 { deltaTheta += 2 * .pi }

        let segments = max(1, Int(ceil(abs(deltaTheta) / (.pi / 2.0))))
        let step = deltaTheta / CGFloat(segments)
        for i in 0..<segments {
            let t1 = theta1 + CGFloat(i) * step
            let t2 = t1 + step
            let alpha = (4.0 / 3.0) * tan((t2 - t1) / 4.0)
            let cos1 = cos(t1), sin1 = sin(t1)
            let cos2 = cos(t2), sin2 = sin(t2)

            func mapPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(
                    x: cosPhi * (rx * x) - sinPhi * (ry * y) + cx,
                    y: sinPhi * (rx * x) + cosPhi * (ry * y) + cy
                )
            }

            let c1 = mapPoint(cos1 - alpha * sin1, sin1 + alpha * cos1)
            let c2 = mapPoint(cos2 + alpha * sin2, sin2 - alpha * cos2)
            let end = mapPoint(cos2, sin2)
            path.addCurve(to: end, control1: c1, control2: c2)
        }
    }
}
