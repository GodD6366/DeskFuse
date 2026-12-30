# 发行 DeskFuse

## 仓库现状

- `main` 同时包含 macOS 原生实现（v2，SwiftPM package，macOS 14+）与 Windows 11 原生客户端（`native/windows/`，C++23 协议核心 + WinUI 3），使用 `.github/workflows/release.yml`、`scripts/package-macos.sh`、`scripts/verify-dmg.sh`、`scripts/release.py`、`scripts/update-cask.py` 与 `scripts/distribution-config.py` 完成双架构 macOS 打包、签名、公证，Windows 安装包构建，Release 发布、Homebrew cask 更新和站点部署。
- v1（`0.8.3` 及更早）的 Rust/Go/Windows 源码与旧发行脚本由维护者单独归档，不参与当前发行流程。

## 资产契约（继续有效）

1.0 起，已安装的客户端按以下约定检查并安装更新。

| 产物 | 用途 |
| --- | --- |
| `DeskFuse-<version>-arm64.zip` | 签过名的 `DeskFuse.app`；已安装的正式版用它直接替换应用 |
| `DeskFuse-<version>-x86_64.zip` | Intel 应用包；当前自动更新只在 Apple Silicon 上静默安装 |
| `DeskFuse-arm64.dmg` / `DeskFuse-x86_64.dmg` | 供手动下载与安装；`build-info.json` 的 `dmg_sha256` 固定指 arm64 DMG |
| `DeskFuse-windows-x64-setup.exe` | Windows 11 x64 安装包（NSIS，按用户目录安装）；未做 Authenticode 签名，`.manifest.json` 如实记录 `authenticode` 与 `release_signed: false`，`build-info.json` 中该目标为 `not-signed` |
| `release.json` | 版本、单调构建号和唯一发行 ID；与 bundle 内副本一致 |
| `build-info.json` | 源 commit、Swift 工具链、各目标签名状态与资产哈希，`minimum_macos` 为 `14.0` |
| `SHA256SUMS` | 上述资产的 SHA-256；校验和本身不是发行签名 |

约定由 `scripts/release.py`（`ASSETS`、`inventory`、`verify_inventory`、`publish`）、`scripts/distribution-config.py` 和 `DeskFuseCore/Update/NativeUpdateModels.swift` 共同实现；三处必须一起改。

## main 分支与 Cask 写回

普通贡献者通过 PR 合并到 `main`，须通过 GitHub Actions 的 `Workflow and repository checks` 并解决所有评审讨论。管理员和部署密钥可绕过这条合并规则，独立的禁止强推和删除规则没有例外。

`cask` 任务使用本仓库可写的 SSH 部署密钥。私钥仅存放在限 `v*` 标签的 `release` 环境 Secret `CASK_DEPLOY_KEY` 中。GitHub 对部署密钥统一授权，新增可写部署密钥也会获得相同的绕过权限。轮换时先登记新公钥并更新环境 Secret，确认 SSH 可访问本仓库后移除旧公钥。不要将私钥放入仓库级 Secret 或提交到 Git。

CI 的自托管任务只接受 `main`，PR 使用托管执行器。发行前还要在仓库设置核实主分支审批、强推保护、可写成员、标签创建权限、执行器组与工作流访问范围。工作流条件无法防止有写权限的人另建工作流。签名凭据仅放入限发行标签的 `release` 环境。

## 版本发布顺序

先按[源码授权说明](OPEN_SOURCE.md)核对完整历史中的作者、共同作者、合并引入的材料、工具署名和雇主授权。私下留存提交范围与授权凭据，不把邮箱和授权文件提交到公开仓库。核实授权后再发布。Windows 安装器缺少清单、清单声明与实际签名状态不一致、镜像资产校验缺失或哈希不符时，停止对应的发布步骤。

