# v2 开发状态与下一门禁

## Windows 原生预览（2026-12-03）

已新增 `native/windows/`：C++23 + Win32 + OpenSSL 的进程内 Windows 客户端，完成身份/TLS、
Pairing、TCP 复用、双向剪贴板与双向键鼠协议；剪贴板为文本/PNG/HTML/RTF ≤1MiB，
Windows 控制 Mac 使用低级 Hook，Mac 控制 Windows 使用 SendInput。已在 macOS 上用真实
Swift 核心验证配对/主连接/剪贴板/输入线格式，未在 Windows 实机验证 WIC、剪贴板、
SendInput、Hook、UIPI、锁屏和签名安装，也未接 QUIC、服务/Agent、mDNS、文件与音频。
详见 [Windows 实现](WINDOWS_IMPLEMENTATION.md)。该端不改变 macOS 发布内容。


更新：2026-11-22。macOS 一期继续补齐日常替换所需的操作闭环：原生 App、输入、剪贴板/历史、文件、音频与工作流均有生产代码入口；当前交付是供人工验收的独立开发版本，尚未公开发行或替换已安装版本。按用户最新要求，Agent 完成实现、静态编译和阶段提交，实机验收由用户执行。v1 源码、安装、数据及发行入口保留。

## 继续推进替换能力（2026-11-22）

| 本地提交 | 本阶段实现 | 实际验证 |
|---|---|---|
| `cc9a1df` | 自动历史、手动记录、多 peer 同步合并同代采集请求，不争用单 worker | App 编译 |
| `d1c0481` | 持久保存可信连接位置/传输选择，默认关闭的逐 peer 启动恢复，手动复用上次位置 | 全包和测试目标编译 |
| `246b921` | 迁移直接读取停止并 checkpoint 的 v1 SQLite settings 表，合并同数据库历史源、保护完整备份 | 全包和测试目标编译 |
| `c935bd4` | 设置集中展示输入/麦克风权限与 Secure Input 阻断、处理与反馈入口 | App 编译 |
| `45c1a74` | 历史单条确认删除入口，保持收藏/列表/剪贴板/任务/Offer 保护 | 全包和测试目标编译 |

本阶段只编译，没有运行测试、App、helper、网络、输入、权限请求或真实数据迁移。连接启动恢复不恢复业务权限；迁移仍使用显式离线配置及审核激活。最新实现说明：[采集合并](HISTORY_CAPTURE_COALESCING.md)、[连接恢复](CONNECTION_RESTORE_IMPLEMENTATION.md)、[SQLite 迁移](MIGRATION_CLI.md)、[权限设置](PERMISSIONS_SETTINGS_IMPLEMENTATION.md)、[历史删除](HISTORY_DELETE_IMPLEMENTATION.md)。

替换目标保持未完成：下一批继续核对迁移与音频组件的用户操作闭环；真实双机、权限撤回、输入/硬件恢复及音频加载验收由用户执行，不能用本阶段编译结果代替。正式发行、版本号、tag、推送和生产安装不在本任务执行范围。

## 最新功能批次（2026-11-22，仅编译）

以下为当前阶段状态，早期 PoC 条目的测试数量仅是当时证据，不能自动用于此后改动。按用户要求，功能优先、集中测试随后进行；不发布、不推送、不替换安装、不读取真实迁移数据。

| 已提交批次 | 实际功能 | 仍未覆盖 |
|---|---|---|
| `1c284e5` / `cd3e226` | 工作流编辑、执行、取消、冲突恢复，以及可信 main 上定义/墓碑的摘要确认与持久分页同步 | 跨设备运行验收、共享结果业务及远端触发接线 |
| `8f4004c` | 图片/文件输出形态、文字 result.txt、原目标/焦点/权限/generation 校验后发送粘贴、显式结果清理 | 目标应用是否插入、多项格式消费、权限与焦点真实矩阵 |
| `0cc517e` | HID++ 能力发现及 DPI/SmartShift/HiRes 参数读写回读、最小功能入口 | Divert/软件通知目标保持关闭，实机/官方驱动冲突及恢复证据缺失 |
| `59aeaef` / `89f9302` | 受保护备份、暂存、排他发布、日志恢复/撤回，以及离线只读 v1 历史转换、内容与 Blob 校验报告 | 安装/首次启动接入；真实数据/断电验证；完整设置转换仍在推进 |
| `c39201b` / `f045eb8` | 音频授权/会话/jitter/PLC/drift/DSP，静态 vendored Opus，显式 CoreAudio 采集 | 真实编解码和采集、硬件/音质/延迟验收 |
| `81caceb` / `5158c42` | 独立采集/渲染管线、过期发送门禁、协商/断流关闭，以及显式环境失效观察器 | 驱动安装/升级/回退、睡眠/热插拔与端到端实测 |
| `ddb7ed8` / `c83cd7b` | schema v3 标题、命名列表与有序成员，v1 元数据迁移；HistorySession API 和列表分页搜索 | 历史集合 App 操作入口正在集成；真实库验收未做 |
| `52af216` / `c83cd7b` | 本机规则、Carbon 热键、冷却/去重/防回环、App 编辑/导入导出/活动日志；关闭总开关也可加载编辑；按执行者取消 | 主要工作流输入读取已隔离；发布恢复/结果清理的旧同步读取仍待处理；远端触发和 AppIntents 未接 |
| `b595565` / `b2f167d` | 主会话绑定的音频 request/state/stop、隔离 QUIC/TCP 媒体通道、双向独立同意和设备/静音功能入口 | 网络、真实 Opus/设备及端到端验收 |
| `74aa483` / `86e875b` | broker fd passing、私有匿名共享内存、HAL 虚拟麦克风；修正原始 Float32 buffer/sample-frame 时间戳及 reader 所有权 | broker 默认签名 requirement 未配置时拒绝服务；未安装/加载/签名；驱动生命周期和系统接线仍待完成 |

