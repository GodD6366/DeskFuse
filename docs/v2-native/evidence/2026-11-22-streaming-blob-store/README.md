# 流式Blob接收存储基础

2026-11-22，Phase 0A。本批仅接收存储API，没有网络Bulk下载或源端流式读取。现有App仍保留1MiB主下载与8MiB准备缓存限制。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-streaming-blob-store \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑选择新目录。[summary.json](summary.json)记录206项测试/19个suite；[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)和[环境](environment.txt)绑定固定源码与结束一致性。既有App/网络/剪贴板/OCR/输入统一回归保持通过，仍没有全局tap/HID自检。

6项新增测试覆盖：10MiB对象按64KiB块生成、写入与增量读回hash，不创建完整Data；未完成始终referenceOnly，校验后local，prepare仍正确报cacheLimit。另覆盖hash/短块/错offset/超长/越界失败不发布，保护期后write token阻止删除，其它事务失败GC不误删活跃partial，配额失败回滚保留原内容、withdraw取消、4writer/预算、close重开/文本索引、10s无进展超时及重启孤立partial清理。

实现按write token保护历史，完整hash+fsync后rename/目录fsync，再事务登记；错误清writer/保护/临时文件，已提交后GC失败只记维护失败。它不授予网络对象访问，后续owner仍须校验当前会话/peer和明确Offer。详见 [STREAMING_BLOB_POC.md](../../../../native/macos/STREAMING_BLOB_POC.md)。

未测真实磁盘满/断电/强杀、整库磁盘预算/空间预检、网络Bulk/源端流式快照、大对象provider、文件续传。测试使用临时私有目录，无v1/general pasteboard/Keychain访问，无安装替换、推送或发布；资源门禁和冷OCR仍未完成。
