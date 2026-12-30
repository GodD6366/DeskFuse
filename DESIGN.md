# DeskFuse 设计系统与界面契约

本文是 DeskFuse（macOS 14+ 原生 Swift 6 + SwiftUI/AppKit 客户端）唯一的界面与交互真相源。新增或修改任何 `DeskFuseApp/` 视图代码前先对照本文；产品官网的独立视觉规范见 [web/DESIGN.md](web/DESIGN.md)。

## 1. 核心原则

以「普通用户三分钟内连上第二台电脑并用起来」为唯一评判标准：

1. **不用想就会用**：每个页面一眼回答「这是哪里、能做什么、下一步点哪」。直接操作优先于表单（点屏幕、鼠标热点、能力卡片或步骤节点），不发明多余开关。
2. **出错不迷惑**：可操作错误常驻直到处理或显式关闭，讲清「发生了什么 + 现在能做什么」；原始诊断文本留在「复制详情 / 反馈问题」，且严格脱敏（不含剪贴板正文、设备私钥、身份或明文凭据）。
3. **不虚构能力**：没有后端支持的能力不放死按钮；打开窗口不自动启动剪贴板采集、输入捕获、音频或网络监听，每次权限与连接方向均显式触发。
4. **随时能反馈**：主窗口侧栏底部、菜单栏面板、安装窗口、错误提示和设置「关于」页的反馈入口一步可达。

## 2. 窗口壳层与信息架构

- **单主窗口**：由 `MainWindowController` 统一持有，侧栏导航和快捷键仅切页，不弹独立功能窗口。
- **窗口尺寸**：默认 `1180 × 820 pt`，最小 `1000 × 660 pt`。所有分栏页面必须适配最小尺寸，空间不足时折叠侧栏或切换紧凑布局，禁止裁切。
- **顶栏与去重**：212 pt 固定宽侧栏 + 44 pt 顶栏面包屑（`DFTopBar` 统一呈现 `分组 / 页面`）。**主内容区顶部禁止重复与当前页面同名的大号标题**（如 `DFType.display` / `DFType.pageTitle`），直接进入首块业务内容。

侧栏结构（以 [MainWindow.swift](DeskFuseApp/MainWindow.swift) 为准）：

```text
DeskFuse
 ├ 基础
 │  ├ 剪贴板          clipboard
 │  ├ 键鼠共享        input
 │  └ 局域网传输      files
 ├ 高级
 │  ├ 麦克风共享      microphone
 │  ├ 鼠标按键 Beta   mouse
 │  ├ 远程桌面        remoteDesktop
 │  ├ 远程应用        remoteApplications
 │  ├ 工作流          workflows
 │  └ AI 集成         ai
 ├ 配置
 │  └ 设备            devices
 └ 设置               settings（通用 / 权限 / 关于）
底部：整体健康指示（点击展开问题清单与修复动作）+ 帮助菜单
```

## 3. 材质层级与设计令牌

**唯一令牌源**：[DFTokens.swift](DeskFuseApp/DesignSystem/DFTokens.swift)，共享原语位于 [DFComponents.swift](DeskFuseApp/DesignSystem/DFComponents.swift)、[DFButtons.swift](DeskFuseApp/DesignSystem/DFButtons.swift) 与 [DFGlassPanel.swift](DeskFuseApp/DesignSystem/DFGlassPanel.swift)。

### 四层材质模型（Liquid Glass + 实体阅读面）

| 层级 | 修饰器 / 容器 | 规则 |
| :--- | :--- | :--- |
| 整窗外框与侧栏 | `MainWindowController` + `dfGlassWindowChrome()` | macOS 26+ 使用 AppKit 原生 `NSGlassEffectView` + 轻垫层；macOS 14–15 降级为 `NSVisualEffectView(.sidebar)`；开启「降低透明度」退回不透明侧栏色。 |
| 主内容舞台 | `dfGlassStageSheet()` | **实体纯净底板**（不透窗后杂色画面），保证文字与表格清晰度；连续圆角 `DFRadius.glassInner`（18 pt）+ 极细描边。 |
| 内容卡片（柔雾瓷块） | `dfGlassBlock()` / `dfCard()` | 浅色高明度白块、深色深雾块 + 细腻镜面边；选中态使用系统强调色描边与柔和光晕，**不靠放大字号表达选中**。 |
| 顶层悬浮胶囊 / 浮层 | `dfGlassPill()` / `dfGlassFloatingSurface()` / `DFGlassPanelChrome` | macOS 26+ 使用原生 `.glassEffect`（或 `NSGlassEffectView`）；macOS 14–15 降级 `.regularMaterial`；降低透明度退回 `DFPalette.elevated`。 |

