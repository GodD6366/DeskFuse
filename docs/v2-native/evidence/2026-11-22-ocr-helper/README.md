# 按需 OCR helper 与资源对照

2026-11-22，Phase 0A。前一批本进程 Vision 的资源预算未通过；本批按 [ADR-003](../../ADR-003-process-model-and-memory-reclamation.md) 评估单请求、可回收的 OCR helper。仍为独立开发 App，不发布、不替换已安装版本，未解除一期功能/双机/迁移门禁。

## 复现

```bash
./interop/run-native-auth-poc.py artifacts/v2-native/ocr-helper-evidence \
  --quic-channels --tcp-mux --control --clipboard --history --app --resources
uv run --with matplotlib interop/plot-native-resources.py \
  docs/v2-native/evidence/2026-11-22-ocr-helper/resource-report.json \
  docs/v2-native/evidence/2026-11-22-ocr-helper/resource-memory.png \
  --baseline docs/v2-native/evidence/2026-11-22-local-ocr-resources/resource-report.json
python3 scripts/check-repository.py --worktree
git diff --check
```

使用新输出目录；完整对照约11分钟。环境见 [environment.txt](environment.txt)，采集前后源码哈希见 [source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。原始路径保留在日志中；本目录为最终原始输出的复制。

## 组件与回收

开发 bundle 增加 ad-hoc 签名 `Contents/Helpers/DeskFuseOCRWorker`；主 App 的 [动态库清单](app-linked-libraries.txt) 不再直接链接 Vision，[worker 清单](ocr-worker-linked-libraries.txt) 保留 Vision。没有临时图片落盘，没有任意路径/命令/网络输入，没有移交 Keychain/历史库；同一用户权限下的资源隔离不等于沙箱。

匿名输入管道只接受4B长度+<=8MiB已校验图片；输出单份版本化JSON<=512KiB，再检查文字<=64KiB、退出码和版本。每个会话最多一笔，结束立即wait/reap；父进程30s watchdog/取消SIGKILL并wait，worker自身30s watchdog覆盖父进程死亡后的存活上界。无隐式主App内Vision回退。细节见 [OCR_POC.md](../../../../native/macos/OCR_POC.md)。

新增测试检查真实worker无效图片、缺失组件、超时/运行中取消后PID不可再找到、启动前取消不派生、空/超大/版本错误/非零退出。App动作自检确认识别/搜索/复制/原图保持和worker已回收。首轮测试使用了test runner而非测试bundle定位worker，且100ms watchdog短于冷shell启动；改为测试bundle对应的构建产品位置，并用1s watchdog检查真实kill/reap。产品30s预算未放宽。

## 资源口径

复用上一批相同 AppKit/SwiftUI/SQLite、两个同进程loopback mTLS Control端点与小图片负载。主App分别采样关窗空闲30s、20次窗口循环、首次和5张批量OCR结束后30s/5min；[resource-report.json](resource-report.json)保留RSS和physical footprint原值。

本批还逐个记录worker退出前的自身RSS/footprint/处理耗时及reap状态。它们不是峰值；与稍后主App样本不能相加冒充同时总量。系统Vision/WindowServer等服务成本仍未测量，helper退出不等于系统全部缓存已消失。系统模型可能被前序测试预热；同批两种实现也不是随机交替的统计实验，不据单次对照宣称稳定性能提升比例。

`passed=true`表示探针和生命周期检查完成，候选预算是否通过由单独字段记录；不得因为拆进程而忽略活跃期成本。

| 主 App 样本 | 本进程 Vision RSS / footprint MiB | 按需 helper 主 App RSS / footprint MiB |
|---|---:|---:|
| 关窗空闲 30s | 122.8 / 57.1 | 123.9 / 54.3 |
| 20 次窗口后 | 124.5 / 58.7 | 125.5 / 55.7 |
| 首次 OCR 后 | 301.2 / 270.3 | 96.8 / 58.8 |
| 首次 OCR 后 30s | 300.9 / 230.0 | 93.0 / 55.4 |
| 首次 OCR 后 5min | 29.6 / 222.7 | 28.6 / 51.4 |
| 批量 OCR 后 30s | 45.3 / 220.2 | 37.0 / 56.3 |
| 批量 OCR 后 5min | 28.8 / 220.2 | 33.5 / 56.2 |

[对照曲线](resource-memory.png)显示离散样本。6个worker退出前RSS为213.7–214.7MiB、footprint为241.6–241.9MiB，全部reap；空闲主App不留worker。网络保持活跃并完成1,222个Pong，20次窗口对象均释放。首张造图/捕获/入库/识别共468ms，5张批量共1,337ms，启动worker带来额外耗时，不能隐藏。

本次结果支持保留按需worker方向来回收主App内Vision模型成本，但不是全局性能验收。**空闲30s RSS 123.9MiB仍不满足30MiB候选值**，`performanceAccepted=false`、`idleRSSWithinCandidate=false`保留。UI/框架首次加载、冷启动和系统压缩需独立分析，活跃worker峰值/同时总量/CPU能耗也仍缺。helper方案没有放宽预算，且生产签名/沙箱/安装尚未验证。

本次编译无warning/error；资源报告类型改为仅Encodable，消除上一批无用的默认字段解码警告。

## 仍未验证

最低系统/Intel、CPU与能耗、真实用户图片与语言准确率、持续批量OCR、helper自身最坏峰值、总系统成本、生产签名/沙箱/安装、双机/Windows、真实输入、网络业务/配对和迁移未验收。截图是原生渲染与代码动作自检，不是人工键盘/VoiceOver或general pasteboard应用矩阵验收。
