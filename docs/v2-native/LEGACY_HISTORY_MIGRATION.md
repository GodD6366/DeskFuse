# v1 剪贴板历史迁移（离线只读读取器 + v2 命名集合）

- **状态**：工具代码与 v2 集合 schema 已实现，未接入 App、安装器或发布流程（2026-11-22）。
- **范围**：`native/macos/DeskFuseCore/Migration/LegacyHistory*.swift`、`native/macos/DeskFuseCore/Clipboard/HistoryMigrationImport.swift`、`HistoryCollections.swift`，以及 `ClipboardHistoryStore.swift` 中的 schema v3、集合 actor API 和内部 `importMigration`。
- **验证**：只对 `HEAD` 快照叠加本批文件执行 Swift 编译；未运行测试、PoC 或 App，未读取任何真实用户数据。

## 1. 结论

本阶段提供一个真正离线、只读的 v1 SQLite 历史读取器，并把 `cl_items`、`cl_blobs`、`blobs/<hash>.bin`、`clipboard_history_v1`、`cl_records` 中的标题、手动列表和成员关系转换到新的空 v2 历史目录。输出是 v2 schema `user_version=3` 的 `history.sqlite` 与外部 `blobs/<sha256>`，由 `MigrationTransaction` 作为摘要绑定的私有 `convertedFile` 输出发布；转换本身不打开活动 v2 库，也不写入目标目录。

`v2` 现在把“收藏”和“列表”建模为两件事：`history.favorite` 只表示收藏/保留语义；`history_lists` 与 `history_list_members` 表示有名称、有顺序的用户列表。v1 没有独立的收藏字段，因此迁移不会把归档行或列表成员伪造成 `favorite`。

不会把 v1 身份或 TrustedPeer 当成 v2 P-256 pin。历史 Offer 的来源使用调用者显式提供的新 v2 `DeviceID`，不是 v1 identity。

## 2. v1 数据与 schema 证据

### 2.1 数据库与 schema 版本

- v1 状态库路径由调用者显式传入；本实现没有默认用户目录发现。
- `crates/deskfuse-store/src/lib.rs`：
  - `CURRENT_SCHEMA_VERSION = 4`；
  - `schema_migrations(version, applied_at)` 记录迁移版本；
  - `clipboard_history_v1(id, position, payload, copied_at_ms)` 是旧版历史表。
- `crates/deskfuse-engine/src/clipboard_library.rs`：
  - `cl_items(id, global_id, digest, summary, payload, search_text, search_index, copied, imported, ordinary, blob_hash, origin_device, title, ocr_text, ocr_version, remote, last_used)`；
  - `cl_blobs(hash TEXT PRIMARY KEY, bytes BLOB NOT NULL)`；
  - `cl_records(key, revision, author, deleted, value)`；
  - `cl_meta(key, value)`。

读取器拒绝以下情况：

- `schema_migrations` 最大版本不在 `1...4`；
- `cl_items`、`cl_blobs`、`cl_records`、`cl_meta`、`clipboard_history_v1` 的列名、声明类型或主键与上表不一致；
- 上述表出现未知额外列；
- `cl_items.ordinary/remote` 不是 0/1；
- Blob hash 不是 64 位小写十六进制；
- `cl_records` 的 `list:`/`member:` JSON 结构不符合 v1 形状。

未知普通表（settings、身份、配对等）不在历史读取器的转换范围内，也不会被本读取器解释；它们由现有迁移计划按各角色单独处理。

### 2.2 快照编码

v1 历史和归档都使用 bincode 1.3 `DefaultOptions`：

- `crates/deskfuse-engine/src/clipboard_library.rs` 的 `encode`/`decode`；
- `SnapshotV1 { source: String, snapshot: PasteboardSnapshot }`；
- `PasteboardSnapshot { change_count: i64, text: Option<String>, png: Option<Vec<u8>>, file_urls: Vec<String>, items: Vec<PasteboardItem> }`；
- `PasteboardItem { representations: Vec<PasteboardRepresentation> }`；
- `PasteboardRepresentation { type_name: String, data: Vec<u8> }`。

