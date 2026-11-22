# 历史库物理磁盘预算

实现范围：`native/macos/DeskFuseCore/Clipboard/ClipboardHistoryStore.swift`、`HistorySQLite.swift`，新增 `HistoryDiskBudget.swift`。不修改 NativePreferences、设置页、App、worker 或迁移导入路径。用户负责实机验收；本批只做 HEAD 快照静态编译和静态检查，不运行测试、App、worker 或真实历史库。

## 问题

旧实现的 `HistoryLimits.bytes` 只检查 `blobs.size`，也就是逻辑 payload。以下内容不计入配额：

- `history.sqlite` 主库页、freelist 可回收页和 schema/catalog 行。
- `history.sqlite-wal`、`-shm`、`-journal`。
- `history_fts`、`history_title_fts`、`history_ocr_fts` 派生索引。
- `history_ocr`、标题、列表、成员、protections、offers、representations 等元数据。
- 流式接收的 `.stream` 临时文件、`saveBlob` 的 `.tmp` 文件。

因此 payload 未超限时，目录仍可能持续增长；流式写入只按逻辑大小预留，也没有阻止 WAL 无限延长。

## 预算模型

`HistoryLimits.bytes` 保持原义：逻辑 Blob payload 上限。现有显式配置源 `NativePreferences.historyPayloadBytes` 继续只映射到这个字段，默认值不变。

新增 `HistoryLimits.disk: HistoryDiskBudget`：

- `payloadBytes` 等于 `HistoryLimits.bytes`。
- `metadataHeadroomBytes` 默认固定为 `256 MiB`，用于 SQLite 页、WAL/SHM、FTS/OCR 索引、catalog 元数据和 staging。
- `totalBytes = payloadBytes + metadataHeadroomBytes`。
- 通过 `HistoryLimits(entries:bytes:collections:disk:)` 可以显式覆盖 headroom；不传 `disk` 时自动生成，保持旧调用兼容。

默认总量约 `1 GiB + 256 MiB`。headroom 是固定预留，不是按 payload 百分比计算；极端配置下如果 headroom 不足，写入会在预算处被拒绝，而不是绕过预算。

## 计数口径

`HistoryDiskAccounting.measure` 只扫描历史目录的已知扁平结构：

- 计数 `history.sqlite`、`history.sqlite-wal`、`history.sqlite-shm`、`history.sqlite-journal` 的常规文件大小。
- 单层扫描 `blobs/`，只计数 `S_IFREG` 常规文件；`.` 开头的 `.stream`/`.tmp` 同时计入 staging。
- 不跟随 symlink，不递归目录。`blobs/` 出现目录会在清理时被当作 `unsafeDirectory`，不会递归删除。
- inline Blob 的字节在 SQLite 主库/WAL 中，按物理文件计数；`localBytes` 仍然只表示逻辑 payload，避免改变旧诊断语义。

派生索引没有单独估算文件，而是通过主库和 WAL 的真实物理大小计入总预算；写入前的 FTS/OCR 增长估算只用于预检余量。

入库预检走轻量路径：SQLite 主库/WAL/SHM 用 `lstat`，external Blob 用不可变 Blob 行的 `size`，staging 用 writer 已接收字节；只在打开、超预算维护、维护失败回退和统计时做完整单层目录核对。因此每个 chunk 不做目录扫描，普通入库也不逐文件 `lstat`；孤儿文件由初始化/写入后的 sweep 和完整核对兜底。

## 写入路径

### 普通入库

`store` 在事务前：

1. 保持 `uniqueSizes <= limits.bytes` 的原有逻辑 payload 检查。
2. 预检查 Blob ID 不可变冲突，避免仅因后续冲突而先删除旧数据。
3. 估算新增 external Blob、inline Blob、FTS 文本、offer/representation 元数据，并加 `1 MiB` 预检余量。
4. 测量当前物理占用，加上流式写入尚未落盘的预留。
5. 超预算时只删除最旧的未保护 history，执行 WAL checkpoint 和有界 incremental vacuum；仍不足则抛出 `protectedCapacity`。
6. 用 `PRAGMA max_page_count` 把主库页数限制在扣除非数据库文件后的余量内；随后的事务如果仍触发 `SQLITE_FULL`，会回滚并映射为 `protectedCapacity`。

