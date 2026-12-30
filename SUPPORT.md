# DeskFuse 使用帮助

[下载](https://deskfuse.godd.cc/#download) · [使用讨论](https://github.com/GodD6366/DeskFuse/discussions) · [错误与建议](https://github.com/GodD6366/DeskFuse/issues/new/choose) · [私密漏洞反馈](SECURITY.md) · [English](#english)

## 安装时如何核对文件？

在[同一版本的发行页](https://github.com/GodD6366/DeskFuse/releases)下载对应架构的安装包和 `SHA256SUMS`，在下载目录打开终端。将输出与清单中**完整文件名相同**的那一行逐位比对。

macOS 在终端输入 `shasum -a 256 `，保留末尾空格，把下载的 zip 拖到终端后回车。Apple 芯片选 arm64，Intel 选 x86_64。使用 Homebrew 安装的版本通过 `brew update && brew upgrade --cask deskfuse` 更新。

Windows 11 x64 在 PowerShell 运行以下命令。

```powershell
Get-FileHash -Algorithm SHA256 -LiteralPath .\DeskFuse-windows-x64-setup.exe
```

Windows Beta 安装器未签名。文件哈希一致无法证明发布者身份。来源不明、哈希不同或不确定提示含义时停止安装，保留系统保护。

## 连接和操作

| 现象 | 先试什么 |
| --- | --- |
| 找不到对方 | 两端打开相同版本，检查局域网权限和防火墙的应用规则。访客 Wi-Fi 可能隔离设备。可在设备页尝试手动地址配对。 |
| 已连接但鼠标过不去 | 检查键鼠共享开关、主控设备、Mac 辅助功能权限和屏幕排列，从实际相邻的一段边缘移出。 |
| 粘贴没反应 | 先用普通文本在两个文本编辑器间测试，再逐项尝试图片、文件。记录复制方向与来源应用，勿用真实密码做测试。 |
| 对方找不到文件 | 主动发送时检查对端接收提示及下载位置。Finder 复制的文件需在目标文件夹粘贴。 |
| 想停止共享 | 关闭相应功能，需要撤销信任时在设备页解除配对。请在各成员上分别检查。见[隐私说明](PRIVACY.md)。 |

## 如何得到帮助？

用法问题请到 Discussions。可稳定复现的错误请提交 Issue，写明两端版本、系统与芯片、操作方向、期望与实际结果。附图前遮住设备名、IP、剪贴板、路径、二维码和账号。不要附完整数据目录。遵守[社区行为准则](CODE_OF_CONDUCT.md)。

## English

Match your download against the entry with the exact same name in the same release's `SHA256SUMS`. On macOS run `shasum -a 256` followed by the zip path. On Windows use the PowerShell command above. The Windows beta installer is unsigned. If unsure, stop.

Check that both devices use the same release and LAN, then check local network access, keyboard and mouse sharing, screen layout and Accessibility. Test with plain text. Ask in [Discussions](https://github.com/GodD6366/DeskFuse/discussions) or [file a bug](https://github.com/GodD6366/DeskFuse/issues/new/choose) with both versions, operating systems, direction and reproduction steps. Redact private data. [Report security issues privately](SECURITY.md).
