import AppKit
import DeskFuseCore

/// 自动档只在本地选择串流上限，连接时先发兼容档，等对端确认后再启用 4K。
@MainActor
protocol RemoteResolutionModel: AnyObject {
    var manualQuality: RemoteQualityPreset? { get set }
    var supports4K: Bool { get set }
}

extension RemoteResolutionModel {
    var effectiveQuality: RemoteQualityPreset {
        if let manualQuality, manualQuality != .uhd || supports4K { return manualQuality }
        return supports4K ? .uhd : .ultra
    }

    func selectQuality(_ selection: RemoteQualityPreset?) -> RemoteQualityPreset? {
        guard selection != .uhd || supports4K else { return nil }
        let previous = effectiveQuality
        manualQuality = selection
        return previous == effectiveQuality ? nil : effectiveQuality
    }

    /// 画面尺寸、窗口列表、权限更新也会回传能力，避免反复重配编码器。
    func updateResolutionSupport(_ supported: Bool) -> RemoteQualityPreset? {
        let previous = effectiveQuality
        if supports4K != supported { supports4K = supported }
        if !supported, manualQuality == .uhd { manualQuality = nil }
        return previous == effectiveQuality ? nil : effectiveQuality
    }
}

@MainActor
private final class DesktopMenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke(_ sender: NSMenuItem) { run() }
}

@MainActor
extension NSMenu {
    @discardableResult
    func desktopAction(_ title: String, icon: String? = nil, checked: Bool = false, enabled: Bool = true,
                       action: @escaping () -> Void) -> NSMenuItem {
        let handler = DesktopMenuAction(action)
        let item = addItem(withTitle: title, action: #selector(DesktopMenuAction.invoke(_:)), keyEquivalent: "")
        item.target = handler
        item.representedObject = handler
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        return item
    }

    func desktopSubmenu(_ title: String, icon: String) -> NSMenu {
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        let item = addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        item.submenu = child
        return child
    }

    func addResolutionOptions(model: any RemoteResolutionModel, pixels: CGSize,
                              select: @escaping (RemoteQualityPreset?) -> Void) {
        let hasFrame = pixels.width > 0 && pixels.height > 0
        if hasFrame {
            addItem(withTitle: "当前  \(Int(pixels.width)) × \(Int(pixels.height))",
                    action: nil, keyEquivalent: "").isEnabled = false
            addItem(.separator())
        }
        for preset in RemoteQualityPreset.allCases {
            let available = preset != .uhd || model.supports4K
            // 首帧前用圆点标出协商上限，收到画面后只显示实际像素和用户选中的档位。
            let pending = !hasFrame && model.manualQuality == nil && model.effectiveQuality == preset
            let item = desktopAction(preset.title, checked: pending || model.manualQuality == preset, enabled: available) {
                guard preset != .uhd || model.supports4K else { return }
                select(preset)
            }
            if pending {
                item.onStateImage = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "当前分辨率上限")
            }
        }
        desktopAction("自动（优先高分辨率）", checked: model.manualQuality == nil) { select(nil) }
    }
}
