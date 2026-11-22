# v2 虚拟麦克风安装生命周期

本文定义 `scripts/v2-audio.py` 的本地安装、升级、卸载和回退边界。它替代旧的单 broker 安装草案；`VIRTUAL_MICROPHONE_IMPLEMENTATION.md` 第 8.4 节只保留历史背景。

## 1. 固定路径与身份

| 组件 | 源 | 固定目标 |
|---|---|---|
| broker | `target/v2-audio-broker/DeskFuseAudioBroker` | `/Library/PrivilegedHelperTools/com.deskfuse.v2.audio.broker` |
| LaunchDaemon plist | `native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist` | `/Library/LaunchDaemons/com.deskfuse.v2.audio.broker.plist` |
| HAL 驱动 | `target/v2-audio-driver/DeskFuseV2AudioDriver.driver` | `/Library/Audio/Plug-Ins/HAL/DeskFuseV2AudioDriver.driver` |
| 状态回执 | 工具生成 | `/Library/Application Support/DeskFuseV2Audio/state.json` |
| 备份 | 工具生成 | `/Library/Application Support/DeskFuseV2Audio/backups/` |
| staging | 工具生成 | `/Library/Application Support/DeskFuseV2Audio/staging/` |
| 日志 | 工具生成 | `/Library/Logs/DeskFuseV2Audio/install.log` |

目标路径是常量，不能由 CLI 参数覆盖。plist 的 `Label`、`ProgramArguments`、`MachServices` 和驱动 `Info.plist` 的 bundle ID、可执行文件名、CFPlugIn UUID 都按源码契约精确校验。

v1 身份 `com.deskfuse.microphone.driver` / `com.deskfuse.microphone.input` 不在目标集合内。工具不会读取、覆盖、迁移或删除 v1 driver。

## 2. 命令

```bash
# 默认就是只读 plan
scripts/v2-audio.py
scripts/v2-audio.py plan --json
scripts/v2-audio.py status

# 只写文件，不启动服务
sudo scripts/v2-audio.py install --confirm

# 写文件并显式执行 launchctl/coreaudiod
sudo scripts/v2-audio.py install --confirm --apply

sudo scripts/v2-audio.py uninstall --confirm
sudo scripts/v2-audio.py uninstall --confirm --apply
sudo scripts/v2-audio.py rollback --confirm
sudo scripts/v2-audio.py rollback --confirm --apply

# 中断事务的显式恢复；不带 --apply 只处理文件事务，不重新激活服务
sudo scripts/v2-audio.py recover --confirm
sudo scripts/v2-audio.py recover --confirm --apply
```

`--confirm` 和 root 是写操作的前置条件。工具不会调用 `sudo`，也不会把 `--confirm` 当成 `--apply`。

旧入口 `scripts/install-v2-audio-broker.sh` 保留为兼容 wrapper：无参数时执行只读 `plan`；`--confirm-install` 映射为 `--confirm`，实际执行同一个 broker + plist + driver 事务，不再存在“只装 broker”的路径。wrapper 不会把 `--confirm-install` 隐式升级为 `--apply`。

## 3. 只读边界

`plan` 和 `status` 不写系统、不加载驱动、不启动 broker、不调用 `launchctl`、不重启 `coreaudiod`。

- `plan` 校验源类型、Mach-O 架构、bundle/plist 结构、代码签名、App/coreaudiod requirement 和现有目标 ownership。
- `status` 只读 receipt、journal、目标文件摘要和权限；不重新执行签名验证，只汇报 receipt 中记录的签名和 activation 结果。存在 journal 时 `status` 报告 `interrupted` 和 `recover_available: true`。
- `plan` 可以以普通用户运行；`status` 读取 0755 状态目录和 0644 receipt，也不要求 root。

## 4. 安装前校验

写系统前必须全部通过：

