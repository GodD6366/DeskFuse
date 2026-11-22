# 输入执行回执与往返诊断

本阶段仅实现和构建，未启动捕获、注入或测试。不把旧网络输入证据当成本阶段结果。

- 新能力 `inputReceipts = 64` 必须与 `input` 一起在当前main协商；未协商时不发送回执，收到回执也拒绝。现有输入PoC默认能力不变。
- 候选InputLease tag9为 `applied(leaseID, sequence)`；仍包在已校验当前ControlBinding的ControlMessage中。sequence沿用可靠输入序号，不改变Transition/Motion合同，不授予或续期任何lease。
- 输入专用线程在model接受可靠命令、sink.apply正常返回后，向既有有界observation记录附加lease/sequence；失败/撤权不生成applied。
- Target从既有10ms monitor收集最高已处理序号，最多20Hz合并回报，同时最多一个回执Task。Control背压只延后诊断，不为了一个回执撤销正常输入。发送前重新核对本地接收许可、generation、lease和期限；撤权/停止取消回执Task，close等待收尾。
- Source在可靠消息进入本机发送队列前记录单调时间，保留最多128个序号时间戳。applied不得超出本机已发送序号，旧lease/已处理回执不影响新lease；匹配时记录最新/最大往返及回执样本数。新lease重置统计。
- 设备诊断区分 `control_rtt_ms` 与 `input_sink_round_trip_ms` / `input_sink_round_trip_max_ms` / `input_receipt_samples`。

往返包含本机发送排队、去程、目标线程处理、10ms观察/20Hz合并、回程与Control/信任检查排队，不做跨设备时钟相减。样本是合并后的可靠消息，不覆盖每个Motion Datagram；最大值也只是这些回执样本中的最大值。sink返回尤其CGEvent.post返回不证明前台应用已消费事件，因此不能直接用作物理输入P99/单向延迟的验收。

本阶段 `swift build --package-path native/macos` 全部产品构建通过；协商/迟到回执/撤权、真实应用延迟、并发Bulk、两机故障和资源成本留待集中测试。
