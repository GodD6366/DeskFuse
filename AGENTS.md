# DeskFuse 项目协作与发布约束

## 沟通

- 面向用户的叙述默认使用简体中文；代码、命令和技术标识保持英文。
- 先给影响与结论，再给行动、待决策和必要证据。
- 发布、构建或部署问题必须说明：首个失败阶段、直接错误、根因、已验证范围和仍未验证的范围。

## 变更与验证

- 剪贴板历史预览（主窗口空格、眼睛按钮、格式菜单及悬浮窗）由应用窗口直接持有条目。普通内容居中大尺寸显示；图片按原比例撑满内容区，不裁切、不留侧栏，保留实况文本划选和复制。验收覆盖换选、失焦、重开、多文件切换，以及两个窗口的实际图片尺寸与 OCR 结果。
- 保留与当前任务无关的工作树修改；只提交本次任务需要的文件。
- 所有缺陷必须定位并彻底修复根因，排查同类隐患并补齐覆盖真实默认路径的回归测试；不以临时绕过、切配置或放宽校验替代修复。
- **UI 交互热区必须符合直觉**：可点击区域必须覆盖整个可见视觉边界（分段开关的整个分格、胶囊/标签、整行按钮、图标按钮等），不得只响应文字或图标像素本身。使用 `.buttonStyle(.plain)` 或无背景态控件时，必须在最终 `padding` / `frame` 之后显式补齐 `.contentShape(...)`（如 `Rectangle()` / `Capsule()` / `RoundedRectangle(...)`），图标型按钮最小热区不低于 `22–28pt`。
- **主内容区禁止重复页面大标题**：主窗口侧栏和顶部导航栏（`DFTopBar`）已明确呈现当前页面名称，各 `DeskFuseApp/Pages/*` 主内容区域顶部不得再放与当前页面同名的大号标题（如 `DFType.display` / `DFType.pageTitle`），直接展示首块业务内容或卡片即可。
- 涉及传输层、Bulk 或默认连接模式（`automatic`/QUIC）的改动，测试必须同时覆盖 QUIC 与 TCP；可选子通道（Bulk、Audio、Data Stream）异常必须隔离在子通道内，不得撕毁主连接。
- 修改后运行与改动相称的检查，并在结论中列出实际通过的命令。按分级执行，**小任务禁止跑全量测试**：
  - **L0 纯 UI / 文案 / 布局**（仅 `DeskFuseApp/Pages`、`DesignSystem` 视图代码）：`git diff --check -- <改动文件>` + `swift build`，不跑测试。
  - **L1 局部逻辑**（单个策略、模型、协议消息）：L0 + `swift test --no-parallel --filter "<相关测试名或套件>"`，只跑新增/受影响的用例。
  - **L2 跨模块 / 传输层 / 默认连接路径 / 准备提交**：`./scripts/check.sh`（全量）。一次任务内多轮迭代时只在最后跑一次，不要每轮都跑。
  - 发布相关改动按下一条执行。
- 发布相关改动至少执行 `git diff --check`、`python3 scripts/release.py validate`、`swift build`；涉及应用代码时再执行 `./scripts/check.sh`（内含 `swift test --no-parallel`）。
- 不把“CI 通过”表述为实机双设备验收通过；签名、公证、DMG 完整性、公开 Release、Homebrew cask 和实机功能验收是独立结论。

## 版本发布顺序（必须遵守）

1. 修改根 `VERSION`。
2. 更新 `CHANGELOG.md`。
3. 运行 `swift build` 与 `swift test --no-parallel`，确认工作树可构建、用例通过。
4. 删除仅用于新版本生成的旧 `release.json`，使用 `python3 scripts/release.py prepare` 生成新的 release descriptor；不要手工复制上一版本的 build number 或 release ID。
5. 运行 `python3 scripts/release.py validate`。
6. 提交并推送 main，等待 main CI 通过。
7. 只从包含上述全部版本文件的最新提交创建 `vX.Y.Z` tag，再推送 tag。
8. 等待 prerelease workflow 的 preflight、双架构打包与公证、publish、cask 和 pages jobs 全部成功。

禁止先创建 tag、再提交版本 bump 或 `release.json`。发布 tag 必须同时满足：

- tag 为 `vX.Y.Z`；
- tag 所指提交中的根 `VERSION` 为 `X.Y.Z`；
- tag 所指提交中的 `release.json.version` 为 `X.Y.Z`。

`main` 为 v2 原生实现（macOS 14+），通过 `.github/workflows/release.yml` 与 `scripts/package-macos.sh` 发布双架构应用包与 DMG，见 `docs/RELEASING.md`。v1 源码与历史发行入口保留在 `v1-mygo` 分支。

## 0.4.5 发布事故记录（2026-09-24）

- 失败原因一：`v0.4.5` 先指向旧提交 `2434a11`，版本 bump 提交 `1965edd` 在 tag 之后，导致 tag、workspace version 和 release descriptor 不一致。
- 失败原因二：版本 bump 后没有同步 `Cargo.lock`，`cargo check --locked` 因禁止自动修改 lock file 失败。
- 修复提交：`9960595 chore(release): align 0.4.5 metadata`。
- 修复内容：同步 workspace crate 版本、生成 `0.4.5` release descriptor（build `64`），将远程 `v0.4.5` tag 移到修复提交。
- 结果：Prerelease run `35983236623` 的 preflight、Rust checks、arm64 DMG、x86_64 DMG、Developer ID 签名、公证、publish 和 cask 全部成功。
- 经验：版本元数据错误应在打 tag 前由发布脚本或 checklist 阻断；不要通过放宽 preflight 校验来“修复”发布。

