# DeskFuse Windows（原生预览）

这是 DeskFuse v2 的原生 Windows 端第一版，目标是与 macOS 原生客户端直接互通，不依赖
Rust、Go 或 WebView。当前实现覆盖：

- P-256 自签身份、TLS 1.3 双向认证、完整 SPKI pin 校验、首次配对与持久信任。
- 基于 `deskfuse/2-tcp` 的 Control/InputControl/Motion 逻辑复用与心跳。
- 双向剪贴板与本地历史：文本、PNG（读 DIB 转 PNG，写 PNG 转 DIB/PNG）、HTML、RTF，支持分类筛选、搜索、收藏、自定义列表与空格大尺寸预览；单个跨设备同步 Offer 总大小不超过 1 MiB。
- 键鼠共享两个方向：
  - macOS 控制 Windows：声明显示器、租约、准可靠 Motion + 可靠 Transition，
    `SendInput` 键盘/鼠标注入，撤权时释放全部按键。
  - Windows 控制 macOS：低级键盘/鼠标 Hook 捕获并抑制本地输入，累计位移，
    请求 Mac 租约并发送输入；`Ctrl+Alt+Esc` 立即停止控制。
- 远程控制：Windows 与 Mac 的普通物理桌面均可走 DeskFuse 原生串流；Windows Host 使用桌面采集、Media Foundation H.264 编码和 SendInput，RDP 仅作为特殊权限场景 fallback。
- 局域网传输：与已配对 Mac 双向收发单个普通文件，支持直接拖拽文件发送；Windows 接收时选择保存位置，不覆盖已有文件。
- C++23 原生核心（`dfw_native.dll`）+ WinUI 3 桌面主界面（`native/windows/ui/`），对齐 macOS DeskFuse 视觉体系，不使用 WebView。

## 构建

要求 LLVM/GCC C++23、CMake 3.25+、OpenSSL 3.5（静态链接到 `dfw_native.dll` 和 `DeskFuseSelfTest.exe`）和 MinGW-w64
或 MSVC。macOS 上交叉编译 x64 的步骤：

```bash
native/windows/scripts/build-openssl-win.sh
native/windows/scripts/build-native-core.sh
```

产物：`native/windows/build/windows-x64/libdfw_native.dll` 与
`native/windows/build/windows-x64/DeskFuseSelfTest.exe`。C++ 核心构建不再生成桌面 UI。
这是在 macOS 上交叉编译出的协议与系统能力核心，用于排查协议问题；桌面 UI 只由下一节的 WinUI 3
发布流程生成。当前没有 Authenticode 签名，也没有 ARM64 包。

Windows 剪贴板历史使用内置 SQLite 数据库，文件位于 %APPDATA%\\DeskFuse\\history\\history.sqlite。
旧版本的 index.json 会在首次启动时导入一次，此后不再写入 JSON 索引；大内容仍保存在同目录的
blobs 文件夹中。

### WinUI 3 客户端与安装包

正式发布的 Windows 应用由 WinUI 3 工程（`native/windows/ui/`）构建，需要在 Windows 上执行：

```powershell
# 先将 native/windows/build/windows-x64/libdfw_native.dll 拷到 Windows，再执行：
.\native\windows\scripts\package-windows.ps1 `
    -ProjectRoot . `
    -ReleaseMetadata .\release.json `
    -NativeLibrary C:\path\to\dfw_native.dll `
    -OutputDirectory dist\windows
```

脚本先 `dotnet publish` 生成自包含应用目录，再用 NSIS（`native/windows/installer/DeskFuse.nsi`）
打成按用户目录安装的 `DeskFuse-windows-x64-setup.exe`（装到
`%LOCALAPPDATA%\Programs\DeskFuse`，不需要管理员权限，卸载保留 `%APPDATA%\DeskFuse`），
并写出 `.manifest.json` 与 `.sha256`。安装包未做 Authenticode 签名，首次运行会出现
SmartScreen「未知发布者」，需要选「更多信息 → 仍要运行」。

本机协议回归（macOS 上运行，不需要 Windows）：

```bash
native/windows/scripts/test-windows-protocol.sh
```

## 使用

0. 首次在 Windows 上排查环境时，先运行 `DeskFuseSelfTest.exe`。它会检查身份/证书、
   显示器枚举、剪贴板文本/PNG 转换和低级 Hook 安装，并输出 `SELFTEST PASS/FAIL`；
   它会临时改写剪贴板后尽量恢复，建议在空剪贴板上执行。日志写入
   `%APPDATA%\DeskFuse\deskfuse.log`。
1. 在 Windows 安装并运行 `package-windows.ps1` 生成的 WinUI 3 `DeskFuseWin.exe`，允许 Windows 防火墙的“专用网络”访问。
2. 在 Mac 的 DeskFuse v2「设备」窗口点「添加电脑」，记下本机等待地址和配对端口。
3. 在 Windows 填入 IP 与配对端口，点「配对」；在 Mac 弹窗允许。
4. 配对完成后点「连接上次会话」。Windows 会记住 Mac 的主连接端口。
5. 剪贴板中勾选「同步文本与图片」后，复制文本/图片会在两端自动同步，Windows 端接收后直接写入本机剪贴板。
6. 要让 Mac 控制 Windows，勾选「允许 Mac 使用本机键鼠」，然后在 Mac 设备页开始共享。
7. 要把本机键鼠共享给 Mac，先在 Mac 对这台 Windows 设备开放输入，再点击「共享到 Mac」或按
   `Ctrl+Alt+F11`；控制期间按 `Ctrl+Alt+Esc` 立即退出。Windows 控制期间会抑制本机
   键鼠，这是有意行为。
