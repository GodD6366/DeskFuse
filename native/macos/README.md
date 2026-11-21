# DeskFuse v2 macOS 开发入口

当前为 **Phase 0A 输入确定性模型**，最低声明 macOS 15 / Swift 6；尚不是可安装客户端。包没有第三方依赖，不链接 v1 Rust、Go、WebView、FFI 或旧 App。v1 原目录、构建和发行入口保留。

```bash
swift test --package-path native/macos
swift run --package-path native/macos --configuration release deskfuse-input-poc
./interop/run-native-input-poc.sh
```

第三条命令运行测试、release PoC，并将系统/SDK/编译器、源码哈希、原始日志及 JSON 结果保存在 `artifacts/v2-native/`。可以传入一个新的空目录保存证据；已有证据不会被覆盖。PoC 不读取真实输入、不发送 CGEvent、不请求辅助功能权限、不启动监听器。

## 当前代码

- `DeskFuseCore/Input/`：接收端租约、绑定、累计位移/滚动、可靠屏障、最终快照和释放模型。
- `Tests/DeskFuseCoreTests/`：故障与边界测试。
- `Tests/InputPoC/`：可独立执行的报告程序，包含 1,000 个固定种子的丢包/乱序/重复/未来屏障轨迹，以独立事件接收器积分核对结果。

所有类型目前用于探索草案，不是 Phase 0B 的冻结合同，不应直接用于网络解码或对外发布。暂不创建只有空目录的 App、HAL、Windows 工程或 `spec/`；对应 PoC 开始时加入可运行实现。

## 调用责任

`bindAuthenticatedSession`、`grant` 和 `renew` 是后续认证及本地授权层的调用边界，**没有实现 mTLS、配对、跨 Target 仲裁或来源认证**。不能将网络输入直接映射成这些调用；`DeviceID` 的 32 字节检查也不证明私钥持有。

状态机由一个输入执行线程同步拥有；返回的 `injections` 是不可交错的有序批次。所有调用结果中的释放事件都必须执行，包括拒绝包、计时器和换代路径。实际 sink 必须在队列满或注入失败时撤权并执行紧急释放，不能把批次中的 KeyUp 静默丢掉。这里尚未连接 OS sink，所以不宣称真实按键已释放。

适配层必须使用接收端同一个单调时钟，并在无流量时持续调用 `tick`；仅靠来包检查 TTL 无法保护对端强杀。断连、权限/拓扑变化、代理死亡和队列溢出调用撤权入口；路径更换会释放旧状态，新 lease + Enter 才开放输入。

## PoC 临时决策（尚未冻结）

- 每 lease 的首个 epoch 为 1，可靠 Transition 每次加 1；全 lease 的 motion/control 序号独立递增，跨 epoch 不归零。最大 u64 值保留，禁止回绕。
- 累计四维量每 epoch 归零。Transition 必须提供不早于已应用水位的最终样本；同一水位的累计量必须相同。无运动 epoch 可沿用 motion 水位并提供零累计；零序号快照只允许零累计。
- 未来样本每 epoch 仅保留最新一份，最多未来 64 个 epoch，100ms 从**首个样本**到达计算。替换不能无限续期；超限/超时请求快照，单 lease 累计三次异常即撤权。
- TTL 为接收端单调毫秒，上限暂取 2,000ms，Motion 不续期。时钟倒退撤权。结束/重置/撤权后不允许原 lease 重新 Enter。
- 同 session 记录最多 4,096 个用过的 lease ID，拒绝复用；到限必须重新建立随机 session，防止历史集合无界增长。真实 session/lease ID 必须使用 CSPRNG；报告固定 ID 仅为复现模型。
- 有限数值与资源范围暂用于 PoC 防护，不代表正式坐标、滚动单位或性能预算；鼠标配置意图、平台 HID 映射和原生注入另做验证。
- 可靠流回放、非法屏障和互相矛盾的最终累计值按故障撤权；旧/重复 Motion 丢弃，绑定不符不改变当前控制者状态。

下一步及设备门禁见 [开发状态](../../docs/v2-native/IMPLEMENTATION_STATUS.md)。
