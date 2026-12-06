import Foundation

/// 开发者验收界面（HID 地址、控件表、Divert 接管、传输细节）默认完全不渲染。
/// 只有以 `--developer` 启动的开发构建才会出现这些入口，普通用户看不到。
enum DFDeveloper {
    static let enabled = CommandLine.arguments.contains("--developer") ||
        CommandLine.arguments.contains("--ui-gallery")

    /// `--ui-gallery` 用 `NSView.cacheDisplay` 截图。`NSGlassEffectView` 下的 `cacheDisplay` 会把 SwiftUI
    /// 语义色（`Color.primary` / `.primary` / `Color.secondary`）按浅色外观重绘，深色截图因此出现黑字压黑底；
    /// 屏幕上的真实渲染不受影响。画廊窗口因此不套原生玻璃，由 SwiftUI 自带的 `dfGlassWindowChrome()`
    /// 垫层呈现同一套底色。
    static let galleryCapture = CommandLine.arguments.contains("--ui-gallery")
}
