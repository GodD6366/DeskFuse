import Foundation

/// 开发者验收界面（HID 地址、控件表、Divert 接管、传输细节）默认完全不渲染。
/// 只有以 `--developer` 启动的开发构建才会出现这些入口，普通用户看不到。
enum DFDeveloper {
    static let enabled = CommandLine.arguments.contains("--developer") ||
        CommandLine.arguments.contains("--ui-gallery")
}
