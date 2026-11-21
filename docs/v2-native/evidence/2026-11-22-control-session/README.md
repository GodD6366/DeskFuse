# TCP 控制会话、双 Ready 与关闭边界

2026-11-22，Phase 0A。当前已有可运行的原生 TCP 控制会话适配器；仅授权 heartbeat/deliveryProbe 探针，未接输入、剪贴板、文件或工作流。协议未冻结，尚不能替换现用客户端，不发布或安装。

## 复现

```bash
./interop/run-native-auth-poc.py artifacts/v2-native/control-final-evidence \
  --quic-channels --tcp-mux --control --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新的输出目录；不覆盖既有证据。此目录复制最终成功采集的原始输出；日志保留原始 artifacts 路径。[environment.txt](environment.txt) 记录本机 arm64、macOS 27.3、Xcode 27.2、Swift 6.4.2，最低声明 macOS 15 / Swift tools 6.2。所有 Swift/头文件/构建脚本在采集前后哈希一致，见 [source-sha256.json](source-sha256.json) 和 [source-verification.json](source-verification.json)。

## 通过范围

[summary.json](summary.json)：112 项测试、8 个 suite；输入故障模型、12 项 TCP/QUIC mTLS、QUIC 多流/Datagram、TCP 复用/取消流控、命名 pasteboard、10,000 条历史及真实 .app 自检完整回归。开发 App 仍为隔离 bundle/ad-hoc 签名，系统 SQLite 链接保持不变。

[control-report.json](control-report.json) 包含七项真实 loopback mTLS 场景：

| 场景 | 结果 |
|---|---|
| `mutualReady` | 当前 socket 双端证书 pin 核对；双方 Ready 后 1MiB 完整消息哈希一致，后续小消息有序，逆向消息与双向 Pong 通过；本地撤销立即停用，远端 EOF 关闭，共两次关闭回调 |
| `earlyDelivery` | 未完成 Hello/Ready 的探针消息以 `notReady` 关闭，零业务激活 |
| `wrongBinding` | Ready 的 session 不匹配，以 `bindingMismatch` 关闭 |
| `oversizedHeader` | 4MiB+1 长度前缀以 `tooLarge` 拒绝，未保留 body |
| `missingReady` | 即便 mTLS 与 Hello 成功，不回 Ready 在真实 5s 握手预算后关闭 |
| `unexpectedStream` | 尚未支持的 InputControl 流以 `unexpectedStream` 关闭 |
| `socketPinMismatch` | TLS 参数接受正确证书，但适配器预期另一个 pin；从当前 socket metadata 取证书后以 `pinMismatch` 关闭，未赋已认证身份 |

单元测试另覆盖全部消息的每个分割点/合并、最大 4MiB body、多种非法长度、部分数据补发不延长 deadline、EOF/时钟倒退、非法 bool/tag/尾字节、错误身份/版本/角色/必需能力/接收预算、单端 Ready/未信任 Ready/旧 session/generation、未协商业务、完整消息速率限制、错误/迟到 Pong 与业务重放绑定。

`peakReassemblyBytes` 和 `peakOutboundBytes` 是明确队列/单条重组计数，不是 RSS 或 physical footprint；不包含所有 Data 临时副本、系统 socket 缓冲、mux 缓冲或接收 returned bodies 总量。资源和时间候选边界见 [CONTROL_POC.md](../../../../native/macos/CONTROL_POC.md)。这里 1MiB 是控制消息重组探针，不能据此宣称大文件/Bulk 通路已实现。

## App 自检夹具修正

首轮统一回归的第一个失败阶段是 App self-check：`await-startup` 返回 `sessionUnavailable`，补充诊断后直接错误为 `unsafeDirectory`。两个夹具并发初始化父子目录，会让主库目录校验与子夹具的父目录创建/权限设置竞争。修正为独立临时目录后连续 8 次自检通过，其中 4 次有浅色/深色窄窗/错误状态渲染；最终统一回归再次通过。没有放宽 private directory 或历史库锁检查。

[app-fixture-recheck.json](app-fixture-recheck.json) 保留修正前后重复结果，不含剪贴板正文；[app-report.json](app-report.json) 是最终源码自检。[history-light.png](history-light.png)、[history-dark-narrow.png](history-dark-narrow.png)、[history-error.png](history-error.png) 是原生渲染，不是人工键盘/VoiceOver 验收。窗口旧控制器仍由自检局部变量持有，因此不宣称其已完全释放或内存回落。

## 未验证与下一门禁

当前编码带 `DF2POC01` 域标记，是探索性固定字段格式，尚未交付正式 Protobuf/schema/跨端黄金向量。没有并发主连接仲裁、替代/Bulk 绑定、QUIC 业务适配或 App 配对网络界面。TCP 控制路径运行在 MainActor，不是实时输入执行线程。信任变更必须由持有者立即关闭活动连接，再完成持久信任更新；没有自动磁盘信任监听。

未写 Keychain、不读 general pasteboard/v1 数据、不注入 CGEvent，所有监听只用 loopback 临时端口并在结束时关闭。持久 Keychain、双 Mac/Windows、最低系统/Intel、接口/VPN、真实输入与剪贴板业务、文件/OCR/HID++/音频、资源性能和迁移仍待验收；单机通过不解除 Phase 0A 架构门禁。