补充已提交批次：

- `83a62f5`：历史/分享/自动记录采集进入一次性剪贴板 helper，默认 500ms watchdog、SIGKILL + reap、私有文件长度/哈希复核，错误与回收诊断可见。工作流读取隔离正在下一批完成。
- `8475e8d`：历史标题与命名列表操作入口、成员增删及分页筛选。删除列表保留历史内容。
- `e143036`：睡眠/锁屏/用户会话失活时退休旧 pairing/main 与业务 owner；恢复只允许按原自动重连选择创建新会话，不恢复输入或音频授权。
- `390f902`：显式开启输入时取得旧 App 的实例 flock；旧版运行时拒绝原生版输入，释放前等待输入线程关闭。保守粒度是整个 v1 App，不只是其输入服务。

- `8e679f2`：严格 v1 工作流/目录/规则、布局和鼠标映射转换为 v2 待审核模型，保留 tombstone/clock/conflict、默认禁用触发与授权；大整数精确解析。未接安装器与首次迁移入口，不能完整表达的值明确 blocked/partial 并保留备份。
- `eb38ff2`：本机鼠标配置 actor 库、精确版本编辑/删除、受限导入导出与认证 main 的显式发布/Ack 状态。表单仍在接入；Divert/硬件通知与本机工作流授权不由配置库自动开启。

- `50b3742`：工作流手动/自动/热键/远端准备输入通过一次性 helper；支持 Finder 多文件 URL，最多一个在执行和一个等待采集；原 generation/目标在执行前后复核。
- `25570b4`：历史 Quick Look 与原格式 NSItemProvider 拖出，异步准备、私有预览文件、可取消请求与 5 秒空闲缓存清理。未执行实际 Quick Look 或拖拽。
- `8929cf3`：鼠标配置真实表单、保存/复制/删除/导入导出/显式发布，保护未保存草稿；硬件截获仍保持关闭。

- `4f38f2a`：历史按天策略和来源 bundle ID 排除设置，旧设置默认不启用删除；每分钟最多清理 200 项，尊重收藏、列表、当前剪贴板及活跃传输保护。v1 天数/排除列表可转为待审核偏好，快捷键仍需重绑。

完整隔离快照的 `swift build --package-path <snapshot>/native/macos` 通过。Opus vendored 树 `shasum -a 256 -c SHA256SUMS` 通过；保留上游源码末尾空行，第三方目录单独用 `core.whitespace=-blank-at-eof` 检查，其余提交 `git diff --cached --check` 通过。未运行测试、PoC、App、系统剪贴板、事件注入、麦克风、IOKit 或驱动。

本轮集成收尾已完成的本地提交：

| 提交 | 代码交付 |
|---|---|
| `0e61296` | ISO/JIS/CapsLock/修饰键、滚动位置/双击，权限与 Secure Input 撤权 |
| `65c11f8` | 启动 marker、发布恢复、结果清理引用检查统一进入 disposable helper |
| `35cb387` | 双文件各 4 块窗口、状态优先、剪贴板/文件公平发送 |
| `fa07780` / `a8ee646` | 离线迁移 CLI、固定计划 bundle、大历史/Blob 流式保存加载与恢复发布 |
| `2166b91` | HID++ REPROG_V4 通知/状态 manifest、独立恢复 helper |
| `75fa564` | 音频安装/修复/卸载/回退/recover 的 receipt/journal 事务工具 |
| `a6c196e` | 非激活 NSPanel + NSCollectionView 历史浮窗与默认关闭的全局快捷键 |
| `ece296c` | SQLite/WAL/FTS/Blob/staging 总磁盘预算与保护引用回收 |
| `bfdf63d` | 当前 main 授权远端规则、run 级取消、有界结果与 TCP/QUIC 独立文件 Data 流 |
| `a43e4cd` | 多显示器任意二维矩形、边段路由、缩放、持久化与最小编辑器 |

最后集成批次已本地提交：

| 提交 | 代码交付 |
|---|---|
| `eac6f1e` | 多屏、远端工作流与 HID helper 的 App 组合入口 |
| `88db937` | 最多 8 个 peer 独立业务会话、单输入仲裁及释放屏障、自动剪贴板一次采集后分发 |
| `f049430` | 迁移审核后激活到真实 v2 stores、冲突策略与 journal 回滚 |
| `d279723` | 本机工作流 AppIntents、真实 SDK metadata 与隔离验收包构建 |
| `6d94d04` | 历史库打开前不自动执行可能放大磁盘占用的 full VACUUM |

最后补齐：最多 8 个可信 peer 各自持有业务会话，单输入仲裁器跨 peer 先释放旧租约、排空输入线程与 HID helper 再切换；迁移新增 activate-review/rollback-review 写入真实 Settings、Workflows/Catalog、Workflows/Automation、Peers/MouseProfiles；AppIntents 实体/perform 和 SDK Metadata.appintents 已进入开发包构建。

代码交付仍有明确边界：HID++ 默认门禁关闭，仅提供显式开发验收，未生成硬件 recovery evidence；开发 App ID 与生产音频 broker 固定 requirement 不同，音频验收需指定 Team 签名的隔离 App 构建；迁移仍是显式离线工具，不自动覆盖生产目录；v2 Windows 尚未交付。

这些代码批次没有运行测试、App、helper、网络、剪贴板、输入注入或真实数据迁移。AppIntents 构建脚本已实际提取 metadata 并 ad-hoc 签名隔离开发包，没有启动 App。用户实机验收入口、构建证据和边界见 [macOS 验收交接](MACOS_ACCEPTANCE_HANDOFF.md)。历史 RSS/性能候选门禁未通过的旧结论不会被编译结果覆盖。

