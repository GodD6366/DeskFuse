import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct AIIntegrationPageView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: AIIntegrationModel
    @Environment(\.colorScheme) private var scheme

    @State private var copiedFeedback: CopiedTarget?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var timelineFilter: TimelineFilter = .all
    @State private var timelineExpanded = false

    private enum TimelineFilter: String, CaseIterable {
        case all = "全部"
        case failed = "仅失败"
    }

    private enum CopiedTarget: Equatable {
        case otherAgent
        case mcpURL
        case mcpConfig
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
                if let error = model.serviceError ?? model.actionError {
                    DFNotice(tone: .warning, title: "AI 集成", message: error)
                }

                capabilitiesCard
                skillsSection
                mcpSection
                timelineSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.s)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
        .background(Color.clear)
        .onAppear {
            model.refreshStatus()
        }
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
        }
    }

    // MARK: - 顶部 P0 能力概览卡片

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

    // MARK: - 分区一：智能体技能

    private var skillsSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            sectionTitle("智能体技能")

            let columns = Array(repeating: GridItem(.flexible(minimum: 260), spacing: DFSpace.m, alignment: .top), count: 2)
            LazyVGrid(columns: columns, spacing: DFSpace.m) {
                ForEach(AIAgentTarget.allCases) { target in
                    agentSkillCard(for: target)
                }
            }

            HStack(spacing: DFSpace.s) {
                Text("其他智能体：技能统一安装在 ~/.agents/skills/deskfuse，或将安装指令粘贴给智能体。")
                    .font(DFType.detail)
                    .dfSecondaryText()

                Button(copiedFeedback == .otherAgent ? "已复制" : "复制指令") {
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
        case .notInstalled: .warning
        }
        let statusLabel: String = switch state {
        case .installed: "已安装"
        case .needsUpdate: "有可用更新"
        case .notInstalled: "未安装"
        }

        return VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                Text(target.title)
                    .font(DFType.title)
                    .foregroundStyle(.primary)

                Text(target.summary)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DFSpace.xs)

            HStack(spacing: DFSpace.s) {
                statusDot(tone: statusTone, text: statusLabel)
                Spacer(minLength: DFSpace.s)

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
                            Text("已安装")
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
        .frame(maxWidth: .infinity, minHeight: 136, alignment: .topLeading)
        .dfCard()
    }

    // MARK: - 分区二：MCP 服务器

    private var mcpSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            sectionTitle("MCP 服务器")

            let columns = Array(repeating: GridItem(.flexible(minimum: 260), spacing: DFSpace.m, alignment: .top), count: 2)
            LazyVGrid(columns: columns, spacing: DFSpace.m) {
                mcpServerCard
                mcpConnectCard
            }
        }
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

                Text("供支持 Model Context Protocol 的智能体和应用使用。它运行在本地 HTTP 端口上，能力与 deskfuse CLI 相同。")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DFSpace.xs)

            HStack(spacing: DFSpace.s) {
                statusDot(
                    tone: model.serviceRunning ? .success : (model.serviceError != nil ? .danger : .neutral),
                    text: model.serviceRunning ? model.mcpURL : (model.enabled ? "启动中…" : "未启用"),
                    monospaced: model.serviceRunning
                )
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

                Text("复制可直接用于 Claude Code、Codex 或其他 MCP 客户端的配置。配置中包含本机 MCP API Key，该 Key 拥有调用 DeskFuse 已开放能力的权限。")
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DFSpace.xs)

            HStack(spacing: DFSpace.s) {
                statusDot(
                    tone: model.serviceRunning ? .success : .warning,
                    text: model.serviceRunning ? "可以接入" : "请先开启 MCP 服务器"
                )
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
                    Button("重置 API Key", role: .destructive) {
                        model.regenerateAPIKey()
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

    // MARK: - 分区三：调用时间线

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
                    DFBadge(text: "\(model.callTimeline.count)", tone: .neutral)
                }
                Spacer(minLength: DFSpace.s)

                if !model.callTimeline.isEmpty {
                    DFSegmented(
                        options: TimelineFilter.allCases.map { ($0, $0.rawValue) },
                        selection: $timelineFilter
                    )
                    .frame(width: 136)

                    Button("清空") {
                        timelineExpanded = false
                        model.clearTimeline()
                    }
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

    private func statusDot(tone: DFTone, text: String, monospaced: Bool = false) -> some View {
        HStack(spacing: DFSpace.xs + 2) {
            Circle()
                .fill(tone.color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(monospaced ? DFType.mono : DFType.detail)
                .foregroundStyle(monospaced ? Color.primary : DFPalette.secondaryText(scheme))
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