提交后执行 PASSIVE/TRUNCATE checkpoint、孤立 Blob 清理和有界 trim。预检不是文件系统 reserve；ENOSPC、SQLITE_FULL 或 fsync 失败仍会由调用路径返回，不会假装成功。

### 流式写入

- `beginBlobWrite` 一次性测量并预检 payload + 派生索引增长，然后在内存中预留尚未落盘的 payload。
- `appendBlobWrite` 每个 chunk 只写文件、更新 hash 和剩余预留，不扫描目录、不查全库。
- `finishBlobWrite` 在提交前再次预检 inline/索引增长；临时文件在 `sweepFiles` 中按 writer token 保留，成功后 rename/提交，失败时取消并删除。
- 逻辑 payload 仍有原来的 4 个 writer 上限和 `limits.bytes` 约束。

### OCR、标题和列表

- OCR 保留每张图 `64 KiB`、全库 OCR 文本 `32 MiB` 的上限；写入前额外预检 OCR 文本和 FTS 增长。
- `setTitle` 按标题 delta 和索引增长预检。
- `createList`、`renameList`、`addListMember` 按名称/成员元数据增长预检；列表本身和列表成员属于保护数据，不会为了满足预算删除。
- 所有提交后维护都有固定删除上限，不会一次无界清空历史。

## 保护规则

以下 history 永远不会被预算 trim 删除：

- `favorite=1`（包括 reference/offline favorite）。
- `history_list_members` 中的历史。
- `protections` 中的 current/read/write。
- 仍在 `deadlines` 内的未撤回 offer。

trim 只按 `last_used` 从旧到新选择未保护历史。若剩余全部受保护，或预检后仍超预算，写入明确抛出 `protectedCapacity`，不会删除保护数据来“凑”预算。列表本身、membership、protections 和未到期 offer 也不会被预算维护删除。

## 维护与 WAL

- `HistorySQLite` 设置 `journal_size_limit=16 MiB` 和 `wal_autocheckpoint=256` 页。
- 写入提交后执行 PASSIVE checkpoint；维护/关闭使用 TRUNCATE。
- 新库在 schema 创建前启用 `auto_vacuum=INCREMENTAL`；旧库保留既有模式。普通打开不再执行全库 `VACUUM`，避免在预算准入前申请另一份库大小的瞬时空间；旧库无法回收的空闲页仍计预算，空间不足时拒绝写入。
- `collect(maximumEntries:)` 默认最多删除 512 条，`pruneHistory` 保持默认 200 条上限；`incremental_vacuum` 每次最多 2048/4096 页。

## 可观察性

`HistoryStatistics` 新增：

- `physicalBytes`：SQLite、WAL/SHM/journal、Blob 和 staging 的总物理字节。
- `walBytes`、`stagingBytes`。
- `diskBudgetBytes`：当前物理总预算。

`localBytes` 保持逻辑 payload 语义，避免破坏现有诊断。

## 复杂度与边界

- 每个 chunk 不扫描目录、不查全库；目录测量和历史候选选择只在入库、流式开始/结束、元数据写入和维护入口执行。
- 历史候选的 protection 集合一次查询后在内存中过滤，避免每删除一条都做多次全表查询。
- `blobs/` 是扁平目录；不递归、不跟随 symlink。
- 预算只覆盖 DeskFuse 历史目录内的文件，不是 APFS 配额、磁盘总空间或其它应用/快照的占用。
- 固定 256 MiB headroom 是保守默认值；大量高压缩文本或极大列表可能更早触发拒绝。需要更大索引空间时应显式传 `HistoryDiskBudget`。
- 旧库若未启用 incremental auto-vacuum，删除后物理数据库不一定缩小；其空闲页继续计预算，不自动重写生产库。

## 验证范围

- 已在 `HEAD` 快照上复制本次三个文件后执行 `swift build --target DeskFuseCore`，编译通过。
- 未运行测试、PoC、App、worker，未读取或修改真实历史库，未执行业务流程。
- 编译不能证明断电一致性、真实磁盘满、APFS 快照/克隆计费、长时间 WAL 压力或双设备实机行为；这些仍需单独验收。