1. broker 是普通文件、owner-executable、无 symlink、无 hardlink、无 setuid/setgid、非 group/world-writable。
2. driver 是目录 bundle，内部无 symlink；`Contents/Info.plist`、`Contents/MacOS/DeskFuseV2AudioDriver` 存在且类型正确。
3. broker 的每个 Mach-O slice 是 `MH_EXECUTE`，驱动是 `MH_BUNDLE`；架构必须包含当前主机架构，未知架构拒绝。主机架构取 Rosetta 翻译前的原生架构（`sysctl.proc_translated`），避免 x86_64 进程在 Apple Silicon 上误判。
4. broker 是 PIE；bundle ID、可执行文件名、`CFPlugInFactories`、`CFPlugInTypes`、`sandboxSafe`、最低系统版本和 MachServices 精确匹配。
5. LaunchDaemon plist 只允许固定 key，`Label`、program path、两个 Mach service、`Umask 077` 等值精确匹配；任何额外 key（例如环境变量注入）都拒绝。
6. `codesign --verify --strict` 通过，签名是 `Developer ID Application`，TeamIdentifier 与 App requirement 一致；driver 的签名 identifier 必须是 `com.deskfuse.v2.audio.driver`。签名校验只针对本地结构，不是公证或 Gatekeeper 结论。
7. App peer requirement 必须非空，并且是固定 signing team + `com.deskfuse.app` 的 canonical 形式；coreaudiod requirement 必须与固定 canonical 字符串逐字节一致（`identifier "com.apple.audio.coreaudiod" and anchor apple`），不接受宽松等价写法。
8. requirement 字符串必须在 broker 的**每个** Mach-O slice 中出现；只出现在一个 slice 的 universal 二进制拒绝。build metadata 绑定 `broker_sha256` 与 `broker_archs`，metadata 与实际签名后二进制不一致时拒绝。签名后再运行 `record-build --binary <signed-broker>` 刷新 metadata。
9. 目标路径的每个已存在祖先都不能是 symlink，且必须是 `root:wheel`、不可 group/world-writable；状态目录、备份、staging、日志和目标父目录必须在同一 volume。目标已存在但没有本工具 receipt 时拒绝覆盖。
10. 已安装目标的内容摘要必须等于 receipt。缺失组件可以 repair；摘要不一致的组件拒绝覆盖。
11. 主机 macOS 版本必须至少 15.0；driver 的 `LSMinimumSystemVersion` 按三段版本补零比较（`15`、`15.0`、`15.0.0` 等价）。

### requirement 为空为什么必须失败

`DeskFuseAudioBroker.c` 的 `DFAB_APP_PEER_REQUIREMENT` 默认是空字符串。`create_listener` 在 requirement 为空时直接返回 `NULL`，broker 随后退出，不会提供 Mach service。仅写 `anchor apple generic` 又会允许任意 Developer ID 团队签出同一 identifier 的二进制，因此生产构建必须固定 signing team 和 App identifier。

工具把空 requirement 记为 `APP_REQUIREMENT_EMPTY` blocker，`install` 在写任何文件前退出。不会为了安装成功而放宽 broker 的 peer requirement，也不会把“文件已复制但 broker 实际拒绝服务”报告为可用安装。

构建脚本现在会在 broker 输出旁生成 `DeskFuseAudioBroker.build.json`，记录 `app_requirement`、`core_requirement`、架构、`broker_sha256` 和实际 Mach-O slice 架构。构建先在同卷临时 staging 中完成编译和 metadata 生成，成功后才原子替换输出，编译失败不会提前删除旧产物。没有该文件时可以显式传 `--app-requirement`，但字符串仍必须非空、canonical，并实际嵌入每个 slice。

## 5. 事务、staging、备份和日志

写操作按 broker、plist、driver 的顺序处理，但只有在三件套都安装并校验后才写 installed receipt。

1. 在状态目录下创建本次 transaction 的 staging；install、uninstall、rollback 都会先建立 `staging/<txn>`，目标父目录和状态目录必须位于同一 volume。目录 fsync 失败会直接上抛，不再静默忽略。
2. 把安装源复制到 staging，重新计算摘要，确认与预检结果一致。安装源策略仍拒绝 symlink、hardlink、setuid 和 group/world-writable。
3. 如果已有本工具拥有的组件，先复制到 `backups/<timestamp>-<reason>-<id>/`，并对备份逐一校验摘要。备份复制使用独立的宽松策略：允许目标当前 mode 与安装源不同（因此 plan 标记为 `repair` 的宽松 mode 目标可以备份、修复和卸载），但仍拒绝 symlink、hardlink、设备/管道等特殊对象和超限对象，备份副本统一归一化为安全 mode。
4. 写 `journal.json`。journal 记录 transaction、action、期望的最终状态（installed/uninstalled）、逐组件的 before/after 摘要与 kind、逐组件 phase（pending/applied/removed/restored）、previous receipt 和备份路径。后续每次组件推进都会原子更新 journal。
5. 替换或删除前做最终身份核对：目标当前摘要必须等于 before 摘要（或对 repair 的缺失组件确认仍不存在）；否则拒绝，绝不覆盖第三方改动。文件使用同卷 `os.replace`；目录 bundle 先把旧对象 rename 到 staging 隔离路径，重新计算隔离对象摘要确认身份后，再装入新目录，并校验新摘要。删除同样先 rename 到隔离路径并校验，再删除。
6. 每个目标重新 chown 为 `root:wheel`、设置安全权限，并重新计算摘要。
7. 写 installed/uninstalled receipt，记录当前三件套摘要、requirements、签名元数据、`last_txn`、backups 和 history，然后清理 journal。清理 journal 失败时不报告成功：命令返回非零并说明文件与 receipt 已提交，需用 `recover --confirm` 认领；staging 和未引用的旧备份在提交后按上限清理。
8. 任一步失败时，按反向顺序恢复已备份组件。恢复同样先核对目标身份：已经回到 before 摘要的组件跳过；仍是本次 after 摘要的组件才替换或删除；其他摘要视为第三方改动，保留现场并报告。本次新建但没有旧备份的组件，只有在其摘要仍等于本次 after 摘要时才删除。进程收到 Ctrl-C 或其他 `BaseException` 时也会执行同样的恢复；恢复失败保留 journal、receipt 和日志并返回非零。

