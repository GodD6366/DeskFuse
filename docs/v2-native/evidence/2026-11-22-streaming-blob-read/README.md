# 流式Blob有界读取

2026-11-22，Phase 0A。本轮完成受保护的有界读取句柄，不接网络Bulk，不扩大App现有1MiB下载/8MiB准备缓存。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-streaming-blob-read \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑用新目录。[summary.json](summary.json)记录210项测试/19个suite和完整回归，[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)记录固定源码与结束一致性。

4项新增测试验证：0字节/inline/外部的64KiB以下顺序读取/EOF/保护释放；10MiB对象有界流式写入与完整hash预验证后分块读取；保留期后拒绝新token但已接纳活跃读可完成；初始损坏/符号链接/在位修改拒绝，4reader/错offset/10s超时/withdraw/close清理。

读取前先beginOfferRead、完整长度/hash/文件签名校验，O_NOFOLLOW普通文件句柄保持原inode；后续每块前后检查修改签名。失败关闭并移除损坏/缺失Blob可用记录。已知BlobID不授予任意历史访问，后续网络owner仍需校验当前session/peer/公告对象。实现和边界见 [STREAMING_BLOB_POC.md](../../../../native/macos/STREAMING_BLOB_POC.md)。

既有App/剪贴板/配对/输入到自有App进程/QUIC/TCP/OCR回归保持；未启动global tap/HID，无v1/general pasteboard/Keychain访问或安装替换/推送/发布。真实磁盘满/断电/强杀、Bulk绑定/大对象网络、provider、整库预算、资源/OCR稳定性和双Mac门禁仍缺。
