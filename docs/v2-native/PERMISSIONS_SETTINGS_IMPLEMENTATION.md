# 设置中的权限状态

设置窗口集中展示辅助功能、输入监控、输入投递和麦克风状态，并显示 Secure Event Input 阻断原因。每项有对应系统设置入口；未决定的麦克风权限只能由用户点击按钮请求。权限检查不会启动设备探测、输入捕获、输入投递或音频采集。

状态使用既有 MacInputEnvironment 和 NativeAudioCapture preflight。在设置视图挂载时每两秒刷新，离开后取消任务，不增加后台常驻轮询。无法打开系统设置时给出明确文案与手动入口；权限问题保留反馈按钮。权限可用不代表已开启对端接收或控制。

验证：`swift build --package-path native/macos --product DeskFuseNativeApp` 通过。未运行 App、测试、权限请求、输入或麦克风。系统设置实际跳转、TCC 状态变化与重新启动后的恢复需要人工验收。
