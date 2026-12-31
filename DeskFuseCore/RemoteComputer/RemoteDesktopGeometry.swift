import CoreGraphics
import Foundation

public struct RemoteDesktopGeometry: Sendable {
    private let display: InputDisplayBounds
    private let content: CGRect
    private let generation: UInt64

    public init?(displayBounds: CGRect, encodedSize: CGSize, viewerSize: CGSize, generation: UInt64) {
        guard let display = try? InputDisplayBounds(
            x: displayBounds.origin.x, y: displayBounds.origin.y,
            width: displayBounds.size.width, height: displayBounds.size.height
        ), [encodedSize.width, encodedSize.height, viewerSize.width, viewerSize.height]
            .allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }

        let widthScale = viewerSize.width / encodedSize.width
        let heightScale = viewerSize.height / encodedSize.height
        let scale = min(widthScale, heightScale)
        guard scale.isFinite, scale > 0 else { return nil }

        let width = widthScale <= heightScale ? viewerSize.width : min(viewerSize.width, encodedSize.width * scale)
        let height = heightScale <= widthScale ? viewerSize.height : min(viewerSize.height, encodedSize.height * scale)
        let content = CGRect(x: (viewerSize.width - width) / 2, y: (viewerSize.height - height) / 2,
                             width: width, height: height)
        guard content.minX < content.maxX, content.minY < content.maxY else { return nil }

        self.display = display
        self.content = content
        self.generation = generation
    }

    public func anchor(at point: CGPoint, generation: UInt64) -> InputAnchor? {
        guard generation == self.generation,
              point.x >= content.minX, point.x < content.maxX,
              point.y >= content.minY, point.y < content.maxY else { return nil }

        let horizontal = (point.x - content.minX) / content.width
        let vertical = (point.y - content.minY) / content.height
        return display.clamped(InputAnchor(x: display.x + horizontal * display.width,
                                           y: display.y + vertical * display.height))
    }
}

public enum RemoteScaleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit
    case fill
    case actualSize

    public var id: Self { self }

    public var title: String {
        switch self {
        case .fit: "显示完整桌面"
        case .fill: "自适应"
        case .actualSize: "实际大小 1:1"
        }
    }
}

/// Pure coordinate mapper between a macOS Cocoa view (bottom-left origin)
/// and normalized top-left remote surface coordinates `(0...1, 0...1)`.
/// Letterbox regions are explicitly rejected so clicks outside the remote
/// display never warp into the remote screen edge.
public enum RemoteVideoViewport {
    public static func contentRect(
        logicalSize: CGSize,
        containerSize: CGSize,
        scaleMode: RemoteScaleMode,
        panOffset: CGPoint = .zero
    ) -> CGRect {
        guard logicalSize.width.isFinite, logicalSize.height.isFinite,
              containerSize.width.isFinite, containerSize.height.isFinite,
              logicalSize.width > 0, logicalSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let targetSize: CGSize
        switch scaleMode {
        case .fill:
            // Match the source's long edge exactly; only the other axis can pan.
            if logicalSize.width >= logicalSize.height {
                targetSize = CGSize(width: containerSize.width,
                                    height: containerSize.width * (logicalSize.height / logicalSize.width))
            } else {
                targetSize = CGSize(width: containerSize.height * (logicalSize.width / logicalSize.height),
                                    height: containerSize.height)
            }
        case .fit:
            let scale = min(containerSize.width / logicalSize.width, containerSize.height / logicalSize.height)
            targetSize = CGSize(width: logicalSize.width * scale, height: logicalSize.height * scale)
        case .actualSize:
            targetSize = logicalSize
        }
        let maxPanX = max(0, (targetSize.width - containerSize.width) / 2)
        let maxPanY = max(0, (targetSize.height - containerSize.height) / 2)
        let clampedX = min(max(panOffset.x, -maxPanX), maxPanX)
        let clampedY = min(max(panOffset.y, -maxPanY), maxPanY)
        return CGRect(
            x: (containerSize.width - targetSize.width) / 2 + clampedX,
            y: (containerSize.height - targetSize.height) / 2 + clampedY,
            width: targetSize.width,
            height: targetSize.height
        )
    }

