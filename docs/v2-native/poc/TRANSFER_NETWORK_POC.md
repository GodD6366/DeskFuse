# 文件与文件夹网络业务实现

Phase0A 功能实现；按用户要求先补齐一期、最后集中测试。本批仅执行编译检查，未运行单元/网络/App测试，不以之前的回归数量证明本实现已验收。

## 已接通路径

原生设备窗口新增最小功能入口：每次连接默认关闭文件接收；选择文件/文件夹创建私有不可变快照，公告目录清单；接收端显式下载、取消/继续、完成后复制文件至本机剪贴板。已保存源快照可重新公告，重启/重连后接收进度从同source/manifest恢复。发送端可移除快照；接收端清理需本地确认，仍被剪贴板引用时拒绝删除。

`TransferLibrary`随App常驻，独立Source/Received目录；`TransferConnection`只属于一个当前可信main/peer，16项/2MiB FIFO，最多8个公告和4个源read token。各次新main重新公告授权，猜到持久transfer UUID/hash不自动允许网络读取。主连接新增transfer能力及DF2XFER1 Offer/Receipt/Withdraw，必须同时协商bulk；App接收预算2MiB覆盖最大1MiB清单。清单之外的原始源路径、URL或任意执行指令不入协议。

文件与剪贴板共享已绑定的Bulk socket，以DF2FILE1/DF2BLOB1独立解析路由。文件Pull绑定transfer/hash/request/file/chunk，Chunk最多16KiB，Done/Cancel释放源句柄。首次打开源文件仍先完整有界hash，后续保留同inode。接收端只有appendChunk数据和日志均同步后才发下一个Pull；每个文件完成后发Done回收源读取，所有文件完整hash通过后发Complete状态。单任务串行块，有界背压；候选方案中的并发多块/吞吐优化尚未实现，不宣称性能达标。

重连不会续接旧帧；重新公告同一不可变源快照，接收端以已复核的持久位图逐文件请求缺失块。随机缺口按递增chunk请求，旧请求ID不重开读取。一个main最多1024源request和1024完成/放弃的接收request；超时10s回收源句柄/暂停下载。Bulk失效保留main/输入与磁盘进度，默认不自动反复重试；用户明确继续。撤回接收权限或取消先递增本地epoch，后续磁盘await后重新判定，已受理的写入可落盘但不得发起新请求。

主连接关闭/unpair/App退出同步停止文件owner和socket，随后等待worker与read token释放，最后关App级store。源文件准备完成前不会公告；磁盘操作失败、源变化或最终hash失败不报告完成。已完整落盘内容独立于完成状态回执，断连不删除已确认块。

## 本地文件引用

「下载并复制」只从 verified 任务生成已校验本地目录树，并将接收端私有缓存的原生 public.file-url 列表写入剪贴板；发布前检查 pasteboard generation。文件 marker 绑定本地保护 token；所有权改变释放，退出保留当前引用供下次启动核对。剪贴板同步使用单独协商的文件清单公告，只发布相对路径和哈希，不发布源端路径或未完成的文件 URL。Finder ⌘V 使用带代次的占位触发下载，经一次 Finder 目录查询和完整校验后写入同卷暂存目录，再以不替换目标的 rename 交付。详见 [使用说明](../MACOS_DEV_GUIDE.md)。

## 未完成与集中测试清单

- 当前功能仅编译通过；真实双Mac、断线续传、空文件/纯目录、混合剪贴板Bulk、取消/撤权/旧帧、磁盘满、强杀/断电与引用生命周期待集中验证。
- 目录完整快照、接收数据与物化双份payload各自预算不等于整App磁盘预算；需补空间预检、日志/DB预算与用户策略。
- 大清单main延迟、固定块fsync成本、并发块与输入公平限速/RTT、QUIC文件业务仍待实现/测量。
- 文件元数据/包/资源fork/ACL策略仍仅字节与目录，不承诺无损迁移所有macOS文件类型。
- 其它一期自动同步、设备发现/跨屏、HID、音频、工作流与迁移继续推进，当前不能替换现用客户端。

实际编译命令：`swift build --package-path native/macos --product DeskFuseNativeApp`。未运行测试、安装替换、发布、push或tag。

## 后续：流水分块与卷空间预检

现已将接收窗口扩为4个固定16KiB块，允许连续Pull覆盖网络往返等待；最多64KiB有效载荷在途，业务/磁盘仍单FIFO执行。每个块仅在payload和receipt均fsync后释放窗口槽；同一文件共用已校验reader，全部请求完成后Done，再进入下一个文件。不是4个并行磁盘worker，也没有改变最终全文件SHA-256验证。取消、超时和断连退休请求，重连只按重新校验的持久位图续传。

`TransferDirectory.requireAvailable`以fstatfs查询已打开的实际卷；发送快照按文件预检，接收admit考虑已有未写字节/44B块日志，append再次检查，物化考虑另一份内容及目录开销。保留64MiB余量，不足提示释放空间再继续。这是预检，不是OS分配/预留，也未完成历史+源+接收的全App统一配额。

仅构建原生App，不运行功能/负载/磁盘满测试；流水正确性、取消竞态和吞吐留待集中测试。

> 2026-11-22：接收端已改为最多两个独立 request/reader 文件通道（每路 4 块），可靠状态与 bulk 数据分队列，详见 [PARALLEL_TRANSFER_IMPLEMENTATION.md](../PARALLEL_TRANSFER_IMPLEMENTATION.md)。本文“单任务串行块/单 FIFO”描述已被替代。
