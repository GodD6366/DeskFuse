# DeskFuse

**一套键鼠，管桌上所有电脑。** 在 Mac 上复制一段文字，把鼠标滑到旁边的 Windows 电脑上，直接粘贴。两台电脑各用自己的屏幕，走局域网加密直连，无需注册。

[![MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/GodD6366/DeskFuse?include_prereleases)](https://github.com/GodD6366/DeskFuse/releases)
[![Downloads](https://img.shields.io/github/downloads/GodD6366/DeskFuse/total)](https://github.com/GodD6366/DeskFuse/releases)
[![CI](https://github.com/GodD6366/DeskFuse/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/GodD6366/DeskFuse/actions/workflows/ci.yml)

[下载安装](https://deskfuse.godd.cc/#download) · [观看演示](https://deskfuse.godd.cc/assets/deskfuse-intro-v3.mp4) · [使用帮助](SUPPORT.md) · [隐私说明](PRIVACY.md) · [English](README.en.md)

[![在两台电脑间使用 DeskFuse，点击播放演示](web/public/og.png)](https://deskfuse.godd.cc/assets/deskfuse-intro-v3.mp4)

## 第一次连接

1. **两台电脑都安装。** 从[发行页](https://github.com/GodD6366/DeskFuse/releases)选同一版本。Mac 在「关于本机」查看芯片，Apple 芯片选 `arm64.zip`，Intel 选 `x86_64.zip`。打开压缩包中的 DeskFuse，按提示安装到「应用程序」。
2. **配对自己的设备。** 两台电脑接入同一局域网并打开应用，允许局域网访问。在设备页点对方旁边的「添加」，确认另一台收到预期请求后点「允许」。配对会加入可信设备网络，成员之间可自动互信。只加入你信任的网络。
3. **试一次跨屏。** 在「键鼠共享」把接着键鼠的电脑设为主控，按桌面实际位置排列屏幕。在 Mac 按提示授予辅助功能等权限。把光标移过相邻边缘，再试着复制粘贴一行普通文字。

> **Windows 11 x64 仍为 Beta。** 安装包 `DeskFuse-windows-x64-setup.exe` 暂无 Authenticode 签名，SmartScreen 可能提示未知发布者。请核对来源与同一发行页的 `SHA256SUMS`，有疑问时停止安装。详见[安装与排查](SUPPORT.md)。

<details>
<summary>使用 Homebrew 安装或更新（Apple 芯片，macOS 14+）</summary>

```sh
brew trust --cask godd6366/deskfuse/deskfuse
brew tap godd6366/deskfuse https://github.com/GodD6366/DeskFuse
brew install --cask godd6366/deskfuse/deskfuse
```

旧版 Homebrew 没有 `brew trust` 时跳过第一行。更新用 `brew update && brew upgrade --cask deskfuse`。已添加过旧仓库的 tap 时，先执行 `brew untap godd6366/deskfuse`。

</details>

## 两台电脑能一起做什么

| 场景 | Mac ↔ Mac（macOS 14+） | Mac ↔ Windows 11 x64（Beta） |
| --- | --- | --- |
| 键鼠跨屏 | 按屏幕布局切换主控目标 | 两端均可作为主控 |
| 剪贴板 | 文本、图片、文件，历史可搜索和收藏 | 从双向文本和图片开始，格式支持有差异 |
| 主动发送文件 | 对端保存到「下载」，不覆盖剪贴板 | Windows 收到普通文件后先确认接收 |
| 远程操作 | 打开远程桌面，或把另一台 Mac 的单个应用放进独立窗口 | 双向远程桌面，单应用窗口请使用 Mac 组合 |

在 Mac 上复制 Finder 文件后，可以到另一台 Mac 粘贴。也可以拖住文件晃动鼠标，放进共享暂存抽屉，到另一台电脑再拖出。**主动发送、复制粘贴和暂存是三种独立操作。**

如果只在同一 Apple 账户的 Mac 和 iPad 间共用键鼠，可先试 [Apple 通用控制](https://support.apple.com/zh-cn/102459)。需要 Linux 键鼠共享时，可看看 [Deskflow](https://github.com/deskflow/deskflow)、[Input Leap](https://github.com/input-leap/input-leap) 和 [Barrier](https://github.com/debauchee/barrier)。DeskFuse 目前聚焦 Mac 和 Windows，将跨屏、剪贴板历史、文件发送和远程桌面集成在原生客户端中。

## 隐私与反馈

配对前请阅读[哪些内容会同步、如何停用与解除信任](PRIVACY.md)。从 1.0.0 起，符合条件的敏感剪贴板内容可以跨设备传输，即使它们不会写入 DeskFuse 历史。不同版本可能有差异，请对照[发行记录](CHANGELOG.md)。

[使用讨论](https://github.com/GodD6366/DeskFuse/discussions) · [报告问题](https://github.com/GodD6366/DeskFuse/issues/new/choose) · [私密报告漏洞](SECURITY.md) · [路线图](ROADMAP.md)

## 参与开发

macOS 开发需要 Apple 芯片 Mac、完整 Xcode 27+（macOS 27 SDK、Swift 6.4）和 Python 3.11+。运行系统最低为 macOS 14。以下命令构建独立开发版。

```sh
git clone https://github.com/GodD6366/DeskFuse.git
cd DeskFuse
swift build
python3 interop/build-native-dev-app.py
open "artifacts/v2-native/DeskFuse Native Dev.app"
```

[贡献指南](CONTRIBUTING.md) · [macOS 开发](docs/v2-native/MACOS_DEV_GUIDE.md) · [Windows 构建](native/windows/README.md) · [iOS 开发版](native/ios/README.md) · [架构](docs/v2-native/README.md) · [设计规范](DESIGN.md) · [发行](docs/RELEASING.md)

## 许可与致谢

自有代码采用 [MIT + No Capture 1.1](LICENSE)（`LicenseRef-MITNC-1.1`）。源码公开，非 OSI 开源许可。非排除方可依约使用、修改、分发和商用。分发时须保留完整许可和署名，受覆盖的衍生物继续适用该协议。历史授权与第三方条款见[许可范围](docs/OPEN_SOURCE.md)。

感谢 [OpenLogi](https://github.com/AprilNEA/OpenLogi) 的 HID++ 参考资料和 [Deskflow](https://github.com/deskflow/deskflow) 的交互启发。详见[第三方声明](THIRD_PARTY_NOTICES.md)。
