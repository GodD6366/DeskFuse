# 原生工作流核心（阶段实现）

> 状态：2026-11-22，可编译的 native 核心阶段。只实现 Swift 值模型、目录合并、本地原子持久化和纯文字执行；未接入 App、网络同步、文件/图片/系统快捷指令或真实剪贴板动作。本批未运行测试、PoC 或 App。

## 结论与边界

- `native/macos/DeskFuseCore/Workflow/` 新增独立模块，不依赖 Rust 引擎，也不改变 v1 的产品执行路径。`docs/WORKFLOWS.md` 描述的产品契约仍由现有 Rust 引擎承担。
- 已实现：工作流定义与步骤值模型、最多 32 步的输入/输出类型验证、稳定 ID、逻辑修订、向量时钟、删除墓碑、确定性目录合并、冲突分支保留、本地私有目录原子持久化、纯文字字面替换/首尾清理、末尾输出语义、取消和递归/深度防护。
- 未实现：文件、文件夹、重命名、ZIP、图片压缩/缩放/转换、系统快捷指令执行、本机快捷指令绑定、真实复制/粘贴、全局快捷键、自动规则、触发防回环的完整业务入口、网络摘要/补齐/确认、App 编辑器与运行界面、v1 数据迁移、Windows 端。
- 模型可以保存暂不执行的步骤类型，但执行器遇到非文字步骤会明确返回 `unsupportedStep`，不会静默跳过或把它当作已完成。

## 文件

| 文件 | 内容 |
| --- | --- |
| `WorkflowModel.swift` | 步骤、定义、内容类型、图片参数、限制与验证错误 |
| `WorkflowCanonical.swift` | 与 Swift 哈希/JSON 排序无关的确定性字节编码、SHA-256 摘要 |
| `WorkflowCatalog.swift` | 修订/向量时钟/记录/墓碑、目录合并、冲突保留与恢复、目录校验 |
| `WorkflowPersistence.swift` | `WorkflowCatalogStore` 私有目录、独占租约、原子读写 |
| `WorkflowExecution.swift` | 固定执行计划、取消令牌、循环防护、纯文字执行与输出结果 |

## 值模型与验证

`WorkflowDefinition` 使用版本 `2`，`WorkflowStepKind` 覆盖现有产品步骤。稳定 ID 是定义的身份，名称、启停、输入类型和步骤都可在同一 ID 下产生新修订。

| 约束 | 规则 |
| --- | --- |
| ID | 非空、UTF-8 不超过 128 字节、不含控制字符 |
| 名称 | 去首尾空白后非空，最多 80 个字符 |
| 步骤数 | 1–32 |
| 文字参数 | `find` / `replacement` / `prefix` / `suffix` 各不超过 16 KiB |
| 文字替换 | `find` 不能为空，执行时为区分大小写的字面替换，不用正则 |
| 输出 | 必须且只能有一个 `copy`/`paste`，并且位于最后一步 |
| 图片 | 质量 1–100；目标体积 1 KiB–128 MiB；最长边 1–16384；比例 1–100%；`resize` 必须且只能选择最长边或比例之一 |
| 系统快捷指令 | 逻辑 ID 非空且同一流程内不重复，名称不超过 1 KiB；本阶段不解析本机绑定 |

类型流按当前输入类型逐步推进：

1. `textReplace` / `textTrim` 只接受 `any` 或 `text`，产生 `text`。
2. `rename` / `zip` 只接受 `any` 或 `files`，产生 `files`。
3. 图片步骤只接受 `any` / `image` / `files`，保持当前类型。
4. `systemShortcut` 使用步骤声明的 `shortcutOutput`。
5. `copy` / `paste` 接受前序结果，只承担末尾输出语义。

## 目录、修订与合并

记录键为 `workflow:<稳定ID>`。每条记录保存：

- 逻辑修订 `(counter, author)`，`author` 是稳定的设备标识；
- 有界向量时钟，记录已观察到的设备修订；
- 定义或 `nil` 墓碑。删除不删除记录，避免离线设备用旧定义复活。

本地保存/删除会观察同键冲突分支的全部时钟，把本地设备计数加一，再生成新修订。这样恢复冲突分支后，本地意图仍支配此前分支。

合并规则是确定性的：

| 情况 | 结果 |
| --- | --- |
| 本地没有记录 | 插入 |
| 入站时钟支配本地 | 接受入站 |
| 本地时钟支配入站 | 保持本地 |
| 双方时钟相等且内容相同 | 幂等；若对端给出更大修订，收敛到较大修订，不产生冲突 |
| 双方时钟相等但内容不同 | 拒绝覆盖，返回 `equalRevisionDifferentContent` |
| 双方修订完全相同但内容不同 | 拒绝覆盖，避免同版本分叉 |
| 双方并发 | 按 `(revision.counter, author UTF-8)` 决胜；败者按规范记录摘要存入冲突表 |

冲突表最多 256 条，记录最多 2048 条。恢复冲突不会直接回放旧修订，而是以观察全部时钟的新本地修订保存败者定义。目录摘要只覆盖排序后的记录，不覆盖本地冲突表，因此冲突备份不会让已同步内容显示为不同。规范字节编码用于同版本内容比较、冲突 ID 和摘要，不是已冻结的跨栈线格式。

## 本地持久化

`WorkflowCatalogStore` 是一个 actor，串行化 `load` / `save` / `close`：

