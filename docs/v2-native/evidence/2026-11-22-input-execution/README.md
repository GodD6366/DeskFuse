# 专用输入线程与原生事件构造证据

2026-11-22，Phase 0A。本批实现实际执行线程、有界命令队列和CGEvent构造/sink，默认探针**不post、不捕获用户输入、不提示权限**。当前仍未证明真实目标应用收到输入或OS已释放按键，不解除一期替换门禁。

## 复现

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-input-execution \
  --quic-channels --tcp-mux --control --input-platform --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新的输出目录；环境与源码见 [environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。本机arm64/macOS27.3/Xcode27.2/Swift6.4.2，编译声明macOS15/Swift tools6.2。

## 检查范围

[summary.json](summary.json)：129项测试、10个suite，原输入故障模型、12项mTLS、QUIC多流/Datagram、TCP复用/Control双Ready、provider、10,000条历史和真实App/helper自检均通过。[input-platform-report.json](input-platform-report.json)是release模式的真实CGEvent构造与独立线程探针：

| 场景 | 结果 |
|---|---|
| idleExpiry | 80ms租约不来包，单调timer触发过期，构造2个释放；共5个native event、同一worker thread |
| disconnect | 主动撤权构造2个释放，不等待TTL |
| queueOverflow | 暂停sink后填满128条命令，超限停止owner并释放，不继续接新授权 |
| unsupportedKey | Enter含未映射键，完整CGEvent批次准备失败，零事件交给sink下游，owner撤权/停止 |

单元测试进一步检查物理keycode、modifier flagsChanged、拖动/坐标夹取、合成marker、连续滚动小数、余数fence、部分sink失败后独立紧急释放。sink日志验证同一线程持有执行过程，和模型held独立记录可能已提交的down。

首次字段检查发现PointDelta写入-1.5/0.25后实际读回-1/0；SDK说明它是整数字段，而FixedPtDelta是16.16。改为fixed字段量化余数和整数point余数分别累计；四次0.25整数字段净位移1、十次0.1 fixed净位移1，撤权fence清除旧lease余数。没有把精度失败改成宽松断言。

## 运行边界

129项通过不代表注入验收。`MacCGEventSink`具备真实post入口，但默认App/探针没有启动该sink。当前探针只调用非提示式CGPreflightPostEventAccess并记录布尔值；该值不是投递成功证明。`osEventsPosted=false`、`globalInputCaptured=false`、`realTargetDeliveryVerified=false`明确保留。

CGEvent.post没有回执，OS权限撤回也可能阻止KeyUp；实际sink仅能尽力尝试并把不确定性上报。后续需要自有测试窗口接收、权限/应用矩阵、真实捕获、网络授权路由、强杀/路径切换和双机延迟/吞吐。坐标/滚动单位、CapsLock/媒体键/国际键、显示器缩放与加速也未验收。

本批未重跑11分钟资源对照：没有修改OCR/helper运行路径，仍引用 [helper资源证据](../2026-11-22-ocr-helper/README.md) 的明确旧源码快照。空闲RSS候选门禁仍未通过，不能把本批常规回归当作新资源验收。完整输入所有权/队列/提交边界见 [INPUT_PLATFORM_POC.md](../../../../native/macos/INPUT_PLATFORM_POC.md)。