**悬浮玻璃的手感**：让浮层像一只浮在桌面上的薄玻璃托盘：背景在外缘呈现轻微折射与色散，图标和文字保持清晰。优先让系统材质响应真实背景，不用整片磨砂、霓虹描边或层层套玻璃模拟厚度。交互跟手、有阻尼，松手后短促落定；开启「减弱动态效果」时不做弹跳，开启「降低透明度」时优先保证可读性。

### 关键令牌速查

| 维度 | 约定 |
| :--- | :--- |
| 字号（`DFType`） | `title` 15 semibold、`section` 12.5 semibold、`body` 13、`detail` 12、`caption` 11、`tiny` 10、`metric` 24 / `heroMetric` 40（均带 `.monospacedDigit()`）、`mono` 11.5、`keycap` 12 rounded。 |
| 圆角（`DFRadius`） | 细条 4、徽标 6、控件 8、行 9、卡片 12、浮层/瓷块 16、舞台内圆角 18、浮窗外壳 24。 |
| 间距（`DFSpace`） | 2 / 4 / 8 / 12 / 16 / 24 / 32 / 48；页内边距 `DFMetrics.pageInset`（20），表单最大宽 `DFMetrics.formMaxWidth`（720）。 |
| 颜色（`DFPalette` / `DFTone`） | 强调色 `DFPalette.accent`（浅色 `#3276F3` / 深色 `#5C96FF`）；语义色 `success` / `warning` / `danger` / `beta`；链路连线、延迟标签与信号格一律按延迟分级着色：`success` 绿 / `caution` 黄 / `danger` 红，介质（雷电/有线/Wi-Fi）只用图标和线型区分，不用颜色。 |
| 控件与行高（`DFMetrics`） | 常规控件 32 pt、紧凑 26 pt、图标按钮 28 pt、普通行 34 pt、卡片行 48 pt。 |
| 动效（`DFMotion`） | `snappy`（0.24s 弹簧）用于交互反馈、`settle`（0.38s）用于状态落定、`page`（0.18s easeOut）用于切页；所有动效通过 `withMotion` 包装，开启「减弱动态效果」自动跳过。 |

### 自动守卫（CI 强制拦截）

[scripts/check-ui-tokens.sh](scripts/check-ui-tokens.sh) 禁止在 `DeskFuseApp/DesignSystem/` 之外出现：
- `.font(.system(size: ...))` 或 `.font(.caption/.body/.headline/...)`（一律改用 `DFType`）
- `cornerRadius: <数字>`（一律改用 `DFRadius`）
- `Color.red` / `.orange` / `.blue` / `.gray` 等非语义调色（一律改用 `DFPalette` / `DFTone`）
- `.borderedProminent`（改用 `.df(.primary)`）、`Color.accentColor`（改用 `DFPalette.accent`）、已废弃的 `.foregroundColor(`（改用 `.foregroundStyle`）
- **任何位置的 `.help(` 或 `.accessibilityHint(`**：当前 macOS 构建下 SwiftUI tooltip 桥接在命中测试时会崩溃；纯图标按钮统一使用 `.accessibilityLabel` 或可见说明文字。

单行确需豁免（如色板结构体字段）时在行尾标注 `// ui-tokens: allow <原因>`。

## 4. 页面与核心领域约定

