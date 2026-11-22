# 输入源端租约、屏障与释放确认

2026-11-22，Phase 0A。源端owner已连接现有真实main/Target；不启动系统捕获，普通App仍没有输入控制入口。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-network-input-controller \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑用新目录。[summary.json](summary.json)记录191项测试/17个suite和完整回归；[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)保存固定源码及结束哈希一致性。

新增3项真实pinned网络测试：

- Source Request/实际Target线程Grant；累计Motion跨epoch精确，可靠Down/Up屏障/control序号与最终sample/anchor正确；200ms租约自动维持450ms以上，Release同步关capture gate，再等Target线程释放的Revoked回idle。
- 拒绝可恢复；无请求伪造Grant不进入capture，关闭main。
- 重复Down在源端失败关闭，Target处理EOF后确实释放已持有键。

[network-input-report.json](network-input-report.json)的`controller`是新增真实App自检：Source owner使用250ms租约保持600ms以上，自动续约，Shift+A经网络/独立InputControl/Target执行线程进入**当前App进程**的AppKit队列，Source Release先停gate，再收Revoked和完整按序Up。报告所有sourceFailure/targetFailure为none。此前目标端断连、250ms自然TTL、本机撤回三条OS释放场景继续通过。

自检固定postToPid(getpid())、仅键盘/flagsChanged、marker-only local monitor并吞事件；没有EventTap/用户输入采集/全局HID/光标/任意PID、无权限提示。内存身份/私有临时信任和历史库/命名pasteboard，不写Keychain/v1/general pasteboard。没有安装替换、推送或发布。

保守TTL以发送时间而非回执到达时间计算；Grant/Denied/Renewed/Revoked需匹配当前请求/lease，错误或超时终止main。Release等待目标回执，不自行切新Target。实现与剩余范围见 [INPUT_CONTROLLER_POC.md](../../../../native/macos/INPUT_CONTROLLER_POC.md)。

仍缺普通App输入UI/显示协商/系统捕获、独立紧急返回/捕获deadline、全局HID与其他应用、跨屏布局、QUIC/周期快照、跨Mac故障及性能。此次没有重测资源，冷OCR/候选内存门禁仍未通过。
