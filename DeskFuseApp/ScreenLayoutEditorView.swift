import DeskFuseCore
import SwiftUI

struct ScreenLayoutEditorView: View {
    @ObservedObject var model: ScreenLayoutEditorModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            header
            DFDivider()
            if let layout = model.layout {
                HSplitView {
                    displayList(layout)
                        .frame(minWidth: 220, idealWidth: 250, maxWidth: 300)
                    editor(layout)
                        .frame(minWidth: 440)
                }
            } else {
                DFEmptyState(symbol: "rectangle.3.group",
                             title: "还没有布局",
                             message: "连接设备后会在这里生成摆放结果，也可以从磁盘载入已有布局。",
                             actionTitle: "从磁盘载入",
                             action: { Task { await model.load() } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            DFDivider()
            footer
        }
        .dfWorkspace()
        .frame(minWidth: 760, minHeight: 520)
    }

    private var header: some View {
        DFPageHeader(title: "多显示器布局",
                     subtitle: "只保存几何与边段路由，不开启输入或捕获。",
                     symbol: "rectangle.3.group") {
            HStack(spacing: DFSpace.s) {
                if model.busy { ProgressView().controlSize(.small) }
                Button("从磁盘载入") { Task { await model.load() } }
                    .buttonStyle(.dfSecondary)
                    .disabled(model.busy)
                Button("保存") { Task { await model.save() } }
                    .buttonStyle(.dfPrimary)
                    .disabled(model.layout == nil || model.busy)
            }
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .padding(.top, DFMetrics.pageInset)
        .padding(.bottom, DFSpace.l)
    }

    private func displayList(_ layout: ScreenLayout) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("显示器").font(DFType.bodyMedium)
                Spacer()
                Text(layout.displays.count.formatted())
                    .font(DFType.caption)
                    .monospacedDigit()
                    .dfSecondaryText()
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .frame(height: 44)
            DFDivider()
            ScrollView {
                LazyVStack(spacing: DFSpace.xxs) {
                    ForEach(layout.displays, id: \.key) { display in
                        displayRow(display)
                    }
                }
                .padding(DFSpace.s)
            }
            .scrollIndicators(.never)
        }
        .background(DFPalette.canvas(scheme).opacity(0.28))
    }

