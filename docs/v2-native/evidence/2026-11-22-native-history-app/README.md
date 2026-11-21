# 原生菜单栏与历史 App 证据

2026-11-22，Phase 0A。已有可运行的隔离开发 App，尚不能替换现用客户端。本批不安装、不推送、不发布、不访问 v1 数据；协议未冻结。

## 复现与产物

```bash
./interop/run-native-auth-poc.py artifacts/v2-native/app-shutdown-evidence \
  --quic-channels --tcp-mux --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

首次运行需选择新的证据目录；脚本拒绝覆盖既有目录。本目录复制成功采集的原始文件；环境日志保留原始输出路径。开发产物为 `artifacts/v2-native/DeskFuse Native Dev.app`，bundle `cc.godd.deskfuse.v2.development`，版本 `0.0.0`，仅 ad-hoc 签名。系统与源码对应关系见 [environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。全部采集期间源码哈希一致。

## 通过范围

- [summary.json](summary.json)：98 项测试、7 个 suite、6 项输入场景、12 项真实 loopback mTLS 检查；QUIC 多流/Datagram、TCP 复用/流控/取消、命名 pasteboard provider 和 10,000 条历史完整回归通过。详细内容沿用各模块独立报告。
- [app-report.json](app-report.json)：实际 .app 中手动捕获、文本详情、离线收藏、精确复制、空搜索、真实 ImageIO 图片缩略图、关闭/重建窗口后历史保留、未读 promise 在退出时物化通过。启动后立即退出会等待开库完成并关闭，随后另一会话能重新取得目录锁。
- 自检只用临时私有库、命名 pasteboard、内存身份；不读取或覆盖 general pasteboard，不写 Keychain，不启动网络。临时库和命名 pasteboard 在退出前删除/释放。
- [app-linked-libraries.txt](app-linked-libraries.txt)：系统 `/usr/lib/libsqlite3.dylib`，无 v1 Rust/Go/WebView/FFI 运行时。
- 历史搜索为 100 次热 FTS 测量，不代表冷盘、UI 首帧、滚动或 OCR 性能。容量仍计唯一内容 payload，未计 SQLite/FTS/WAL 物理开销。

## 界面检查与修正

原生 NSView 渲染检查覆盖 [浅色历史](history-light.png)、[深色最小窗口](history-dark-narrow.png) 和 [错误恢复](history-error.png)。文本/图片详情与收藏/复制控件可见，错误条保留重新读取、关闭、诊断和反馈入口，没有遮挡或溢出。窗口最小内容区 720×500。

初轮自检发现首次异步刷新与显式选中顺序竞争，改为保留待选 ID，直到当前刷新提交；首轮缓存截图的透明背景导致文本不可读，增加原生窗口背景后重验。后续去掉逐行重复的本机可用标记和原始 UTI，将图片标题按真实格式显示，并将恢复按钮改为“重新读取”。最终自检和源码哈希校验通过。

这些是实际 App 内的渲染及动作自检，不是人工指针、键盘、VoiceOver 或 general pasteboard 应用矩阵验收。自检局部变量仍持有旧窗口控制器，所以只证明窗口重建，不冒充窗口已完全释放或内存回落。

## 仍未验证

本机 arm64 / macOS 27.3 / Xcode 27.2 / Swift 6.4.2，最低声明 macOS 15、Swift tools 6.2。Intel、最低系统、持久 Keychain 交互、双机/Windows、真实输入、网络配对/下载、文件物化、OCR、音频/HID++、RSS/physical footprint 和迁移仍未验收。

普通开发启动会手动读取 general pasteboard 并使用独立开发目录/Keychain tag；采集证据没有执行该持久路径。外部同步 provider 可能在 AppKit 取回数据前耗时或分配内存；当前独立 actor 保持 UI 不同步等待，未证明外部提供者的硬超时/内存上限。每份 prepared 缓存上限仍为 8MiB。