- **剪贴板**：三栏布局（分类/列表 196 pt、历史 330/360 pt、预览自适应），支持列表与瀑布流，主窗口和悬浮窗均可拖动单条内容调整顺序，勾选粘贴顺序独立保留；窄窗折叠左栏为筛选菜单。搜索框自动承接初始键盘焦点。同步开关只在页头一处；「复制」是主动作且不修改原条目；OCR 仅显式触发并保留未识别/无文字/部分结果/失败态。
- **剪贴板历史预览（主窗口空格、眼睛按钮、格式菜单与悬浮窗）**：由对应应用窗口直接持有预览条目（禁止使用进程级 `QLPreviewPanel`，由 `scripts/tests/test_history_preview_ownership.py` 守卫）。普通内容居中大尺寸显示；图片按原比例撑满内容区，不裁切、不留侧栏，保留实况文本划选和复制。
- **键鼠共享**：点阵画布承载真实显示器缩略图与拖拽排布、主控/接收显式控制、参与者列表，以及分开的「辅助功能」与「输入监控」权限行。本机接收与源端控制互斥；显示拓扑变更立即撤权停会，不静默续接拖动。
- **局域网传输**：发送区（拖放/选文件 + 选设备）+ 不可变快照说明 + 传输队列（接收确认、取消、重试、清理）+ 手机扫码局域网快传。主动发送的文件落盘到对端「下载」，不覆盖剪贴板。
- **麦克风共享**：接收端 / 提供端分段切换 + 双方 Mac 硬件底座（`DeviceProductIconView`）+ 实时声压电平舞台；驱动安装、修复、卸载与系统路径收进底部维护弹层，不占主画布。
- **鼠标按键（Beta）**：点阵舞台展示 G502 / MX Master 实拍图（侧面/顶部）及通用鼠标俯视示意图、细线引出浮标卡片、按 App 配置文件切换器，以及底部悬浮胶囊控制栏（视角、DPI、SmartShift、同步）。
- **远程桌面 & 远程应用**：按设备切换远端桌面或单应用窗口，硬件编解码承载画面并将键鼠/滚轮/系统快捷键作用于远端 Mac；分辨率、编码、帧率与诊断细节收进窗口次级菜单。
- **工作流**：列表 + 步骤流水线 + 执行面板；自动规则采用 `触发 → 条件 → 动作` 结构。空库只展示一个全宽 `DFEmptyState`。
- **AI 集成**：提供本地 `deskfuse` CLI / Skill 安装状态、能力一览与调用活动时间线。
- **设备与配对**：
  - 液态玻璃拓扑舞台以本机为中心，用曲线连接对端设备。设备图标直接显示在画布上，不加底板、描边或选中光晕；选中的对端图标略大。超出容量自动分页，保留底部聚焦操作栏与路由/局域网更新/配对区域。
  - 发起配对 → 对端弹出原生「允许 / 拒绝」确认窗（不展示也不要求核对指纹）；后台执行 SPKI 证书 pin、`PairingContext` 校验与新 pinned 连接完成持久化。
  - 已保存信任列表只表示本机已记录信任，不表示在线或会话就绪；仅当双向 Ready 且重读信任有效才显示「已连接」。
  - 关闭窗口停止未建立的等待/连接，保留活跃业务会话；解除配对是明确的本机操作（带原生确认），先关关联会话再移除本机信任，不宣称删除对端记录。
  - 配对且双方支持时默认开启剪贴板自动同步，支持按单台设备暂停并跨重连/重启持久化；新下载不覆盖更新的本机复制。
- **设置**：固定为「通用、权限、关于」三大分类。通用页固定搜索框与「常规、键鼠与跨屏、剪贴板、文件与暂存、功能管理」分组导航。搜索跨组显示可操作的设置，并提供权限和关于页入口。跨屏直拖与可选的暂存抽屉分别展示。长路径在标签下方等宽折行，不撑坏数值行。

## 5. 辅助窗口与浮层