    /// Maps a Cocoa view point (bottom-left origin) into normalized top-left coordinates `(0...1, 0...1)`.
    public static func normalizedPoint(viewPoint: CGPoint, in contentRect: CGRect, clamp: Bool = false) -> CGPoint? {
        guard contentRect.width > 0, contentRect.height > 0,
              viewPoint.x.isFinite, viewPoint.y.isFinite else { return nil }
        if !clamp && !contentRect.contains(viewPoint) {
            return nil
        }
        let rawX = (viewPoint.x - contentRect.minX) / contentRect.width
        let rawY = 1.0 - (viewPoint.y - contentRect.minY) / contentRect.height
        return CGPoint(
            x: min(max(rawX, 0), 1),
            y: min(max(rawY, 0), 1)
        )
    }

    /// Maps a normalized top-left coordinate `(0...1, 0...1)` onto a Quartz global rect (top-left origin).
    public static func quartzPoint(normalized: CGPoint, in targetBounds: CGRect) -> CGPoint? {
        guard normalized.x.isFinite, normalized.y.isFinite,
              targetBounds.width > 0, targetBounds.height > 0 else { return nil }
        let nx = min(max(normalized.x, 0), 1)
        let ny = min(max(normalized.y, 0), 1)
        let maxX = max(targetBounds.minX, targetBounds.maxX - 1)
        let maxY = max(targetBounds.minY, targetBounds.maxY - 1)
        return CGPoint(
            x: min(max(targetBounds.minX + nx * targetBounds.width, targetBounds.minX), maxX),
            y: min(max(targetBounds.minY + ny * targetBounds.height, targetBounds.minY), maxY)
        )
    }
}

/// Resolved capture & Quartz coordinate region for a virtual display.
public struct RemoteVirtualCaptureRegion: Equatable, Sendable {
    /// Display-local top-left rect for `SCStreamConfiguration.sourceRect`.
    public let sourceRect: CGRect
    /// Global Quartz rect corresponding 1:1 to `sourceRect` (used for pointer/scroll injection).
    public let quartzBounds: CGRect
    /// Global Quartz rect of the usable area below the menu bar (used for AX main-window layout & popup clamping).
    public let visibleQuartzFrame: CGRect
    /// Whether this display currently exposes a top macOS menu bar inset.
    public let hasMenuBar: Bool

    public init(
        sourceRect: CGRect,
        quartzBounds: CGRect,
        visibleQuartzFrame: CGRect,
        hasMenuBar: Bool
    ) {
        self.sourceRect = sourceRect
        self.quartzBounds = quartzBounds
        self.visibleQuartzFrame = visibleQuartzFrame
        self.hasMenuBar = hasMenuBar
    }

    /// 仅收紧应用画面。保留虚拟屏布局范围，采集和输入坐标按同一偏移量调整。
    public func fittedToApplication(_ frame: CGRect?) -> Self {
        guard let frame, !frame.isEmpty else { return self }
        let bounds = quartzBounds.intersection(frame.integral)
        guard bounds.width >= CGFloat(RemoteVirtualDisplayLayout.appMinLogicalWidth),
              bounds.height >= CGFloat(RemoteVirtualDisplayLayout.appMinLogicalHeight),
              bounds != quartzBounds else { return self }
        return Self(
            sourceRect: bounds.offsetBy(dx: sourceRect.minX - quartzBounds.minX, dy: sourceRect.minY - quartzBounds.minY),
            quartzBounds: bounds,
            visibleQuartzFrame: visibleQuartzFrame,
            hasMenuBar: hasMenuBar
        )
    }
}

/// Pure policy and geometry calculations for DeskFuse virtual displays.
public enum RemoteVirtualDisplayLayout {
    public static let appMinLogicalWidth = 400
    public static let appMinLogicalHeight = 320
    public static let desktopMinLogicalWidth = 1024
    public static let desktopMinLogicalHeight = 640
    public static let maxLogicalWidth = 3840
    public static let maxLogicalHeight = 2400
    public static let defaultDesktopLogicalSize = CGSize(width: 1920, height: 1080)
    public static let maxConcurrentAppDisplays = 4

