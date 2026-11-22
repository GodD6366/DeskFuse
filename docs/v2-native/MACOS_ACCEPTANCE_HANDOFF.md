# macOS 一期验收交接

本轮交付代码和本地提交，不推送、不打 tag、不发布、不替换 `/Applications`，不迁移真实数据。用户负责实际 App、双机、权限、输入、音频、硬件和故障验收。下面命令是交接入口，除单独标明的静态构建以外，本轮没有运行这些业务命令。

## 构建和数据隔离

```sh
python3 interop/build-native-dev-app.py
```

开发 App 输出到 `artifacts/v2-native/DeskFuse Native Dev.app`；脚本构建 release 产品并包含 OCR、剪贴板和 HID 恢复 helpers，对开发工件作 ad-hoc 签名。数据位于 `~/Library/Application Support/DeskFuse-v2-Development`，身份使用 v2 专用 Keychain tag。脚本不会安装到 `/Applications` 或启动 App；本轮最终实际打包路径见文末。

旧版保留。开启 v2 输入时会取得 v1 同一个实例锁，旧版运行会明确拒绝，避免两个输入栈争用。HID 恢复尚未退出时仍保留输入排他锁和重连屏障。

## 可操作入口

| 功能 | 原生入口 | 首轮人工验收重点 |
|---|---|---|
| 发现/配对 | 菜单“设备与配对…”；接收端允许/拒绝 | 两 Mac 配对、重连、撤销、TCP/QUIC、网卡与休眠恢复 |
| 输入 | 设备页本机接收/开始控制/自动跨屏 | 权限撤回、Secure Input、紧急返回、JIS/ISO、双击、按压中断线 |
| 屏幕布局 | 设备页“排列显示器…” | 非等高部分边段、多屏缩放、返回落点、热插拔后重新连接 |
| 剪贴板/历史 | 历史窗口、状态菜单“历史浮窗…”、设置快捷键 | 搜索/标题/列表、RTF/HTML/图片、Quick Look/拖出、慢 provider 硬超时 |
| 自动历史策略 | 设置保留天数/排除来源 | 默认不按天删除，收藏/列表/当前引用保护、空间不足错误 |
| 文件/文件夹 | 设备页文件传输 | 双文件独立 Data 流、继续下载、取消、最终内容、输入负载共存 |
| 工作流 | 菜单“工作流…”；自动规则 | 系统快捷指令本机绑定、图片输出、复制/粘贴、热键冲突、防回环 |
| 远端规则 | 设备页“远端工作流” | 显式本机会话授权、准入超时、重复/取消、结果与显式发文件 |
| Logitech | 设备页 Logitech 鼠标及鼠标配置 | 控件只读、profile 版本 Ack、开发 helper 显式 prepare/arm/stop/recover |
| 音频 | 设备页音频；独立系统组件工具 | 麦克风同意、收发独立同意、静音、断连撤权、真实虚拟设备 |

## 音频验收的构建身份边界

`interop/build-native-dev-app.py` 使用 `cc.godd.deskfuse.v2.development` 和 ad-hoc 签名。生产 broker 安装工具要求真实 TeamIdentifier 与 `com.deskfuse.app`；不能把普通开发包直接当作已经匹配生产 broker 的音频验收包。独立音频验收包可用以下构建入口，仍输出到 artifacts，不安装或发布：

```sh
python3 interop/build-native-dev-app.py \
  --output "artifacts/v2-native/DeskFuse Audio Acceptance.app" \
  --bundle-id com.deskfuse.app \
  --sign-identity "Developer ID Application: YOUR NAME (YOURTEAMID)" \
  --arch universal
```

该选项仍使用隔离开发数据目录；只有工件签名、App identifier 与 broker canonical requirement 匹配后，才具备进入真实音频验收的前提。脚本会拒绝生产 identifier + ad-hoc 签名组合。没有代替用户选择 Developer ID 证书或触碰生产安装；本轮实际签名仅为独立开发工件的 ad-hoc 签名。broker 默认 requirement 为空会拒绝服务；不放宽此门禁、不伪造签名证据。

音频系统组件的只读检查、签名后 metadata、显式安装和 recover 见 [AUDIO_INSTALL_LIFECYCLE.md](AUDIO_INSTALL_LIFECYCLE.md)。安装要同时处理 broker/plist/HAL 三件套，不能单独安装 broker；旧 v1 driver 不在目标集合。

## 离线迁移

```sh
swift build --package-path native/macos --product deskfuse-migration
native/macos/.build/debug/deskfuse-migration plan --config /absolute/config.json --out /absolute/plan
native/macos/.build/debug/deskfuse-migration status --plan /absolute/plan
```

