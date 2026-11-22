# 捕获门禁模型、事件转换与可靠快照

2026-11-22，Phase 0A。本轮只验证捕获基础的构建与合成模型，不启动全局EventTap，不读取物理输入，不抑制当前用户键鼠。系统tap真实运行和普通App入口尚未验收。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-capture-gate \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑使用新目录。[summary.json](summary.json)记录198项测试/18个suite和统一回归；[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)关联固定源码，结束哈希一致。

新增7项测试：6项capture纯模型验证128条容量、千次Motion合并/不跨按键屏障、单次通知、deadline到期不晚续、溢出/异常停止抑制、左右modifier/Down/Repeat/Up/button、合成marker透传、紧急返回清队列、无start构造/close。第7项通过真实pinned主连接在Target应用入口故意丢弃全部Motion，验证Source可靠Snapshot仍结算最后累计位移和分数滚动；不是无线网络丢包实测。

系统tap代码仅显式start才会预检查权限/Secure Event Input/按键已释放并建专用RunLoop；callback有独立单调deadline，有界queue和紧急返回，stop同步关抑制，close等待线程退出。实现和集成责任见 [INPUT_CAPTURE_POC.md](../../../../native/macos/INPUT_CAPTURE_POC.md)。当前普通App未接input，无调用start的入口；不能把API构建通过当TCC/硬件验收。

此前[network-input-report.json](network-input-report.json)继续验证真实pinned网络/Target执行线程/当前AppKit队列的键盘闭环和Source自动续约/Release；它固定postToPid(getpid())、无光标和全局HID，不等于实际全局捕获。App配对/剪贴板文本与PNG下载/历史/OCR、QUIC/TCP探针统一保持。

未验证真实tap启停/权限撤回/Secure Event Input/系统超时/紧急键、全局HID/其他应用、鼠标跨屏、设备矩阵、双Mac和Windows、CPU/能耗。资源基线未重跑，冷OCR/内存门禁仍缺。无Keychain持久化/v1/general pasteboard、安装替换、推送或发布。
