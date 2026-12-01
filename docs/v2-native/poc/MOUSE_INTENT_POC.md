# 鼠标档案与受控端意图解析

2026-11-22：本阶段实现功能代码与编译，不运行测试、App、输入注入、IOKit或真实鼠标操作。

## 已接入

- `MouseProfile` 保存稳定UUID、正整数版本、全局及受控端bundle ID规则。单档案最多256个映射、32个应用，单会话最多16个档案；动作是语义copy/paste/undo、桌面导航、显式HID键组合、鼠标按钮、滚动或工作流ID。远端不能提交可执行路径或本机快捷指令ID。
- `MouseProfileStore` 复用私有目录租约、受限读取和原子写入，只保存声明式本机档案。连接授权、Ack和按压状态不持久化。尚未接档案编辑器及App启动加载/修改入口。
- 主会话新增 `mouseProfiles` 能力位及类型化 `MouseProfileSync/Ack/request` 消息，经过既有pinned mTLS、双Ready、binding及发送前信任重读。档案JSON采用独立magic并限64KiB，尚非冻结跨栈格式。
- `MouseProfileConnection` 在开发App输入连接建立时创建，有界FIFO最多16条/256KiB，重复待发消息合并。只有完整档案安装到输入线程共享context后才排队Ack；同版本不同内容拒绝。Ack匹配UUID、版本及规范化内容SHA-256，重连清空确认状态，不以发送成功当同步完成。
- 原始 `MouseIntentEvent(profileID, profileVersion, controlID, phase, deltaX, deltaY)` 编入可靠Transition，继承最终motion累计、锚点、epoch、序号和lease校验。发送端新Down必须已获精确Ack；旧版Up/Cancel仍可释放已有按压。尚未连接真实HID++通知或提供硬件事件源。
- `MouseIntentState` 在发送端/接收模型分别检查按压配对，最多32个按住控制。租约撤销、reset、leave、断连等经既有输入线程产生Cancel并释放。
- 受控端监听本机前台应用激活通知，通过锁保护的不可变快照传到专用输入线程；线程不等待MainActor，也不直接调用AppKit查询前台应用。Down解析一次并绑定动作及完整键序列，Up/Cancel沿用该绑定，应用/配置切换不会重新解释Up。
- `MouseIntentBatchSink` 将动作展开到现有native sink；多个映射及物理键共用修饰键时实行所有权合并，最后一个所有者释放才发送Up。出现部分OS提交失败仍走原sink的紧急释放与不确定状态报告。
- 缺版本的Down发起同步请求，此次按压在执行线程绑定为无动作，后续同步不能把其Up变成另一动作。远端工作流动作当前没有本地授权接入，拒绝执行。

## 未完成与验收

本阶段不是完整鼠标增强：还需本机档案编辑/加载入口、HID++原始控制与手势来源接入、DPI/SmartShift/HiRes get/set、冲突检测、设备能力矩阵、独立恢复机制和Divert验证。未验证的Divert始终不开放。桌面快捷键依赖目标macOS本机快捷键配置；这里不证明系统或目标应用已接收。

后续集中验收需覆盖旧Ack、新版本在途、缺版本、重复/无Down的Up、按住切应用/改档案、多个按钮和物理键重叠、断连/撤权/队列失败、OS拒绝与强杀恢复。没有进行实机测试或性能/内存验收。

编译：从本次源码快照排除其他Agent未完成的Migration/HIDPP，并使用已提交的Workflow源码，运行 `swift build --package-path /tmp/deskfuse-native-integration-snapshot`，全部Swift产品通过。只为保持现有InputPoC可编译补充了新枚举分支，未运行它。格式检查为 `git diff --check` 与 `git diff --cached --check`。