    public static func normalizedLogicalSize(
        requestedWidth: Int,
        requestedHeight: Int,
        kind: RemoteViewKind
    ) -> (width: Int, height: Int) {
        let minW = kind == .application ? appMinLogicalWidth : desktopMinLogicalWidth
        let minH = kind == .application ? appMinLogicalHeight : desktopMinLogicalHeight
        let clampedW = min(max(requestedWidth, minW), maxLogicalWidth)
        let clampedH = min(max(requestedHeight, minH), maxLogicalHeight)
        let evenW = max(minW, clampedW & ~1)
        let evenH = max(minH, clampedH & ~1)
        return (evenW, evenH)
    }

    public static func normalizedScaleFactor(_ scale: Double) -> Double {
        guard scale.isFinite else { return 2.0 }
        return scale >= 1.5 ? 2.0 : 1.0
    }

    /// Returns a larger even logical size when an application's actual window refused to shrink
    /// into `visibleSize` (e.g. due to the app's own minimum window width/height), preventing
    /// `SCStream` from cropping the right/bottom edges of the remote application.
    public static func expandedLogicalSizeIfWindowOverflowed(
        visibleSize: CGSize,
        actualWindowSize: CGSize?
    ) -> CGSize? {
        guard let actual = actualWindowSize,
              visibleSize.width.isFinite, visibleSize.height.isFinite,
              actual.width.isFinite, actual.height.isFinite,
              actual.width >= 60, actual.height >= 48 else {
            return nil
        }
        guard (actual.width - visibleSize.width) > 2 || (actual.height - visibleSize.height) > 2 else {
            return nil
        }
        let targetW = Int(ceil(max(visibleSize.width, actual.width)))
        let targetH = Int(ceil(max(visibleSize.height, actual.height)))
        let clampedW = min(max(targetW, appMinLogicalWidth), maxLogicalWidth)
        let clampedH = min(max(targetH, appMinLogicalHeight), maxLogicalHeight)
        let evenW = min(maxLogicalWidth, clampedW % 2 == 0 ? clampedW : clampedW + 1)
        let evenH = min(maxLogicalHeight, clampedH % 2 == 0 ? clampedH : clampedH + 1)
        guard Double(evenW) > visibleSize.width + 1 || Double(evenH) > visibleSize.height + 1 else {
            return nil
        }
        return CGSize(width: evenW, height: evenH)
    }

    /// Places a virtual display diagonally off the bottom-right corner of physical displays
    /// so it stays corner-connected for CoreGraphics while minimizing accidental physical cursor drift.
    public static func diagonalOrigin(
        existingDisplayBounds: [CGRect],
        slotIndex: Int,
        size: CGSize
    ) -> CGPoint {
        let anchorBounds: CGRect
        if let first = existingDisplayBounds.first {
            anchorBounds = existingDisplayBounds.dropFirst().reduce(first) { $0.union($1) }
        } else {
            anchorBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        }
        let slot = max(0, slotIndex)
        let stepX = max(size.width, 1280)
        let originX = (anchorBounds.maxX + CGFloat(slot) * stepX).rounded()
        let originY = anchorBounds.maxY.rounded()
        return CGPoint(x: originX, y: originY)
    }

