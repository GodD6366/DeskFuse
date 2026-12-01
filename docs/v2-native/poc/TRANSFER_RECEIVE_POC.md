# 文件接收暂存与续传实现

Phase 0A 实现，按当前用户要求先完成功能、集中测试。本阶段仅编译检查通过，未运行测试或故障验收，不宣称文件传输可替换现版。

`TransferReceiveStore` 显式接纳固定 manifest 与 source DeviceID，持久化后拒绝同 transfer UUID 的换源或换清单。目录独占、8 job 和默认 1GiB 总 payload 配额；数据保存在 0700/0600 私有扁平 index 文件，不接收远端绝对路径，不发布未完成文件 URL。

每块严格对应 manifest 的固定16KiB边界/实际长度。先写 payload 并 fsync，再追加并 fsync 固定44字节块记录，才返回持久块确认；完整文件最后一块后执行有界 SHA-256 验证，全部文件通过后才返回 verified。原样重传幂等；不一致重传/IO/完整性错误阻断该任务并记录失败，显式 retry 重新恢复。

重开按固定 header 绑定清单 hash/source，每次只读一条记录，重新计算已确认块的实际 hash。截断尾记录、丢失/损坏块不进入恢复位图；整文件最终 hash 错误则重置该文件。恢复日志经过原子替换/目录同步，缺失或超大内部 payload 重建/截断，已完整对象仍需完整验证。内存为位图与固定32字节块 hash 表，无全文件 Data；missingChunks 最多返回256项。

close 保留已确认部分供后续授权会话恢复；remove 先原子重命名成删除墓碑，重启清理中断删除，避免加载半份任务。接纳或删除的目录提交出现不确定失败时停止 store，避免未计入文件绕过配额。正常取消、来源断连与本地引用保护由后续业务 owner 接入。

尚未接网络/原生 App、未物化本地目录树、未发布文件剪贴板引用；磁盘满、强杀/断电、吞吐与跨机均未测试。完整磁盘预算不等于此处 payload 配额。

本阶段实际执行：`swift build --package-path native/macos --product DeskFuseNativeApp`。没有运行测试、发布或改安装。

## 完整本地文件物化与保护

新增 `materialize`：仅verified任务可用，按已验证相对清单用descriptor-relative操作构建私有树；每个文件复制时再次完整hash，文件/目录同步后以排他rename提交`files`。不继承可执行权限/ACL/硬链接，保留空目录和空文件。返回前核对根目录实际inode与URL匹配，不把源端路径当成本地文件。

再次发布已物化文件前检查精确目录子项和文件完整hash；本地消费者修改后拒绝再次发布，不静默覆盖用户修改。每次物化返回一个持久保护token（最多32），references文件原子更新。活跃保护禁止删除；重启保留保护。释放保护不自动GC已物化树，显式清理还需`allowMaterialized`，避免消费者刚取得路径就被删除。后续App需将token生命周期绑定pasteboard/拖出并提供本地清理入口。

物化产生第二份payload，接纳、物化与重启配额均计入双份；仍不包含目录/日志/元数据完整磁盘预算。删除墓碑和中断物化仅在内部拥有的目录树内按fd/no-follow/项目深度预算回收。物化重启恢复、权限/磁盘满、消费者改写及剪贴板交互尚未测试。

本阶段仅运行`swift build --package-path native/macos --product DeskFuseNativeApp`，未运行任何测试，未启动App或发布。
