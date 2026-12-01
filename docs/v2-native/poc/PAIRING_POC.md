> 2026-11-22 当前产品交互已按用户要求变更为“主动请求 → 对端弹窗允许/拒绝”，不再显示/输入/核对指纹。`NativePairingNode`默认使用`receiverConfirmation`，本页以下指纹流程仅记录历史`fullFingerprint`模型/探针；不能当成新流程的验证结果。后台身份、context、pinned Complete、事务信任和主会话双Ready保留。新代码与原生App仅完成编译检查，集中测试尚未执行。名称通过有界DeviceName消息交换并保存在可选displayName字段，旧记录兼容。

# 受限原生配对与新连接 Complete

Phase 0A可运行实现，不是冻结Protobuf合同。首次配对只在本地显式开的120s窗口接受未知自签证书。完整指纹由本机用户通过可信屏幕核验；网络Confirm从不代替本地核验，探针用已知fixture调用本地入口不算人工带外验收。

## 所有权与消息

`PairingSession` actor同步拥有PairingCoordinator和PeerTrustStore，mutating操作/原子存储不在await之间拆分；网络和UI统一经`NativePairingNode`的64项FIFO进入。队列满停止资源，不静默丢掉Cancel/写回执。trust目录有flock单写者，防两个actor持有旧快照覆盖文件；close后释放，锁文件存在不代表活跃owner。

`DF2PAIR1`探索编码只允许Hello、Confirm、Cancel、PinnedEndpoint和Complete，4B LE长度前缀、body<=512B。Hello包含版本2、角色、完整32B DeviceID与32B新nonce；其它消息绑定完整32B context。Endpoint只传非零port，发起者仍使用本机用户选择的同一个host，不能被对端消息重定向到任意地址。未知tag、错误长度、额外尾字节、角色/版本不符都关闭。

`NativePairingChannel`固定pairing ALPN和单Control流，任何其他流关闭，最多32条发送/接收、最多8条未写完成receipt；部分消息复用5s assembly期限，握手/未收到首条消息各限5s。`NativePairingClock`基于同进程ContinuousClock，窗口跨系统休眠继续到期；不接远端时间。Node还独立关闭到期监听器/连接，即使本地已保存信任也不无限留pair listener。

监听回调在MainActor hop之前用锁做入站配额，首次listener最多3次、同时1条，pinned listener最多6次、同时1条；避免事件FIFO外先产生无界Task。首次认证后停止未知listener。错误证书不能换成宽松业务认证。

## 闭环顺序

1. 两端本地打开窗口、生成fresh nonce。TLS参数要求双向证书和pair ALPN；当前socket metadata再次检查实际证书/有效期/签名/完整pin，Hello身份须与其相同。
2. 角色/nonce/身份组成相同context。原生UI只允许本地完整指纹核验入口；收到Confirm只设置peerConfirmed。
3. 两端都确认才进入pending pin。接受端创建仅`.pinned(peer)`的新pair listener，把port传回原stream。
4. 发起者在原host新建pinned mTLS连接。新连接仍是pairing-only，不能发业务。两端Complete均绑定同context、新的本地connection ID。
5. `NativeTCPPeer.onFrameWritten`只在实际socket contentProcessed回调产生；channel按累计Data字节位置发出对应Complete的写完成receipt，不在enqueue时标“已发送”。收到对端Complete和本地processed receipt均齐才各自原子提交TrustedPeer。
6. 本地保存不代表双方完成。重新建立`.main` pinned mTLS，并完成Hello/双Ready才激活业务；pairing owner不能直接授权输入/Blob。

原连接Complete、未知/旧session写回执、错context/身份、已知或撤销pin都拒绝，不能静默覆盖信任。取消不是unpair，提交后的信任不会因远端Cancel消失。持久化失败不发布内存信任或成功效果。

## 中断与回收

同一窗口内pinned连接关闭时清掉该连接的Complete状态，最多3个新pinned连接尝试。未提交端回pending，已提交端保留持久记录并允许受限Complete重试；重放旧连接receipt不能推动新连接。已保存的一端不会因另一端失败而自动删除信任，新main双Ready仍必须阻断单边完成。

Node收到本地提交后保留pairing资源到原deadline或owner明确停止，避免它的取消抢在对端Complete写回调之前。真正主会话双Ready后owner可close；shutdown会先取消资源，再等待actor处理其已有同步提交并给出最终快照，不把刚落盘的信任伪报成已取消。

进程重启销毁pending状态，重开未知window遇到已保存pin会alreadyKnown，不能自动覆盖。如果只有一台电脑保留配对记录，且两台电脑均打开「添加电脑」，保留记录的一端会看到「本机已有配对记录」，可以点「重新配对…」并确认移除本机记录。再次添加时仍需在对端允许，不开放任何业务权限迁就恢复。

## 证据与下一门禁

Swift Testing覆盖消息分割/合并和非法编码、远端Confirm不能本地核验、错误指纹可更正、持久化等Complete实际写完成、原连接/旧receipt拒绝、同窗口单边提交恢复、不安全目录写失败、目录互斥、窗口到期与pending不跨进程恢复。

真实loopback探针`deskfuse-pairing-poc`覆盖完整两次pair TLS+新main双Ready投递、仅单端确认、取消、到期、已知pin拒绝。软件内存P-256/临时信任文件，不写Keychain、不读general pasteboard。读写系统调用发生在actor/后台；socket owner当前仍在MainActor，不是实时输入路径。

仍缺原生UI/人工带外核验、双Mac/Windows、接口/多网卡、可信设备列表与本地撤销全关联连接、重启恢复/断电、持久Keychain/SecureEnclave/续证和生产发行。当前探索编码不进入spec/，也不提前解除Phase0A架构门禁。

后续原生`DevicesModel/View`已接入手动host/port、等待窗口、完整指纹输入/校验、已保存信任列表和显式本地forget。不会仅因开窗监听，关窗stop并等待准备/actor收尾；错误指纹保持到本地正确验证，不被timer清空。`PeerTrustAdministration`在独占writer lease下重读当前文件再本地forget，当前owner的pairing channels先关闭；对端记录保持。未来main/Bulk/租约仍须同一撤销路径全部关闭，当前UI不提供伪“连接成功”。

UI自检同进程两套fixture身份走真实loopback和原生model动作，保留核验/错误/保存渲染；不算人工OOB/双机/键盘/VoiceOver。App普通启动使用独立开发Keychain身份，仍缺真实持久交互/续证、重启不对称恢复UI和全业务会话授权。界面边界见 [设备窗口说明](../../../DeskFuseApp/DEVICES_DESIGN.md)。
