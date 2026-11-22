# 网络输入本机授权与自有App队列闭环

2026-11-22，Phase 0A。本机默认拒绝、真实线程Grant/续约/撤回和独立可靠流已接通。当前普通App仍不协商input，仅显式自检使用固定当前进程的键盘sink。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-network-input-target \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑选择新目录。[summary.json](summary.json)记录188项测试/17个suite；网络/QUIC/TCP复用/配对/剪贴板/provider/历史/OCR/实际App统一回归通过。[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)与[环境](environment.txt)记录固定源码及结束一致性。

新增11项：3项线程execute回执测试（sink完成前不成功、setup/sink失败、stop/溢出/同批丢弃不遗留continuation）；8项真实pinned loopback Target测试（默认拒绝、wrongTarget/busy、TTL释放、撤回先关gate后释放回执、续约与新lease、旧lease/sink失败关main、main同步关闭、sink启动中撤回不晚发Grant、紧急释放不确定必须报告失败）。部分测试合并多个路径。

[network-input-report.json](network-input-report.json)是**真实OS/AppKit回执**：

1. 内存身份/私有临时信任库建立新的pinned main与双Ready，第一条Request默认拒绝且不post。
2. 本地明确开启，等待专用线程实际接受Grant，再通过独立InputControl发送Shift+A Enter。
3. 主动断连、250ms自然TTL、本机撤回三条路径，均在同一AppKit本地队列按序收到Shift下/A下/A上/Shift上；后两条还接收Revoked控制回执。所有线程退出，无targetFailure。

sink只postToPid(getpid())，仅键盘/flagsChanged；anchor构造但不post，无光标/全局HID、任意PID、EventTap或用户输入采集。本marker事件被local monitor吞掉，不触发文本框/菜单。自检不请求权限，缺少现有post权限时明确失败；内存身份、命名pasteboard/临时v2库，无Keychain或v1/general pasteboard访问。

执行结果与OS/物理验收分开：Target等待线程受理再发Grant/Renewed，发送前在main信任IO后重验本地generation；权限关闭/断连同步关event gate，Revoked等旧线程结束并检查紧急释放失败后才发。thread receipt不等于CGEvent成功，AppKit消费也不等于真实硬件已释放。详见[输入Target边界](../../../../native/macos/INPUT_TARGET_POC.md)。

仍未实现普通App控制入口/源端lease owner/EventTap、全局HID与其他应用、跨屏布局、真实系统权限撤回、sleep/path变化和双机输入性能。资源未重测；冷OCR和候选内存门禁仍缺。未替换安装、未推送、未发布。