`LegacyBincodeReader` 按 bincode 1.3 `DefaultOptions` 解码：小端、varint 长度/整数、有符号整数 zigzag、拒绝尾随字节。它不接受未知 tag，调用者也无法通过构造的长度让读取越过源。

### 2.3 Blob 形态

- 新写入：`<AppSupport>/DeskFuse/blobs/<hash[0..2]>/<hash>.bin`，`cl_blobs` 保留空占位行（`bytes = x''`）。
- 旧数据：内容可能仍在 `cl_blobs.bytes`；普通行也可能把编码快照放在 `cl_items.payload`。
- 读取顺序与 v1 的 `read_blob` 一致：先文件，再 `cl_blobs.bytes`，再用同 `blob_hash` 的 `cl_items.payload` 兜底。
- 每条被引用的 Blob 都校验名称、长度和 SHA-256；文件用 `openat(O_NOFOLLOW)` 逐级打开，绝不跟随前缀目录或文件名符号链接。

## 3. 转换矩阵

| v1 对象 | v2 输出 | 规则 |
|---|---|---|
| `cl_items` 普通行 | `history` + `offers` + `representations` + `blobs` | 解码快照，按格式拆分；同一内容哈希去重 |
| `cl_items` 归档行（`ordinary=0`、`archive:*`） | 同上 | 仍保留内容；同时标记收藏 |
| `clipboard_history_v1` | 同上 | 旧 bincode 快照同样解码；`global_id = legacy:<id>` |
| `cl_blobs` / `blobs/*.bin` | 外部 `blobs/<sha256>` 或内联 Blob | 只迁移被历史引用的内容；未引用的 Blob 行只保留在受保护备份 |
| `cl_records` 的 `list:`（manual） | `history_lists` | 保留列表 id、名称、`position`；删除列表仍只保留在报告/sidecar |
| `cl_records` 的 `member:`（manual） | `history_list_members` | 保留成员关系和顺序；`archive:<gid>` 归一化为同一内容行；成员受 GC 保护 |
| `cl_records` 的 `item:` 删除墓碑 | 不导入 | 逻辑删除条目在报告中计为 tombstone，不当作历史内容 |
| `cl_items.copied/imported/last_used` | `history.last_used` | 保留 v1 排序语义：`max(last_used, copied, imported)`；原始三个时间都写入报告与 sidecar |
| `cl_items.title` | `history.title` + `history_title_fts` | 同内容去重后只保留一个标题；冲突策略见下 |
| 收藏 | `history.favorite` / `offline_favorite` | v1 没有独立收藏字段；迁移不把归档或列表成员映射为 favorite |
| `ocr_text` + 本地图片格式 | `history_ocr` + `history_ocr_fts` | 有 PNG/TIFF/JPEG 格式且文本不超过 v2 64 KiB 时导入；否则保留在 sidecar 并标记 unsupported |
| 文件 URL / 文件引用 | sidecar + 报告 | 不读取、不跟随 v1 文件路径；文件字节不进入历史。`com.deskfuse.library-file-reference-v1` 作为受限格式保留，但不承诺离线 |
| 内部标记格式 | 报告 | source/origin/lan-photo/nspasteboard 标记不作为用户格式导入 |
| v1 身份 / TrustedPeer | 无输出 | 仍只进受保护备份；新历史 Offer 使用调用者提供的新 v2 DeviceID |

### 格式冲突

v2 的 Offer 以格式类型为键。若同一个 v1 快照里同一 `type_name` 出现不同字节，无法无损映射到一个 v2 Offer；该条目标记为 `blocking`，不会静默挑选其中一个。相同类型相同字节的重复项只保留一次。

### 标题冲突

v2 历史行按内容哈希去重，但只有一个 `title`。同一内容对应多个不同 v1 标题时：

1. 选择 `max(last_used, copied, imported)` 最大的那条 v1 行的标题；
2. 时间相同则按标题字典序取最小，保证确定性；
3. 所有原始标题继续完整保存在 `legacy-history-source.json`，报告写入 `titleConflict=true` 和 `counts.titleConflicts`，并生成一条 `note`（不把整个迁移标成 partial）。

