# 原生音频执行管线

2026-11-22：`NativeAudioPipeline` 已接真实 CoreAudio capture 和 Opus codec，并接收注入的渲染设备与网络发送器。当前只完成完整包编译，未运行麦克风、编解码、网络、共享内存、App 或测试。

- 构造不启动硬件。`bind`、本机 `setEnabled` / `setPeerAllowed`、`prepareCapture` / `preparePlayback`、`activate` 是分开的入口。prepare 固定参数和随机媒体 ID，activate 必须匹配当前 main binding 与媒体 ID，且在 3 秒协商期限内。
- capture、playback 独立拥有 codec 和设备。非实时 actor 上每 2 ms 调度，采集每次最多补 4 帧，播放使用单调绝对期限；抖动缓冲处理迟到和重同步，避免停顿后无界追赶。
- 网络发送由独立 worker 处理，队列受协商包数、字节和延迟约束，不阻塞本地渲染。发送器必须在最后一次 await 后、入网络队列前复核 `NativeAudioTransmission.isAdmitted`。撤权即时使旧发送 gate 失效，旧发送错误不会关闭新会话。
- `stop` 分方向关闭；正常播放停止保留原有淡出阶段。`suspend`、main 丢失、权限撤回、无采集帧超过 1.5 秒或显式 `close` 立即释放设备和 codec。恢复需要重新绑定与显式协商。
- PLC 是本机生成内容，不再延长远端媒体活动计时。超过协商期限的迟到确认不会激活设备。

接入责任：应用持有管线并在退出时 `close`；睡眠/锁屏/main 关闭时调用 `suspend`；transport 回调提供当前 `AudioPeerSession`；渲染设备的 open/close 必须管理同一个资源并支持失败清理。权限弹窗仍只能由显式用户操作发起。

新增 `NativeAudioEnvironmentObserver`，显式 start 后观察睡眠、用户会话失活、锁屏、输入设备列表/默认设备及麦克风权限变化；只有失效通知，不会自动恢复采集。调用者必须 stop 释放通知和 CoreAudio listener，通知需要接到管线 suspend。完整包增量构建通过，未注册或运行这些观察器。

目前尚未接入主会话控制消息、设备窗口或虚拟麦克风 broker。此批不是端到端音频可用结论；源/接收 `AudioSessionState.integration` 仍是构造时的能力快照，实际设备状态应由管线及设备检查，不能把它当作动态硬件探测。

## 主会话与 App 接线

`NativeAudioConnection` 已接 Control 请求/响应与媒体管线，两个方向的本地开关默认关闭；保存配对和连接并不授权麦克风。精确匹配请求后才 arm 媒体并 activate。回调各用有界串行队列，迟到响应/取消/重连不作用于新 run；媒体接收保留原到达时间。pipeline 失败、主会话关闭、设备/权限/睡眠/锁屏失效同步停止相应方向，资源关闭由 App 退出等待。

设备窗口新增麦克风输入选择、显式权限请求、发送/接收/停止/静音及错误状态。接收使用 broker-backed `NativeVirtualMicrophonePublisher`，broker 不存在/签名配置缺失会明确失败；不会安装、启动服务或调整系统音频设置。开发 App 增加麦克风用途说明。

音频授权的 `AudioPeerSession` 已保留完整 Control UUID，64 位派生 ID 仅供兼容索引，跨主绑定 grant 不能因前 8 字节碰撞被复用。当前仅编译，无真实系统权限或端到端结果。

静音边界：NativeAudioCapture 在构造时固定初始静音，start 不覆盖运行前用户选择；切换静音清空旧采集队列，pipeline 清空待发队列。仍无法撤回已进入系统网络队列的包。仅编译。
