# ADR-006：Windows 会话、桌面与权限边界

- **状态**：评审新增；基本会话模型确定，安全桌面能力待 PoC（2026-11-21）

## 背景

Session 0 服务不等于用户交互桌面进程；uiAccess 可解决部分 UIPI 场景，但不自动授权 UAC Secure Desktop、锁屏或登录桌面。原生重写不能删除现有 `apps/deskfuse-service/src/native/session_agent.rs` 的 fail-closed、session/epoch 绑定和显式授权不变量。

## 1. 所有权与职责

| 组件 | 运行位置 | 职责／边界 |
|---|---|---|
| Service | Session 0，使用所需最小权限；需要 SYSTEM 的操作隔离 | 网络、设备身份、会话路由；不直接调用普通用户桌面的输入／剪贴板 API |
| Desktop Agent | 实际用户 Session 的交互 Window Station / Desktop | RawInput/SendInput、剪贴板、前台应用、用户侧 HID／音频；只访问其所属用户数据 |
| UI | 对应用户 Session | 托盘、设置、剪贴板浮窗、授权与错误反馈；不能通过普通 IPC 自称安全桌面代理 |
| Secure Desktop Agent | 经验证的目标 Session / Desktop，单独生命周期 | 仅开放实测支持且明确授权的安全桌面输入；不继承普通代理声明 |
| VAD | 系统驱动边界 | 音频设备；用户态 WASAPI 桥接和会话音频路由另行验证 |

普通用户文件／历史库按用户隔离。远端任务不能借 Service 的 SYSTEM 权限写入任意路径或执行任意动作；需要用户上下文的操作由已绑定 Agent 执行或使用经过验证的用户 token。

## 2. IPC 与代理准入

- Service 从操作系统获取用户 SID、实际 Session ID、活动控制台／RDP 状态、token Session、进程身份和安装签名；不信任 IPC payload 自报的 PID、Session 或能力。
- Named Pipe 使用明确 DACL，只允许 Service 与预期用户／代理；验证对端 OS 身份、PID/token 和签名安装路径。共享内存对象同样绑定 SID、Session 和 service_epoch，禁止宽泛 Everyone 写入。
- IPC 握手绑定 `service_epoch, agent_epoch, session_id, user_sid, desktop_identity`。epoch 在服务或代理重启后变化，旧通道立即无效。
- 只有全部身份检查通过且存在本地用户授权，才允许对应 capability。消息有长度、频率和动作白名单限制；网络可信设备不能直接指定进程 token 或目标 desktop。

## 3. 生命周期与 fail-closed

1. 用户登录／解锁后为实际 Session 建立 Agent，完成身份绑定后发布能力。
2. 锁屏、注销、快速用户切换、RDP 连接／断开、桌面切换、token 变化、Agent/Service 退出时撤销原 lease、释放输入并关闭旧 IPC。
3. 新会话或桌面重新建立授权上下文，不能把旧用户的剪贴板、前台应用状态、按键状态或文件任务路由给新用户。
4. 多个用户同时登录时显式选择允许控制的会话；未选择／归属不明时停用远程输入。不把“活动控制台”与“所有 RDP 会话”混为一谈。
5. 安全桌面代理不可用时停发输入，显示“当前桌面不支持远程控制”，提供本地紧急收回，不反复重试穿透权限边界。
6. Ctrl+Alt+Del/SAS 不作为普通输入事件或 capability。支持锁屏不自动意味着支持登录、凭据操作或 SAS。

## 4. Phase 0A 最小 PoC 与验收矩阵

在完整 WinUI/VAD 之前建立最小签名服务／代理测试壳，记录 Windows 版本、策略、安装路径、签名和 token／desktop 绑定。不能用只在开发机关闭 UAC 后通过的结果宣称支持。

| 场景 | 验证要求 |
|---|---|
| 普通桌面 | 非管理员用户输入、剪贴板、前台应用归属正确 |
| 管理员窗口 | 验证 UIPI、uiAccess、签名／受信安装目录条件；不要求用户关闭 UAC |
| UAC Secure Desktop | 单独验证代理的 desktop/token、进入退出、撤权；未通过则能力关闭 |
| 锁屏／登录 | 分项测试，默认关闭未验证能力；不捕获或记录凭据 |
| 快速用户切换／RDP | 无跨用户剪贴板／输入串流，旧 Session 及时撤权 |
| 强杀／服务重启／伪造 IPC | 旧 epoch 失效、未知代理拒绝、按键最终释放 |

**门禁**：普通桌面隔离和 IPC 认证未通过，阻塞 Windows 基础架构；安全桌面单项未通过，不阻塞 macOS 开发，但阻塞该项支持声明。x64 与 ARM64 的签名、安装和实机结果分别记录。

## 后果

增加显式代理生命周期与授权合同，但不再把 SYSTEM 或 uiAccess 当作万能通行证。内存预算计入所有必要进程；用户体验以明确的能力状态和可恢复失败为准。