超过 16 KiB 的单个标题会被明确标记为 `unsupported` 并截断到 UTF-8 边界；完整值仍在 sidecar 中，这种情况才计入 partial。

### 列表与成员

- 只把 `kind=manual` 且未删除的 v1 列表物化为 v2 `history_lists`；`smart` 列表是动态查询定义，名称和定义仍保留在报告/sidecar，并生成 `note`，不会冒充手动列表。
- 列表 `position` 原样保留（v1 允许负数）；成员顺序按 v1 `cl_records` 的确定性 key 顺序（即成员 global id 排序）写入 `history_list_members.position`。
- 同一个内容行可能由普通行和 `archive:<gid>` 行去重而来；两边的成员关系都映射到同一个 v2 history id，重复成员只保留一次。
- 列表成员不会改 `favorite`，但会进入 GC 保护集合；`remove(historyID:)` 对列表成员返回 `protectedEntry`，必须先移出列表。
- reference-only 成员允许加入列表，这是显式的远程引用；查询时通过 `availability=referenceOnly` 暴露，不会伪装成本地内容。

## 4. 路径、快照与并发边界

1. `sourceRoot`、`databaseURL`、`blobDirectoryURL`、`workRoot` 全部由调用者显式提供；没有默认值。
2. 读取前检查数据库和 Blob 目录都在 `sourceRoot` 下；数据库、Blob 目录、Blob 前缀和 Blob 文件逐级用 `O_NOFOLLOW` 打开。
3. 数据库必须是普通文件、当前用户拥有、非硬链接、无组/其他写权限；读取前后比较 `st_dev/st_ino/size/mtime/ctime`。
4. 数据库 SHA-256 在 SQLite 打开前计算一次，读取结束后再计算一次；`expectedDatabaseSHA256` 不匹配直接 `hashMismatch`。
5. 受保护快照必须已经 checkpoint：存在 `-wal`、`-shm` 或 `-journal` 时直接拒绝，避免把未完成 WAL 当成完整历史。
6. SQLite 以 `mode=ro&immutable=1` 打开，设置 `PRAGMA query_only=ON`，并通过 `sqlite3_db_readonly` 再确认只读；`PRAGMA quick_check(1)` 必须返回 `ok`。
7. 进度回调按阶段和已处理条目报告；`shouldCancel` 同时接入 SQLite progress handler、逐条读取和大对象流式复制。
8. 转换只在调用者提供的私有 `workRoot` 下创建新目录；从不打开目标 v2 活动库，也不写入目标目录。

## 5. 输出与事务发布

转换结果为：

- `History/history.sqlite`：v2 schema `user_version=3`，包含 `history`（含 `title`）、`history_fts`、`history_title_fts`、`history_lists`、`history_list_members`、`offers`、`representations`、`blobs`、`protections`、`history_ocr`、`history_ocr_fts`；
- `History/blobs/<sha256>`：所有超过 64 KiB 的外部 Blob；小对象内联在 `blobs.inline_data`；
- `migration/legacy-history-report.json`：映射、数量、内容哈希、Blob 校验和问题；
- `migration/legacy-history-source.json`：完整 v1 `cl_records`、summary、title、OCR、原始时间、文件 URL、格式分类和列表定义。

转换返回 `sourceEntries` 与 `planItems`，由调用者组合进现有 `MigrationSourceManifest`/`MigrationPlan`，再交给 `MigrationTransaction`。迁移事务负责预检、受保护备份、暂存、`RENAME_EXCL` 发布、日志、恢复和撤回；本实现没有重写事务。

所有输出都是摘要绑定的单文件输出，路径互不为祖先。历史数据库与 Blob 进入 `MigrationOutputContent.convertedFile`：转换器流式计算 byte count 与 SHA-256 后登记，plan bundle、预检、staging 和发布路径只通过 `O_NOFOLLOW` 私有 FD 读取，不整体物化。只有受 16 MiB/128 MiB 上限约束的 settings/report 小对象仍使用 `convertedData`。`History` 目录由事务发布时创建为私有目录。

