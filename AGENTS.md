# DeskFuse Agent 协作与工程契约

DeskFuse `main` 是跨平台原生桌面协作应用：macOS 14+ 客户端（Swift 6 + SwiftUI/AppKit + 静态 `libopus`，无 Rust/WebView 依赖）与 Windows 客户端（`native/windows/`，C++23 协议/引擎核心 + WinUI 3 C# 界面）；v1 源码归档在 `v1-mygo` 分支。

## Context Pointers（按任务分支按需查阅）

| 任务涉及 | 必读文档 |
| :--- | :--- |
| UI 布局、视觉、交互、液态玻璃、Design Tokens | [DESIGN.md](DESIGN.md)（单一界面真相源） |
| 协议帧、输入状态机、租约、QUIC/TCP 通道 | [docs/v2-native/PROTOCOL_SPEC.md](docs/v2-native/PROTOCOL_SPEC.md)、[docs/v2-native/GLOSSARY.md](docs/v2-native/GLOSSARY.md) |
| 架构决策（进程/内存/传输/HID++/剪贴板/迁移/Windows 远程桌面） | [docs/v2-native/README.md](docs/v2-native/README.md) 及对应 `ADR-001`~`ADR-008` |
| 本地构建、开发热循环、模块边界、UI 预览 | [docs/v2-native/MACOS_DEV_GUIDE.md](docs/v2-native/MACOS_DEV_GUIDE.md) |
| Windows 原生构建、WinUI 3 打包、部署与实机验收 | [native/windows/AGENTS.md](native/windows/AGENTS.md) |
| 发版、双架构打包、签名公证、Homebrew Cask | [docs/RELEASING.md](docs/RELEASING.md)、[docs/NOTARIZE.md](docs/NOTARIZE.md) |
| 历史踩坑与活跃教训（规划前先读） | `team/lessons.md`（本地团队记忆，自动注入会话） |

## 模块边界地图

- `DeskFuseCore/`：协议、身份、配对、TCP/QUIC 传输、输入、存储、HID++、音频、工作流、远程控制与迁移；不依赖 SwiftUI 或窗口。
- `DeskFuseAppSupport/`：历史会话、剪贴板/大对象编排、音频会话、Finder 粘贴、更新器、远程画面编解码与 AI 集成服务。
- `DeskFuseApp/`：SwiftUI/AppKit 菜单栏、主窗口、辅助窗口与 `DesignSystem/`（唯一令牌源 `DFTokens.swift`）。
- `native/windows/`：Windows 原生客户端，含跨平台可测的 C++23 协议/引擎/历史核心（`src/`、`tests/`）、C ABI 桥（`src/app/native_api.{h,cpp}`）与 WinUI 3 界面（`ui/`）。
- 独立进程：`DeskFuseCLI/`、`DeskFuseOCRWorker/`、`DeskFuseClipboardWorker/`、`DeskFuseHIDRecoveryHelper/`、`DeskFuseUpdateHelper/`、`DeskFuseRemoteAppDock/`、`DeskFuseMigrationTool/`、`AudioBroker/`、`AudioDriver/`、`CAudioRing/`。

## 沟通与交付标准

- 面向用户的叙述使用简体中文；代码、命令与技术标识保持英文。先给影响与结论，再给行动、待决策与证据。
- 关键结论标注具体 `file:line`；对应改动层级的检查命令全部通过并贴出真实尾部输出；未实际运行或未实机验证的项目显式标注「未验证」。
- 不把「CI 通过」表述为实机双设备验收通过；签名、公证、DMG 完整性、公开 Release、Homebrew Cask 和实机验收是独立结论。
- 发布、构建或部署问题必须给出：首个失败阶段、直接错误、根因、已验证范围与未验证范围。

## 核心工程与 UI 不变量

