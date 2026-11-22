# v2 历史标题与命名列表 App 入口

- **状态**：最小功能入口已接入 `HistoryView`（2026-11-22）；未运行 App、测试或真实用户库。
- **范围**：只改 `native/macos/DeskFuseApp/HistoryView.swift`，新增 `native/macos/DeskFuseApp/HistoryCollectionsModel.swift`。
- **不在范围**：`HistoryModel.swift`、`DeskFuseAppSupport`、`DeskFuseCore`、迁移、拖拽排序、批量操作和视觉打磨。

## 1. 入口

左侧历史列表顶部增加列表筛选与管理：

- 菜单显示“全部历史”和所有命名列表，选择后写入 `HistoryModel.listID` 并重新分页读取；
- “新建列表”打开名称输入；
- 当前列表右侧菜单提供重命名和删除；
- 删除前确认，文案明确“列表会被删除，历史内容仍保留”。

搜索、收藏筛选和“载入更多”沿用 `HistoryModel.refresh`；列表筛选与分页由父级接入的 `listID` 参数完成。

## 2. 标题与成员

详情标题行始终显示当前标题或内容预览，并提供“编辑标题”。标题留空时恢复内容预览；保存后重新读取当前分页，只有该条目仍被选中时才重新加载详情。

详情标题下方的“加入列表”菜单：

- 列出所有命名列表，当前筛选列表不可重复加入；
- 选择后调用 `addListMember`，成功后刷新列表计数；如果当前正筛选目标列表，也刷新条目；
- 重复加入由 `HistoryStore` 拒绝，界面显示“已经在该列表中”，不会静默成功。

当前筛选某个列表时，详情显示“从‘列表名’移除”，调用 `removeListMember` 后刷新当前列表。

## 3. 异步与选择边界

- 所有写操作都调用 `HistorySession`，不在 UI 本地改 `rows`、`lists` 或成员关系。
- 写操作先把目标历史 id、列表 id 固定下来；等待 actor 返回后重新读取，不把操作套用到用户后来选中的条目。
- 标题保存后不强制把选择切回原条目；只有 `selection` 仍等于目标 id 时才强制重载详情。
- 删除列表后重新读取列表；如果被删列表仍是当前筛选，清空 `listID` 并回到全部历史。
- 写操作共用 `HistoryModel.actionBusy` 做串行门禁，避免双击重复提交。
- 列表名称、标题在 UI 侧先做空白和 UTF-8 长度检查，最终限制仍由 Core 校验。

## 4. 空态与错误

- 列表为空：显示“列表名还没有内容”，引导从全部历史加入，并提供“查看全部历史”。
- 列表内搜索无结果：显示“这个列表里没有匹配内容”，可清除搜索。
- 全部历史空态保留原有“还没有历史记录/还没有收藏”。
- 列表、标题和成员操作失败显示在窗口底部错误条；`invalidData`、`immutableConflict`、`protectedCapacity`、`missingEntry` 和已关闭会话有单独文案。
- 成功操作在底部显示短暂确认，例如“已创建列表”“已删除列表，历史内容仍保留”。

## 5. 依赖

App 侧依赖父级已在 `HistoryModel` 增加：

```swift
@Published var lists: [HistoryList] = []
@Published var listID: String?
```

并让 `refresh` 加载 `session.lists()`、按 `listID` 调用 `rows(query:favorites:offset:listID:)`。本批文件通过 `extension HistoryModel` 使用这些状态；扩展本身不声明 `@Published` 存储。

## 6. 验证

- `git diff --check`：通过。
- 临时快照（编译后已删除）：以构建时 `HEAD c86ced4` 为基线，只叠加本批 `HistoryView.swift` 和新增 `HistoryCollectionsModel.swift`，执行 `swift build --target DeskFuseApp`，结果 `Build complete! (37.14秒)`；日志中只有与本批无关的 Opus 未优化编译警告。
- 未运行测试、App、权限、剪贴板或真实历史库；列表筛选、弹窗和实际点击路径仍需在可运行 App 中验收。
