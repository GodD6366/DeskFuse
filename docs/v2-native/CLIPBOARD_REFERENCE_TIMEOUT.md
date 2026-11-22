# 结果保护与启动恢复中的有界剪贴板引用读取

- **状态**：开发实现（2026-11-22），隔离包级编译通过；未运行测试、App、worker、真实剪贴板或权限流程
- **范围**：macOS 主 App 的工作流结果清理、发布失败恢复和启动恢复
- **相关实现**：`ClipboardCaptureWorkerClient`、`DeskFuseClipboardWorker`、`NativeWorkflowResultRetention`、`NativeWorkflowSession`、`HistoryModel`
- **相关文档**：[剪贴板外部 provider 的有界读取](CLIPBOARD_CAPTURE_TIMEOUT.md)、[工作流采集的有界 helper 路径](WORKFLOW_CAPTURE_TIMEOUT.md)

## 问题

历史采集和工作流输入已经移入一次性 `DeskFuseClipboardWorker`，但三条恢复路径仍在 App 进程里同步读取 `NSPasteboard`：

1. `NativeWorkflowResultRetention.pasteboardFileURLs` 在 MainActor 调用 `readObjects(forClasses:options:)`，结果清理依赖它保护当前剪贴板引用的结果目录。
2. `HistoryModel` 启动时用 `data(forType:)` 读取 `cc.godd.deskfuse.files` 和 `cc.godd.deskfuse.origin`，然后决定保留或释放物化文件和保护 token。
3. `HistoryModel` 在文件发布失败后读取 file marker 或 file URL 列表，决定是否保留已发布内容和暂存结果。

这些读取同样可能等待另一个应用的 `NSPasteboardItemDataProvider`。更严重的是，恢复路径一旦把“读不到”当成“空列表”，就会删除仍然被外部应用引用的结果或提前释放保护 token。

## 决策

复用一次性 worker，新增两个只读模式：

- `references`：只读取有界 file URL 列表。不读取文字、图片、RTF、HTML，不统计或打开引用文件。
- `markers`：只读取 DeskFuse 自己的两个 marker 类型。不读取任何普通内容格式。

父进程仍然只负责启动、截止时间、SIGKILL、`waitUntilExit()` 回收、私有目录清理和逐文件校验。helper 缺失、超时、回复无效、代次变化都向上抛出，调用方按失败关闭处理。

```mermaid
flowchart LR
    App["结果清理 / 发布恢复 / 启动恢复"] -->|"references 或 markers 请求"| W["一次性 DeskFuseClipboardWorker"]
    W -->|"仅 file URL 列表或两个 marker"| Files["私有临时目录"]
    App -->|"超时：SIGKILL + reap"| W
    App -->|"失败：保留结果 / 跳过 reconcile"| Keep["不删除、不释放"]
```

## 线协议

`ClipboardCaptureWire.version` 保持 2。新增 `ClipboardCaptureMode.references` 与 `.markers`；原有 `history`、`workflow` 语义不变。

旧 helper 收到新 mode 会以 `invalidRequest` 失败，父进程按失败关闭处理，不会回退到进程内读取。

### references

- 请求仍使用既有字段；`allowOwnPublication` 只限制 `history`，references 不因 origin marker 拒绝。
- 剪贴板存在 `public.file-url` 或 `NSFilenamesPboardType` 时，worker 解析有界 URL 列表：最多 4096 项、单项 8KiB、JSON 列表 4MiB。
- 只有 URL 字符串会写入 `payload-file-urls.json`；不读取任何内容格式，不打开、不复制、不哈希引用文件，也不做目录元数据枚举。
- 文件类型存在但 `readObjects` 无法得到非空 URL 列表时返回 `unsupported`，不把未知状态伪装成空列表。
- 文件类型不存在时返回成功且没有列表，表示“当前剪贴板确实没有文件引用”。
- 读取前后核对 `changeCount`；变化返回 `changedDuringRead`。

### markers

- 只接受 `cc.godd.deskfuse.origin` 与 `cc.godd.deskfuse.files`。
- 每个 marker 最多 8KiB，总计最多 16KiB；marker 数据仍写入 `payload-<n>.bin`，使用与内容 payload 相同的 basename、长度和 SHA-256 校验。
- marker 类型存在但 `data(forType:)` 返回 nil 时返回 `ioFailed`；这是未知状态，不是“没有 marker”。
- marker 类型不存在时返回成功且没有对应条目。
- 不读取文字、图片或引用文件字节。

### 不变的进程合同

