# 音频组件 App 管理入口

应用菜单及状态菜单“虚拟麦克风组件…”复用同一份 `v2-audio.py`，不另建安装器。开发包包含工具、固定 LaunchDaemon plist 与生命周期说明；broker 和 HAL 来源必须由用户显式选择已签名产物。只读 status/plan 运行于后台线程，双管道并行读取并各限制 2 MiB，不阻塞主线程或无限累积输出。

安装必须先完成真实工具预检、确认来源和 activate 选项未改变，并用 Security.framework 检查当前 App 满足 broker 的 App requirement。普通 ad-hoc 开发包不能通过生产 requirement。卸载、回退和 recover 仍由工具验证 receipt、journal 与目标身份，不能绕过工具限制。

写操作经确认后先关闭 AppRuntime，等待输入线程、HID helper、网络业务、工作流和历史库释放；关闭成功才调用 macOS 管理员授权对话框执行同一工具。App 不读取管理员密码，不调用 sudo。默认不带 apply；用户显式选择后才重启 coreaudiod。维护期间业务窗口和退出被阻止；完成或拒绝授权后创建新的 runtime，业务授权不继承。事务不因 UI Task 取消而被强杀，工具自身负责恢复和 journal。

需要本机可用的 `/usr/bin/python3`；缺失时显示检查失败，不伪造可用状态。工具 status 仅证明文件/receipt 状态，App 不把它当成 HAL 已加载、broker 已通信或系统音频已验收。系统组件日志和固定路径见 AUDIO_INSTALL_LIFECYCLE.md。

本批执行 `swift build --package-path native/macos --product DeskFuseNativeApp` 通过。未运行 App、工具、管理员授权、安装/卸载、launchctl、coreaudiod、helper、音频设备或测试。
