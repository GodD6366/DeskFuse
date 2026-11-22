# v2 历史标题与命名列表

- **状态**：`ClipboardHistoryStore` schema v3 与 actor API 已实现；未接入 App UI（2026-11-22）。
- **范围**：`native/macos/DeskFuseCore/Clipboard/ClipboardHistoryStore.swift`、`HistoryCollections.swift`、`HistoryMigrationImport.swift`。
- **验证**：在批次基线 `89f9302` 上叠加本批文件完成 `DeskFuseCore` 与完整 native 包编译；未运行测试、PoC、App 或真实用户库。

## 1. 数据模型

`history` 增加 `title TEXT NOT NULL DEFAULT ''`。标题是用户元数据，不参与内容哈希，也不改变 Offer、Blob、原始文本索引或去重键。

```sql
CREATE TABLE history_lists(
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  position INTEGER NOT NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE history_list_members(
  list_id TEXT NOT NULL REFERENCES history_lists(id) ON DELETE CASCADE,
  history_id TEXT NOT NULL REFERENCES history(id) ON DELETE CASCADE,
  position INTEGER NOT NULL CHECK(position>=0),
  added_at INTEGER NOT NULL,
  PRIMARY KEY(list_id, history_id)
);
```

`history_title_fts` 是标题的 trigram FTS5 索引，和正文/OCR 索引并列参与搜索。列表 id 使用 `TEXT` 以原样保留 v1 的非 UUID 列表 id；新建列表使用 UUID 字符串。

“收藏”和“列表”是两套独立语义：

- `favorite` / `offline_favorite` 只表示收藏与保留策略；
- 列表成员不修改 `favorite`；
- 两者都会阻止 GC 删除对应历史行，但列表删除不会删除历史内容，历史删除会通过外键级联删除成员关系。

## 2. actor API

`ClipboardHistoryStore` 提供：

- `setTitle(_:title:)` / `title(_:)`；
- `lists()` / `list(_:)`（返回列表和有序成员，成员带 `availability`）；
- `createList(name:position:)` / `renameList(_:to:)` / `deleteList(_:)` / `reorderLists(_:)`；
- `addListMember(_:to:at:)` / `removeListMember(_:from:)` / `reorderListMembers(_:historyIDs:)`。

所有写操作在 actor 内串行执行；涉及多行的操作使用单个 SQLite 事务。`reorderLists` 和 `reorderListMembers` 要求传入的集合与当前集合完全一致，缺项不会被解释为删除。

`remove(historyID:)` 对收藏、活跃保护、未撤回 Offer 或列表成员返回 `protectedEntry`。要从库中删除列表成员，先 `removeListMember`；这使“列表是用户显式保留内容”的产品语义可见，而不是被后台 GC 静默破坏。

reference-only 历史行允许加入列表，表示用户明确保留一个远程引用；`list(_:)` 返回的成员 `availability` 会暴露 `referenceOnly`，UI 不应把它显示成本地可离线内容。

## 3. 边界

`HistoryCollectionLimits` 默认值：

| 字段 | 上限 |
|---|---:|
| 列表数量 | 200,000 |
| 成员总量 | 200,000 |
| 单个标题 | 16 KiB UTF-8 |
| 单个列表名 | 4 KiB UTF-8 |
| 单个列表 id | 128 B UTF-8，且不含 NUL |

这些上限独立于 `HistoryLimits.entries` / `bytes`，避免标题或列表名绕过内容容量预算。超限返回 `HistoryError.invalidData`；成员/列表数量超限返回 `protectedCapacity`。

## 4. schema 升级

`PRAGMA user_version` 从 2 升到 3，兼容已有的空库和已有 v2 历史库：

1. `history` 表存在但缺少 `title` 时执行 `ALTER TABLE ... ADD COLUMN title TEXT NOT NULL DEFAULT ''`；
2. 创建 `history_title_fts`、`history_lists`、`history_list_members` 和索引；
3. 从已有 `history.title` 回填标题 FTS；
4. 写入 `PRAGMA user_version=3`。

整个升级在一个事务内完成。版本大于 3 明确拒绝，不在未知 schema 上猜测。

## 5. GC 与删除

- `trim` 选择 GC victim 时把列表成员视为受保护；容量不足且没有可删除项时返回 `protectedCapacity`。
- `delete(historyID)` 删除 `history` 行，`history_list_members` 通过 `ON DELETE CASCADE` 联动删除；`history_title_fts` 显式删除。
- `deleteList` 只删除列表和成员关系，不删除历史内容。
- 外键在每个连接上 `PRAGMA foreign_keys=ON`，迁移导入与活动库使用同一约束。

## 6. v1 迁移

迁移把 manual 列表写入 `history_lists` / `history_list_members`：

- 保留 v1 列表 id、名称和 `position`；
- 成员按 v1 `cl_records` 的确定性 key 顺序写入 position；
- `archive:<gid>` 与普通 `<gid>` 去重映射到同一 v2 history id；
- v1 没有独立收藏字段，因此不生成 favorite；
- 同内容多标题时保留最近使用的一条，全部原值留在 sidecar，报告标记 `titleConflict`；
- `smart` 列表保持报告/sidecar 定义，不物化为手动列表。

详细转换矩阵与 verification 字段见 `LEGACY_HISTORY_MIGRATION.md`。

主 Agent 审查补充：插入列表前规范化现有顺序，拒绝超出成员/列表数量的插入位置，避免迁入极大 position 被 SQLite 加法溢出；移除成员后同事务压紧剩余位置并更新时间，保证后续按位置插入有确定顺序。仅完整包编译，无运行测试。
