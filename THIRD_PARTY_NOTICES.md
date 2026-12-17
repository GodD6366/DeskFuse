# 第三方来源与许可

项目的双许可证仅适用于自有代码／文档；下列第三方材料按各自许可保留，不因放入本仓库而重新授权。

macOS 客户端使用 Swift 和系统框架，另链接仓库内固定版本的 libopus。Windows 客户端使用原生 C++ 核心与 WinUI 3，依赖声明见 `native/windows/ui/DeskFuse.Windows.csproj`。v1 的这些组件及其完整第三方声明保留在 `v1-mygo` 分支的同一文件名下，历史已发布安装包继续按其原有声明分发。

## libopus

- 上游 [opus-codec.org](https://opus-codec.org/) / [xiph/opus](https://github.com/xiph/opus) v1.5.2，BSD 3-Clause，许可证原文见 `third-party/opus/COPYING`。
- 源码固定存放在 `third-party/opus/opus-1.5.2/`，由根 `Package.swift` 的 `COpus` 目标静态编译进应用；`third-party/opus/PROVENANCE.md` 记录来源、归档 SHA-256 和唯一本地补丁，`PATCHES.md` 给出补丁 diff。
- `COpus/vendor` 是指向 `third-party/opus/opus-1.5.2` 的相对符号链接，避免把同一份源码复制两份。
- 校验固定源码：

```sh
cd third-party/opus && shasum -a 256 -c SHA256SUMS
```

## MsQuic

Windows 使用 [Microsoft.Native.Quic.MsQuic.OpenSSL 2.6.4](https://www.nuget.org/packages/Microsoft.Native.Quic.MsQuic.OpenSSL/2.6.4)（MIT）。随应用分发的运行库重命名为 `dfw_msquic.dll`，原许可与依赖声明位于 `licenses/msquic/`。

## Windows 麦克风共享

[Concentus 1.1.7](https://www.nuget.org/packages/Concentus/1.1.7) 用于 Opus 语音编解码，采用 [BSD 3-Clause 许可](https://github.com/lostromb/concentus/blob/0043b77835c7e9d75aacb426fdb39f4ce5c5cc89/LICENSE)。

```text
Copyright (c) by various holding parties, including (but not limited to):
Skype Limited, Xiph.Org Foundation, CSIRO, Microsoft Corporation,
Jean-Marc Valin, Gregory Maxwell, Mark Borgerding, Timothy B. Terriberry,
Logan Stromberg. All rights are reserved by their respective holders.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

* Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.

* Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

* Neither the name of Internet Society, IETF or IETF Trust, nor the
   names of specific contributors, may be used to endorse or promote
   products derived from this software without specific prior written
   permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

[NAudio.Wasapi](https://www.nuget.org/packages/NAudio.Wasapi/2.2.1)、[NAudio.WinMM](https://www.nuget.org/packages/NAudio.WinMM/2.2.1) 和 NAudio.Core 2.2.1 用于音频设备访问，采用 [MIT 许可](https://github.com/naudio/NAudio/blob/v2.2.1/license.txt)。

```text
Copyright 2020 Mark Heath

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## SQLite

`CSQLite` 是 SwiftPM 的 system library，链接 macOS 自带的 `libsqlite3`。项目的 SQLite 属于公有领域，不随应用复制二进制，也不修改系统库。

## Windows 图片文字识别和手机扫码传输

- [TesseractOCR 5.5.8](https://www.nuget.org/packages/TesseractOCR/5.5.8)、[简体中文模型](https://www.nuget.org/packages/TesseractOCR.Languages.ChineseSimplified/1.0.0)和[英文模型](https://www.nuget.org/packages/TesseractOCR.Languages.English/1.0.0)采用 Apache-2.0。识别在本机运行，使用模型包提供的 `tessdata_fast` 数据。安装目录下的 `licenses` 保留上游 Tesseract 与 Leptonica 原生库许可。
- [QRCoder 1.9.0](https://www.nuget.org/packages/QRCoder/1.9.0) 在本机生成二维码，采用 MIT 许可证。© 2013–2025 Raffael Herrmann，© 2024–2025 Shane Krueger。许可原文随安装包分发在 `licenses/QRCoder.txt`。
- 局域网接收服务使用 [ASP.NET Core Kestrel](https://github.com/dotnet/aspnetcore)，由 Microsoft.AspNetCore.App 框架随 Windows 自包含发布包分发。

## 图标与图形

- `resources/icons/`：Lucide SVG，见该目录的 `LICENSE`（ISC）与 `README.md`，保留 Lucide／Feather 的原始署名。原生界面其余控件使用系统 SF Symbols。
- `resources/DeskFuse-icon.svg`、`deskfuse-status-icon.svg`、`dmg-background.svg`、`macos_center_icon.svg`、`resources/mice/`：项目维护的品牌、安装与设备图形源，按项目双许可证分发；派生 PNG 和 ICNS 由 `scripts/generate-assets.sh` 生成，透明中心图可用 `scripts/export-center-icon.py` 单独导出。
- `resources/microphone/` 中的驱动安装与兼容脚本、`driver-identity.json` 由项目维护，用于本机虚拟麦克风组件的安装、修复与卸载。

## Apple 系统框架

SwiftUI、AppKit、Network（QUIC/TCP）、Security、Core Audio、Vision、ImageIO、Speech 与 libSystem 由 macOS 提供，应用不复制其二进制，只通过系统 API 使用。

## 参考项目

[Deskflow](https://github.com/deskflow/deskflow)（GPL-2.0）与 BlueSync 仅作为交互行为研究背景；本项目不复制其代码或测试材料，也不因此改变自身许可。来源声明不能替代对实际引入代码的逐项审查。

[OpenLogi](https://github.com/AprilNEA/OpenLogi)（MIT/Apache-2.0，© AprilNEA）是 Logitech Options+ 的开源替代项目。DeskFuse 的鼠标 HID++ 支持参考了它的设备兼容列表和 feature 寻址方式（reprogrammable controls 0x1b04、UnifiedBattery 0x1004、SmartShift 0x2110），协议知识来自其公开代码里针对各 feature 的逆向说明；DeskFuse 使用自有 Swift/IOKit 实现，未复制其源码。

## 设计稿与历史素材

当前原生界面规范位于根目录 [DESIGN.md](DESIGN.md)。早期 v1 历史设计稿已从工作树移除并保留在 Git 历史中（其中曾参考的风景照来自 [Unsplash 图片源](https://images.unsplash.com/photo-1476514525535-07fb3b4ae5f1)，适用 [Unsplash License](https://unsplash.com/license)，不属于项目双许可证）。
