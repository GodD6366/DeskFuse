# 本机自有App的原生键盘投递

2026-11-22，Phase 0A。本批首次越过事件对象构造，验证专用线程提交的标记键盘事件实际进入本机测试App的AppKit队列。目标固定当前进程，未向全局HID或其他应用投递，不代表双机或硬件状态验收。

## 复现

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-local-keyboard-delivery \
  --quic-channels --tcp-mux --control --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新的输出目录。`--input-delivery`须同时有`--app`；它是显式真实投递开关，默认构造probe不post。既有post-event权限缺失时直接失败，不弹辅助功能授权提示。系统/SDK/架构与源码对应关系见 [environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。

## 观测与范围

[input-delivery-report.json](input-delivery-report.json)记录三个独立owner/新session场景：

| 场景 | 释放来源 | 真实本机队列期望 |
|---|---|---|
| disconnected | 本地撤回已授权模型会话 | Shift下、A下、A上、Shift上，按序进入AppKit |
| idleExpiry | 150ms租约无续期，线程单调timer | 相同顺序的按下/释放，模型expired |
| ownerStopped | 显式停止owner，终止前释放 | 相同顺序的按下/释放，模型agentDied且线程结束 |

目的地固定`CGEvent.postToPid(getpid())`，只有键盘/flagsChanged；Enter anchor不post，motion/button/scroll在提交前拒绝。AppKit只记录带本marker的事件，合成事件在传给文本框/菜单前被消费；未标记的用户事件原样返回且不记录。没有全局监控、任意目标PID、光标事件或网络。

`osEventsPosted=true`只描述这三个自有进程键盘场景；`globalHIDPostingPerformed=false`、`globalInputCaptured=false`、`cursorEventsPosted=false`明确保留。临时私有数据库、命名pasteboard和内存身份，不读general pasteboard/v1，不写Keychain。

[summary.json](summary.json)还记录130项测试、10个suite和原有完整回归。新增单元测试验证本机键盘probe在preflight前拒绝pointer/button/scroll，非法/溢出显示坐标范围不能进入builder。原默认input-platform四场景仍不post；已有模型1,000条随机轨迹、mTLS/QUIC/TCP/Control、provider/历史/实际App/OCR helper保持回归。

首个编译失败为AppKit回调中`MainActor.assumeIsolated`返回了不可Sendable的NSEvent。改为仅在主actor内返回“是否消费”的Bool，原NSEvent留在原回调里处理；没有增加unchecked Sendable或跨线程传递AppKit对象。随后真实单场景观测确认四个OS事件到达，再扩展三条释放来源。

## 未验证

这不是全局键鼠/物理按键状态、其他应用、EventTap捕获、权限撤回/锁屏/热切、远端SIGKILL、网络租约或双Mac/Windows的证据。`CGEvent.post`没有系统投递ack；这里的AppKit回执仅补当前固定进程场景。HID映射/国际键/输入法、跨屏坐标与滚动phase/加速仍未冻结。

本批未重复11分钟资源测试；空闲RSS候选预算仍未通过，上一批helper对照保留其独立源码哈希。完整边界见 [输入平台说明](../../../../native/macos/INPUT_PLATFORM_POC.md)。没有替换安装、推送或发布。
