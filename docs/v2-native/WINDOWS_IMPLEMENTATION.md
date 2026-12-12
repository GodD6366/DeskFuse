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
| 剪贴板 | Offer 不可变哈希、receipt、16KiB 分块、文本/PNG/HTML/RTF、≤1MiB、Windows DIB↔PNG | Swift 端真实 Offer 与 Pull 往返；Win32 转换仅交叉编译 |
| 键鼠目标 | 显示器声明、租约/续约/释放、累计 Motion、可靠 Transition、按键释放、SendInput | Swift 控制器真实远端注入到 Windows target 状态机；Win32 注入仅交叉编译 |
| 键鼠控制 | 低级键盘/鼠标 Hook、本地抑制、累计位移、租约请求、Windows→Mac 输入包、`Ctrl+Alt+Esc` 紧急退出 | 真实 Swift target 校验线格式；Win32 Hook 仅交叉编译 |

| 远程控制 | Windows 与 Mac 普通桌面双向使用 DeskFuse 原生串流；Windows Host 当前为 GDI 桌面采集 + Media Foundation H.264 编码，RDP 仅作 fallback | Windows 交叉构建通过；Windows 实机 View/输入验收待补 |
| 局域网传输 | 单个普通文件双向收发，复用 TCP Data Stream，Windows 接收时显式选择保存位置 | 文件协议测试；双设备验收待补 |

Windows 端采用 C++23 原生核心（`dfw_native.dll`）+ WinUI 3 桌面界面（`native/windows/ui/`，无 WebView），
提供与 macOS 统一视觉语言的侧栏与六页结构（剪贴板历史、键鼠共享、远程控制、局域网传输、设备与设置）。
启动时使用已保存主端口自动尝试一次连接。另有 `DeskFuseSelfTest.exe` 检查身份/证书、显示器、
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

没有完成：

- Windows 实机的 WIC 图片转换、剪贴板写入、`SendInput`、低级 Hook、UIPI/管理员窗口、
  锁屏、RDP/多用户、防病毒/防火墙与签名安装验收（仓库提供 `DeskFuseSelfTest.exe`
  和人工清单，但尚未取得实机结果）；
- macOS 真实 App UI 的端到端（当前使用同核心的 headless Swift peer）；
- QUIC、mDNS 发现、多个 peer、Windows Host 的 WGC 采集替换、Windows RemoteApp 与虚拟显示器、文件夹、音频、工作流、自动更新；
- Windows 服务 + 用户 Session Agent 的 ADR-006 进程模型；当前是普通用户会话进程；
- Windows ARM64、自动启动、安装器和代码签名。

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

协议回归（macOS，无需 Windows）：

```bash
native/windows/scripts/test-windows-protocol.sh
```

Windows 端首次运行写入 `%APPDATA%\DeskFuse`。配对由 Windows 发起：Mac 的
「设备 → 添加电脑」会显示等待地址与端口；Windows 输入后由 Mac 本地弹窗允许。
之后的“连接上次会话”使用配对时由 Mac 交换的主连接端口。若 Mac 主端口改变，
需要重新查看端口；当前未接 mDNS。

## 后续

1. 在 Windows 实机验证 WIC、剪贴板、SendInput、Hook 与 UIPI/锁屏边界，补齐证据。
2. 主端口变化时的自动发现（DNS-SD）与自动重连；已有手动主端口入口。
3. 按 ADR-006 拆分 Session 0 服务与用户 Session Agent，完成 IPC 身份/epoch/ACL。
4. QUIC、多 peer、签名安装器与 ARM64。
