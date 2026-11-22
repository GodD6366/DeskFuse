# 本机图片文字识别边界

Phase 0A 本地 Vision 路径，仅显式点击“识别图片文字”后运行。未开启自动扫描，不读取网络图片，不把 OCR 视为任何远端授权，也不改原剪贴板快照。

## 数据路径

`HistorySession` 从历史库 prepare 并校验完整 Blob，再取 PNG（优先）或 TIFF。图片内容 hash 与识别结果绑定；同一内容已存在结果时返回缓存。一个会话最多一笔识别，主线程只更新进度和原生控件。首轮原位 actor 实现的 Vision 常驻成本未满足候选预算，目前改为按需 worker PoC，进程/权限边界先记录在 [ADR-003](../../docs/v2-native/ADR-003-process-model-and-memory-reclamation.md)。

`OCRWorkerClient` 在后台执行阻塞管道 IO，只启动同 bundle `Contents/Helpers/DeskFuseOCRWorker`，无 shell 或外部命令参数。子进程独立串行 actor 执行 ImageIO/Vision。输入是匿名 stdin 的4B LE长度+<=128MiB图片，写完关闭；helper必须读到准确长度和EOF。输出是单份版本化JSON，父进程最多接收512KiB（覆盖64KiB文字被JSON控制字符转义后的膨胀），再次验证版本、退出状态和文字长度。stderr不转发到产品诊断。

父进程30s watchdog或任务取消会SIGKILL并wait子进程，SIGPIPE按写管道局部禁用，避免子进程早退杀死主App。worker自身也有30s watchdog，父进程强杀后不会永久留存。进程只是资源隔离，仍是同一用户权限，不是安全沙箱。App关闭会话拒绝晚到存库；关窗可以完成已经明确发起的识别并存库，释放的窗口不重新加载详情。没有隐式回退到主App内Vision。

`OCRWorkerClient.close()`关闭接收入口、取消当前operation并等待同一个Task完成kill/wait；即使调用close的Task已经取消，也须等回收和终态诊断完成。HistorySession先await它，再关闭/解锁SQLite。匿名管道未用的父端在launch后明确关闭，最大128MiB输入遇到子进程早退仍能以EPIPE返回，不会让父进程收SIGPIPE或因自持读端而永久阻塞。

通过图片头读取宽高，拒绝任一维 >32768 或总像素 >40,000,000，再将最长边缩至 2560 后识别。OCR瞬时输入上限128MiB，长期provider缓存仍<=8MiB，且 ImageIO/Vision 内部分配不由这个缓存大小约束。图片头检查和降采样降低常见资源开销，不构成对任意恶意图片/系统解码器的硬内存或时间保证。

Vision 使用 accurate、自动语言检测和系统语言修正。最多取 1024 行第一候选，结果 <=64KiB UTF-8；超限保留完整可容纳的行并标注部分结果，不在 UTF-8 字符中间截断。空结果同样缓存并明确显示“没有识别到文字”；这不是失败。当前没有重识别/语言选择/置信度 UI，准确率不作普遍承诺。

worker内`autoreleasepool`释放图像/request临时对象，进程结果返回后立即退出并由父进程reap。首轮进程内基线证明仅`autoreleasepool`不能强制Vision模型、Metal/分配器或系统服务归还内存；资源门禁以实际主App、worker及总成本样本为准。

## 持久化与复制

历史库 schema 2 增加 `history_ocr` 与独立 `history_ocr_fts`。schema 1 升级在事务内创建新表，保留原历史/Offer/Blob/文本索引；不读取 v1 客户端数据。OCR 记录 image SHA-256、文字及 partial 标记，提交时核对本历史仍包含该本地图片 hash。原 Offer 的格式/长度/hash/Blob ID 和内容完全不变。

每条派生文字 <=64KiB，所有 OCR text payload <=32MiB，达到上限事务回滚并返回明确错误，不驱逐原图或伪装成功。此预算不包含 FTS、SQLite 页面、WAL 或总磁盘物理开销；整库预算仍是后续门禁。

>=3 字符搜索合并原 FTS 与 OCR FTS 的历史 ID，结果按历史最近使用排序并去重；短查询用原 preview/OCR 文本的转义 LIKE。历史淘汰同步清理 OCR 和 OCR FTS。图片列表带图标，标题优先用原文字，其次 OCR 预览；详情仍能识别为图片。

正常“复制”发布原格式；独立“复制文字”只发布识别文本。它是显式同步用户动作，不把识别结果偷偷替换为新源快照。复制后旧图片 provider 的 generation 监测会释放旧 current 保护。诊断仍不包含原文或识别结果。

## 验证与范围

Swift Testing 使用真实像素缓冲绘制 `DeskFuse OCR 7429` 并编码 PNG，实际 Vision 识别、搜索、重开持久化和原 Offer/字节保持均有断言。另检查取消/无效图片、错误 hash/超长结果拒绝、原词与 OCR 词搜索去重、更新 OCR 不覆盖原词、schema 1 升级及随历史清理。

真实 .app 自检验证识别、搜索定位图片、原 PNG 不变及“复制文字”的精确内容，并生成 `history-ocr.png`。资源探针使用 1 张首次图片和 5 张不同批量图片，各观察 30s/5min，并保持同进程双 TCP mTLS 端点与历史库；系统模型缓存可能已被前序测试预热，不能称为系统冷模型测试。

生命周期测试另覆盖真实helper无效图片、组件缺失、超时/主动取消后的kill+wait、启动前取消不派生进程、空/超大/错误版本/非零退出。worker退出前回报自身RSS/physical footprint，父进程保存最多32笔无内容测量；这是退出前采样，不是峰值，也不与跨时刻主App样本相加冒充同时总量。

每个client另保存最多32笔终态attempt，包含launch/send-image/read-reply/wait-exit/validate-reply阶段、完成/父watchdog/子watchdog/取消/启动/IO/协议/Vision失败分类、PID、请求/响应字节数、elapsed、退出原因/状态和reap。中断记录被中断时的阶段，不被之后的wait-exit覆盖。App复制诊断只取最近6笔，无图片/识别文字/原始stderr/错误localizedDescription。Vision失败只回传安全域和数字错误码，不再一律冒充图片解码失败；子watchdog的124退出单独分类为超时，而不是JSON缺失。

新增5项测试及完整135项回归见 [生命周期/诊断证据](../../docs/v2-native/evidence/2026-11-22-ocr-attempt-lifecycle/README.md)。这为下次间歇失败提供直接证据，不证明旧冷初始化问题已消除，也不改变原设备选择/30s预算。

尚缺大规模图片/语言/旋转/复杂版式准确率矩阵、持续负载/CPU/能耗与最低系统/Intel 测量。平台识别和原生截图不替代 general pasteboard 应用矩阵或人工 VoiceOver/键盘验收。生产helper签名、沙箱/权限、启动和打包验收须单独完成；当前开发App使用ad-hoc签名。
