import DeskFuseCore
import SwiftUI

struct ScreenLayoutEditorView: View {
    @ObservedObject var model: ScreenLayoutEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if let layout = model.layout {
                HStack(alignment: .top, spacing: 12) {
                    displayList(layout)
                    Divider()
                    editor(layout)
                }
            } else {
                Text("还没有布局。父级可以在连接后传入 compose 结果，或从磁盘载入已有布局。")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let error = model.error {
                Text(error)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if !model.status.isEmpty {
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Text(model.filePath)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(minWidth: 760, minHeight: 520, alignment: .topLeading)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("多显示器布局").font(.headline)
                Text("只保存几何与边段路由，不开启输入或捕获")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button("从磁盘载入") { Task { await model.load() } }
                .disabled(model.busy)
            Button("保存") { Task { await model.save() } }
                .disabled(model.layout == nil || model.busy)
        }
    }

    private func displayList(_ layout: ScreenLayout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("显示器").font(.caption).foregroundStyle(.secondary)
            List(selection: $model.selected) {
                ForEach(layout.displays, id: \.key) { display in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(display.name)
                        Text("\(model.deviceLabel(for: display)) · \(display.key.deviceFingerprint.prefix(8)) · \(display.key.displayID)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if model.unavailable.contains(display.key) {
                            Text("未连接").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    .tag(display.key)
                }
            }
            .frame(minWidth: 230, maxWidth: 260, maxHeight: .infinity)
        }
    }

    private func editor(_ layout: ScreenLayout) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let display = model.selectedDisplay {
                Text("\(display.name) · \(model.deviceLabel(for: display)) · \(display.key.deviceFingerprint.prefix(8))")
                    .font(.subheadline)
                if model.unavailable.contains(display.key) {
                    Text("这台设备当前未连接；布局位置仍会保存，其他设备的边段不会路由到这里。")
                        .font(.caption).foregroundStyle(.orange)
                }
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("X")
                        TextField("x", text: $model.x).frame(width: 130)
                        Text("Y")
                        TextField("y", text: $model.y).frame(width: 130)
                    }
                    GridRow {
                        Text("宽")
                        TextField("width", text: $model.width).frame(width: 130)
                        Text("高")
                        TextField("height", text: $model.height).frame(width: 130)
                    }
                }
                HStack {
                    Button("应用坐标") { model.applyEdits() }
                        .disabled(!model.canEdit)
                    Button("还原输入") { model.revertFields() }
                        .disabled(!model.canEdit)
                }
                Text("与 \(model.neighborCount) 台显示器共边。只有共享边段能跨屏，角接触不算。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !model.selectedSeams.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.selectedSeams.prefix(8)), id: \.self) { seam in
                            Text("\(seam.sourceEdge.rawValue) → \(seam.target.displayID) · 共享 \(format(seam.overlap.length))")
                                .font(.caption2)
                                .monospaced()
                        }
                    }
                }
                ScreenLayoutMiniMap(layout: layout, selected: model.selected, unavailable: model.unavailable)
            } else {
                Text("在左侧选择一台显示器，编辑它的布局坐标。")
                    .foregroundStyle(.secondary)
                ScreenLayoutMiniMap(layout: layout, selected: model.selected, unavailable: model.unavailable)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func format(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