实际二进制路径以 `swift build --package-path native/macos --show-bin-path` 为准。run/resume/rollback 需要审核显式目录，并同时传 `--apply --v1-stopped` 才写隔离目标。完整配置、报告和恢复说明见 [MIGRATION_CLI.md](MIGRATION_CLI.md)。历史/Blob 流式处理；配置/工作流默认输出审核文件；审核后使用 `activate-review` 导入真实 v2 stores，`rollback-review` 依据激活 journal 回退，冲突需要显式策略。实际目录为 `Settings/preferences.json`、`Workflows/Catalog/workflows.json`、`Workflows/Automation/automation.json`、`Peers/MouseProfiles/profiles.json`。旧信任不变成新 pin，需重新配对。

## 尚未等价当前正式版的边界

- 当前 App 最多维护 8 个可信 peer，会话按设备隔离；单输入控制者仲裁与跨 peer 释放屏障已实现，真实多机切换仍需验收。
- HID++ 生产 Divert gate 默认关闭；开发验收必须显式执行，不以编译结果生成 recovery evidence。
- AppIntents 的本机实体/执行入口及 metadata 构建已交付；Shortcuts/Spotlight/Siri 的真实系统注册和可发现性尚未运行验收。
- 自动首次启动迁移、生产 App 替换、TCC/登录项继承、签名/公证和正式更新发行本轮未执行；离线转换保留用户审核激活。
- v2 Mac 与 v1 Windows 协议不兼容。最小跨栈端和 Windows 完整版不能算作已实机互通。
- 没有新的吞吐、音频延迟/音质、内存、CPU、最低 macOS、断电和硬件恢复测量，不用“编译通过”替代这些结论。

## 本轮实际静态证据

arm64 全包 debug 构建、x86_64 全包 debug 交叉构建已通过；`file` 确认对应架构，`vtool -show-build` 确认两个 App 的 Mach-O `minos 15.0`。Intel 构建有 SDK/toolchain 架构弃用提示，Debug Opus 有上游未优化提示。arm64 全包 release 构建也已通过（105.29 秒）；这里只是构建，没有运行其中的 App/PoC/helper。`git diff --check`、Python 编译检查和相关 shell `bash -n` 通过。


最终本机验收包构建命令：

```sh
python3 interop/build-native-dev-app.py --output "artifacts/v2-native/DeskFuse Native Acceptance.app"
```

此包仍是开发 identifier、独立数据目录与 ad-hoc 签名，不是公开版本，也不自动获得生产音频 broker 授权。最终命令已成功；实际包位于 `artifacts/v2-native/DeskFuse Native Acceptance.app`，未启动。SDK metadata 已包含两个工作流 actions、对应 entities 和两条 AppShortcut；三个 helper 已随包构建并签名，`plutil -lint` 和 `codesign --verify --deep --strict` 均通过。

最后一次自动剪贴板多 peer 分发修复后，以下编译均成功（`--build-tests` 只编译测试目标，没有运行测试）：

```sh
swift build --package-path native/macos --scratch-path /tmp/deskfuse-final-integration-build --build-tests
swift build --package-path native/macos --scratch-path /tmp/deskfuse-final-intel-build --arch x86_64 --build-tests
```

最终日志保留在 `artifacts/v2-native/acceptance-evidence/`，分别为 `arm64-build-tests.log`、`x86_64-build-tests.log`、`app-package.log`。临时 scratch 目录在完成后删除；需要复现时命令会重新创建。代码提交为 `88db937`（多 peer）、`f049430`（迁移激活）、`d279723`（AppIntents/构建）、`6d94d04`（历史磁盘预算收尾）。


## 后续功能补齐

验收包继续更新到后续本地提交：`cc9a1df`、`d1c0481`、`246b921`、`c935bd4`、`45c1a74`。新增入口：设备页“使用上次连接”与“启动时恢复这台设备的连接”、设置“权限与输入状态”、历史行右键/详情菜单“删除记录…”。启动恢复默认关闭，连接恢复后仍需逐项启用业务。

离线迁移 settings 可使用 `{ "database": "state.sqlite3" }`，无需手工 sqlite3 导出。数据库必须停止并完成 checkpoint；不能同时指定 export。与 history 使用相同数据库时只备份一次；计划仍输出审核文档，不会自动执行迁入规则。

本批源码的 arm64、Intel 全包及测试目标编译均通过。更新开发包已成功构建，真实 AppIntents metadata 提取、plist lint 和 ad-hoc 签名校验通过；日志为 `artifacts/v2-native/acceptance-evidence/continuation-*.log`。未运行测试、App、helper、权限或业务。
