# Windows 原生端实现（预览）

范围：与 v2 macOS 原生客户端直接互通的 Windows 进程内实现，包含剪贴板、键鼠共享、
远程控制与局域网传输。没有 Rust、Go、WebView 或服务进程。

## 已实现

| 模块 | 内容 | 验证方式 |
|---|---|---|
| 身份 | OpenSSL P-256 自签证书、SPKI SHA-256 DeviceId、私钥/证书持久化 | Swift `CertificatePin.validate` 接受生成的证书 |
| TLS | TLS 1.3、双向证书、仅自签 DeskFuse 证书、完整 pin、ALPN 精确校验 | 对真实 `DeskFuseCore` 的配对/主连接 |
| 配对 | Windows 发起、Mac 本地允许、PairingContext、pinned 新连接 Complete、主端口交换与持久信任 | 真实 Swift 配对节点，自动允许测试 |
| TCP 复用 | 12B 外层帧、OPEN/DATA/FIN/RESET/WINDOW_UPDATE、Control/InputControl/Motion 单例、窗口信用 | 单元测试 + 真实 Swift 端点 |
| 剪贴板 | Offer 不可变哈希、receipt、16KiB 分块、文本/PNG/HTML/RTF、大内容协商独立传输链路、Windows DIB↔PNG | Swift 端真实 Offer 与 Pull 往返；Win32 转换仅交叉编译 |
| 键鼠目标 | 显示器声明、租约/续约/释放、累计 Motion、可靠 Transition、按键释放、SendInput | Swift 控制器真实远端注入到 Windows target 状态机；Win32 注入仅交叉编译 |
| 键鼠控制 | 低级键盘/鼠标 Hook、本地抑制、累计位移、租约请求、Windows→Mac 输入包、`Ctrl+Alt+Esc` 紧急退出 | 真实 Swift target 校验线格式；Win32 Hook 仅交叉编译 |
| 远程控制 | Windows 与 Mac 普通桌面双向使用 DeskFuse 原生串流；Windows Host 使用 DXGI/GDI 采集桌面，使用 Windows Graphics Capture 采集单个应用窗口（实验性），共用 Media Foundation H.264 编码 | Windows 交叉构建通过；Windows 实机 View/输入验收待补 |
| 局域网传输 | 单文件与文件夹双向传输、独立传输链路和共享暂存抽屉 | 便携核心与 Swift 互操作，真实桌面拖放另验 |

Windows 端采用 C++23 原生核心（`dfw_native.dll`）+ WinUI 3 桌面界面（`native/windows/ui/`，无 WebView），
提供与 macOS 统一视觉语言的侧栏与六页结构（剪贴板历史、键鼠共享、远程控制、局域网传输、设备与设置）。
使用已保存的对端信息和局域网发现结果尝试连接。另有 `DeskFuseSelfTest.exe` 检查身份/证书、显示器、
剪贴板 WIC 转换和低级 Hook 安装，日志写入 `%APPDATA%\DeskFuse\deskfuse.log`。

## 真实证据与未验证边界

已在 macOS 上用真实 Swift `DeskFuseCore` 跑通：

- TLS 1.3 双向 pin 的配对流程、pinned Complete、主端口交换、双向 Ready；
- Capability 协商（heartbeat/clipboard/input）；
- macOS→Windows 与 Windows→macOS 的剪贴板 Offer/Pull/Chunk（文本）；
- Swift 作为控制器向 Windows target 发送 lease、enter、motion、transition、
  leave，Windows 端释放状态正确；
- Windows 作为控制器向 Swift target 发送 request、enter、motion、transition、
  leave，Swift `InputWireEnvelope` 与 `InputReceiver` 语义接受这些包。

自动化边界

- `test-windows-protocol.sh` 依次运行 C++ 单测与 Swift 对端的回环场景，包括多设备输入、收藏与列表、双向文件和目录传输、共享暂存抽屉。可信 macOS CI 在 Swift 测试结束后执行此入口。
- 便携端剪贴板由测试文件或模拟平台提供。图片发送回归检查指纹调用次数与接收字节。Windows WIC 解码、真实剪贴板操作和 WinUI 交互仍需在交互桌面验收。
- Windows x64 安装器和更新界面已有实现。打包、更新覆盖安装与 Authenticode 签名分别验证，不能互相代替。

仍需独立验证或尚未实现的能力

- Windows 实机的 WIC 图片转换、剪贴板写入、`SendInput`、低级 Hook、UIPI/管理员窗口、
  锁屏、RDP/多用户、防病毒/防火墙与签名安装验收（仓库提供 `DeskFuseSelfTest.exe`
  和人工清单，但尚未取得实机结果）；
- macOS 真实 App UI 的端到端（当前使用同核心的 headless Swift peer）；
- MsQuic 主动连接与 TCP 回退、mDNS 的多网卡实机验收，Windows Host 的 WGC 桌面采集替换、远程应用实机验收与虚拟显示器、音频、工作流；
- Windows 服务 + 用户 Session Agent 的 ADR-006 进程模型；当前是普通用户会话进程；
- Windows ARM64、自动启动及安装器代码签名。

`dfw` 单元测试只证明线格式和本地状态，不替代上表实机项。

## 构建与运行

```bash
# macOS 交叉编译环境（MinGW-w64、CMake、OpenSSL 源码构建）
native/windows/scripts/build-openssl-win.sh
native/windows/scripts/build-native-core.sh
# 核心产物
native/windows/build/windows-x64/libdfw_native.dll
native/windows/build/windows-x64/DeskFuseSelfTest.exe
```

协议回归在 macOS 上需要 Swift、CMake 3.25+ 及可被 CMake 找到的 OpenSSL。

```bash
native/windows/scripts/test-windows-protocol.sh
```

Windows 端首次运行写入 `%APPDATA%\DeskFuse`。可从 Windows 输入 Mac 的等待地址与端口发起配对，由 Mac 本地允许。Windows 还使用 UDP 局域网发现协助已知设备重连。发现结果只提供定位信息，连接仍须完成对端证书与会话校验。
