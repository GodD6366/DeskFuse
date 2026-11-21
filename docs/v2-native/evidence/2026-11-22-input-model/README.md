# Phase 0A：输入确定性模型首批证据

日期：2026-11-22（Asia/Shanghai；原始环境文件时间为 UTC）。结论：**本机模型检查通过，平台输入 PoC 尚未通过验收，也未冻结协议。**

## 环境与复现

arm64 / macOS 27.3（26C5035r），Xcode 27.2（27B52），macOS SDK 27.2，Apple Swift 6.4.2。包使用 Swift 6 语言模式、最低部署目标 macOS 15。只在此环境执行；未覆盖 macOS 15 实机、Intel 或 Windows。

仓库根目录执行：

```bash
swift test --package-path native/macos
swift run --package-path native/macos --configuration release deskfuse-input-poc
./interop/run-native-input-poc.sh
```

本次证据由脚本传入 `docs/v2-native/evidence/2026-11-22-input-model` 生成。重跑请使用默认的新目录或指定其他空目录，不能覆盖这份证据。执行时源码尚未提交，环境中的 HEAD 是 v1 基线；对应实现以 [源码哈希](source-sha256.txt) 为准。[结束时哈希复核](source-verification.log) 全部为 OK。

## 实际结果

- [Swift 原始测试日志](swift-test.log)：30 个测试全部通过，包括参数化用例；涵盖四维累计结算、最终快照、批次顺序、缓存边界/期限、绑定字段、两个控制者、续租/过期、旧 lease、换代/重启、权限、非法载荷、计数边界及 lease 历史集合上限。
- [release 构建日志](swift-build.log)：PoC release 模式构建成功；本批最终编译日志没有 warning/error。
- [JSON 原始报告](input-report.json)：6/6 场景通过。随机部分种子 1…1,000，共 8,000 个 epoch、256,000 个源样本、336,000 次事件批次处理；每个 epoch 都扣留最后一个 Datagram，可靠屏障/快照补齐。独立 sink 积分的四维累计量与输入状态均符合生成轨迹。
- [原始环境](environment.txt)：系统、架构、Xcode/SDK/Swift 版本、基线 HEAD 及相关工作树状态。

事件接收器只是内存 oracle，没有发送 CGEvent、读取物理 HID、启动监听、替换已安装 App 或请求辅助功能权限。这里没有端到端时间测量，也没有将运行耗时表述为输入延迟。

## 首个失败与已修复边界

初次构建在 Swift 编译阶段失败：

```text
constant must be declared private or fileprivate because its type 'Report' uses a private type
```

原因是 PoC 顶层 `report` 的默认可见性高于其私有报告类型，已把常量声明为 `private`；最终测试和 release 构建均成功。

实现复核还修正了三个边界，并纳入测试：静止时序号为零的全零快照、当前 Motion 处理保留计时器产生的快照请求、直接权限撤权同时关闭授权。Modifier 初始按下顺序在普通键之前，释放在普通键之后。上述均是模型行为，不是实机效果证明。

## 未验证与下一门禁

真实专用输入线程/队列与 CGEvent/HID 适配、真实进程强杀和拔线/热切、跨 Target 仲裁、双 Mac 和 Swift/C++ 真实网络、配对证书、并发 Bulk 下的延迟/吞吐、资源基线均未验收。下一开发入口与完整 PoC 门禁见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
