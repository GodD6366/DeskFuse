# ADR-007：v1 → v2 迁移、发行合同与旧工作区退出

- **状态**：评审新增；执行顺序确定，替代工具和迁移尚未实现（2026-11-21）

## 背景与约束

不兼容 v1 网络协议，不代表可以破坏已安装客户端的更新入口和用户数据。当前 `scripts/release.py` 从 Cargo.toml 获取版本，prepare 调用 Rust `deskfuse-release`；现有更新器依赖特定资产名、release descriptor、build-info、哈希、签名及公证。

最终 v2 客户端与发行构建不依赖 Rust，但开发开始时不删除 `crates/`、旧 apps、Cargo.toml/Cargo.lock 或发行脚本。当前根目录 AGENTS.md、`config/distribution.json` 与发行工具仍是现行约束；本 ADR 不自动替换其版本源、命令或生产契约。

## 1. 并存开发与回退

- v2 在新增 `native/` 与 `spec/` 中开发；v1 源码和可复现发布路径保留，建立明确维护分支／冻结点后才允许删除主线旧目录。
- 测试安装使用独立数据目录和必要的测试应用标识，避免覆盖生产 Keychain、TCC 授权、登录项、音频插件和用户数据库。禁止 v1/v2 同时捕获同一输入设备或争抢 Divert。
- 正式升级要定义稳定的应用 ID、签名身份、安装位置与权限继承；变更标识时提供明确迁移和重新授权引导，不假设 TCC 授权会自动继承。
- macOS 一期发布时 Windows v2 尚未完成，v1 Windows 与 v2 Mac 无法互控。升级界面必须明确提示，需要跨平台协作的用户可留在 v1；不能把不兼容大版本作为无提示的自动替换。

## 2. 用户数据与组件迁移

| 对象 | 迁移合同 |
|---|---|
| 配置、布局、鼠标档案、工作流 | 版本化转换与校验；不支持项标明原因，不能静默丢弃或自动执行迁入规则 |
| 历史库／Blob／收藏 | 读取一致性备份，转换到新目录，校验数量、格式及哈希；完成后切换，不原地不可逆改库 |
| 身份／TrustedPeer | 默认生成 v2 身份并重新配对；不得把旧协议信任列表直接当新 P-256 pin。旧身份留在受保护的回退备份中 |
| 进行中文件任务 | 升级前完成或明确取消；不把旧协议任务 ID／位图当 v2 可续传任务 |
| 输入 helper、登录项、服务 | 明确停止、替换和失败恢复顺序；保证只有一个活动输入栈 |
| HAL / VAD | 单独版本化安装、签名、升级／卸载与回退验证；保留现有系统音频默认设备状态 |

迁移有事务日志及磁盘空间预检，强杀／断电后可继续或撤回。备份保留到用户确认新版本可用；降级使用 v1 数据快照，不让旧程序读取 v2 格式。卸载默认不删除用户历史和备份，清理需明确选择。

## 3. 先替代发行工具，再移除 Rust

1. 盘点版本源、release ID/build number ledger、资产命名、build-info schema、更新器校验、CI、Cask、Pages 和 legacy 镜像依赖。
2. 实现非 Rust 的版本／release descriptor 工具，复用已确定的唯一性和单调 build number 语义；与旧工具样本交叉验证，不复制上一版本 release_id/build_number。
3. 在专门变更中迁移 canonical 版本源，同步更新根 AGENTS.md、脚本、CI 和客户端读取逻辑。该变更完成前仍按现有 Cargo workspace version 顺序发布，不引入第二套独立版本号。
4. v2 首发继续提供旧更新器实际需要的架构资产名、ZIP/DMG、SHA256SUMS、release.json、build-info.json。Universal Binary 可以是内部产物，不能据此擅自合并／移除对外架构资产。
5. 保持 GitHub Releases canonical source 优先，独立域名 feed／元数据回退；Homebrew raw cask 不是完整更新源。验证现有客户端能发现、下载、校验并安装 v2，或明确提供受支持的手动升级路径。
6. 新发布链路、数据迁移、升级／降级和 v1 维护路径均验收后，才删除主线旧工作区与 Rust 构建依赖。留存迁移清单、可构建的 v1 维护提交和用户回退说明。

此处只规定替代顺序，不批准立即修改版本、tag、Release 或生产 feed。

## 4. 发布与验收顺序

- 沿用现行仓库发布约束：版本文件齐备 → 校验 → 提交推送 main → main CI 成功 → 从该最新完整提交创建 tag → 发布流水线完成。版本源替代后也必须保留这项顺序不变量。
- 发布相关改动至少执行 `git diff --check`、`python3 scripts/release.py validate`、`cargo check --locked`；涉及 Rust 工作区再执行 `./scripts/check.sh`。迁移工具后以同步修订的 canonical 指令为准。
- 分别验收 arm64/x86_64 签名、公证、DMG/ZIP 完整性和真实安装；Windows 分别验证 x64/ARM64 Authenticode、驱动签名和安装器能力，不能把 MSIX 与驱动安装混为一项。
- Release、Cask、Pages 各自验证；`GITHUB_TOKEN` 推送不触发其他 workflow，继续由发行流程显式触发站点部署。
- `legacy_release_repository` 仍配置时继续镜像，验证旧仓库 Release／tap／feed 出现新版本后才能按现行约束退出过渡；本计划不宣布旧仓库已经可归档。
- 直接请求自定义域名 `/api/releases.json` 和 `/api/releases/vX.Y.Z/{SHA256SUMS,release.json,build-info.json}`，核对版本和逐字节基线；分别验证 GitHub API、镜像及 Cask endpoint。
- 系统最低版本／架构不满足时不推荐安装；测试旧客户端不理解新最低版本字段的行为，必要时阻止自动升级并提供最后兼容版本。

## 完成标准

形成可检查的证据：旧安装升级、新安装、迁移中断恢复、卸载、降级、旧客户端更新发现、双架构产物、站点与镜像端点、双设备功能验收。CI 成功、签名成功或发布成功均不能替代这些独立结论。
