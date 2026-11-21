# OCR 完成后保留当前历史选择

2026-11-22，Phase 0A。修复原生历史窗口的异步选择竞争：用户在OCR进行中选了另一条历史，旧结果完成后不应强制选回原图。

根因是识别完成的代码调用`refresh(select: oldID)`，把几秒前的动作目标当成新的选择指令。改为仅刷新列表/识别索引，当前仍选着原图时才重载其详情；用户已经查看其他条目时保持选中项和详情。后台结果仍按原图hash保存、可搜索/复制，不丢识别工作。

同样去掉收藏完成后的强制旧选择。详情增加historyID；已加载同一不可变详情时不因SwiftUI重复selection task清空/读盘，OCR更新及“重新读取”显式force刷新。展示和复制识别文字均核对当前历史ID，避免选择切换时使用上条详情。

## 验证

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-history-async-selection \
  --quic-channels --tcp-mux --control --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新的输出目录。[app-report.json](app-report.json)中的`changedSelectionDuringOCR=true`确认真正处于识别状态时切换了原生model选项，`selectionSurvivedOCR=true`确认worker完成后该选项及文字详情保持；随后重新选回原图，仍验证识别文字、搜索、原PNG保持和复制。

首轮并发回归已证明选择保持，但`ocrTextRecognized=false`；搜索索引仍能找到正确结果，说明识别已存库。根因是SwiftUI的重复详情task在显式加载之后再次清空同ID详情。修正生产加载去重、force刷新和按ID等待后，连续3次真实App自检通过，见 [app-rechecks.json](app-rechecks.json)。复制断言还要求非空文字，消除两个nil比较相等的误判。[initial-app-report.json](initial-app-report.json)保留最初失败事实；最终统一回归另有完整源码哈希。

## OCR 初始化仍待验证

另外一轮出现了不同失败：识别结果未入库、worker成功测量为空，见 [ocr-incomplete-app-report.json](ocr-incomplete-app-report.json)。发生时尚未保留识别失败即时诊断，因此不能把它断言为某一个具体错误码。现自检会在失败当时保存model恢复信息和底层诊断，不再让后续动作清掉原因；单独重放又通过。**这项间歇性失败仍未排除，不能拿后续通过替代稳定性验收。**

[failure-source-sha256.json](failure-source-sha256.json)保留中间详情竞争复现与OCR未完成两轮的采集源码哈希；它们与最终通过快照分开，不能混用。

系统日志中有模型装载相隔约14s的观测，见 [model-load-observation.txt](model-load-observation.txt)，只能提示初始化/缓存值得进一步检查，不构成已确认根因。独立 [compute-probe.swift](compute-probe.swift) 读取之前生成的私有fixture截图，CPU首次41,604ms，随后automatic452ms、CPU272ms，均识别到7429；原始观测及源码/输入hash见 [compute-probe-observations.json](compute-probe-observations.json)。没有随机化/受控清缓存，且输入不同于worker单元测试，不能据此比较设备性能或把延迟归因于ANE。

该实验不修改产品：仍保留系统自动设备选择、30s helper watchdog和明确失败，不加CPU fallback或悄悄扩大超时。主App当前选择/详情修复可独立验证，OCR冷初始化/复杂负载稳定性仍是下一门禁。单独复现实验：

```bash
swiftc -O docs/v2-native/evidence/2026-11-22-history-async-selection/compute-probe.swift -o /tmp/deskfuse-vision-compute-probe
/tmp/deskfuse-vision-compute-probe cpu docs/v2-native/evidence/2026-11-22-ocr-helper/history-ocr.png
/tmp/deskfuse-vision-compute-probe automatic docs/v2-native/evidence/2026-11-22-ocr-helper/history-ocr.png
```

原有130项测试/10个suite、输入模型、mTLS/QUIC/TCP/Control、provider/10,000条历史、真实App/OCR helper及三项当前进程键盘投递保持统一回归，见 [summary.json](summary.json)。环境和采集前后源码对应见 [environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。

这是实际App中的受控并发动作自检，不是人工鼠标/键盘/VoiceOver验收。未重跑资源基线，helper/空闲RSS门禁结论仍沿用独立证据；未接网络配对/全局输入，不宣称已能替换现用客户端。不发布、不推送、不替换安装或迁移v1。