详细入口：[工作流同步](WORKFLOW_SYNC_IMPLEMENTATION.md)、[结果发布](WORKFLOW_PUBLICATION.md)、[历史迁移](LEGACY_HISTORY_MIGRATION.md)、[音频实现](AUDIO_IMPLEMENTATION.md)、[执行管线](AUDIO_PIPELINE_IMPLEMENTATION.md)。

## 历史阶段交付记录


- `native/macos/Package.swift`：最低 macOS 15，Swift 6 语言模式；现静态编译固定版本 libopus，无 Rust/Go/WebView 运行时链接。
- `DeskFuseCore/Input/`：单 Target 的租约、session/generation/身份/display/topology 检查；累计四维运动；可靠屏障、快照和撤权释放批次。
- `Tests/`：确定性边界测试与可运行故障 PoC。独立接收器积分核对 1,000 个固定种子、8,000 个 epoch、256,000 个源样本，包含每 epoch 最后 Datagram 丢失、乱序、重复和未来 Motion 先到。
- `interop/run-native-input-poc.sh`：一条命令运行测试与 release 模式 PoC，保存环境、源码 SHA-256、原始日志与 JSON 报告；结束时重新校验源码哈希。
- `DeskFuseCore/Identity/`：原生软件 P-256，自签证书、标准 SPKI pin、完整指纹、短期有效性及显式自签名校验；续证不改变 DeviceID。
- `DeskFuseCore/Pairing/`：双端核验/context/nonce、PendingPin、新 pinned 连接 Complete、原子信任文件/撤销/本地解除、单边提交恢复及独立双 Ready 状态。未将这些模型接成完整网络配对 UI。
- `DeskFuseCore/Transport/` 与 `interop/run-native-auth-poc.py`：原生 TCP/QUIC 单机真实 mTLS，双方 pin/缺少证书/配对窗口等 12 项检查；证据包含实际 TLS 1.3/ALPN 与有序回显。
- `Tests/QUICChannelsPoC/`：通过公开 Network C flow metadata 验证三个活跃双向流、1MiB Bulk 与 Datagram；接收路由不依赖 Swift options 中的默认值。完整回归保持通过。
- TCP 阶段：增量外层帧、逻辑字节流、双向 OPEN/窗口/拒绝、消费信用、FIN 与有确认的 RESET、单例角色/奇偶 ID、有界队列/资源预留及调度。`NativeTCPPeer` 接入真实 socket/计时器与单笔 write；71 个测试与真实 1MiB mTLS 多流探针通过，业务消息重组/预算仍待接入。
- 剪贴板平台阶段：不可变格式/长度/完整哈希与 Blob ID、小文本内联、下载验证、有界内存缓存、真实原生 data provider 和 generation 隔离。79 个测试与跨进程 named-pasteboard 读取通过；回调只读缓存，miss 明确返回不可用，显式物化后重发。未修改用户当前剪贴板。
- 历史/Blob 阶段：SQLite WAL/FTS5 trigram、外部内容寻址文件、历史去重与不可变 Offer 分表、保留承诺/收藏/current/read 保护、有界容量淘汰/拒绝、完整性校验、目录独占锁和孤立文件恢复。94 个测试及 10,000 条/2,000 张真实 PNG 数据集重开、搜索和 provider 集成通过；当前只计 payload 配额，流式大对象及完整磁盘预算仍待完成。
- 原生历史 App 阶段：真实菜单栏、AppKit/SwiftUI 窗口与独立开发 bundle；手动记录、分页搜索、引用/离线收藏、文本/图片详情、复制、诊断/反馈。窗口会话与 provider 生命周期分离，重启核对 current 保护，启动中退出等待收尾，退出物化未读 promise。98 个测试和真实 .app 自检通过；命名 pasteboard/临时数据、浅色/深色窄窗/错误状态渲染验证，不访问 v1。没有自动采集、网络或输入业务接入。
- TCP 控制会话阶段：有界 4B 长度前缀重组、探索性 Hello/Ready 编码、方向接收预算、版本/必需能力协商、当前 socket 证书绑定、双 Ready、Ping/Pong 与统一关闭。112 个测试和 7 项真实 mTLS 场景通过，含 1MiB 消息、提前业务/错误绑定/超长/缺失 Ready/未支持流/当前 socket pin 不符拒绝。仅开放投递探针，不是输入、剪贴板或文件授权；尚未接入 App 网络界面和 QUIC 业务。
- 本地 OCR/资源阶段：独立串行 Vision、图片像素与文字预算、schema 1→2、独立派生 FTS、原内容保持、识别文字复制；117 个测试和真实 .app 动作/渲染通过。首次/5 张批量 OCR 各测 30s/5min，20 次窗口对象释放，网络持续 Ready/心跳。**候选性能未通过**：关窗空闲 30s RSS 122.8MiB；首次 OCR 后 5min physical footprint 222.7MiB，不能以 RSS 回落至29.6MiB宣称内存达标。
- 按需 OCR worker 阶段：同bundle单请求helper、匿名有界IPC、30s watchdog/取消kill+wait、自终止、无内容测量；主App不再直接链接Vision，122项测试和统一回归通过。首次OCR后5min主Appfootprint为51.4MiB，6个worker全部reap，但活跃worker退出前footprint约242MiB；空闲30s RSS仍123.9MiB，候选门禁未通过。保留按需资源回收方向，不声称总系统/活跃峰值已验收。
- 输入执行阶段：真实专用Thread拥有model/sink，128条命令+有界遥测、单调timer、溢出/失败终止与独立紧急释放；物理HID映射、modifier/拖动/滚动精度和完整CGEvent批次构造。129项测试和四项release探针通过；默认不post、不捕获，OS投递/真实按键释放仍未验证。
- 当前进程投递阶段：显式开发自检固定postToPid(getpid())，仅键盘，AppKit只消费本marker事件；主动断连、150ms自然TTL、owner停止三条路径均实际收到Shift下/A下/A上/Shift上。130项测试和统一回归通过；无全局HID/光标/其他应用投递，无全局捕获或权限提示，尚不等同物理状态/双机验收。
- 异步窗口状态修正：OCR/收藏完成不抢回旧选择，同ID不可变详情不重复清空读取，展示/复制核对historyID，更新/恢复显式force刷新。3次App并发自检与最终130项统一回归通过；另外出现过一次OCR未完成且未入库，原因未排除，保留失败/模型装载/CPU对照证据，不扩大原超时或隐式切CPU。
- OCR尝试/退出边界：有界终态诊断覆盖启动/IO/协议/父子watchdog/取消/Vision失败，记录中断阶段/退出码/reap，不记录正文。关闭会话先取消并await worker，再解锁SQLite；135项测试和App回归通过，含最大输入早退、取消状态关闭、子watchdog、Vision分类及不保存晚到结果。冷初始化门禁仍未通过。
- 原生TCP配对阶段：受限消息/本地窗口、FIFO核验事件、独占信任写者、实际socket身份、新pinned连接Complete真实write receipt和durable trust；146项测试/五项真实配对场景通过，再建新main双Ready投递。含单边确认不授权、取消/到期/已知pin拒绝；尚未接原生配对UI或人工OOB，不替代跨机故障验收。
- 原生配对UI阶段：Cmd-2/菜单栏设备窗口、手动地址/限时等待、完整指纹多行核验、已保存记录/显式本地forget、关窗及准备中关闭回收；147项测试和真实App两个fixture窗口闭环通过，错误跨timer保留、诊断/反馈固定可达。本机保存不标在线/Ready，App主业务会话尚待接入，fixture不算人工OOB。
- App可信主会话阶段：已保存peer手动等待/连接、pinned mTLS/双Ready/当前完整trust重读后active；153项测试和实际窗口闭环通过。默认heartbeat、单peer/单main，关窗保留active但停未建立等待；本地unpair先关main/pairing再移除trust，远端EOF收尾。外部trust变化另有定时检查，尚未接剪贴板/输入/文件业务。

