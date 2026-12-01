# 发行 DeskFuse

## 仓库现状

- `main` 是重写的原生实现（v2，单个 SwiftPM package），目前处于开发与集中验收阶段，**还不能发布**：既没有替换现用客户端，也没有双机实机验收。
- 已发布的最新版本是 v1 的 `0.8.3`。v1 的 Rust/Go/Windows 源码、打包脚本和 `Prerelease` workflow 保留在 `v1-mygo` 分支；该分支的发行流程与本仓库当前的内容无关。
- 因此 `main` 上暂时没有发行流水线。`scripts/release.py`、`scripts/update-cask.py`、`scripts/distribution-config.py`、`Casks/` 和 `web/` 是仍然有效的元数据契约与站点工具，已经改为读取根 `VERSION`，等待 v2 打包流程接回。

## 资产契约（继续有效）

已安装客户端按以下约定检查和安装更新，v2 首发不能改变它：

| 产物 | 用途 |
| --- | --- |
| `DeskFuse-<version>-arm64.zip` | 签过名的 `DeskFuse.app`；已安装的正式版用它直接替换应用 |
| `DeskFuse-<version>-x86_64.zip` | Intel 应用包；当前自动更新只在 Apple Silicon 上静默安装 |
| `DeskFuse-arm64.dmg` / `DeskFuse-x86_64.dmg` | 仅供只认磁盘映像的旧客户端；`build-info.json` 的 `dmg_sha256` 固定指 arm64 DMG |
| `release.json` | 版本、单调构建号和唯一发行 ID；与 bundle 内副本一致 |
| `build-info.json` | 源 commit、Swift 工具链、各目标签名状态与资产哈希，`minimum_macos` 为 `15.0` |
| `SHA256SUMS` | 上述资产的 SHA-256；校验和本身不是发行签名 |

约定由 `scripts/release.py`（`ASSETS`、`inventory`、`verify_inventory`、`publish`）、`scripts/distribution-config.py` 和 `DeskFuseCore/Update/NativeUpdateModels.swift` 共同实现；三处必须一起改。

## 版本发布顺序（v2 流水线恢复后）

1. 修改根 `VERSION` 为 `X.Y.Z`。
2. 更新 `CHANGELOG.md`。
3. 运行 `swift build` 与 `swift test --no-parallel`，确认工作树干净可构建。
4. 删除仅用于新版本生成的旧 `release.json`，运行 `python3 scripts/release.py prepare` 分配新的 build number 与 release id（构建号账本在仓库外，见 `$HOME/Library/Application Support/DeskFuse-release/build-ledger`）。
5. 运行 `python3 scripts/release.py validate`。
6. 提交并推送 main，等待 main CI 通过。
7. 只从包含上述全部版本文件的最新提交创建 `vX.Y.Z` tag 并推送。
8. 等待发行 workflow 的 preflight、打包（arm64 + x86_64）、公证、publish、cask 和 pages 全部成功；随后直接请求自定义域名的 `/api/releases.json` 与 `api/releases/vX.Y.Z/{SHA256SUMS,release.json,build-info.json}` 确认线上元数据已经更新。

tag 必须同时满足：tag 为 `vX.Y.Z`、tag 提交内 `VERSION` 为 `X.Y.Z`、`release.json.version` 为 `X.Y.Z`。`release.py verify-ci` 会核对 tag 提交上 `macOS arm64 checks` 的结论，重命名 CI job 时必须同步修改。

## v2 发行流水线待补齐

删除 v1 流水线后，以下工作必须在第一次 v2 发布前完成，缺一项就不能打 tag：

1. **打包**：用 `python3 interop/build-native-dev-app.py --production --release` 构建带 `release.json` 的 `DeskFuse.app`，产出两个架构的 zip。
2. **磁盘映像**：为两个架构生成 DMG（含 `resources/generated/dmg-background.tiff` 与安装布局），并校验可挂载、可拖拽安装。
3. **签名与公证**：用 `scripts/import-developer-id.sh`、`scripts/macos-codesign.sh`、`scripts/notarize-macos.sh` 完成 Developer ID 签名、hardened runtime、`notarytool submit --wait`、staple，并写入 `dist/.signing`（`developer-id` + `true`）。
4. **清单**：把 zip、DMG、`release.json`、`build-info.json`、`SHA256SUMS` 交给 `python3 scripts/release.py inventory --swift "$(swift --version | head -1)"`，随后 `publish`。
5. **workflow**：恢复 tag 触发的发行 workflow（preflight、双架构打包、publish、cask、pages），沿用 v1 的可信边界与最小权限规则，见 [参与开发](../CONTRIBUTING.md#ci-与-actions-规则)。
6. **升级路径**：确认 v1 客户端只能通过同一 Release 的 DMG 完成一次性升级，因此首发版本必须同时提供 DMG 和 zip。
7. **实机验收**：双机剪贴板、文件传输、输入共享在签名包上分别验收；CI 通过不等于验收通过。

## 发行仓库合并过渡

`config/distribution.json` 仍保留 `legacy_release_repository`（`GodD6366/deskfuse-release`），用于已安装的 v0.7.0 及更早客户端；该字段只在真正发布新版本时才需要镜像与 cask 提示逻辑。v2 第一次发布前重新评估是否仍需镜像，确认旧客户端能检测到更新后再删除该字段并重新生成 `web/src/config/distribution.json`。
