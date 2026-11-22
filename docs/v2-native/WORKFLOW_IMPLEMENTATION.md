# 原生工作流核心（阶段实现）

> 状态：2026-11-22，第二个 native 核心阶段。在已提交的 `0aa811b` 之上，新增文件/文件夹私有工作副本、只读源清单复核、顶层重命名、ZIP、ImageIO 图片处理、系统快捷指令本地绑定与受控进程，以及显式结果租约。没有接入 App、网络同步、剪贴板动作或 v1 迁移。本批只编译，没有运行工作流、测试、App、设备访问或系统快捷指令。

## 结论与边界

- 本模块位于 `native/macos/DeskFuseCore/Workflow/`，不依赖 Rust 引擎，也不改变 v1 的产品执行路径。`docs/WORKFLOWS.md` 描述的产品契约仍由现有 Rust 引擎承担。
- 已实现：值模型与目录合并；纯文字字面替换/首尾清理；文件与文件夹私有工作副本；只读源 manifest 的读入前、复制后、输出前复核；顶层重命名（文件保留扩展名、大小写不敏感去重）；原生 ZIP 写入（保持层级、ZIP64）；ImageIO 压缩/缩放/格式转换；图片像素、编码与目标体积上限；取消清理；显式结果租约；系统快捷指令的本地逻辑 ID 绑定与受控 `/usr/bin/shortcuts` 调用。
- 未实现：真实复制/粘贴与剪贴板版本、焦点检查；共享结果物化与失败回退；网络摘要/补齐/确认；自动规则、共享任务、全局快捷键；App 编辑器与运行界面；`image_workflows_v1` 迁移；Windows 端；跨栈黄金向量。
- 图片步骤对系统不支持的编码格式明确失败（当前 macOS ImageIO 不提供 WebP 编码器），不会把源文件当作“转换成功”返回。系统快捷指令不存在或返回类型不符也明确失败。
- 本批没有运行任何 PoC、测试、App 自检、真实文件/图片处理或快捷指令。下面的结论是编译与静态审查结论，不是运行时验收。

## 文件

| 文件 | 内容 |
| --- | --- |
| `WorkflowModel.swift` | 步骤、定义、内容类型、图片参数、限制与验证错误 |
| `WorkflowCanonical.swift` | 与 Swift 哈希/JSON 排序无关的确定性字节编码、SHA-256 摘要 |
| `WorkflowCatalog.swift` | 修订/向量时钟/记录/墓碑、目录合并、冲突保留与恢复 |
| `WorkflowPersistence.swift` | `WorkflowCatalogStore` 私有目录、独占租约、原子读写 |
| `WorkflowNames.swift` | 名称规范化、大小写不敏感键、扩展名拆分、去重命名 |
| `WorkflowSource.swift` | 只读源树 manifest、签名、符号链接/特殊文件拒绝、前后复核 |
| `WorkflowWorkspace.swift` | 私有运行目录、复制、结果租约与关闭清理 |
| `WorkflowRename.swift` | 顶层重命名计划与两阶段 `renameat` |
| `WorkflowZip.swift` | 无 shell 的确定性 ZIP 写入器（stored + ZIP64） |
| `WorkflowImage.swift` | ImageIO 解码、缩放、编码、白底、目标体积拟合 |
| `WorkflowShortcuts.swift` | 本机绑定表、`shortcuts` 列表与受控 `Process` 执行 |
| `WorkflowExecution.swift` | 固定执行计划、取消、循环防护、文字/文件/图片/快捷指令执行、结果租约 |

## 输入与私有工作副本

`WorkflowInput` 保留 `.text(String)`，新增 `.files([URL])`。旧调用 `WorkflowInput.text(...)`、`result.text` 和 `WorkflowExecutor()` / `WorkflowExecutor(loopGuard:)` 仍然可用。文件运行的 `result.text` 为空串；文件结果从 `result.files` 读取。

文件输入只接受用户显式选择的文件或文件夹：

