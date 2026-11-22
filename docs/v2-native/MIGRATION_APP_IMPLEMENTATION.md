# 原生 App 迁移与数据切换

应用菜单和状态菜单“从旧版迁移…”现在接通 NativeMigrationPlanner、MigrationTransaction 与 NativeMigrationReviewActivator。用户选择显式旧数据快照、v1 实例锁和工作目录，可以创建计划、打开已有计划、预检、运行、续接、撤回，以及审核、激活和撤回配置。没有第二套转换器或忽略失败的导入路径。

## 新目录与实际使用

旧版数据以及当前原生版数据均不原地覆盖。每份新计划生成一个 `DeskFuse-v2-Development/Imported/<uuid>` 目标；workspace、staging 和 plan 位于用户选择的工作目录的独立子目录。目录不重叠、同卷、空间与实例锁仍由既有迁移层校验。App 只接受当前 v2 本机身份和受管 Imported 目标的计划；其他显式目标使用 CLI。

迁移完成后先审核激活配置，再点“使用已迁移数据”。切换前再次校验 plan/input 指纹、committed journal、实际迁移输出和配置激活摘要，检查迁入历史 schema、SQLite 完整性、目标容量；超过目标条数或 payload 容量时拒绝切换，避免首次打开时自动淘汰导入内容。容量调整目前使用离线审核工具。检查不会先以可写方式打开历史库，避免在选择提交前改变计划绑定的数据库摘要。

选择器是默认数据根下的 `RuntimeSelection/active.json`，私有文件、限长读取、原子替换，写入时持有独立目录锁并核对当前选择。只允许 Imported 的 UUID 直接子目录，不接受任意外部路径。选择器保存 active 和 previous；“切回原生旧目录”与“切回上次数据目录”都保留两边的数据。选择异常不会静默打开一个空库冒充原数据；启动报错后仍可从迁移菜单显式切回旧目录，损坏选择文件会尽可能作为 rejected 记录保留。

迁移历史产物在 `History/history.sqlite`，原生开发旧库在数据根的 `history.sqlite`。HistorySession 现在识别两种布局；两者同时存在则拒绝，不隐藏其中一份。这个兼容处理不移动或合并旧库。

## 生命周期与限制

执行、检查审核和数据切换都先关闭当前 runtime，等待网络/输入/HID/工作流、剪贴板物化及 store 锁释放；维护期间阻止新业务窗口和退出。事务结束后创建新的 runtime 并按选择器打开数据；失败也恢复可操作状态，不把中断当成功。事务不会因窗口取消而被强杀。

创建计划前用户必须确认 v1 已停止；App 不替用户停止旧版或修改源库。实际 v1 flock 继续生效。迁入规则始终关闭，TCC、Shortcuts、本机输入租约、音频同意和远端授权不会继承。高级旧 peer 重绑定和额外身份/trust 文件备份仍使用 CLI 显式配置；App 简单表单只选择 SQLite settings/history。执行后 UI 的有限报告会提示截断，完整报告保留在 plan bundle。

选择某份导入数据后，不允许直接撤回其历史输出，必须先切回其他目录；已使用并被 App 修改的历史不再满足原迁移摘要，离线回滚会拒绝覆盖。这是对后续新数据的保护，不是自动合并/丢弃。已使用数据之间可通过上次目录切换，不重新把修改后的库当成最初的不可变迁移产物。

## 本批证据

`swift build --package-path native/macos --build-tests` 通过（只编译测试目标），App、AppSupport、Core 和 CLI 均编译。未运行测试、App、CLI、迁移、真实库、Keychain、helper、网络或权限流程。真实迁移、中断、切换/切回与 App 重启需要用户在隔离快照上验收，不能由编译替代。
