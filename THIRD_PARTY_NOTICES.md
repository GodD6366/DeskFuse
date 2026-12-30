# 第三方来源与许可

项目的 MITNC-1.1 仅适用于有权依此许可的自有材料；下列第三方材料按各自许可保留，不因放入本仓库而重新授权。

macOS 客户端使用 Swift 和系统框架，另链接仓库内固定版本的 libopus。Windows 客户端使用原生 C++ 核心与 WinUI 3，依赖声明见 `native/windows/ui/DeskFuse.Windows.csproj`。历史已发布安装包继续按其原有声明分发。

## libopus

- 上游 [opus-codec.org](https://opus-codec.org/) / [xiph/opus](https://github.com/xiph/opus) v1.5.2，BSD 3-Clause，许可证原文见 `third-party/opus/COPYING`，macOS 安装包内为 `Contents/Resources/LICENSE-OPUS`。
- 源码固定存放在 `third-party/opus/opus-1.5.2/`，由根 `Package.swift` 的 `COpus` 目标静态编译进应用；`third-party/opus/PROVENANCE.md` 记录来源、归档 SHA-256 和唯一本地补丁，`PATCHES.md` 给出补丁 diff。
- `COpus/vendor` 是指向 `third-party/opus/opus-1.5.2` 的相对符号链接，避免把同一份源码复制两份。
- 校验固定源码：

```sh
cd third-party/opus && shasum -a 256 -c SHA256SUMS
```

## OpenSSL

Windows 原生核心静态链接 [OpenSSL 3.5.4](https://github.com/openssl/openssl/tree/openssl-3.5.4)（Copyright The OpenSSL Project Authors）。[上游许可](https://github.com/openssl/openssl/blob/openssl-3.5.4/LICENSE.txt)为 Apache-2.0，Windows 随包的 `licenses/Apache-2.0.txt` 收录 [Apache 官方许可原文](https://www.apache.org/licenses/LICENSE-2.0.txt)，与历史项目许可分开保存。

## MsQuic

Windows 使用 [Microsoft.Native.Quic.MsQuic.OpenSSL 2.6.4](https://www.nuget.org/packages/Microsoft.Native.Quic.MsQuic.OpenSSL/2.6.4)（MIT）。随应用分发的运行库重命名为 `dfw_msquic.dll`，原许可与依赖声明位于 `licenses/msquic/`。

## SQLite

`CSQLite` 是 SwiftPM 的 system library，链接 macOS 自带的 `libsqlite3`。Windows 核心静态编入 [SQLite 源码](native/windows/third_party/sqlite/sqlite3.c)，见 [CMake 构建配置](native/windows/CMakeLists.txt)。

## Windows 图片文字识别和手机扫码传输

- [TesseractOCR 5.5.8](https://www.nuget.org/packages/TesseractOCR/5.5.8)、[简体中文模型](https://www.nuget.org/packages/TesseractOCR.Languages.ChineseSimplified/1.0.0)和[英文模型](https://www.nuget.org/packages/TesseractOCR.Languages.English/1.0.0)采用 Apache-2.0。识别在本机运行，使用模型包提供的 `tessdata_fast` 数据。安装目录下的 `licenses` 保留上游 Tesseract 与 Leptonica 原生库许可。
- [QRCoder 1.9.0](https://www.nuget.org/packages/QRCoder/1.9.0) 在本机生成二维码，采用 MIT 许可证。© 2013–2025 Raffael Herrmann，© 2024–2025 Shane Krueger。许可原文随安装包分发在 `licenses/QRCoder.txt`。
- Windows 界面使用 Microsoft.WindowsAppSDK 1.8.260921001，运行时随应用自包含分发。公开包的 C++ 核心使用 MinGW-w64 工具链静态链接运行库。
- 局域网接收服务使用 [ASP.NET Core Kestrel](https://github.com/dotnet/aspnetcore)，由 Microsoft.AspNetCore.App 框架随 Windows 自包含发布包分发。

## 图标与图形

- `resources/icons/`：Lucide SVG，见该目录的 `LICENSE`（ISC）与 `README.md`，保留 Lucide／Feather 的原始署名。macOS 安装包提供 `LICENSE-LUCIDE`，Windows 安装包提供 `licenses/Lucide.txt`。Mac 还使用系统 SF Symbols。
- `resources/DeskFuse-icon.svg`、`deskfuse-status-icon.svg`、`dmg-background.svg`：项目维护的品牌与安装图形源，自有部分按项目 MITNC-1.1 分发；派生 PNG 和 ICNS 由 `scripts/generate-assets.sh` 生成，透明中心图可用 `scripts/export-center-icon.py` 单独导出。
- 鼠标设置使用项目绘制的[按键示意图](resources/mice/SOURCES.md)，两端使用项目绘制的[电脑图标](resources/windows-pc.svg)。Logitech 和设备型号用于识别兼容产品，商标归各自权利人所有。
- `resources/microphone/` 中的驱动安装与兼容脚本、`driver-identity.json` 由项目维护，用于本机虚拟麦克风组件的安装、修复与卸载。

## Apple 系统框架

SwiftUI、AppKit、Network（QUIC/TCP）、Security、Core Audio、Vision、ImageIO、Speech 与 libSystem 由 macOS 提供，应用不复制其二进制，只通过系统 API 使用。

## 参考项目

macOS 本机鼠标平滑滚动参考了 Caldis 及贡献者开发的 [Mos 4.4.1](https://github.com/Caldis/Mos/tree/4.4.1/Mos/ScrollCore) 的默认行为。上游采用 [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/)。DeskFuse 独立实现了滚轮曲线、刷新调度和事件投递，未引入 Mos 源文件。

[Deskflow](https://github.com/deskflow/deskflow)（GPL-2.0）与 BlueSync 仅作为交互行为研究背景；本项目不复制其代码或测试材料，也不因此改变自身许可。来源声明不能替代对实际引入代码的逐项审查。

[OpenLogi](https://github.com/AprilNEA/OpenLogi)（MIT/Apache-2.0，© AprilNEA）是 Logitech Options+ 的开源替代项目。DeskFuse 的鼠标 HID++ 支持参考了它的设备兼容列表和 feature 寻址方式（reprogrammable controls 0x1b04、UnifiedBattery 0x1004、SmartShift 0x2110），协议知识来自其公开代码里针对各 feature 的逆向说明；DeskFuse 使用自有 Swift/IOKit 实现，未复制其源码。

## 设计稿与历史素材

当前原生界面规范位于根目录 [DESIGN.md](DESIGN.md)。早期 v1 历史设计稿已从工作树移除并保留在 Git 历史中（其中曾参考的风景照来自 [Unsplash 图片源](https://images.unsplash.com/photo-1476514525535-07fb3b4ae5f1)，适用 [Unsplash License](https://unsplash.com/license)，不属于项目 MITNC-1.1 授权范围）。
