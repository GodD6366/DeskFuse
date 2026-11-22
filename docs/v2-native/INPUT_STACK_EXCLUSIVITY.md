# v1 / v2 键鼠栈互斥

状态：代码接入，仅编译，未尝试取得真实用户锁、未运行 App/输入/测试。

`NativeInputStackLease` 使用旧 App 的同一个 `~/Library/Application Support/DeskFuse/instance.lock` + `flock(LOCK_EX|LOCK_NB)`。旧源码证据为 `apps/deskfuse-macos/Sources/DeskFuse/DeskFuseApp.swift` 的 `acquireInstanceLock()`，v1 在进程存活期间持有该锁。

- 打开原生 App、设备窗口、建立连接不会获取输入锁。显式开启接收、开启自动跨屏或开始控制时，先检查权限，再取得锁，之后才允许输入授权/捕获。
- 如果旧 App 仍在运行，开启失败并明确引导退出旧版。不终止旧 App，不迁移数据，不自动停服务。
- 连接内首次取得后保留锁至该输入 owner 关闭；关闭接收/结束一次控制不会提前释放。这样退出旧功能和开启下一次之间不会发生另一栈抢占；要切回旧版，应断开原生版连接或退出原生版。
- 挂起/断连/退出先停止捕获并撤销目标执行器，异步等待 capture/target 关闭后才释放锁。后续连接已等待 `inputCleanup`，不能在旧执行线程还未退出时重建 owner。
- 描述符设置 `O_CLOEXEC`，helper 不继承；进程终止由内核释放 flock。锁文件不删除，避免旧 App 与新 App 锁到不同 inode。
- 文件必须为当前用户拥有的普通单链接文件，拒绝最终目录/文件符号链接及 group/other 可写对象。该机制协调正常版本的进程，不是对同用户恶意进程的安全沙箱。

当前门禁保守地要求整个旧 App 退出，因为 v1 的锁粒度是进程，不是仅键鼠服务。没有改动 v1 运行状态、安装和发行路径。

尚待集中验收：两版本同时开启、退出/强杀、helper 启动不继承、接收线程释放顺序、锁目录权限异常，以及切回旧版的实际体验。
