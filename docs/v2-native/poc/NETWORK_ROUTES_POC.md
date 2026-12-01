# 精确网络接口选择

本阶段实现功能和构建，不运行接口枚举/实际连接或测试。

- 设备窗口提供“自动选择”及当前可用的具体网卡列表（如en0/en5），以接口name+index匹配，不将“Wi-Fi/有线”当作精确网卡约束。
- NativeNetworkInterfaces仅在设备窗口打开期间运行Swift/C两种公开NWPathMonitor；候选必须同时出现在两个公开API的清单中，最多64项。C回调以递增序号丢弃迟到更新，关闭以generation隔离旧monitor。
- NativeInterfaceBinding保留Swift NWInterface及C nw_interface_t各自的原生句柄。Swift NWParameters.requiredInterface和C nw_parameters_require_interface分别设置，不使用私有对象桥接，也不以source-address绑定冒充接口选择。
- 初始TCP配对、新pinned Complete连接、TCP/QUIC main、TCP回退、独立Bulk及本进程内重连均沿用该精确约束。参数创建前以if_nametoindex重新验证名称与索引；网卡消失不静默切换到另一块网卡。
- 默认自动路由。用户选择保存为可缺省的networkInterfaceName，旧设置文件可继续读取。保存选择不启动网络，UI仅允许在无配对/连接尝试时修改；修改取消旧自动重试意图。
- 手动“重新连接”采用新选择；自动重试保留原绑定。窗口关闭停止清单monitor，已连接owner保留不可变binding。选中的接口暂不可用时保留选择并显示不可用，用户可明确改为自动。
- 诊断区分selected_interface与实际owner绑定的bound_interface；它们是本地配置，不是对端身份。

全部Swift产品构建通过；未执行测试/权限请求、双机、拔插、IPv6 Link-Local、VPN/桥接、Intel与macOS15运行验收。路径观察与主动关闭旧会话已在后续阶段加入，见下文；heartbeat/lease期限仍作为既有边界。该功能不能单独作为替换现用客户端的证明。

## 路径变化时的会话边界

TCP main和QUIC main每个flow注册公开path/viability回调；TLS ready时保存该连接的实际local/remote端点、使用的接口类型与源地址所属接口。对源地址仅用AI_NUMERICHOST/getifaddrs本机映射，不发DNS，也不把NWPath里所有潜在网卡当作当前实际网卡。成本/质量提示改变本身不会改变路径身份。

回调在主actor重读当前path，避免使用actor跳转前的旧path快照。实际端点、源接口或使用类型改变，以及连接不可用时，停止整个TCP peer或QUIC group，经现有main.close同步关闭输入捕获/执行gate和关联Bulk，清空旧待发输入/业务；新owner准备等待旧输入执行线程完成释放。已开启自动恢复时才走既有有界重连，每次新binding/Ready/授权，不把旧lease迁到新路径。

开发App给出“网络路径变化，旧会话已关闭，控制和传输已停止”的原因；诊断保留旧连接的实际端点、source接口和类型。没有承诺OS回调到达之前绝无在途事件，也没有把sink返回当作目标应用实际释放证据。

本阶段全部Swift产品仅构建通过；未跑路径监听、断网、拔插、Wi-Fi切换、QUIC迁移/迟到事件、按键保持与并发传输测试。主动候选路径探测/切换仲裁、地址簇恢复与双机故障验收仍未完成。
