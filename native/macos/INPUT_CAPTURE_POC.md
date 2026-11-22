# 系统输入捕获基础与独立截止门禁

Phase 0A。已实现显式启动的macOS session EventTap、纯事件转换和有界callback buffer；**已在普通App接入显式开始/返回入口，但没有在自动自检启动真实全局tap**。Swift构建和合成模型测试不等于硬件/TCC验收。

## 线程与本地返回

`MacInputCapture`构造不读取输入、不创建tap、不请求权限。只有显式`start()`会在专用userInteractive线程预检查Accessibility/Input Monitoring、Secure Event Input、当前按键/按钮已释放以及lease deadline，再创建可抑制事件的session tap与自己的RunLoop。

callback只检查当前buffer门禁、转为有界值并返回，不等网络/磁盘/MainActor。不消费本App合成marker，避免把远端投递再发送回去。普通物理事件成功入队才抑制；失效/溢出/未知键/不一致Down/Up/Repeat时清队列、关闭抑制并让当前物理事件回到本机。Ctrl+Option+Command+Escape为本地紧急返回，当前Escape被消费，buffer关闭，后续输入回本机；实际硬件组合尚未测试。

buffer有自己的单调deadline，在每次callback和独立10ms RunLoop timer检查，不依赖UI timer。新续约deadline只能在旧deadline之前更新；到期后不能复活。timer还检查权限和Secure Event Input；tap被系统超时/用户停用则停止，不自动重启未知按键状态。stop同步关buffer gate，close等待tap线程退出、timer/source/CFMachPort移除；只在显式重新授权和新owner下重建。

队列最多128条。相邻Motion合并四维delta，但不跨Down/Up等可靠屏障；溢出或数值超限清全部待发事件，要求上层终止/释放远端lease。onReady只在未有待处理通知时发一次，回调在锁外，drain原子取批并释放通知位；终态不重复发通知。没有每个鼠标事件一个Task的无界fan-out。

转换核对物理virtual key→USB page7，左右modifier按对应物理keyState分别处理，repeat要求已held；按钮保留Down/Up顺序。连续滚轮保留fixed-point分数，离散滚轮保留line语义；滚动phase/momentum、加速、坐标/多显示器单位仍未验收。启动前只检测当前映射键和系统可表示的按钮；未映射键/媒体键/CapsLock等遇到时中止远端控制，不能声称全键盘支持。

## 应用集成要求

上层只能在Source当前获Grant并begin后调用start，将`captureDeadline`同步给buffer；Source onChanged在续约时更新deadline，在release/stop/断连时同步stop。drain有终态时先停止捕获并release/close source，不再发送旧批次；只有source仍canCapture且同owner才发送事件。退出必须await tap close与目标线程close。当前这些责任在DevicesModel显式控制入口连接，见 [INPUT_CONTROLS_POC.md](INPUT_CONTROLS_POC.md)；tap不能独立开启并永远抑制用户输入。

本轮另给Source加50ms可靠快照：只有本epochMotion水位变化才发，可靠Transition已经结算的水位不重复发。新测试在真实pinned TCP应用入口故意丢弃全部Motion，确认最后累计位移/滚动仍由可靠Snapshot补齐。此为应用丢包模拟，未测QUIC无线丢包或实际延迟预算。

## 已验证与未验证

6项纯测试覆盖：千次motion只占一个队列项且不跨barrier、通知合并、旧deadline不能晚续、队列溢出关gate、左右modifier/Down/Repeat/Up/button顺序、合成marker不回环、紧急返回清队列、未知/不一致输入pass-through，以及构造/未启动close不读全局输入。还包含上述真实网络可靠快照测试。

真实tap start/stop、CGEventSource物理状态时序、TCC拒绝/撤回、Secure Event Input变化、系统tap timeout、紧急键、其他输入工具冲突、真正键鼠抑制与本地恢复均未操作/验收。普通App仅有显式输入入口，自动自检没有全局注入；既有真实自有App键盘回执继续独立保留。实际资源/CPU/能耗、物理硬件、多显示器和双Mac门禁仍缺。