- App剪贴板业务阶段：独立clipboard能力/会话绑定、类型化有界消息、来源与不可变Offer校验；默认拒收、手动发送/接收历史引用、<=1MiB显式分块下载/完整校验/复制、已有本地内容复用和显式重分享。169项测试及真实App pinned主连接闭环通过；接收与下载不自动覆盖pasteboard，断连/unpair先stop队列再await读盘收尾。自动采集、Bulk/大对象、文件物化与双机general pasteboard矩阵仍未完成。

- 输入类型化路由阶段：独立input能力、租约Control消息、有界session/lease事件envelope、专用InputControl/Motion双向逻辑流与Ready后建流屏障；177项测试/统一回归通过。真实pinned连接两种控制方向均有收发，旧binding/无handler拒绝；fixture Grant仅验证路由，尚无App本机授权owner或网络到OS输入投递。

- 网络输入Target阶段：本机默认拒绝/显示拓扑/单controller、实际输入线程Grant/续约执行回执、撤回/到期/断连先关gate再释放、禁止晚到Grant、紧急释放失败不报成功。188项测试和真实App pinned网络→InputControl→专用线程→OS→自有AppKit队列三条释放路径通过；普通App仍不协商input，无全局捕获/HID/其他应用验收。

- 网络输入Controller阶段：源端显式Request/Grant匹配、保守单调TTL/自动续约、累计Motion/可靠Transition、先关capture gate再等Revoked。191项测试与真实App源端250ms租约保持600ms/Shift+A/Release回执通过；没有启动系统捕获，普通App尚未协商input。

- 捕获基础阶段：显式session EventTap/专用RunLoop、独立lease deadline、128项队列/相邻Motion合并、物理事件转换/marker过滤/紧急返回；198项测试和统一回归通过。新增可靠50ms快照，模拟丢掉全部Motion仍结算最后位移。**没有启动全局tap**，仅模型/构建验证，普通App尚未接入，TCC/硬件/抑制恢复仍未验收。

- 原生输入入口阶段：设备窗口接显式本机接收/对端控制/返回、双权限设置、单屏描述公告与坐标夹取、拓扑变化断连、capture/Source/Target收尾。200项测试与实际App默认拒收/显示公告/无capture的Request拒绝闭环通过；界面可用入口已具备，**自动自检未开启全局tap/HID**，TCC/硬件/双Mac不算通过。

- 流式Blob接收基础：本地token/64KiB连续分块/增量hash/完整后原子文件与事务登记、4个writer预算/保护/超时/关闭重启清理。206项测试与统一回归通过，含10MiB只分块生成/校验；网络Bulk尚未接入，App下载1MiB/provider8MiB限制不变，整库预算与断电恢复仍待验收。

- 流式Blob读取基础：4个受保护token、源文件64KiB完整hash后返回、同inode分块/签名复核、连续offset/10s超时/withdraw/close。210项测试和统一回归通过，含10MiB有界读写与损坏/符号链接/在位变更拒绝；仍未接网络Bulk或大对象provider。

- 主会话绑定Bulk基础：独立pinned TCP socket、同session/generation/ticket、经main确认再双Ready、有界单笔write/5s握手/30s空闲/主关闭同步停child。217项测试与统一回归通过，含2MiB传输/错pin/提前载荷/不确认超时；仍是探针载荷，App尚不协商bulk，未解除剪贴板1MiB限制。

“释放”分别保留模型输出、CGEvent构造和当前进程AppKit回执三种证据；全局HID/真实硬件状态仍未验证。“路径切换”和“进程重启”是状态输入模拟，未拔线、未强杀远端。当前 `spec/` 不存在，PoC 类型、临时边界和日志格式均不构成冻结合同。

## 最新功能推进：剪贴板 Bulk

