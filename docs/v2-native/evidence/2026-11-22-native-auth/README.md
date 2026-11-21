# Phase 0A：原生身份、配对模型与单机 mTLS

日期：2026-11-22。结论：**49 个 Swift 测试、6 个输入模型场景、12 个真实 loopback 网络项通过**。当前不具备替换 v1 的完整 App，协议未冻结。

## 环境与复现

arm64 / macOS 27.3，Xcode 27.2 / SDK 27.2，Swift 6.4.2。最低部署声明 macOS 15；没有 Intel、最低系统或 Windows 实机结果。基线提交 `fda55eb`；收集时本阶段尚未提交，精确源码由哈希索引标识。

```bash
./interop/run-native-auth-poc.py
```

可指定新的输出目录，已有目录不覆盖。脚本运行 Swift 测试、release 输入 PoC、release 网络 PoC，并核对开始/结束时源码一致。网络只监听 loopback 临时端口并在结束时关闭；身份使用内存软件 P-256，不写用户 Keychain，不访问 v1 数据、TCC 或系统输入。

## 原始结果

- [环境与基线](environment.txt)
- [源码 SHA-256](source-sha256.json) / [结束时校验](source-verification.json)
- [49 项测试日志](swift-test.log)：原有 30 项输入测试、6 项身份测试、13 项配对/信任测试，含参数化场景。
- [输入模型报告](input-report.json) / [构建日志](input-build.log)
- [12 项网络报告](network-report.json) / [构建日志](network-build.log)
- [附加网络状态诊断](network-trace.log)：相同网络源码的 release 运行，启用 `DESKFUSE_POC_TRACE=1`。
- [机器可读验收范围](summary.json)

TCP 和 QUIC 各自覆盖：正确双向 pin 回显、错误服务端 pin、错误客户端 pin、缺失客户端证书、有效的未知身份配对窗口、过期配对窗口。正向项检查双方实际 TLS 1.3 和对应 ALPN，且双方证书校验各执行一次。负向项没有回显业务测试字节，服务端没有进入 Ready。

配对状态目前仍由单元测试驱动，尚未通过上述连接运行完整 PairHello/Confirm/Complete，也没有真实带外核验 UI。配对 ALPN 的回显只是传输探针，不代表允许输入/剪贴板/文件业务；其消息路由器仍待实现。

## 安全边界与实际发现

身份使用标准 P-256 SPKI DER 的 SHA-256；续证相同密钥保持身份，换密钥不同。候选证书有效期 30 天、起始回退 5 分钟；拒绝超过 31 天加回退窗口的证书。Security 负责生成密钥/签名和 X.509 解析，另显式验证自签名，防止自签证书作为 trust anchor 时跳过自身签名校验。损坏签名、错误 pin、过期/未生效与 malformed DER 已测试。

配对测试覆盖：远端 Confirm 不替代本地确认、完整 context/nonce/角色绑定、必须换 pinned 连接、双向 Complete 后才能持久化、原子文件/目录同步、保存失败不在内存发布信任、单边提交后另一端重启、窗口内幂等重试、取消/超时/时钟倒退、撤销后不自动恢复、旧 session/generation Ready 拒绝。PendingPin 不写入磁盘，持久化后的业务仍需双方 Ready。

真实错误客户端证书及缺少客户端证书试验中，客户端有时先进入 Network `.ready`，而服务端随后拒绝它。因此业务不能以单端传输 Ready 授权，需独立双端 Ready 门禁。

## 首个失败阶段与修复

首轮 QUIC mTLS 握手成功，但回显阶段报 `truncated application echo`。后续连接组诊断显示 listener 交付两个 stream，实际数据 stream ID 为 4；PoC 只接受首个 stream 并取消后续 stream，误关了数据流。已改成连接组下有界接入、逐 stream 处理，不预先把首个 flow 视为唯一业务流；最终 12 项全部通过。

另外，连接组在可用前可能短暂报告 `.waiting(ENETDOWN)`；现在等待最终状态或有界超时，不把暂态当失败，也不通过放宽证书校验继续连接。读取按 content context 的 final 标志判断流关闭，发送使用持续流 context。

## 仍未验证

持久 Keychain / Secure Enclave、应用签名/真实权限、双 Mac / Windows MsQuic、多个活跃业务流与 Datagram 收发、Link-Local/接口/VPN、Bulk 竞争和背压、真实网络配对和断电持久化、实机输入与完整原生 App 均未验收。没有测量输入延迟、吞吐或资源预算。完整门禁见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
