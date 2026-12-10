import DeskFuseCore
import SwiftUI

/// 功能关闭页的矢量演示动画，1:1 复刻旧版 `FeatureDemo.vue`（原生 FeatureDemos）的画面结构与时间轴，
/// 并为工作流提供统一舞台风格的矢量演示。
struct DFFeatureDemo: View {
    /// `--ui-gallery` 截图时固定到经典静态帧，避免异步动画时序抖动。
    @MainActor static var galleryUseStillFrame = false

    let feature: NativeFeature
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let viewWidth: CGFloat = 304
    private static let viewHeight: CGFloat = 112
    private static let screenW: CGFloat = 132
    private static let screenH: CGFloat = 84
    private static let screenGap: CGFloat = 40
    private static let rightX: CGFloat = 172
    private static let captionY: CGFloat = 102

    private var meta: (period: Double, still: Double, label: String) {
        switch feature {
        case .input:
            (4.2, 0.72, "演示：鼠标移到此 Mac 屏幕右侧边缘后，进入另一台电脑的屏幕")
        case .clipboard:
            (4.6, 0.80, "演示：在此 Mac 复制的内容出现在另一台电脑的剪贴板历史中，并可直接粘贴")
        case .remoteControl:
            (4.6, 0.68, "演示：把另一台电脑的桌面或应用窗口串流到此 Mac，并直接用键鼠同步操作")
        case .files:
            (5.4, 0.85, "演示：手机和电脑浏览器把图片与数据经局域网直接发送到这台电脑")
        case .microphone:
            (2.4, 0.30, "演示：另一台 Mac 的麦克风声音实时传到此 Mac")
        case .mouse:
            (4.0, 0.60, "演示：按下鼠标侧键即可切换到下一个桌面")
        case .workflows:
            (4.4, 0.68, "演示：剪贴板内容经过自动化流水线处理后直接输出可用结果")
        }
    }

    private var remoteTint: Color {
        scheme == .dark
            ? Color(red: 0xBF / 255.0, green: 0x5A / 255.0, blue: 0xF2 / 255.0)
            : Color(red: 0xAF / 255.0, green: 0x52 / 255.0, blue: 0xDE / 255.0)
    }

    var body: some View {
        let paused = reduceMotion || Self.galleryUseStillFrame
        TimelineView(.animation(paused: paused)) { timeline in
            let progress = paused
                ? meta.still
                : (timeline.date.timeIntervalSinceReferenceDate / meta.period).truncatingRemainder(dividingBy: 1.0)
            Canvas(rendersAsynchronously: false) { context, size in
                let scale = min(size.width / Self.viewWidth, size.height / Self.viewHeight)
                let originX = (size.width - Self.viewWidth * scale) / 2
                let originY = (size.height - Self.viewHeight * scale) / 2
                var ctx = context
                ctx.translateBy(x: originX, y: originY)
                ctx.scaleBy(x: scale, y: scale)
                drawScene(in: &ctx, p: progress < 0 ? progress + 1 : progress)
            }
        }
        .frame(width: Self.viewWidth, height: Self.viewHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meta.label)
    }

    // MARK: - Math helpers (matching FeatureDemo.vue DemoCurve)

    private func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
    private func mix(_ from: Double, _ to: Double, _ t: Double) -> Double { from + (to - from) * t }
    private func smooth(_ v: Double) -> Double { let t = clamp(v); return t * t * (3 - 2 * t) }
    private func easeOut(_ v: Double) -> Double { 1 - pow(1 - clamp(v), 3) }
    private func segment(_ v: Double, _ start: Double, _ end: Double) -> Double { clamp((v - start) / (end - start)) }
    private func pulse(_ v: Double, _ start: Double, _ end: Double) -> Double {
        let t = segment(v, start, end)
        return (t > 0 && t < 1) ? sin(.pi * t) : 0
    }
    private func fade(_ v: Double, edge: Double = 0.1) -> Double {
        if v < edge { return clamp(v / edge) }
        if v > 1 - edge { return clamp((1 - v) / edge) }
        return 1
    }

    private struct LegState {
        let x: Double
        let y: Double
        let opacity: Double
        let landed: Double
    }

    private func leg(_ v: Double, _ start: Double, _ end: Double, from: CGPoint, to: CGPoint) -> LegState {
        let t = smooth(segment(v, start, end))
        let edge = 0.03
        return LegState(
            x: mix(from.x, to.x, t),
            y: mix(from.y, to.y, t) - 10 * sin(.pi * t),
            opacity: fade(v) * segment(v, start, start + edge) * (1 - segment(v, end - edge, end)),
            landed: easeOut(segment(v, end, end + 0.06)) * fade(v)
        )
    }

    // MARK: - Scene Dispatcher

    private func drawScene(in ctx: inout GraphicsContext, p raw: Double) {
        let p = clamp(raw)
        switch feature {
        case .input: drawInput(in: &ctx, p: p)
        case .clipboard: drawClipboard(in: &ctx, p: p)
        case .remoteControl: drawRemoteControl(in: &ctx, p: p)
        case .files: drawFiles(in: &ctx, p: p)
        case .microphone: drawMicrophone(in: &ctx, p: p)
        case .mouse: drawMouse(in: &ctx, p: p)
        case .workflows: drawWorkflows(in: &ctx, p: p)
        }
    }

    // MARK: - Shared Chrome

