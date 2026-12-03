# v2 历史 Quick Look 与原生拖出

- **当前预览入口**：主窗口的空格、眼睛按钮和格式菜单共用应用自有窗口，直接为内嵌 `QLPreviewView` 设置条目；悬浮窗文件预览由 SwiftUI 管理视图关闭。下文记录最初实现，不作为当前实现或验收依据。
- **初版状态**：最小功能入口已接入 `HistoryView`（2026-11-22）；未运行 App、Quick Look、拖拽、剪贴板或真实用户库。
- **范围**：只改 `native/macos/DeskFuseApp/HistoryView.swift`，新增 `native/macos/DeskFuseApp/HistoryExportModel.swift`、`native/macos/DeskFuseAppSupport/NativeHistoryExport.swift` 和本文档。
- **不在范围**：`HistoryModel.swift`、`HistorySession`、`DeskFuseCore`、`Package.swift`、`Workflows`、`Devices`；不做预览界面美化、批量拖出、格式转码或新的下载入口。

## 1. 入口

详情操作行增加“快速查看”：

- 当前条目只有一个可预览格式时显示普通按钮，一次点击即准备；
- 有多个格式时显示菜单，由用户明确选择纯文本、富文本、HTML 或图片格式；
- 准备期间按钮禁用并显示小型进度指示，失败信息显示在操作行下方，可手动关闭。

历史列表每一行增加 `.onDrag`：

- 闭包在拖拽开始时同步构建 `NSItemProvider`，不读磁盘、不读剪贴板；
- provider 使用该行固定的 `entry.id`，不读取 `HistoryModel.selection`，不把用户后来选中的条目替换进来；
- 拖拽只使用 AppKit 的拖拽 pasteboard，不调用 `NSPasteboard.general`。

## 2. 格式

| UTI | 界面名称 | 临时文件扩展名 | Quick Look |
| --- | --- | --- | --- |
| `public.utf8-plain-text` | 纯文本 | `.txt` | 是 |
| `public.rtf` | 富文本 (RTF) | `.rtf` | 是 |
| `public.html` | HTML | `.html` | 是 |
| `public.png` | 图片 (PNG) | `.png` | 是 |
| `public.tiff` | 图片 (TIFF) | `.tiff` | 是 |

`NativeHistoryExportFormat.ordered(for:)` 按上表顺序过滤 `HistoryEntry.formats`。Quick Look 只物化用户选中的那一个格式；拖出则把该条目所有支持的格式都注册到同一个 `NSItemProvider`，由接收应用选择最合适的类型。包含 RTF 或 HTML 的条目不会因为实现拖出而退化成纯文本。

拖出没有 `public.file-url` 表示，也没有把临时路径写成字符串冒充文件。接收方得到的是对应 UTI 的真实数据表示。

## 3. 异步边界

Quick Look：

1. MainActor 上的按钮记录 `historyID`、选中的 `format` 和预览标题；
2. 异步任务等待 `HistorySession.publication(historyID)`，解包对应的 `MaterializedClipboard.bytes`；
3. `NativeHistoryExportStaging` actor 在独立临时目录写入文件并设置权限；
4. 回到 MainActor 后把文件 URL 交给共享 `QLPreviewPanel`。

拖出：

1. `.onDrag` 只注册各 UTI 的 data representation，并返回 provider；
2. 接收方请求某个类型时，load handler 才启动异步物化；
3. 同一次拖拽只共享一个 `HistorySession.publication` 任务，避免每个类型重复读取；
4. 返回 `Data`，不生成拖拽临时文件，也不在 MainActor 做同步磁盘或 provider 等待。

两种路径都不读取当前剪贴板，不改动系统剪贴板。

## 4. Quick Look 临时文件生命周期

- 临时目录为 `$TMPDIR/DeskFuse-History-Export/run-<pid>-<uuid>`，目录权限 `0700`，文件权限 `0600`，并标记不进入备份。
- 每个文件有独立 token；暂存 actor 最多保留 4 个 artifact。替换预览时先安装新 data source，再移除旧的 artifact。
- 文件在 Quick Look 面板可见期间保留；面板关闭、按 Esc 消失、历史窗口关闭或应用终止时才删除。不会在 Quick Look 仍需要读取 URL 时提前删除。
- 面板关闭由 `windowWillClose` 处理；Esc/orderOut 通过 `didResignKey` 后 300ms 检查面板是否仍可见来清理。
- 历史窗口的 `onDisappear` 调用 `HistoryExportModel.suspend()`，取消准备任务、关闭当前 Quick Look 并清空暂存目录。
- 应用终止时同步删除当前运行临时目录，再异步通知暂存 actor 释放记录。
- 窗口重新打开时 `resume()` 只恢复入口；下一次预览会重新创建私有临时目录。

