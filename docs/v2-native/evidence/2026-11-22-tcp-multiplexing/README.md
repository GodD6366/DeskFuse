# Phase 0A：TCP 有界复用、取消与原生 socket owner

日期：2026-11-22。**71 个 Swift 测试、真实 TLS 上的 1MiB 多流传输、取消确认及 FIN/信用结算通过**。既有输入、身份和 QUIC 回归也通过。协议仍未冻结；没有双机或 Windows 互操作结果。

## 复现与原始证据

```bash
./interop/run-native-auth-poc.py --quic-channels --tcp-mux
```

基线 `3812b46f`，arm64 / macOS 27.3 / Xcode 27.2 / SDK 27.2 / Swift 6.4.2；部署声明 macOS 15。收集时本批尚未提交，实际实现见 [源码哈希](source-sha256.json) 和 [结束时一致性校验](source-verification.json)。环境与命令见 [environment.txt](environment.txt)。只使用内存密钥、loopback 临时端口，不修改 v1、系统输入、Keychain 或用户剪贴板。

- [Swift 原始测试](swift-test.log)：71 项，包含 22 个新增 TCP 测试及参数化样本。覆盖任意 read 分片/拼接、非法头/长度/ID、截断 EOF、独立信用、资源预留、微小消息队列、调度、FIN、交错/同时 RESET、超时、关键流关闭和 100 个固定种子多流交错轨迹。
- [TCP 真实连接报告](tcp-mux-report.json) / [构建日志](tcp-mux-build.log)：1MiB 内容 SHA-256 匹配，Control/InputControl 探针回显，服务端创建偶数 ID 流成功，取消和双 FIN/最终信用结算完成。发送队列确实遇到 backpressure 后恢复；单 socket 最多一个 write 在途。
- [输入报告](input-report.json) / [构建](input-build.log)
- [身份/mTLS 报告](network-report.json) / [构建](network-build.log)
- [QUIC 通道报告](quic-channels-report.json) / [构建](quic-channels-build.log)
- [范围摘要](summary.json)

TCP 发送/接收 frame 总数相等，接收和发送峰值均见 JSON，不把应用 payload 队列字节等同于进程 RSS。探针在双方 TLS ready 后才启动；这是本机双端可观察的测试条件，正式产品仍须接入双端应用 Ready，不能依赖单端 TLS ready 授权。

## 对草案的必要补充

先修订 `PROTOCOL_SPEC.md` 再实现：OPEN 请求/接受各授予本方向预留窗口，拒绝有明确原因；默认 128KiB/流并为四种单例通道保留资源，防止 64×256KiB 超过总预算。流 ID 奇偶、递增且不复用。消费后才返回 WINDOW_UPDATE，不接受伪造信用。

RESET 不立即删除流：停止新提交、清除未发送队列，等待对端在已提交数据之后发来的确认；确认前仍有界核算并丢弃在途数据。双方同时取消分别确认，1s 无响应则断连接；不留无界墓碑。正常关闭等待双 FIN、已接收字节被消费、发送信用返还及最终信用帧提交，避免最后一个跨方向 WINDOW_UPDATE 被误判为未知流。

`NativeTCPPeer` 是可复用 socket owner，负责实际 TLS read/write、帧解析、定时器和错误关闭；read <=32KiB，最多一个 write 在途，约束应用队列不被一次灌入系统。它目前在 MainActor 上用于 PoC，不代表专用输入线程已完成。配对 ALPN 只允许 Control 通道，具体消息仍须由配对路由器限制。

发送队列除了 8MiB payload 上限还有条目上限，避免小消息对象耗尽内存；接收先预留窗口再授信。OPEN 5s、RESET 1s 超时会关闭会话，关键 Control/InputControl 结束也关闭会话，调用方须同步撤回输入和数据访问。

## 首个失败与未完成项

首轮 Swift 测试编译失败于 `#require` 对 mutating 调用的宏展开：`cannot use mutating member on immutable value`。已显式在宏参数中使用 `try`，最终构建/测试无 warning/error。真实 TLS 复用首轮即完成数据、取消和 FIN 检查，之后补齐队列对象数及 OPEN 超时测试后统一回归。

目前提供有序逻辑字节流，尚未接入完整 Control Protobuf、4MiB 消息重组预算、Motion/Audio 内层消息、业务背压/过期音频策略、双机弱网及 MsQuic 互操作；不宣称 TCP 降级业务已全量验收。下一批继续平台剪贴板/输入与完整 App；状态见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