staging 和备份都在 root-owned 状态目录下；driver 目录不会跨 volume 移动。日志记录 transaction、action、逐个组件结果、activation 结果和失败恢复结果。

## 6. 升级与 no-op

- 当前 receipt 有效、三个目标都 owned，且源摘要与 receipt 全部相同：`already-installed`。不带 `--apply` 时不写文件。
- 当前 receipt 有效、目标 owned，但源摘要不同：`upgrade`。旧版本先备份，再替换三件套。
- 目标摘要相同但权限 mode 与 receipt 不同：按 `repair` 重写并恢复 `root:wheel` 和组件权限。
- receipt 存在但有 owned 组件缺失：`repair`。已有组件先备份，缺失组件直接新建；失败时删除本次新建且摘要仍匹配的组件。
- 目标摘要被用户或其他更新改过：`refuse`。工具不会把用户替换的文件当成可覆盖的旧版本。

`status` 会显示 `installed`、`partial`、`modified`、`unexpected`、`interrupted`、`unowned`、`absent` 或 `invalid`，并给出每个组件的当前摘要、receipt 摘要、mode、uid 和 gid。

## 7. 卸载

卸载只处理本工具 receipt 中的固定路径：

- 没有 receipt：拒绝，不删除任何文件。
- receipt 路径不是固定三件套：receipt 视为 invalid，拒绝。
- 目标是 symlink、类型不对、摘要不等于 receipt 或 owner 不是 `root:wheel`：拒绝整个卸载。
- 目标缺失：允许，视为已不存在。
- 只删除 `owned` 组件；不会删除 `/Library/Audio/Plug-Ins/HAL` 目录本身、v1 driver、状态目录、备份或日志。
- 卸载事务会先创建 `staging/<txn>` 和 `pre-uninstall` 备份；任一目标删除失败时，`_restore_transaction` 能真正把已删除组件恢复到 staging 后再换回，不会因为 staging 父目录不存在而整段恢复失败。
- `--apply` 的 `launchctl bootout` 结果按真实退出码判断：只有“服务未加载/不存在”视为可继续，其他失败会中止卸载并清除 journal；清理 journal 也失败时保留现场并报错。

卸载前会再备份一次当前 owned 组件。成功后在 receipt 写 `state=uninstalled`，保留 backups 和 history，便于审计。`/var/run/deskfuse-v2-audio` 属于 broker 运行时目录，不由卸载器递归删除；没有 `--apply` 时也不会停止已经运行的 broker/coreaudiod。

## 8. 回退

`rollback` 只回退到 receipt 中最近一份包含全部三件套的完整备份：

1. receipt 必须是 `installed`，且至少有一个包含全部三件套的 backup。
2. 当前三个目标必须全部 `owned`，且摘要等于 receipt；任一目标被其他更新覆盖或删除时拒绝。mode 变化本身不改变摘要，按 `owned` 继续并在替换后恢复安全 mode。
3. 从 backup 复制到新的 staging，重新校验摘要。
4. 先把当前版本复制到 `pre-rollback` 备份，再替换三件套；替换前逐个核对当前摘要仍等于 receipt。失败时用 `pre-rollback` 恢复，恢复逻辑同样不覆盖第三方改动。
5. 成功后移除最近一份 backup，保留更早的备份和 history；再次回退会继续向更早版本走。未被 receipt 引用的旧 backup 目录和本次 staging 会按有界清理规则删除，避免无限累积。

回退不会“猜测”旧版本，也不会从当前文件反推备份。备份不可读、摘要不匹配或目标已被覆盖时，回退直接拒绝。

## 9. 显式 apply

只有同时给出 `--confirm --apply` 才执行系统激活：

- 安装/升级/回退：`launchctl bootout system/com.deskfuse.v2.audio.broker`（仅“服务未加载/不存在”允许继续，其他真实失败立即中止 activation），然后 `bootstrap system <固定 plist>`、`enable`、`kickstart -k`，最后 `killall coreaudiod`。
- 卸载：先 bootout，再删除文件，最后 `killall coreaudiod`。

