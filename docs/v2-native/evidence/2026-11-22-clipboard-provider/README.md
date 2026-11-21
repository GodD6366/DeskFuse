# Phase 0A：不可变剪贴板与原生 provider

日期：2026-11-22。**79 个 Swift 测试、5 个跨进程 named-pasteboard 场景及输入/TCP/QUIC 回归通过**。用户当前 general pasteboard 没有读取或覆盖。这里只验证平台边界，不代表完整同步/历史/传输业务可替换 v1。

## 复现与原始结果

```bash
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --clipboard
```

基线 `1bf7c2c`，本阶段收集时尚未提交。系统为 arm64 / macOS 27.3 / Xcode 27.2 / SDK 27.2 / Swift 6.4.2；部署声明 macOS 15，最低系统/Intel/Windows 未验证。

- [环境](environment.txt) / [精确源码哈希](source-sha256.json) / [结束时校验](source-verification.json)
- [79 项测试日志](swift-test.log)：新增 8 个剪贴板测试，含多格式/哈希/大小边界、文件 URL 拒绝、来源离线/过期、本地缓存和 generation 隔离。
- [5 项真实剪贴板报告](clipboard-report.json) / [构建](clipboard-build.log)
- [TCP 复用](tcp-mux-report.json) / [构建](tcp-mux-build.log)
- [QUIC 多流/Datagram](quic-channels-report.json) / [构建](quic-channels-build.log)
- [身份网络](network-report.json) / [构建](network-build.log)
- [输入场景](input-report.json) / [构建](input-build.log)
- [范围摘要](summary.json)

## 验证内容

1. 两个并发读取子进程从命名 pasteboard 获取相同 Unicode 原字节，provider 确实被系统调用，并附带来源/entry/hash 防回环标记。标记不是授权凭证。
2. 没有内联或下载缓存的 32KB 文本读取返回 `nil`，provider 记录 `requiresDownload`，没有提供空 Data。随后显式将经过哈希验证的字节放入缓存，generation 检查后重新发布，新的读取得到 32KB 完整内容。
3. 来源保留期已结束且未下载的格式返回 `nil` 并记录 `expired`。
4. 来源离线/保留期结束后，已验证的本地缓存仍可正常读取；来源不可用不等于删除本地快照。
5. 旧下载完成前系统内容已经被新复制替换，旧发布被 changeCount 拒绝，新内容保持不变。

报告记录每次 callback 是否为主线程、供给字节数及 callback 运行时长。本批实际回调均在主线程；缓存路径没有网络/磁盘/哈希工作，也不等待另一个执行器。测量只有小样本平台边界检查，不是浮窗首帧或粘贴延迟 P95/P99，不代表所有目标应用的 500ms 门禁。

provider 用锁保护可变生命周期与诊断，回调只借用不可变缓存；AppKit 调用放在锁外以避免重入死锁。已借出的读操作可能完成，撤销不能撤回已经交给系统/目标进程的数据。最多保留 64 条诊断；缓存 <=8MiB，Offer <=32 种格式，文件 URL/文件承诺须先走后续本地物化路径。

后台完成不能同步等待主线程。测试对子进程采用异步 Process termination handler，父进程的 run loop 保持响应；子进程超时先 terminate，再强制回收。读取结束释放独立 named pasteboard，没有生产网络或系统输入副作用。

## 编译失败与修正

并发读取增强时，Swift 6 拒绝在 async-let 参数中访问主 actor 所有的 NSPasteboard：`sending 'board' risks causing data races`。已在 MainActor 先提取不可变 String 名称，再启动两个读取任务，没有把 NSPasteboard 传到并发域。最终严格 Swift 6 构建与全部检查通过。

## 未验证与下一步

真实网络 BlobPull/请求合并/超时、磁盘 Blob/保留期引用与 GC、SQLite WAL/FTS5、OCR、通用剪贴板对具体应用的行为、提供者/来源强杀、Windows WM_RENDERFORMAT/WM_RENDERALLFORMATS、真实文件本地物化尚未验证。当前“显式下载完成”由本地已知测试字节驱动，不是网络下载成功的证据；报告明确未模拟网络。完整门禁见 [开发状态](../../IMPLEMENTATION_STATUS.md)。