- 已将独立 pinned Bulk 接入原生 App 现有下载操作，>1MiB 内容不再走 main 小对象路径；不做 UI 美化。按需 ticket/端口协商、实际 main host、同时建连仲裁与失败后新 ticket 重连均已实现。
- 同一 main-peer owner 校验已公告 Offer/Blob；16KiB stop-and-wait，源端受保护读 token 与接收端流式 writer，完整 hash/fsync/事务后才发 Committed。撤权/超时/断连清理，持久 ACK 丢失仍保留本地完整内容；Bulk 故障不连带撤掉主连接与输入。
- 229项测试/22个suite及统一回归通过；真实 App 2,210,000字节文本下载/显式复制/新复制隔离/重分享通过，10MiB磁盘对象分块重分享/下载通过。普通捕获/provider仍限8MiB；文件/文件夹、断点续传、磁盘完整预算与双机验收仍未完成。

## 文件发送端快照基础

新增不可变 TransferManifest、相对路径/名称冲突检查、0700/0600 私有源快照及固定块读取；目录/空文件保留，形成过程中检测源变化，完成后原文件变更/删除不影响快照。读 token 完整 hash 后才开放，受4 reader/8 job/payload配额与目录独占保护。239项包回归及10项文件专项通过，含12MiB只分块生成/复制/重读。

这是文件功能的发送端基础；尚未连接App、main/Bulk文件公告、接收物化或续传。详细边界见 [文件快照PoC](poc/TRANSFER_SOURCE_POC.md) 与 [原始证据](evidence/2026-11-22-transfer-source/README.md)。UI开发按用户要求暂停；一期替换门禁保持未完成。

## 当前执行节奏与接收端进度

按用户最新要求：先实现一期所有功能，再集中测试；各阶段本地提交，不发布、不做UI美化。中间仅做必要编译检查，新实现不得沿用之前测试数量作为通过证据。

文件接收端新增固定清单/source绑定、逐块数据/日志同步后确认、完整文件hash、持久位图恢复/损坏块重拉、显式retry/删除墓碑与配额。仅编译通过，**未运行测试，尚未接网络/App或文件物化**。见 [接收实现说明](poc/TRANSFER_RECEIVE_POC.md)。

## 配对交互简化（用户修订）

普通App改为发起请求、接受端“允许/拒绝”原生弹窗；删除指纹显示/输入/核对操作，设备名用于弹窗与列表，后台保留完整证书pin/context/新连接Complete和独立业务权限。历史完整指纹PoC仅显式保留，不再作为产品默认交互。已更新ADR-002、协议草案与开发方案。

文件接收基础已提交`84ad629`。本次配对修改仅执行编译检查，**没有运行新旧测试**；集中测试需覆盖弹窗拒绝/关闭/到期/过期按钮/双端提交与已配对重连，不得使用此前239项结果作为本次通过证据。

## 文件本地物化基础

完整接收后按相对清单构建私有文件/文件夹树，重新完整hash、fsync后排他原子提交，返回本地URL和持久引用保护；再次发布复核本地内容，物化副本计入配额，有引用时禁止清理。中断物化/删除使用有界fd/no-follow树清理。仅编译通过，未运行测试；尚未接网络文件业务与App复制/拖出入口。

## 文件网络与原生操作入口

已接当前main的transfer能力/公告与Bulk文件消息路由、单块持久确认/缺块续传、取消/超时/断连清理；原生App提供文件/文件夹选取、接收开关、下载/继续/取消、完整本地文件复制、源快照重新公告和本地清理。文件marker及持久保护覆盖剪贴板所有权/退出重启，App级store独立于main重连。

本批仅`swift build --package-path native/macos --product DeskFuseNativeApp`编译检查，**未运行测试，尚不宣称实际传输/Finder粘贴/双机已验收**。并发块、整库预算/空间预检、输入共存限速、拖出/QuickLook和其它一期功能仍待完成。细节见 [文件网络实现](poc/TRANSFER_NETWORK_POC.md)。

## 自动剪贴板与历史记录

新增显式开启的自动历史记录与每连接自动文字/图片同步，250ms generation观察、有界最新候选、敏感/自身origin跳过、新复制与同步epoch校验；下载期间本机新复制不回写。公告32项改为滚动退休/Withdraw而非永久耗尽，持久历史不跟随删掉。手动模式与文件显式传输仍独立。

文件网络阶段已提交`0394643`。本批仅编译检查，未运行测试；自动监听、两端并发、回环与大对象/异常矩阵留待集中验证。详见 [自动剪贴板实现](poc/AUTOMATIC_CLIPBOARD_POC.md)。

## 局域网发现与配对后自动连接

新增显式NWBrowser、pair/main DNS-SD公告、有界设备列表与手动地址回退；发现元数据仅定位，连接仍验实际pin。配对允许并保存后经原pinned连接交换context绑定main端口，发起端自动建立可信main，双Ready后关pair资源，无第二次人工连接步骤。开发bundle声明本地网络用途。

自动剪贴板阶段已提交`b5b875a`。本批全部Swift产品仅构建通过，未运行测试/发现/权限请求；跨机、IPv6、权限拒绝、配对提交竞态待集中测试。详情见 [发现与连接实现](poc/DISCOVERY_POC.md)。

## 多显示器与自动跨屏

NativeInputTarget扩展为最多16个display/sink映射，仍保持单lease/执行线程；App公告多显示器，按所选本机屏/对端屏与方向显式开启自动跨屏。比例入口、避免抢本机共享边缘、物理按住不切换、反向返回先释放确认再复位本机光标/冷却均已实现。默认不开启、权限撤回/拓扑变化继续撤权。

发现阶段已提交`112e7d2`。本批只构建全部Swift产品，未运行全局tap/光标/测试；单peer布局、拖拽持有不自动切换、多peer和双机系统矩阵仍未完成。见 [跨屏实现说明](poc/SCREEN_CROSSING_POC.md)。

## 设置持久化与登录启动

