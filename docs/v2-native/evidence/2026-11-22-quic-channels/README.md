# Phase 0A：QUIC 多流与 Datagram

日期：2026-11-22。结论：**三个活跃双向探针流、1MiB Bulk 和 Datagram 的真实单机收发通过**；49 个 Swift 测试、6 个输入场景和 12 个身份网络项回归通过。没有输入延迟或双机互操作结果，也没有冻结协议。

## 复现与环境

```bash
./interop/run-native-auth-poc.py --quic-channels
# 或只运行新增探针
swift run --package-path native/macos --configuration release deskfuse-quic-channels-poc
```

本批基线 `823fad3`，收集时尚未提交，精确源码见 [哈希](source-sha256.json) 与 [结束时校验](source-verification.json)。arm64 / macOS 27.3 / Xcode 27.2 / SDK 27.2 / Swift 6.4.2，部署声明仍为 macOS 15。监听 loopback 临时端口，结束后关闭，不修改 v1、用户 Keychain 或系统输入。

## 原始证据

- [环境](environment.txt) / [范围摘要](summary.json)
- [Swift 测试](swift-test.log)
- [输入报告](input-report.json) / [构建](input-build.log)
- [身份网络报告](network-report.json) / [构建](network-build.log)
- [QUIC 多流/Datagram 报告](quic-channels-report.json) / [构建](quic-channels-build.log)
- [修复前 actor 崩溃摘录](actor-failure-excerpt.json)：只保留本探针异常和相关符号，不包含机器标识、寄存器或完整 crash report。

两端实际协商 TLS 1.3、`deskfuse/2`，双向证书检查各一次。三个探针流分别发送 64B、128B 和 1MiB；本机 active stream IDs 为 4、8、12，两端一致。每个 stream 同时最多一笔 <=32KiB write，按 `contentProcessed` 继续，接收端逐字节核对后回显。Datagram 明确通过 metadata 的 flow type 路由，载荷也逐字节核对。

本机配置 `max_datagram_frame_size=1100`，实际 `usable_datagram_frame_size=1097`。生产代码必须取协商可用上限，不能假设配置值就是可发送的 payload 长度。

探针角色/长度前缀仅用于测 API，不是 Control/InputControl/Data 的正式编解码，也没有输入设备或 1000Hz 测量。1MiB 数据完整回显不等于已验收并发文件传输、背压策略或吞吐预算。

## 首个失败与原因

首个运行失败为“未知探针 stream role”。入站 flow 的 Swift `connection.parameters` 中 `isDatagram` 不能可靠反映实际类型，Datagram 误入 stream 解析器。公开 Network C API 的 `nw_quic_get_stream_type(metadata)` 可取得明确类型，而当前 Swift overlay 未暴露该字段。现通过 Swift 调用这一公开 C API，不使用私有桥接、不提高最低系统，也没有关闭 Datagram 来规避问题。TLS 配置/验证继续复用同一实现。

迁移 C 回调的首轮运行随后出现 `SIGTRAP`：非 Sendable 的 C block 从 `@MainActor` 作用域继承隔离，在网络队列进入时触发 `_dispatch_assert_queue_fail`。已显式标记所有异步 C 回调 `@Sendable`，在回调中将错误/字节/context 状态转为不可变值，再进入 MainActor；既有连接以 owner 内部索引访问。SDK 未标注 Sendable 的 C handle 接口使用局部 `@preconcurrency import Network`，探针自身状态仍由 MainActor 隔离，Swift 6 语言模式不变。

另移除旧网络探针的 state handler 自捕获环，并显式保持异步运行对象的生命周期。最终构建无 warning/error，全部回归及新探针通过。

## 下一门禁

TCP 完整逻辑流复用/取消/背压、双连接与负载调度、接口/Link-Local/VPN、双 Mac 和最小 MsQuic Windows 端尚未验证。本线程当前没有已关联远端环境，不能把单机结果替代跨设备门禁。完整状态见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
