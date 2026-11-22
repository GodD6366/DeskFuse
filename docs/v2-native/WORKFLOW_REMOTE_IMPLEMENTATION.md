# 工作流远端触发接线（一期）

> 状态：2026-11-22。代码已完成源编译（Swift 6 / macOS 15 target），没有运行测试、App、网络、权限、provider 或双机验收，也没有提交或发布。下面的“已验证”只指编译与静态审查。

## 结论与边界

本批把“远端触发”从本机授权模型接到真实 Control 会话上，并且只复用已有执行路径：

- 请求只携带 `ruleID`，不携带步骤、shell、URL、按键、Shortcut 名称或 native ID。对端无法指定任意 Shortcut 或任意工作流，只能命中本机已经存在、已启用、触发方式为 `.remote`、且被显式授权的规则。
- 授权仍由 `NativeWorkflowAutomationController.grantRemoteTrigger` 创建，绑定精确的 `peerID + sessionID + generation + ruleIDs`。新连接是新的 binding，旧授权不会命中；断连时还会显式撤销。
- 接收端准入调用 `NativeWorkflowAutomationController.submitRemote`，执行仍走注入的 `NativeWorkflowSession.run` 和同一条结果发布路径，没有第二个执行器。
- 授权本身不导出。只有被授权规则的 `id + name` 会以 `.available` 告知对端，用于选择目标；grant id、过期时间、peer/session/代次都不会出网。
- 结果文字来自同一次发布的真实结果，超过内联上限时只报告字节数和 SHA-256，并在接收端把完整文字物化为 `result.txt`。结果文件从不自动上传，必须由人通过已有文件传输通道显式发送。

新增/修改：

| 文件 | 内容 |
| --- | --- |
| `native/macos/DeskFuseCore/Workflow/WorkflowRemoteMessage.swift` | 新增：有线方言、严格编解码和上限 |
| `native/macos/DeskFuseCore/Transport/ControlMessage.swift` | capability `.workflowRemote`，Control tag 13 |
| `native/macos/DeskFuseCore/Transport/ControlSession.swift` | 最小接线：绑定校验、收发入口、`ControlEffects.workflowRemote` |
| `native/macos/DeskFuseCore/Transport/NativeControlPeer.swift` | `onWorkflowRemote` / `sendWorkflowRemote` |
| `native/macos/DeskFuseCore/Transport/NativeMainNode.swift` | 主节点回调、发送、检查信任期排队 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowRemoteReceiver.swift` | 接收端：授权镜像、准入、去重、取消、结果回包 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowRemoteSender.swift` | 发送端：单请求在途、超时、不重试 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowRemoteConnection.swift` | 按连接持有两端，绑定校验、活动流、授权公告 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowRemoteAuthorization.swift` | 只在本机创建/撤销授权 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowRemoteResultLedger.swift` | 有界结果台账（300 秒、32 条、8 MiB 文字预算） |
| `native/macos/DeskFuseApp/DevicesModel.swift` | capability、连接建立/断开、最小动作与状态 |
| `native/macos/DeskFuseApp/DevicesView.swift` | “远端工作流”最小入口 |
| `native/macos/DeskFuseApp/WorkflowsAutomationModel.swift` | 仅在已有发布闭包里写入结果台账（一行） |

`HistoryModel.swift` 没有改动：结果台账是独立对象，历史策略部分未触碰。

## 有线方言

`WorkflowRemoteMessage` 与定义同步消息域分离：即使两端同步工作流目录，也不等于允许执行。

```text
magic = "DF2WFR01"
1 available  [count:u8] { id:u8len+utf8, name:u16len+utf8 }
2 request    [requestID:16B] [ruleID:u8len+utf8] [sentAt:u64]
3 cancel     [requestID:16B]
4 response   [variant:u8]
  1 accepted [requestID:16B] [runID:16B]
  2 rejected [requestID:16B] [code:u8] [detail:u16len+utf8]
  3 result   [requestID:16B] [runID:16B] [outcome] [text] [bytes:u64]
             [digest] [truncated:u8] [result.txt 名称] [files] [input 类型/字节数]
  4 cancelled [requestID:16B] [runID:16B] [actionIndex:u8|0xFF]