    /// Converts Cocoa `NSScreen.frame` / `visibleFrame` insets into Quartz display & capture rects.
    public static func captureRegion(
        displayBounds: CGRect,
        cocoaScreenFrame: CGRect?,
        cocoaVisibleFrame: CGRect?,
        showsMenuBar: Bool
    ) -> RemoteVirtualCaptureRegion {
        let dw = max(2, displayBounds.width)
        let dh = max(2, displayBounds.height)

        var topInset: CGFloat = 0
        var bottomInset: CGFloat = 0
        var leftInset: CGFloat = 0
        var rightInset: CGFloat = 0

        if let frame = cocoaScreenFrame, let visible = cocoaVisibleFrame,
           frame.width > 0, frame.height > 0 {
            topInset = max(0, min(dh - 100, frame.maxY - visible.maxY))
            bottomInset = max(0, min(dh - topInset - 100, visible.minY - frame.minY))
            leftInset = max(0, min(dw - 100, visible.minX - frame.minX))
            rightInset = max(0, min(dw - leftInset - 100, frame.maxX - visible.maxX))
        }

        let hasMenuBar = topInset >= 1
        let visibleW = max(2, dw - leftInset - rightInset)
        let visibleH = max(2, dh - topInset - bottomInset)
        let visibleQuartz = CGRect(
            x: displayBounds.minX + leftInset,
            y: displayBounds.minY + topInset,
            width: visibleW,
            height: visibleH
        )

        // 即使没有顶部菜单栏，Dock 仍可能占用底部或侧边的空间。
        if showsMenuBar {
            return RemoteVirtualCaptureRegion(
                sourceRect: CGRect(x: 0, y: 0, width: dw, height: dh),
                quartzBounds: displayBounds,
                visibleQuartzFrame: visibleQuartz,
                hasMenuBar: hasMenuBar
            )
        }

        let croppedSource = CGRect(x: leftInset, y: topInset, width: visibleW, height: visibleH)
        return RemoteVirtualCaptureRegion(
            sourceRect: croppedSource,
            quartzBounds: visibleQuartz,
            visibleQuartzFrame: visibleQuartz,
            hasMenuBar: hasMenuBar
        )
    }

    /// Moves an escaped popup/secondary window inside `visibleQuartzFrame` without enlarging it.
    public static func clampedChildWindowFrame(
        _ windowFrame: CGRect,
        into visibleQuartzFrame: CGRect
    ) -> CGRect {
        let targetW = min(max(60, windowFrame.width), max(60, visibleQuartzFrame.width))
        let targetH = min(max(48, windowFrame.height), max(48, visibleQuartzFrame.height))
        let maxX = max(visibleQuartzFrame.minX, visibleQuartzFrame.maxX - targetW)
        let maxY = max(visibleQuartzFrame.minY, visibleQuartzFrame.maxY - targetH)

        // If the window was outside this display, center it comfortably in the virtual screen.
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        let originX: CGFloat
        let originY: CGFloat
        if visibleQuartzFrame.contains(center) {
            originX = min(max(windowFrame.minX, visibleQuartzFrame.minX), maxX)
            originY = min(max(windowFrame.minY, visibleQuartzFrame.minY), maxY)
        } else {
            originX = visibleQuartzFrame.minX + ((visibleQuartzFrame.width - targetW) / 2).rounded()
            originY = visibleQuartzFrame.minY + ((visibleQuartzFrame.height - targetH) / 2).rounded()
        }
        return CGRect(x: originX, y: originY, width: targetW.rounded(), height: targetH.rounded())
    }
}

/// Resolved target logical window size and HiDPI virtual-display backing scale for a Remote Application.
public struct RemoteApplicationWindowLayout: Equatable, Sendable {
    /// Target logical window / visible content size in macOS points (even dimensions).
    public let logicalSize: CGSize
    /// Backing scale factor (`1.0` or `2.0` HiDPI) to use for the host virtual display.
    public let virtualDisplayScale: Double
    /// Aspect-preserving scale factor applied relative to the original remote window (`> 1` when upscaling tiny windows).
    public let scaleApplied: Double
    /// Client-side display scale (`<= 1`): how much the local proxy window shrinks the remote picture
    /// to fit the client screen. Oversized remote windows keep their original logical size on the host
    /// (no relayout/squeeze) and are only scaled down visually on the client.
    public let viewScale: Double

    public init(logicalSize: CGSize, virtualDisplayScale: Double, scaleApplied: Double, viewScale: Double = 1.0) {
        self.logicalSize = logicalSize
        self.virtualDisplayScale = virtualDisplayScale
        self.scaleApplied = scaleApplied
        self.viewScale = viewScale
    }

    /// Initial local proxy window content size on the client.
    public var clientContentSize: CGSize {
        CGSize(width: (logicalSize.width * viewScale).rounded(), height: (logicalSize.height * viewScale).rounded())
    }
}