新增独立开发目录的原子设置存储（私有权限、独占锁、大小与字段校验），持久保存自动历史、容量上限和每个可信设备的显示器/方向选择。App启动先加载设置，再打开历史与文件库；设置写入由单个合并队列执行，退出等待写入。读取失败可显式恢复默认选项，保留业务数据；保存/范围错误有原生提示。设置窗口提供系统SMAppService登录启动入口，不在开发流程自动注册登录项。

跨屏阶段已提交`000c866`。本批仅`swift build --package-path native/macos`构建全部产品通过，未运行测试、登录项注册或权限操作；持久化故障/配额恢复、实际登录启动和最低系统行为待集中测试。见 [设置说明](poc/SETTINGS_POC.md)。

## 文件分块窗口与空间预检

接收端由单块往返改为最多4个16KiB块在途，仍由单FIFO处理磁盘与业务状态；每个持久块释放窗口槽，文件结束后才退休reader/request。续传只依据持久位图，取消/断连退休整个窗口并保留已写进度。源快照、接收admit、每块写入与最终物化新增基于已打开卷的可用空间预检，计入接收库尚未完成的数据/日志与新输出开销，保留64MiB恢复余量；不足有可操作提示。

设置阶段已提交`74cd20a`。本批仅原生App编译通过，未跑测试/吞吐测量；预检不是操作系统空间预留，其他进程仍可能耗尽磁盘，实际写失败继续走持久恢复。全App统一预算、QUIC并行流、Bulk/input公平调度仍待完成。见 [文件网络实现](poc/TRANSFER_NETWORK_POC.md)。

## QUIC 业务与独立 Bulk

新增MainBusinessTransport适配：现有ControlSession业务可在真实QUIC main group运行，Control/可靠输入各自独立stream、累计Motion用完整Datagram，所有flow绑定实际TLS证书。输入/剪贴板/文件公告沿用原能力、Ready、trust和lease边界；QUIC main下Bulk为另一条QUIC连接并保留当前main双路径ticket确认。App手动入口可选TCP/QUIC，状态反映实际传输。

文件窗口阶段已提交`7fff3cb7`。本批全部Swift产品构建通过，未运行测试；配对自动主连接和Bonjour仍使用TCP，QUIC自动选择/回退、接口恢复、公平限速、真实输入RTT和Windows互操作仍待完成。详见 [QUIC业务说明](poc/QUIC_BUSINESS_POC.md)。

## 自动传输选择与握手回退

配对完成后的主连接默认优先QUIC；等待端同端口提供QUIC/TCP，连接端在业务Ready前允许一次新TCP会话回退。旧attempt、绑定和待处理业务不带入新socket；Ready后的故障仍关闭并撤权，不把输入lease迁到回退路径。处理了UDP尚未超时阻挡TCP、取消trust检查迟到、listener ready覆盖active和启动中退出的生命周期边界。纯TCP/QUIC手动入口保留，Bonjour当前仍走TCP。

QUIC业务阶段已提交`4b25bbe`。本批全部产品仅构建通过，未运行测试；自动回退/系统UDP阻断/IPv6、双机与网络重连仍待集中验证和后续开发。

## Bulk发送节流与控制通道RTT

独立Bulk新增64KiB突发/有界token bucket：默认16MiB/s，输入活跃时2MiB/s，认证Control RTT>=30ms时512KiB/s；握手与取消/关闭生命周期保持独立，等待可取消且不阻塞主actor。ControlSession记录当前nonce/binding匹配的往返时间，设备诊断显示Control RTT及当前发送上限。

自动选择阶段已提交`8d521d9`。本批全部Swift产品仅构建通过，未跑测试或性能测量；Control RTT不是输入投递RTT，不能当作P99或双机SLO证据，候选限速仍待集中负载验证。

## 输入执行线程回执

新增独立inputReceipts协商及当前binding/lease/可靠序号绑定的applied回执。专用线程只在sink正常返回后记录，Target由既有monitor最多20Hz合并、单任务发送；Source保留128个时间戳，记录最新/最大往返及回执样本数。撤权取消旧任务，旧lease回执不影响新lease，诊断明确区分Control RTT与输入sink回执。

Bulk节流阶段已提交`7d7eed7`。本批全部Swift产品构建通过，未跑测试/捕获/注入；回执含观察/合并延迟，sink返回不等于目标应用消费，不能作为实际输入P99通过证据。详见 [输入回执说明](poc/INPUT_RECEIPTS_POC.md)。

## 有界连接恢复

原生App保存当前进程内的已选端点/角色/模式/等待端口，支持一键重新连接与默认关闭的显式自动恢复；网络故障按1/2/4秒最多3次尝试，稳定Ready30秒后再重置预算。等待端复用端口，每次重读trust、创建新binding/Ready，等待旧业务收尾；不恢复lease、捕获、跨屏或接收授权。取消、窗口/解除配对/退出撤销重试意图，generation隔离旧Task收尾并等待取消任务链。修正空间不足提示被投影层覆盖。

输入回执阶段已提交`9782f6c`。本批全部产品仅构建通过，未运行测试；多网卡/地址变化、安全路径切换、睡眠/重启恢复与真实断网矩阵仍未完成。见 [连接恢复说明](poc/RECONNECT_POC.md)。

## 精确网卡选择

新增设备窗口按name/index选择具体网卡，Swift/C Network公开接口清单交叉匹配后生成原生binding，分别通过requiredInterface与nw_parameters_require_interface约束配对、pinned Complete、TCP/QUIC main、回退、Bulk和重连。选择可持久保存，接口消失有提示且不静默换网卡；手动重连采用新选择，自动重试保留原约束。窗口关闭停止清单monitor，连接保留不可变句柄。

上一轮连接恢复已提交`f6c623a`。本批全部Swift产品构建通过，未运行测试或网络操作；路径变化主动撤权、IPv6/双机/真实拔插仍待后续实现与集中验证。见 [网络接口说明](poc/NETWORK_ROUTES_POC.md)。

