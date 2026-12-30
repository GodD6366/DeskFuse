import SwiftUI

/// A miniature desktop, drawn in points. Only simulated data goes into these scenes.
struct DFDemoIllustration {
    var context: GraphicsContext
    let dark: Bool
    var ink: Color { dark ? .white : Self.rgb(0x172333) }
    var paper: Color { Self.rgb(dark ? 0x292d37 : 0xffffff) }
    var muted: Color { ink.opacity(0.68) }
    var blue: Color { Self.rgb(dark ? 0x69bcff : 0x1265da) }
    var green: Color { Self.rgb(0x149f78) }

    static func rgb(_ value: Int) -> Color {
        Color(red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255,
              blue: Double(value & 255) / 255)
    }

    func layer(_ x: CGFloat = 0, _ y: CGFloat = 0, scale: CGFloat = 1, angle: Double = 0,
               opacity: Double = 1, clip: Path? = nil, draw: (Self) -> Void) {
        guard opacity > 0, scale > 0 else { return }
        var copy = self
        copy.context.translateBy(x: x, y: y)
        copy.context.rotate(by: .degrees(angle))
        copy.context.scaleBy(x: scale, y: scale)
        copy.context.opacity *= min(1, opacity)
        if let clip { copy.context.clip(to: clip) }
        draw(copy)
    }

    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r)
    }

    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: Color) {
        context.fill(rect(x, y, w, h, r), with: .color(color))
    }

    func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
        context.fill(Path(ellipseIn: CGRect(x: x-r, y: y-r, width: 2*r, height: 2*r)), with: .color(color))
    }

    func gradient(_ shape: Path, _ colors: [Int], horizontal: Bool = false) {
        let b = shape.boundingRect
        let end = horizontal ? CGPoint(x: b.maxX, y: b.minY) : CGPoint(x: b.minX, y: b.maxY)
        context.fill(shape, with: .linearGradient(Gradient(colors: colors.map(Self.rgb)), startPoint: b.origin, endPoint: end))
    }

    func shadow(_ shape: Path, blur: CGFloat = 10, y: CGFloat = 5, strength: Double = 0.18) {
        var c = context
        c.addFilter(.shadow(color: .black.opacity(strength * (dark ? 1.7 : 1)), radius: blur,
                            y: y, options: .shadowOnly))
        c.fill(shape, with: .color(.black))
    }

    func panel(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat) {
        let shape = rect(x, y, w, h, radius)
        shadow(shape, blur: 7, y: 4)
        context.fill(shape, with: .color(paper))
        context.stroke(shape, with: .color(dark ? .white.opacity(0.22) : .black.opacity(0.08)), lineWidth: 0.75)
    }

    func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
              _ color: Color, weight: Font.Weight = .semibold, anchor: UnitPoint = .center) {
        let label = Text(string).font(.system(size: size, weight: weight, design: .rounded)).foregroundStyle(color)
        context.draw(label, at: CGPoint(x: x, y: y), anchor: anchor)
    }

    func stroke(_ points: [CGPoint], _ color: Color, _ width: CGFloat) {
        let path = Path { $0.addLines(points) }
        context.stroke(path, with: .color(color), style: .init(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    func check(_ x: CGFloat, _ y: CGFloat, scale: CGFloat = 1) {
        layer(x, y, scale: scale) { a in
            a.dot(0, 0, 11, .white)
            a.dot(0, 0, 9.5, green)
            a.stroke([.init(x: -4, y: 0), .init(x: -1, y: 3), .init(x: 4, y: -3)], .white, 2)
        }
    }

    func pointer(_ x: CGFloat, _ y: CGFloat, pressed: Double = 0) {
        layer(x, y, scale: 1 - pressed * 0.14, angle: -14) { a in
            let p = Path { path in
                path.addLines([.zero, .init(x: 0, y: 21), .init(x: 5, y: 16), .init(x: 9, y: 24),
                               .init(x: 13, y: 22), .init(x: 9, y: 14), .init(x: 16, y: 14)])
                path.closeSubpath()
            }
            a.shadow(p, blur: 2, y: 2, strength: 0.36)
            a.context.stroke(p, with: .color(.white), style: .init(lineWidth: 3.5, lineJoin: .round))
            a.context.fill(p, with: .color(Self.rgb(0x17202e)))
        }
    }

    /// Layered ridgelines, snow and a lake. The same photograph appears on both sides of a transfer.
    func landscape(cool: Bool) {
        gradient(rect(0, 0, 224, 136, 0), cool ? [0x153d99, 0x56bde6, 0xe2f8e7] : [0x7755bc, 0xfca38c, 0xffda98])
        let sun: CGFloat = cool ? 157 : 64
        dot(sun, 51, 27, .white.opacity(0.09))
        dot(sun, 51, 19, .white.opacity(0.15))
        dot(sun, 51, 14, Self.rgb(cool ? 0xeeffff : 0xffefbd))
        let ridges: [[CGFloat]] = [
            [63, 66, 55, 62, 69, 67, 59, 48, 58, 65, 60, 47, 52, 63, 59],
            [43, 52, 57, 72, 75, 69, 74, 82, 74, 63, 60, 44, 34, 51, 56],
            [61, 70, 76, 90, 86, 91, 97, 99, 91, 88, 74, 79, 67, 69, 54],
        ]
        let colors = cool ? [0x7ccdd7, 0x387fa8, 0x145c78] : [0xffb382, 0xcd6884, 0x6d4688]
        for (i, heights) in ridges.enumerated() {
            let hill = Path { path in
                path.move(to: .init(x: 0, y: 136))
                for (j, elevation) in heights.enumerated() {
                    path.addLine(to: .init(x: CGFloat(j) * 16, y: elevation))
                }
                path.addLine(to: .init(x: 224, y: 136))
                path.closeSubpath()
            }
            gradient(hill, [colors[i], colors[max(0, i-1)]])
            if i == 1 {
                let peak = Path { path in
                    path.addLines([.init(x: 171, y: 49), .init(x: 192, y: 34), .init(x: 208, y: 51),
                                   .init(x: 193, y: 42), .init(x: 188, y: 50), .init(x: 185, y: 44)])
                }
                context.fill(peak, with: .color(.white.opacity(0.72)))
            }
        }
        gradient(rect(0, 98, 224, 38, 0), cool ? [0x5ecbcf, 0x156693] : [0xffaf87, 0x965eac])
        for i in 0..<8 {
            box(sun + CGFloat((i * 13) % 21) - 16, 100 + CGFloat(i * 3), CGFloat(25 - i*2), 1, 0.5, .white.opacity(0.48))
        }
        for side in [false, true] {
            let coast = Path { path in
                path.move(to: .init(x: side ? 224 : 0, y: side ? 84 : 72))
                path.addQuadCurve(to: .init(x: side ? 106 : 90, y: 136),
                                  control: .init(x: side ? 140 : 48, y: side ? 102 : 101))
                path.addLine(to: .init(x: side ? 224 : 0, y: 136))
                path.closeSubpath()
            }
            gradient(coast, cool ? [0x105266, 0x0c263f] : [0x58396b, 0x232955])
        }
    }

    func desktop(cool: Bool, windows: Bool = false) {
        landscape(cool: cool)
        if !windows {
            box(0, 0, 224, 9, 0, .white.opacity(0.25))
            dot(9, 4.5, 2, .white)
            for x in [16, 34, 52] { box(CGFloat(x), 3.5, 12, 2, 1, .white.opacity(0.8)) }
            box(193, 3, 9, 3, 1, .white)
            box(206, 3, 11, 3, 1, .white)
        }
        if windows { box(0, 121, 224, 15, 0, .white.opacity(0.8)) }
        else { box(63, 118, 98, 16, 5, .white.opacity(0.5)) }
        let icons = [0x338afa, 0xffffff, 0xff6645, 0x49ca85, 0xffcc42, 0x7b67f6, 0x338afa]
        for (index, color) in icons.enumerated() {
            let x = CGFloat(68 + index * 13)
            let y: CGFloat = windows ? 124 : 121
            if windows && index == 0 {
                for i in 0..<4 { box(x + CGFloat(i%2)*5, y + CGFloat(i/2)*5, 4, 4, 0, Self.rgb(color)) }
            } else {
                box(x, y, 10, 10, 2.6, Self.rgb(color))
                dot(x+5, y+5, 2.6, index == 1 ? .pink : .white.opacity(0.8))
            }
        }
    }

    /// Screen content is always in local 224 × 136 coordinates.
    func computer(x: CGFloat, notebook: Bool, active: Double = 0, content: (Self) -> Void) {
        let y: CGFloat = notebook ? 48 : 22
        layer(x, y) { a in
            let frame = rect(-5, -5, 234, 146, 10)
            let metal = [0x8c95a0, 0xe9edf3, 0xb2bbc6, 0xe9eef5, 0x89929e]
            if notebook {
                a.shadow(rect(-17, 142, 258, 7, 4), blur: 6, y: 4, strength: 0.32)
                a.gradient(rect(-18, 141, 260, 8, 4), [0xe8edf5, 0xafb8c2, 0x747d87])
                a.box(92, 141, 40, 3.5, 2, Self.rgb(0x8b949f))
            } else {
                a.gradient(rect(94, 137, 36, 36, 2), [0x717884, 0xb0b9c6, 0xe6ebef, 0x9da7b3])
                let base = rect(72, 171, 80, 5, 2.5)
                a.shadow(base, blur: 4, y: 3, strength: 0.3)
                a.gradient(base, metal, horizontal: true)
            }
            a.shadow(frame, blur: 12, y: 7)
            a.gradient(frame, [0x525862, 0x10141d])
            a.context.stroke(frame, with: .color(Self.rgb(0x828996)), lineWidth: 1)
            if active > 0 {
                let glow = rect(-7.5, -7.5, 239, 151, 12)
                a.context.stroke(glow, with: .color(blue.opacity(active)), lineWidth: 2.5)
            }
            a.layer(clip: rect(0, 0, 224, 136, 6), draw: content)
            if notebook { a.box(96, -1, 32, 6, 3, Self.rgb(0x333944)) }
        }
    }
}