文件提交和 activation 是两个阶段。activation 失败不会回滚已经提交的文件；receipt 会记录 `activation.ok=false` 和每一步的 return code/stderr。`plan`/`status` 永远不会执行这些命令。

## 10. 签名、公证和 requirement 缺口

`codesign --verify --strict` 只证明本机上的签名结构可验证，不证明以下事项：

- 安装包已公证、已 stapling 或被 Gatekeeper 接受；
- requirement 字符串与真实 App/coreaudiod 的签名在运行时匹配；
- coreaudiod 在 sandbox/entitlement 下能连接两个 Mach service；
- HAL 插件能被 coreaudiod 实际加载并出现在音频设备列表；
- broker 的 fd passing、`_coreaudiod` 权限、共享内存封印和心跳静音在真实系统中有效；
- 多用户、Fast User Switching、锁屏和登录窗口场景有效。

因此 `install --confirm` 成功只表示“三件套已按固定路径安装并通过本地静态校验”，不等于发布验证或实机音频验收。没有 `--apply` 时也不会改变运行中的服务状态。

## 11. 恢复边界

- 进程内失败：按备份恢复；无法恢复时保留 journal、receipt 和日志，并返回非零。
- 进程崩溃、断电或 Ctrl-C：journal 可能停留在 `applying`/`restoring`。`status` 报告 `interrupted`，`plan` 和所有写操作会拒绝继续，直到显式运行 `sudo scripts/v2-audio.py recover --confirm`。
- `recover --confirm` 是真实的恢复入口，不会让合法 journal 永久锁死：
  - 如果 receipt 的 `last_txn` 等于 journal 的 `txn`，且 receipt 状态和三件套摘要全部匹配 journal 记录的 after/期望状态，说明事务已提交，只清理 journal（并按需 `--apply` 重新激活）；
  - 否则按 journal 的逐组件 before/after 摘要回滚：已回到 before 的组件跳过，仍为 after 的组件替换或删除，其他摘要视为第三方改动并拒绝覆盖；
  - 回滚成功后恢复 previous receipt、清理 journal 和本次 staging；`--apply` 会重新执行 activation。
- journal 本身损坏、schema 不支持、缺少必要 before/after 字段，或需要恢复旧组件却没有可用备份时，`recover` 明确拒绝并保留 journal 和所有目标，交由人工检查；这是无法自动恢复时的预期行为。
- 卸载在显式 apply 中已经 bootout、随后文件事务失败时，文件会按备份恢复，但本工具不会自动重新 bootstrap 服务；需要重新执行 `install --confirm --apply` 或人工恢复 launchd 状态。
- 磁盘满、chown/chmod 失败、文件在事务中被第三方改写：可能只能部分恢复；工具不会声称已恢复。
- 目标被其他安装器覆盖后：`install` 和 `rollback` 都拒绝覆盖；需要人工确认后另行处理。
- 本工具不删除无法确认所有权的文件；journal 清理失败时命令返回非零，不会把“文件已提交但 journal 仍在”报告为成功。

## 12. 退出码

- `0`：plan 无 blocker；status 为 `absent`/`uninstalled`/`installed`；写操作和 activation 成功；recover 完成认领或回滚。
- `2`：前置条件、校验、ownership、recover 或 activation 失败；不会把拒绝或未完成的 journal 清理伪装成成功。
- `130`：进程内收到 Ctrl-C；如果自动恢复成功，journal 已清理；恢复失败则保留现场并已在 stderr 说明。


## 集成收尾补充

父级静态复核补齐了普通文件与 bundle 一致的隔离替换路径：所有目标先排他 rename 到 staging 后核对 inode/device/owner 与内容摘要，再用 macOS `RENAME_EXCL` 装入新组件；恢复移动也不覆盖后来出现的目标。新增目标同样排他发布。无法放回时保留隔离文件与 journal，拒绝继续覆盖。

每个 Mach-O slice 解析 `LC_BUILD_VERSION` / `LC_VERSION_MIN_MACOSX`，校验 load-command 边界、fat/thin CPU 一致性和实际 deployment target 与主机系统兼容；不能只依赖 Info.plist。journal/receipt 与组件复制在文件同步后追加 `F_FULLFSYNC`，目录 fsync 错误向上传播。这些均只通过语法/静态检查，未运行文件事务、断电注入或系统安装。

## App 管理入口

应用菜单“虚拟麦克风组件…”复用本工具的 status/plan/install/uninstall/rollback/recover，系统写操作经确认、停止本机 runtime、macOS 管理员授权后执行。普通开发 App 不匹配生产 broker requirement 时不提供安装。当前随包脚本需要 `/usr/bin/python3`；真实安装/加载验收未运行。见 [AUDIO_COMPONENTS_APP.md](AUDIO_COMPONENTS_APP.md)。
