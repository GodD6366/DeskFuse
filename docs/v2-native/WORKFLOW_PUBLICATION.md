# 原生工作流结果发布与受控粘贴

> 状态：2026-11-22，在 `1c284e5` 已有工作流 App 基础上补齐结果发布语义。本批只改工作流相关源码，未启动 App，未运行工作流，未写剪贴板，未注入按键，未请求权限，未运行测试，未提交。

## 结论

- `WorkflowImageOutputShape` 现在进入真实执行结果：`followSource` 保持原有单图内联行为，`image` 强制按图片发布，`file` 强制只发布文件 URL。
- 文本结果可以在需要共享或粘贴回退时物化为 `result.txt`，返回持久目录 URL，不再依赖执行租约存活。
- 本机粘贴只在“捕获目标、目标仍是同一前台应用、不是 DeskFuse、辅助功能已授权、系统通用剪贴板、发布后 changeCount 仍匹配”全部成立时发送 Cmd+V；任一条件不成立都明确失败，但结果已经复制并保留为可恢复文件。
- 从工作流窗口直接运行通常无法取得窗口打开前的原前台应用；此时会识别出 DeskFuse 自己并拒绝粘贴，不会把编辑器当作目标。结果仍会复制并保留为文件。
- 新增显式结果清理接口：只按调用方指定的结果 ID 删除，且不删除当前剪贴板引用、调用方额外保护或仍处于打开状态的运行目录。没有按时间自动清理。

## 文件

