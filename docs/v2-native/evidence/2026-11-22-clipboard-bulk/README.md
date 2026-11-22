# 剪贴板 Bulk 业务验证（2026-11-22）

结果：本机 arm64 的 229 项测试 / 22 个 suite、6 项输入模型场景、12 项原始真实 mTLS loopback 场景及扩展业务测试/实际开发 App 自检全部通过。环境原文见 `environment.txt`；84 个源码 SHA-256 在执行结束及提交前复核一致。此证据不等于双 Mac 或一期替换验收。

复现命令：

```bash
python3 interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-clipboard-bulk \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

关键原始证据：

- `swift-test.log`：新增 8 项 ClipboardBulkTests、3 项 ClipboardBulkTransportTests、1 项丢失持久回执的 FIFO 测试；包含真实独立 Bulk socket、双向同时开始、失败后新 ticket 重连、main 继续传小对象、4 reader 上限、10MiB 磁盘对象与错误清理矩阵。
- `pairing-ui-report.json`：实际 App 的 2,210,000 字节文本引用起初不可用、经 Bulk 下载后显式复制完全一致、源端新复制不改变快照、目标端下载不覆盖新复制、重新分享本地合并、main/input owner 保持可用，新增五项检查均为 true。
- `app-report.json`：历史记录/搜索/收藏/复制/图片/OCR 与生命周期检查通过。`history-report.json` 保留 10,000 条/2,000 张 PNG 的历史数据库验证。
- `input-delivery-report.json`、`network-input-report.json`：仅当前测试进程的标记键盘 AppKit 回执；没有全局 tap/HID、光标事件或真实物理双机验收。
- `summary.json`：统一入口结果；12 个 network_trials 是原始基础场景数，不包含新增单元测试里的 Bulk 网络场景。

大对象每块最多 16KiB；长度/hash 及文件/目录同步和历史事务完成后才发 Committed。源端持有 read token 至完成回执或取消/超时。接收权限默认关闭；本机 pasteboard 只在显式复制时改变。已有完整内容在完成 ACK 丢失时仍可用；部分内容/临时文件不报告完成。代码和边界见 `native/macos/CLIPBOARD_BULK_POC.md`。

验证没有读取用户 general pasteboard、v1 数据、写 Keychain、启动全局输入捕获或替换 `/Applications`。应用只构建到仓库 artifacts，ad-hoc 签名；没有版本 bump、tag、push 或发布。没有重新验收内存/输入延迟预算；OCR 本轮通过也不排除之前记录的冷初始化间歇问题。

仍缺 >8MiB 系统 provider/捕获、文件与文件夹物化/续传、磁盘完整预算、限速/输入延迟、真实跨机与异常系统矩阵。不能据此宣称现用客户端可替换。
