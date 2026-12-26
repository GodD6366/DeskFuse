# DeskFuse v2 macOS 开发指南

本文记录 `main` 分支（macOS 14+ 原生 Swift 6 + SwiftUI/AppKit）的日常构建、运行、测试与模块边界。架构决策见 [原生架构总览](README.md)，界面与交互契约见 [DESIGN.md](../../DESIGN.md)，发行与公证见 [RELEASING.md](../RELEASING.md)。

## 1. 环境要求

- Apple Silicon Mac、macOS 14+、完整 **Xcode 27+（macOS 27+ SDK，Swift 6.4）**、Python 3.11+（仅 Command Line Tools 不足）。
- 依赖只有系统框架与仓库内固定版本的 `libopus`（`third-party/opus`，由 `COpus` 目标静态编译，无需 Homebrew 依赖）。

## 2. 常用开发命令

初次参与请用 `swift build` 或 `./scripts/build.sh`，两者都无需团队证书。只有已配置团队签名的维护者才使用 `dev.sh`。

```sh
# 仅编译 SwiftPM 目标（快速验证）
swift build

# 运行定向单元测试（推荐日常开发）
swift test --no-parallel --filter "<SuiteOrTestName>"

# 运行完整检查（UI token 守卫 + 仓库边界 + 脚本单测 + 全量 Swift 测试）
./scripts/check.sh

# 开发热循环：正式 Bundle ID + 团队签名，监听改动自动重建重启（不覆写 /Applications/DeskFuse.app）
./scripts/dev.sh
./scripts/dev.sh --once

# 构建隔离开发包（cc.godd.deskfuse.v2.development，ad-hoc 签名，不触碰生产数据与 Keychain）
./scripts/build.sh
open "artifacts/v2-native/DeskFuse Native Dev.app"

# 构建局域网内部签名包并替换 /Applications/DeskFuse.app（同时产出 dist/<version>-build<num>/ zip）
./scripts/build.sh --lan
```

> `swift test` 的 loopback TCP/QUIC 套件各自独占真实 socket 与超时期限，必须始终加 `--no-parallel`。

## 3. UI 预览与远程桌面探针

```sh
# 批量渲染主窗口全页面与辅助窗口截图（浅色 / 深色 / 1000×660 窄窗）
.build/debug/DeskFuseNativeApp --ui-gallery --developer --evidence-directory /tmp/deskfuse-ui

# 交互式预览（临时历史库、内存身份、私有剪贴板，不写 Keychain、不读系统剪贴板）
.build/debug/DeskFuseNativeApp --ui-preview

# 远程桌面单帧硬件 H.264 编解码与坐标映射验证（实测记录见 evidence/2026-12-04-remote-computer/single-frame.json）
swift run deskfuse-remote-desktop-poc --synthetic
swift run deskfuse-remote-desktop-poc --main-display
```

单帧实测记录见 [single-frame.json](evidence/2026-12-04-remote-computer/single-frame.json)。

## 4. 模块与边界一览

| 模块 / 目录 | 职责 | 关键约束 |
| :--- | :--- | :--- |
| `DeskFuseCore/` | 协议、P-256 身份、配对、TCP/QUIC 传输、输入状态机、剪贴板/历史 SQLite 存储、文件快照、HID++、音频、工作流、远程控制协议 | 不依赖 SwiftUI 或具体窗口；可选子通道（Bulk/Audio/Data Stream）异常必须隔离，不得撕毁已认证主连接。 |
| `DeskFuseAppSupport/` | 历史会话、剪贴板与大对象传输编排、音频会话、Finder 粘贴、文件暂存、保活、更新器、远程画面编解码与 AI 集成服务 | 协调平台能力与后台 I/O，不直接操作主窗口视图。 |
| `DeskFuseApp/` | SwiftUI/AppKit 主窗口、菜单栏面板、暂存抽屉、安装窗口、权限引导与 `DesignSystem/` | 唯一令牌源 `DFTokens.swift`；遵循 [DESIGN.md](../../DESIGN.md) 与 `scripts/check-ui-tokens.sh`。 |
| `DeskFuseCLI/` | `deskfuse` 本地命令行与 MCP 入口 | 经本地 Bearer 认证端点与运行中的应用通信。 |
| `DeskFuseOCR/` + `DeskFuseOCRWorker/` | 按需派生的单请求 Vision OCR worker | 主 App 不链接 Vision；worker 单次识别后退出/reap，支持取消与 30s watchdog。 |
| `DeskFuseClipboardWorker/` | 一次性剪贴板采集 worker | 隔离阻塞式剪贴板读取，防止主进程卡死。 |
| `DeskFuseHIDRecoveryHelper/` | Logitech HID++ Divert 崩溃恢复 helper | 仅在有本地 manifest 与有效状态时执行恢复。 |
| `DeskFuseUpdateHelper/` | 应用外更新替换 | 独立进程完成原子替换和失败回滚。 |
| `DeskFuseRemoteAppDock/` | 远程应用在 Dock 与 ⌘-Tab 中的替身 | 每个远程应用一个带其名称和图标的壳 App，只把激活与退出转回 DeskFuse。 |
| `AudioBroker/`、`AudioDriver/`、`CAudioRing/` | macOS 虚拟麦克风 HAL 驱动与共享内存代理 | 驱动生命周期与签名校验由 `scripts/v2-audio.py` 与 `scripts/tests/test_v2_audio_app_management.py` 守护。 |

## 5. 核心实现边界（调用责任）

- **认证与业务分离**：`NativeTLS` 与单端 `.ready` 不等于业务已就绪；必须经双向 Ready 与当前 `PeerTrustStore` 校验。已保存信任仅代表本机记录，不表示在线或已授予输入/音频权限。
- **输入安全**：状态机由专用输入执行线程拥有，严格使用接收端单调时钟与无流量 `tick`；断连、TTL 到期、权限/拓扑变化、队列溢出或路径变化均立即撤权并执行释放批次。
- **剪贴板与历史**：`NSPasteboardItemDataProvider` 同步回调仅读取已校验内存缓存，不阻塞等待网络或磁盘；SQLite WAL/FTS5 历史库使用目录独占锁，GC 尊重收藏、当前剪贴板、保留期与活跃读取保护。
- **传输测试要求**：涉及传输层、Bulk 或默认连接模式（`automatic`/QUIC）的改动，测试必须同时覆盖 QUIC 与 TCP。
