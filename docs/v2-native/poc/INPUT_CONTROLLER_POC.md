# 输入源端租约与有序屏障

Phase 0A。`NativeInputController`仅管理一条已pinned/双方Ready主连接上的单Target，不启动系统捕获，不自行获授本机或对端权限。普通App已接显式设备窗口控制入口，见 [INPUT_CONTROLS_POC.md](INPUT_CONTROLS_POC.md)；真实global capture/HID尚未验收。

## 源端状态

idle → requesting → granted → controlling → releasing → idle；错误/断连/stop为closed。Request需要明确display/topology/TTL，最多1024次；默认TTL1000ms。Grant必须匹配当前request、显示、拓扑、TTL和当前main binding。未知或迟到Grant、无请求的Denied/Renewed/Revoked、错误lease均关闭main，不开始捕获。

本地deadline从Request**发送前**的单调时间+TTL计算，续约从Renew发送前+TTL计算，不用回执到达时间延长它。每TTL/3发一个Renew，等待对应Renewed后才继续；超时立即关闭控制gate/main。该保守期限可能比目标的实际到期更早，选择停止而不是猜测远端仍有效。

begin必须已获Grant、有两条输入逻辑流、仍在有效期；发送Enter并初始化epoch1/controlSeq1。move累计本epoch四维MotionTotals，motionSeq在lease内持续递增；semantic先带最终累计sample/anchor形成可靠Transition，再推进epoch并归零累计量。重复Down、未持有Up/Repeat、非有限值或序号耗尽均关闭会话，目标通过EOF/TTL释放。未来捕获层必须过滤合成marker、防回环、处理modifier/滚动单位和显示坐标夹取；当前只是探索性原始累计坐标，未完成实际跨屏映射。当前增加50ms可靠快照，只在Motion水位变化时发；真实TCP应用入口模拟丢弃最后Motion后可由快照补齐，尚未做QUIC丢包/性能验收。

release同步关canCapture再发Release，只有目标等实际线程释放后返回Revoked才恢复idle。等待3s无确认则关main，不自行重入新Target。stop是终态并关main，不静默遗留远端lease。关联平台capture必须在onChanged关闭时**同步**解除本地事件抑制，并自行按单调deadline检查，不能把MainActor timer当作EventTap硬实时门禁。

## 验证

新增真实pinned网络测试：

- 源端Request/Target线程Grant，Enter、跨epoch累计Motion/可靠Down/Up屏障精确；自动续约持续超过原TTL，Release先停capture gate，收到Revoked回idle。
- 默认拒绝可恢复；无请求伪造Grant关闭且不捕获。
- 源端重复Down故障关main，Target确实释放已持有键。

App `--network-input-check`另加入真实源端owner：250ms租约实际保持600ms以上，期间自动续约；Shift+A经独立可靠流和目标专用线程进入当前AppKit队列，再由源端release等待回执，收到完整按序Up。它依然固定postToPid(getpid())，不捕获全局输入、不操作其他App或光标。此前Target断连/自然TTL/本机撤回三项故障自检保持。

已有普通App基础控制UI、单目标屏幕描述及EventTap/紧急返回/独立deadline代码；尚缺这些路径的真实平台验收、完整显示布局与全局HID/其他应用、QUIC输入、跨Mac强杀/睡眠/权限及性能。API本身不做跨main的多Target仲裁，后续App runtime必须保证只选一个Target，且旧Target释放确认或保守到期后才切换。

显式系统tap基础、有界捕获队列和未验收平台边界见 [INPUT_CAPTURE_POC.md](INPUT_CAPTURE_POC.md)。当前只有合成模型测试，普通App仅在明确点击开始后启用tap，自动自检未启动tap。
