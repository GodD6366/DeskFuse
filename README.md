# DeskFuse

DeskFuse 使用独立的应用身份、协议和数据目录。首次启动可确认导入旧安装的剪贴板历史，导入后可选择移除旧应用；不兼容旧协议。源码、安装包、Homebrew tap 和问题反馈都在本仓库 `GodD6366/DeskFuse`。

[English](README.en.md) · [开发指南](CONTRIBUTING.md) · [设计规范](DESIGN.md) · [发行指南](docs/RELEASING.md) · [原生架构](docs/v2-native/README.md)

DeskFuse 是 macOS 优先的原生桌面协作工具（Swift 6 + SwiftUI）：在可信设备间同步剪贴板、传输文件、暂存并拖出文件，并提供独立开关的键鼠共享与远程控制。原生界面与交互契约见 [DESIGN.md](DESIGN.md)。

> **仓库状态**：`main` 同时包含 macOS 原生实现（v2，最低系统 macOS 14）与 Windows 11 原生客户端（C++23 协议核心 + WinUI 3），已恢复双架构签名与公证发行流水线（自 `0.9.0` 起）。v1 的 Rust/Go 源码与历史发行入口归档在 `v1-mygo` 分支。开发入口见[原生开发指南](docs/v2-native/MACOS_DEV_GUIDE.md)。

> 已发布版本：GitHub 提供 macOS arm64、macOS Intel 和 Windows x64 安装包；Windows x64 仍为 Beta，安装器暂未做 Authenticode 签名（首次运行会出现 SmartScreen「未知发布者」提示），构建通过不代表真实两机验收。

## 能做什么

- 两步首次运行设置：先逐项引导系统权限，再确认默认开启的功能；剪贴板与键鼠共享默认开启，鼠标自定义与麦克风默认关闭，每个功能带演示动画。即使应用已安装，只要本机尚未完成当前引导也会运行一次。
- 自动发现或手动 IPv4 配对可信设备，连接状态与权限阻碍可见；后续使用权限按需申请。
- 同步文本、图片和原生剪贴板格式；剪贴板历史按类型分组，支持手动列表。
- 文件传输页合并发送区、传输队列与手机扫码；主动发送的文件自动保存到对端「下载」，不改变剪贴板；在 Finder 中复制的文件则同步到剪贴板历史，可直接粘贴原文件。
- 共享暂存抽屉：拖着文件晃一晃，在当前键鼠共享的电脑上同时打开。在 A 放入，到 B 拖出；也可以用纸飞机直接发到对方的「下载」。
- 键鼠共享工作区：真实显示器布局、设备激活、权限状态与紧急收回；已配对且在线的电脑自动加入。
- 远程控制工作区：在一页里切换目标 Mac，按对方真实桌面排布预览屏幕并打开远程桌面窗口，或直接把对方应用拉进本机独立窗口；画面走硬件编解码，鼠标、键盘、滚动与系统快捷键直接作用于远端。
- 侧栏底部健康指示汇总需要处理的问题，错误提示保留到处理或关闭。
- 工作流为进阶功能，默认关闭，可在设置 → 高级启用。

行为以[原生架构与开发方案](docs/v2-native/README.md)、[协议草案](docs/v2-native/PROTOCOL_SPEC.md)和[统一词汇表](docs/v2-native/GLOSSARY.md)为准。v1 历史实现已归档至 `v1-mygo` 分支。

## 通过 Tailscale 跨网控制

