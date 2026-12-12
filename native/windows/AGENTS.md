# DeskFuse Windows 工程契约

本目录维护 DeskFuse 原生 Windows 客户端：C++23 协议/引擎/历史核心（`src/` → `dfw_native.dll`、`DeskFuseSelfTest.exe`）、C ABI 桥（`src/app/native_api.{h,cpp}` ↔ `ui/Native/NativeBridge.cs`）与 WinUI 3 桌面界面（`ui/DeskFuse.Windows.csproj` → 唯一 `DeskFuseWin.exe`）。

## Context Pointers

| 任务涉及 | 必读文档 |
| :--- | :--- |
| 视觉体系、布局与交互规范（令牌在 `ui/Theme/DFTokens.xaml`） | [DESIGN.md](../../DESIGN.md) |
| 线协议、输入状态机、QUIC/TCP 复用 | [docs/v2-native/PROTOCOL_SPEC.md](../../docs/v2-native/PROTOCOL_SPEC.md) |
| Windows 原生远程桌面 Host 架构与分期 | [docs/v2-native/ADR-008-windows-native-remote-desktop.md](../../docs/v2-native/ADR-008-windows-native-remote-desktop.md) |
| 当前实现边界与验证状态 | [docs/v2-native/WINDOWS_IMPLEMENTATION.md](../../docs/v2-native/WINDOWS_IMPLEMENTATION.md) |

## 单一界面源与禁止回退

- `DeskFuseWin.exe` 的唯一来源是 `ui/DeskFuse.Windows.csproj` 的 `dotnet publish` 输出；CMake 只编译 C++ 核心 DLL、自测程序和跨平台测试目标，不生成任何桌面可执行文件。
- 严禁恢复旧 Win32 外壳（已移除 `src/app/win32_main.cpp`、CMake `DeskFuseWin` target 与 `scripts/build-windows.sh`），严禁把 CMake 产出或旧便携 ZIP 复制到安装目录。
- `scripts/package-windows.ps1` 强制显式传入 `-NativeLibrary`，`ui/DeskFuse.Windows.csproj` 不设隐式默认 DLL 路径，避免静默拾取过期二进制。

## 构建与发布入口（按场景分流）

1. **Windows 本机开发 / 局域网安装（日常调试首选）**
   - 在仓库根目录执行 `scripts/build.sh`（仅构建到 `artifacts/v2-native/`）或 `scripts/build.sh --lan`（自动递增 build 号、停止旧进程、原子替换 `%LOCALAPPDATA%\Programs\DeskFuse` 并重启）。
   - 底层入口为 `interop/build-windows-native-app.py`（MSVC 编译 `dfw_native.dll` + `DeskFuseSelfTest.exe` + `dfw-tests` → `ctest` → `dotnet publish` WinUI 3 → 写入 `release.json`）。
   - 通过 OpenSSH 远程执行时追加 `--no-launch`（Session 0 无法启动 WinUI 窗口）。

2. **macOS 交叉编译核心 + Windows NSIS 安装包（Release CI 路径）**
   - macOS 侧先构建 MinGW OpenSSL 与核心 DLL：
     ```bash
     native/windows/scripts/build-openssl-win.sh 3.5.4
     native/windows/scripts/build-native-core.sh
     ```
     产物固定为 `native/windows/build/windows-x64/libdfw_native.dll` 与 `DeskFuseSelfTest.exe`。
   - Windows 侧将 `libdfw_native.dll` 传入打包脚本生成安装器：
     ```powershell
     .\native\windows\scripts\package-windows.ps1 `
       -ProjectRoot C:\src\DeskFuse `
       -ReleaseMetadata C:\src\DeskFuse\release.json `
       -NativeLibrary C:\artifacts\libdfw_native.dll `
       -OutputDirectory C:\artifacts\windows
     ```
     脚本会校验 `DeskFuseWin.exe`、`dfw_native.dll` 存在，执行 `scripts/test-native-library.ps1` 验证 DLL 独立加载，再打包 `DeskFuse-windows-x64-setup.exe`。

