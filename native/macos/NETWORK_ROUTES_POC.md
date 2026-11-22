# 精确网络接口选择

本阶段实现功能和构建，不运行接口枚举/实际连接或测试。

- 设备窗口提供“自动选择”及当前可用的具体网卡列表（如en0/en5），以接口name+index匹配，不将“Wi-Fi/有线”当作精确网卡约束。
- NativeNetworkInterfaces仅在设备窗口打开期间运行Swift/C两种公开NWPathMonitor；候选必须同时出现在两个公开API的清单中，最多64项。C回调以递增序号丢弃迟到更新，关闭以generation隔离旧monitor。
- NativeInterfaceBinding保留Swift NWInterface及C nw_interface_t各自的原生句柄。Swift NWParameters.requiredInterface和C nw_parameters_require_interface分别设置，不使用私有对象桥接，也不以source-address绑定冒充接口选择。
- 初始TCP配对、新pinned Complete连接、TCP/QUIC main、TCP回退、独立Bulk及本进程内重连均沿用该精确约束。参数创建前以if_nametoindex重新验证名称与索引；网卡消失不静默切换到另一块网卡。
- 默认自动路由。用户选择保存为可缺省的networkInterfaceName，旧设置文件可继续读取。保存选择不启动网络，UI仅允许在无配对/连接尝试时修改；修改取消旧自动重试意图。
- 手动“重新连接”采用新选择；自动重试保留原绑定。窗口关闭停止清单monitor，已连接owner保留不可变binding。选中的接口暂不可用时保留选择并显示不可用，用户可明确改为自动。
- 诊断区分selected_interface与实际owner绑定的bound_interface；它们是本地配置，不是对端身份。

全部Swift产品构建通过；未执行测试/权限请求、双机、拔插、IPv6 Link-Local、VPN/桥接、Intel与macOS15运行验收。路径变化时的主动撤权另在后续阶段实现，当前仍有heartbeat/lease期限作为既有边界。该功能不能单独作为替换现用客户端的证明。