示意（路径均为调用者显式选择）：

```swift
let conversion = try LegacyHistoryConverter().convert(
    options: try LegacyHistoryConversionOptions(
        sourceRoot: v1DataRoot,
        databaseURL: v1DataRoot.appendingPathComponent("state.sqlite3"),
        blobDirectoryURL: v1DataRoot.appendingPathComponent("blobs", isDirectory: true),
        workRoot: migrationWorkRoot,
        newLocalDeviceID: newV2DeviceID,
        expectedDatabaseSHA256: pinnedV1DatabaseSHA256
    )
)
// 可把 conversion.sourceEntries / planItems 与其他迁移项合并，
// 或在没有其他项时直接使用 conversion.makePlan()。
let plan = try conversion.makePlan()
let transaction = MigrationTransaction(
    paths: paths, plan: plan,
    transactionID: .random(), options: precheckOptions
)
defer { conversion.cleanup() }
let result = try transaction.run()
```

### 确定性

为了让中断后的 `resume()` 能用同一份计划重新生成相同输出，以下内容都确定性生成：

- history/offer/blob id 由内容哈希、格式和类型派生；
- 条目顺序按 v1 `id`/旧表 `position,id`；
- 列表按 `position,id`，成员按排序后的 v1 global id；
- JSON 使用 sorted keys；
- 报告和 sidecar 不包含转换时间或随机值。

SQLite 数据库文件由同一 SQLite 版本、固定 schema 和固定插入顺序生成；本阶段没有在真实设备上验证跨进程/断电后的字节级 resume，仍需实机验证。

## 6. 容量与 >128 MiB

- 默认单条快照上限 1 GiB，单 Blob 上限 1 GiB，数据库 8 GiB，条目/记录/旧行/Blob 文件各 20 万，报告/sidecar 各 64 MiB。
- 元数据在逐条读取时累计限制为报告预算（默认 64 MiB），避免先把整个巨大历史载入内存后才拒绝。数据库和 Blob 树的实际摘要固定写入 source manifest，后续事务备份必须与转换源完全相符。
- 单个格式对象 ≤64 KiB（v2 内联上限）时在内存中物化；更大的对象按 64 KiB 分块写入私有临时文件，之后每次按块 `open(O_NOFOLLOW)` + `pread` 读取导入 v2 外置 Blob，不保留映射或整份 `Data`。超过 v2 单 Blob 上限或总物化预算时明确阻断；>128 MiB 走同一流式路径，不整体分配内存。
- 总物化预算按整个转换累计；旧表仅查询 payload 长度并分块读取，不把整份大 BLOB 带进 SELECT 行。
- 外部 Blob 写入先 `fsync` 临时文件，再 `rename`，再 `fsync` Blob 目录，最后提交 SQLite 元数据；失败只会在私有工作目录留下未发布文件。
- 报告或 sidecar 超过预算时阻断，不会输出截断的报告冒充完整迁移。
- 标题 16 KiB、列表名 4 KiB、列表 id 128 B、列表 20 万、成员总量 20 万；这些是独立于内容字节预算的元数据上限。迁移在写入事务前统一校验，超限直接拒绝。

## 7. 阻断与“不完整”语义

以下情况是 `blocking`，转换只发布 `migration/` 下的报告/sidecar，不激活任何 `History` 输出：

- 历史条目没有 payload/Blob，且不是 v1 远端纯索引行；
- payload 与 `blob_hash` 不一致，或 Blob 名称/长度/哈希不匹配；
- 快照 bincode 无法解码、尾随字节、格式类型无法被 v2 Offer 表达；
- 同一格式类型在一个快照里有不同字节；
- 手动列表成员指向不存在的历史行（且没有删除墓碑）；
- schema 版本/列不符合已知 v1 形状；
- 数据库在读取期间变化，或 `quick_check` 失败。

以下情况不是阻断，但报告 `status=partial`、`complete=false`：

- v1 远端索引行没有本地 payload，导入为 reference-only 历史；
- 存在文件 URL/文件引用，文件字节没有复制；
- 单个标题超过 v2 16 KiB 上限，v2 标题被截断，完整值保留在 sidecar；
- OCR 文本超过 v2 上限或没有本地图片关系，保留在 sidecar。

