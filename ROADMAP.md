# DeskFuse 路线图 · Roadmap

当前目标是让第一次安装的人顺利连上第二台电脑。macOS 是主平台，Windows 11 x64 处于 Beta。以下是工作方向，实际交付以[发行记录](CHANGELOG.md)为准。

## 近期

- 用公开安装包验证全新安装、授权、配对和第一次跨屏，覆盖 Apple 芯片、Intel Mac 与 Windows 11 x64。
- 核对双向文本、图片、文件和断线重连。补齐权限拒绝、设备离线、屏幕排列错误时的恢复说明。
- 改善 Windows 安装信任体验，推进 Authenticode 签名。签名就绪前保留 Beta 与未知发布者说明。
- 根据使用反馈完善英文指引与无障碍操作。Linux 客户端和公网中继暂不列入本轮交付。

## 第一次贡献可以做什么？

先在[讨论区](https://github.com/GodD6366/DeskFuse/discussions)说明准备处理的条目和测试环境，避免重复工作。提交前阅读[贡献指南](CONTRIBUTING.md)。

| 任务 | 完成条件 |
| --- | --- |
| 补充 Intel Mac 安装示例 | 在帮助页给出实际版本、芯片识别与首次启动步骤，截图使用中性设备名 |
| 为屏幕排列增加示意图 | 展示左右、上下和仅部分边缘相邻的三种布局，提供文字替代说明 |
| 补充 Windows 接收文件示例 | 记录从 Mac 发出一个测试文件到 Windows 确认、保存和找到文件的步骤 |
| 增加访客网络排查示例 | 分别列出设备发现失败和手动连接失败时可检查的网络条件，保留防火墙保护 |
| 完善英文隐私文档 | 把英文摘要扩展到逐项覆盖中文说明，核对敏感同步、手机 HTTP 和数据清理 |
| 为问题模板补充英文指引 | 覆盖双端版本、复现方向、预期与实际结果以及附件脱敏，保留中文说明 |

## English

Our priority is a reliable first connection on macOS and Windows 11 x64 beta. Next up are clean installs, reconnects, bidirectional clipboard and file tests, Windows signing and accessibility. New contributors can help with English privacy documentation, bilingual issue templates, network troubleshooting and display layout examples. Please [discuss your idea](https://github.com/GodD6366/DeskFuse/discussions) before starting.
