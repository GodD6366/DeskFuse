# 本机鼠标配置库与发布 owner

状态：模型、持久化与连接接线仅编译；配置表单入口由独立批次接入。未打开设备、写入 HID、发送网络消息、运行 App 或测试。

- `MouseProfileStore.upsert(_:replacingVersion:)` 与 `remove(_:replacingVersion:)` 在同一 actor 的同步事务中读取和比较旧版本，再原子保存。新配置从版本 1 开始，编辑必须精确递增；旧编辑器不能覆盖较新版本。
- 目录独占租约与 1MiB 文档上限沿用原实现。保存前重新校验已有文档，损坏内容不被空配置覆盖。关闭后不能重新打开同一个 owner。
- `MouseProfilesModel` 由 DevicesModel 持有，数据存储在设备数据根下的 `MouseProfiles/`；打开硬件管理器、Divert、输入授权均不由配置库触发。
- 导入单个声明式 MouseProfile，重新生成本机 UUID 和版本 1；不导入 Ack、权限或硬件状态。导入/导出受 64KiB wire 上限和 v2 映射校验约束。
- 保存只写本机。显式发布调用当前认证 main 的 MouseProfileConnection.announce；UI 根据当前会话的 ID/version/digest 精确 Ack 展示确认，不能把排队当对端已收到。
- 同一连接保留旧版本声明用于原有释放语义；删除本机配置不声称撤回对端缓存。断连构造新 exchange，不继承旧 Ack。
- 普通动作和按目标 bundle 的声明仍由目标端 MouseIntentResolver 解释。workflow action 仍需目标端本机授权；收到 profile 不授予输入或执行权限。

HID++ Divert 仍关闭，没有真实硬件通知到 MouseIntentEvent 的端到端接线；配置库和网络确认不能作为设备按键映射已生效的证据。

验证：HEAD 快照叠加本批 Mouse Core、Connection、DevicesModel 与新 Model 后全包 `swift build` 通过；`git diff --check` 通过。没有运行测试、App、IOKit、权限、网络或实际用户配置。
