# 当前主会话确认的独立TCP Bulk连接

Phase 0A，当前仅连接边界和有界载荷，不是Blob/文件授权或完整App Bulk下载。普通App尚未协商bulk。

独立`bulk`能力和类型化Offer/Confirmed通过已Ready/当前信任的main。接受端按需创建pinned listener与新随机ticket，发Offer携带port。连接端使用同一双方DeviceID的mTLS重新建独立socket。Bulk不借主socket发送内容，因此有独立TCP拥塞/写队列；仍共享物理链路，未测实时输入并发负载。

TCP沿现有`deskfuse/2-tcp` ALPN，应用层`DF2BULK1`域明确区别main mux。握手固定当前main session/generation/ticket。实际socket TLS1.3/ALPN/完整pin重读后，连接端发Hello。接受端校验后**经当前main发Confirmed**，连接端仅在其main callback收到精确ticket时才发Bulk Ready；接受端回Ready，两边才active。Bulk Hello自身不授予数据访问，旧binding/ticket、早到/重复Ready和payload均拒绝。main信任IO后的admission闭包使被关闭的Bulk不能晚发确认。

这种ticket只是当前认证会话的操作关联，不是自制密码学身份Session Proof；身份仍由mTLS证明，当前会话确认仍由main进行。Blob/file操作还必须单独检查本次owner公告和本地权限。不能把任意已知BlobID映射为历史库读取。

每owner一ticket/一socket/一监听接纳，无无限重试；未建立/握手5s截止，active空闲30s关闭。主owner有独立close observer，主连接主动关闭/unpair/EOF在同步MainActor路径关闭所有Bulk child，然后上层才改信任。外部信任文件发现仍受既有定时IO影响，不把它当即时分布式撤权。

载荷每条非空<=32KiB，4B长度前缀最大32768+49；decoder首片5s超时/单feed256条，接收最多4096消息/s。发送pending最多4条/128KiB，另有一条实际outstanding write，唯一socket write完成才继续。应用send await的是contentProcessed，不是peer持久化/最终hash成功。Bulk failure只关闭该Bulk，默认不撤主输入，后续业务owner必须取消对应读写token/临时文件。

7项测试：真实主确认前零payload、2MiB有界连续发送/反向载荷、同main关闭立即终止child、未协商能力/错ticket、其它/重复/提前确认、listener准备中主关闭、消息截断/长度、实际错pin和提前payload、5s不确认超时。它们使用原始探针载荷测试传输边界，不能当剪贴板/文件业务已授权。

仍缺Bulk业务schema/单对象流/明确长度hash状态、源端公告授权、App端口/连接协商、流式接收回执/取消/续传、限速与输入RTT反馈、QUIC双连接、多网卡、双Mac/Windows与资源性能。本阶段没有解除App剪贴板1MiB下载限制。
