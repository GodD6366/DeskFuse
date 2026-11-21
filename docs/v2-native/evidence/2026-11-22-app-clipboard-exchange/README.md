# App 主连接剪贴板业务

2026-11-22，Phase 0A。真实App从已保存设备建立新的pinned主连接/双Ready后，通过独立clipboard能力接通用户明确触发的发送、接收、下载和复制。当前为小对象TCP探索实现，不能据此声明完整替换验收。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-app-clipboard-exchange \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑选择新的输出目录。[summary.json](summary.json)记录169项测试/15个suite、6项输入模型场景、12项真实mTLS场景，以及QUIC通道/TCP复用/配对/输入构造与当前进程投递/provider/历史/OCR/App回归。[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)保存固定源码与环境，所有源码哈希结束校验一致。

新增16项测试：4项消息/能力边界，1项真实NativeMainNode类型化收发，8项ClipboardExchange业务，3项FIFO桥接。覆盖默认拒收不落库、错误来源/不可变ID、本地去重、新来源重分享、分块完整校验、损坏/短块/超长/错offset、撤回/超时/迟到、保留期重放与时钟回退、1MiB边界、32项Offer/4个读取缓存、已完成请求重放和源read token释放，以及跨磁盘/网络await的FIFO、队列溢出一次关闭、关闭后无晚到UI发布。

[pairing-ui-report.json](pairing-ui-report.json)在实际原生窗口model中运行：

- 双端配对保存后，使用新的pinned主连接，双方同binding/active。
- 每连接接收默认关闭；第一次发送被拒收，接收端历史零条目。
- 开启接收后内联文本落历史，远端到达不覆盖已有本机复制。
- 112000字节文本先是引用，用户主动下载多块后验证完整内容；源端后续复制不改旧Offer，下载完成不覆盖接收端的新复制。
- 文本和实际PNG通过历史/provider精确复制到各自命名pasteboard；显式重分享拥有的publication在对端复用已有本地内容。
- 历史刷新revision、关窗保持active、unpair先停main/clipboard、对端EOF停止和本地信任持久移除保持通过。

[clipboard-received.png](clipboard-received.png)和[clipboard-dark-narrow.png](clipboard-dark-narrow.png)为实际NSView浅色/深色640×500滚动状态，已检查可读性与底部诊断/反馈可达。程序化状态/渲染不代替指针、键盘、VoiceOver和人工带外核验。

所有自检使用内存身份、临时私有历史库、loopback和命名pasteboard，不写Keychain，不读写general pasteboard或v1数据。开发bundle仅在仓库artifacts构建/ad-hoc签名，没有安装替换、推送或发布。

对象授权/内存和队列预算/撤权收尾详见 [CLIPBOARD_EXCHANGE_POC.md](../../../../native/macos/CLIPBOARD_EXCHANGE_POC.md)。主连接下载上限合计1MiB；超过上限明确需要尚未接通的Bulk。源采集/缓存仍限8MiB。自动采集/同步策略、流式大对象、文件物化、跨连接恢复、两台Mac/general pasteboard矩阵、Windows仍缺。此次未重跑资源基线；OCR冷初始化和候选内存门禁保持未通过。