| 文件 | 内容 |
| --- | --- |
| `native/macos/DeskFuseCore/Workflow/WorkflowExecution.swift` | 执行结果携带 `presentation`，图片步骤把 `outputShape` 写入每个结果项 |
| `native/macos/DeskFuseCore/Workflow/WorkflowResultPublication.swift` | 结果展示元数据、图片 UTI 映射、`result.txt` 写入接口 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowSession.swift` | 发布信息增加粘贴结果和文本文件 URL；文本物化；显式清理入口 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowPaste.swift` | 前台目标捕获、权限/焦点/剪贴板校验、Cmd+V 发送 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowResultRetention.swift` | 持久结果盘点与显式删除，剪贴板/活跃运行保护 |
| `native/macos/DeskFuseApp/HistoryModel.swift` | 发布路径按 `presentation` 写图片或文件，粘贴失败仍返回持久结果 |
| `native/macos/DeskFuseApp/WorkflowsModel.swift` | 运行前捕获粘贴目标，粘贴结果映射为界面提示 |

## outputShape 的实际语义

执行器不再只在 App 侧根据“是否只有一个图片文件”猜测发布方式。`WorkflowResultPresentation` 记录最终结果类型和需要按图片内联的相对路径：

```swift
public struct WorkflowResultPresentation {
    public enum Kind { case text, files }
    public struct Image {
        public let relativePath: String
        public let uniformTypeIdentifier: String
    }
    public let kind: Kind
    public let images: [Image]
}
```

`WorkflowExecutionResult.presentation` 跟随结果一起返回。每个处理项在内部携带：

- `outputShape`：来自最近的压缩、缩放或格式转换步骤。
- `imageType`：该步骤实际编码格式对应的 UTI；源图片没有经过图片步骤时按扩展名映射。

规则：

| `outputShape` | 最终行为 |
| --- | --- |
| `followSource` | 单个图片沿用原行为：图片数据 + 文件 URL 同时发布；多文件只发布文件 URL |
| `image` | 结果项强制作为图片发布；不是图片、超过 128 MiB 或无法确定 UTI 时执行明确失败 |
| `file` | 即使只有一个图片，也只发布文件 URL，不附带图片数据 |

ZIP 结果始终是 `file`。系统快捷指令声明为图片时写入 `image`，声明为文件时写入 `file`。重命名保留当前 `outputShape`；后续图片步骤会覆盖为它自己的设置。

App 侧先复核租约和结果 URL，再把结果复制到持久目录。只有出现在 `presentation.images` 的条目才读取图片数据并附加到对应 `NSPasteboardItem`；其他条目只写 `fileURL`。因此用户选择“文件”时不会再被 App 的扩展名推断改回图片。

## 文本 `result.txt`

核心接口：

```swift
WorkflowTextResultWriter.write(_:to:)
```

它在工作区的私有 stage 中创建 `result.txt`：

- UTF-8，最大 `WorkflowLimits.maximumTextBytes`。
- 通过 `O_EXCL` 创建临时文件，再用 `renameatx_np(RENAME_EXCL)` 安装为 `result.txt`；不会覆盖同名文件。
- 文件权限 `0600`，目录继承工作区的 `0700`。

AppSupport 接口：

```swift
NativeWorkflowResultMaterializer.stageText(_:baseDirectory:)
```

它创建独立工作区、写入 `result.txt`、调用 `detachResults()` 转交给持久结果目录，并返回 `NativeWorkflowStagedResult`，其中 `textFile` 指向真实文件 URL。`stage(_:baseDirectory:materializeText:)` 在 `materializeText == true` 且结果没有文件时使用这条路径。

当前接入点：

- 末尾“粘贴”的纯文字结果：发布到剪贴板前先物化 `result.txt`。
- `returnResult` 的纯文字结果：物化为 `result.txt` 并作为文件结果返回。
- 末尾“复制”的纯文字结果：仍只写剪贴板，不额外落盘。

## 受控本机粘贴

### 目标捕获

工作流模型创建时（窗口激活前）先捕获一次：

```swift
NativeWorkflowPasteController.captureFrontmost()
```

记录当时前台应用的 PID、bundle identifier、显示名称和 launch date。`performRun()` 开始时再捕获当前前台应用：

- 当前前台不是 DeskFuse 时使用当前值；
- 当前前台已经是 DeskFuse 时使用窗口创建前捕获的值；
- 两者都是 DeskFuse 或都不可用时保留该结果，让发布阶段明确返回 `.targetIsDeskFuse` 或 `.targetNotCaptured`。

从工作流窗口点击“运行”时，前台通常已经是 DeskFuse；因此会使用窗口打开前的前台应用作为候选。但发布时仍要求该应用重新成为当前最前应用，否则不会粘贴。不会把 DeskFuse 自身当作目标。

### 发布与粘贴顺序

1. 先完成工作流执行并把结果复制到持久目录。
2. 再次确认调用开始时捕获的剪贴板 generation 未变化。
3. 写入前先做一次目标与权限预检；预检不通过时不发送按键，但仍把结果写入剪贴板作为复制回退。
4. 写入系统通用剪贴板。
5. 记录写入后的 `changeCount`。
6. 重新校验目标：
   - 目标存在；
   - PID 不是 DeskFuse；
   - bundle identifier 不是 DeskFuse；
   - 进程仍运行，bundle 和 launch date 与捕获时一致；
   - 仍是当前最前应用；
   - `AXIsProcessTrusted()` 与 `CGPreflightPostEventAccess()` 已授权；
   - 使用的是 `NSPasteboard.general`；
   - `changeCount` 仍等于刚发布后的值。
7. 全部成立才用 `CGEvent.postToPid(_:)` 向该 PID 发送 Command-V。

不会调用 `AXIsProcessTrustedWithOptions`，不会弹出辅助功能授权提示。未授权时返回 `.accessibilityDenied`，结果保留。

### 失败仍可恢复

`NativeWorkflowPublication` 现在包含：

```swift
public let paste: NativeWorkflowPasteOutcome
public let textFile: URL?
```

`paste` 可能是 `notRequested`、`pasted(target)` 或 `unavailable(failure)`。失败分支包括：

- `targetNotCaptured`
- `targetIsDeskFuse`
- `targetTerminated`
- `targetNotFrontmost`
- `accessibilityDenied`
- `clipboardChanged`
- `pasteboardUnavailable`
- `eventInjectionFailed`

粘贴失败不会丢弃结果：发布前已经写入持久目录，文字结果另有 `result.txt`，`publication.files` 仍返回这些 URL，`copied` 仍表示剪贴板是否已经写入。剪贴板发布本身失败时会抛错；若剪贴板已经暴露了本次结果文件 URL，则保留目录避免悬空引用，否则清理本次暂存目录。

成功返回只表示系统接受了事件；本模块无法确认目标应用真的把内容插入到某个输入框。

## 结果保留与清理

持久结果位于：

```text
<应用数据目录>/WorkflowResults/result-<UUID>/
```

显式接口：

```swift
await session.retainedResults(protecting: [URL])
await session.removeRetainedResults([UUID], protecting: [URL])
```

`NativeWorkflowResultRetention` 的保护规则：

- 只处理 `WorkflowResults` 的直接子目录，且名称必须是规范 `result-<UUID>`。
- 不跟随符号链接；必须是当前用户所有、权限 `0700` 的目录。
- 当前系统剪贴板中的文件 URL 指向的结果目录不会删除。
- 调用方通过 `protecting:` 传入的结果 URL 不会删除；传入父目录或无关键路径时保护全部。
- `<base>/<UUID>` 运行目录仍存在时，对应的 `result-<UUID>` 视为活跃运行并保护。
- 路径比较同时覆盖标准化路径、符号链接解析结果和大小写不敏感前缀。
- `modifiedAt` 只用于盘点，不参与删除决策。

没有“超过 N 天自动删除”的后台扫描。其他进程可能仍持有某个文件 URL，过期时间无法证明它已不再使用，因此删除必须由调用方明确指定结果 ID。

清理接口目前没有接到工作流窗口；不调用它时结果仍会积累。这是本批有意保留的显式操作，不是自动策略。

## 编译检查

核心工作流类型检查通过：

```sh
cd native/macos
swiftc -typecheck -swift-version 6 -module-name DeskFuseCore \
  DeskFuseCore/Transfer/TransferManifest.swift \
  DeskFuseCore/Transfer/TransferDisk.swift \
  DeskFuseCore/Workflow/*.swift
```

本次编译时，工作树中其他 Agent 正在修改 `Transport/`，直接全量构建在 `NativeControlPeer.swift` 的 `queueAudio` 上失败，不能归因于本批。因此使用 `HEAD` 快照，叠加本批 7 个工作流文件后编译：

```sh
swift build --package-path "$SNAPSHOT/native/macos" \
  --scratch-path "$SCRATCH" --target DeskFuseAppSupport
swift build --package-path "$SNAPSHOT/native/macos" \
  --scratch-path "$SCRATCH" --target DeskFuseApp
swift build --package-path "$SNAPSHOT/native/macos" \
  --scratch-path "$SCRATCH" --product DeskFuseNativeApp
```

三个命令均得到 `Build complete!`。这只证明 Swift 6 类型、并发隔离和链接通过，不证明运行时行为。

## 仍未验证与剩余边界

1. **真实粘贴未验收**：没有启动 App、没有授予/检查辅助功能、没有发送 Cmd+V、没有验证 `changeCount` 时序、目标应用实际插入和焦点切换。
2. **窗口入口限制**：窗口创建前捕获的目标只有在发布时重新成为最前应用才会粘贴。用户若一直停留在 DeskFuse，粘贴会安全失败并保留复制结果；不会等待焦点、不会主动激活目标。更可靠的菜单/全局快捷键入口不在本批允许修改范围。
3. **界面旧文案**：`WorkflowsView` 未修改。粘贴步骤和运行面板显示本批的新说明，但 `runDisabledReason` 仍保留“把末尾步骤改为复制”的旧文案；当 `canRun` 为 false 时可能显示不准确。运行按钮本身已不再因末尾是粘贴而禁用。
4. **清理未接 UI**：显式接口存在，但没有按钮或自动调用；结果目录仍可能无限积累，直到调用方显式删除。
5. **多图内联未实机验证**：`image` 形状在批量结果中会为每张图片分别附加图片数据和文件 URL；每张仍受 128 MiB 限制，批量内联总内存未额外限制。多 item 剪贴板行为没有运行验证。
6. **事件成功不等于插入成功**：`postToPid` 没有返回值，只能确认事件已提交给系统。
7. **图片 UTI 映射固定**：支持 png、jpeg、tiff、gif、bmp、heic/heif、webp；其他系统图片类型按文件发布。
8. **输出形态只影响最终发布**：中间步骤仍使用私有工作副本；`outputShape` 不改变压缩/转换本身的产物。
9. **文本共享范围**：`result.txt` 只在纯文字且 `paste` 或 `returnResult` 时物化；`copy` 不落盘，网络共享未接入。
10. **清理竞态**：显式删除只在调用时刻检查保护，无法与系统剪贴板或其他进程原子锁定。调用方不能在即将发布结果的同时删除同一 ID；当前没有 UI 自动触发该竞态。
11. **临时运行目录**：清理只针对已转交的 `result-*`；崩溃遗留的 `<UUID>` 临时运行目录不在接口范围，避免误删仍被活跃租约使用的目录。

本批没有测试、没有运行 App、没有写真实剪贴板、没有注入按键、没有请求权限、没有发布、没有提交。

主 Agent 审查补充：内联图片按一次发布累计限制 128 MiB；粘贴前剪贴板已变化时保留结果文件且不覆盖当前内容；PID 的启动时间要求完全匹配。窗口已接显式“清理旧结果”确认，保护本次结果、当前剪贴板 URL 和运行目录。系统只接受事件并不证明目标应用实际插入，界面据此显示“已发送粘贴”。本阶段仅完整包编译，未做运行时验收。
