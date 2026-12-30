# 参与开发

本项目处于开发阶段，不承诺兼容历史实验协议。面向贡献者的规范以本文、功能契约和架构文档为准。仓库内的 `AGENTS.md` 供开发工具参考。个人配置、团队笔记和签名凭据无需提交，外部贡献者无需本地团队目录。

请先阅读[社区行为准则](CODE_OF_CONDUCT.md)。第一次参与可以从[路线图](ROADMAP.md)选择一个小任务。在[讨论区](https://github.com/GodD6366/DeskFuse/discussions)说明场景和验收方法。Windows 贡献者参见[原生构建说明](native/windows/README.md)。

By submitting original material you confirm that you have the right to contribute it under [MITNC-1.1](LICENSE). Identify third-party work and preserve its notices. See the [roadmap](ROADMAP.md) for starter tasks.

## 环境与检查

- macOS 主平台：Apple Silicon、macOS 14+、完整 Xcode 27+（macOS 27+ SDK，Swift 6.4）、Python 3.11+。Command Line Tools 不足；`Package.swift` 使用 Swift tools 6.2 起。
- 依赖只有系统框架和仓库内固定版本的 libopus（`third-party/opus`，随 `COpus` 目标静态编译）。不需要 Homebrew 安装的编解码库，也没有额外的包管理器步骤。
- 运行目标为 macOS 14；`Package.swift` 的 `platforms` 是唯一声明位置，修改最低系统时同步检查 Info.plist 生成逻辑与文档。

```sh
swift build
swift test --no-parallel
./scripts/check.sh
python3 scripts/check-repository.py --worktree
./scripts/check-ci.sh
python3 -m unittest discover -s scripts/tests -v
```

`swift test` 的 loopback TCP/QUIC 用例各自独占真实 socket 与超时期限，并行执行会让时序断言变成偶发失败，因此统一带 `--no-parallel`；`check.sh` 与 CI 使用同一参数。

`check-ci.sh` 下载并校验固定版本的 actionlint／Gitleaks，在临时目录运行后清理，不全局安装。它检查工作流、有效工作树（含未暂存的新源码）及 Git 历史，不扫描被忽略的个人验证产物，也不跟随本机软链接。`check-repository.py --worktree` 不修改暂存区；省略该参数则检查已跟踪文件，适合暂存后和 CI 使用。

`check.sh` 统一执行 Swift 版本输出、UI token 守卫、公开仓库边界、脚本单测和 `swift test --no-parallel`。

本地开发与打包共同使用 `scripts/codesign-identity.sh`，证书指纹保存在 Git 忽略的 `.codesign-identity`。首次构建只有一张可用 Apple Development 证书时自动固定；多张证书时显式设置 `CODESIGN_IDENTITY=<SHA-1>`。关联 worktree 在本目录没有指纹时沿用主检出的 `.codesign-identity`。已有配置的证书不可用时构建失败，不自动换证书或退回 ad-hoc。开发 App 默认 ad-hoc 签名，`python3 interop/build-native-dev-app.py --auto` 会签名并安装到「应用程序」供本机迭代，`--lan` 只产出签名 zip，不安装。公开 tag 预发行由 CI 使用 Developer ID 并公证，见 [公证凭据](docs/NOTARIZE.md)。没有证书的贡献者用默认 ad-hoc 流程即可；无需取得维护者证书或发行私钥。

## CI 与 Actions 规则

CI 静态检查与发布汇总在 GitHub 托管 `ubuntu-24.04` 上运行，Windows UI/安装包在托管 `windows-latest` 上运行，macOS 构建、测试、Windows 核心交叉编译以及 Developer ID 签名与公证运行在自托管 Apple Silicon macOS runner 上。

- **PR 默认只检查代码**。同仓库、fork 和 Dependabot 的 PR 统一在 Ubuntu 上检查工作流、仓库边界、凭据泄漏和 UI 令牌。仅变更站点、Cask 或 Pages 工作流的 PR 也会提交 `Workflow and repository checks` 结果。
- **手动验证**。在 [Actions → CI](https://github.com/GodD6366/DeskFuse/actions/workflows/ci.yml) 选择 Run workflow 和待测分支。`build` 编译 Swift 与 WinUI 3，`interop` 追加 C++ 和跨端互通，`full` 还运行全部 Swift 测试。外部 fork 的代码须先审阅，再放到本仓库分支运行。
- **main 推送**。日常编译双端，修改核心、AppSupport、Windows 或互通测试时加跑互通。变更 `VERSION`、`release.json`、`Package.swift` 或 Swift 测试套件时执行完整验证。
- **禁止的触发器**：不得使用 `pull_request_target`、`workflow_run` 或 `issue_comment` 等以基础仓库权限运行 PR 代码的触发方式；不得把 `github.event.*` 中的 PR 标题、分支名等外部输入直接插入 `run:`，一律经 `env:` 传入并加引号。
- **最小权限**：workflow 顶层固定 `permissions: contents: read`。写权限只在 job 级声明并说明理由（Pages deploy 的 `pages: write`、`id-token: write`）。Apple 签名／公证 secrets 只放在 `release` environment。
- **凭据落盘**：`actions/checkout` 默认设置 `persist-credentials: false`；需要 `git push` 的 job 才例外。签名材料在 `always()` 步骤中清理。
- **依赖固定**：第三方 action 一律使用完整 commit SHA 并在注释中标注版本，由 Dependabot 升级；CI 工具下载必须校验 SHA-256。
- **构建缓存**：SwiftPM 的 `.build/` 与并行 worker 的 `.build-workers/` 都在仓库内且被忽略，按 job 或子目录隔离，不要在 runner 上共享同一个 scratch 目录。
- **runner 标签**：macOS 任务使用自托管 Apple Silicon 标签组合 `[self-hosted, macOS, ARM64, deskfuse-macos, xcode-27]`。新增或更换自托管标签时同步更新 CI、发行工作流、`config/distribution.json` 与 `.github/actionlint.yaml`。

## 结构和变更边界

- `DeskFuseCore/` 是协议、身份、配对、传输、输入与存储的实现；`DeskFuseAppSupport/` 提供历史、剪贴板、音频、更新等服务；`DeskFuseApp/` 只放 SwiftUI/AppKit 界面。
- core 不依赖 SwiftUI 或具体窗口；平台能力收在明确的类型里，界面不要虚构可用状态。
- 可选子通道（Bulk、Audio、Data Stream）的异常必须隔离在子通道内，不得撕毁已认证的主连接；涉及传输层或默认连接模式（`automatic`/QUIC）的改动，测试必须同时覆盖 QUIC 与 TCP。
- SwiftPM 目标声明集中在根 `Package.swift`；版本号来自根 `VERSION`，发布描述来自根 `release.json`，不要在脚本里另设副本。
- `scripts/` 是唯一操作脚本入口；生成资源存入被忽略的 `resources/generated/`。`resources/DeskFuse-icon.svg` 和 `deskfuse-status-icon.svg` 是图标源，不编辑 PNG 或派生中心图。

## 代码与验证

Swift 6 语言模式、显式错误处理、保持 async 任务取消和关闭路径。unsafe/FFI 的注释应说明所有权、线程要求和调用前提；`@MainActor` 隔离要按真实回调线程选择，不要用 `@unchecked Sendable` 消音。日志只记录状态、元数据和哈希。

修复需要回归证明的问题时补有针对性的测试；可逆且低风险的文字或纯格式修改不为覆盖率机械加测试。运行与改动相称的检查后，不重复无关测试。`swift test` 的时序用例只在串行下稳定，不要把偶发失败当作环境问题绕过——先确认是否共享了真实 socket 或期限。

UI 修改先读[原生界面设计系统与交互契约](DESIGN.md)，实际应用核对正常窗口及窄窗的可读、点击、焦点、滚动与空态，深浅色都要看。构建通过不是 UI 验收。

文件操作遵循[原生架构与开发方案](docs/v2-native/README.md)。原生复制／粘贴、拖出、输入权限、两机行为分别验收。不要用删除本地身份文件、伪造权限或运行多份实例修复环境。

## 提交与评审

1. 分支按主题命名。
2. 每次提交围绕一个可检查目标，消息说明变化与原因。不要求贡献者签署 CLA。
3. PR 说明影响、验证层级与未验证项；UI 附截图，协议说明行为变化。
4. 先检查 `git diff --cached --stat` 与文件列表；禁止把运行证据、用户文件、设备状态、签名材料或整个构建目录加入提交。
5. 原始验证记录留在被忽略的 `artifacts/`。需要公开的说明提炼为脱敏文字或经检查的图片，文档不要链接本地证据目录。

提交原创改动时，请确认你有权按 [MITNC-1.1](LICENSE) 授权，并同意按该协议提供本次原创贡献。第三方材料须说明来源、许可与所做修改，保留对应署名。详见[许可范围与历史授权](docs/OPEN_SOURCE.md)，发行流程见[发行指南](docs/RELEASING.md)。
