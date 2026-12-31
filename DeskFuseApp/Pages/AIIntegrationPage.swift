import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct AIIntegrationPageView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: AIIntegrationModel
    let openClipboard: () -> Void
    @Environment(\.colorScheme) private var scheme

    @State private var copiedFeedback: CopiedTarget?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var timelineFilter: TimelineFilter = .all
    @State private var timelineExpanded = false
    @State private var confirmingKeyReset = false
    @State private var confirmingTimelineClear = false
    @State private var showSetup = false

    private enum TimelineFilter: String, CaseIterable {
        case all = "全部"
        case failed = "仅失败"
    }

    private enum CopiedTarget: Equatable {
        case otherAgent
        case mcpURL
        case mcpConfig
        case example(String)
    }

    private struct CapabilityItem: Identifiable {
        let id: Int
        let icon: DFLucideIcon
        let title: String
        let detail: String
    }

    private static let capabilities: [CapabilityItem] = [
        CapabilityItem(
            id: 0,
            icon: .search,
            title: "检索剪贴板",
            detail: "搜索跨设备文本、文件名与图片 OCR 识别文字。"
        ),
        CapabilityItem(
            id: 1,
            icon: .copy,
            title: "读取与写入",
            detail: "获取历史条目全文、导出原图或重新写入系统剪贴板。"
        ),
        CapabilityItem(
            id: 2,
            icon: .send,
            title: "跨设备发文件",
            detail: "直接发送本地文件或文件夹到可信设备，不改变剪贴板。"
        ),
        CapabilityItem(
            id: 3,
            icon: .tray,
            title: "文件暂存抽屉",
            detail: "增删暂存抽屉中的文件，并批量发送给在线设备。"
        ),
        CapabilityItem(
            id: 4,
            icon: .qr,
            title: "局域网快传",
            detail: "一键启停手机扫码共享服务，并获取局域网访问地址。"
        ),
        CapabilityItem(
            id: 5,
            icon: .shield,
            title: "设备与诊断",
            detail: "查看在线设备、传输协议与延迟，排查权限与运行健康。"
        ),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.xl) {
                examples
                DisclosureGroup(isExpanded: $showSetup) {
                    VStack(alignment: .leading, spacing: DFSpace.xl) {
                        mcpSection
                        skillsSection
                    }
                    .padding(.top, DFSpace.m)
                } label: {
                    sectionTitle("接入设置")
                }
                DisclosureGroup {
                    capabilitiesCard.padding(.top, DFSpace.s)
                } label: {
                    sectionTitle("查看可用能力")
                }
                timelineSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.s)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
        .background(Color.clear)
        .alert("重置 MCP API Key？", isPresented: $confirmingKeyReset) {
            Button("重置", role: .destructive) { model.regenerateAPIKey() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("原密钥和本次选区授权将失效，本机 AI 传输回执会清除。请重新复制配置并更新已接入的客户端。")
        }
        .alert("清空全部调用记录？", isPresented: $confirmingTimelineClear) {
            Button("清空全部", role: .destructive) {
                timelineExpanded = false
                timelineFilter = .all
                model.clearTimeline()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("成功和失败的记录都会被清除。此操作无法撤销。")
        }
        .onChange(of: timelineFilter) { _, _ in timelineExpanded = false }
        .onAppear {
            model.refreshStatus()
            if !model.enabled || model.serviceError != nil { showSetup = true }
        }
        .onChange(of: model.serviceError) { _, error in if error != nil { showSetup = true } }
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
        }
    }

    private var examples: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                sectionTitle("跨设备任务")
                DFStatusPill(text: "MCP 2026-07-28 · \(serviceStatus)", tone: serviceTone)
                Spacer()
                if let last = model.callTimeline.first(where: { $0.source == .mcp && $0.ok }) {
                    Text("最近成功调用 · \(Self.formatTimestamp(last.timestampMs))").font(DFType.caption).dfSecondaryText()
                } else {
                    Text("暂无成功的 MCP 调用记录").font(DFType.caption).dfSecondaryText()
                }
            }
            Text("在已接入的 AI 客户端中使用任务指令。模型由客户端提供，第三方服务可能收到所选内容。")
                .font(DFType.detail).dfSecondaryText()
            AISelectionBanner(store: model.selectionStore)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 260), spacing: DFSpace.m), count: 2), spacing: DFSpace.m) {
                example(.sparkle, "整理选中的内容", "勾选截图和日志，点「用 AI 整理」预览文字。")
                example(.search, "找回跨机截图", "按来源设备、最近使用时间和图片文字找回记录。",
                        prompt: "请用 DeskFuse 的 deskfuse_clip_find 查找昨天来自 Windows、包含「超时」的截图。先列出最多 3 条候选，注明最近使用时间，等我选中再读文字。不要导出原图。")
                example(.shield, "排查单向同步", "检查接收方向、暂停状态和最近一次异常。",
                        prompt: "请用 DeskFuse 的 deskfuse_sync_diagnose 查为什么在 Windows 复制的文字没有同步到这台 Mac。只给出可核实的事实、缺失证据和下一步，不读取剪贴板正文或修改设置。")
                example(.send, "确认文件是否送达", "通过传输编号查看对端接收状态。",
                        prompt: "请用 DeskFuse 的 deskfuse_transfer_status 检查刚才文件的接收结果。没有 transferId 时先向我询问编号。没有完成回执时不要说已送达，也不要重发。")
                example(.tray, "挑选截图发送", "在支持 MCP Apps 的客户端中选图、选设备。",
                        prompt: "请用 deskfuse_clip_find 查最近 5 张截图，category 选 image，includeThumbnails 设为 true。等我选好图片和接收设备，再用 deskfuse_send_images 发送并查询接收回执。")
                example(.workflow, "生成图片工作流", "在本机预览步骤，自行决定是否保存和启用。",
                        prompt: "请用 deskfuse_workflow_draft 生成一个图片工作流草稿，把最长边限制到 1280 像素，转为 JPEG，再复制。只打开草稿让我审阅。")
            }
        }
    }

    private func example(_ icon: DFLucideIcon, _ title: String, _ detail: String, prompt: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                DFIcon(icon, size: 16).foregroundStyle(DFPalette.accent)
                Text(title).font(DFType.title)
                Spacer()
                if let prompt {
                    Button(copiedFeedback == .example(title) ? "已复制" : "复制指令") {
                        if model.copyCredential(prompt) { triggerCopiedFeedback(.example(title)) }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                } else {
                    Button("选择材料", action: openClipboard).buttonStyle(.df(.secondary, compact: true))
                }
            }
            Text(detail).font(DFType.detail).dfSecondaryText().fixedSize(horizontal: false, vertical: true)
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    // MARK: - 能力概览

    private var capabilitiesCard: some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 150), spacing: DFSpace.l, alignment: .topLeading), count: 3)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: DFSpace.l) {
            ForEach(Self.capabilities) { item in
                HStack(alignment: .top, spacing: DFSpace.m - 2) {
                    DFIcon(item.icon, size: 17, lineWidth: 1.8)
                        .foregroundStyle(DFPalette.aiCapabilityTint(item.id, scheme))
                        .frame(width: 22, height: 22, alignment: .center)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: DFSpace.xs) {
                        Text(item.title)
                            .font(DFType.bodyMedium.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(item.detail)
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding + DFSpace.xs)
        .padding(.vertical, DFMetrics.cardPadding + DFSpace.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    // MARK: - 智能体技能

    private var skillsSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.m) {
                sectionTitle("智能体技能")
                Text(model.enabled ? "通过 deskfuse CLI 调用本机功能。" : "安装技能会同时开启本机 MCP 服务。")
                    .font(DFType.detail).dfSecondaryText()
                Spacer()
                Button("刷新状态") { model.refreshStatus() }
                    .buttonStyle(.df(.plain, compact: true))
            }
            if let error = model.actionError {
                DFNotice(tone: .warning, title: "技能操作未完成", message: error)
            }

            let columns = Array(repeating: GridItem(.flexible(minimum: 260), spacing: DFSpace.m, alignment: .top), count: 2)
            LazyVGrid(columns: columns, spacing: DFSpace.m) {
                ForEach(AIAgentTarget.allCases) { target in
                    agentSkillCard(for: target)
                }
            }

            HStack(spacing: DFSpace.s) {
                DisclosureGroup("安装位置与更新方式") {
                    VStack(alignment: .leading, spacing: DFSpace.s) {
                        ForEach(AIAgentTarget.allCases) { target in
                            Text(target.summary).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, DFSpace.s)
                }
                .font(DFType.detail)
                .dfSecondaryText()

                Button(copiedFeedback == .otherAgent ? "已复制" : "复制其他智能体安装指令") {
                    model.copyOtherAgentPrompt()
                    triggerCopiedFeedback(.otherAgent)
                }
                .buttonStyle(.df(.secondary, compact: true))
            }
            .padding(.top, DFSpace.xxs)
        }
    }

    private func agentSkillCard(for target: AIAgentTarget) -> some View {
        let state = model.skillStates[target] ?? .notInstalled
        let statusTone: DFTone = switch state {
        case .installed: .success
        case .needsUpdate: .accent
        case .notInstalled: .neutral
        }
        let statusLabel: String = switch state {
        case .installed(let version): "已安装 · \(version)"
        case .needsUpdate(_, let version): "可更新至 \(version)"
        case .notInstalled: "未安装"
        }

        return HStack(spacing: DFSpace.m) {
            DFIcon(.terminal, size: 19)
                .foregroundStyle(DFPalette.systemAccent)
                .frame(width: 36, height: 36)
                .background(DFPalette.accentSoft, in: RoundedRectangle(cornerRadius: DFRadius.row))
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                Text(target.title).font(DFType.title)
                statusDot(tone: statusTone, text: statusLabel)
            }
            Spacer(minLength: DFSpace.s)
            Group {
                switch state {
                case .notInstalled:
                    Button("安装") {
                        model.installSkill(for: target)
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                case .needsUpdate:
                    Button("更新") {
                        model.installSkill(for: target)
                    }
                    .buttonStyle(.df(.primary, compact: true))
                case .installed:
                    Menu {
                        Button("重新写入并同步链接") {
                            model.installSkill(for: target)
                        }
                        Divider()
                        Button("卸载技能", role: .destructive) {
                            model.uninstallSkill(for: target)
                        }
                    } label: {
                        HStack(spacing: DFSpace.xs) {
                            Text("管理")
                            DFIcon(.chevronDown, size: 11)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .padding(.horizontal, DFSpace.s + 2)
                    .frame(minHeight: DFMetrics.compactControlHeight)
                    .dfControlSurface(radius: DFRadius.badge)
                    .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                }
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }

    // MARK: - MCP 服务器

    private var mcpSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                sectionTitle("本地服务")
                DFStatusPill(text: serviceStatus, tone: serviceTone)
            }
            if let error = model.serviceError {
                DFNotice(tone: .warning, title: "本地服务启动失败", message: error,
                         actionTitle: "重试", action: { model.setServiceEnabled(true, persist: false) })
            }

            let columns = Array(repeating: GridItem(.flexible(minimum: 260), spacing: DFSpace.m, alignment: .top), count: 2)
            LazyVGrid(columns: columns, spacing: DFSpace.m) {
                mcpServerCard
                mcpConnectCard
            }
        }
    }

    private var serviceStatus: String {
        if model.serviceRunning { return "运行中" }
        if model.serviceError != nil { return "启动失败" }
        return model.enabled ? "启动中…" : "未启用"
    }

    private var serviceTone: DFTone {
        if model.serviceRunning { return .success }
        if model.serviceError != nil { return .danger }
        return model.enabled ? .accent : .neutral
    }

    private var mcpServerCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(alignment: .center, spacing: DFSpace.s) {
                    Text("MCP 服务器")
                        .font(DFType.title)
                        .foregroundStyle(.primary)
                    Spacer(minLength: DFSpace.s)
                    Toggle("MCP 服务器", isOn: Binding(
                        get: { model.enabled },
                        set: { model.setServiceEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!runtime.preferencesLoaded)
                }

                Text("开启后，MCP 客户端和 deskfuse CLI 可通过本机 HTTP 服务调用 DeskFuse。")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DFSpace.xs)

            HStack(spacing: DFSpace.s) {
                if model.serviceRunning {
                    Text(model.mcpURL)
                        .font(DFType.mono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text("服务运行后显示本机地址").font(DFType.detail).dfSecondaryText()
                }
                Spacer(minLength: DFSpace.s)
                Button(copiedFeedback == .mcpURL ? "已复制" : "复制 URL") {
                    model.copyMCPURL()
                    triggerCopiedFeedback(.mcpURL)
                }
                .buttonStyle(.df(.secondary, compact: true))
                .disabled(!model.serviceRunning)
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, minHeight: 148, alignment: .topLeading)
        .dfCard()
    }

    private var mcpConnectCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                Text("接入智能体")
                    .font(DFType.title)
                    .foregroundStyle(.primary)

                Text("配置含全权限密钥，可读取历史和发送文件。请仅粘贴到可信客户端的设置中。只分享选中内容时请用「用 AI 整理」。")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DFSpace.xs)

            HStack(spacing: DFSpace.s) {
                Text(model.serviceRunning ? "可连接本机服务" : "连接前需先启动服务")
                    .font(DFType.detail).dfSecondaryText()
                Spacer(minLength: DFSpace.s)

                Menu {
                    Button("复制 Claude Code 接入命令") {
                        model.copyClaudeCodeMCPConfig()
                        triggerCopiedFeedback(.mcpConfig)
                    }
                    Button("复制 Codex 配置（TOML）") {
                        model.copyCodexMCPConfig()
                        triggerCopiedFeedback(.mcpConfig)
                    }
                    Button("复制通用 MCP 配置（JSON）") {
                        model.copyGenericMCPConfig()
                        triggerCopiedFeedback(.mcpConfig)
                    }
                    Divider()
                    Button("仅复制 API Key") {
                        model.copyAPIKey()
                        triggerCopiedFeedback(.mcpConfig)
                    }
                    Button("重置 API Key…", role: .destructive) {
                        confirmingKeyReset = true
                    }
                } label: {
                    HStack(spacing: DFSpace.xs) {
                        Text(copiedFeedback == .mcpConfig ? "已复制" : "复制配置")
                        DFIcon(.chevronDown, size: 11)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, DFSpace.s + 2)
                .frame(minHeight: DFMetrics.compactControlHeight)
                .dfControlSurface(radius: DFRadius.badge)
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
            }
        }
        .padding(DFMetrics.cardPadding)
        .frame(maxWidth: .infinity, minHeight: 148, alignment: .topLeading)
        .dfCard()
    }

    // MARK: - 调用时间线

    private var filteredTimeline: [CLICallRecord] {
        switch timelineFilter {
        case .all:
            model.callTimeline
        case .failed:
            model.callTimeline.filter { !$0.ok }
        }
    }

    private var timelineSection: some View {
        let records = filteredTimeline
        let visible = timelineExpanded ? records : Array(records.prefix(15))

        return VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(alignment: .center, spacing: DFSpace.s) {
                sectionTitle("调用时间线")
                if !model.callTimeline.isEmpty {
                    DFBadge(text: "\(records.count) 条", tone: .neutral)
                    if timelineFilter == .all {
                        let failures = model.callTimeline.filter { !$0.ok }.count
                        if failures > 0 { DFBadge(text: "\(failures) 条失败", tone: .danger) }
                    }
                }
                Spacer(minLength: DFSpace.s)

                if !model.callTimeline.isEmpty {
                    DFSegmented(
                        options: TimelineFilter.allCases.map { ($0, $0.rawValue) },
                        selection: $timelineFilter
                    )
                    .frame(width: 136)

                    Button("清空全部…") { confirmingTimelineClear = true }
                    .buttonStyle(.df(.secondary, compact: true))
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                if records.isEmpty {
                    VStack(spacing: DFSpace.s) {
                        DFIcon(.terminal, size: 20, lineWidth: 1.7)
                            .dfSecondaryText()
                        Text(model.callTimeline.isEmpty ? "暂无调用记录" : "没有失败的调用记录")
                            .font(DFType.bodyMedium)
                            .foregroundStyle(.primary)
                        Text(model.callTimeline.isEmpty
                             ? "通过 MCP 服务器或 deskfuse CLI 发起操作后，调用通道、来源、耗时与结果会在此实时记录。"
                             : "近期所有 AI 与 CLI 调用均已成功执行。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DFSpace.xl)
                    .padding(.horizontal, DFMetrics.cardPadding)
                } else {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, record in
                        timelineRow(
                            record,
                            isFirst: index == 0,
                            isLast: index == visible.count - 1
                        )
                    }

                    if records.count > 15 {
                        DFDivider()
                        Button {
                            timelineExpanded.toggle()
                        } label: {
                            HStack(spacing: DFSpace.xs) {
                                Text(timelineExpanded ? "收起记录" : "展开全部（共 \(records.count) 条）")
                                    .font(DFType.detail.weight(.medium))
                                    .foregroundStyle(DFPalette.accent)
                            }
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .dfCard()
        }
    }

    private func timelineRow(_ record: CLICallRecord, isFirst: Bool, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(isFirst ? Color.clear : DFPalette.glassDivider(scheme))
                    .frame(width: 1, height: 10)
                Circle()
                    .fill(record.ok ? DFPalette.success : DFPalette.danger)
                    .frame(width: 8, height: 8)
                Rectangle()
                    .fill(isLast ? Color.clear : DFPalette.glassDivider(scheme))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 12)

            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(alignment: .center, spacing: DFSpace.s) {
                    DFBadge(
                        text: record.source == .mcp ? "MCP" : "CLI",
                        tone: record.source == .mcp ? .accent : .neutral
                    )

                    Text(record.command)
                        .font(DFType.monoStrong)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, DFSpace.xs + 3)
                        .padding(.vertical, 2)
                        .background(DFPalette.glassStageTrackFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }

                    if let caller = record.caller {
                        Text(caller.displayLabel)
                            .font(DFType.caption.weight(.medium))
                            .dfSecondaryText()
                    }

                    if !record.ok {
                        DFBadge(text: record.errorCode?.rawValue ?? "失败", tone: .danger)
                    }

                    Spacer(minLength: DFSpace.s)

                    Text("\(record.durationMs) ms")
                        .font(DFType.mono)
                        .dfSecondaryText()

                    Text(Self.formatTimestamp(record.timestampMs))
                        .font(DFType.mono)
                        .dfSecondaryText()
                }

                Text(record.summary)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)

                if !record.ok, let message = record.errorMessage, !message.isEmpty {
                    Text(message)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, DFSpace.m - 2)
        }
        .padding(.horizontal, DFMetrics.cardPadding)
    }

    private static let timeOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static func formatTimestamp(_ timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        if Calendar.current.isDateInToday(date) {
            return timeOnlyFormatter.string(from: date)
        }
        return dateTimeFormatter.string(from: date)
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(DFType.section)
            .foregroundStyle(DFPalette.accent)
    }

    private func statusDot(tone: DFTone, text: String) -> some View {
        HStack(spacing: DFSpace.xs + 2) {
            Circle()
                .fill(tone.color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(DFType.detail)
                .dfSecondaryText()
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func triggerCopiedFeedback(_ target: CopiedTarget) {
        feedbackTask?.cancel()
        copiedFeedback = target
        feedbackTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if copiedFeedback == target {
                copiedFeedback = nil
            }
        }
    }
}

private struct AISelectionBanner: View {
    @ObservedObject var store: AISelectionStore

    var body: some View {
        if store.active {
            HStack(spacing: DFSpace.m) {
                DFIcon(.doc, size: 16).foregroundStyle(DFPalette.accent)
                if let deadline = store.deadline {
                    Text("等待客户端写回 · 授权至 \(deadline.formatted(date: .omitted, time: .standard))")
                        .font(DFType.bodyMedium)
                    Spacer()
                    Button("撤销授权") { store.revokeAll() }.buttonStyle(.df(.plain, compact: true))
                    Button("查看任务") { store.present() }.buttonStyle(.df(.primary, compact: true))
                } else {
                    Text("本机有一份 AI 草稿，可继续编辑。").font(DFType.bodyMedium)
                    Spacer()
                    Button("查看草稿") { store.present() }.buttonStyle(.df(.primary, compact: true))
                }
            }
            .padding(DFMetrics.cardPadding)
            .dfCard()
        }
    }
}
