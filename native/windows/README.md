# DeskFuse Windows（原生预览）

这是 DeskFuse v2 的原生 Windows 端第一版，目标是与 macOS 原生客户端直接互通，不依赖
Rust、Go 或 WebView。当前实现覆盖：

- P-256 自签身份、TLS 1.3 双向认证、完整 SPKI pin 校验、首次配对与持久信任。
- 基于 `deskfuse/2-tcp` 的 Control/InputControl/Motion 逻辑复用与心跳。
- 双向剪贴板：文本、PNG（读 DIB 转 PNG，写 PNG 转 DIB/PNG）、HTML、RTF，单个
  Offer 总大小不超过 1 MiB。
- 键鼠共享两个方向：
  - macOS 控制 Windows：声明显示器、租约、准可靠 Motion + 可靠 Transition，
    `SendInput` 键盘/鼠标注入，撤权时释放全部按键。
  - Windows 控制 macOS：低级键盘/鼠标 Hook 捕获并抑制本地输入，累计位移，
    请求 Mac 租约并发送输入；`Ctrl+Alt+Esc` 立即停止控制。
- 单用户会话内的 Win32 原生窗口；不使用服务、驱动或 WebView。

## 构建

要求 LLVM/GCC C++23、CMake 3.25+、OpenSSL 3.5（静态链接到 exe）和 MinGW-w64
或 MSVC。macOS 上交叉编译 x64 的步骤：

```bash
native/windows/scripts/build-openssl-win.sh
native/windows/scripts/build-windows.sh
```

产物：`native/windows/artifacts/DeskFuse-Windows-x64.zip`，内含 `DeskFuseWin.exe` 与
`DeskFuseSelfTest.exe`。exe 为静态链接，除 Windows 系统 DLL 和 UCRT 外不需要额外运行时。
当前没有签名、安装器和 ARM64 包。

本机协议回归（macOS 上运行，不需要 Windows）：

```bash
native/windows/scripts/test-windows-protocol.sh
```

## 使用

0. 首次在 Windows 上排查环境时，先运行 `DeskFuseSelfTest.exe`。它会检查身份/证书、
   显示器枚举、剪贴板文本/PNG 转换和低级 Hook 安装，并输出 `SELFTEST PASS/FAIL`；
   它会临时改写剪贴板后尽量恢复，建议在空剪贴板上执行。日志写入
   `%APPDATA%\DeskFuse\deskfuse.log`。
1. 在 Windows 运行 `DeskFuseWin.exe`，允许 Windows 防火墙的“专用网络”访问。
2. 在 Mac 的 DeskFuse v2「设备」窗口点「添加电脑」，记下本机等待地址和配对端口。
3. 在 Windows 填入 IP 与配对端口，点「配对」；在 Mac 弹窗允许。
4. 配对完成后点「连接上次会话」。Windows 会记住 Mac 的主连接端口。
5. 勾选「同步剪贴板」后，复制文本/图片会在两端自动同步（Windows 端接收后直接写入本机剪贴板）。
6. 要让 Mac 控制 Windows，勾选「允许远程键鼠控制」，然后在 Mac 设备页开始控制。
7. 要控制 Mac，先保证 Mac 对这台 Windows 设备开放输入，再点「控制 Mac」或按
   `Ctrl+Alt+F11`；控制期间按 `Ctrl+Alt+Esc` 立即退出。Windows 控制期间会抑制本机
   键鼠，这是有意行为。
8. 应用启动时会用上次保存的主端口自动尝试一次连接；失败后点「连接上次会话」，或
   在「主端口」填入 Mac 当前端口。

## 实机验收清单

建议按顺序执行，并把 `%APPDATA%\DeskFuse\deskfuse.log` 一并反馈：

1. `DeskFuseSelfTest.exe` 输出 `SELFTEST PASS`。
2. 配对成功，窗口显示“已连接”。
3. Windows 复制文本 → Mac 剪贴板历史出现同样文字；Mac 复制文本 → Windows 可直接粘贴。
4. 两端各复制一张图片，确认对方可粘贴为图片而不是路径或空白。
5. Mac 设备页开始控制 Windows：移动、单击、双击、右键、滚轮、组合键、中文输入；
   停止控制后 Windows 本机键鼠应立即恢复。
6. Windows 点「控制 Mac」：同样的鼠标/键盘动作在 Mac 生效；`Ctrl+Alt+Esc` 后
   Windows 本机键鼠立即恢复，Mac 侧不残留按键。
7. 拔网线/关闭 Wi-Fi 后恢复：Windows 不卡住，Mac 不残留按键；重新连接后剪贴板仍工作。

## 已知边界

- 只实现 TCP 传输；QUIC 主线、mDNS 发现、多个 peer、文件传输、音频、工作流和
  自动更新尚未接入。首次配对后如果 Mac 主连接端口变化，可在窗口的「主端口」填入 Mac 当前等待端口。
- Windows 端是普通用户会话进程，不是 Session 0 服务 + Agent；锁屏、UAC 安全桌面、
  管理员窗口（UIPI）和跨用户/RDP 隔离未实现。远程控制只适用于同一用户会话的普通桌面。
- 剪贴板为主动快照，不使用 `WM_RENDERFORMAT` 延迟渲染；超过 1 MiB 的内容不会发送。
- 控制器只把本地捕获发送到 Mac；不支持边角切换、拖放、HID++ 或鼠标配置同步。
- 未签名、未公证。Windows SmartScreen 可能提示；当前不提供安装器或自动启动。
- 实机 Windows 的 WIC、剪贴板、SendInput、低级 Hook、UIPI 和防火墙矩阵仍需验证；
  当前的自动化证据只有 macOS 上对真实 Swift 核心的 TCP 互通和交叉编译。

## 代码结构

```text
src/common/     字节、JSON、SHA-256、P-256 身份、OpenSSL TLS
src/protocol/   配对/控制/输入/剪贴板线格式、TCP 逻辑复用
src/app/        Engine 状态机、devhost、Win32 窗口
src/platform/   Platform 抽象、Win32 剪贴板/WIC/SendInput/低级 Hook、开发后端
tests/          线格式与复用单元测试
interop/        与真实 Swift 核心的互通脚本（待补）
```