- 符号链接、FIFO、socket、设备节点一律拒绝，不会跟随链接或阻塞读取。
- 名称必须是合法 UTF-8 组件，不含控制字符、`/` 或 `\`；显示名称使用 NFC 规范化。
- 普通文件/文件夹上限沿用传输容量：最多 `4096` 个条目、总大小最多 `8 GiB`，不是图片的 `128 MiB` 限制。
- 读取源文件时只使用 `O_RDONLY | O_NOFOLLOW`，并在文件描述符上 `fstat` 前后比对设备、inode、大小、mtime、ctime 与链接数。

执行流程：

1. 读入前捕获整棵源树 manifest，生成规范摘要。
2. 复制到本次运行独有的 `0700` 私有目录；目标文件为 `0600`、单链接、`O_EXCL` 创建。
3. 复制完成后重新捕获源 manifest，摘要不一致即失败。
4. 所有步骤只修改私有副本。
5. 输出前再次复核源 manifest；源被替换、修改或删除时不发布结果。

同一批中来自不同目录的同名顶层项目按 `name`、`name 2` 去重。工作副本根目录必须不属于任何用户源目录；结果只写入私有运行目录，`close()` 只删除该运行目录。

## 顶层重命名

`rename` 只改所选顶层项目的输出名称：

- 文件使用最后一个扩展名作为保留部分，查找/替换、前缀、后缀只作用于主干，例如 `photo.jpg` 的前缀 `2026-` 得到 `2026-photo.jpg`。
- 目录按完整名称处理，不拆扩展名；目录内部名称不变。
- 名称冲突按大小写不敏感键（NFC + POSIX case folding）判断，使用 `name 2.ext`、`name 3.ext` 递增。
- 未修改的项目先保留自己的名称，改名项目不能抢占其他项目已有的名称。
- 实际改名使用两阶段 `renameatx_np(RENAME_EXCL)`：先把所有旧名移到临时名，再安装最终名，避免 A→B、B→C 时互相覆盖。

## ZIP

`zip` 将当前全部顶层项目打成一个 ZIP，不调用 `ditto`、`zip` 或任何 shell：

- 目录条目与子条目保持原有层级，路径使用 `/`，UTF-8 标志位置位。
- 条目顺序按当前项目顺序，目录内按 UTF-8 字节序排序；时间戳固定为 1980-01-01，保证同一输入产生确定结果。
- 单个条目或中央目录超过 `0xFFFFFFFF` 时写入 ZIP64 额外字段、ZIP64 EOCD 与 locator。
- 输入总大小仍受 `8 GiB` 预算约束，写入前检查归档增长与磁盘余量。
- **当前使用 stored（method 0），未链接 DEFLATE**；归档层级和内容正确，但文本类文件不会压缩变小。这是本阶段的明确限制，不把压缩率当作已完成。

## 图片

图片步骤只处理显式选择的图片文件；批量中只要有目录或非图片文件，整批明确失败，不静默跳过。

解码：

- 输入编码上限 `128 MiB`，单边不超过 `16384`，解码像素不超过 `32 Mi`（同时是 `128 MiB` RGBA 缓冲）。
- 多帧/动图拒绝；ImageIO 以 `ShouldCache=false` 打开，按最大边生成缩略图并应用方向变换。
- 统一在 sRGB 8-bit 上下文处理。

处理：

- 缩放按最长边或比例计算，只缩小不放大；不能缩小的 `resize` 直接返回原编码，避免无意义重编码。
- `compress` 保持当前格式；没有目标体积时，若重编码结果不小于原文件且格式未变，保留原文件。`convert` 使用步骤声明的 PNG/JPEG/WebP/HEIC。
- PNG 保留 alpha；JPEG 与 HEIC 在白色不透明底面上合成，避免透明区域变黑。
- 编码前检查 `CGImageDestinationCopyTypeIdentifiers()` 是否包含目标 UTI。当前系统没有 WebP 编码器时返回 `imageEncodingUnsupported(.webp)`；不会输出伪 WebP。

体积：

- 单张编码结果始终不得超过 `128 MiB`。
- 声明 `targetBytes` 时，先按质量搜索（下限 40），质量仍不够则按 0.8 逐步缩小到最长边 256，最多 32 次；仍超限则返回 `imageTargetUnreachable`。
- 后续 `resize`/`convert` 可能让最终文件再次超限，因此所有图片步骤结束后对最终文件再执行一次目标体积约束；仍无法达到则失败，而不是返回超限结果。

## 系统快捷指令

- `WorkflowShortcutBindingStore` 在私有目录保存逻辑 ID → 本机 identifier/name 的 JSON 绑定；原子写入，读取上限 1 MiB，重复逻辑 ID 视为损坏。快捷指令本体不进入同步目录。
- `WorkflowShortcutRunner` 只用参数数组调用 `/usr/bin/shortcuts`，不经过 shell。先以 `list --show-identifiers` 校验绑定的 identifier 仍存在；列表等待上限 15 秒。
- 执行最长 600 秒；取消或超时先发送 `SIGTERM`，等待最多 2 秒，仍未退出则 `SIGKILL`，并等待子进程回收。已经产生的外部副作用无法撤销。
- 输入是私有工作副本：文字写为运行目录中的 UTF-8 文件，文件/文件夹直接使用私有副本。输出写在本运行独立的目录。
- 返回类型按真实产物校验：文字必须能以 UTF-8 解码；图片必须能被 ImageIO 识别且不超过 `128 MiB`；文件集合必须非空。声明的文字/图片/文件类型与实际产物不符时失败。
- 多文件 `--input-path` 的具体 CLI 形态尚未实机验证；本实现按重复 `--input-path` 传递，每个输入一个参数对。真实快捷指令的返回类型组合需要实机验收。

## 结果生命周期

`WorkflowResultLease` 拥有结果目录：

- 结果 URL 位于 `lease.rootURL`（私有 `stage` 目录）之下，`relativePath` 是顶层名称，目录结果保留内部层级。
- 宿主在完成复制、传输或共享接管前必须保持租约；`close()` 幂等删除整个私有运行目录，包括输入副本、中间产物和结果。
- 租约关闭后再访问结果返回 `resultLeaseClosed`；关闭不会触碰任何用户源路径。
- 纯文字结果直接保存在内存中，不创建租约；带快捷指令等步骤的文字运行失败或取消同样清理工作目录。
- 本模块不写剪贴板、不注入按键、不检查前台焦点或剪贴板版本；`copy`/`paste` 仍只是末尾输出语义。

## 取消与清理

- `WorkflowCancellationToken` 在每步前后、复制每个 1 MiB 块、ZIP 的校验和读写循环、图片每次编码/拟合迭代、快捷指令轮询期间检查。
- 任一步失败或取消，执行器关闭工作目录；结果租约尚未发布时不会留下可见结果。
- 文字替换是同步 Foundation 调用，不能在单次调用内部中断；取消在调用返回后的检查点生效。
- `WorkflowLoopGuard` 仍按线程阻止同一流程递归触发，嵌套深度上限 8。

## 限制与错误

| 限制 | 值 |
| --- | --- |
| 普通文件/文件夹条目 | 4096 |
| 普通文件/文件夹总大小 | 8 GiB |
| 单张图片输入/输出编码 | 128 MiB |
| 解码像素 | 32 Mi |
| 图片单边 | 16384 |
| 图片目标体积 | 1 KiB–128 MiB |
| 文字替换/重命名参数 | 每项 16 KiB |
| 文字运行预算 | 默认 16 MiB，上限 64 MiB |
| 系统快捷指令等待 | 600 秒 |
| 运行文件夹深度 | 64 |

新增错误包括 `invalidSource`、`sourceChanged`、`fileTooLarge`、`unsafeFileName`、`unsafeWorkspace`、`workspaceClosed`、`resultLeaseClosed`、`imageDecodeFailed`、`imageEncodeFailed`、`imageEncodingUnsupported`、`imageTooLarge`、`imageTargetUnreachable`、`shortcutNotBound`、`shortcutNotFound`、`shortcutFailed`、`shortcutTimedOut`、`shortcutOutputMismatch`、`fileOperationFailed`。执行器不会把未执行的步骤计为完成，也不会用源文件伪装转换结果。

## 编译验证

Workflow 相关类型检查通过：

```sh
cd native/macos
swiftc -typecheck -swift-version 6 -module-name DeskFuseCore \
  DeskFuseCore/Transfer/TransferManifest.swift \
  DeskFuseCore/Transfer/TransferDisk.swift \
  DeskFuseCore/Workflow/*.swift
```

共享工作区中其他 Agent 正在修改 `Migration/`、`Mouse/`、`HIDPP/`、Transport 和 App 文件，直接在工作树上运行完整 `swift build` 不能归因于本批 Workflow 变更。因此完整产品构建使用已提交的 `HEAD` 快照，只把本批 `DeskFuseCore/Workflow/` 覆盖进去：

```sh
git archive HEAD native/macos | tar -x -C "$SNAPSHOT"
cp -R native/macos/DeskFuseCore/Workflow "$SNAPSHOT/native/macos/DeskFuseCore/Workflow"
swift build --package-path "$SNAPSHOT/native/macos" --scratch-path /tmp/deskfuse-wf-scratch
```

该快照构建得到 `Build complete!`。这证明 当前Swift 6.4.2工具链、Swift tools 6.2声明下的类型与链接正确，**不证明** ZIP 可被解压、ImageIO 在真实素材上的结果、`shortcuts` 的真实返回类型、取消时序或源文件竞态。没有运行测试、PoC、App 或设备操作。

## 未完成与下一门禁

1. **真实输出**：pasteboard 写入、剪贴板版本复核、焦点/粘贴目标检查、共享结果物化与失败回退。
2. **同步业务**：可信会话上的摘要交换、缺失记录补齐、对端确认、离线完成状态。
3. **App 与规则**：工作流编辑器、运行状态、快捷键、自动规则、共享任务、快捷指令绑定界面、`image_workflows_v1` 迁移。
4. **ZIP 压缩**：当前为 stored；若需要压缩率，应引入可控的 DEFLATE 实现并补真实解压验收。
5. **快捷指令边界**：多文件输入 CLI 形态、10 分钟取消、真实文字/图片/文件返回类型、快速指令嵌套回调防护。
6. **运行时验收**：源变化竞态、取消清理、文件夹/ZIP 层级、图片白底与目标体积、两机共享都需要真实 App 与设备验证；编译通过不能替代。
7. **输出形态**：`WorkflowImageOutputShape` 尚未影响结果元数据；共享文字结果的 `result.txt` 物化尚未实现。
8. **跨栈合同**：规范编码与合并规则尚未与 Rust 做黄金向量互操作。

集成审查补充：快捷指令超时/终止宽限改用ContinuousClock，列表输出运行中限长；文字/图片返回通过O_NOFOLLOW描述符、长度及前后文件签名读取。本地绑定目录取得独占租约。图片输入先复制到私有目录再识别格式，不直接mmap用户源。集成快照全量Swift产品编译通过，未运行工作流。

## App功能入口（2026-11-22）

应用/状态菜单的“工作流…”打开最小编辑及运行窗口（Cmd+3），支持定义增删/复制/启停、步骤参数与顺序、冲突恢复、本机Shortcuts绑定、当前剪贴板或所选文件输入、执行/取消和结果复制。未做美化。运行中固定计划；目录保存/删除/远端合并经过有界串行持久化链，刷新保留未保存草稿。文件结果用既有不跟随符号链接的manifest复制，再原子转交到持久结果目录；复制前复核剪贴板generation，取消不继续发布。

粘贴步骤目前明确拒绝，尚未接原目标PID/焦点及权限校验；outputShape尚未影响发布。持久结果目录还没有过期清理，网络同步/自动规则/全局快捷键将分阶段接入。HEAD快照叠加本App阶段的全量Swift产品编译通过，未运行App、剪贴板、工作流或测试。