8. 在「远程控制」点击「打开 Mac 桌面」。若 Mac 拒绝或无画面，检查 Mac 是否允许该设备访问，以及 DeskFuse 的屏幕录制与辅助功能权限。
9. 在「局域网传输」点击「发送文件…」选择文件。从 Mac 收到文件时点击「接收并保存…」，或选择拒绝。
10. 应用启动时会用上次保存的主端口自动尝试一次连接；失败后点「连接上次会话」，或
   在「主端口」填入 Mac 当前端口。

## 实机验收清单

建议按顺序执行，并把 `%APPDATA%\DeskFuse\deskfuse.log` 一并反馈：

1. `DeskFuseSelfTest.exe` 输出 `SELFTEST PASS`。
2. 配对成功，窗口显示“已连接”。
3. Windows 复制文本 → Mac 剪贴板历史出现同样文字；Mac 复制文本 → Windows 可直接粘贴。
4. 两端各复制一张图片，确认对方可粘贴为图片而不是路径或空白。
5. Mac 设备页开始控制 Windows：移动、单击、双击、右键、滚轮、组合键、中文输入；
   停止控制后 Windows 本机键鼠应立即恢复。
6. Windows 点「共享到 Mac」：同样的鼠标/键盘动作在 Mac 生效；`Ctrl+Alt+Esc` 后
   Windows 本机键鼠立即恢复，Mac 侧不残留按键。
7. 拔网线/关闭 Wi-Fi 后恢复：Windows 不卡住，Mac 不残留按键；重新连接后剪贴板仍工作。
8. 在 Windows 打开 Mac 桌面，确认画面、点击、滚轮和键盘有效；关闭后剪贴板与键鼠共享仍可用。
9. 两端分别发送一个大于 16 KiB 的文件，验证字节一致、重名不覆盖、拒收或断线不会留下半成品。

## 已知边界

- 只实现 TCP 传输；QUIC 主线、mDNS 发现、多个 peer、音频、工作流和
  自动更新尚未接入。首次配对后如果 Mac 主连接端口变化，可在窗口的「主端口」填入 Mac 当前等待端口。
- Windows 端是普通用户会话进程，不是 Session 0 服务 + Agent；锁屏、UAC 安全桌面、
  管理员窗口（UIPI）和跨用户/RDP 隔离未实现。远程控制只适用于同一用户会话的普通桌面。
- 剪贴板为主动快照，不使用 `WM_RENDERFORMAT` 延迟渲染；超过 1 MiB 的内容不会发送。
- Windows 与 Mac 的普通桌面均使用 DeskFuse 的独立 Remote View 串流；Mac 连接 Windows 时不再要求开启 RDP。RDP 仅在原生串流不可用、需要特殊权限或进入未支持的安全桌面场景时作为 fallback。Windows 端当前不提供虚拟显示器。
- Windows 远程应用（实验性）使用 Windows Graphics Capture 采集单个窗口。配对后在「远程控制 → 远程应用」选择已打开的应用或开始菜单中的本地无参数 EXE 快捷方式。应用仍显示在被控机当前桌面，一次共享一个窗口。目标窗口被遮挡时无法点击被挡住的部分，键盘输入需要该窗口位于前台。关闭、隐藏或最小化会结束采集，采集失败不会改传整个桌面。
- 反馈问题时在 Windows「设置 → 诊断日志」导出压缩包；包含引擎日志，不包含剪贴板数据库或设备密钥。
- 文件传输不包含文件夹、剪贴板文件或断点续传。
- 控制器只把本地捕获发送到 Mac；不支持边角切换、拖放、HID++ 或鼠标配置同步。
- 未签名、未公证。Windows SmartScreen 可能提示；当前不提供自动启动，安装包为未签名 NSIS 安装器。
- 实机 Windows 的桌面采集、Media Foundation 编码、WIC、剪贴板、SendInput、低级 Hook、UIPI 和防火墙矩阵仍需验证；
  当前的自动化证据只有 macOS 上对真实 Swift 核心的 TCP 互通和交叉编译。

## 代码结构

```text
src/common/     字节、JSON、SHA-256、P-256 身份、OpenSSL TLS
third_party/    固定版本的 SQLite 与 OpenSSL 构建输入
src/protocol/   配对/控制/输入/剪贴板线格式、TCP 逻辑复用
src/app/        Engine 状态机、C ABI 桥、远程桌面 Host/View、devhost
src/platform/   Platform 抽象、Win32 剪贴板/WIC/SendInput/低级 Hook、开发后端
ui/             WinUI 3 桌面主界面（唯一 DeskFuseWin.exe 来源）
tests/          线格式与复用单元测试
interop/        与真实 Swift 核心的互通脚本（待补）
```