/// Pure initial window sizing rules for Remote Desktop and Remote Application windows.
public struct RemoteDisplayModeCandidate: Equatable, Sendable {
    public let index: Int
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double

    public init(
        index: Int,
        logicalWidth: Int,
        logicalHeight: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double
    ) {
        self.index = index
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
    }

    public var isHiDPI: Bool {
        logicalWidth > 0 && (Double(pixelWidth) / Double(logicalWidth)) >= 1.5
    }
}

public enum RemoteDisplayModeMatcher {
    /// Picks the physical display mode closest to `targetLogicalSize` and preferred HiDPI density,
    /// matching macOS Screen Sharing's dynamic resolution behavior.
    public static func bestMode(
        from candidates: [RemoteDisplayModeCandidate],
        targetLogicalSize: CGSize,
        preferHiDPI: Bool
    ) -> RemoteDisplayModeCandidate? {
        guard targetLogicalSize.width.isFinite, targetLogicalSize.height.isFinite,
              targetLogicalSize.width >= 640, targetLogicalSize.height >= 400 else {
            return nil
        }
        let targetW = Double(targetLogicalSize.width)
        let targetH = Double(targetLogicalSize.height)
        let targetAspect = targetW / targetH

        let usable = candidates.filter {
            $0.logicalWidth >= 800 && $0.logicalHeight >= 500
                && $0.pixelWidth >= $0.logicalWidth && $0.pixelHeight >= $0.logicalHeight
        }
        guard !usable.isEmpty else { return nil }

        func score(_ mode: RemoteDisplayModeCandidate) -> Double {
            let w = Double(mode.logicalWidth)
            let h = Double(mode.logicalHeight)
            let aspectDiff = abs(log((w / h) / targetAspect))
            let sizeDiff = abs(log(w / targetW)) + abs(log(h / targetH))
            let hiDPIPenalty: Double
            if preferHiDPI {
                hiDPIPenalty = mode.isHiDPI ? 0.0 : 0.35
            } else {
                hiDPIPenalty = mode.isHiDPI ? 0.08 : 0.0
            }
            let refreshPenalty: Double = (mode.refreshRate > 0 && mode.refreshRate < 50.0) ? 0.20 : 0.0
            return aspectDiff * 3.0 + sizeDiff + hiDPIPenalty + refreshPenalty
        }

        return usable.min { lhs, rhs in
            let lScore = score(lhs)
            let rScore = score(rhs)
            if abs(lScore - rScore) > 0.0001 {
                return lScore < rScore
            }
            if lhs.isHiDPI != rhs.isHiDPI {
                return preferHiDPI ? lhs.isHiDPI : !lhs.isHiDPI
            }
            if abs(lhs.refreshRate - rhs.refreshRate) > 0.5 {
                return lhs.refreshRate > rhs.refreshRate
            }
            return lhs.pixelWidth > rhs.pixelWidth
        }
    }
}

public enum RemoteWindowSizing {
    /// Default fallback logical size when a freshly launched remote app has not yet created a window.
    public static let defaultApplicationSize = CGSize(width: 1040, height: 700)

    /// Default windowed scale ratio for Remote Desktop relative to the active screen's dimensions.
    public static let desktopDefaultScreenRatio: CGFloat = 0.88