- **根因修复**：定位并彻底修复根因，排查同类隐患并补齐覆盖真实默认路径的回归测试；不以临时绕过、切配置、删除测试或放宽断言替代修复。
- **双端同步实现**：凡 Windows 客户端已支持的功能域（剪贴板历史/收藏与列表、跨设备同步、键鼠共享与跨屏、远程桌面、文件传输、设备网络与配对等），后续需求与修复必须同步实现 macOS 与 `native/windows/` 两端并保持线协议一致；涉及协议或 Windows 核心改动须在 macOS 上跑通 C++ 单测与跨端互通测试，未在 Windows 真机编译运行的 WinUI 3/Win32 改动显式标注「未验证」。
- **闭环即提交与工作树隔离**：每完成一个经对应层级验证通过的闭环任务，立即在 `main` 上只暂存本次任务文件并创建一条清晰的本地 `git commit`，保留与当前任务无关的工作树修改；仅在用户明确要求时执行 `git push`。
- **传输层与子通道隔离**：涉及传输层、Bulk 或默认连接模式（`automatic`/QUIC）的改动，测试必须同时覆盖 QUIC 与 TCP；可选子通道（Bulk、Audio、Data Stream、Remote View）异常必须隔离在子通道内，不得撕毁主连接。
- **剪贴板历史预览**：主窗口（空格/眼睛/格式菜单）与悬浮窗均由对应窗口直接持有预览条目（禁进程级 `QLPreviewPanel`）；普通内容居中大尺寸显示，图片按原比例撑满不裁切不留侧栏，保留实况文本划选复制。
- **UI 硬守卫**：严守 `DESIGN.md` 与 `scripts/check-ui-tokens.sh`；`.buttonStyle(.plain)` 等控件须在最终 `padding`/`frame` 后显式补 `.contentShape(...)`（图标热区 ≥ 22–28 pt）；`DeskFuseApp/Pages/*` 顶部不重复当前页大标题；严禁使用 `.help(` / `.accessibilityHint(`（macOS 命中测试崩溃）。

## 分级验证命令（默认不跑全量测试）

> 默认只跑改动对应范围的定向验证；全量测试（`./scripts/check.sh`）**仅在发布新版本或用户主动要求时执行**。

| 层级 | 适用范围 | 必须运行的命令 |
| :--- | :--- | :--- |
| **L0** | 纯 UI / 文案 / 布局（仅 `DeskFuseApp/Pages`、`DesignSystem`） | `git diff --check -- <files>` + `./scripts/check-ui-tokens.sh` + `swift build` |
| **L1（日常默认）** | 局部逻辑、跨模块功能、传输层改动及日常提交 | L0 + 覆盖改动路径的定向 `swift test --no-parallel --filter "<SuiteOrTest>"`（传输层须同时覆盖 QUIC 与 TCP） |
| **Windows / 跨端** | 改动涉及 `native/windows/` 或跨端协议 | `cmake -S native/windows -B native/windows/build/protocol -DCMAKE_BUILD_TYPE=Debug && cmake --build native/windows/build/protocol -j --target dfw-tests deskfuse-devhost && ctest --test-dir native/windows/build/protocol --output-on-failure` + `./native/windows/scripts/test-windows-protocol.sh` |
| **Full / Release** | 仅发布新版本或用户明确要求全量回归时 | `./scripts/check.sh`（含 UI token、仓库边界、脚本单测、LanWeb 测试与全量 `swift test --no-parallel`）；发版加 `python3 scripts/release.py validate` |

> `swift test` 的 loopback TCP/QUIC 套件独占真实 socket 与期限，始终携带 `--no-parallel`。

## 版本发布顺序（严格按序）

1. 修改根 `VERSION` 与 `CHANGELOG.md`。
2. 运行 `./scripts/check.sh`，确认构建与全量测试通过。
3. 删除旧 `release.json`，执行 `python3 scripts/release.py prepare` 生成新描述符（禁止手改 build number 或 release ID），再执行 `python3 scripts/release.py validate`。
4. 提交并推送 `main`，等待 main CI 绿灯。
5. 仅在包含上述全部版本文件的最新提交上创建并推送 `vX.Y.Z` tag（必须满足 `tag == vX.Y.Z`、`VERSION == X.Y.Z`、`release.json.version == X.Y.Z`）。
6. 等待 prerelease workflow（preflight、双架构打包与公证、publish、cask、pages）全部成功，并实测验证自定义域名 `/api/releases.json` 与 `/api/releases/vX.Y.Z/{SHA256SUMS,release.json,build-info.json}` 已刷新。
7. 公开发行更新源始终保持 **GitHub Releases 优先、独立域名镜像回退**，最终校验哈希、版本描述、build-info、签名与公证；不单独用 Homebrew Cask 充当更新源。

## Agent Team Harness

- **lead**：规划并拆分任务简报（含 `owns` / `must not touch` / `done means`），不包揽多模块大改。
- **workers**：严格在授权路径内实现并运行对应层级验证命令。
- **critic** (`.agents/agents/critic.md`)：只读评审，独立重跑验证命令，输出 `ACCEPT` 或带编号修复项的 `REJECT` + 一行 `LESSON:`；单任务最多返工 2 轮，未果升级给人类。
- **scribe** (`.agents/agents/scribe.md`)：仅写 `team/lessons.md` 与 `team/changelog.md`，会话收尾沉淀教训。
- **grader** (`.agents/agents/grader.md`)：只读评分，严格按 `evals/golden/*.md` 清单打分。
- **Hard Guardrails**：禁止编辑 `evals/` 或 `team/scoreboard.md` 刷分；禁止擅自 `git push`、部署或修改 `.env*` / `identity.key`。