1. 两台电脑先连接到同一个可互访的 Tailscale 网络，再打开 DeskFuse。无需在 DeskFuse 里输入 Tailscale 凭据。
2. 在「设备 → 添加电脑 → Tailscale 跨网连接」查看本机地址。输入对端的 [Tailscale IPv4](https://tailscale.com/docs/concepts/tailscale-ip-addresses)，点「查找」。首次添加需在对端点「允许」，已配对设备可直接点「连接」。
3. 连接后进入「远程控制」，选择目标电脑和屏幕。键鼠自动跨屏仍按原来的同桌规则判断。找不到设备时，检查两端 Tailscale 访问策略和防火墙是否允许 DeskFuse 在隧道内使用 UDP 47652 发现设备，并通过动态端口建立配对、主连接和数据连接。

开启剪贴板同步后，纯文字自动同步。跨网接收图片、富文本或文件时，先收到内容说明和可用的短文本。Mac 可按 ⌘V 触发下载并粘贴（需要键盘事件权限）。两端也可在剪贴板页点「下载并复制」，Windows 悬浮窗提供同一按钮，下载完成后再粘贴。文件需双方开启文件剪贴板。请保持来源设备在线，内容失效时在来源端重新复制。

## 对比 macOS 连续互通与 Deskflow

| 功能 | macOS 连续互通 | Deskflow | DeskFuse |
| --- | --- | --- | --- |
| 键鼠跨屏 | ✅ 仅限同 Apple 账号 | ⚠️ 屏幕位置无法自由摆放 | ✅ |
| 剪贴板同步 | ✅ 依赖 iCloud 稳定性不佳 | ⚠️ 仅基础文字、小图片 | ✅ |
| 文件传输 | ✅ AirDrop | ❌ | ✅ 支持文件夹 |
| 文件暂存抽屉 | ❌ | ❌ | ✅ |
| 剪贴板历史 | ❌ | ❌ | ✅ 跨设备同步，支持图片内容搜索 |
| 加密传输 | ✅ | ✅ TLS | ✅ QUIC |
| 开源 | ❌ | ✅ GPL-2.0 | ❌ 私有源码 |

对比依据（2026-09-15）：[Apple 通用控制](https://support.apple.com/en-us/HT212757)、[通用剪贴板](https://support.apple.com/en-us/102430)、[Deskflow](https://github.com/deskflow/deskflow)（文件拖放移除见 [#8459](https://github.com/deskflow/deskflow/issues/8459)）。

## 支持平台

| 平台 | 状态 |
| --- | --- |
| macOS 14+、Apple Silicon | 主目标平台（v2 原生实现）：发行 arm64 应用包（zip）；DMG 仅供旧客户端兼容 |
| macOS 26+ | 导航与操作层使用原生 Liquid Glass，旧系统回退标准材质 |
| macOS 14+、Intel Mac | 发行 x86_64 应用包（zip）与 DMG，功能和实机验收与 arm64 分开记录 |
| Windows 11 x64 | Beta：原生客户端与安装包随版本发布；安装包暂未签名，安装、键鼠共享与真实两机验收单独记录 |
| Linux | 不在首发范围 |

## 下载与安装

下载见 [GitHub Releases](https://github.com/GodD6366/DeskFuse/releases) 或 [官网](https://deskfuse.godd.cc)。v0.7.0 及更早的安装包保留在已停止更新的 [旧发行仓库](https://github.com/GodD6366/deskfuse-release/releases)。

### Homebrew（macOS 14+、Apple Silicon）

```sh
brew trust --cask godd6366/deskfuse/deskfuse
brew tap godd6366/deskfuse https://github.com/GodD6366/DeskFuse
brew install --cask godd6366/deskfuse/deskfuse
```

`brew trust` 执行一次即可（旧版本无此命令时跳过）。之前从旧发行仓库添加过 tap 的，请先执行 `brew untap godd6366/deskfuse` 再按上面重新添加。cask 固定对应应用包 zip 的 SHA-256。卸载：`brew uninstall --cask godd6366/deskfuse/deskfuse`，不再使用时 `brew untap godd6366/deskfuse`。

### 更新

Homebrew / GitHub 公开包在“设置 → 更新”中检查 GitHub Releases（包括预发行版）。已经装好、并且带 Developer ID 签名的正式版会下载 `DeskFuse-<版本>-arm64.zip`，校验后自动替换 `/Applications/DeskFuse.app`，直接进入应用界面，不打开安装窗口。没有稳定签名时，从发布页下载同一个应用包，打开后按安装窗口安装。Homebrew 安装请执行：

```sh
brew update && brew upgrade --cask deskfuse
```

内部签名包继续使用可信局域网自动更新。公开包的替换动作与局域网相同，但信任的是 Developer ID 和 SHA-256，不使用局域网签名清单。尚未包含这套自动安装的旧版需要先通过 Homebrew 或手动下载安装新版；那些旧版只认 DMG，所以发布里仍同时提供磁盘映像。

### 下载应用包

1. 按芯片从同一 Release 下载 `DeskFuse-<版本>-arm64.zip` 或 `DeskFuse-<版本>-x86_64.zip`，同时下载 `SHA256SUMS`、`release.json`、`build-info.json`，运行 `shasum -a 256 -c SHA256SUMS`。
2. 打开压缩包里的 `DeskFuse.app`。安装窗口会把它复制到「应用程序」；同一设备只运行一份实例。已经放在「应用程序」里的副本直接进入应用，不再显示安装窗口。
3. 按提示允许局域网访问；键鼠共享还需辅助功能授权、可信局域网会话、设备激活和可用显示器布局。

已经发布的旧客户端仍使用同一 Release 里的 `DeskFuse-arm64.dmg` / `DeskFuse-x86_64.dmg`。那些旧客户端只认磁盘映像，所以发布里继续提供它；Homebrew 和官网都使用应用包。

配置 Apple 凭据后的 GitHub 预发行使用 Developer ID 签名并公证，可直接打开；不要关闭 Gatekeeper 或 SIP。更早的 ad-hoc 预发行若被拦截，用系统“隐私与安全性 → 仍要打开”，或 `sudo xattr -rd com.apple.quarantine "/Applications/DeskFuse.app"`。维护者凭据准备见 [公证凭据](docs/NOTARIZE.md)。

## 从源码运行

`main` 分支是单个 SwiftPM package，位于仓库根目录。需要 Apple Silicon Mac、完整 **Xcode 27+（macOS 27+ SDK，Swift 6.4）**、Python 3.11+；Command Line Tools 不足。运行目标是 macOS 14+，依赖只有系统框架与仓库内固定版本的 libopus。

```sh
git clone git@github.com:GodD6366/DeskFuse.git
cd DeskFuse
swift build
swift test --no-parallel
python3 interop/build-native-dev-app.py
open "artifacts/v2-native/DeskFuse Native Dev.app"
```

`swift test` 的 loopback TCP/QUIC 用例独占真实 socket 与期限，串行运行才稳定，因此始终带 `--no-parallel`。开发 App 只构建独立 bundle `cc.godd.deskfuse.v2.development`、ad-hoc 签名、版本 `0.0.0`，不安装也不发布，数据和 Keychain 与已安装的 v1 隔离；`--lan` 另出签名 zip，`--auto` 签名后安装到「应用程序」供本机迭代。完整参数与验收边界见[原生开发指南](docs/v2-native/MACOS_DEV_GUIDE.md)。

## 项目结构

```text
Package.swift       SwiftPM 清单：应用、CLI、worker 与 helper 目标
DeskFuseCore/       协议、身份、配对、传输（TCP/QUIC）、输入、存储与迁移
DeskFuseAppSupport/ 历史会话、剪贴板、音频、更新、远程控制与 Finder 粘贴服务
DeskFuseApp/        SwiftUI/AppKit 菜单栏、主窗口与设计系统
DeskFuseCLI/        本地 `deskfuse` CLI 入口
DeskFuseOCR*/       按需派生的本地文字识别 worker
DeskFuse*Helper/    HID 恢复与更新 helper
COpus/ CSQLite/ CAudioRing/  固定版本 C 依赖（libopus 源码在 third-party/opus）
Tests/              Swift Testing 回归与音频/前端测试
DESIGN.md           原生界面设计系统与交互契约
resources/          原始 SVG、bundle 元数据、图标、鼠标与麦克风资源
scripts/            开发、检查、资源生成与发行工具
docs/v2-native/     原生架构 ADR、协议草案、词汇表与开发指南
web/ Casks/         产品站点（含更新镜像）与公开 Homebrew cask
.github/            CI、Pages、发行工作流与依赖更新
```

`target/`、`dist/`、`artifacts/`、`.build/` 和历史设计不属于公开源码。

## 已知限制

- 双机行为仍以真实设备验收为准：CI 通过不代表剪贴板、跨屏、文件传输与自动更新的实机结论。
- Windows 安装包未做 Authenticode 签名，首次运行需在 SmartScreen 里选「仍要运行」；Windows 端实机验收记录单独维护。
- 原生 Finder 粘贴、拖出、权限变化、Wi-Fi 键鼠跨屏和真实两机行为不能由 CI 代替。
- GitHub CI 不签发局域网更新载荷；本机协调端正式包支持 macOS 局域网自动更新，旧版需先手动安装一次基础包，见[发行指南](docs/RELEASING.md)。
- 日志只记录元数据、状态和哈希；提交问题前检查附件，不上传剪贴板内容、设备密钥或凭据。

漏洞披露与传输认证边界见 [SECURITY.md](SECURITY.md)。

## 致谢

- [OpenLogi](https://github.com/AprilNEA/OpenLogi)（MIT/Apache-2.0，© AprilNEA）：Logitech HID++ 鼠标的 feature 寻址、设备兼容列表和电量/SmartShift 协议说明参考了该项目；DeskFuse 使用自有实现，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- [BlueSync](https://github.com/deskflow/deskflow)：交互行为参考。

## 许可证

当前源码仅在私有仓库维护，不再公开分发。历史已公开版本继续适用其原有 [MIT](LICENSE-MIT)／[Apache-2.0](LICENSE-APACHE) 许可；新增自有代码见 [LICENSE](LICENSE)。依赖与第三方资源保留各自许可证，见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
