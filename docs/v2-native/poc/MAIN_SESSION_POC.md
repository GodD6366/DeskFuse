# App 可信主会话 owner

Phase0A，使用当前探索性TCP Control，不是冻结合同。配对保存、TLS.ready、单端Ready与主会话活跃分开；基础owner默认只协商heartbeat；App具备真实剪贴板handler时额外协商clipboard，业务能力逐项接入，不通过deliveryProbe绕过授权。

## 状态与信任

`NativeMainNode.open`在后台读取当前PeerTrustStore，要求目标与本机不同、记录Trusted；过期的UI列表不能作为授权。owner状态为prepared/waiting/connecting/checkingTrust/active/closed。Control层核对实际socket的TLS1.3/ALPN/完整pin、Hello版本/能力与新session绑定、双方Ready；owner再异步重读完整TrustedPeer（含pairing context），一致才向App发布active。

每个owner一个peer/一个socket，当前DevicesModel只保留一个主会话。监听固定pinned(peer)，在MainActor hop之前用锁限制同时1个连接、每分钟最多16次；首次接受的连接失败会明确关闭owner，不无限自动重试。真正active后停止listener。新连接总是新session ID；不静默接续旧lease或旧业务。

异步重读期间的已协商probe/clipboard消息合计最多暂存4条/256KiB，尚不交付应用；授权失败清除，成功后有序交付。probe只是显式测试探针，默认product owner不协商它。明确send探针/剪贴板还会再次重读信任并在await后检查owner仍active。

本地disconnect/unpair在同步MainActor调用中先关闭状态、listener/timer/socket，再通知上层回收相关访问，然后才能修改持久记录。close幂等只通知一次，回调中重复关闭不会递归授权。取消/关闭后晚到的文件读取不能重新active。远端EOF/握手/心跳/解码错误经同一路径关闭。

当前另每1s检查本地信任文件，删除/撤销/同pin不同context/文件错误都会关owner；它是额外防护，发现期限受本地IO和调度影响，不是外部文件修改后立刻原子撤权。本机UI解除配对仍必须先stop，不依赖轮询。授权高频输入的租约门禁与业务对象检查不能由这个文件timer替代。

## 原生窗口行为

已保存设备行提供“等待这台设备连接”和“连接这台设备”；后者使用单独的主连接host/port，前者显示动态等待端口。没有在开App/开窗口时自动监听，也不把配对端口当业务端口。`checkingTrust`显示正在验证，只有active才显示“已连接·TCP”。App可通过独立clipboard能力接通显式收发；输入等能力仍未接入，不能从active推断业务授权。

关设备窗口停止pairing和未建立的main等待/连接，已active的main由runtime继续持有；重新开窗能查看并断开。App退出关闭所有owner并等待正在准备的任务，不能在退出后才开listener。解除目标peer先关其main和pairing，再在独占trust writer lease下重读并forget；其它peer和远端本地记录保持。剪贴板队列先同步stop，再等待actor/read token收尾，之后才改信任或关历史库。

单机程序化自检在真实配对后，由第二个原生model等待main、第一个连接，确认两端同binding和active；验证关窗仍活跃、本地unpair关闭main、远端收到EOF关闭，并渲染connected状态。人工交互、Keychain持久路径和双机/Windows不由此证明。

输入独立能力和类型化租约/事件流路由另见 [INPUT_WIRE_POC.md](INPUT_WIRE_POC.md)。基础默认不协商input；App具备真实handler时另协商input，本机对已配对设备默认允许接收（可逐台关闭），输入锁只在实际授予租约时占用。`NativeMainNode.sendInput`是高频同步入口，只有已active且当前binding才可排队，不进行每事件信任文件IO。实际lease、本地权限和线程撤权仍必须由应用业务owner负责。

## 未完成

当前为手动host/port+单peer TCP；mDNS、多网卡/接口选择、QUIC业务/双连接、自动重连/仲裁、Bulk绑定、原生输入/文件/音频业务仍待接入；剪贴板当前为手动发送/接收、小于等于1MiB按需下载，详见[业务边界](CLIPBOARD_EXCHANGE_POC.md)。网络owner运行于MainActor，不是实时输入线程；真实sleep/path/permission变化撤权仍需平台验收。内存/冷OCR和完整一期替换门禁保留。
