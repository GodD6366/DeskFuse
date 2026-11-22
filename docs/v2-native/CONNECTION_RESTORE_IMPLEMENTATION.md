# 连接位置与启动恢复

设备页现可记住已配对设备的连接位置、传输方式、网络中断自动恢复选择，以及独立的“启动时恢复这台设备的连接”选择。启动恢复默认关闭；旧 preferences.json 缺少这些字段时保持关闭。新连接的默认自动恢复选择与 TCP/QUIC/自动传输选择也写入现有设置库。

保存位置只包含 host/port、Bonjour main 服务名/域或本机监听地址/端口，以及目标 peer 的完整 DeviceID 索引。Bonjour 接口不跨重启复用；重连按当前选择的网卡重新验证。位置提示不包含 pin、输入租约、音频同意、剪贴板/文件接收或远端规则授权，不能使未配对设备自动成为可信设备。

App 启动完成历史库和工作流打开后，仅在存在用户显式开启的启动恢复项时初始化设备协调器。协调器先读取当前可信 peer 列表，仅恢复仍可信且开启启动恢复的最多 8 个目标。每次 main 连接仍走 NativeMainNode 的 pin 和双 Ready 校验。目标离线、端口占用或所选网卡消失时，使用既有状态和错误入口；不会降级成未认证连接，也不会恢复之前的业务权限。

未开启启动恢复的设备仍显示在已保存设备中；“使用上次连接”可复用保存的位置，无需再次输入地址和端口。解除配对成功后同时删除其连接位置，失败时保留设置以供重试。设置写入仍走原子 preferences writer，保存失败显示在设备页。

实现位置：NativePeerConnectionPreference、NativePreferences、DevicesPeerSession、DevicesModel、DevicesView、AppRuntime.start。

验证：`swift build --package-path native/macos --product DeskFuseNativeApp` 与 `swift build --package-path native/macos --build-tests` 通过；后者只编译测试目标。本批未运行测试、App、网络、helper、权限请求或真实设置库。重启恢复、双 Mac 服务发现、IPv6/link-local、监听端口占用和睡眠重连仍需人工验收。
