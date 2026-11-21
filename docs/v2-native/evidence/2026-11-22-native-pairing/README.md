# 原生 TCP 配对、持久信任与新主会话

2026-11-22，Phase 0A。网络最小闭环已可执行，尚无完整原生配对UI/人工带外核验，未冻结协议，不是双机替换验收。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-native-pairing \
  --quic-channels --tcp-mux --control --pairing --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

选择新的输出目录。环境见 [environment.txt](environment.txt)，采集期间源码校验见 [source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。[summary.json](summary.json)记录146项测试/11个suite及原有完整回归。

[pairing-report.json](pairing-report.json)覆盖五个真实loopback场景：

| 场景 | 结论 |
|---|---|
| fullPairing | 2个initial认证socket，错误完整指纹拒绝后正确本地核验；2个新pinned认证socket/2个processed Complete写回执/2个持久信任；新main pinned mTLS双Ready后收到探针 |
| unilateralConfirmation | 一端本地确认，远端peerConfirmed但localVerified=false；零pinned连接、零Complete/持久提交/main业务 |
| cancelled | 本地取消后两端资源停止，无新增信任 |
| expired | 真实短测试窗口到期，监听/连接回收，零新增信任 |
| knownPeer | alreadyKnown拒绝，原context/pin不覆盖，无新Complete/main |

实际配对body峰值76B，上限512B；未写Keychain、未读general pasteboard/v1。fixture自动把另一端已知完整指纹传给本地入口，**不冒充人工屏幕核验**。首次probe发现resource清理抹掉alreadyKnown错误，已使closed状态清理幂等保留直接错误，并补单元断言。

新增11项测试覆盖分割/合并/非法消息、Confirm不替本地核验、Complete须新连接与真实write receipt、单边提交同窗口恢复及旧回执拒绝、持久化失败不发布、pending不跨新session、目录单写者和窗口期限。单边提交恢复是actor/持久文件的确定性序列，未拔线/断电/强杀，不当作实机故障验收。

同一节点只接受本地显式窗口，入站配额在MainActor hop之前执行；网络/UI消息同一64项FIFO，满则停资源。角色、完整身份、nonce、context/connection ID在状态/transport两层各核对。Complete enqueue不算发出，必须来自frame contentProcessed回调。信任提交后保留受限pair资源至owner结束或原窗口到期，避免取消打断对端回执；新main仍独立双Ready。

仍未实现App设备列表/原生核验UI、持久Keychain交互、QUIC pairing业务、跨机/Windows、多网卡、重启后不对称恢复UI、信任撤销所有关联业务、人工OOB和生产安装发行。探索编码/候选资源边界见 [PAIRING_POC.md](../../../../native/macos/PAIRING_POC.md)。原内存/冷OCR门禁仍保留；本批未重跑资源基线，也不靠146项回归宣称OCR初始化已解决。