以下情况只是 `note`，**不会**把迁移标成 partial：

- 同内容去重遇到多个不同标题（按上面的确定性策略保留一个，全部原值在 sidecar）；
- v1 `smart` 列表定义仍保留在报告/sidecar，未被物化为手动列表。

## 8. 验证报告

`legacy-history-report.json` 包含：

- `source`：schema 版本、数据库 SHA-256/字节数、Blob 行数、被引用并校验的 Blob 文件数、旧表行数、记录/列表/成员数；
- `counts`：v1 条目、旧表条目、Blob 行/文件、记录、列表、成员、删除墓碑、去重数、标题冲突数、reference-only、阻断数、导入的 v2 entry/offer/representation/blob/字节/标题/列表/成员数；
- `entries`：每个 v2 内容的 v1 id/global id、内容哈希、格式及每个格式的 SHA-256/字节数、收藏/离线收藏、时间、预览、选中的标题、是否发生标题冲突、列表和原因；
- `lists`：列表 id/名称/kind/position/删除状态/成员；
- `verification`：v2 实际 entry/offer/representation/blob/字节数，逐个内容哈希重算匹配数，逐个 Blob 重算匹配数，以及实际 `history.title`、`history_title_fts`、`history_lists`、`history_list_members` 的名称/位置/顺序/成员核对数，和 `ok`。

`verification.ok` 要求：实际计数等于期望、每个内容哈希都能从 v2 representations 重新计算并匹配、每个内联/外置 Blob 的长度和 SHA-256 都匹配、reference key 集合一致、每个 history 行的 `title` 与迁移输入一致、标题 FTS 行数一致、每个列表的 id/名称/position 和成员顺序逐项一致。

## 9. 未接入与真实缺口

- 没有接入 App、安装器、首次启动或 UI；调用者仍需显式提供路径、新 v2 DeviceID、工作根和事务根。
- 读取器要求当前 v1 clipboard schema 已存在（`cl_items`/`cl_blobs`/`cl_records`/`cl_meta`/`schema_migrations`）；如果数据库从未创建这些表，本实现明确拒绝，不会把“表不存在”猜成空历史。
- 没有处理文件传输资源的实际文件字节；文件引用只保留元数据，离线收藏不会对这类内容承诺。
- v2 已持久化 title、手动列表、列表名称/position 和有序成员；`smart` 列表仍只有定义/报告语义，不能声称与 v1 动态列表完全等价。
- v1 成员关系没有独立顺序字段；迁移按 `cl_records` 的确定性 key 顺序（成员 id 排序）写入，保留成员集合而不是声称恢复 v1 从未持久化的拖动顺序。
- v1 没有独立收藏字段；迁移不生成收藏，避免把归档/列表语义误标成收藏。
- 没有把 `com.deskfuse.lan-photo-v1` 等内部元数据重解释为 v2 格式；它们只出现在报告/原始备份中。
- `workRoot` 与 `sourceRoot` 的重叠会被本 API 拒绝；`workRoot` 与目标/暂存根目录的重叠仍由调用者的 `MigrationPaths` 负责。
- 未运行测试、PoC 或 App，未读取真实用户数据；未验证真实 APFS 上的断电恢复、跨进程 resume、数万条真实库性能和 SQLite 文件字节级确定性。
- 未修改或重写已提交的 `MigrationTransaction`；发布、回滚和恢复仍依赖它的现有不变量。

## 10. 编译验证

在批次基线 `89f9302` 的 `native/macos` 快照上叠加本批文件后执行（不纳入同时推进的其他 agent 改动）：

```sh
swift build --package-path <head>/native/macos \
  --scratch-path <tmp> --target DeskFuseCore
```

结果：`Build complete`，没有 `error:`。随后执行完整 native 包构建，确认新增公开 API 不破坏其他 target；两者都不替代真实数据迁移或实机验收。完整构建只有既有 Opus 未优化编译的 `-W#pragma-messages` warning，与本批无关。
