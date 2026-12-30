import AppKit
import DeskFuseCore
import UniformTypeIdentifiers
import SwiftUI

/// Only whole-millisecond measurements are exchanged, never logs or endpoint details.
@MainActor
final class LinkTrend: ObservableObject {
    struct Sample {
        let time: UInt64
        let value: Int
    }
    private weak var node: NativeMainNode?
    @Published var sharing = false { didSet { node?.shareRTT = sharing } }
    @Published private(set) var local: [Sample] = []
    @Published private(set) var remote: [Sample] = []
    @Published private(set) var mark: (date: Date, local: Int?, remote: Int?)?

    func markNow() {
        mark = (Date(), local.last?.value, remote.last?.value)
    }

    private static func summary(_ samples: [Sample], since: UInt64) -> String {
        let values = samples.filter { $0.time >= since }.map(\.value)
        guard let last = values.last else { return "暂无样本" }
        let sorted = values.sorted()
        func p(_ percentile: Int) -> Int { sorted[(sorted.count * percentile - 1) / 100] }
        return "\(last) ms · P50 \(p(50)) · P90 \(p(90)) · P99 \(p(99)) · \(values.count) 次"
    }

    static func report(_ sessions: [DevicesPeerSession], minutes: Int) -> String {
        let now = NativePairingClock.milliseconds
        let window = UInt64(minutes * 60_000)
        let since = now - min(now, window)
        var lines = ["DeskFuse · 连接延迟 · 最近 \(minutes) 分钟", Date().ISO8601Format(),
                     "按设备页顺序匿名编号，统计当前连接内的往返时间。对方数据需对方开启共享。"]
        for (i, peer) in sessions.enumerated() {
            let history = peer.linkTrend
            lines.append("\n设备 \(i + 1) · " + (peer.mainActive ? "在线" : "离线"))
            lines.append("本机 " + summary(history.local, since: since))
            lines.append("对方 " + summary(history.remote, since: since))
            if let mark = history.mark, -mark.date.timeIntervalSinceNow <= Double(minutes * 60) {
                let local = mark.local.map { "\($0) ms" } ?? "暂无样本"
                let remote = mark.remote.map { "\($0) ms" } ?? "暂无样本"
                lines.append("标记卡顿 \(mark.date.ISO8601Format()) · 本机 \(local) · 对方 \(remote)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func disconnect() {
        sharing = false
        node = nil
        local = []
        remote = []
        mark = nil
    }

    func bind(_ node: NativeMainNode) {
        disconnect()
        self.node = node
        node.onLocalRTT = { [weak self, weak node] value in
            guard let self, let node, self.node === node else { return }
            Self.record(value, in: &self.local)
        }
        node.onPeerRTT = { [weak self, weak node] value in
            guard let self, let node, self.node === node else { return }
            Self.record(value, in: &self.remote)
        }
    }

    private static func record(_ value: UInt16, in samples: inout [Sample]) {
        let now = NativePairingClock.milliseconds
        guard samples.last.map({ now >= $0.time + 500 }) ?? true else { return }
        samples.removeAll { now >= $0.time + 300_000 }
        samples.append(.init(time: now, value: Int(value)))
    }
}

struct LinkTrendView: View {
    @ObservedObject var history: LinkTrend
    let available: Bool
    let sessions: [DevicesPeerSession]
    @State private var exportResult = ""
    @State private var minutes = 1
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Label(history.sharing ? "延迟共享中" : "延迟详情", systemImage: "waveform.path.ecg")
        }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                HStack {
                    Text("连接延迟").font(DFType.section)
                    Spacer()
                    DFSegmented(options: [(1, "1 分钟"), (5, "5 分钟")], selection: $minutes)
                        .frame(width: 144)
                        .accessibilityLabel("统计时段")
                }
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    let now = NativePairingClock.milliseconds
                    VStack(alignment: .leading, spacing: DFSpace.s) {
                        trace("本机", samples: history.local, now: now)
                        if !history.remote.isEmpty {
                            DFDivider()
                            trace("对方", samples: history.remote, now: now)
                        }
                    }
                }
                HStack {
                    Button("标记卡顿") { history.markNow() }
                    Button("导出全部设备摘要") { export() }
                }.buttonStyle(.df(.secondary, compact: true))
                if let mark = history.mark {
                    Text("最近标记 " + mark.date.formatted(date: .omitted, time: .standard)).font(DFType.caption)
                }
                if !exportResult.isEmpty { Text(exportResult).font(DFType.caption).dfSecondaryText() }
                DFDivider()
                DFToggleRow("共享本机延迟", detail: available
                    ? "仅向此设备发送往返毫秒数，断线后清空。"
                    : "连接支持延迟共享的设备后可用。", isOn: $history.sharing)
                    .disabled(!available)
            }
            .frame(width: DFMetrics.sideColumnWidth, alignment: .leading)
            .padding(DFMetrics.cardPadding)
        }
    }

    private func export() {
        let text = LinkTrend.report(sessions, minutes: minutes)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "DeskFuse-连接延迟.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            exportResult = "已保存匿名摘要"
        } catch { exportResult = "保存失败，请检查文件夹权限" }
    }

    @ViewBuilder
    private func trace(_ title: String, samples: [LinkTrend.Sample], now: UInt64) -> some View {
        let period = UInt64(minutes * 60_000)
        let points = samples.filter { now <= $0.time + period }
        if let latest = points.last {
            let sorted = points.map(\.value).sorted()
            let p50 = sorted[(sorted.count * 50 - 1) / 100]
            let p90 = sorted[(sorted.count * 90 - 1) / 100]
            let p99 = sorted[(sorted.count * 99 - 1) / 100]
            HStack(alignment: .firstTextBaseline, spacing: DFSpace.s) {
                Text(title).font(DFType.bodyMedium)
                Text("\(latest.value) ms").font(DFType.section).monospacedDigit()
                Spacer(minLength: DFSpace.s)
                Text("\(points.count) 次采样").font(DFType.caption).monospacedDigit().dfSecondaryText()
            }
            GeometryReader { geometry in
                let peak = CGFloat(max(1, sorted.last ?? 0))
                Path { path in
                    var previous: UInt64?
                    for point in points {
                        let x = 1 - CGFloat(now - min(now, point.time)) / CGFloat(period)
                        let y = 1 - CGFloat(point.value) / peak
                        let p = CGPoint(x: x * geometry.size.width, y: y * geometry.size.height)
                        if let previous, point.time < previous + 12_000 { path.addLine(to: p) }
                        else { path.move(to: p) }
                        previous = point.time
                    }
                }.stroke(DFPalette.accent, lineWidth: 1.5)
            }
            .frame(height: DFMetrics.cardRowHeight)
            .accessibilityHidden(true)
            Text("P50 \(p50) ms  ·  P90 \(p90) ms  ·  P99 \(p99) ms")
                .font(DFType.caption).monospacedDigit().dfSecondaryText()
        } else {
            Text("\(title) · 本时间段暂无样本").font(DFType.caption).dfSecondaryText()
        }
    }
}
