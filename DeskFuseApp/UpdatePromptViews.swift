import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Bottom-left sidebar update notification card.
/// Shows when a newer version is available or an update installation is active/failed.
/// Clicking opens `UpdateReleaseSheet` to inspect release notes and run the standard update flow.
struct SidebarUpdateCard: View {
    @ObservedObject var updates: NativeUpdateModel
    let openSheet: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var dismissHovering = false

    private var isFailed: Bool {
        if case .failed = updates.phase, updates.lastFailureWasInstall {
            return true
        }
        return false
    }

    private var toneColor: Color {
        isFailed ? DFPalette.warning : DFPalette.accent
    }

    var body: some View {
        if updates.shouldShowSidebarUpdateCard {
            let shape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
            ZStack(alignment: .topTrailing) {
                Button(action: openSheet) {
                    cardContent
                        .padding(.horizontal, DFSpace.m - 2)
                        .padding(.vertical, DFSpace.s + 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            ZStack {
                                shape.fill(DFPalette.glassSelectedBlockFill(scheme))
                                shape.fill(
                                    LinearGradient(
                                        colors: [
                                            toneColor.opacity(scheme == .dark ? 0.16 : 0.09),
                                            toneColor.opacity(scheme == .dark ? 0.04 : 0.02),
                                            Color.clear,
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                            }
                        }
                        .overlay {
                            shape.strokeBorder(
                                toneColor.opacity(hovering ? (scheme == .dark ? 0.56 : 0.44) : (scheme == .dark ? 0.30 : 0.24)),
                                lineWidth: hovering ? 1 : 0.75
                            )
                        }
                        .shadow(
                            color: DFPalette.glassAmbientShadow(scheme),
                            radius: hovering ? 8 : 5,
                            y: hovering ? 2.5 : 1.5
                        )
                        .contentShape(shape)
                }
                .buttonStyle(.dfPressScale)
                .onHover { hovering = $0 }
                .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
                .accessibilityLabel(cardAccessibilityLabel)

                if !updates.isUpdateInstallActive {
                    Button {
                        withMotion(DFMotion.snappy) {
                            updates.dismissUpdateCard()
                        }
                    } label: {
                        DFIcon(.x, size: 10.5, lineWidth: 2.0)
                            .foregroundStyle(dismissHovering ? Color.primary : DFPalette.secondaryText(scheme))
                            .frame(width: 22, height: 22)
                            .background(dismissHovering ? DFPalette.glassSidebarHover(scheme) : Color.clear, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { dismissHovering = $0 }
                    .padding(.top, DFSpace.xs + 1)
                    .padding(.trailing, DFSpace.xs + 1)
                    .accessibilityLabel("暂时隐藏更新提示")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, DFSpace.xs)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        switch updates.phase {
        case let .downloading(_, received, total):
            let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
            let percent = Int((fraction * 100).rounded())
            VStack(alignment: .leading, spacing: DFSpace.xs + 2) {
                HStack(spacing: DFSpace.xs + 2) {
                    iconBadge(.download, tint: DFPalette.accent)
                    Text("正在下载更新")
                        .font(DFType.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: DFSpace.xs)
                    Text("\(percent)%")
                        .font(DFType.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(DFPalette.accent)
                }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(DFPalette.accent)
                HStack(spacing: DFSpace.xs) {
                    Text("\(formatBytes(received)) / \(formatBytes(total))")
                        .font(DFType.tiny.monospacedDigit())
                        .dfSecondaryText()
                        .lineLimit(1)
                    Spacer(minLength: DFSpace.xs)
                    Text("详情")
                        .font(DFType.tiny.weight(.medium))
                        .foregroundStyle(DFPalette.accent)
                }
            }

        case .staging, .waitingForIdle, .launchingHelper:
            let title: String = switch updates.phase {
            case .staging: "正在校验安装包…"
            case .waitingForIdle: "等待空闲后安装…"
            case .launchingHelper: "正在重启安装…"
            default: "正在准备更新…"
            }
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.s) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(title)
                        .font(DFType.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text("完成后将自动重启 DeskFuse")
                    .font(DFType.tiny)
                    .dfSecondaryText()
                    .lineLimit(1)
            }

        case .failed where updates.lastFailureWasInstall:
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.xs + 2) {
                    iconBadge(.alert, tint: DFPalette.warning)
                    Text("更新未能完成")
                        .font(DFType.caption.weight(.semibold))
                        .foregroundStyle(DFPalette.warning)
                        .lineLimit(1)
                }
                .padding(.trailing, 20)

                HStack(spacing: DFSpace.xs) {
                    Text("点击查看原因并重试")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                    Spacer(minLength: DFSpace.xs)
                    DFIcon(.chevronRight, size: 11)
                        .dfSecondaryText()
                }
            }

        default:
            if let prompt = updates.activeUpdatePrompt {
                let badgeLabel: String = {
                    switch prompt.source {
                    case .github: "发现新版本"
                    case .lanOffer, .lanVersion: "局域网新版本"
                    }
                }()
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    HStack(spacing: DFSpace.xs + 2) {
                        iconBadge(.sparkle, tint: DFPalette.accent)
                        Text(badgeLabel)
                            .font(DFType.caption.weight(.semibold))
                            .foregroundStyle(DFPalette.accent)
                            .lineLimit(1)
                    }
                    .padding(.trailing, 20)

                    HStack(alignment: .firstTextBaseline, spacing: DFSpace.xs) {
                        Text(prompt.versionText)
                            .font(DFType.bodyMedium.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: DFSpace.xs)
                        DFIcon(.chevronRight, size: 11)
                            .dfSecondaryText()
                    }

                    Text(prompt.cardHeadline)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    private func iconBadge(_ icon: DFLucideIcon, tint: Color) -> some View {
        ZStack {
            Circle()
                .fill(tint.opacity(scheme == .dark ? 0.22 : 0.14))
            DFIcon(icon, size: 10.5, lineWidth: 2.0)
                .foregroundStyle(tint)
        }
        .frame(width: 18, height: 18)
    }

    private var cardAccessibilityLabel: String {
        switch updates.phase {
        case let .downloading(_, received, total):
            let pct = total > 0 ? Int((Double(received) / Double(total) * 100).rounded()) : 0
            return "正在下载更新 \(pct)%，点击查看详情"
        case .staging:
            return "正在校验更新安装包，点击查看详情"
        case .waitingForIdle:
            return "等待空闲后安装更新，点击查看详情"
        case .launchingHelper:
            return "正在重启安装更新"
        case .failed where updates.lastFailureWasInstall:
            return "更新未能完成，点击查看原因并重试"
        default:
            if let prompt = updates.activeUpdatePrompt {
                return "发现新版本 \(prompt.versionText)，点击查看更新内容"
            }
            return "软件更新"
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Compact update pill displayed in the collapsed window top bar when the sidebar is hidden.
struct CollapsedTopBarUpdatePill: View {
    @ObservedObject var updates: NativeUpdateModel
    let openSheet: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        if updates.shouldShowSidebarUpdateCard {
            Button(action: openSheet) {
                HStack(spacing: DFSpace.xs + 1) {
                    if case let .downloading(_, received, total) = updates.phase {
                        let pct = total > 0 ? Int((Double(received) / Double(total) * 100).rounded()) : 0
                        DFIcon(.download, size: 11.5, lineWidth: 2.0)
                            .foregroundStyle(DFPalette.accent)
                        Text("更新 \(pct)%")
                            .font(DFType.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(DFPalette.accent)
                    } else if updates.isUpdateInstallActive {
                        ProgressView()
                            .controlSize(.mini)
                        Text("更新中…")
                            .font(DFType.caption.weight(.semibold))
                            .foregroundStyle(DFPalette.accent)
                    } else if case .failed = updates.phase, updates.lastFailureWasInstall {
                        DFIcon(.alert, size: 11.5, lineWidth: 2.0)
                            .foregroundStyle(DFPalette.warning)
                        Text("更新失败")
                            .font(DFType.caption.weight(.semibold))
                            .foregroundStyle(DFPalette.warning)
                    } else if let prompt = updates.activeUpdatePrompt {
                        DFIcon(.sparkle, size: 11.5, lineWidth: 2.0)
                            .foregroundStyle(DFPalette.accent)
                        Text("新版 \(prompt.versionText)")
                            .font(DFType.caption.weight(.semibold))
                            .foregroundStyle(DFPalette.accent)
                    }
                }
                .padding(.horizontal, DFSpace.s + 2)
                .frame(height: DFMetrics.compactControlHeight)
                .background(
                    (isFailed ? DFPalette.warning : DFPalette.accent)
                        .opacity(hovering ? (scheme == .dark ? 0.24 : 0.16) : (scheme == .dark ? 0.16 : 0.10)),
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .strokeBorder(
                            (isFailed ? DFPalette.warning : DFPalette.accent).opacity(scheme == .dark ? 0.36 : 0.26),
                            lineWidth: DFMetrics.hairline
                        )
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel("查看软件更新")
        }
    }

    private var isFailed: Bool {
        if case .failed = updates.phase, updates.lastFailureWasInstall {
            return true
        }
        return false
    }
}

/// Modal sheet displaying parsed release notes for the available update
/// and driving DeskFuse's standard verified update installation flow.
struct UpdateReleaseSheet: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var updates: NativeUpdateModel
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var prompt: NativeUpdateModel.UpdatePrompt? {
        updates.sheetUpdatePrompt
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            DFDivider()
            contentBody
            DFDivider()
            footer
        }
        .frame(width: 540)
        .frame(minHeight: 420, maxHeight: 580)
        .background(DFPalette.surface(scheme))
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: DFSpace.m) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                DFPalette.accent.opacity(scheme == .dark ? 0.22 : 0.12),
                                Color.clear,
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 28
                        )
                    )
                    .frame(width: 52, height: 52)
                DeskFuseBrandMark(size: 38)
            }

            VStack(alignment: .leading, spacing: DFSpace.xs) {
                Text(headerTitle)
                    .font(DFType.title)
                    .foregroundStyle(.primary)

                if let prompt {
                    HStack(spacing: DFSpace.xs + 2) {
                        Text("v\(updates.currentRelease?.version ?? DeskFuseSupport.version)")
                            .font(DFType.mono)
                            .dfSecondaryText()
                        DFIcon(.arrowRight, size: 11)
                            .dfSecondaryText()
                        Text(prompt.versionText)
                            .font(DFType.monoStrong)
                            .foregroundStyle(DFPalette.accent)
                            .padding(.horizontal, DFSpace.xs + 3)
                            .padding(.vertical, 2)
                            .background(DFPalette.accentSoft, in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                    }

                    if let meta = metadataLine(for: prompt) {
                        Text(meta)
                            .font(DFType.caption)
                            .dfSecondaryText()
                            .lineLimit(1)
                    }
                } else {
                    Text("当前版本 \(updates.currentVersionLabel)")
                        .font(DFType.detail)
                        .dfSecondaryText()
                }
            }

            Spacer(minLength: DFSpace.s)

            Button { close() } label: {
                DFIcon(.x, size: 14)
            }
            .buttonStyle(.dfIcon)
            .disabled(updates.phase == .launchingHelper)
            .accessibilityLabel("关闭更新窗口")
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.vertical, DFSpace.m + 2)
    }

    private var headerTitle: String {
        switch updates.phase {
        case .downloading, .staging, .waitingForIdle, .launchingHelper:
            return "正在更新 DeskFuse"
        case .failed:
            return "更新未能完成"
        default:
            if let prompt, case .lanOffer = prompt.source {
                return "发现局域网新版本"
            }
            if let prompt, case .lanVersion = prompt.source {
                return "发现局域网新版本"
            }
            return "发现新版本"
        }
    }

    private func metadataLine(for prompt: NativeUpdateModel.UpdatePrompt) -> String? {
        var parts: [String] = []
        if let date = prompt.releaseNotes.publishedDate, !date.isEmpty {
            parts.append(date)
        }
        if let size = prompt.packageSize, size > 0 {
            parts.append(formatBytes(size))
        }
        parts.append(prompt.sourceLabel)
        if prompt.release.buildNumber > 0 {
            parts.append("Build \(prompt.release.buildNumber)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Body

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            if case let .failed(reason) = updates.phase {
                DFNotice(
                    tone: .warning,
                    title: "安装未完成",
                    message: reason
                )
            } else if let prompt, prompt.isManualDownloadOnly {
                DFNotice(
                    tone: .warning,
                    title: "当前安装位置不支持自动替换",
                    message: manualInstallHint
                )
            }

            if updates.isUpdateInstallActive {
                activeProgressCard
            }

            releaseNotesSection
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.vertical, DFSpace.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var manualInstallHint: String {
        if updates.channel != .github {
            return "当前为\(updates.channel.displayTitle)，暂不自动替换公开版本，可前往发行说明页下载。"
        }
        if updates.isRunningFromDiskImage {
            return "请先将 DeskFuse 拖入“应用程序”目录后再执行自动更新。"
        }
        return "仅当 DeskFuse 位于“应用程序”目录时支持自动安装替换。"
    }

    @ViewBuilder
    private var activeProgressCard: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            switch updates.phase {
            case let .downloading(source, received, total):
                let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
                let percent = Int((fraction * 100).rounded())
                HStack(spacing: DFSpace.s) {
                    Text("正在从 \(source) 下载安装包…")
                        .font(DFType.bodyMedium)
                    Spacer()
                    Text("\(formatBytes(received)) / \(formatBytes(total)) · \(percent)%")
                        .font(DFType.caption.monospacedDigit())
                        .dfSecondaryText()
                }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(DFPalette.accent)
                Text("下载完成后会自动校验 SHA-256 与代码签名，校验通过后由更新助手安全替换。")
                    .font(DFType.caption)
                    .dfSecondaryText()

            case .staging:
                HStack(spacing: DFSpace.m) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在校验安装包签名与完整性…")
                            .font(DFType.bodyMedium)
                        Text("正在解压并核验版本清单、SHA-256 与签名身份，随后准备外部更新助手。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                }

            case .waitingForIdle:
                HStack(spacing: DFSpace.m) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("等待当前传输或共享结束后安装…")
                            .font(DFType.bodyMedium)
                        Text("当前活跃操作完成后，DeskFuse 会自动重启并替换到新版本。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                }

            case .launchingHelper:
                HStack(spacing: DFSpace.m) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在退出并启动外部更新安装器…")
                            .font(DFType.bodyMedium)
                        Text("替换完成后将自动启动新版本；如果启动自检未通过，会自动回滚到当前版本。")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                }

            default:
                EmptyView()
            }
        }
        .padding(DFSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DFPalette.glassStageFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.accent.opacity(scheme == .dark ? 0.30 : 0.22), lineWidth: 0.75)
        }
    }

    private var releaseNotesSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            DFSectionLabel("更新内容", icon: .sparkle)

            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.s + 2) {
                    if let prompt, !prompt.releaseNotes.isEmpty {
                        if let headline = prompt.releaseNotes.headline, !headline.isEmpty {
                            Text(headline)
                                .font(DFType.bodyMedium.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(Array(prompt.releaseNotes.blocks.enumerated()), id: \.offset) { index, block in
                            releaseNoteBlockView(block, isFirst: index == 0)
                        }
                    } else if let prompt {
                        emptyNotesView(for: prompt)
                    } else {
                        Text("当前没有待安装的更新。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DFSpace.m + 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DFPalette.glassStageFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func releaseNoteBlockView(_ block: ParsedReleaseNotes.Block, isFirst: Bool) -> some View {
        switch block {
        case let .heading(title):
            Text(title)
                .font(DFType.section)
                .foregroundStyle(.primary)
                .padding(.top, isFirst ? 0 : DFSpace.xs)

        case let .bullet(text):
            HStack(alignment: .top, spacing: DFSpace.s) {
                Circle()
                    .fill(DFPalette.accent)
                    .frame(width: 5, height: 5)
                    .padding(.top, 6)
                markdownText(text)
                    .font(DFType.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case let .quote(text):
            HStack(alignment: .top, spacing: DFSpace.s) {
                RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                    .fill(DFPalette.accent.opacity(0.45))
                    .frame(width: 2.5)
                markdownText(text)
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, DFSpace.xxs)

        case let .paragraph(text):
            markdownText(text)
                .font(DFType.body)
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func emptyNotesView(for prompt: NativeUpdateModel.UpdatePrompt) -> some View {
        switch prompt.source {
        case let .lanOffer(peer):
            Text("来自已连接设备「\(peer.peerName)」的局域网新版本 \(prompt.versionText)。点击下方按钮即可直接通过局域网高速传输，经签名与 SHA-256 校验后自动替换安装。")
                .font(DFType.detail)
                .dfSecondaryText()
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case let .lanVersion(_, peerName, _):
            Text("已连接设备「\(peerName)」运行更新版本 \(prompt.versionText)。点击下方按钮将向对方请求更新包，传输并校验通过后自动替换安装。")
                .font(DFType.detail)
                .dfSecondaryText()
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case .github:
            Text("该版本暂无 macOS 专项更新说明，可点击左下角「完整发行说明」在浏览器中查看本次发布的全部变更。")
                .font(DFType.detail)
                .dfSecondaryText()
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func markdownText(_ raw: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(raw)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: DFSpace.s) {
            if let url = prompt?.releasePageURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    HStack(spacing: DFSpace.xs) {
                        Text("完整发行说明")
                        DFIcon(.external, size: 12)
                    }
                }
                .buttonStyle(.df(.plain, compact: true))
            }

            Spacer(minLength: DFSpace.s)

            footerActions
        }
        .padding(.horizontal, DFSpace.l)
        .padding(.vertical, DFSpace.m)
    }

    @ViewBuilder
    private var footerActions: some View {
        if updates.phase == .staging || updates.phase == .launchingHelper {
            DFStatusPill(
                text: updates.phase == .launchingHelper ? "正在重启安装…" : "正在校验安装包…",
                tone: .accent
            )
        } else if case .downloading = updates.phase {
            Button("取消更新") { updates.cancelActiveUpdate() }
                .buttonStyle(.df(.secondary))
            Button("后台继续") { close() }
                .buttonStyle(.df(.primary))
        } else if updates.phase == .waitingForIdle {
            Button("取消更新") { updates.cancelActiveUpdate() }
                .buttonStyle(.df(.secondary))
            Button("后台继续") { close() }
                .buttonStyle(.df(.primary))
        } else if case .failed = updates.phase {
            Button("关闭") { close() }
                .buttonStyle(.df(.secondary))
            if let prompt, prompt.canStartDirectInstall {
                Button("重试更新") { updates.startPromptedUpdate() }
                    .buttonStyle(.df(.primary))
            } else if let url = prompt?.releasePageURL {
                Button("前往下载") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.df(.primary))
            }
        } else if let prompt {
            Button("稍后再说") { close() }
                .buttonStyle(.df(.secondary))
            if prompt.canStartDirectInstall {
                Button(primaryActionTitle(for: prompt)) {
                    updates.startPromptedUpdate()
                }
                .buttonStyle(.df(.primary))
                .disabled(updates.isBusy)
            } else if let url = prompt.releasePageURL {
                Button("前往下载") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.df(.primary))
            }
        } else {
            Button("关闭") { close() }
                .buttonStyle(.df(.secondary))
        }
    }

    private func primaryActionTitle(for prompt: NativeUpdateModel.UpdatePrompt) -> String {
        switch prompt.source {
        case .github:
            return "立即更新"
        case .lanOffer, .lanVersion:
            return "从局域网更新"
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