1. 修改根 `VERSION` 为 `X.Y.Z`。
2. 更新 `CHANGELOG.md`。
3. 运行 `./scripts/check.sh`，确认工作树干净可构建。
4. 删除仅用于新版本生成的旧 `release.json`，运行 `python3 scripts/release.py prepare` 分配新的 build number 与 release id（构建号账本在仓库外，见 `$HOME/Library/Application Support/DeskFuse-release/build-ledger`）。
5. 运行 `python3 scripts/release.py validate`。
6. 提交并推送 main，等待 main CI 通过。变更 `VERSION` 或 `release.json` 会自动触发完整检查。如果随后补交了修复，在最新 main 上手动运行 CI 并选择 `full`，确认 `macOS arm64 checks` 成功。日常的 `macOS arm64 build` 不能用于发版。
7. 只从包含上述全部版本文件的最新提交创建 `vX.Y.Z` tag 并推送。
8. 等待发行 workflow 的 preflight、打包（macOS arm64 + x86_64、Windows x64）、公证、publish、cask 和 pages 全部成功；随后直接请求自定义域名的 `/api/releases.json` 与 `api/releases/vX.Y.Z/{SHA256SUMS,release.json,build-info.json}` 确认线上元数据已经更新。

tag 必须同时满足：tag 为 `vX.Y.Z`、tag 提交内 `VERSION` 为 `X.Y.Z`、`release.json.version` 为 `X.Y.Z`。`release.py verify-ci` 会核对 tag 提交上 `macOS arm64 checks` 的结论，重命名 CI job 时必须同步修改。

## v2 发行流水线要点

预检、汇总发布、Cask 更新和 Pages 触发在 GitHub 托管 `ubuntu-24.04` 上执行，Windows 安装包在托管 `windows-latest` 上打包。两个 macOS 架构与 Windows 核心交叉编译运行在自托管 Apple Silicon macOS runner（`[self-hosted, macOS, ARM64, deskfuse-macos, xcode-27]`）上，Intel 包使用交叉编译；签名证书由 `release` 环境导入临时钥匙串并在任务结束时清理。

1. **打包与签名**：`scripts/package-macos.sh --homebrew` 调用 `interop/build-native-dev-app.py --production --release --arch <arm64|x86_64>` 生成带 `release.json`、许可证、AppIntents 元数据与音频组件的 `DeskFuse.app`，清理非系统 `LC_RPATH` 并完成 Developer ID + hardened runtime 签名。
2. **Windows 安装包**：`windows-core` job 在 macOS runner 上只用 MinGW 交叉编译 `dfw_native.dll`，`windows-package` job 在 GitHub 托管 runner（`windows-latest`，先装 NSIS）上执行 `native/windows/scripts/package-windows.ps1`：`dotnet publish` 从 `native/windows/ui/DeskFuse.Windows.csproj` 产出唯一的 WinUI 3 应用目录，NSIS（`native/windows/installer/DeskFuse.nsi`）打成按用户目录安装的 `DeskFuse-windows-x64-setup.exe`，并写出 `.manifest.json` 与 `.sha256`。当前没有代码签名证书，因此该产物固定为 `not-signed`；`scripts/release.py` 只要求签名声明与 Authenticode 实际状态一致，不会把未签名包当作签名包发布。旧 Win32 外壳不再构建或进入发布流程。
3. **磁盘映像与校验**：打包脚本生成 `DeskFuse-arm64.dmg` / `DeskFuse-x86_64.dmg`，由 `scripts/verify-dmg.sh` 校验架构、最低系统 `14.0`、动态库、rpath、签名与元数据一致性。
4. **公证与离线票据**：`scripts/notarize-macos.sh` 提交 DMG 至 Apple notarytool 并 staple，再对同一签名的 `DeskFuse.app` staple 后重建 `DeskFuse-<version>-<arch>.zip`。
5. **发布、Cask 与站点**：`.github/workflows/release.yml` 在 `ubuntu-24.04` 上汇总双架构产物，通过 `scripts/release.py inventory --swift ...` 与 `publish` 把 macOS 与 Windows 产物一起发布到 GitHub Releases（0.x 为预发行，1.0.0 起为正式版并标记 Latest，Windows 客户端仍单独标注 Beta），更新 `Casks/deskfuse.rb` 与 `web/src/config/distribution.json`，并显式触发 `pages.yml` 部署。
6. **实机验收**：CI 通过不等于实机双设备验收通过；签名包上的剪贴板、文件传输、输入共享与自动更新需单独验收。

## 发行仓库合并

自 `0.9.0` 起已移除 `config/distribution.json` 中的 `legacy_release_repository`，不再向旧仓库 `GodD6366/deskfuse-release` 镜像资产或更新旧 tap。
