import DeskFuseCore
import SwiftUI

/// Dragging scrubs the illustration only. No input capture, clipboard or device session is involved.
struct DFFeatureDemo: View {
    @MainActor static var galleryUseStillFrame = false
    let feature: NativeFeature
    @Environment(\.colorScheme) private var scheme
    @Environment(\.controlActiveState) private var activity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    @State private var pausedAt: Date?
    @GestureState private var scrub: CGFloat?
    @State private var hovering = false

    static let size = CGSize(width: 560, height: 244)
    static let period = 5.6
    static let still: Double = 0.79

    static func phase(_ elapsed: TimeInterval) -> Double {
        let cycles = elapsed / period
        return cycles - floor(cycles)
    }

    var body: some View {
        let fixed = reduceMotion || Self.galleryUseStillFrame
        let stopped = activity != .key || pausedAt != nil || scrub != nil
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: fixed || stopped)) { tick in
                let elapsed = (pausedAt ?? tick.date).timeIntervalSince(start)
                let progress = fixed ? Self.still : (scrub ?? Self.phase(elapsed))
                Self.frame(feature, progress: progress, dark: scheme == .dark)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .updating($scrub) { value, state, _ in
                    state = min(1, max(0, value.location.x / width))
                }
                .onEnded { value in
                    let phase = min(1, max(0, value.location.x / width))
                    start = (pausedAt ?? Date()).addingTimeInterval(-phase * Self.period)
                }, including: fixed ? .none : .all)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("演示，" + feature.summary)
            .overlay(alignment: .topLeading) {
                if !fixed {
                    Button {
                        let now = Date()
                        if let pausedAt {
                            start = start.addingTimeInterval(now.timeIntervalSince(pausedAt))
                            self.pausedAt = nil
                        } else {
                            pausedAt = now
                        }
                    } label: {
                        HStack(spacing: DFSpace.xs) {
                            Image(systemName: pausedAt == nil ? "pause.fill" : "play.fill")
                            Text(pausedAt == nil ? "暂停演示" : "继续演示")
                        }
                        .font(DFType.caption.weight(.medium))
                        .padding(.horizontal, DFSpace.s)
                        .frame(height: 28)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pausedAt == nil ? "暂停演示" : "继续演示")
                    .foregroundStyle(.secondary)
                    .opacity(hovering || pausedAt != nil ? 1 : 0.75)
                    .overlay(alignment: .leading) {
                        if hovering && width > 440 {
                            Text("左右拖动预览")
                                .font(DFType.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .offset(x: 84)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .onHover { hovering = $0 }
        }
        .aspectRatio(Self.size.width / Self.size.height, contentMode: .fit)
        .frame(maxWidth: Self.size.width)
    }

    static func frame(_ feature: NativeFeature, progress: Double, dark: Bool) -> some View {
        Canvas { context, size in
            let scale = min(size.width / Self.size.width, size.height / Self.size.height)
            context.translateBy(x: (size.width - Self.size.width * scale) / 2,
                                y: (size.height - Self.size.height * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            let art = DFDemoIllustration(context: context, dark: dark)
            art.scene(feature, progress)
        }
    }
}

private extension DFDemoIllustration {
    func ease(_ p: Double, _ from: Double, _ to: Double) -> Double {
        let t = min(1, max(0, (p - from) / (to - from)))
        return t * t * (3 - 2 * t)
    }

    func scene(_ feature: NativeFeature, _ p: Double) {
        // All scenes return to their initial state before the loop boundary.
        let t = ease(p, 0.15, 0.66) - ease(p, 0.88, 1)
        let result = ease(p, 0.57, 0.75) - ease(p, 0.88, 0.98)
        let pulse = sin(.pi * t)
        switch feature {
        case .workflows: workflow(t, result)
        case .mouse: mouse(p)
        case .microphone: microphone(p)
        case .input, .clipboard, .files, .remoteControl:
            computer(x: 28, notebook: true, active: feature == .input ? 1 - t : 0) { a in
                a.desktop(cool: false)
                switch feature {
                case .input: a.note(selected: false, amount: 1, windows: false, title: "项目计划")
                case .clipboard: a.note(selected: p > 0.09 && p < 0.9, amount: 1, windows: false)
                case .files: a.photoWindow(48, 18, scale: 0.85)
                case .remoteControl: a.photoWindow(47, 19, scale: 0.83, opacity: 1 - t)
                default: break
                }
            }
            computer(x: 307, notebook: false, active: feature == .input ? t : 0) { a in
                a.desktop(cool: true, windows: feature == .input || feature == .clipboard)
                switch feature {
                case .input: a.note(selected: false, amount: result, windows: true, title: "会议记录")
                case .clipboard: a.note(selected: false, amount: result > 0.22 ? 1 : 0, windows: true)
                case .files: a.download(t, result)
                default: break
                }
            }
            switch feature {
            case .input:
                let move = ease(p, 0.06, 0.61) - ease(p, 0.86, 1)
                pointer(135 + 325 * move, 124 - 44 * move, pressed: pulse)
                caption("Mac", "Windows", active: t)
            case .clipboard:
                arrow(280, 106, pulse)
                if p < 0.64 {
                    layer(151 + 261*t, 115 - 62*sin(t * .pi) - 20*t, opacity: pulse) { a in
                        a.panel(-54, -15, 108, 30, 9)
                        a.text("周五  14:00", 0, 0, 14, blue)
                    }
                }
                caption("⌘ C   复制", "Ctrl V   粘贴", active: result)
            case .files:
                arrow(280, 106, pulse)
                if p < 0.7 {
                    layer(140 + 275*t, 120 - 63*sin(t * .pi) - 30*t, scale: 0.45,
                          angle: -10 + 20*t, opacity: pulse) { $0.photoWindow(-78, -54) }
                }
                caption("发送照片", "存入下载", active: result)
            case .remoteControl:
                arrow(280, 106, pulse)
                photoWindow(75 + 267*t, 67 - 32*t - 25*pulse, scale: 0.83 + 0.17*t,
                            opacity: min(1, t * 7))
                pointer(177 + 264*t, 133 - 38*t - 25*pulse)
                caption("远端 Mac", "本机窗口", active: t)
            default: break
            }
        }
    }

    func caption(_ left: String, _ right: String, active: Double) {
        for (x, label, level) in [(140.0, left, 1 - active), (419.0, right, active)] {
            text(label, x, 224, 14, level > 0.5 ? blue : muted)
        }
    }

    func arrow(_ x: CGFloat, _ y: CGFloat, _ pulse: Double) {
        layer(x, y, scale: 1 + 0.12 * pulse) { a in
            a.panel(-17, -17, 34, 34, 17)
            a.stroke([.init(x: -7, y: 0), .init(x: 7, y: 0)], blue, 2)
            a.stroke([.init(x: 1, y: -6), .init(x: 7, y: 0), .init(x: 1, y: 6)], blue, 2)
        }
    }

    func note(selected: Bool, amount: Double, windows: Bool, title: String = "周五  14:00") {
        panel(33, 24, 158, 82, 8)
        if windows {
            box(42, 32, 9, 9, 2, blue)
            box(156, 35, 7, 1, 0, muted)
            text("×", 178, 35, 12, muted)
        } else {
            for (i, c) in [0xff6559, 0xffbd48, 0x3cd06f].enumerated() {
                dot(44 + CGFloat(i)*9, 34, 3, Self.rgb(c))
            }
        }
        box(33, 44, 158, 0.6, 0, ink.opacity(0.13))
        if selected { box(46, 51, 94, 23, 4, blue.opacity(0.21)) }
        let visible = String(title.prefix(Int((Double(title.count) * amount).rounded())))
        text(visible, 51, 62, 16, ink, anchor: .leading)
        if visible.isEmpty { box(51, 53, 2, 18, 1, blue) }
        box(51, 80, 109, 4, 2, ink.opacity(0.13))
        box(51, 90, 76, 4, 2, ink.opacity(0.09))
    }

    func photoWindow(_ x: CGFloat, _ y: CGFloat, scale: CGFloat = 1, opacity: Double = 1) {
        layer(x, y, scale: scale, opacity: opacity) { a in
            a.panel(0, 0, 156, 108, 9)
            for (i, c) in [0xff6559, 0xffbd48, 0x3cd06f].enumerated() {
                a.dot(10 + CGFloat(i)*9, 10, 3, Self.rgb(c))
            }
            a.text("山间日落", 81, 10, 11, ink)
            a.layer(6, 20, scale: 144 / 224, clip: rect(0, 0, 224, 128, 6)) { $0.landscape(cool: false) }
        }
    }

    func download(_ progress: Double, _ done: Double) {
        panel(20, 40, 184, 59, 10)
        layer(30, 52, scale: 0.25, clip: rect(0, 0, 224, 136, 17)) { $0.landscape(cool: false) }
        text("日落.jpg", 97, 60, 13, ink, anchor: .leading)
        box(97, 76, 89, 5, 2.5, ink.opacity(0.11))
        box(97, 76, 89 * progress, 5, 2.5, blue)
        check(181, 57, scale: 0.8*done)
    }

    func workflow(_ t: Double, _ done: Double) {
        // The same photo, in two file formats. Simulated sizes are never read from disk.
        for (x, angle, label, size, level) in [(140.0, -6.0, "日落.png", "8.2 MB", 0.0),
                                               (419.0, 5.0, "日落.jpg", "1.3 MB", done)] {
            layer(x, 110 - level * 4, scale: 1 + level * 0.035, angle: angle) { a in
                a.panel(-96, -78, 192, 156, 14)
                a.layer(-87, -69, scale: 174 / 224, clip: rect(0, 0, 224, 136, 8)) { $0.landscape(cool: false) }
                a.text(label, -81, 56, 13, ink, anchor: .leading)
                a.text(size, 82, 56, 14, level > 0.5 ? green : muted, anchor: .trailing)
            }
        }
        let flash = sin(.pi * t)
        stroke([.init(x: 234, y: 106), .init(x: 324, y: 106)], blue.opacity(0.3), 2)
        arrow(279, 106, flash)
        text("压缩", 279, 140, 13, muted)
        layer(140 + 279*t, 96 - 42*flash, scale: 0.48 - 0.26*t,
              angle: -6 + 11*t, opacity: flash) { a in
            a.panel(-119, -75, 238, 150, 15)
            a.layer(-112, -68, clip: rect(0, 0, 224, 136, 10)) { $0.landscape(cool: false) }
        }
        check(503, 44, scale: done * 1.4)
        caption("原图", "压缩后", active: done)
    }

    func microphone(_ p: Double) {
        for x: CGFloat in [28, 307] {
            computer(x: x, notebook: x == 28) { a in
                a.desktop(cool: x == 307)
                if x == 28 {
                    a.dot(112, 65, 35, .white.opacity(0.92))
                    a.gradient(rect(104, 43, 16, 29, 8), [0x7266e7, 0x4137a3])
                    let arc = Path { path in
                        path.move(to: .init(x: 98, y: 60))
                        path.addCurve(to: .init(x: 126, y: 60), control1: .init(x: 98, y: 83), control2: .init(x: 126, y: 83))
                    }
                    a.context.stroke(arc, with: .color(Self.rgb(0x4137a3)), lineWidth: 3)
                    a.box(111, 77, 2.5, 9, 1, Self.rgb(0x4137a3))
                    a.box(104, 84, 16, 2.5, 1, Self.rgb(0x4137a3))
                } else {
                    a.panel(23, 37, 178, 63, 12)
                    a.dot(44, 54, 4, green)
                    a.text("音频输入", 54, 54, 12, ink, anchor: .leading)
                    for i in 0..<22 {
                        let phase = Double(i)*0.68 - p*Double.pi*8
                        let height = 5 + 19 * abs(sin(phase) * cos(phase/2))
                        a.box(40+CGFloat(i)*6.7, 78-height/2, 4, height, 2, i < 16 ? green : blue)
                    }
                }
            }
        }
        for i in 0..<9 {
            let height = 6 + 19 * abs(sin(Double(i)*0.65 - p*Double.pi*8))
            box(258+CGFloat(i)*5, 100-height/2, 3, height, 1.5, blue)
        }
        caption("另一台 Mac", "本机输入", active: 0.5)
    }

    /// A binds the shortcut once. B receives the profile, then a side click opens Find.
    func mouse(_ p: Double) {
        let reset = 1 - ease(p, 0.91, 1)
        let bound = ease(p, 0.07, 0.18) * reset
        let travel = ease(p, 0.24, 0.54)
        let arrived = ease(p, 0.49, 0.58) * reset
        let press = ease(p, 0.58, 0.65) - ease(p, 0.67, 0.78)
        let find = ease(p, 0.64, 0.72) * reset

        computer(x: 28, notebook: true) { a in
            a.desktop(cool: false)
            a.panel(21, 21, 182, 89, 11)
            a.layer(64, 66, scale: 0.38, angle: 13) { $0.sideButtonMouse(bound) }
            a.text("鼠标侧键", 142, 44, 14, ink)
            a.layer(opacity: 1 - bound) { b in
                b.box(100, 59, 84, 31, 7, ink.opacity(0.07))
                b.text("录制快捷键", 142, 74, 12, muted)
            }
            a.layer(142, 74, opacity: bound) { $0.findKeys() }
        }

        computer(x: 307, notebook: false) { a in
            a.desktop(cool: true)
            a.panel(20, 20, 184, 88, 10)
            for (i, c) in [0xff6559, 0xffbd48, 0x3cd06f].enumerated() {
                a.dot(32 + CGFloat(i)*9, 31, 3, Self.rgb(c))
            }
            a.box(20, 41, 184, 0.6, 0, ink.opacity(0.12))
            for (i, width) in [138.0, 104, 122, 83].enumerated() {
                a.box(37, 51 + CGFloat(i)*13, width, 5, 2.5, ink.opacity(0.12))
            }
            a.layer(0, -6 * (1-find), opacity: find) { b in
                b.box(30, 46, 160, 29, 7, paper)
                b.context.stroke(rect(30, 46, 160, 29, 7), with: .color(blue), lineWidth: 2)
                b.context.stroke(Path(ellipseIn: CGRect(x: 40, y: 54, width: 10, height: 10)),
                                 with: .color(muted), lineWidth: 1.6)
                b.stroke([.init(x: 49, y: 63), .init(x: 53, y: 67)], muted, 1.8)
                b.box(60, 52, 1.5, 17, 0, blue)
                b.text("查找", 68, 60, 14, muted, anchor: .leading)
                b.check(173, 60, scale: 0.78)
            }
        }

        let flight = sin(.pi * travel)
        arrow(280, 105, flight)
        // The shortcut lands on B without showing a second editor.
        layer(170 + 248*travel, 122 - 59*flight, scale: 1 + 0.15*flight,
              opacity: ease(p, 0.24, 0.29) * reset) { a in
            a.panel(-36, -20, 72, 40, 10)
            a.findKeys()
        }
        layer(509, 157, scale: 0.49 - 0.04*press, angle: 14) { a in
            a.sideButtonMouse(press)
        }
        caption("电脑 A · 绑定侧键", "电脑 B · 按侧键查找", active: arrived)
    }

    func findKeys() {
        for (x, key) in [(-16.0, "⌘"), (16.0, "F")] {
            box(x-14, -14, 28, 29, 6, blue.opacity(0.35))
            box(x-14, -14, 28, 27, 6, Self.rgb(dark ? 0x204774 : 0xe1efff))
            text(key, x, -1, 17, blue)
        }
    }

    func sideButtonMouse(_ pulse: Double) {
        layer(scale: 1 - 0.035 * pulse) { a in
            let shell = rect(-55, -88, 110, 176, 53)
            a.shadow(shell, blur: 12, y: 9, strength: 0.3)
            a.gradient(shell, [0x505764, 0x232831, 0x15181e, 0x313741], horizontal: true)
            a.gradient(rect(-47, -87, 98, 172, 48), [0x8c929b, 0x383d46, 0x545965], horizontal: true)
            let seam = Path { path in
                path.move(to: CGPoint(x: -47, y: -14))
                path.addQuadCurve(to: CGPoint(x: 51, y: -14), control: CGPoint(x: 2, y: 0))
            }
            a.context.stroke(seam, with: .color(.black.opacity(0.42)), lineWidth: 1.5)
            a.box(0, -87, 2, 80, 1, .black.opacity(0.6))
            a.box(-4, 2, 10, 19, 5, .black.opacity(0.5))
            a.box(-3, 3, 8, 16, 4, Self.rgb(0x535866))
            a.box(-8, -66, 18, 40, 9, .black.opacity(0.74))
            a.gradient(rect(-5, -63, 12, 34, 6), [0x69727f, 0xe2e5ea, 0x484e57], horizontal: true)
            for i in 0..<8 { a.box(-4, -59 + CGFloat(i)*3.6, 10, 1, 0, .black.opacity(0.6)) }
            a.box(-56, -30, 7, 26, 3, Self.rgb(0x61c5ff))
            a.box(-56, 1, 7, 25, 3, Self.rgb(0x161b24))
            let radius = 16 + pulse * 15
            a.dot(-54, -17, radius, blue.opacity(0.18 + pulse * 0.18))
            let ring = Path(ellipseIn: CGRect(x: -54-radius, y: -17-radius, width: 2*radius, height: 2*radius))
            a.context.stroke(ring, with: .color(blue.opacity(pulse)), lineWidth: 3)
            a.dot(-54, -17, 8 + 3*pulse, .white)
            a.dot(-54, -17, 5 + 2*pulse, blue)
        }
    }
}
