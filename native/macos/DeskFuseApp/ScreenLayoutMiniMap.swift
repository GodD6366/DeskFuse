import DeskFuseCore
import SwiftUI

struct ScreenLayoutMiniMap: View {
    let layout: ScreenLayout
    let selected: ScreenLayoutDisplayKey?
    var unavailable: Set<ScreenLayoutDisplayKey> = []

    var body: some View {
        GeometryReader { proxy in
            let map = LayoutMap(layout: layout, size: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(layout.displays, id: \.key) { display in
                    let rect = map.rect(display.frame)
                    let missing = unavailable.contains(display.key)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(missing
                            ? Color.orange.opacity(0.08)
                            : display.isLocal ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12))
                        .frame(width: max(rect.width, 1), height: max(rect.height, 1))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(
                                    selected == display.key
                                        ? Color.accentColor
                                        : missing ? Color.orange : Color.secondary.opacity(0.5),
                                    lineWidth: selected == display.key ? 2 : 1
                                )
                                .overlay(
                                    missing
                                        ? Text("未连接").font(.caption2).foregroundStyle(.orange)
                                        : nil
                                )
                        )
                        .overlay(
                            Text(display.name)
                                .font(.caption2)
                                .lineLimit(1)
                                .padding(2)
                        )
                        .position(x: rect.midX, y: rect.midY)
                }
                seamLines(map)
            }
        }
        .frame(minHeight: 180)
        .background(Color.secondary.opacity(0.06))
        .overlay(Rectangle().stroke(Color.secondary.opacity(0.25)))
        .clipped()
    }

    private func seamLines(_ map: LayoutMap) -> some View {
        Path { path in
            for seam in layout.allSeams() where seam.source < seam.target {
                guard let source = layout.display(seam.source) else { continue }
                if seam.sourceEdge.isVertical {
                    let x = seam.sourceEdge == .left ? source.frame.minX : source.frame.maxX
                    path.move(to: map.point(x: x, y: seam.overlap.lower))
                    path.addLine(to: map.point(x: x, y: seam.overlap.upper))
                } else {
                    let y = seam.sourceEdge == .above ? source.frame.minY : source.frame.maxY
                    path.move(to: map.point(x: seam.overlap.lower, y: y))
                    path.addLine(to: map.point(x: seam.overlap.upper, y: y))
                }
            }
        }
        .stroke(Color.green.opacity(0.9), lineWidth: 2)
        .allowsHitTesting(false)
    }
}

private struct LayoutMap {
    let scale: CGFloat
    let originX: CGFloat
    let originY: CGFloat

    init(layout: ScreenLayout, size: CGSize) {
        let frames = layout.displays.map(\.frame)
        let minX = frames.map(\.minX).min() ?? 0
        let minY = frames.map(\.minY).min() ?? 0
        let maxX = frames.map(\.maxX).max() ?? 1
        let maxY = frames.map(\.maxY).max() ?? 1
        let width = max(maxX - minX, 1)
        let height = max(maxY - minY, 1)
        let padding: CGFloat = 14
        let availableWidth = max(size.width - padding * 2, 1)
        let availableHeight = max(size.height - padding * 2, 1)
        scale = min(availableWidth / CGFloat(width), availableHeight / CGFloat(height))
        originX = padding + (availableWidth - CGFloat(width) * scale) / 2 - CGFloat(minX) * scale
        originY = padding + (availableHeight - CGFloat(height) * scale) / 2 - CGFloat(minY) * scale
    }

    func point(x: Double, y: Double) -> CGPoint {
        CGPoint(x: originX + CGFloat(x) * scale, y: originY + CGFloat(y) * scale)
    }

    func rect(_ frame: ScreenLayoutRect) -> CGRect {
        CGRect(
            x: originX + CGFloat(frame.x) * scale,
            y: originY + CGFloat(frame.y) * scale,
            width: CGFloat(frame.width) * scale,
            height: CGFloat(frame.height) * scale
        )
    }
}