## 0.4.5 更新接口事故记录（2026-09-24）

- 现象：`https://deskfuse.godd.cc/api/releases.json` 在 `v0.4.5` Release 和 Pages workflow 成功后仍返回 `v0.4.4`。
- 根因：Pages 的 `release` 事件使用 release tag 的 `GITHUB_SHA` 作为 `pages_build_version`；`v0.4.5` tag 当时仍指向公开仓库旧的 Cask 提交 `7a01054`，与此前定时部署相同。随后 cask job 提交 `dc5382e` 只改了 `Casks/**`，原 Pages workflow 的 `push.paths` 只监听 `web/**`，因此没有产生新的 Pages 部署，旧 CDN 内容继续提供服务。
- 修复：公开仓库提交 `3b71062`，将 `Casks/**` 加入 Pages push 触发路径；同时提交 `v0.4.5` feed、`release.json`、`build-info.json`、`SHA256SUMS` 基线，并把网站 fallback/说明更新为 `v0.4.5`。
- 结果：Pages push run `35987764276` 成功；线上 feed 首条为 `v0.4.5`，线上三个元数据文件与仓库基线逐字节一致。
- 预防：每次 release 后必须同时确认 cask commit 之后 pages job 已触发并完成 Pages 部署，并直接请求自定义域名的 `/api/releases.json` 和 `/api/releases/vX.Y.Z/{SHA256SUMS,release.json,build-info.json}`；GitHub Release 或 Pages job 成功不等于自定义域名已更新。

## 发行仓库合并（2026-10-22）

- 源码仓库 `GodD6366/DeskFuse` 公开后，Release、Homebrew tap（`Casks/`）、站点（`web/`、`.github/workflows/pages.yml`）和问题反馈都并入本仓库；`config/distribution.json` 的 `release_repository` 为 `GodD6366/DeskFuse`。
- 已安装的 v0.7.0 及更早客户端只查询 `GodD6366/deskfuse-release`。保留 `legacy_release_repository` 期间，发布流程镜像同一批资产到旧仓库，旧 tap 的 cask 提示用户重新 tap。
- 过渡版本发布后，必须确认旧仓库 Release、旧 tap cask 和站点 feed 都出现新版本，再删除 `legacy_release_repository`、重新生成 `web/src/config/distribution.json` 并归档旧仓库。不要在过渡版本发布前归档旧仓库。
- `GITHUB_TOKEN` 推送的提交不会触发其他 workflow；站点部署由 Prerelease 的 pages job 在 main 上显式触发，不依赖 push 事件。

## 更新源优先级（2026-09-24）

- 公开发行版更新检查必须先读取 GitHub Releases canonical source；只有 GitHub 请求失败或返回空列表时，才读取 `release_feed_url` 的独立域名镜像。
- `SHA256SUMS`、`release.json`、`build-info.json` 同样遵守 GitHub 资产优先、独立域名回退；最终仍必须通过哈希、版本描述、build-info、签名和公证校验。
- Homebrew tap 的 raw cask 只提供版本号和 arm64 SHA-256，不提供完整 Release 元数据，不能单独作为更新源。发布或更新检查改动后要分别验证 GitHub Releases API、独立 feed、元数据镜像和 Homebrew cask endpoint。

## Agent Team Harness（自进化协作契约）

### Team Roles
- **lead**: 规划方案、拆分任务简报（每个 brief 必须写明 `owns` / `must not touch` / `done means`），尽量不直接包揽多模块大改。
- **workers**: 每个 worker 仅负责一个 brief，在授权路径内实现并运行对应 proof commands。
- **critic** (`.agents/agents/critic.md`): 只读评审，独立重跑 proof commands，输出 `ACCEPT` 或带编号修复项的 `REJECT` + 一行 `LESSON:`；单任务最多返工 2 轮，仍未解决交由人类决策。
- **scribe** (`.agents/agents/scribe.md`): 仅可写 `team/lessons.md` 和 `team/changelog.md`，在会话收尾时沉淀教训。
- **grader** (`.agents/agents/grader.md`): 只读评分器，严格按 `evals/golden/*.md` 的客观清单打分。

### Proof Commands（任何角色均可运行）
- quick-diff: `git diff --check`
- swift-fast: `swift build`
- swift-targeted: `swift test --no-parallel --filter "<pattern>"`（L1 默认验证方式）
- full-check: `./scripts/check.sh`（含 `swift test --no-parallel`，仅 L2 / 提交前）
- release-validate: `python3 scripts/release.py validate`

### Done Means
- 对应改动范围的 proof commands 全部通过，并贴出最后 15 行真实输出。
- 每个关键结论标注具体文件路径与行号。
- 任何未实际运行或未验证的项目必须显式标注“未验证”。

### Memory & Guardrails
- 规划前先阅读 `team/lessons.md`（活跃教训优先于默认习惯）；每次任务结束后用 `/learn` + `@scribe` 沉淀经验。
- **Never**: 禁止编辑 `evals/` 或 `team/scoreboard.md` 来刷分；禁止放宽断言或删除测试来让检查通过；禁止擅自 `git push`、部署或修改 `.env*` / `identity.key`。
