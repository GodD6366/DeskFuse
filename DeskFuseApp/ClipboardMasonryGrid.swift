import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Multi-column waterfall grid matching v1 `ClipboardMasonryGrid`: each card takes
/// its natural height and flows into the shortest column, with real async image
/// thumbnails and hover quick actions.
struct ClipboardMasonryGrid<Card: View>: View {
    let entries: [HistoryEntry]
    let columnCount: Int
    @ViewBuilder let card: (HistoryEntry) -> Card

    var body: some View {
        let columns = HistoryMasonryLayout.columns(for: entries, columnCount: columnCount)
        HStack(alignment: .top, spacing: 10) {
            ForEach(columns.indices, id: \.self) { index in
                LazyVStack(spacing: 10) {
                    ForEach(columns[index], id: \.id) { entry in
                        card(entry)
                            .id(entry.id)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Natural-height waterfall card matching v1 `ClipboardHistoryCard`.
struct ClipboardMasonryCard: View {
    let entry: HistoryEntry
    let selected: Bool
    let session: HistorySession?
    var selectionMode: Bool = false
    var order: Int? = nil
    var shortcutIndex: Int? = nil
    var showShortcut: Bool = false
    let onSelect: () -> Void
    var onPaste: (() -> Void)? = nil
    let onCopy: () -> Void
    let onDelete: () -> Void

    @State private var thumbnail: NSImage?
    @State private var loadingThumbnail = false
    @State private var hovering = false
    @State private var hoveringActions = false
    @Environment(\.colorScheme) private var scheme

    private static let maxImageHeight: CGFloat = 192

    private var cardKind: HistoryCardKind { HistoryCardKind.classify(entry) }
    private var tint: Color { DFPalette.clipTint(cardKind.paletteKey, scheme) }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
        let visuallySelected = selectionMode ? order != nil : selected
        VStack(alignment: .leading, spacing: 0) {
            if let customTitle {
                HStack(spacing: DFSpace.xs) {
                    Text(customTitle)
                        .font(DFType.caption.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(visuallySelected ? DFPalette.systemAccent : Color.primary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DFPalette.glassBlockSubtle(scheme))
                DFGlassDivider()
            }

            VStack(alignment: .leading, spacing: 7) {
                cardContent
                footer
            }
            .padding(10)
            .padding(.trailing, selectionMode ? 20 : 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(alignment: .bottomTrailing) { sourceAppWatermark }
        .dfGlassBlock(cornerRadius: DFRadius.block, hovering: hovering)
        .overlay {
            if visuallySelected { cardShape.fill(DFPalette.accentSoft).allowsHitTesting(false) }
            if selected {
                cardShape.strokeBorder(DFPalette.accent, lineWidth: DFMetrics.selectionStroke)
                    .allowsHitTesting(false)
            }
        }
        .offset(y: hovering && !visuallySelected ? -1 : 0)
        .animation(DFMotion.snappy, value: visuallySelected)
        .contentShape(cardShape)
        .onTapGesture(perform: onSelect)
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            guard !selectionMode else { return }
            onPaste?()
        })
        .onHover { over in withMotion(DFMotion.snappy) { hovering = over } }
        .overlay(alignment: .topTrailing) {
            if selectionMode {
                ClipboardSelectionIndicator(order: order)
                    .padding(8)
                    .allowsHitTesting(false)
            } else {
                hoverActions
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(HistoryDisplay.title(entry))
        .accessibilityAddTraits(visuallySelected ? .isSelected : [])
        .task(id: "\(entry.id.uuidString)-\(entry.availability)") {
            guard cardKind == .image, entry.availability == .local, let session else { return }
            if let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 480) {
                thumbnail = cached
                return
            }
            loadingThumbnail = true
            let loaded = await HistoryThumbnailCache.shared.thumbnail(for: entry.id, session: session, maxPixelSize: 480)
            guard !Task.isCancelled else { return }
            loadingThumbnail = false
            thumbnail = loaded
        }
    }

    /// Bottom-right source application icon watermark matching v1 `ClipboardHistoryCard`:
    /// tilted 45° left with roughly a quarter clipped by the card corner.
    @ViewBuilder private var sourceAppWatermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .rotationEffect(.degrees(-45))
                .offset(x: 24, y: 24)
                .opacity(cardKind == .code ? 0.04 : DFOpacity.watermark)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var cardContent: some View {
        switch cardKind {
        case .image:
            ClipboardThumbnailFrame(
                image: thumbnail,
                loading: loadingThumbnail,
                maxHeight: Self.maxImageHeight,
                unavailableText: entry.availability == .local ? "图片不可用" : "待获取图片"
            )
        case .code:
            Text(entry.preview.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(DFType.mono)
                .lineSpacing(2)
                .lineLimit(4)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DFPalette.glassBlockSubtle(scheme),
                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                )
        case .link:
            let parts = HistoryCardKind.linkParts(in: entry.preview)
            HStack(alignment: .top, spacing: DFSpace.s) {
                DFIcon(.link, size: 14)
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(scheme == .dark ? 0.18 : DFOpacity.soft), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(parts?.host ?? HistoryDisplay.title(entry))
                        .font(DFType.bodyMedium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let path = parts?.path, !path.isEmpty {
                        Text(path)
                            .font(DFType.caption)
                            .dfSecondaryText()
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .rich, .text, .file:
            Text(previewBody)
                .font(DFType.body)
                .lineSpacing(3)
                .lineLimit(4)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var previewBody: String {
        let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? HistoryDisplay.title(entry) : trimmed
    }

    private var footer: some View {
        HStack(spacing: 5) {
            DFIcon(HistoryDisplay.icon(HistoryDisplay.kind(entry)), size: 11)
                .foregroundStyle(tint)
            Text(HistoryMasonryLayout.relativeChineseTime(milliseconds: entry.lastUsedMilliseconds))
                .monospacedDigit()
            Spacer(minLength: 0)
            if entry.favorite {
                DFIcon(.star, size: 10, filled: true)
                    .foregroundStyle(DFPalette.warning)
            }
            if let recognized = entry.recognizedPreview, !recognized.isEmpty {
                DFIcon(.viewfinder, size: 11)
                    .foregroundStyle(DFPalette.success)
            }
            if entry.availability != .local {
                DFIcon(.download, size: 11)
            }
            if !selectionMode, showShortcut, let shortcutIndex, shortcutIndex < 9 {
                Text("⌘ \(shortcutIndex + 1)")
                    .font(DFType.caption)
                    .monospacedDigit()
                    .foregroundStyle(DFPalette.accent)
            }
        }
        .font(DFType.caption)
        .dfSecondaryText()
    }

    @ViewBuilder private var hoverActions: some View {
        if hovering || hoveringActions {
            HStack(spacing: 6) {
                ClipboardHoverActionButton(icon: .copy, help: "复制", confirmCheckmark: true, action: onCopy)
                    .disabled(entry.availability != .local)
                ClipboardHoverActionButton(icon: .trash, help: "删除", confirmCheckmark: false, action: onDelete)
            }
            .padding(6)
            .transition(.opacity)
            .onHover { over in withMotion(DFMotion.snappy) { hoveringActions = over } }
        }
    }
}

/// Shared image thumbnail container with subtle checkerboard for transparent PNGs.
struct ClipboardThumbnailFrame: View {
    let image: NSImage?
    let loading: Bool
    let maxHeight: CGFloat
    let unavailableText: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let image {
                ZStack {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .fill(DFPalette.control(scheme))
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: maxHeight)
                }
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .strokeBorder(DFPalette.border, lineWidth: DFMetrics.hairline)
                }
            } else if loading {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(DFPalette.control(scheme))
                    .frame(maxWidth: .infinity)
                    .frame(height: min(116, maxHeight))
                    .overlay { ProgressView().controlSize(.small) }
            } else {
                VStack(spacing: DFSpace.xs) {
                    DFIcon(.photo, size: 22, lineWidth: 1.4).dfSecondaryText()
                    Text(unavailableText).font(DFType.caption).dfSecondaryText()
                }
                .frame(maxWidth: .infinity)
                .frame(height: min(104, maxHeight))
                .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
            }
        }
    }
}

private struct ClipboardHoverActionButton: View {
    let icon: DFLucideIcon
    let help: String
    let confirmCheckmark: Bool
    let action: () -> Void
    @State private var confirmed = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button {
            action()
            if confirmCheckmark {
                confirmed = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1100))
                    confirmed = false
                }
            }
        } label: {
            DFIcon(confirmed ? .check : icon, size: 12, lineWidth: 1.9)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(confirmed ? DFPalette.systemAccent : (enabled ? Color.primary : DFPalette.secondaryText(scheme)))
        .background(DFPalette.glassSelectedBlockFill(scheme), in: Circle())
        .overlay { Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75) }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1.5)
        .accessibilityLabel(help)
    }
}

struct ClipboardSelectionIndicator: View {
    let order: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Circle()
                .fill(order != nil ? DFPalette.systemAccent : DFPalette.glassBlockFill(scheme))
            if let order {
                Text(String(order))
                    .font(DFType.tiny.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(Color.white)
            } else {
                Circle()
                    .strokeBorder(DFPalette.line(scheme), lineWidth: 1.25)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}