3. **仅校验 WinUI 编译（CI `windows-ui` job）**
   - 直接运行 `dotnet publish native/windows/ui/DeskFuse.Windows.csproj -c Release -r win-x64 --self-contained true -p:WindowsAppSDKSelfContained=true -p:Version=0.0.0 -o <out>`。
   - 不传 `-p:DeskFuseNativeLibrary` 时输出不含 `dfw_native.dll`，仅用于编译检查，不可安装或运行。

## 部署替换与运行期守卫

- **整包同批替换**：`%LOCALAPPDATA%\Programs\DeskFuse` 内的 `DeskFuseWin.exe`、`DeskFuseWin.dll`、WinUI 资源（`*.pri`、`Assets/`）和 `dfw_native.dll` 必须来自同一次 `dotnet publish` 与对应核心构建，禁止单文件混搭旧安装目录。
- **停进程与哈希核对**：替换前先退出旧 `DeskFuseWin.exe`（或直接走 `interop/build-windows-native-app.py` 的停止与原子替换逻辑）；替换后核对发布目录与安装目录中 `DeskFuseWin.exe`、`DeskFuseWin.dll`、`dfw_native.dll` 三个文件的 SHA-256 完全一致。
- **DLL 自包含加载**：`dfw_native.dll` 必须静态链接非系统依赖（MinGW 保持 `-static`，MSVC 静态链接 OpenSSL/CRT），并在 Windows 侧通过 `scripts/test-native-library.ps1`（`LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32`）。
- **配置与编码安全**：运行期数据位于 `%APPDATA%\DeskFuse\`（`peer.json`、`history\history.sqlite`、`deskfuse.log`）。在 Windows PowerShell 读写 `peer.json` 必须显式指定 UTF-8，防止中文设备名损坏；调试修改前先备份，且不得覆盖本机 `device` 身份字段。

## Session 0 约束与分级验证

- **Session 隔离**：OpenSSH 远端会话运行在 Session 0，仅用于编译、拷贝、哈希核对、`DeskFuseSelfTest.exe`、`test-native-library.ps1` 与日志读取；WinUI 3 窗口启动、交互验证与 UI Automation（`scripts/test-shelf-settings-ui.ps1`）必须在用户交互桌面（Session 1）执行。
- **改动对应验证**：
  - 改动 `src/`、协议或 `CMakeLists.txt`（macOS 可执行）：
    ```bash
    cmake -S native/windows -B native/windows/build/protocol -DCMAKE_BUILD_TYPE=Debug \
      && cmake --build native/windows/build/protocol -j --target dfw-tests deskfuse-devhost \
      && ctest --test-dir native/windows/build/protocol --output-on-failure
    ./native/windows/scripts/test-windows-protocol.sh
    ```
    涉及 Windows 平台代码、Media Foundation 或 C ABI 导出时，补充运行 `native/windows/scripts/build-native-core.sh`。
  - 改动构建脚本或打包约束：`python3 -m unittest scripts/tests/test_build_windows_native_app.py -v`。
  - 改动 `ui/`：在 Windows 上运行 `dotnet publish` 或 `scripts/build.sh`；窗口与交互改动必须在用户桌面 Session 1 实测。
- **双端同步**：协议帧、能力位、远程串流与输入语义变更必须与 macOS 端同步维护，不得只改单端。
- **验收口径**：CMake/CTest、协议互通、交叉编译或文件哈希通过，只能表述为对应层级验证通过，不得表述为 Windows UI 可用或双机实机验收通过；未在 Windows 真机运行的 UI/平台改动显式标注「未验证」。完整实机验收至少覆盖：新版 WinUI 3 侧栏界面正常启动无崩溃、主连接建立、目标功能端到端生效（远程桌面含画面/鼠标/滚轮/键盘/中文输入/关闭回收）、退出后进程与按键状态释放干净。