- **菜单栏剪贴板面板**：使用 `NSGlassEffectView` 液态玻璃外壳（`HistoryPanelController`），沿用与主窗口一致的行高、选中态、主「复制」动作与键盘契约（方向键 / Return / Option-Return / Escape）。
- **方形文件暂存抽屉（File Shelf）**：紧凑态 `240 × 240 pt`，最近三项扇形叠放；松手添加时新文件落到最前，原有文件顺势后退，不给每个文件套玻璃。展开态 `480 × 420 pt`，四列缩略图可逐项拖出，拖到另一项的左半边或右半边可在本机调整顺序。macOS 26+ 外壳使用原生 `NSGlassEffectView` 的 `.regular` 材质，避免背景文字干扰阅读。
  - **文件预览**：堆叠和展开时均显示等比缩略图，无法生成时保留文件图标。点击文件堆选中最上方文件，展开后可单击选中单项。空格打开大图或文件预览，再按空格或 Esc 关闭。自动唤出抽屉不抢键盘焦点，预览不触发发送、移除或写剪贴板。移除所选项或关闭抽屉时同步关闭本机预览。
  - **立体悬浮玻璃与总开关**：玻璃圆角外通过镂空外投影（只投射在玻璃外缘，绝不给玻璃内部垫灰底或黑边）和精细的顶缘反光/折光渐变描边建立通透且有浮空高度的立体感，透明阴影边距不拦截鼠标点击；降低透明度时保留清晰的阅读面与边框。每台设备在「设置」提供默认关闭的暂存抽屉总开关。关闭即收起本机抽屉，停用所有呼出入口并退出共享，不清除本机原有暂存项，不影响普通文件发送。
  - **多屏同位唤出，拖动改位与双端联动关闭**：拖住文件或文件夹，快速左右晃动鼠标 3 个来回才自动呼出（保留菜单栏和快捷键）；呼出时计算指针在当前屏幕可用区内的归一化相对位置（视觉左上 `0…1`），**本机每个屏幕与当前键鼠共享参与机的每个屏幕均在相同相对位置同时出现抽屉**（不抢焦点、不向未参与键鼠共享的设备弹窗）。按住顶部栏、空态区或边缘留白可直接拖动抽屉调整位置，松手后本机多屏与参与机同步对齐到新相对位置。右上角提供发送、展开/收起、清空（一键清空暂存项且不动源文件）与关闭按钮；在任一参与机关闭抽屉时，关闭本机全部屏幕的抽屉并同步关闭其他参与机的抽屉。离线仍能本机多屏暂存。
  - **拖出与直发是两条路径**：拖入只追加暂存项，不写剪贴板或对端「下载」。在任一参与机从文件堆整批拖出，或展开后逐项拖到 Finder、聊天/浏览器/终端输入框或任意目标目录（同时声明 `NSFilePromiseProvider` 与 `public.file-url`，允许 `copy`/`generic`/`link` 但不含 `move`，远端缓存文件按需 CoW 投递防异步上传丢失）；成功交付才从共享抽屉移除，取消或失败保留，源文件不动。要从 A 主动发送，点右上角纸飞机直接选一台在线设备，沿用独立文件传输，文件落到对端「下载」；Windows 保留接收方原有的接受或拒绝操作。暂存不是备份，不承诺跨重启保留。
- **独立安装窗口**：从 DMG 或 `/Applications` 之外启动发行版 `DeskFuse.app` 时优先弹出，不初始化主引擎；走「欢迎 → 签名校验并替换安装 → 打开」三步，安装中禁止重复操作。
- **首次运行引导（`OnboardingFlow`）**：两步全页向导（1. 系统权限说明与逐项引导；2. 功能开关与循环演示动画）。完成后按当前引导版本记入 `UserDefaults`；日常权限坚持按需申请，仅在确实需要重启的权限（屏幕录制、完全磁盘访问）已授未生效时展示「重新打开」提示。

## 6. 交互与热区铁律

1. **热区必须覆盖完整视觉边界**：分段开关分格、胶囊、整行按钮、图标按钮绝不能只响应文字或图标像素。使用 `.buttonStyle(.plain)` 或透明态控件时，必须在最终 `padding` / `frame` 之后显式补 `.contentShape(...)`（`Rectangle()` / `Capsule()` / `RoundedRectangle(...)`）。图标按钮最小热区不低于 `22–28 pt`。
2. **异步操作不卡主线程**：Keychain 访问、信任文件 fsync、大文件读写与 OCR 均在后台或独立 worker 执行，不在 UI 回调中同步阻塞。
3. **空态必须给下一步**：所有空态统一用 `DFEmptyState`，说明为何为空并提供一个主动作。
4. **错误先自助后求助**：按钮顺序为「重试 / 前往授权 / 复制详情」在前，「反馈问题…」在后。

## 7. 视觉验证与验收边界

```sh
./scripts/check-ui-tokens.sh
swift build --target DeskFuseApp
# 批量渲染全页面截图（浅色 / 深色 / 1000×660 窄窗 / 辅助窗口）
.build/debug/DeskFuseNativeApp --ui-gallery --developer --evidence-directory /tmp/deskfuse-ui
# 交互式预览（临时历史库、内存身份、私有剪贴板，不碰 Keychain 与系统剪贴板）
.build/debug/DeskFuseNativeApp --ui-preview
```

静态守卫、编译通过和 `--ui-gallery` 截图仅证明构建与渲染健康，不能替代真实菜单、指针热区、键盘焦点、VoiceOver、真实 TCC 权限、剪贴板预览实况文本与双 Mac 实机验收。