- 目录以 `0700` 创建并通过 `TransferDirectory` 做属主、类型和权限检查；
- 使用独占 `flock` 租约，第二个打开者失败，而不是共用写入；
- 文件为 `workflows.json`，读取上限 64 MiB；
- 写入先落到同目录临时文件，`fsync` 后用 `renameat` 替换，再同步目录；
- JSON 使用排序键，便于诊断和稳定落盘；
- 解码失败、版本不符或目录校验失败统一返回 `corruptStore`，不覆盖已有文件；
- 加载/保存时把本地设备 ID 归一化为当前设备，但保留历史作者时钟和修订计数。

目录值是事务性的：保存、删除、合并或恢复失败时，调用方手中的 `WorkflowCatalog` 不变；持久化由宿主显式调用 `save`，本模块不会在每次变更后自动写盘。

## 文本执行核心

`WorkflowExecutionPlan` 在创建时验证定义并复制值语义快照，固定步骤、输出模式、定义摘要和可选的目录摘要。执行期间再编辑目录不会改变正在运行的计划。

- 输入目前只有 `.text(String)`；定义的输入类型必须是 `any` 或 `text`。
- `textTrim` 去掉整段文字首尾空白和换行，不改动中间内容。
- `textReplace` 使用 `replacingOccurrences(..., options: [.literal])`，区分大小写，不解释正则。
- 替换前先扫描并估算结果的 UTF-8 体积；超过运行预算立即失败，避免“短查找 + 大替换”放大内存。
- 默认文字预算 16 MiB，可配置上限 64 MiB。这是本阶段运行限制，不是已冻结的跨平台产品协议。
- 最后一步 `copy` / `paste` 只产生 `copy` / `paste` 输出语义；共享调用可用 `.returnResult` 覆盖为返回文字结果。
- 执行器不读取或写入 pasteboard，不注入按键，也不检查前台焦点、剪贴板版本或粘贴目标。这些仍由宿主和后续业务层负责。

结果包含文字、输出语义、实际执行步数、定义 ID、修订、定义摘要和可选目录摘要。本阶段所有计划都按固定 1–32 步顺序执行一次，不存在动态插入、循环或重复步骤。

## 取消与循环防护

- `WorkflowCancellationToken` 是线程安全的协作取消标记；每个步骤前后、长替换扫描期间每 1024 个匹配、以及输出前都会检查。
- 文字替换本身是同步 Foundation 调用，不能在单个调用内部中断；取消会在调用返回后的检查点生效。
- `WorkflowLoopGuard` 按当前线程记录活动定义 ID 和嵌套深度。同一线程递归触发同一工作流会返回 `recursiveExecution`；不同线程可以并行运行同一流程。
- 嵌套执行深度上限为 8。该防护服务于未来的触发入口，本阶段执行器自身不会回调另一个工作流。

## 编译验证

实际执行：

```sh
swift build --package-path native/macos --scratch-path /tmp/deskfuse-workflow-build
```

该共享工作区命令当前失败在 `native/macos/DeskFuseCore/Migration/`（其他并行进行中的改动：`MigrationSupport` 缺失 `MigrationPaths` 并遮蔽 `lstat`，`MigrationPrecheck` 缺少 `currentSchema`，`MigrationTree` 修改只读汇总字段），不是本批 Workflow 文件。

本批另外执行与 Workflow 相关的编译检查：

```sh
cd native/macos
swiftc -typecheck -swift-version 6 -module-name DeskFuseCore \
  DeskFuseCore/Transfer/TransferManifest.swift \
  DeskFuseCore/Transfer/TransferDisk.swift \
  DeskFuseCore/Workflow/WorkflowCanonical.swift \
  DeskFuseCore/Workflow/WorkflowModel.swift \
  DeskFuseCore/Workflow/WorkflowCatalog.swift \
  DeskFuseCore/Workflow/WorkflowPersistence.swift \
  DeskFuseCore/Workflow/WorkflowExecution.swift
```

以上类型检查通过。将 `native/macos` 复制到临时目录并排除未完成的 `DeskFuseCore/Migration/` 后，用同一 `Package.swift` 构建全部产品得到 `Build complete!`。**没有运行测试、PoC、App 自检或硬件/双机操作**，因此以上只是编译通过，不是目录合并、持久化、取消或文字结果的运行时验收。

## 未完成与下一门禁

1. **文件与图片**：文件/文件夹租约、源清单复核、重命名、ZIP、图片解码/编码、体积约束和失败回退尚未接入执行器；当前只做类型建模与验证。
2. **系统快捷指令**：同步逻辑 ID 与本机绑定表、真实调用、输入私有副本、10 分钟等待、取消和副作用边界尚未实现。
3. **真实输出**：复制/粘贴的 pasteboard 写入、剪贴板版本复核、焦点/目标检查、共享结果物化和失败回退尚未实现；不能把 `WorkflowOutputDisposition` 当作已粘贴。
4. **同步业务**：没有对端摘要交换、可信会话绑定、缺失记录补齐、确认摘要或离线完成状态。目录摘要只证明本地记录内容，不代表任何对端已确认。
5. **App/规则/迁移**：没有工作流编辑器、运行入口、全局快捷键、自动规则、共享任务、`image_workflows_v1` 迁移或 v1 数据读取。
6. **跨栈合同**：规范编码和合并规则尚未与 Rust 实现做黄金向量互操作，也没有写入 `spec/`。在协议冻结前，不应把本地 JSON 或规范字节当作跨栈稳定格式。