    /// Computes a centered, windowed initial frame for Remote Desktop bounded within
    /// `clientVisibleFrame`. For physical displays, the content area matches `remoteLogicalSize`'s
    /// aspect ratio (accounting for `titlebarHeight`) so the window opens without side/top letterbox bars.
    public static func desktopInitialWindowFrame(
        remoteLogicalSize: CGSize,
        clientScreenFrame: CGRect,
        clientVisibleFrame: CGRect,
        isVirtual: Bool,
        titlebarHeight: CGFloat = 28
    ) -> CGRect {
        let visible = (clientVisibleFrame.width >= 320 && clientVisibleFrame.height >= 240)
            ? clientVisibleFrame
            : CGRect(x: 60, y: 60, width: 1440, height: 900)
        let screen = (clientScreenFrame.width >= visible.width && clientScreenFrame.height >= visible.height)
            ? clientScreenFrame
            : visible

        let marginX: CGFloat = min(16, visible.width * 0.02)
        let marginY: CGFloat = min(12, visible.height * 0.02)
        let maxW = max(640, (visible.width - marginX * 2).rounded(.down))
        let maxH = max(420, (visible.height - marginY * 2).rounded(.down))

        let desiredW = min(maxW, (screen.width * desktopDefaultScreenRatio).rounded())
        let desiredH = min(maxH, (screen.height * desktopDefaultScreenRatio).rounded())
        let chromeH = max(0, min(64, titlebarHeight))

        let targetW: CGFloat
        let targetH: CGFloat
        if !isVirtual,
           remoteLogicalSize.width.isFinite, remoteLogicalSize.height.isFinite,
           remoteLogicalSize.width >= 60, remoteLogicalSize.height >= 48 {
            let maxContentW = max(640, desiredW)
            let maxContentH = max(360, desiredH - chromeH)
            let scale = min(maxContentW / remoteLogicalSize.width, maxContentH / remoteLogicalSize.height)
            let contentW = max(640, min(maxW, (remoteLogicalSize.width * scale).rounded()))
            let contentH = max(360, min(maxContentH, (remoteLogicalSize.height * scale).rounded()))
            targetW = max(640, CGFloat(Int(contentW) & ~1))
            targetH = max(400, min(maxH, CGFloat(Int((contentH + chromeH).rounded()) & ~1)))
        } else {
            targetW = max(640, min(maxW, CGFloat(Int(desiredW) & ~1)))
            targetH = max(420, min(maxH, CGFloat(Int(desiredH) & ~1)))
        }

        let originX = (visible.midX - targetW / 2).rounded()
        let originY = (visible.midY - targetH / 2).rounded()
        return CGRect(x: originX, y: originY, width: targetW, height: targetH)
    }

