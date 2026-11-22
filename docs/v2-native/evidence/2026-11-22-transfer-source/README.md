# 文件发送端快照验证（2026-11-22）

本批通过：239 项测试 / 23 个 suite、6 个输入场景、12 个原始 mTLS loopback 场景，以及既有 QUIC/TCP/Control/Pairing/剪贴板/provider/历史 PoC。环境、源码哈希和原始输出均保存在本目录。当前没有文件网络传输或目标端物化，不能把本批当成双机文件功能已完成。

```bash
python3 interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-transfer-source \
  --quic-channels --tcp-mux --control --pairing --clipboard --history
python3 scripts/check-repository.py --worktree
git diff --check
```

`swift-test.log` 中新增 10 项 TransferSourceTests，覆盖：

- 目录树规范排序、transfer/hash/长度/chunk 绑定、JSON 篡改和边界；NFC 使用 UTF-8 字节比较，拒绝 Unicode/大小写冲突、路径穿越、设备名及非法名称。
- 多根、嵌套/空目录/空文件；快照完成后原文件改写或删除，重新打开 store 仍可按任意合法 chunk index 读取原始字节。
- 12MiB 文件只用 64KiB 分块生成/快照，随后用 16KiB 块重新 hash；没有为该测试生成整文件 Data。
- top-level/嵌套符号链接、FIFO、私有 payload 符号/硬链接、在位修改、错误 manifest hash、无效 chunk、活跃 reader 删除保护。
- 1GiB 默认 payload 候选配额的低容量测试、4 个 reader/8 个 job、目录 flock、准备中遗留清理、防止递归复制 source store。

文件树先复制到 0700/0600 私有扁平快照，完成全 hash 与 fsync/原子目录提交后返回清单。网络未来只能使用新 transfer UUID、相对名称和元数据；原始 URL 不入清单。详细边界见 `native/macos/TRANSFER_SOURCE_POC.md`。

本批源码未改变 App 行为，故没有重复上一阶段的实际 App 渲染/键盘投递自检。所有新测试使用临时自建文件，不读取用户业务文件、v1 数据或 general pasteboard；没有 UI 开发、安装替换、push/tag 或发布。

后续门禁：接收暂存/持久块位图/最终校验及本地物化、main 公告与 per-peer 文件授权、Bulk 路由、取消/续传、文件 URL 引用生命周期、完整磁盘预算、平台元数据策略、跨机/强杀/断电。
