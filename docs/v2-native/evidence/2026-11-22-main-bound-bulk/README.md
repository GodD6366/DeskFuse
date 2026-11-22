# 主会话确认的独立pinned Bulk

2026-11-22，Phase 0A。本批只开放有界传输探针，未接剪贴板Blob/文件授权，普通App不协商bulk。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-main-bound-bulk \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑用新目录。[summary.json](summary.json)记录217项测试/20个suite和完整回归；[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)关联固定源码及结束一致性。

7项新增测试验证独立socket真实TLS1.3/相同pin、主确认前零active/payload、经main确认后两边Ready、2MiB分块内容/反向载荷、主关闭同步关child且一次通知、未协商bulk/错ticket/重复提前确认拒绝、准备中关闭、消息截断/预算、实际错pin/提前载荷、5s确认缺失超时。探针完整字节不等于业务Blob获授权或落盘完成。

main有独立child close observers；按需Bulk握手由当前main的Confirmed完成关联，Hello自身不放行。每条载荷<=32KiB，pending4条/128KiB外加单笔write，active30s无进展关闭，5s未建立关闭；所有失败唤醒wait/send continuation。实现边界见 [BULK_SESSION_POC.md](../../../../native/macos/BULK_SESSION_POC.md)。

既有App/剪贴板/配对/网络到自有App键盘/OCR/QUIC/TCP探针保持。没有global tap/HID、v1/general pasteboard/Keychain访问，无安装替换/推送/发布。Blob业务、文件、QUIC双连接/性能、双Mac/Windows、资源/OCR稳定性仍缺；App1MiB下载限制尚保留。
