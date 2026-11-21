# Phase 0A 控制会话边界

当前实现把候选消息重组、Hello/Ready 和实际 TCP mTLS 连成可执行最小端。它仍是 PoC，不是 Phase 0B 的 Protobuf 合同，不创建 `spec/`，也不宣称跨栈互操作。`DF2POC01` 域标记刻意区分探索编码；冻结时应替换为统一生成的 schema 和两端黄金向量。

## 认证与授权

调用者必须使用 `NativeTLS.parameters(... purpose: .main, peer: .pinned(trust.deviceID))` 建立连接/监听器。`NativeControlPeer` 在同一个 ready socket 上再次读取 TLS 1.3、业务 ALPN 和实际 peer certificate chain，检查单张自签 P-256 证书、完整 SPKI pin、签名和有效期，然后把该 DeviceID 交给状态机。Hello 自报身份不是认证依据。监听器 verify observer 可跨多个连接触发，所以不拿其共享通知为某条 accepted socket 赋身份。

本地 TrustedPeer 和双 Ready 各自必需。Hello 检查精确版本、相反的发起角色、已认证身份、必需能力与接收上限。发起者用 Security CSPRNG 建立 128 位 session，初始 generation=1；接受者通过 Hello 回显同一绑定，随后双端 Ready。`initialBinding` 仅为确定性模型测试入口，真实适配器不传入它。重复 Hello/Ready、旧 session/generation、未信任 Ready 或提前业务都关闭会话。每条新主连接重新生成绑定；当前还没有并发主连接仲裁或替代/Bulk 连接绑定。

仅协商 heartbeat 和 deliveryProbe。deliveryProbe 是任意字节的传输验证，不能解释成输入、剪贴板、文件或工作流授权。其他流一律拒绝并关闭；后续每类业务需增加独立会话/租约/对象授权和路由。信任记录是当前连接的快照，调用者在本地撤销时必须立即 `close()`，之后再处理持久信任变更；不能只改磁盘记录。

## 候选资源与时间预算

- Control body 最大 4MiB，4B LE 长度前缀不计入 body；默认本机接收上限 256KiB，合法协商范围 256B–4MiB。发送检查对端接收上限，两个方向独立。业务字节还要扣除探针的 25B 绑定/类型字段。
- 增量 decoder 只保存一条未完成 body，先验证长度后收 body；每次 feed <=64KiB、最多完成 256 条。一次返回的数据总量不超过此前 partial 加本次 feed，调用者处理/丢弃完后才能继续 consume。每秒接收上限 1,024 条完整消息，超限关闭。
- 开始收到任意前缀字节后 5,000ms 内必须完成整条消息，继续补零碎字节不延期；从开始应用握手到双 Ready 也限 5,000ms。TLS 握手另由 socket owner 限 5,000ms。
- Ready 后每 1,000ms 最多发起一笔 Ping；要求 3,000ms 内收到当前绑定、匹配 nonce 的 Pong。其它数据/Ping 不延长等待；迟到 Pong 不能抢在 timer 前复活会话。单调时钟倒退关闭。
- 出站完整 packet 队列最多 16 条、合计 <=8MiB+8B，包含部分发送 packet 仍持有的完整 Data；此外 TCP mux 按既有窗口/队列独立有界。编码临时副本、系统 socket 缓冲和接收 returned bodies 不属于该队列计数，不能拿它当进程内存预算。
- 发送按 <=32KiB 分片交给 socket owner，拥塞时保留 offset 等信用/写完成再继续。仅一笔 socket write 在途；可重试的本地队列满/超大请求不改变已排队数据，线上的错误、超时或回调失败统一关闭。

`onClosed` 对本地退出/撤销、远端 EOF、解码/协商失败和超时只触发一次；先关闭 Ready、decoder、队列与 socket，再通知上层撤回相关访问。现实现不连接输入 sink 或 Blob 访问，因此不宣称已经释放真实 OS 按键。

## 编码与验证范围

探索 body 为 1B tag 加固定字段。Hello 包含域标记、version、32B DeviceID、发起角色、16B session ID、8B generation、capabilities/required/receiveMaximum；Ready、Ping/Pong 和投递探针均绑定相同 session/generation。整数为 LE，保留未知 tag/错误 bool/额外尾字节为错误。这个布局仅为平台 PoC，不是对外兼容承诺。

当前 socket owner 和控制适配器在 MainActor 上；这不是专用输入执行路径，也不是 UI 忙时的实时延迟保证。尚缺 QUIC 业务适配、完整配对 UI/持久信任事务接入、多设备仲裁、接口选择、Windows/双 Mac、权限变化、Bulk 竞争及内存/输入/音频性能证据。
