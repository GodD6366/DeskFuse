# 历史采集请求合并

自动历史、显式记录和多 peer 自动同步共用 AppRuntime 的历史采集入口。同一 pasteboard generation 和来源 bundle ID 的在途请求共享同一个 Task 和 historyID，不重复启动 disposable worker。不同代次先等待旧 worker 的有界操作结束，再复核 generation；已经过时的请求不采集新内容冒充旧内容。

排除来源策略在加入请求前检查。调用方取消不会取消其他调用方共用的采集；App 退出才取消并等待共享任务，然后关闭历史库。完成后不长期缓存 historyID，避免用户删除历史后仍返回已经不存在的条目。每个调用方返回前均复核取消、App 停止状态及 pasteboard generation。

这修复了自动历史与自动同步各自触发 capture 时争用 HistorySession 单 worker 的问题，保留 500ms watchdog、SIGKILL/reap 和 worker 输出校验。

静态验证：`swift build --package-path native/macos --product DeskFuseNativeApp` 通过。未运行测试、App、worker、剪贴板或真实历史库。仍需实机验证自动历史与多个 peer 同时开启时的采集与分发。
