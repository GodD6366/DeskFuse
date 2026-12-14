import AppKit
import DeskFuseAppSupport
import QuickLookThumbnailing
import SwiftUI

/// Only the shelf the user interacted with (or its own preview) receives Space.
final class FileShelfPanel: NSPanel {
    var onSpace: (() -> Void)?
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let action = event.keyCode == 49 ? onSpace : (event.keyCode == 53 ? onEscape : nil) {
            if !event.isARepeat { action() }
            return
        }
        super.sendEvent(event)
    }
}

struct FileShelfThumbnail: View {
    let entry: NativeFileShelf.Entry
    let size: CGFloat
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: NSImage?

    var body: some View {
        Image(nsImage: thumbnail ?? NSWorkspace.shared.icon(forFile: entry.url.path))
            .resizable().scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: DFRadius.small))
            .frame(width: size, height: size)
            .opacity(entry.isAvailable ? 1 : 0.5)
            .task(id: entry.isAvailable) {
                thumbnail = nil
                guard entry.isAvailable else { return }
                let image = await Self.load(entry.url, size: size, scale: scale)
                if !Task.isCancelled { thumbnail = image }
            }
    }

    static func load(_ url: URL, size: CGFloat, scale: CGFloat) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: size, height: size), scale: scale,
            representationTypes: [.thumbnail, .lowQualityThumbnail]
        )
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
    }
}
