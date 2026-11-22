# 网络输入的本机授权与执行回执

Phase 0A，承接类型化路由。`NativeInputTarget`把已Ready/pinned主会话关联到单个本地显示/拓扑和一位controller；默认许可关闭。普通App设备窗口现在协商input并显式暴露接收/控制入口，默认关闭；自动自检仍固定当前进程sink，真实全局平台矩阵未验收。

## 所有权与授权

Target从main当前binding/实际双方DeviceID构造InputSession，不接受网络自行声明身份。只有本机调用`setAllowed(true)`才允许Request进入授权；网络Request、网络Grant和协商能力都不能改变本机许可。每连接Request ID最多1024，待处理租约消息最多32条，单任务FIFO处理。

Request逐项检查本机许可、当前没有lease、目标display/topology正确；分别返回permissionDenied/busy/wrongTarget。随机lease生成后，专用输入线程必须实际接受bind/permission/grant，且sink步骤没有失败，才发送Grant。续约同样等待线程结果，保留原单调受理时间作为deadline，磁盘/调度等待不能延长模型实际TTL。main发送在信任重读后再次执行本地admission闭包，防止撤权期间晚发Grant/Renewed。

事件在MainActor先检查仍active、许可、当前lease与deadline；只有匹配后才decode envelope并提交既有有界输入线程。线程继续检查epoch/sequence/状态/有限数值，应用每个释放批次。日志/失败/callback不记录用户按键载荷。

权限关闭、到期、Release、main断连等先同步关闭lease gate并stop线程，丢弃排队事件；新授权等待旧线程实际结束后才创建新的线程/随机lease。Revoked控制回执等待线程释放结束；sink失败或无法确认的紧急释放关闭main并记录失败，不把held清空当物理键释放成功。owner的close等待当前操作、存活/退役线程收尾，必须在关联main资源结束流程中await。

`NativeInputTarget`不自行覆盖main callbacks。实际owner必须把onInputLease/onInputEnvelope路由到它，并在main的同步onClosed停止它，退出时await close。否则额外10ms检测只属于后备防护，不满足主动撤权的同步要求。真实全局输入还需本机系统权限preflight/撤回、sleep/path/display变化和紧急收回入口，不能只依靠main的外部信任文件轮询。

## 输入线程回执

新增`InputExecutionThread.execute`返回该命令在model/sink处理后的有界结果；`submit`仍保留高频无等待路径。回执包含原model处理单调时间、disposition、sink接受的构造/提交批次数和失败。它是线程执行回执，**不是CoreGraphics OS投递确认**。

stop、队列溢出、sink初始化失败和同批前项失败均会settle未执行命令为nil，不把continuation遗留。完成callback在queue lock外调用，每个命令最多完成一次。取消等待不会撤回可能已经执行的授权，调用owner仍必须revoke/stop并await；已停止线程不可重新使用。

## 真实App网络投递自检

`--network-input-check`和统一脚本`--app --network-input`：内存身份和临时信任库建真实pinned loopback主连接/双Ready；首先确认默认拒收且不post，再本地明确开启、Request/真实线程Grant、独立可靠流Enter。

sink固定`localProcessKeyboardProbe`，仅post到`getpid()`，仅键盘/flagsChanged，anchor构造但不post；AppKit local monitor只记录并吞掉本marker的合成事件，不读取用户输入或全局事件。不提供任意PID/全局HID/光标操作。每场景实际收到Shift下、A下、A上、Shift上，分别由主动断连、250ms自然TTL和本机撤回许可触发释放；后两者还检查Revoked控制回执。退出前等待thread drain。

这证明真实网络授权→类型化InputControl→专用线程→OS→自有AppKit队列的键盘闭环，不证明全局HID、真实硬件状态、其他App、跨Mac、EventTap捕获、跨屏鼠标或权限被系统撤回后的释放。普通App已接显式input入口，默认关闭；没有自动捕获/注入或Keychain/v1/general pasteboard访问。

源端owner、自动续约与释放确认另见 [INPUT_CONTROLLER_POC.md](INPUT_CONTROLLER_POC.md)。它不启动捕获；新增真实App自检使用250ms租约保持600ms以上并通过显式Release收尾，仍是固定当前进程的OS键盘回执。
