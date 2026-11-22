import AppKit
import DeskFuseCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Declarative mouse profiles only. This view never opens hardware diversion,
/// captures device events, grants input, or grants workflow execution.
struct MouseProfilesEntry: View {
    @ObservedObject var model: MouseProfilesModel
    @Binding var showing: Bool

    var body: some View {
        GroupBox("鼠标按键配置") {
            VStack(alignment: .leading, spacing: 8) {
                if model.loaded {
                    Text("本机已保存 \(model.profiles.count) 个配置。")
                } else {
                    Text("打开后读取本机配置。").foregroundStyle(.secondary)
                }
                Button("打开鼠标配置…") { showing = true }
                    .disabled(model.busy)
                if model.busy { ProgressView().controlSize(.small) }
                if let error = model.error {
                    Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                Text("这里只编辑和发布 control ID → 动作声明。Divert 仍关闭，硬件事件采集需要恢复验证。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("配置与发布不会授予输入或工作流权限。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct MouseProfilesView: View {
    @ObservedObject var model: MouseProfilesModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ProfileDraft()
    @State private var base: MouseProfile?
    @State private var localError: String?
    @State private var notice = ""
    @State private var fileBusy = false
    @State private var deletePending: MouseProfile?
    @State private var reloadPending = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sidebar
                editor
            }
            Divider()
            footer
        }
        .frame(minWidth: 900, minHeight: 640)
        .task {
            await model.refresh()
            guard model.error == nil, model.loaded else { return }
            if let selected = model.selected {
                load(selected)
            } else if let first = model.profiles.first {
                load(first)
            } else {
                beginNew()
            }
        }
        .onChange(of: model.selection) { _, id in
            guard let id, let profile = model.profiles.first(where: { $0.id == id }),
                  base?.id != id else { return }
            load(profile)
        }
        .confirmationDialog("删除本机鼠标配置？", isPresented: Binding(
            get: { deletePending != nil },
            set: { if !$0 { deletePending = nil } }
        ), titleVisibility: .visible) {
            if let profile = deletePending {
                Button("删除“\(profile.name)”", role: .destructive) {
                    Task { await remove(profile) }
                }
            }
            Button("取消", role: .cancel) { deletePending = nil }
        } message: {
            Text("只删除本机声明。已经发送给对端的声明由当前会话按版本保留；不会撤销 Ack、权限或硬件状态。")
        }
        .confirmationDialog("放弃未保存修改并重新读取？", isPresented: $reloadPending,
                            titleVisibility: .visible) {
            Button("放弃并重新读取", role: .destructive) {
                Task { await reload() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前草稿修改不会保存，界面会重新读取本机 profiles.json。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "computermouse").font(.title2).foregroundStyle(.secondary)
            Text("鼠标按键配置").font(.title2.weight(.semibold))
            Spacer()
            if model.busy || fileBusy { ProgressView().controlSize(.small) }
            Button("重新读取") { requestReload() }
                .disabled(model.busy || fileBusy)
                .help("从本机重新读取配置；有未保存修改时会先确认")
            Button("导入…") { importProfile() }
                .disabled(!model.loaded || model.busy || fileBusy)
            Button("导出…") {
                if let profile = currentStoredProfile { export(profile) }
            }.disabled(currentStoredProfile == nil || model.busy || fileBusy)
            Button("完成") {
                if canLeaveDraft() { dismiss() }
            }
        }.padding(20)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button("新建") { if canLeaveDraft() { beginNew() } }.disabled(model.busy || fileBusy)
                Button("复制") { copyDraft() }
                    .disabled(draft.isEmpty || model.busy || fileBusy)
                Button("删除…") {
                    deletePending = currentStoredProfile
                }.disabled(currentStoredProfile == nil || model.busy || fileBusy)
            }
            List(selection: Binding(get: { model.selection }, set: { value in
                if value != model.selection, canLeaveDraft() { model.selection = value }
            })) {
                ForEach(model.profiles, id: \.id) { profile in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.name).lineLimit(2)
                        Text("v\(profile.version) · \(profile.global.count + profile.applications.reduce(0) { $0 + $1.controls.count }) 个映射")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .tag(profile.id)
                }
            }
            .listStyle(.inset)
            .disabled(model.busy || fileBusy)
            .overlay {
                if !model.loaded {
                    ProgressView("正在读取本机配置…")
                } else if model.profiles.isEmpty {
                    Text("还没有本机配置。").foregroundStyle(.secondary)
                }
            }
            Text("选择左侧配置会读取已保存版本；新建和复制在保存前不会写入本机。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)
    }

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.loaded {
                    editorHeader
                    TextField("配置名称", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                    Text("名称不能为空，最多 128 字节。")
                        .font(.caption).foregroundStyle(.secondary)
                    globalSection
                    applicationsSection
                } else if let error = model.error {
                    ContentUnavailableView {
                        Label("无法读取鼠标配置", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error).textSelection(.enabled)
                    } actions: {
                        Button("重试") { Task { await reload() } }
                    }
                } else {
                    ProgressView("正在读取本机配置…")
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var editorHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let base {
                Text("编辑“\(base.name)” · 已保存 v\(base.version)")
                    .font(.headline)
            } else {
                Text("新配置 · 未保存").font(.headline)
            }
            if isDirty {
                Text("有未保存修改").font(.caption).foregroundStyle(.orange)
            }
            Spacer()
            Button("保存") { Task { await save() } }
                .disabled(!model.loaded || model.busy || fileBusy)
            if let profile = currentStoredProfile {
                Button("发布已保存 v\(profile.version)") {
                    model.publish(profile)
                }
                .disabled(isDirty || !model.canPublish || model.busy || fileBusy)
                .help(isDirty ? "先保存修改；发布只使用已保存版本"
                      : model.canPublish ? "同步声明并等待对端 Ack" : "尚未连接支持鼠标配置的对端")
            }
        }
    }

    private var globalSection: some View {
        GroupBox("全局映射") {
            VStack(alignment: .leading, spacing: 10) {
                Text("按 control ID 匹配。目标应用的条目优先于全局；control ID 范围为 1–65535，同一范围内不能重复。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach($draft.global) { $mapping in
                    MappingEditor(mapping: $mapping) {
                        draft.global.removeAll { $0.id == mapping.id }
                    }
                }
                Button("添加全局映射") {
                    draft.global.append(MappingDraft())
                }.disabled(draft.mappingCount >= MouseProfile.maximumMappings)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var applicationsSection: some View {
        GroupBox("按目标应用覆盖") {
            VStack(alignment: .leading, spacing: 10) {
                Text("bundle ID 必须是目标 Mac 上的精确 bundle ID；不能包含空格。应用条目优先于全局。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach($draft.applications) { $application in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                TextField("目标 bundle ID", text: $application.bundleID)
                                    .textFieldStyle(.roundedBorder)
                                Button("移除应用", role: .destructive) {
                                    draft.applications.removeAll { $0.id == application.id }
                                }
                            }
                            ForEach($application.controls) { $control in
                                MappingEditor(mapping: $control) {
                                    removeApplicationControl(application.id, control.id)
                                }
                            }
                            Button("添加应用映射") {
                                addApplicationControl(application.id)
                            }.disabled(draft.mappingCount >= MouseProfile.maximumMappings)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Button("添加目标应用") {
                    draft.applications.append(ApplicationDraft())
                }.disabled(draft.applications.count >= 32)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(publishStatusText).font(.callout)
                Spacer()
                if let profile = currentStoredProfile {
                    Text("本机保存版本 v\(profile.version)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = localError ?? model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            if !notice.isEmpty {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            Text("Divert 仍关闭：这里只保存和发布声明，不采集硬件事件，也不证明按键映射已端到端生效。恢复 Divert 后仍需设备与恢复验证。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("保存或发布不会授予输入、工作流或对端权限；远端 workflow 必须在本机另行授权。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(.quaternary.opacity(0.2))
    }

    private var isDirty: Bool {
        if let base { return draft != ProfileDraft(profile: base) }
        return !draft.isEmpty
    }

    private var currentStoredProfile: MouseProfile? {
        guard let id = base?.id else { return nil }
        return model.profiles.first { $0.id == id }
    }

    private var publishStatusText: String {
        guard let profile = currentStoredProfile else {
            return "没有已保存版本；发布只针对已保存配置。"
        }
        if isDirty {
            return "有未保存修改；发布只会使用已保存 v\(profile.version)。先保存再发布。"
        }
        if !model.canPublish {
            return "尚未连接支持鼠标配置的对端；当前不能发布。\(model.status)"
        }
        return model.status.isEmpty ? "尚未发布。" : model.status
    }

    private func load(_ profile: MouseProfile) {
        base = profile
        draft = ProfileDraft(profile: profile)
        model.selection = profile.id
        localError = nil
        notice = ""
    }

    private func beginNew() {
        base = nil
        draft = ProfileDraft()
        model.selection = nil
        localError = nil
        notice = "新配置尚未保存。"
    }

    private func copyDraft() {
        guard !draft.isEmpty else {
            localError = "当前草稿为空，没有可复制内容。"
            return
        }
        let source = draft
        base = nil
        draft = source
        draft.name = copiedName(source.name)
        model.selection = nil
        localError = nil
        notice = "已复制为未保存配置；保存后生成新的本机 ID 和 version 1，不复制对端 Ack、权限或硬件状态。"
    }

    private func copiedName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = "\(trimmed.isEmpty ? "鼠标配置" : trimmed) 副本"
        while candidate.utf8.count > 128, !candidate.isEmpty {
            candidate.removeLast()
        }
        return candidate
    }

    private func save() async {
        guard model.loaded, !model.busy else {
            localError = "本机配置尚未读取完成。"
            return
        }
        localError = nil
        notice = ""
        do {
            let parts = try draft.validatedParts()
            let previous = base
            let saved = await model.save(previous: previous, name: parts.name,
                                         global: parts.global, applications: parts.applications)
            guard saved else { return }
            if let profile = model.selected { load(profile) }
            notice = "已保存到本机；尚未发布时不代表对端已确认。"
        } catch {
            localError = message(error)
        }
    }

    private func remove(_ profile: MouseProfile) async {
        localError = nil
        notice = ""
        deletePending = nil
        let removed = await model.remove(profile)
        guard removed else { return }
        if let selected = model.selected {
            load(selected)
        } else {
            base = nil
            draft = ProfileDraft()
            model.selection = nil
        }
        notice = "已删除本机配置；已发送给对端的声明由当前会话按版本保留。"
    }

    private func canLeaveDraft() -> Bool {
        guard !isDirty else {
            localError = "当前配置有未保存修改。请先保存，或点击重新读取并放弃草稿。"
            return false
        }
        return true
    }

    private func requestReload() {
        if isDirty {
            reloadPending = true
        } else {
            Task { await reload() }
        }
    }

    private func reload() async {
        reloadPending = false
        localError = nil
        notice = ""
        await model.refresh()
        guard model.error == nil, model.loaded else { return }
        if let selected = model.selected {
            load(selected)
        } else {
            base = nil
            draft = ProfileDraft()
            model.selection = nil
        }
        notice = "已从本机重新读取配置。"
    }

    private func export(_ profile: MouseProfile) {
        localError = nil
        notice = ""
        let panel = NSSavePanel()
        panel.nameFieldStringValue = exportFileName(profile)
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try model.exportProfile(profile)
            fileBusy = true
            Task {
                defer { fileBusy = false }
                do {
                    try await MouseProfileFileIO.write(data, to: url)
                    notice = "已导出“\(profile.name)” v\(profile.version)；文件不超过 64 KiB。"
                } catch {
                    localError = "导出失败：\(message(error))"
                }
            }
        } catch {
            localError = "导出失败：\(message(error))"
        }
    }

    private func importProfile() {
        guard canLeaveDraft() else { return }
        guard model.loaded, !model.busy else {
            localError = "本机配置尚未读取完成。"
            return
        }
        localError = nil
        notice = ""
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        fileBusy = true
        Task {
            defer { fileBusy = false }
            do {
                let data = try await MouseProfileFileIO.read(url)
                guard await model.importProfile(data) else { return }
                if let selected = model.selected { load(selected) }
                notice = "已导入为新的本机配置（新 ID、version 1）；没有导入 Ack、权限或硬件状态。"
            } catch {
                localError = "导入失败：\(message(error))"
            }
        }
    }

    private func exportFileName(_ profile: MouseProfile) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\")
        let name = profile.name.components(separatedBy: invalid).joined(separator: "-")
        return "\(name)-v\(profile.version).json"
    }

    private func addApplicationControl(_ applicationID: UUID) {
        guard let index = draft.applications.firstIndex(where: { $0.id == applicationID }),
              draft.mappingCount < MouseProfile.maximumMappings else { return }
        draft.applications[index].controls.append(MappingDraft())
    }

    private func removeApplicationControl(_ applicationID: UUID, _ controlID: UUID) {
        guard let index = draft.applications.firstIndex(where: { $0.id == applicationID }) else { return }
        draft.applications[index].controls.removeAll { $0.id == controlID }
    }

    private func message(_ error: any Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription {
            return localized
        }
        return String(describing: error)
    }
}

private struct MappingEditor: View {
    @Binding var mapping: MappingDraft
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("control ID（1–65535）", text: $mapping.controlID)
                    .textFieldStyle(.roundedBorder).frame(width: 210)
                Spacer()
                Button("移除映射", role: .destructive) { onRemove() }
            }
            ActionEditor(action: $mapping.action)
        }
        .padding(10)
        .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ActionEditor: View {
    @Binding var action: ActionDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("动作", selection: $action.kind) {
                ForEach(ActionKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            switch action.kind {
            case .none:
                Text("收到这个 control ID 时不执行动作。")
                    .font(.caption).foregroundStyle(.secondary)
            case .keyChord:
                KeyChordEditor(keys: $action.keys)
            case .mouseButton:
                Picker("目标鼠标键", selection: $action.button) {
                    ForEach(0..<32, id: \.self) { value in
                        Text(buttonTitle(UInt8(value))).tag(UInt8(value))
                    }
                }
                Text("编号 0–31；0 为左键，1 为右键，2 为中键。")
                    .font(.caption).foregroundStyle(.secondary)
            case .scroll:
                Text("按住该 control 时，手势位移作为离散滚动发送。")
                    .font(.caption).foregroundStyle(.secondary)
            case .workflow:
                TextField("本机工作流 ID", text: $action.workflowID)
                    .textFieldStyle(.roundedBorder)
                Text("只发出工作流请求。目标端必须在本机单独授予该 workflow 的执行权限；这里不会授权或绕过授权。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            default:
                EmptyView()
            }
        }
    }

    private func buttonTitle(_ value: UInt8) -> String {
        switch value {
        case 0: "0 · 左键"
        case 1: "1 · 右键"
        case 2: "2 · 中键"
        default: "按键 \(value)"
        }
    }
}

private struct KeyChordEditor: View {
    @Binding var keys: [UInt16]
    @State private var pending: UInt16 = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if keys.isEmpty {
                Text("还没有按键。").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(keys, id: \.self) { usage in
                        Button("\(KeyOption.label(for: usage)) ×") {
                            keys.removeAll { $0 == usage }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            HStack {
                Picker("添加按键", selection: $pending) {
                    ForEach(KeyOption.all) { option in
                        Text(option.label).tag(option.usage)
                    }
                }.frame(maxWidth: 280)
                Button("添加") {
                    guard keys.count < 8, !keys.contains(pending) else { return }
                    keys.append(pending)
                }.disabled(keys.count >= 8 || keys.contains(pending))
            }
            Text("按添加顺序保存；执行层会先按下组合中的修饰键。最多 8 个互不重复的受支持 USB HID usage。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct KeyOption: Identifiable {
    let usage: UInt16
    let label: String
    var id: UInt16 { usage }

    static let all: [KeyOption] = MacHIDKeyMap.usageToVirtualKey.keys.sorted().map {
        KeyOption(usage: $0, label: labels[$0] ?? "HID \($0)")
    }

    static func label(for usage: UInt16) -> String {
        labels[usage] ?? "HID \(usage)"
    }

    private static let labels: [UInt16: String] = [
        4: "A", 5: "B", 6: "C", 7: "D", 8: "E", 9: "F", 10: "G", 11: "H",
        12: "I", 13: "J", 14: "K", 15: "L", 16: "M", 17: "N", 18: "O", 19: "P",
        20: "Q", 21: "R", 22: "S", 23: "T", 24: "U", 25: "V", 26: "W", 27: "X",
        28: "Y", 29: "Z",
        30: "1", 31: "2", 32: "3", 33: "4", 34: "5", 35: "6", 36: "7", 37: "8",
        38: "9", 39: "0",
        40: "Return", 41: "Escape", 42: "Delete", 43: "Tab", 44: "Space",
        45: "-", 46: "=", 47: "[", 48: "]", 49: "\\", 51: ";", 52: "'",
        53: "`", 54: ",", 55: ".", 56: "/",
        58: "F1", 59: "F2", 60: "F3", 61: "F4", 62: "F5", 63: "F6",
        64: "F7", 65: "F8", 66: "F9", 67: "F10", 68: "F11", 69: "F12",
        73: "Insert", 74: "Home", 75: "Page Up", 76: "Delete Forward",
        77: "End", 78: "Page Down", 79: "Right Arrow", 80: "Left Arrow",
        81: "Down Arrow", 82: "Up Arrow",
        224: "Left Control", 225: "Left Shift", 226: "Left Option", 227: "Left Command",
        228: "Right Control", 229: "Right Shift", 230: "Right Option", 231: "Right Command",
    ]
}

private enum ActionKind: String, CaseIterable, Identifiable {
    case none, copy, paste, cut, selectAll, undo, redo, find, save
    case switchDesktopLeft, switchDesktopRight, missionControl
    case back, forward
    case keyChord, mouseButton, scroll, workflow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "无动作"
        case .copy: "复制"
        case .paste: "粘贴"
        case .cut: "剪切"
        case .selectAll: "全选"
        case .undo: "撤销"
        case .redo: "重做"
        case .find: "查找"
        case .save: "保存"
        case .switchDesktopLeft: "切换到左侧桌面"
        case .switchDesktopRight: "切换到右侧桌面"
        case .missionControl: "调度中心"
        case .back: "后退"
        case .forward: "前进"
        case .keyChord: "自定义按键组合"
        case .mouseButton: "鼠标按键"
        case .scroll: "离散滚动"
        case .workflow: "本机工作流"
        }
    }
}

private struct ActionDraft: Equatable {
    var kind: ActionKind = .none
    var keys: [UInt16] = []
    var button: UInt8 = 0
    var workflowID = ""

    init(_ intent: MouseActionIntent = .none) {
        switch intent {
        case .none: kind = .none
        case .copy: kind = .copy
        case .paste: kind = .paste
        case .cut: kind = .cut
        case .selectAll: kind = .selectAll
        case .undo: kind = .undo
        case .redo: kind = .redo
        case .find: kind = .find
        case .save: kind = .save
        case .switchDesktopLeft: kind = .switchDesktopLeft
        case .switchDesktopRight: kind = .switchDesktopRight
        case .missionControl: kind = .missionControl
        case .back: kind = .back
        case .forward: kind = .forward
        case let .keyChord(values):
            kind = .keyChord; keys = values
        case let .mouseButton(value):
            kind = .mouseButton; button = value
        case .scroll:
            kind = .scroll
        case let .workflow(value):
            kind = .workflow; workflowID = value
        }
    }

    func make() throws -> MouseActionIntent {
        switch kind {
        case .none: return .none
        case .copy: return .copy
        case .paste: return .paste
        case .cut: return .cut
        case .selectAll: return .selectAll
        case .undo: return .undo
        case .redo: return .redo
        case .find: return .find
        case .save: return .save
        case .switchDesktopLeft: return .switchDesktopLeft
        case .switchDesktopRight: return .switchDesktopRight
        case .missionControl: return .missionControl
        case .back: return .back
        case .forward: return .forward
        case .keyChord:
            guard !keys.isEmpty, keys.count <= 8, Set(keys).count == keys.count,
                  keys.allSatisfy({ MacHIDKeyMap.usageToVirtualKey[$0] != nil }) else {
                throw MouseProfileDraftError.keyChord
            }
            return .keyChord(keys)
        case .mouseButton:
            guard button < 32 else { throw MouseProfileDraftError.mouseButton }
            return .mouseButton(button)
        case .scroll:
            return .scroll
        case .workflow:
            let id = workflowID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.utf8.count <= 128,
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw MouseProfileDraftError.workflow
            }
            return .workflow(id)
        }
    }
}

private struct MappingDraft: Identifiable, Equatable {
    let id: UUID
    var controlID: String
    var action: ActionDraft

    init(id: UUID = UUID(), controlID: String = "", action: ActionDraft = ActionDraft()) {
        self.id = id
        self.controlID = controlID
        self.action = action
    }

    init(_ mapping: MouseControlMapping) {
        self.init(controlID: String(mapping.controlID), action: ActionDraft(mapping.action))
    }

    func make() throws -> MouseControlMapping {
        let trimmed = controlID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(trimmed), value > 0 else {
            throw MouseProfileDraftError.controlID
        }
        return MouseControlMapping(controlID: value, action: try action.make())
    }

    static func == (lhs: MappingDraft, rhs: MappingDraft) -> Bool {
        lhs.controlID == rhs.controlID && lhs.action == rhs.action
    }
}

private struct ApplicationDraft: Identifiable, Equatable {
    let id: UUID
    var bundleID: String
    var controls: [MappingDraft]

    init(id: UUID = UUID(), bundleID: String = "", controls: [MappingDraft] = []) {
        self.id = id
        self.bundleID = bundleID
        self.controls = controls
    }

    init(_ mapping: MouseApplicationMapping) {
        self.init(bundleID: mapping.bundleID, controls: mapping.controls.map { MappingDraft($0) })
    }

    func make() throws -> MouseApplicationMapping {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 255, !trimmed.contains(" "),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MouseProfileDraftError.bundleID
        }
        return MouseApplicationMapping(bundleID: trimmed,
                                       controls: try controls.map { try $0.make() })
    }

    static func == (lhs: ApplicationDraft, rhs: ApplicationDraft) -> Bool {
        lhs.bundleID == rhs.bundleID && lhs.controls == rhs.controls
    }
}

private struct ProfileDraft: Equatable {
    var name = ""
    var global: [MappingDraft] = []
    var applications: [ApplicationDraft] = []

    init() {}

    init(profile: MouseProfile) {
        name = profile.name
        global = profile.global.map { MappingDraft($0) }
        applications = profile.applications.map { ApplicationDraft($0) }
    }

    var isEmpty: Bool {
        name.isEmpty && global.isEmpty && applications.isEmpty
    }

    var mappingCount: Int {
        global.count + applications.reduce(0) { $0 + $1.controls.count }
    }

    func validatedParts() throws -> (name: String, global: [MouseControlMapping],
                                     applications: [MouseApplicationMapping]) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 128,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MouseProfileDraftError.name
        }
        guard applications.count <= 32, mappingCount <= MouseProfile.maximumMappings else {
            throw MouseProfileDraftError.profile
        }
        let global = try global.map { try $0.make() }
        let applications = try applications.map { try $0.make() }
        do {
            _ = try MouseProfile(id: UUID(), version: 1, name: name,
                                 global: global, applications: applications)
        } catch {
            throw MouseProfileDraftError.profile
        }
        return (name, global, applications)
    }
}

private enum MouseProfileDraftError: LocalizedError {
    case name, controlID, bundleID, keyChord, mouseButton, workflow, profile

    var errorDescription: String? {
        switch self {
        case .name:
            "配置名称不能为空，最多 128 字节，且不能包含控制字符。"
        case .controlID:
            "control ID 必须是 1–65535 的整数。"
        case .bundleID:
            "目标 bundle ID 不能为空、最多 255 字节，且不能包含空格或控制字符。"
        case .keyChord:
            "按键组合需包含 1–8 个互不重复、受支持的 USB HID usage。"
        case .mouseButton:
            "鼠标按键编号必须在 0–31。"
        case .workflow:
            "工作流 ID 不能为空、最多 128 字节，且不能包含控制字符。"
        case .profile:
            "配置未通过模型校验：检查名称、control ID 唯一性、应用 bundle ID、映射总数和动作参数。"
        }
    }
}

private enum MouseProfileFileError: LocalizedError {
    case notRegularFile, tooLarge

    var errorDescription: String? {
        switch self {
        case .notRegularFile: "请选择普通 JSON 文件。"
        case .tooLarge: "鼠标配置文件超过 64 KiB，未读取或写入。"
        }
    }
}

private enum MouseProfileFileIO {
    static let maximumBytes = MouseProfileWireMessage.maximumBodyBytes

    @concurrent static func read(_ url: URL) async throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw MouseProfileFileError.notRegularFile }
        if let size = values.fileSize, size > maximumBytes {
            throw MouseProfileFileError.tooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw MouseProfileFileError.tooLarge }
        return data
    }

    @concurrent static func write(_ data: Data, to url: URL) async throws {
        guard data.count <= maximumBytes else { throw MouseProfileFileError.tooLarge }
        try data.write(to: url, options: .atomic)
    }
}
