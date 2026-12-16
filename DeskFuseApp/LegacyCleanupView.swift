import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class LegacyCleanupModel: ObservableObject {
    @Published private(set) var hasLegacyFolders = false
    @Published private(set) var sizes: [NativeLegacyCleanupItem: Result<Int64, NativeLegacyCleanupError>] = [:]
    @Published private(set) var blockages: [NativeLegacyCleanupItem: NativeLegacyCleanupError] = [:]
    @Published private(set) var loading = true
    @Published private(set) var removing: NativeLegacyCleanupItem?
    @Published private(set) var released: Int64?
    @Published private(set) var error: String?

    var context: (() -> NativeLegacyCleanup.Context)?
    private let service = NativeLegacyCleanup()

    func refreshPresence() {
        hasLegacyFolders = context != nil && service.hasLegacyFolders()
    }

    func refreshBlockage() async {
        guard removing == nil, let context else { return }
        blockages = await service.blockages(context: context())
    }

    func prepare() async {
        loading = true
        released = nil
        error = nil
        await refreshBlockage()
        await refreshSizes()
    }

    private func refreshSizes() async {
        loading = true
        sizes = context == nil ? [:] : await service.sizes()
        refreshPresence()
        loading = false
    }

    func remove(_ item: NativeLegacyCleanupItem) async {
        guard !loading, removing == nil, let context else { return }
        let state = context()
        removing = item
        released = nil
        error = nil
        do {
            released = try await service.remove(item, context: state)
            DFLog.info("legacy-cleanup", "removed item=\(item)")
        } catch {
            DFLog.warning("legacy-cleanup", "remove failed item=\(item) type=\(type(of: error))")
            self.error = error.localizedDescription
        }
        await refreshSizes()
        removing = nil
        await refreshBlockage()
    }
}

struct LegacyCleanupView: View {
    @ObservedObject var model: LegacyCleanupModel
    @Environment(\.dismiss) private var dismiss
    @State private var pending: NativeLegacyCleanupItem?

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text("释放空间").font(DFType.title)
            if model.loading && model.removing == nil {
                ProgressView("正在计算大小…").font(DFType.detail)
            } else if model.sizes.isEmpty {
                Text("没有可清理的旧版文件。").font(DFType.detail).dfSecondaryText()
            } else {
                let items = NativeLegacyCleanupItem.allCases.filter { model.sizes[$0] != nil }
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        if item != items.first { DFDivider() }
                        row(item)
                    }
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .dfCard()
            }
            if let message = model.error {
                DFNotice(tone: .warning, title: "清理未完成", message: message,
                         actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: message) })
            } else if let released = model.released {
                DFNotice(tone: .success, title: "已清理，约释放 \(byteCount(released))")
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.df(.secondary))
                    .disabled(model.removing != nil)
            }
        }
        .padding(DFMetrics.pageInset)
        .frame(width: 480)
        .dfWorkspace()
        .interactiveDismissDisabled(model.removing != nil)
        .task {
            await model.prepare()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await model.refreshBlockage() }
            }
        }
        .alert(pending == .data ? "删除全部旧版数据？" : "删除旧版导入备份？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { item in
            Button("永久删除", role: .destructive) { Task { await model.remove(item) } }
            Button("取消", role: .cancel) {}
        } message: { item in
            if item == .data {
                Text("删除后无法再用这些数据回到旧版。旧版的剪贴板历史和设置将永久删除，当前版本已导入的历史不受影响。")
            } else {
                Text("旧版导入时保存的备份将永久删除。这不会删除旧版当前使用的数据。")
            }
        }
    }

    private func row(_ item: NativeLegacyCleanupItem) -> some View {
        let title: String = switch item {
        case .logs: "旧版日志"
        case .backups: "旧版导入备份"
        case .data: "全部旧版数据"
        }
        let result = model.sizes[item]
        let sizeDetail: String? = switch result {
        case .success(let bytes): item == .data && model.sizes[.backups] != nil
            ? "\(byteCount(bytes))，含导入备份" : byteCount(bytes)
        case .failure(let error): error.localizedDescription
        case nil: nil
        }
        let blockage = model.blockages[item]
        let detail = blockage?.localizedDescription ?? sizeDetail
        return DFSettingRow(title: title, detail: detail) {
            if model.removing == item {
                ProgressView().controlSize(.small).accessibilityLabel("正在清理")
            } else {
                Button("清理", role: .destructive) {
                    if item == .logs { Task { await model.remove(item) } }
                    else { pending = item }
                }
                .buttonStyle(.df(.destructive, compact: true))
                .accessibilityLabel("清理\(title)")
                .disabled(blockage != nil || model.loading || model.removing != nil || (try? result?.get()) == nil)
            }
        }
    }

    private func byteCount(_ bytes: Int64) -> String {
        bytes == 0 ? "0 字节" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
