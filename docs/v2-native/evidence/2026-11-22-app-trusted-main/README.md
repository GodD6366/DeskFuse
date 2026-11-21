# 原生 App 的可信主会话

2026-11-22，Phase0A。已保存设备能从实际Devices窗口开启等待/连接，pinned mTLS+双Ready+当前完整信任记录重读后才显示active。配对保存不等于在线；默认主owner只开放heartbeat，业务授权另接。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-app-trusted-main \
  --quic-channels --tcp-mux --control --pairing --pairing-ui --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新输出目录。[summary.json](summary.json)记录153项测试/12个suite，原网络/配对/原生UI/输入/剪贴板/历史/OCR统一回归。[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)绑定采集环境与固定源码；不据单机arm64结果声明最低系统/Intel/双机/Windows通过。

新增6项真实网络测试覆盖：

- prepared和已保存记录不等于active；默认heartbeat owner拒绝未协商deliveryProbe，连接继续有效。
- 一端没有信任、UI旧列表中的记录已删除，均不能open owner。
- 真实消息probe/主动close/远端EOF、关闭回调一次、重建新随机binding。
- 不来新业务包时文件删除仍经信任检查关闭两端；同pin但context变化也关闭旧owner。
- 实际客户端证书与pinned监听器预期不符，两端零active。

[pairing-ui-report.json](pairing-ui-report.json)在真实配对保存后继续用实际DevicesModel开启主listener、另一端connect，核对两端同binding和active。关窗口保留active；本地unpair先关闭main，再移除信任，远端EOF关闭，远端磁盘记录未静默删除。此前配对错指纹/单端确认/窗口关闭、身份诊断不泄漏保持通过。

[devices-connected.png](devices-connected.png)为真实NSView渲染。配对保存、正在验证、active/closed分开；不是指针/键盘/VoiceOver验收。自检内存身份/临时私有库/loopback，不写Keychain、不读general pasteboard/v1，无发布或安装替换。

owner启动和active前重读完整TrustedPeer，主动撤权同步关状态/资源，晚到读盘不能复活；外部文件变化另每1s检查，发现受IO/调度影响，不称原子即时撤权。应用业务高频输入/Blob授权不能以此轮询替代。资源/队列/未完成边界见 [MAIN_SESSION_POC.md](../../../../native/macos/MAIN_SESSION_POC.md)。

尚无App剪贴板/输入/文件/音频业务、QUIC业务/双连接、mDNS/接口选择、自动重连或跨peer仲裁。sleep/path/permission撤权、人工OOB/持久Keychain/续证、双机/Windows、OCR冷初始化与内存候选门禁仍保持未验收。本批未重跑资源基线。