    private var surfaceColor: Color { DFPalette.surface(scheme) }
    private var lineColor: Color { DFPalette.line(scheme) }
    private var controlColor: Color { DFPalette.control(scheme) }
    private var secondaryColor: Color { DFPalette.secondaryText(scheme) }
    private var primaryColor: Color { scheme == .dark ? Color.white : Color(white: 0.11) }

    private func drawScreen(
        in ctx: inout GraphicsContext,
        x: CGFloat,
        active: Bool,
        tint: Color,
        content: (inout GraphicsContext) -> Void
    ) {
        let rect = CGRect(x: x, y: 0, width: Self.screenW, height: Self.screenH)
        let rounded = Path(roundedRect: rect, cornerRadius: 8)
        ctx.fill(rounded, with: .color(surfaceColor))
        ctx.stroke(rounded, with: .color(active ? tint : lineColor), lineWidth: 1)

        var clipped = ctx
        clipped.clip(to: rounded)
        clipped.translateBy(x: x, y: 0)
        let bar = CGRect(x: 0, y: 0, width: Self.screenW, height: 8)
        clipped.fill(Path(bar), with: .color(tint.opacity(active ? 0.9 : 0.22)))
        content(&clipped)
    }

    private func drawCaptions(in ctx: inout GraphicsContext, left: String, leftActive: Bool, right: String, rightActive: Bool) {
        drawCaption(in: &ctx, x: 66, text: left, active: leftActive)
        drawCaption(in: &ctx, x: 238, text: right, active: rightActive)
    }

