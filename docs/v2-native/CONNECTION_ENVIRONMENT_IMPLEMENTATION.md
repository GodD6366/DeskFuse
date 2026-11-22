# 连接的睡眠、锁屏与用户会话生命周期

状态：实现并仅编译；未运行 App、通知探针、输入、音频或真实睡眠/锁屏。

- `NativeConnectionEnvironmentObserver` 构造不注册通知，显式 `start/stop`。随设备会话 owner 生存；关闭设备窗口而连接仍活跃时继续观察，App 退出显式注销。
- workspace willSleep/sessionDidResignActive 和 distributed screenIsLocked 分别添加阻断原因；对应 wake/active/unlock 仅移除对应原因，全部清除才允许连接。
- 通知在 main queue 同步退休业务 owner：释放本机输入状态、关闭音频与工作流/鼠标同步、停止剪贴板/文件网络业务，关闭旧 pairing/main；后台等待配对持久化 owner 关闭，后续连接必须先等其租约释放。
- 旧的异步准备使用 generation 检查，挂起时递增代次；迟到的 preparation 关闭自身，不复活旧会话。
- 自动重连只在原本已开启且 armed 时恢复；使用现有固定 peer、接口与连接模式，新建 mTLS/Control 会话。接收/控制/音频同意不继承，未开启自动重连时保持明确的手动恢复提示。配对不自动重开。
- 自动重连挂起期间不排队重试；wake 后重置本轮重试次数。原输送中的文件由现有持久接收进度保留，不自动假定已完成。
- 分布式锁屏通知仅用于收紧/放开重连时机，不是身份或权限证据；收到 unlock 仍需其他阻断清空、新 mTLS 验证及本地业务授权。

验证使用 `HEAD` 快照叠加 DevicesModel 与新 observer 后全包 `swift build`。未证明 OS 通知的实际到达顺序、睡眠前网络消息送达、双 Mac 重连、快切用户、按键释放/音频静音的系统时限；这些留到集中验收。