```

上限：

- body ≤ 128 KiB；Control 仍受协商后的 `receiveMaximum` 约束。
- 内联结果文字 ≤ 64 KiB。更大的结果只回 `textByteCount + textDigest`，不裁成半截 UTF-8。
- 结果文件描述 ≤ 64 条，只含名称、字节数、类型和“本机仍有”标志。
- 解码逐字段检查长度、UUID、枚举和结束位置；未知 tag、超长或未消费完的 body 一律拒绝。行内文字允许包含任意 UTF-8（包括 NUL），标识符和名称不允许控制字符。

## 授权模型

- 默认关闭：连接建立后 `receivingEnabled = false`，没有授权记录，`available = []`。
- 打开开关时，本机把“当前已启用且触发方式为 `.remote` 的全部规则”一次性授予这一条 `peer/session/generation`。没有可用规则时拒绝打开并提示先创建规则。
- 同一 peer/session 的新代次授权替换旧代次；旧连接上的请求不会在新连接上获准。
- 断开、环境挂起、App 退出都会先关闭业务对象再关闭传输，并显式撤销该 peer/session 的授权。
- 远端请求不能创建、启用或修改规则，也不能传入授权。

## 请求生命周期

1. 发送端只允许一个在途请求，生成 `requestID` 并发 `.request`。
2. 接收端先查去重表；已经结束的请求原样重发最后一次响应，**不会重新运行**。
3. 通过本机授权镜像后，接收端在 3 秒内完成准入：
   - 成功：立即回 `.accepted(requestID, runID)`。
   - 任何拒绝都回 `.rejected(requestID, code, detail)`，并保留响应 10 分钟（最多 256 条）。
4. 3 秒内没有完成准入时，接收端回 `.rejected(.admissionTimeout, ...)` 但**不取消**尚未返回的准入任务；如果之后真的入队，会继续跟踪并发送迟到的结果。发送端把这种情况标记为“结果未知”，在 120 秒窗口内仍接受这一次请求的迟到结果，且永不自动重试。
5. 接收端通过控制器活动流得到终态：完成/失败回 `.result`，取消回 `.cancelled`。
6. 发送端 120 秒没有终态就放弃该请求；之后的结果按未知请求丢弃，不会重跑。

接收端也有 120 秒的结果等待上限：超时只停止跟踪（释放一个在途名额），不伪造 `failed`；本机执行是否继续由工作流会话自己决定。

## 取消与手动槽保护

- `.cancel(requestID)` 只针对这个请求：调用控制器 `cancel(runID:)`，在首个 await 前原子匹配当前 run 并关闭 gate；取消排空期间调度器不会启动下一条规则。
- 本机手动工作流正在运行时直接回 `.manualRunActive`，不调用任何取消。
- 请求还在排队、或已经完成时回 `.unavailable`，因为控制器没有按 run 精确移除排队项的 API；这里选择明确失败，而不是取消别人的运行。
- `cancelActive()` 继续服务本机手动取消；远端使用 run 级入口，不依赖快照后再取消的两步检查。取消 hook 仍复用 automation owner，调度器屏障保证旧 hook 排空前没有下一条自动任务进入该 owner。

## 结果与文件

- 结果文字来自 `WorkflowsAutomationModel` 里已有发布闭包的同一次 `WorkflowExecutionResult`，写入 300 秒、32 条、8 MiB 总文字预算的台账；台账不改变发布行为，也不触发第二次发布。同一 run 的多个动作按发布顺序覆盖，回包描述的是最后一次已发布结果（失败时可能是上一个成功动作的输出）。
- ≤ 64 KiB 的文字随回包内联。
- 更长的完整文字（≤ 4 MiB）在接收端用现有 `NativeWorkflowResultMaterializer.stageText` 物化为 `result.txt`，回包只带文件名；超过 4 MiB 的部分不驻留、不物化，回包明确标记 `truncated` 并给摘要。台账另有 8 MiB 总文字预算，超出时按最旧优先淘汰。
- 文件结果只回名称、字节数和“本机仍有”标志。**不会自动上传**；`DevicesView` 只在本机确实有落盘结果时提供“把本机结果文件发给对端”，点击后调用已有 `TransferConnection.share`。
- 失败路径（规则不存在、未授权、手动运行占用、没有输入、准入超时、结果超时）都有明确 code/detail，不用“已完成”掩盖。

## UI 入口

`DevicesView` 的连接区域新增最小“远端工作流”分组：

- “允许这台设备触发本机工作流”：显式授权/撤销，显示授权条数和“断开后自动撤销”。
- 对端规则选择 + “触发”/“取消”：规则来自对端 `.available`。
- 结果文字、字节数、摘要、文件数量；文件不会自动出现。
- 一行状态/错误；没有独立的新窗口。

本机必须有已启用的自动规则会话，否则请求会收到 `.notEnabled`。

如果工作流会话在连接期间被重建（当前只有首次打开失败后重试这一条路径），远端绑定仍持有旧会话的活动流；此时应断开并重新连接，让授权、绑定和活动流一起重建。

## 安全边界

- 只使用已经通过 TLS pin + Control binding 的主会话；消息再次校验 binding，所有 `await` 之后都重新检查连接、binding 和生命周期代次。
- 请求不能指定 Shortcut、native ID、步骤或路径，只能指定本机已授权规则。
- 授权不随定义同步、规则导出或对端请求传播；`.available` 只含规则标识和显示名。
- 远端触发不改变剪贴板输入来源：输入始终是接收端当时的本机剪贴板（与一期文档一致），发送端不能注入内容。
- 动作的输出方式仍按本机规则保存的 `outputMode` 执行（可能复制、粘贴或只返回结果），远端请求不能覆盖它。
- 重复请求、超时、取消都按“不重跑”处理。

## 编译与静态检查

工作树里同时有其他 Agent 未完成的改动（`InputLayout/`、`Migration/`、`Package.swift` 等），当前工作树整体不能编译。因此本批用 `git archive HEAD` 的干净快照叠加本批文件后编译：

```sh
SNAPSHOT=$(mktemp -d /tmp/deskfuse-remote-XXXXXX)
git archive HEAD native/macos | tar -x -C "$SNAPSHOT"
mkdir -p "$SNAPSHOT/native/third-party/opus"
cp -R native/third-party/opus/opus-1.5.2 "$SNAPSHOT/native/third-party/opus/"
# 叠加本批新增与修改的 Swift 文件后：
swift build --package-path "$SNAPSHOT/native/macos" --scratch-path /tmp/deskfuse-remote-scratch
```

结果：`Build complete!`，`DeskFuseCore`、`DeskFuseAppSupport`、`DeskFuseApp` 三个产品目标一起编译并链接，本批文件没有 warning/error。

未验证：真实两机 Control 会话、capability 协商、3 秒准入时序、取消竞争、结果大小边界、`result.txt` 落盘、文件传输和 UI 交互。按约定由用户在实机验收。
