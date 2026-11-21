# 本机 OCR 与原生 App 资源基线

2026-11-22，Phase 0A。本批交付显式本地 Vision OCR、派生文字搜索/复制，以及 AppKit/SwiftUI/SQLite/真实 loopback 网络共存下的资源测量；尚不能替换现用客户端，不发布或安装。

## 复现

```bash
./interop/run-native-auth-poc.py artifacts/v2-native/ocr-resource-evidence \
  --quic-channels --tcp-mux --control --clipboard --history --app --resources
uv run --with matplotlib interop/plot-native-resources.py \
  docs/v2-native/evidence/2026-11-22-local-ocr-resources/resource-report.json \
  docs/v2-native/evidence/2026-11-22-local-ocr-resources/resource-memory.png
python3 scripts/check-repository.py --worktree
git diff --check
```

输出目录须为新目录，资源采集约需 11 分钟。环境及源码对应关系见 [environment.txt](environment.txt)、[source-sha256.json](source-sha256.json) 与 [source-verification.json](source-verification.json)；原始日志保留采集时 artifacts 路径。当前本机 arm64 / macOS 27.3 / Xcode 27.2 / Swift 6.4.2，最低声明 macOS 15 / Swift tools 6.2。

## 功能验证

[summary.json](summary.json) 记录 117 项测试、8 个 suite，以及输入模型、12 项 mTLS、QUIC/TCP/Control、provider、历史和实际 .app 的统一回归。[app-report.json](app-report.json) 验证真实 Vision 识别 `7429`、搜索定位原图片、复制识别文字、原 PNG/Offer 不变，以及原 App 的收藏、复制、关窗重建和退出物化。

新增单元测试覆盖 schema 1→2 升级、持久化重开、OCR 与原文字搜索合并去重、OCR 更新不覆盖原文本、错误 hash/超长结果拒绝、随历史清理、实际 Vision、无效图片与取消。历史基准仍含 10,000 条/2,000 张真实 PNG，FTS 的 100 次热搜索不代表冷盘、UI 或 OCR 速度。

首轮真实 Vision 测试因 NSImage 隐式多分辨率 TIFF 超过既定缓存上限，以 `tooLarge` 拒绝。改用确定像素的 bitmap 绘字并编码 PNG 后通过；未放宽 8MiB 准备缓存。诊断不包含 OCR/剪贴板原文。

原生渲染检查：[图片文字详情](history-ocr.png)、[浅色历史](history-light.png)、[深色窄窗](history-dark-narrow.png)、[错误恢复](history-error.png)。720×500 窗口中识别动作、图片、识别文字及独立复制按钮可见，没有溢出。识别动作放在独立行，避免挤占原复制/收藏操作。渲染和代码动作自检不等于手动键盘、VoiceOver 或 general pasteboard 应用矩阵验收。

## 资源口径

[resource-report.json](resource-report.json) 使用当前进程 `task_info(TASK_VM_INFO)`，明确区分 `resident_size`（RSS）与 `phys_footprint`。同进程包含菜单栏、创建后关闭的 SwiftUI 窗口、SQLite 和两个保持 Ready/Ping/Pong 的 loopback TCP mTLS 端点。它不是双机，也不包含 WindowServer、Vision/系统服务的进程成本，不能作为总系统开销。

记录关窗空闲 30s、20 次窗口创建/关闭、首张 OCR、5 张不同图片批量 OCR，首次和批量结束后各每 30s 采样至 5min。弱引用验证 NSWindowController/HistoryModel/NSWindow 是否释放，区别于上一阶段仅验证窗口重建。保留成功/失败事实和原始采样，不把“对象释放”或 `autoreleasepool` 当 RSS 必然回落的证据。

“首次 OCR”是本进程第一次，系统模型可能被之前 Swift Testing/.app self-check 预热；并非重启系统后的冷模型。识别耗时包含造图/捕获/入库，不冒充纯 Vision 执行时长。采样可能错过峰值、系统压缩会影响 RSS，两种内存指标不能互相替代。

| 样本 | RSS MiB | Physical footprint MiB |
|---|---:|---:|
| 关窗空闲 30s | 122.8 | 57.1 |
| 20 次窗口循环后 | 124.5 | 58.7 |
| 首次 OCR 后 | 301.2 | 270.3 |
| 首次 OCR 后 30s | 300.9 | 230.0 |
| 首次 OCR 后 5min | 29.6 | 222.7 |
| 5 张批量 OCR 后 | 58.0 | 268.5 |
| 批量 OCR 后 30s | 45.3 | 220.2 |
| 批量 OCR 后 5min | 28.8 | 220.2 |

[资源曲线](resource-memory.png) 展示全部离散样本。20 次窗口循环的弱引用全部释放；网络保持活跃并收到 1,224 个 Pong。首张包含造图/入库的处理 292ms，5 张批量共 390ms，仅为本次系统模型可预热环境下的小图片样本。

**候选性能门禁未通过**：空闲 30s RSS 明显超过 30MiB；OCR 后即使 RSS 被系统压缩/回收降至约 30MiB，physical footprint 仍约 220MiB。`passed=true` 仅表示探针按预期执行完毕，`performanceAccepted=false`、`idleRSSWithinCandidate=false` 明确保留失败。依据 ADR-003，下一批应评估按需 OCR helper 与窗口/框架冷启动成本，更新进程边界并同时报告主进程/helper/系统成本；不能只移动进程来隐去开销。

编译日志有一条资源报告类型的只读 Codable 默认字段警告，不影响本次只编码的报告数值；原始日志保留。它不属于运行时资源门禁失败的原因。

## 未验证

派生 OCR payload 有 64KiB/条、32MiB 总上限，尚无完整 SQLite/FTS/WAL 磁盘预算。输入图片限制 <=40MP/每维32768、识别缩至2560，不能当 ImageIO/Vision 的硬内存或时间保证。自动扫描、多语言/复杂版式准确率、CPU/能耗、持续 OCR/音频/大文件负载、Intel/最低系统、Windows/双 Mac、持久 Keychain、真实输入、网络配对和迁移仍待验收。数据/取消边界见 [OCR_POC.md](../../../../native/macos/OCR_POC.md)。
