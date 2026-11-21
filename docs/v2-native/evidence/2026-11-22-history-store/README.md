# Phase 0A：原生历史库、Blob 与保护生命周期

日期：2026-11-22。**94 个 Swift 测试、10,000 条含 2,000 张实际 PNG 的历史数据集、旧 Offer/去重、重开和 provider 集成通过**。此前输入、身份、QUIC/TCP、跨进程剪贴板验证也通过。没有发布、替换 App 或迁移 v1 数据。

## 复现与原始证据

```bash
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --clipboard --history
# 只运行历史库数据集
swift run --package-path native/macos --configuration release deskfuse-history-poc --entries 10000
```

基线 `98c1ba52`，收集时本批尚未提交，精确版本由 [源码哈希](source-sha256.json) 和 [结束时一致性检查](source-verification.json) 标识；新增 SQLite module map/header 也包含在哈希内。本机 arm64 / macOS 27.3 / Xcode 27.2 / SDK 27.2 / Swift 6.4.2，最低部署声明 macOS 15。系统库链接见 [动态依赖](history-linked-libraries.txt)，SQLite 实测版本见 JSON；没有第三方 SQLite 运行时。

- [系统与命令](environment.txt) / [范围摘要](summary.json)
- [94 项原始测试](swift-test.log)：新增 15 项历史库测试，涵盖持久化/中英文搜索、重复内容/旧 Offer、保护容量/事务回滚、读取/撤回、引用/离线收藏、重启 current 保护、字节配额/文件回滚、损坏内容、孤立文件、时钟/重放、独占锁、alias 上限及外部写入失败。
- [万条历史报告](history-report.json) / [release 构建](history-build.log)
- [输入报告](input-report.json) / [构建](input-build.log)
- [身份网络](network-report.json) / [构建](network-build.log)
- [QUIC 通道](quic-channels-report.json) / [构建](quic-channels-build.log)
- [TCP 复用](tcp-mux-report.json) / [构建](tcp-mux-build.log)
- [跨进程 provider](clipboard-report.json) / [构建](clipboard-build.log)

## 数据与性能口径

显式将测试条目上限提高到 10,010，默认 5000 不变。数据集为 10,000 条不同文本，每第五条附一张 ImageIO 编码并解析确认的 160×160 PNG，共 2,000 张不同图像、2,000 个外部文件。总计 12,000 个唯一 Blob、182,740,656 payload 字节。再次复制相同内容仍为 10,000 个历史条目，但有 10,001 个不可变 Offer，原 Offer 可继续读取。

SQLite 使用系统 `libsqlite3`，实际 journal 为 WAL、foreign_keys 开启，FTS5 trigram 用于 >=3 字符查询；更短查询用转义 LIKE，格式/关键词均使用参数绑定。搜索结果逐次比对期望 ID。JSON 分别记录插入后第一次查询和 100 次热查询的 P95；本批热查询约 0.26ms，数据集建立约 17s。没有清空 OS 缓存，不称冷盘；没有把查询时间当 OCR、NSCollectionView 滚动、窗口首帧或整个粘贴流程延迟。

历史库 close 后重新打开，校验恢复的文本/PNG 字节以及 current 保护，再从历史 `prepare` 到独立 named-pasteboard 的真实 provider，文本/图片读取一致。该一步是同进程历史集成；跨进程 provider 行为由上方独立探针验证。未读取或覆盖用户 general pasteboard。

## 正确性与恢复边界

历史行按内容 hash 去重，Offer/format/Blob ID 映射不可变。SQLite 元数据事务和临时文件同步/rename/目录同步保证不会先发布半写 Blob；外部写入失败或保护容量不足回滚新 Offer。保留中的 Offer、收藏/current/活跃读取不被 LRU 悄悄移除。配额耗尽返回明确错误，继续保留旧内容。

当前保护持久化并由 App 在重启后重新核对系统 generation；遗留 read pin 在独占恢复时清理，旧进程 token 不复用。保留期采用本机单调时间，重放同一 Offer 不延长，重启保守重新给予完整期限。显式 Withdraw 取消相关读取 token，但不删除本地历史或静默改写收藏选择。

读取外部内容检查普通文件、尺寸和完整 SHA-256。发现损坏/缺失时移除本地可用记录并抛错误；原元数据保留，可重新下载修复。孤立文件/半写临时文件通过注入夹具验证恢复，不等于真实断电。目录锁防止两个实例同时恢复/清理；OS 文件锁与普通 lock 文件存在性分开处理。

## 首个失败与修正

首轮专项测试在短关键词查询失败：`ESCAPE expression must be a single character`。原因是 Swift 字符串里的反斜线与 SQL ESCAPE 双重语法造成转义符丢失，已使用明确的 `!` ESCAPE 并逐项转义 `!/%/_`；中文短词和通配符查询已通过。

复核还补上：目录独占所有者、过期重复 alias 的有界回收、微小对象/读取引用数量上限、同 Offer 重放不续期、损坏后可用性降级，以及 DB 提交成功后清理失败不再伪报事务回滚。清理失败可通过 `maintenanceFailure` 诊断，后续显式 collect/重启可重试。

## 未完成

当前存储接收既有 <=8MiB PreparedClipboard，不是流式大对象/文件传输实现。`HistoryLimits.bytes` 仅唯一 payload，DB/FTS/WAL 开销未计入最终整库预算；磁盘空间预检、真实 ENOSPC/断电/强杀、网络下载/合并、OCR、最低系统/Intel/Windows、冷盘与 UI/资源预算均未验收。`beginOfferRead` 不是网络授权层，调用前仍需当前会话与 Blob 权限；`prepare` 只供本地历史。完整范围见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