- 每次读取一个进程，请求结束即退出；不池化、不复用。
- 父 watchdog 默认 500ms，超时 `SIGKILL`，随后 `waitUntilExit()`；子 watchdog 为 `deadline + 2s`。
- 子进程退出并回收后才读取结果文件。
- 每个文件使用同一 `open(O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)` 描述符做 `fstat`：普通文件、当前用户、单链接、0600、精确长度；随后限长读回并核对 SHA-256。
- 临时目录 0700，成功、失败、超时、取消都删除。

## 失败关闭

| 调用点 | 成功 | 超时 / 未知 / 代次变化 |
| --- | --- | --- |
| `NativeWorkflowSession.retainedResults` | 用读取到的 URL 保护结果并生成可清理列表 | 抛出错误；不把空列表交给 inventory |
| `NativeWorkflowSession.removeRetainedResults` | 只为未受保护的 ID 删除目录 | 抛出错误；本次不删除任何结果 |
| `HistoryModel` 启动恢复 | 用 marker generation 对账物化文件和保护 token | 跳过两类 reconcile；不释放、不删除 |
| `HistoryModel.copyFiles` 发布失败 | marker 匹配时保留 token，不匹配时显式释放 | 视为发布结果未知，保留 token 交给后续启动对账 |
| `HistoryModel.publishWorkflowResult` 发布失败 | 仅当已验证的 URL 列表证明暂存结果未被引用时删除 | 保留暂存目录，避免删除可能已被外部应用持有的文件 |

“成功但确实没有文件引用”仍允许清理；只有读取失败或无法确认时才失败关闭。

## 集成入口

- `DeskFuseCore/Clipboard/LocalClipboardCapture.swift`：wire 增加 `references`、`markers` 模式、marker 类型与大小上限。
- `DeskFuseClipboardWorker/DeskFuseClipboardWorker.swift`：mode 分派；references 只写 URL 列表，markers 只写两个 marker。
- `DeskFuseAppSupport/ClipboardCaptureWorkerClient.swift`：新增 `readFileReferences`、`readMarkers`；按 mode 校验回复形状并读取已校验 payload。
- `DeskFuseAppSupport/NativeWorkflowResultRetention.swift`：`pasteboardFileURLs` 改为 async worker 调用，错误向上传播。
- `DeskFuseAppSupport/NativeWorkflowSession.swift`：持有独立 `ClipboardCaptureWorkerClient`，清理路径不再经过 MainActor 同步读取；关闭时回收客户端。
- `DeskFuseApp/HistoryModel.swift`：启动 marker 读取、文件发布失败 marker 读取、工作流发布失败 URL 读取都改走 helper。

## 已核对的用途

`HistoryModel.publishedClipboardDigest()` 在改动前已无调用方。工作流自动发布在 `WorkflowsAutomationModel` 中改用已知输出的 digest，不再回读 pasteboard。本批删除了这个死方法，避免保留一个随时可能被误用的同步 provider 读取入口。

## 证据

基于 `HEAD` 快照叠加本批 6 个 Swift 文件构建，不包含共享工作区里其他并行任务：

```sh
git worktree add --detach /tmp/deskfuse-refs-build.s0sKCU HEAD
# 复制本批 6 个 native/macos Swift 文件
swift build --package-path /tmp/deskfuse-refs-build.s0sKCU/native/macos
```

结果：最终快照完整构建 `Build complete! (32.23秒)`。构建只覆盖 `DeskFuseCore`、`DeskFuseClipboardWorker`、`DeskFuseAppSupport` 和 App product，没有运行任何 executable。

静态复核：

```sh
git diff --check
rg -n 'readObjects|string\(forType|data\(forType' \
  native/macos/DeskFuseApp/HistoryModel.swift \
  native/macos/DeskFuseAppSupport/NativeWorkflowResultRetention.swift \
  native/macos/DeskFuseAppSupport/NativeWorkflowSession.swift
```

结果：`git diff --check` 通过；上述三个生产路径文件已无同步 pasteboard 读取。

## 未覆盖边界

- 未运行测试、App、worker、PoC、剪贴板、权限或系统服务；未构造真实外部 provider 阻塞。
- 未测量真实 AppKit/XPC 阻塞下 500ms watchdog 的 kill/reap 时延，也未验证父进程崩溃时子 watchdog 的退出时间。
- 未验证生产签名、公证、沙箱和安装路径下的 helper 发现；开发构建通过不代表安装产物可用。
- 未验证 Finder、网络卷、iCloud Drive、promised file、`NSFilenamesPboardType` 的真实 URL 列表行为。
- 未验证启动恢复在 marker 读取失败后跳过 reconcile 的长期 token/文件保留成本；该行为是有意失败关闭，后续启动会再次对账。
- 未验证并发调用导致的 `busy`：同一客户端一次只允许一个 helper，失败关闭，不排队。
- `references` 不读取文件字节，因此不判断引用文件是否存在、是否可访问或内容是否变化；结果清理只按规范化路径字符串保护。
