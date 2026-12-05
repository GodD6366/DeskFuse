import CoreGraphics
import Foundation

/// 远程屏幕在画布上的摆放（纯计算，便于回归单测）。
struct RemoteDisplayStageItem: Equatable, Sendable {
    let id: String
    /// 所属设备分组标识；不同设备拥有独立桌面坐标系，摆放时按组隔离防止重叠。
    let groupID: String
    /// 逻辑尺寸与在对方桌面上的原点（点，原点在左上）。
    let width: Double
    let height: Double
    let originX: Double
    let originY: Double

    init(
        id: String,
        groupID: String = "",
        width: Double,
        height: Double,
        originX: Double,
        originY: Double
    ) {
        self.id = id
        self.groupID = groupID
        self.width = width
        self.height = height
        self.originX = originX
        self.originY = originY
    }
}

struct RemoteDisplayStageFrame: Equatable, Sendable, Identifiable {
    let id: String
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat

    var maxX: CGFloat { x + width }
    var maxY: CGFloat { y + height }
}

enum RemoteDisplayStagePlanner {
    /// 屏幕之间的视觉间隙。
    static let gap: CGFloat = 12
    /// 画布四周留给选中光圈与投影的余量。
    static let margin: CGFloat = 10
    /// 每台屏幕下方留给名称与规格文字的高度。
    static let captionHeight: CGFloat = 44
    /// 单台屏幕的最大高度。
    static let maxScreenHeight: CGFloat = 293

    private struct NormalizedItem {
        let originalIndex: Int
        let id: String
        let width: Double
        let height: Double
        let x: Double
        let y: Double

        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// 按对方桌面上的真实排布等比缩放，整体不超过画布；
    /// 同时隔离不同设备分组、自动拆开重叠/镜像坐标，并为上下堆叠的屏幕留出底部文字净空。
    static func frames(for items: [RemoteDisplayStageItem], in size: CGSize) -> [RemoteDisplayStageFrame] {
        guard !items.isEmpty else { return [] }

        let placed = resolveGroupedLayout(for: items)
        let minX = placed.map(\.x).min() ?? 0
        let minY = placed.map(\.y).min() ?? 0
        let boundsWidth = max(1, (placed.map { $0.x + $0.width }.max() ?? 0) - minX)
        let boundsHeight = max(1, (placed.map { $0.y + $0.height }.max() ?? 0) - minY)

        // 计算竖向堆叠层级：只要某屏幕正上方存在水平重叠的屏幕，就为上方屏幕的底部文字留出净空。
        let rowRanks = computeVerticalRowRanks(for: placed)
        let maxRowRank = rowRanks.max() ?? 0
        let stackedClearance = captionHeight

        let availableWidth = max(120, size.width - margin * 2)
        let totalAvailableHeight = max(90, size.height - captionHeight - margin * 2)
        let effectiveAvailableHeight = max(48, totalAvailableHeight - CGFloat(maxRowRank) * stackedClearance)
        let tallest = max(1, placed.map(\.height).max() ?? 1)
        let scale = max(
            0.001,
            min(
                (availableWidth - gap) / boundsWidth,
                (effectiveAvailableHeight - gap) / boundsHeight,
                (maxScreenHeight - gap) / tallest
            )
        )

        var output = Array<RemoteDisplayStageFrame?>(repeating: nil, count: items.count)
        for (idx, item) in placed.enumerated() {
            // 四周各缩进半个间隙；长边方向按比例多缩一点，缩进后仍是原来的宽高比。
            let wide = max(1, item.width / item.height)
            let tall = max(1, item.height / item.width)
            let verticalExtra = CGFloat(rowRanks[idx]) * stackedClearance
            output[item.originalIndex] = RemoteDisplayStageFrame(
                id: item.id,
                x: CGFloat((item.x - minX) * scale) + gap / 2 * wide,
                y: CGFloat((item.y - minY) * scale) + verticalExtra + gap / 2 * tall,
                width: max(1, CGFloat(item.width * scale) - gap * wide),
                height: max(1, CGFloat(item.height * scale) - gap * tall)
            )
        }
        return output.compactMap { $0 }
    }

