# 文件接收暂存与续传实现

Phase 0A 实现，按当前用户要求先完成功能、集中测试。本阶段仅编译检查通过，未运行测试或故障验收，不宣称文件传输可替换现版。

`TransferReceiveStore` 显式接纳固定 manifest 与 source DeviceID，持久化后拒绝同 transfer UUID 的换源或换清单。目录独占、8 job 和默认 1GiB 总 payload 配额；数据保存在 0700/0600 私有扁平 index 文件，不接收远端绝对路径，不发布未完成文件 URL。

每块严格对应 manifest 的固定16KiB边界/实际长度。先写 payload 并 fsync，再追加并 fsync 固定44字节块记录，才返回持久块确认；完整文件最后一块后执行有界 SHA-256 验证，全部文件通过后才返回 verified。原样重传幂等；不一致重传/IO/完整性错误阻断该任务并记录失败，显式 retry 重新恢复。

重开按固定 header 绑定清单 hash/source，每次只读一条记录，重新计算已确认块的实际 hash。截断尾记录、丢失/损坏块不进入恢复位图；整文件最终 hash 错误则重置该文件。恢复日志经过原子替换/目录同步，缺失或超大内部 payload 重建/截断，已完整对象仍需完整验证。内存为位图与固定32字节块 hash 表，无全文件 Data；missingChunks 最多返回256项。

close 保留已确认部分供后续授权会话恢复；remove 先原子重命名成删除墓碑，重启清理中断删除，避免加载半份任务。接纳或删除的目录提交出现不确定失败时停止 store，避免未计入文件绕过配额。正常取消、来源断连与本地引用保护由后续业务 owner 接入。

尚未接网络/原生 App、未物化本地目录树、未发布文件剪贴板引用；磁盘满、强杀/断电、吞吐与跨机均未测试。完整磁盘预算不等于此处 payload 配额。

本阶段实际执行：`swift build --package-path native/macos --product DeskFuseNativeApp`。没有运行测试、发布或改安装。
