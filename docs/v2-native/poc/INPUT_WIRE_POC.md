# 输入租约消息与独立事件流

Phase 0A 探索实现，不是冻结协议。该阶段只连接真实pinned主会话的类型化路由，不授予控制权限，也没有把输入接到App、全局捕获或HID投递。

## 边界

新增独立`input`能力，默认主owner和App均不协商它。租约Request/Grant/Renew/Renewed/Release/Revoked/Denied通过现有有界Control传输，外层固定当前session/generation。请求不携带可信controller/target身份，它们必须由实际main身份在业务owner中构造。本机授权、可用显示器/拓扑、单控制者、随机lease与TTL计时仍由后续业务层与已有专用输入线程执行，不能把解码出的Grant直接当作本机授权。

租约/显示消息域`DF2LEAS1`，整体最多8KiB；Request/Grant等固定租约记录仍在512字节内，显示标识1–128 UTF-8字节且拒绝控制字符，拓扑/序号拒绝0及保留的最大值，TTL为1–2000ms。未知tag、reason、尾随/截断字段、非法目标和时长拒绝。

输入事件不放进Control或通用probe。主连接发起者创建唯一`inputControl`和`motion`双向逻辑流；接受者也能成为键鼠控制端，通过同一对双向流反向发送。两侧流量仍受TCP复用窗口、队列、调度与单笔socket write约束。

只有收到已经通过双Ready/能力检查的租约Control记录后，发起者才建输入流。这样避免OPEN元数据被复用调度器优先发送，越过仍排队的Ready。非发起者开流、未Ready或未协商input、重复/错误channel/header均关闭。没有租约业务handler时，默认callback明确拒绝并关闭，不静默接收输入。

`DF2INP01`事件体最多4096字节、4B长度前缀；固定头先验证当前session/generation、leaseID和实际channel。`InputWireEnvelope`只保存有界载荷；应用必须传入当前本机授予的完整lease才能解码事件，错误lease先于载荷解码拒绝。可靠Enter/Transition/Snapshot/Leave/Reset与Motion分流，有限数值、序号、USB page-7/button范围、最多256个无重复held以及字段尾界全部校验。物理映射支持与输入状态转换仍由输入线程/model/sink进一步检查，编码合法不表示该键可投递或当前状态允许。

每流有独立重组/5s首片超时；合计最多2048事件/s，单次feed最多256条。应用发送队列合计最多128条/256KiB，后面还有独立有界mux窗口；这些不是最终实时延迟或总内存预算。`inputChannelsReady`仅表示本地已有两条可排队的逻辑流，实际DATA仍等待mux的OPEN确认与信用，不代表获授lease或OS投递成功。

明确租约发送重读当前信任；高频事件发送不等待文件IO，要求owner当前active和相同binding。应用必须把本地权限/解除配对/连接关闭与lease、捕获和执行线程同步撤销；现有每秒信任文件检查不能代替此业务路径。

## 验证

单元测试覆盖所有事件与租约类型、逐字节分片、截断/尾随、错channel/旧binding/错误lease先于载荷解码、NaN/无效usage/重复或超量held、非法序号与TTL，及能力/双Ready独立门禁。

真实`NativeMainNode`测试在pinned loopback上交换类型化Request/fixture Grant，确认独立可靠与motion流正确收发、发送端旧binding拒绝和关闭后拒绝。另以主连接接受者作为控制端验证流角色与控制方向独立。无真实业务handler的连接收到租约消息立即关闭。fixture Grant只供路由验证，没有调用输入线程或OS。

后续本机授权owner与真实lease授予/续约/撤回、网络到专用线程/自有App队列闭环见 [INPUT_TARGET_POC.md](INPUT_TARGET_POC.md)。普通App尚未启用；仍缺EventTap捕获、全局HID与其他应用、跨屏坐标/布局、多Target仲裁、QUIC输入业务、双机故障/权限撤回与并发Bulk性能。当前App仍只接剪贴板业务，不能显示已可跨屏控制。