    private func drawCaption(in ctx: inout GraphicsContext, x: CGFloat, text: String, active: Bool) {
        let resolved = ctx.resolve(
            Text(text)
                .font(.system(size: 9, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? primaryColor : secondaryColor)
        )
        ctx.draw(resolved, at: CGPoint(x: x, y: Self.captionY), anchor: .center)
    }

    private func fillPill(_ ctx: inout GraphicsContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat, color: Color) {
        ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r), with: .color(color))
    }

    // MARK: - 1. Input (键鼠共享)

    private func drawInput(in ctx: inout GraphicsContext, p: Double) {
        let y = Double(Self.screenH) * (0.62 - 0.17 * smooth(p / 0.78))
        let cursorX: Double
        let onRemote: Bool
        if p < 0.48 {
            let t = smooth(segment(p, 0.1, 0.48))
            cursorX = mix(Double(Self.screenW) * 0.3, Double(Self.screenW) - 2, t)
            onRemote = false
        } else {
            let t = easeOut(segment(p, 0.48, 0.78))
            cursorX = mix(Double(Self.screenW + Self.screenGap) + 2, Double(Self.screenW + Self.screenGap) + Double(Self.screenW) * 0.55, t)
            onRemote = true
        }
        let glow: Double = p < 0.42 ? 0 : (p < 0.48 ? (p - 0.42) / 0.06 : max(0, 1 - (p - 0.48) / 0.22))

        drawScreen(in: &ctx, x: 0, active: !onRemote, tint: DFPalette.accent) { s in
            for (index, width) in [92.0, 68.0, 56.0].enumerated() {
                fillPill(&s, x: 20, y: 28 + CGFloat(index) * 11, w: width, h: 5, r: 2.5, color: controlColor)
            }
        }
        drawScreen(in: &ctx, x: Self.rightX, active: onRemote, tint: remoteTint) { s in
            for (index, width) in [72.0, 92.0, 48.0].enumerated() {
                fillPill(&s, x: 20, y: 28 + CGFloat(index) * 11, w: width, h: 5, r: 2.5, color: controlColor)
            }
        }

        if glow > 0 {
            fillPill(&ctx, x: 128, y: 12, w: 3, h: 60, r: 1.5, color: DFPalette.accent.opacity(glow))
            fillPill(&ctx, x: 171, y: 12, w: 3, h: 60, r: 1.5, color: DFPalette.accent.opacity(glow))
        }

        let cursorOpacity = fade(p)
        var cursorCtx = ctx
        cursorCtx.opacity = cursorOpacity
        cursorCtx.translateBy(x: cursorX, y: y)
        var pointer = Path()
        pointer.move(to: .zero)
        pointer.addLine(to: CGPoint(x: 0, y: 13))
        pointer.addLine(to: CGPoint(x: 4, y: 9.4))
        pointer.addLine(to: CGPoint(x: 7, y: 16.2))
        pointer.addLine(to: CGPoint(x: 9.8, y: 14.9))
        pointer.addLine(to: CGPoint(x: 6.8, y: 8.3))
        pointer.addLine(to: CGPoint(x: 12.2, y: 8.3))
        pointer.closeSubpath()
        cursorCtx.fill(pointer, with: .color(primaryColor))
        cursorCtx.stroke(pointer, with: .color(surfaceColor), style: StrokeStyle(lineWidth: 0.8, lineJoin: .round))

        drawCaptions(in: &ctx, left: "此 Mac", leftActive: !onRemote, right: "另一台电脑", rightActive: onRemote)
    }

    private func drawPointer(in ctx: inout GraphicsContext, at point: CGPoint, opacity: Double, scale: Double = 1.0) {
        guard opacity > 0.01 else { return }
        var cursorCtx = ctx
        cursorCtx.opacity = opacity
        cursorCtx.translateBy(x: point.x, y: point.y)
        if scale != 1.0 {
            cursorCtx.scaleBy(x: scale, y: scale)
        }
        var pointer = Path()
        pointer.move(to: .zero)
        pointer.addLine(to: CGPoint(x: 0, y: 13))
        pointer.addLine(to: CGPoint(x: 4, y: 9.4))
        pointer.addLine(to: CGPoint(x: 7, y: 16.2))
        pointer.addLine(to: CGPoint(x: 9.8, y: 14.9))
        pointer.addLine(to: CGPoint(x: 6.8, y: 8.3))
        pointer.addLine(to: CGPoint(x: 12.2, y: 8.3))
        pointer.closeSubpath()
        cursorCtx.fill(pointer, with: .color(primaryColor))
        cursorCtx.stroke(pointer, with: .color(surfaceColor), style: StrokeStyle(lineWidth: 0.8, lineJoin: .round))
    }

    // MARK: - 1.5. Remote Control (远程控制)

    private func drawRemoteControl(in ctx: inout GraphicsContext, p: Double) {
        let launch = smooth(segment(p, 0.08, 0.34))
        let landed = p >= 0.34
        let windowFade = fade(p)
        let pointerMove = smooth(segment(p, 0.36, 0.56))
        let clickPulse = pulse(p, 0.56, 0.70)
        let clickRing = segment(p, 0.57, 0.74)
        let acted = easeOut(segment(p, 0.60, 0.70)) * windowFade
        let returnPulse = segment(p, 0.58, 0.72)
        let streamWaves = [0, 1].map { (p * 1.8 + Double($0) * 0.5).truncatingRemainder(dividingBy: 1) }

        let leftActive = p < 0.36 || acted > 0.1
        let rightActive = p >= 0.24

        // Left screen: remote computer running the app/desktop
        drawScreen(in: &ctx, x: 0, active: leftActive, tint: remoteTint) { s in
            drawRemoteWindowMockup(
                in: &s,
                rect: CGRect(x: 16, y: 18, width: 100, height: 56),
                borderColor: acted > 0.1 ? remoteTint.opacity(0.65) : lineColor,
                barTint: remoteTint,
                acted: acted,
                showLiveDot: false
            )
        }

        // Right screen: local Mac displaying the streamed remote window above local desktop
        drawScreen(in: &ctx, x: Self.rightX, active: rightActive, tint: DFPalette.accent) { s in
            // Subtle local desktop background lines to show floating window depth
            for (index, width) in [84.0, 62.0, 48.0].enumerated() {
                fillPill(&s, x: 16, y: 20 + CGFloat(index) * 12, w: width, h: 4, r: 2, color: controlColor.opacity(0.65))
            }
            if landed {
                var winCtx = s
                winCtx.opacity = windowFade
                drawRemoteWindowMockup(
                    in: &winCtx,
                    rect: CGRect(x: 18, y: 17, width: 96, height: 56),
                    borderColor: DFPalette.accent.opacity(0.85),
                    barTint: DFPalette.accent,
                    acted: acted,
                    showLiveDot: true
                )
            }
        }

        // Streaming dashed guide + flowing stream dots (left -> right)
        var dash = Path()
        dash.move(to: CGPoint(x: 136, y: 42))
        dash.addLine(to: CGPoint(x: 168, y: 42))
        ctx.stroke(
            dash,
            with: .color(DFPalette.accent.opacity(0.42)),
            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 4])
        )
        for wave in streamWaves {
            let cx = mix(137, 167, wave)
            ctx.fill(
                Path(ellipseIn: CGRect(x: cx - 2, y: 40, width: 4, height: 4)),
                with: .color(remoteTint.opacity(0.75 * sin(.pi * wave) * windowFade))
            )
        }
        // Reverse input pulse (right -> left) on click
        if returnPulse > 0, returnPulse < 1 {
            let rx = mix(167, 137, smooth(returnPulse))
            ctx.fill(
                Path(ellipseIn: CGRect(x: rx - 2.4, y: 39.6, width: 4.8, height: 4.8)),
                with: .color(DFPalette.accent.opacity(sin(.pi * returnPulse)))
            )
        }

        // Flying remote window from left screen to right screen
        if !landed {
            let flyOpacity = windowFade * segment(p, 0.06, 0.14)
            if flyOpacity > 0.01 {
                let cx = mix(66, Double(Self.rightX) + 66, launch)
                let cy = 45 - 11 * sin(.pi * launch)
                let scale = mix(0.46, 0.96, launch)
                var flyCtx = ctx
                flyCtx.opacity = flyOpacity
                flyCtx.translateBy(x: cx, y: cy)
                flyCtx.scaleBy(x: scale, y: scale)
                drawRemoteWindowMockup(
                    in: &flyCtx,
                    rect: CGRect(x: -48, y: -28, width: 96, height: 56),
                    borderColor: DFPalette.accent.opacity(0.85),
                    barTint: DFPalette.accent,
                    acted: 0,
                    showLiveDot: true
                )
            }
        }

        // Click ripple & local cursor operating inside the streamed remote window
        let buttonCenter = CGPoint(x: Self.rightX + 76, y: 58.5)
        if clickRing > 0, clickRing < 1 {
            let r = mix(2.5, 10.5, easeOut(clickRing))
            ctx.stroke(
                Path(ellipseIn: CGRect(x: buttonCenter.x - r, y: buttonCenter.y - r, width: r * 2, height: r * 2)),
                with: .color(DFPalette.accent.opacity(0.75 * (1 - clickRing) * windowFade)),
                lineWidth: 1.2
            )
        }
        if landed {
            let cursorOpacity = windowFade * segment(p, 0.34, 0.40)
            let cursorPoint = CGPoint(
                x: mix(Double(Self.rightX) + 106, Double(buttonCenter.x) + 1, pointerMove),
                y: mix(71, Double(buttonCenter.y) + 1, pointerMove)
            )
            drawPointer(in: &ctx, at: cursorPoint, opacity: cursorOpacity, scale: 1 - 0.12 * clickPulse)
        }

        drawCaptions(in: &ctx, left: "另一台电脑", leftActive: leftActive, right: "此 Mac", rightActive: rightActive)
    }

    private func drawRemoteWindowMockup(
        in ctx: inout GraphicsContext,
        rect: CGRect,
        borderColor: Color,
        barTint: Color,
        acted: Double,
        showLiveDot: Bool
    ) {
        let shape = Path(roundedRect: rect, cornerRadius: 4)
        ctx.fill(shape, with: .color(surfaceColor))
        ctx.stroke(shape, with: .color(borderColor), lineWidth: 1)

        var inner = ctx
        inner.clip(to: shape)
        inner.translateBy(x: rect.minX, y: rect.minY)
        let w = rect.width
        let h = rect.height

        // Mini title bar
        inner.fill(Path(CGRect(x: 0, y: 0, width: w, height: 11)), with: .color(barTint.opacity(0.14)))
        for (idx, dx) in [6.5, 11.5, 16.5].enumerated() {
            let dotAlpha = idx == 0 ? 0.72 : 0.35
            inner.fill(
                Path(ellipseIn: CGRect(x: dx - 1.3, y: 5.5 - 1.3, width: 2.6, height: 2.6)),
                with: .color(barTint.opacity(dotAlpha))
            )
        }
        fillPill(&inner, x: 23, y: 4.2, w: 22, h: 2.6, r: 1.3, color: barTint.opacity(0.35))
        if showLiveDot {
            inner.fill(
                Path(ellipseIn: CGRect(x: w - 9.5, y: 3.3, width: 4.4, height: 4.4)),
                with: .color(DFPalette.success)
            )
        }

        // Mini sidebar
        for (idx, width) in [15.0, 12.0, 14.0].enumerated() {
            fillPill(&inner, x: 6, y: 16 + CGFloat(idx) * 8, w: width, h: 3.2, r: 1.6, color: controlColor)
        }
        var split = Path()
        split.move(to: CGPoint(x: 26, y: 11))
        split.addLine(to: CGPoint(x: 26, y: h))
        inner.stroke(split, with: .color(lineColor.opacity(0.75)), lineWidth: 0.75)

        // Content rows
        fillPill(&inner, x: 32, y: 16, w: w - 44, h: 3.8, r: 1.9, color: controlColor)
        fillPill(&inner, x: 32, y: 23.5, w: w - 56, h: 3.8, r: 1.9, color: controlColor)

        // Interactive action tile synchronized across both screens
        let tileRect = CGRect(x: 32, y: 33, width: w - 39, height: 15.5)
        let tilePath = Path(roundedRect: tileRect, cornerRadius: 3)
        let activeColor = acted > 0.05 ? DFPalette.accent : barTint
        inner.fill(tilePath, with: .color(activeColor.opacity(0.08 + 0.14 * acted)))
        inner.stroke(tilePath, with: .color(activeColor.opacity(0.32 + 0.56 * acted)), lineWidth: 0.9)
        fillPill(&inner, x: 37, y: 38.8, w: 22, h: 3.6, r: 1.8, color: activeColor.opacity(0.45 + 0.45 * acted))

        if acted > 0.05 {
            var badge = inner
            badge.opacity = acted
            let cx = tileRect.maxX - 8
            let cy = tileRect.midY
            badge.fill(Path(ellipseIn: CGRect(x: cx - 4.2, y: cy - 4.2, width: 8.4, height: 8.4)), with: .color(DFPalette.success))
            var check = Path()
            check.move(to: CGPoint(x: cx - 2.1, y: cy))
            check.addLine(to: CGPoint(x: cx - 0.5, y: cy + 1.6))
            check.addLine(to: CGPoint(x: cx + 2.2, y: cy - 1.6))
            badge.stroke(check, with: .color(.white), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
        }
    }

    // MARK: - 2. Clipboard (剪贴板)

    private func drawClipboard(in ctx: inout GraphicsContext, p: Double) {
        let historyTop = Double(Self.screenH) * 0.36
        let start = CGPoint(x: Self.screenW * 0.42, y: Self.screenH * 0.5)
        let end = CGPoint(x: Self.rightX + Self.screenW / 2, y: historyTop)
        let t = smooth(segment(p, 0.24, 0.6))
        let landed = easeOut(segment(p, 0.58, 0.7))
        let chipWidth = mix(56, 92, landed)
        let chipX = mix(start.x, end.x, t)
        let chipY = mix(start.y, end.y, t) - 26 * sin(.pi * t)
        let chipOpacity = fade(p) * segment(p, 0.06, 0.14)
        let copyPulse = pulse(p, 0.08, 0.24)
        let pastePulse = pulse(p, 0.7, 0.86)

        drawScreen(in: &ctx, x: 0, active: t < 0.5, tint: DFPalette.accent) { s in
            for (index, width) in [92.0, 68.0, 56.0].enumerated() {
                fillPill(&s, x: 20, y: 28 + CGFloat(index) * 11, w: width, h: 5, r: 2.5, color: controlColor)
            }
        }
        drawScreen(in: &ctx, x: Self.rightX, active: t >= 0.5, tint: remoteTint) { s in
            for row in 0..<3 {
                let ry = historyTop + Double(row) * 16 + 16 * landed
                fillPill(&s, x: 20, y: ry, w: 92, h: 12, r: 2, color: controlColor)
            }
        }

        if chipOpacity > 0 {
            let chipRect = CGRect(x: chipX - chipWidth / 2, y: chipY - 6, width: chipWidth, height: 12)
            let chipPath = Path(roundedRect: chipRect, cornerRadius: 2)
            ctx.fill(chipPath, with: .color(DFPalette.accent.opacity(0.16 * chipOpacity)))
            ctx.stroke(chipPath, with: .color(DFPalette.accent.opacity(chipOpacity)), lineWidth: 1)
        }

        drawKeycap(in: &ctx, center: CGPoint(x: 110, y: 68), text: "⌘C", pulse: copyPulse, opacity: landed < 1 ? 1 : 0.4)
        drawKeycap(in: &ctx, center: CGPoint(x: 282, y: 68), text: "⌘V", pulse: pastePulse, opacity: landed > 0 ? 1 : 0.4)

        drawCaptions(in: &ctx, left: "此 Mac", leftActive: t < 0.5, right: "另一台电脑", rightActive: t >= 0.5)
    }

    private func drawKeycap(in ctx: inout GraphicsContext, center: CGPoint, text: String, pulse: Double, opacity: Double) {
        var k = ctx
        k.opacity = opacity
        k.translateBy(x: center.x, y: center.y)
        let s = 1 + 0.12 * pulse
        k.scaleBy(x: s, y: s)
        let rect = Path(roundedRect: CGRect(x: -16, y: -8, width: 32, height: 16), cornerRadius: 3)
        k.fill(rect, with: .color(controlColor))
        if pulse > 0 {
            k.stroke(rect, with: .color(DFPalette.accent.opacity(pulse)), lineWidth: 1)
        }
        let label = k.resolve(
            Text(text)
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(pulse > 0.5 ? DFPalette.accent : secondaryColor)
        )
        k.draw(label, at: .zero, anchor: .center)
    }

    // MARK: - 3. Files (局域网传输)

    private func drawFiles(in ctx: inout GraphicsContext, p: Double) {
        let midY = Double(Self.screenH) / 2
        let browserCenter = CGPoint(x: 42, y: midY)
        let phoneCenter = CGPoint(x: Self.screenW - 21, y: midY)
        let macCenter = Double(Self.rightX + Self.screenW / 2)
        let tileOffset = 24.0
        let tileY = midY + 4

        let imageLeg = leg(p, 0.08, 0.34, from: phoneCenter, to: CGPoint(x: macCenter - tileOffset, y: tileY))
        let dataLeg = leg(p, 0.46, 0.72, from: browserCenter, to: CGPoint(x: macCenter + tileOffset, y: tileY))
        let phoneActive = p >= 0.04 && p < 0.38
        let browserActive = p >= 0.42 && p < 0.76
        let receiving = p >= 0.2 && p < 0.9

        drawScreen(in: &ctx, x: Self.rightX, active: receiving, tint: DFPalette.accent) { s in
            drawLandedTile(in: &s, x: 42, landed: imageLeg.landed, isImage: true)
            drawLandedTile(in: &s, x: 90, landed: dataLeg.landed, isImage: false)
        }

        // Browser silhouette
        let bRect = Path(roundedRect: CGRect(x: 0, y: 13, width: 84, height: 58), cornerRadius: 4)
        ctx.fill(bRect, with: .color(surfaceColor))
        ctx.stroke(bRect, with: .color(browserActive ? DFPalette.accent : lineColor), lineWidth: 1)
        let bDotColor = remoteTint.opacity(browserActive ? 0.9 : 0.25)
        for dx in [8.0, 14.0, 20.0] {
            ctx.fill(Path(ellipseIn: CGRect(x: dx - 1.6, y: 21 - 1.6, width: 3.2, height: 3.2)), with: .color(bDotColor))
        }
        fillPill(&ctx, x: 27, y: 18, w: 30, h: 4, r: 2, color: bDotColor)
        var docIcon = ctx
        docIcon.translateBy(x: 42, y: 47)
        let bStroke = browserActive ? DFPalette.accent : secondaryColor
        drawDocGlyph(in: &docIcon, color: bStroke)

        // Phone silhouette
        let pRect = Path(roundedRect: CGRect(x: 90, y: 4, width: 42, height: 76), cornerRadius: 5)
        ctx.fill(pRect, with: .color(surfaceColor))
        ctx.stroke(pRect, with: .color(phoneActive ? DFPalette.accent : lineColor), lineWidth: 1)
        fillPill(&ctx, x: 105, y: 9, w: 12, h: 3, r: 1.5, color: remoteTint.opacity(phoneActive ? 0.9 : 0.25))
        var phoneIcon = ctx
        phoneIcon.translateBy(x: 111, y: 42)
        let pStroke = phoneActive ? DFPalette.accent : secondaryColor
        let picFrame = Path(roundedRect: CGRect(x: -8, y: -8, width: 16, height: 16), cornerRadius: 2)
        phoneIcon.stroke(picFrame, with: .color(pStroke), lineWidth: 1.2)
        var hills = Path()
        hills.move(to: CGPoint(x: -6, y: 3))
        hills.addLine(to: CGPoint(x: -2, y: -1))
        hills.addLine(to: CGPoint(x: 1, y: 2))
        hills.addLine(to: CGPoint(x: 3, y: 0))
        hills.addLine(to: CGPoint(x: 6, y: 4))
        phoneIcon.stroke(hills, with: .color(pStroke), lineWidth: 1.2)
        phoneIcon.stroke(Path(ellipseIn: CGRect(x: -3.5, y: -4.5, width: 3, height: 3)), with: .color(pStroke), lineWidth: 1.2)

        // Dashed transfer guide
        var dash = Path()
        dash.move(to: CGPoint(x: 136, y: 42))
        dash.addLine(to: CGPoint(x: 168, y: 42))
        ctx.stroke(dash, with: .color(DFPalette.accent.opacity(0.45)),
                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 4]))

        // Flying image badge
        if imageLeg.opacity > 0 {
            var fly = ctx
            fly.opacity = imageLeg.opacity
            fly.translateBy(x: imageLeg.x, y: imageLeg.y)
            fly.fill(Path(roundedRect: CGRect(x: -7, y: -7, width: 14, height: 14), cornerRadius: 2), with: .color(DFPalette.accent))
            var m = Path()
            m.move(to: CGPoint(x: -5, y: 3))
            m.addLine(to: CGPoint(x: -1, y: -1))
            m.addLine(to: CGPoint(x: 2, y: 2))
            m.addLine(to: CGPoint(x: 4, y: 0))
            m.addLine(to: CGPoint(x: 6, y: 3))
            fly.stroke(m, with: .color(.white), lineWidth: 1)
            fly.fill(Path(ellipseIn: CGRect(x: -3.2, y: -4.2, width: 2.4, height: 2.4)), with: .color(.white))
        }

        // Flying document badge
        if dataLeg.opacity > 0 {
            var fly = ctx
            fly.opacity = dataLeg.opacity
            fly.translateBy(x: dataLeg.x, y: dataLeg.y)
            fly.fill(Path(roundedRect: CGRect(x: -7, y: -8, width: 14, height: 16), cornerRadius: 2), with: .color(DFPalette.accent))
            var lines = Path()
            lines.move(to: CGPoint(x: -3, y: -5)); lines.addLine(to: CGPoint(x: 3, y: -5))
            lines.move(to: CGPoint(x: -3, y: -1)); lines.addLine(to: CGPoint(x: 3, y: -1))
            lines.move(to: CGPoint(x: -3, y: 3)); lines.addLine(to: CGPoint(x: 1, y: 3))
            fly.stroke(lines, with: .color(.white), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        }

        drawCaptions(in: &ctx, left: "电脑浏览器 · 手机", leftActive: phoneActive || browserActive,
                     right: "这台电脑", rightActive: receiving)
    }

    private func drawDocGlyph(in ctx: inout GraphicsContext, color: Color) {
        var outline = Path()
        outline.move(to: CGPoint(x: -7, y: -9))
        outline.addLine(to: CGPoint(x: 2, y: -9))
        outline.addLine(to: CGPoint(x: 6, y: -5))
        outline.addLine(to: CGPoint(x: 6, y: 9))
        outline.addLine(to: CGPoint(x: -7, y: 9))
        outline.closeSubpath()
        ctx.stroke(outline, with: .color(color), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
        var details = Path()
        details.move(to: CGPoint(x: 2, y: -9)); details.addLine(to: CGPoint(x: 2, y: -5)); details.addLine(to: CGPoint(x: 6, y: -5))
        details.move(to: CGPoint(x: -4, y: 0)); details.addLine(to: CGPoint(x: 2, y: 0))
        details.move(to: CGPoint(x: -4, y: 4)); details.addLine(to: CGPoint(x: 2, y: 4))
        ctx.stroke(details, with: .color(color), lineWidth: 1.2)
    }

    private func drawLandedTile(in ctx: inout GraphicsContext, x: CGFloat, landed: Double, isImage: Bool) {
        guard landed > 0.01 else { return }
        var tile = ctx
        tile.opacity = landed
        tile.translateBy(x: x, y: 46)
        let s = 0.7 + 0.3 * landed
        tile.scaleBy(x: s, y: s)
        tile.fill(Path(roundedRect: CGRect(x: -20, y: -20, width: 40, height: 40), cornerRadius: 4), with: .color(controlColor))
        let accent = DFPalette.accent.opacity(0.85)
        if isImage {
            tile.stroke(Path(roundedRect: CGRect(x: -11, y: -11, width: 22, height: 18), cornerRadius: 2),
                        with: .color(accent), lineWidth: 1.2)
            var m = Path()
            m.move(to: CGPoint(x: -9, y: 4)); m.addLine(to: CGPoint(x: -3, y: -2))
            m.addLine(to: CGPoint(x: 1, y: 2)); m.addLine(to: CGPoint(x: 4, y: -1))
            m.addLine(to: CGPoint(x: 8, y: 4))
            tile.stroke(m, with: .color(accent), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
            tile.fill(Path(ellipseIn: CGRect(x: -6, y: -7, width: 4, height: 4)), with: .color(accent))
        } else {
            var doc = Path()
            doc.move(to: CGPoint(x: -9, y: -12)); doc.addLine(to: CGPoint(x: 3, y: -12))
            doc.addLine(to: CGPoint(x: 9, y: -6)); doc.addLine(to: CGPoint(x: 9, y: 12))
            doc.addLine(to: CGPoint(x: -9, y: 12)); doc.closeSubpath()
            tile.stroke(doc, with: .color(accent), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
            var lines = Path()
            lines.move(to: CGPoint(x: 3, y: -12)); lines.addLine(to: CGPoint(x: 3, y: -6)); lines.addLine(to: CGPoint(x: 9, y: -6))
            lines.move(to: CGPoint(x: -5, y: -2)); lines.addLine(to: CGPoint(x: 5, y: -2))
            lines.move(to: CGPoint(x: -5, y: 2)); lines.addLine(to: CGPoint(x: 5, y: 2))
            lines.move(to: CGPoint(x: -5, y: 6)); lines.addLine(to: CGPoint(x: 2, y: 6))
            tile.stroke(lines, with: .color(accent), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        }
        // Green check badge
        tile.fill(Path(ellipseIn: CGRect(x: 9, y: -19, width: 10, height: 10)), with: .color(DFPalette.success))
        var check = Path()
        check.move(to: CGPoint(x: 12, y: -14))
        check.addLine(to: CGPoint(x: 13.5, y: -12))
        check.addLine(to: CGPoint(x: 17, y: -17))
        tile.stroke(check, with: .color(.white), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
    }

    // MARK: - 4. Microphone (麦克风共享)

    private func drawMicrophone(in ctx: inout GraphicsContext, p: Double) {
        let ring = (p * 2).truncatingRemainder(dividingBy: 1)
        let waves = [0, 1, 2].map { (p * 2 + Double($0) / 3.0).truncatingRemainder(dividingBy: 1) }
        let levels = [0, 1, 2, 3, 4].map { 0.25 + 0.75 * abs(sin(2 * .pi * (p * 2 + Double($0) * 0.19))) }

        drawScreen(in: &ctx, x: 0, active: true, tint: remoteTint) { s in
            let r = 14 + 13 * ring
            s.stroke(Path(ellipseIn: CGRect(x: 66 - r, y: 42 - r, width: r * 2, height: r * 2)),
                     with: .color(remoteTint.opacity(0.5 * (1 - ring))), lineWidth: 1.5)
            s.stroke(Path(roundedRect: CGRect(x: 62, y: 31, width: 8, height: 14), cornerRadius: 4),
                     with: .color(remoteTint), lineWidth: 1.5)
            var stand = Path()
            stand.move(to: CGPoint(x: 60, y: 41))
            stand.addCurve(to: CGPoint(x: 72, y: 41), control1: CGPoint(x: 60, y: 47), control2: CGPoint(x: 72, y: 47))
            stand.move(to: CGPoint(x: 66, y: 48)); stand.addLine(to: CGPoint(x: 66, y: 53))
            stand.move(to: CGPoint(x: 62, y: 53)); stand.addLine(to: CGPoint(x: 70, y: 53))
            s.stroke(stand, with: .color(remoteTint), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        }

        drawScreen(in: &ctx, x: Self.rightX, active: true, tint: DFPalette.accent) { s in
            for (index, level) in levels.enumerated() {
                let h = 6 + 30 * level
                fillPill(&s, x: 46 + CGFloat(index) * 9, y: 62 - h, w: 5, h: h, r: 2.5, color: DFPalette.accent)
            }
        }

        for wave in waves {
            let cx = mix(95, 205, wave)
            ctx.fill(Path(ellipseIn: CGRect(x: cx - 2.5, y: 43.5, width: 5, height: 5)),
                     with: .color(DFPalette.accent.opacity(sin(.pi * wave))))
        }

        drawCaptions(in: &ctx, left: "另一台 Mac", leftActive: true, right: "此 Mac", rightActive: true)
    }

    // MARK: - 5. Mouse (鼠标按键)

    private func drawMouse(in ctx: inout GraphicsContext, p: Double) {
        let press = pulse(p, 0.1, 0.3)
        let chip = easeOut(segment(p, 0.2, 0.32)) * (1 - segment(p, 0.78, 0.9))
        let desktop = smooth(segment(p, 0.3, 0.58)) * (1 - smooth(segment(p, 0.86, 1)))

        drawScreen(in: &ctx, x: Self.rightX, active: true, tint: DFPalette.accent) { s in
            var slide = s
            slide.translateBy(x: -132 * desktop, y: 8)
            // Space 1
            let w1 = Path(roundedRect: CGRect(x: 20, y: 18, width: 54, height: 34), cornerRadius: 3)
            slide.fill(w1, with: .color(DFPalette.accent.opacity(0.18)))
            slide.stroke(Path(roundedRect: CGRect(x: 24, y: 22, width: 46, height: 26), cornerRadius: 2),
                         with: .color(DFPalette.accent.opacity(0.45)), lineWidth: 1)
            let w2 = Path(roundedRect: CGRect(x: 84, y: 12, width: 40, height: 26), cornerRadius: 3)
            slide.fill(w2, with: .color(remoteTint.opacity(0.18)))
            slide.stroke(Path(roundedRect: CGRect(x: 88, y: 16, width: 32, height: 18), cornerRadius: 2),
                         with: .color(remoteTint.opacity(0.45)), lineWidth: 1)
            // Space 2
            let w3 = Path(roundedRect: CGRect(x: 156, y: 14, width: 70, height: 40), cornerRadius: 3)
            slide.fill(w3, with: .color(DFPalette.accent.opacity(0.18)))
            slide.stroke(Path(roundedRect: CGRect(x: 160, y: 18, width: 62, height: 32), cornerRadius: 2),
                         with: .color(DFPalette.accent.opacity(0.45)), lineWidth: 1)
        }

        // Mouse body
        var m = ctx
        m.translateBy(x: 43, y: 6)
        let body = Path(roundedRect: CGRect(x: 0, y: 0, width: 46, height: 72), cornerRadius: 23)
        m.fill(body, with: .color(surfaceColor))
        m.stroke(body, with: .color(lineColor), lineWidth: 1)
        var divider = Path()
        divider.move(to: CGPoint(x: 8, y: 30)); divider.addLine(to: CGPoint(x: 38, y: 30))
        m.stroke(divider, with: .color(lineColor), lineWidth: 1)
        fillPill(&m, x: 21, y: 11, w: 4, h: 10, r: 2, color: secondaryColor.opacity(0.5))
        fillPill(&m, x: 2 + 1.5 * press, y: 29, w: 5, h: 16, r: 2.5, color: DFPalette.accent.opacity(0.25 + 0.75 * press))

        // Action chip
        if chip > 0.01 {
            var c = ctx
            c.opacity = chip
            c.translateBy(x: 210, y: 62)
            let pill = Path(roundedRect: CGRect(x: 0, y: 0, width: 56, height: 16), cornerRadius: 8)
            c.fill(pill, with: .color(surfaceColor))
            c.stroke(pill, with: .color(lineColor), lineWidth: 1)
            let txt = c.resolve(Text("→ 切换桌面").font(.system(size: 7, weight: .semibold)).foregroundStyle(DFPalette.accent))
            c.draw(txt, at: CGPoint(x: 28, y: 8), anchor: .center)
        }

        drawCaptions(in: &ctx, left: "侧键", leftActive: press > 0.3, right: "此 Mac", rightActive: true)
    }

    // MARK: - 6. Workflows (工作流)

    private func drawWorkflows(in ctx: inout GraphicsContext, p: Double) {
        let step1 = pulse(p, 0.14, 0.42)
        let step2 = pulse(p, 0.36, 0.64)
        let landed = easeOut(segment(p, 0.62, 0.78)) * fade(p)
        let travel = smooth(segment(p, 0.18, 0.64))
        let dotX = mix(108, 200, travel)
        let dotOpacity = fade(p) * segment(p, 0.14, 0.22) * (1 - segment(p, 0.60, 0.68))

        drawScreen(in: &ctx, x: 0, active: p < 0.55, tint: DFPalette.accent) { s in
            for (index, width) in [76.0, 58.0].enumerated() {
                fillPill(&s, x: 18, y: 24 + CGFloat(index) * 11, w: width, h: 5, r: 2.5, color: controlColor)
            }
            let badgeRect = Path(roundedRect: CGRect(x: 18, y: 50, width: 96, height: 18), cornerRadius: 4)
            s.fill(badgeRect, with: .color(DFPalette.accent.opacity(0.12 + 0.16 * step1)))
            s.stroke(badgeRect, with: .color(DFPalette.accent.opacity(0.35 + 0.55 * step1)), lineWidth: 1)
            let label = s.resolve(Text("步骤 1 · 识别内容").font(.system(size: 7, weight: .medium)).foregroundStyle(DFPalette.accent))
            s.draw(label, at: CGPoint(x: 66, y: 59), anchor: .center)
        }

        drawScreen(in: &ctx, x: Self.rightX, active: p >= 0.55, tint: remoteTint) { s in
            let stepRect = Path(roundedRect: CGRect(x: 18, y: 22, width: 96, height: 18), cornerRadius: 4)
            s.fill(stepRect, with: .color(remoteTint.opacity(0.10 + 0.16 * step2)))
            s.stroke(stepRect, with: .color(remoteTint.opacity(0.30 + 0.60 * step2)), lineWidth: 1)
            let stepLabel = s.resolve(Text("步骤 2 · 转换输出").font(.system(size: 7, weight: .medium)).foregroundStyle(remoteTint))
            s.draw(stepLabel, at: CGPoint(x: 66, y: 31), anchor: .center)

            if landed > 0.01 {
                var out = s
                out.opacity = landed
                let outRect = Path(roundedRect: CGRect(x: 18, y: 48, width: 96, height: 22), cornerRadius: 4)
                out.fill(outRect, with: .color(controlColor))
                out.fill(Path(ellipseIn: CGRect(x: 24, y: 54, width: 10, height: 10)), with: .color(DFPalette.success))
                var check = Path()
                check.move(to: CGPoint(x: 27, y: 59)); check.addLine(to: CGPoint(x: 28.5, y: 61)); check.addLine(to: CGPoint(x: 32, y: 56.5))
                out.stroke(check, with: .color(.white), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                let done = out.resolve(Text("自动写回剪贴板").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(primaryColor))
                out.draw(done, at: CGPoint(x: 72, y: 59), anchor: .center)
            }
        }

        // Connector dashed line + moving token
        var line = Path()
        line.move(to: CGPoint(x: 136, y: 42)); line.addLine(to: CGPoint(x: 168, y: 42))
        ctx.stroke(line, with: .color(DFPalette.accent.opacity(0.45)),
                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 4]))
        if dotOpacity > 0 {
            ctx.fill(Path(ellipseIn: CGRect(x: dotX - 3.5, y: 38.5, width: 7, height: 7)),
                     with: .color(DFPalette.accent.opacity(dotOpacity)))
        }

        drawCaptions(in: &ctx, left: "剪贴板输入", leftActive: p < 0.55, right: "流水线输出", rightActive: p >= 0.55)
    }
}