    private static func resolveGroupedLayout(for items: [RemoteDisplayStageItem]) -> [NormalizedItem] {
        var groupOrder: [String] = []
        var byGroup: [String: [(index: Int, item: RemoteDisplayStageItem)]] = [:]
        for (index, item) in items.enumerated() {
            if byGroup[item.groupID] == nil {
                groupOrder.append(item.groupID)
            }
            byGroup[item.groupID, default: []].append((index, item))
        }

        // 先在每台设备内部保留真实相对坐标，并拆开镜像/重叠屏幕。
        var groupLayouts: [[NormalizedItem]] = []
        var groupBounds: [(width: Double, height: Double)] = []
        for groupID in groupOrder {
            let members = byGroup[groupID] ?? []
            var resolved: [NormalizedItem] = []
            for entry in members {
                let w = max(1, entry.item.width)
                let h = max(1, entry.item.height)
                var x = entry.item.originX
                var y = entry.item.originY
                let candidate = CGRect(x: x, y: y, width: w, height: h)
                if overlapsSignificantly(candidate, with: resolved.map(\.rect)) {
                    let rightEdge = resolved.map { $0.x + $0.width }.max() ?? 0
                    let topEdge = resolved.map(\.y).min() ?? 0
                    x = rightEdge
                    y = topEdge
                }
                resolved.append(NormalizedItem(
                    originalIndex: entry.index,
                    id: entry.item.id,
                    width: w,
                    height: h,
                    x: x,
                    y: y
                ))
            }
            let minX = resolved.map(\.x).min() ?? 0
            let minY = resolved.map(\.y).min() ?? 0
            let normalized = resolved.map {
                NormalizedItem(
                    originalIndex: $0.originalIndex,
                    id: $0.id,
                    width: $0.width,
                    height: $0.height,
                    x: $0.x - minX,
                    y: $0.y - minY
                )
            }
            let gw = max(1, normalized.map { $0.x + $0.width }.max() ?? 1)
            let gh = max(1, normalized.map { $0.y + $0.height }.max() ?? 1)
            groupLayouts.append(normalized)
            groupBounds.append((gw, gh))
        }

        guard groupLayouts.count > 1 else {
            return groupLayouts.first ?? []
        }

        // 多台设备并排展示时，各设备按组横向排开并垂直居中对齐。
        let maxHeight = groupBounds.map(\.height).max() ?? 1
        let maxGroupWidth = groupBounds.map(\.width).max() ?? 1
        let interGroupGap = max(220, maxGroupWidth * 0.14)
        var cursorX: Double = 0
        var all: [NormalizedItem] = []
        for (groupIdx, layout) in groupLayouts.enumerated() {
            let bounds = groupBounds[groupIdx]
            let offsetY = (maxHeight - bounds.height) / 2
            for item in layout {
                all.append(NormalizedItem(
                    originalIndex: item.originalIndex,
                    id: item.id,
                    width: item.width,
                    height: item.height,
                    x: item.x + cursorX,
                    y: item.y + offsetY
                ))
            }
            cursorX += bounds.width + interGroupGap
        }
        return all
    }

    private static func overlapsSignificantly(_ candidate: CGRect, with placed: [CGRect]) -> Bool {
        let candidateArea = max(1, candidate.width * candidate.height)
        for existing in placed {
            let intersection = candidate.intersection(existing)
            guard !intersection.isNull, intersection.width > 0.5, intersection.height > 0.5 else { continue }
            let overlapArea = intersection.width * intersection.height
            let minArea = min(candidateArea, max(1, existing.width * existing.height))
            if overlapArea / minArea > 0.02 {
                return true
            }
        }
        return false
    }

    private static func computeVerticalRowRanks(for items: [NormalizedItem]) -> [Int] {
        let sortedIndices = items.indices.sorted { lhs, rhs in
            if items[lhs].y != items[rhs].y { return items[lhs].y < items[rhs].y }
            return items[lhs].x < items[rhs].x
        }
        var ranks = Array(repeating: 0, count: items.count)
        for idx in sortedIndices {
            let current = items[idx]
            var rank = 0
            for otherIdx in sortedIndices where otherIdx != idx {
                let above = items[otherIdx]
                guard above.y + above.height <= current.y + 1.0 else { continue }
                let horizontalOverlap = min(above.x + above.width, current.x + current.width) - max(above.x, current.x)
                if horizontalOverlap > 1.0 {
                    rank = max(rank, ranks[otherIdx] + 1)
                }
            }
            ranks[idx] = rank
        }
        return ranks
    }
}
