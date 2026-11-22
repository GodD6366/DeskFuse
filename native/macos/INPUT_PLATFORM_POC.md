# 原生输入执行线程与事件构造

Phase 0A 开发实现。已有单Target输入模型、专用执行线程和CGEvent构造/提交sink；另有显式开启的当前进程键盘投递探针。已有探索性网络租约本机授权与自有App键盘闭环；普通App全局捕获、跨屏拓扑/单位及双机投递仍未接通。默认PoC只构造事件，不注入、不读用户输入、不请求辅助功能。

## 执行所有权

`InputExecutionThread` 的专用 `Thread` 同时拥有 `InputReceiver` 与 `InputBatchSink`。生产者只提交不可变值命令，model、sink、CGEventSource均不跨执行线程共享。Thread命名且使用userInteractive QoS；它不是硬实时保证。

待处理队列最多128条，worker一次取出的批次最多另有128条；遥测最多128条，遥测溢出只丢诊断并计数，不丢OS释放命令。队列溢出设置终止位、丢弃未执行命令并唤醒owner；owner撤权、释放当前held、独立sink紧急释放后结束，不继续接收同owner的新授权。上层必须关闭关联会话并重新建owner/新session，不从丢掉的按键序列中自动恢复。

10ms定时等待使用DispatchTime单调期限，不依赖墙钟Date；即使不来包也调用tick。模型的bind/permission/grant/renew/motion/reliable/revoke都由同线程执行，所有返回结果（包括拒绝/过期/换代）中的释放批次必须交sink。新bind/grant被接受及任何撤权都会fence平滑滚动余数；拒绝的grant不改变当前余数。

sink构造/批次失败则撤权，调用独立紧急释放并停止owner。sink必须另记可能已提交到OS的down，因为模型最终held不代表部分批次失败时OS实际状态。停止和deinit请求同一释放路径；`waitUntilStopped()`等待线程实际退出。sink的同步方法不得等待网络/MainActor/磁盘；任意自定义sink永久阻塞仍会阻塞该线程，不伪装成可抢占取消。

## 原生事件与提交边界

`MacInputEventBuilder` 使用私有CGEventSource，先构造完整批次再提交planned held/location/scroll remainder。显式USB page-7→macOS物理virtual-key表，未映射usage明确失败；不把Unicode或其他快捷键代替目标按键。CapsLock/媒体键/未映射国际键暂不支持，不冒充全键盘矩阵。

修饰键生成flagsChanged，按事件次序维护flags；拖动类型取当前held鼠标按钮，鼠标位置夹在调用者明确提供的显示范围。所有原生事件带独立合成marker，后续捕获必须过滤它防回环。当前坐标以调用方提供的Quartz全局坐标探索，未冻结跨平台缩放/指针加速/显示器变换。

PointDelta是整数，不能直接写小数；连续滚动同时使用16.16字段和独立整数余数。分别累计量化误差，四次0.25在整数字段净位移为1、十次0.1在fixed字段净位移为1，fence后旧lease余数不进入新lease。连续单事件每轴绝对值<=32767，超限整批拒绝；协议单位、方向、滚动phase/momentum与应用响应还须平台验收。

`MacCGEventSink` 才会执行真正 `.post(tap: .cghidEventTap)`，每笔提交前只做非提示式本地preflight；它没有被默认App/PoC启动。down在提交前计入独立held，up在提交调用后移除，失败紧急释放逐项尝试并把权限拒绝/构造失败记为“不确定”。CoreGraphics post无投递确认，preflight通过也不能证明应用收到了按键；撤回权限后OS可能同样拒绝KeyUp，必须如实报告，不能仅靠模型held为空声称已释放。

## 证据

单元测试核对真实CGEvent字段、物理keycode、modifier flags、拖动/夹取坐标、连续滚动精度/余数fence及unsupported整批不污染状态。专用线程用独立sink日志检查idle TTL、队列溢出、部分sink失败、主动断连的释放和终止，线程日志确认同一个执行线程。

`deskfuse-input-platform-poc` 在release模式运行真实CGEvent构造sink，分别检查idle expiry、disconnect、queue overflow、unsupported key。它只创建对象并读取字段，明确记录`osEventsPosted=false`、`globalInputCaptured=false`、`realTargetDeliveryVerified=false`。实际本地投递、AX权限撤回、强杀远端、EventTap故障、HID映射矩阵、网络集成和双机延迟/吞吐仍是下一门禁。

## 当前进程的真实键盘投递探针

开发App显式`--input-delivery-check`（统一脚本`--app --input-delivery`）使用`localProcessKeyboardProbe`目的地，固定`CGEvent.postToPid(getpid())`。仅post键盘/flagsChanged；Enter anchor仍构造但不post，motion/button/scroll在preflight前拒绝，所以没有光标或全局HID操作，也没有任意目标PID入口。

AppKit local monitor只记录带本探针marker的事件并返回nil，阻止它们进入文本框/菜单动作；未标记事件原样返回、不记录。没有global monitor/EventTap，不采集用户输入。自检使用临时私有历史目录、命名pasteboard、内存身份，不写Keychain、不启动网络或访问v1。

探针从同一专用线程post Shift下/A下，再分别由主动disconnected、150ms自然TTL、owner停止触发释放。原生App事件队列需按序收到`flagsChanged(56,shift=true)`、`keyDown(0)`、`keyUp(0)`、`flagsChanged(56,shift=false)`，并核对对应模型撤权和线程停止；每场景最多记录32个合成事件。权限只做非提示式preflight，缺少权限明确失败，不提示、不降级为伪造回执。

这证明本机自有App的OS→AppKit队列投递/释放，不证明全局HID、真实硬件状态、其他应用、权限撤回后的释放、远端强杀或双机网络。Release字段构造、当前进程队列回执与物理键释放仍是三个不同结论。

网络授权、线程执行回执与真实pinned输入到自有App队列的闭环见 [INPUT_TARGET_POC.md](INPUT_TARGET_POC.md)。其回执与CGEvent构造、OS队列消费和物理释放保持分项，不推断全局输入已经验收。