## 路径变化的输入撤权边界

TCP main与QUIC main各flow新增实际path/viability观察。TLS ready保存实际端点、使用类型和源IP对应接口；重读当前path后识别路径变化/不可用，停止旧peer/group，并沿现有main关闭路径同步关输入捕获/gate与Bulk。重连等待旧输入线程释放，每次新binding/Ready且默认不恢复控制/接收授权；诊断区分所选约束与实际连接端点/接口，用户错误说明旧会话及控制已停止。

网卡选择阶段已提交`c4b357f`。本批全部Swift产品仅构建通过，未运行路径监听/网络/输入测试；OS回调前在途事件、QUIC迁移、两机保持按键/强杀与主动切换仲裁仍需实现或集中验证，未宣称安全切换验收完成。见 [网络路径说明](poc/NETWORK_ROUTES_POC.md)。

## Phase 0A 门禁

| PoC | 当前状态 | 完成所缺证据 |
|---|---|---|
| 原生网络跨栈 | **单机 mTLS/QUIC 通道/TCP 字节流与控制消息重组/双 Ready 已验证；跨栈未完成** | 冻结后的业务 schema、QUIC 业务/双连接、双 Mac + 最小 Windows MsQuic 端、各类业务流授权与路由、接口/Link-Local/Bulk 负载 |
| 配对 | **模型/事务、原生核验/记录UI与App pinned主会话/双Ready已验证** | 用户要求的对端弹窗确认已实现但尚未集中测试；双机中断/断电和重启不对称恢复、持久Keychain/SecureEnclave/续证及实际授权撤销矩阵 |
| 输入 | **模型、专用线程/队列、CGEvent与自有App键盘投递已验证** | 全局捕获/HID投递、其他应用、权限矩阵、强杀/热切、双Target仲裁、两机故障与延迟/吞吐 |
| 剪贴板 | **macOS provider、SQLite 历史/外部 Blob、开发 App 与本地 OCR 已有通过结果** | OCR间歇未完成/冷初始化稳定性未排除；App已接真实TCP小对象下载/本地合并；仍缺跨机、大对象系统provider与整库预算、general pasteboard矩阵、强杀/断电、Windows窗口壳、准确率/资源、文件物化 |
| HID++ | 未开始 | 在手具体型号/连接方式、Feature/Divert、SIGKILL/接收器恢复、官方驱动冲突 |
| 原生资源基线 | **已有原位/按需 OCR helper 对照；候选预算未通过** | helper回收后主Appfootprint约51–56MiB，空闲30s RSS仍123.9MiB。继续窗口/框架冷启、CPU/能耗/音频/文件负载、活跃worker峰值/同时总成本 |
| 音频系统边界 | 未开始 | HAL 回环/共享内存重启/安装卸载与 VAD 最小安装评估 |
| Windows 会话权限 | 未开始 | 签名服务/实际 Session 代理、IPC ACL、UIPI/UAC/锁屏、用户/RDP 切换 |

## 当前证据

本机 arm64，macOS 27.3，Xcode 27.2 / SDK 27.2，Swift 6.4.2，编译目标 macOS 15。最低系统、Intel、Windows、两机互操作仍未验证。原始输出与源码哈希见 [输入证据](evidence/2026-11-22-input-model/README.md)、[身份/网络证据](evidence/2026-11-22-native-auth/README.md) 和 [QUIC 通道证据](evidence/2026-11-22-quic-channels/README.md)。

最新统一回归见 [TCP 复用证据](evidence/2026-11-22-tcp-multiplexing/README.md)。

新增平台验证与最新回归见 [剪贴板 provider 证据](evidence/2026-11-22-clipboard-provider/README.md)。TCP 阶段已提交 `1bf7c2c`，后续提交以 Git 历史及证据源码哈希为准。

历史/Blob 与最新统一回归见 [历史库存储证据](evidence/2026-11-22-history-store/README.md)。此前 provider 阶段已提交 `98c1ba5`；本批仍不访问或迁移 v1 数据。

隔离原生 App 与最新 98 项统一回归见 [原生历史 App 证据](evidence/2026-11-22-native-history-app/README.md)。历史/Blob 阶段已提交 `51375e2`。开发 App 可在仓库 artifacts 下启动，仅用于当前功能评估，尚未通过现用客户端替换门禁。

原生 App 阶段已提交 `13a4302`；最新 112 项统一回归、TCP 控制会话和 App 自检夹具修正见 [控制会话证据](evidence/2026-11-22-control-session/README.md)。自检修正为独立临时目录，避免两个夹具并发创建父子目录时的权限检查竞争；连续 8 次重验通过，未放宽目录校验。

TCP 控制会话阶段已提交 `71b6d2a`；117 项统一回归、真实本地 Vision、窗口释放和完整 30s/5min 内存基线见 [OCR/资源证据](evidence/2026-11-22-local-ocr-resources/README.md)。功能正确性通过，内存候选门禁未通过；两者分开记录。

本地OCR/资源阶段已提交`570f46e`；最新122项回归、helper退出/取消/超时、主App与worker资源对照见 [按需OCR证据](evidence/2026-11-22-ocr-helper/README.md)。临时worker不继承身份/数据库，只接收已校验图片，进程图/权限边界已先写入ADR-003。

按需OCR阶段已提交`8741d57`；最新129项统一回归和原生输入线程/事件构造证据见 [输入执行证据](evidence/2026-11-22-input-execution/README.md)。OSsink尚未连接App/网络，不把事件对象构造当作真实目标投递。

输入执行阶段已提交`473fb8b`；最新130项回归和自有App三条键盘释放的OS→AppKit回执见 [本机投递证据](evidence/2026-11-22-local-keyboard-delivery/README.md)。目标固定当前测试进程，仍未接远端授权或全局输入。