    /// Computes a Remote Application's initial logical window size and HiDPI virtual-display scale:
    /// - Preserves the exact original window size from the host Mac whenever it is comfortably readable.
    /// - Proportionally upscales very small windows (preserving exact aspect ratio) and forces 2x HiDPI
    ///   rendering on the virtual display so scaled text & UI stay sharp on both 1x and 2x client screens.
    /// - Never shrinks the remote window itself: windows larger than the client's visible screen keep
    ///   their original logical size on the host (same layout as before) and the client only scales the
    ///   picture down via `viewScale`, so the app is neither squeezed nor left small after closing.
    public static func applicationTargetLayout(
        originalWindowSize: CGSize?,
        clientVisibleSize: CGSize,
        clientScaleFactor: Double
    ) -> RemoteApplicationWindowLayout {
        let clientScale = RemoteVirtualDisplayLayout.normalizedScaleFactor(clientScaleFactor)
        let budgetW = max(
            CGFloat(RemoteVirtualDisplayLayout.appMinLogicalWidth),
            min(CGFloat(RemoteVirtualDisplayLayout.maxLogicalWidth), (clientVisibleSize.width.isFinite && clientVisibleSize.width > 0 ? clientVisibleSize.width : 1360) - 32)
        )
        let budgetH = max(
            CGFloat(RemoteVirtualDisplayLayout.appMinLogicalHeight),
            min(CGFloat(RemoteVirtualDisplayLayout.maxLogicalHeight), (clientVisibleSize.height.isFinite && clientVisibleSize.height > 0 ? clientVisibleSize.height : 860) - 32)
        )

        guard let raw = originalWindowSize,
              raw.width.isFinite, raw.height.isFinite,
              raw.width >= 60, raw.height >= 48 else {
            let fallbackW = min(defaultApplicationSize.width, budgetW)
            let fallbackH = min(defaultApplicationSize.height, budgetH)
            let normalized = RemoteVirtualDisplayLayout.normalizedLogicalSize(
                requestedWidth: Int(fallbackW.rounded()),
                requestedHeight: Int(fallbackH.rounded()),
                kind: .application
            )
            return RemoteApplicationWindowLayout(
                logicalSize: CGSize(width: normalized.width, height: normalized.height),
                virtualDisplayScale: clientScale,
                scaleApplied: 1.0
            )
        }

        let longEdge = max(raw.width, raw.height)
        let shortEdge = min(raw.width, raw.height)

        let scaleApplied: CGFloat
        if raw.width > budgetW || raw.height > budgetH {
            // Original window is larger than the client screen: keep it 1:1 on the host and let the
            // client shrink the picture proportionally, instead of relayouting the remote app smaller.
            let hostW = min(raw.width.rounded(), CGFloat(RemoteVirtualDisplayLayout.maxLogicalWidth))
            let hostH = min(raw.height.rounded(), CGFloat(RemoteVirtualDisplayLayout.maxLogicalHeight))
            let viewScale = max(0.25, min(1.0, min(budgetW / hostW, budgetH / hostH)))
            let normalized = RemoteVirtualDisplayLayout.normalizedLogicalSize(
                requestedWidth: Int(hostW),
                requestedHeight: Int(hostH),
                kind: .application
            )
            return RemoteApplicationWindowLayout(
                logicalSize: CGSize(width: normalized.width, height: normalized.height),
                virtualDisplayScale: clientScale,
                scaleApplied: 1.0,
                viewScale: Double(viewScale)
            )
        } else if longEdge < 640 || shortEdge < 420 {
            // Original window is very small: upscale proportionally while respecting client screen & HiDPI crispness.
            let desiredLong: CGFloat = 720
            let desiredShort: CGFloat = 480
            let neededScale = max(desiredLong / max(1, longEdge), desiredShort / max(1, shortEdge))
            // On 2x Retina clients cap zoom at 1.75x (keeps native 2x HiDPI crisp without bloating);
            // on 1x clients, 2x HiDPI supersampling allows up to 2.0x sharp magnification.
            let maxUpscale: CGFloat = clientScale >= 1.5 ? 1.75 : 2.0
            let capInClient = min(budgetW * 0.84 / raw.width, budgetH * 0.84 / raw.height)
            scaleApplied = max(1.0, min(neededScale, min(maxUpscale, capInClient)))
        } else {
            // Normal window size: keep 1:1 original logical size from the host Mac.
            scaleApplied = 1.0
        }

        var targetW = (raw.width * scaleApplied).rounded()
        var targetH = (raw.height * scaleApplied).rounded()

        // Ensure dimensions stay within CGVirtualDisplay safe bounds while preserving aspect if clamping.
        let minW = CGFloat(RemoteVirtualDisplayLayout.appMinLogicalWidth)
        let minH = CGFloat(RemoteVirtualDisplayLayout.appMinLogicalHeight)
        if targetW < minW || targetH < minH {
            let minScale = max(minW / max(1, targetW), minH / max(1, targetH))
            let safeScale = min(minScale, min(budgetW / max(1, targetW), budgetH / max(1, targetH)))
            if safeScale > 1.0 {
                targetW = (targetW * safeScale).rounded()
                targetH = (targetH * safeScale).rounded()
            }
        }

        let clampedW = min(max(Int(targetW), RemoteVirtualDisplayLayout.appMinLogicalWidth), Int(budgetW)) & ~1
        let clampedH = min(max(Int(targetH), RemoteVirtualDisplayLayout.appMinLogicalHeight), Int(budgetH)) & ~1
        let finalW = max(RemoteVirtualDisplayLayout.appMinLogicalWidth, clampedW)
        let finalH = max(RemoteVirtualDisplayLayout.appMinLogicalHeight, clampedH)

        // Use 2x HiDPI whenever the client is HiDPI OR we proportionally upscaled a tiny window
        // so upscaled text/UI renders at crisp Retina density instead of blurry bitmap magnification.
        let virtualScale: Double = (clientScale >= 1.5 || scaleApplied > 1.05) ? 2.0 : 1.0

        return RemoteApplicationWindowLayout(
            logicalSize: CGSize(width: finalW, height: finalH),
            virtualDisplayScale: virtualScale,
            scaleApplied: Double(scaleApplied)
        )
    }
}