拖出路径不暴露文件 URL，因此没有“外部已经消费但被提前删除”的 URL。若以后增加文件 URL 拖出，需要单独的租约，不能在拖拽结束时无条件删除。

## 5. 拖拽 provider 生命周期

- provider 的 load handler 强引用 `NativeHistoryDragSource`；该对象持有 `HistorySession`、固定 `historyID` 和格式列表，不依赖 `HistoryView`、`HistoryModel` 或当前 selection。
- 历史窗口关闭只调用 `HistoryExportModel.suspend()`，不会取消已经在系统拖拽会话中的 provider；只要 App 和历史会话仍存活，provider 仍可按固定 id 完成物化。
- 一次拖拽共享一个物化任务，字节总量受 `MaterializedClipboard.maximumBytes`（128MiB）约束。
- 所有已注册格式都完成请求后，缓存延迟 5 秒释放；provider 释放时取消未完成任务。缓存不会常驻到下一次拖拽或下一次窗口打开。
- 拖出取消或失败没有临时文件需要清理；provider 结束时由 ARC 释放缓存。
- App 退出或历史会话关闭后 provider 无法继续读取，接收方得到错误或空数据；这是会话生命周期的明确边界。

## 6. 失败

- `referenceOnly`：Quick Look 按钮禁用并提示“尚未下载”；拖拽返回空 provider，同时在详情显示失败原因。
- `partial` 或缺少 blob：`HistorySession.publication` 抛出 `HistoryError.missingBlob` / `referenceOnly`，界面使用 `HistoryPresentation.recovery` 的现有文案。
- 超过 128MiB：`ClipboardError.cacheLimit`，沿用“超过当前 128MiB 本机准备上限，可改用文件传输”的文案。
- 条目没有任何当前支持的格式：Quick Look 菜单显示不可用项；拖拽显示“原格式无法预览”。
- 所选格式不在该条目中：返回明确的 UTI 缺失错误，不开始写入。
- 临时文件创建失败：提示检查磁盘空间和临时目录权限，不把底层半成品 URL 交给 Quick Look。
- 历史会话不可用：提示重新打开窗口。

## 7. 验证

- 以 `HEAD 390f9020` 执行 `git archive HEAD` 到临时快照，只叠加本批三个 Swift 文件，使用全新 scratch 目录执行 `swift build --target DeskFuseApp`：`Build complete! (51.85秒)`；日志中只有与本批无关的 Opus 未优化编译警告。
- `git diff --check`：通过。
- 快照不包含工作区中其他 Agent 的未完成改动。
- 未运行测试、App、Quick Look、拖拽、剪贴板或真实历史库。

## 8. 仍需实机验证

- `QLPreviewPanel` 在目标 macOS 版本上是否正确以前台面板出现，data source 是否稳定返回自定义标题和选中格式。
- 面板关闭按钮、Esc、`⌘W` 和历史窗口关闭四条路径是否都触发临时文件清理，300ms 的 `didResignKey` 检查是否足够。
- 拖到 Finder、TextEdit、Pages、Preview 等目标时，纯文本、RTF、HTML、PNG/TIFF 是否按预期被接收，富文本是否没有降级。
- 拖拽开始后立即关闭历史窗口，provider 是否仍能完成；拖拽过程中退出 App 的失败表现是否符合预期。
- 接近 128MiB 的条目在实际机器上的准备耗时、峰值内存和临时文件写入时间。
- 真实用户库中 `.partial` / `.referenceOnly` 条目的文案和入口禁用是否符合实际操作路径。

## 集成审查修正

拖拽目标通常只请求一种格式，缓存现改为每次请求完成后 5 秒空闲即清除，不再等待所有已注册格式都被请求。provider 返回可取消的 Progress，取消后不再交付数据；共享物化的完成写回按 operation UUID 防止旧等待者清除新任务。预览允许零长度文本，并校验固定临时根为当前用户私有目录，拒绝符号链接或宽松权限根。以上仍只经静态编译，未执行真实 Quick Look 或拖拽。