本机投递阶段已提交`1b1a8b9`；异步选择/详情去重的最新通过结果及未排除的OCR初始化失败见 [异步窗口证据](evidence/2026-11-22-history-async-selection/README.md)。最后一次完整回归通过不代表OCR冷初始化稳定性已经验收。

异步选择阶段已提交`a876420`；最新135项回归和失败诊断/退出回收证据见 [OCR尝试生命周期](evidence/2026-11-22-ocr-attempt-lifecycle/README.md)。没有扩大watchdog或采用CPU-only来绕过原门禁。

OCR尝试生命周期已提交`d57f019`；最新146项统一回归、五项真实TCP配对/Complete/新main双Ready见 [原生配对证据](evidence/2026-11-22-native-pairing/README.md)。单边提交恢复是模型/文件序列，人工OOB和跨机故障仍未验收。

TCP配对阶段已提交`dfc7ff3`；最新147项统一回归、原生核验/错误/已保存渲染与本地forget/关窗生命周期见 [原生配对UI证据](evidence/2026-11-22-native-pairing-ui/README.md)。普通启动使用开发Keychain身份，但自检仅内存身份，持久交互仍未验收。

配对UI阶段已提交`136304b`；最新153项回归和App可信main/双Ready/关窗保持/unpair与远端EOF见 [主会话证据](evidence/2026-11-22-app-trusted-main/README.md)。此证据阶段只协商heartbeat，不把连接成功当剪贴板/输入已授权。

主会话阶段已提交`0162f4a`；最新169项测试、真实App默认拒收/开启后引用与文本/PNG下载复制/本地去重重分享/关闭撤销见 [剪贴板业务证据](evidence/2026-11-22-app-clipboard-exchange/README.md)。这只覆盖命名pasteboard、临时库和loopback，未把单机回归当作双Mac替换验收。

剪贴板业务阶段已提交`7668fe3`；最新177项测试与输入租约消息/独立事件流路由见 [输入路由证据](evidence/2026-11-22-input-wire-routing/README.md)。typed能力和路由不等于获授lease；App仍不协商input，未开始全局捕获或网络输入注入。

输入路由阶段已提交`f84a9fe`；最新188项测试和真实网络授权/线程受理/当前进程OS键盘回执见 [输入Target证据](evidence/2026-11-22-network-input-target/README.md)。释放失败可见，仍不能据此声称物理按键或双机HID已验证。

输入Target阶段已提交`a1a3a8d`；源端owner最新191项回归和App自动续约/释放确认见 [输入Controller证据](evidence/2026-11-22-network-input-controller/README.md)。目标继续到一期可替换，仍缺普通输入UI/捕获、跨屏/真实硬件及其它一期功能。

输入Controller阶段已提交`b544492`；最新198项回归与捕获队列/事件转换、可靠快照模拟见 [捕获基础证据](evidence/2026-11-22-capture-gate/README.md)。tap代码存在不代表物理输入已验证；自检仍没有全局捕获。

捕获基础阶段已提交`4a59710`；输入界面最新200项回归、显示公告/默认拒绝与渲染见 [输入入口证据](evidence/2026-11-22-input-controls/README.md)。Mac端仍未达到一期替换门禁，真实系统捕获/输入矩阵与其它一期功能继续推进。

输入入口阶段已提交`3c51267`；最新206项回归和10MiB流式存储/错误回滚/临时文件生命周期见 [流式Blob证据](evidence/2026-11-22-streaming-blob-store/README.md)。这是存储基础，尚未解除App网络大对象限制。

流式接收阶段已提交`304aece`；最新210项回归和源端有界读取见 [流式读取证据](evidence/2026-11-22-streaming-blob-read/README.md)。Bulk会话授权/绑定和网络下载仍是下一阶段。

流式读取阶段已提交`176b436`；217项回归和独立Bulk会话绑定见 [Bulk基础证据](evidence/2026-11-22-main-bound-bulk/README.md)。身份/绑定不等于任意Blob访问，业务授权继续独立接入。

Bulk基础阶段已提交`76528a0`；最新229项回归和App大对象下载/复制/流式业务见 [剪贴板Bulk证据](evidence/2026-11-22-clipboard-bulk/README.md)。>1MiB路径已可用；>8MiB系统provider、文件/文件夹与其它一期门禁继续推进。

当前未修改 Rust 工作区、release descriptor 或生产配置，未启动旧客户端、未替换安装、未发布或推送。输入阶段已提交 `fda55eb`，身份/mTLS 阶段已提交 `823fad3`；后续阶段以 Git 历史及各批源码哈希追踪。检查范围为新 Swift 包、PoC 执行入口、仓库检查与变更空白检查。

## 下一开发批次

1. 原生网络最小端：已有App可信main/双Ready，剪贴板小对象、输入能力/本地授权/源端租约及显式UI已接入，已接Bulk/流式剪贴板，继续文件/文件夹物化与续传、输入真实平台/故障矩阵，再接QUIC业务/双连接；建立最小Windows C++23/MsQuic互操作端，不把connected当具体业务已交付。
2. 在已有自有App键盘投递基础上接全局捕获/受控HID与网络授权路由；权限撤回、其他应用、强杀、热切和两机故障继续独立留证。
3. 并行于上述开发逐项加入剪贴板、HID++、资源及音频/Windows 系统边界 PoC；“未开始”必须保留到有可运行程序和原始结果。
4. 单独诊断OCR冷初始化/模型装载与30s watchdog间歇失败，保留直接错误和耗时；CPU/automatic独立对照尚不支持改变产品策略，不以重跑通过代替稳定性验收。

只有 Phase 0A 架构门禁通过，才进入 Phase 0B 建立 `spec/`、规范二进制/schema/状态序列和两端黄金向量。单机模型通过不提前解锁 Phase 1 或发布。
