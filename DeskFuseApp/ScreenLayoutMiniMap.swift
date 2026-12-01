import DeskFuseCore
import SwiftUI

struct ScreenLayoutMiniMap: View {
    let layout: ScreenLayout
    let selected: ScreenLayoutDisplayKey?
    var unavailable: Set<ScreenLayoutDisplayKey> = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            let map = LayoutMap(layout: layout, size: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(layout.displays, id: \.key) { display in
                    displayTile(display, map: map)
                }
                seamLines(map)
            }
        }
        .frame(minHeight: 190)
        .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
        }
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
    }

    private func displayTile(_ display: ScreenLayoutDisplay, map: LayoutMap) -> some View {
        let rect = map.rect(display.frame)
        let missing = unavailable.contains(display.key)
        let isSelected = selected == display.key
        let fill: Color = missing
            ? DFPalette.warning.opacity(DFOpacity.soft)
            : display.isLocal ? DFPalette.accent.opacity(DFOpacity.medium) : DFPalette.secondaryText(scheme).opacity(0.12)
        let stroke: Color = isSelected
            ? DFPalette.accent
            : missing ? DFPalette.warning : DFPalette.line(scheme)
        return RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
            .fill(fill)
            .frame(width: max(rect.width, 1), height: max(rect.height, 1))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    .strokeBorder(stroke, lineWidth: isSelected ? DFMetrics.selectionStroke : DFMetrics.hairline)
            }
            .overlay {
                if missing {
                    Text("未连接")
                        .font(DFType.tiny.weight(.medium))
                        .foregroundStyle(DFPalette.warning)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(display.name)
                    .font(DFType.tiny)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .foregroundStyle(display.isLocal ? DFPalette.accent : Color.primary)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous))
                    .padding(3)
            }
            .position(x: rect.midX, y: rect.midY)
            .accessibilityLabel("\(display.name)\(missing ? "，未连接" : "")")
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
        .stroke(DFPalette.success, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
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
        let padding: CGFloat = 16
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