    private func displayRow(_ display: ScreenLayoutDisplay) -> some View {
        let isSelected = model.selected == display.key
        let missing = model.unavailable.contains(display.key)
        return Button {
            model.selected = display.key
        } label: {
            HStack(alignment: .top, spacing: DFSpace.m) {
                Image(systemName: display.isLocal ? "laptopcomputer" : "display")
                    .font(DFType.icon(.small, weight: .medium))
                    .foregroundStyle(isSelected ? DFPalette.accent : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DFSpace.xs) {
                        Text(display.name).font(DFType.bodyMedium).lineLimit(1)
                        if missing { DFBadge(text: "未连接", tone: .warning) }
                    }
                    Text("\(model.deviceLabel(for: display)) · \(display.key.deviceFingerprint.prefix(8)) · \(display.key.displayID)")
                        .font(DFType.tiny)
                        .dfSecondaryText()
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
            .background(selectionFill(isSelected), in: RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectionFill(_ selected: Bool) -> Color {
        selected ? DFPalette.surface(scheme) : .clear
    }

    private func editor(_ layout: ScreenLayout) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                detailsCard(layout)
                mapCard(layout)
            }
            .padding(DFMetrics.pageInset)
        }
        .scrollIndicators(.never)
    }

    @ViewBuilder private func detailsCard(_ layout: ScreenLayout) -> some View {
        if let display = model.selectedDisplay {
            DFSection("摆位坐标", symbol: "arrow.up.left.and.arrow.down.right") {
                VStack(alignment: .leading, spacing: DFSpace.m) {
                    HStack(spacing: DFSpace.s) {
                        Text(display.name).font(DFType.title)
                        if !display.isLocal {
                            Text(model.deviceLabel(for: display)).font(DFType.detail).dfSecondaryText()
                        }
                        Spacer()
                        if display.isLocal { DFBadge(text: "本机", tone: .accent) }
                    }
                    if model.unavailable.contains(display.key) {
                        DFNotice(tone: .warning,
                                 title: "这台设备当前未连接",
                                 message: "布局位置仍会保存，其他设备的边段不会路由到这里。")
                    }
                    HStack(spacing: DFSpace.s) {
                        coordinateField("X", text: $model.x)
                        coordinateField("Y", text: $model.y)
                        coordinateField("宽", text: $model.width)
                        coordinateField("高", text: $model.height)
                    }
                    HStack(spacing: DFSpace.s) {
                        Button("应用坐标") { model.applyEdits() }
                            .buttonStyle(.dfPrimary)
                            .disabled(!model.canEdit)
                        Button("还原输入") { model.revertFields() }
                            .buttonStyle(.dfSecondary)
                            .disabled(!model.canEdit)
                        Spacer()
                        Text("与 \(model.neighborCount) 台显示器共边")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Text("只有共享边段能跨屏，角接触不算。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            }

            if !model.selectedSeams.isEmpty {
                DFSection("共享边段", symbol: "link") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: DFSpace.s)],
                              alignment: .leading, spacing: DFSpace.s) {
                        ForEach(Array(model.selectedSeams.prefix(8)), id: \.self) { seam in
                            HStack(spacing: DFSpace.xs) {
                                Image(systemName: "arrow.left.and.right")
                                    .font(DFType.icon(.micro, weight: .semibold))
                                    .foregroundStyle(DFPalette.success)
                                Text("\(seam.sourceEdge.rawValue) → \(seam.target.displayID)")
                                    .font(DFType.mono)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Text(format(seam.overlap.length))
                                    .font(DFType.caption)
                                    .monospacedDigit()
                                    .dfSecondaryText()
                            }
                            .padding(.horizontal, DFSpace.s)
                            .frame(height: 28)
                            .dfControlSurface(radius: DFRadius.badge)
                        }
                    }
                }
            }
        } else {
            DFSection("摆位坐标", symbol: "arrow.up.left.and.arrow.down.right") {
                HStack(spacing: DFSpace.s) {
                    Image(systemName: "cursorarrow.click")
                        .font(DFType.icon(.regular, weight: .medium))
                        .foregroundStyle(DFPalette.accent)
                    Text("在左侧选择一台显示器，编辑它的布局坐标。")
                        .font(DFType.detail)
                        .dfSecondaryText()
                }
            }
        }
    }

    private func mapCard(_ layout: ScreenLayout) -> some View {
        DFSection("摆放预览", symbol: "rectangle.on.rectangle") {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                ScreenLayoutMiniMap(layout: layout, selected: model.selected, unavailable: model.unavailable)
                    .frame(height: 240)
                HStack(spacing: DFSpace.l) {
                    legend(color: DFPalette.accent.opacity(DFOpacity.medium), title: "本机")
                    legend(color: DFPalette.secondaryText(scheme).opacity(0.16), title: "对端")
                    legend(color: DFPalette.warning.opacity(DFOpacity.soft), title: "未连接")
                    legend(color: DFPalette.success, title: "可跨屏边段")
                    Spacer()
                }
            }
        }
    }

    private func legend(color: Color, title: String) -> some View {
        HStack(spacing: DFSpace.xs) {
            RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                .fill(color)
                .frame(width: 10, height: 10)
            Text(title).font(DFType.caption).dfSecondaryText()
        }
    }

    private func coordinateField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            Text(title).font(DFType.caption).dfSecondaryText()
            TextField(title, text: text)
                .textFieldStyle(.plain)
                .font(DFType.body)
                .padding(.horizontal, DFSpace.s)
                .frame(height: 28)
                .dfControlSurface(radius: DFRadius.badge)
        }
    }

    private var footer: some View {
        HStack(spacing: DFSpace.m) {
            Image(systemName: "doc.text")
                .font(DFType.icon(.micro))
                .dfSecondaryText()
            Text(model.filePath)
                .font(DFType.mono)
                .dfSecondaryText()
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: DFSpace.s)
            if let error = model.error {
                Text(error)
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.danger)
                    .textSelection(.enabled)
                    .lineLimit(1)
            } else if !model.status.isEmpty {
                Text(model.status)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, DFMetrics.pageInset)
        .frame(height: 38)
        .background(DFPalette.canvas(scheme).opacity(0.4))
    }

    private func format(_ value: Double) -> String {
        String(format: "%.1f pt", value)
    }
}
