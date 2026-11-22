# 输入类型化消息与逻辑流路由

2026-11-22，Phase 0A。独立input能力、类型化租约Control、有界事件头与InputControl/Motion双向逻辑流已接到真实pinned主owner。App尚不协商input，fixture Grant只验证路由，不授予本机控制或OS输入权限。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-input-wire-routing \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑选择新的输出目录。[summary.json](summary.json)记录177项测试/16个suite和统一回归；[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)关联固定源码与环境。所有哈希结束校验相符。

新增8项测试包含：5项InputWire测试核对全类型逐字节分片、lease序号/TTL/display/截断尾界、旧binding/错channel/错误lease先于event decode、重复/超量held、非法usage、NaN和能力/双Ready。3项真实pinned TCP测试验证：

- Request/fixture Grant通过Control，可靠Enter和Motion经两个独立流收发，旧binding发送拒绝，关闭后不收发。
- 主连接接受者也能成为控制端；只有main发起者开singleton流，不把socket角色误当控制方向。
- 无业务handler的owner收到租约消息明确失败关闭，能力本身不授予本机lease。

收到有序租约Control记录后才建输入流，避免OPEN优先越过Ready。事件envelope先固定当前session/generation/leaseID/channel，只有业务层提供当前授权lease才能decode载荷。默认和App不协商input，没有网络到专用输入线程/OS的路径。详见 [INPUT_WIRE_POC.md](../../../../native/macos/INPUT_WIRE_POC.md)。

前两轮统一回归在不支持流的错误分类处失败，原始结果保留在[首轮记录](../2026-11-22-input-wire-routing-rejected/README.md)与[第二轮](../2026-11-22-input-wire-routing-rejected-second/README.md)。最终把本机能力和通道白名单放到session检查前，保持严格拒绝；单独Control探针通过后，独立收集本目录完整结果。

之前的App剪贴板收发/provider/历史/OCR、配对、QUIC流、TCP复用和当前进程键盘投递保持通过；本批没有新OS注入能力。资源基线未重跑，冷OCR/内存门禁未完成。没有general pasteboard/v1访问、安装替换、Keychain持久化、推送或发布；最低系统、Intel、双Mac及Windows仍未验收。
