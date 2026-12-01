# 局域网发现与配对后连接实现

功能阶段，仅编译检查，无真实Bonjour/配对运行证据。按用户要求集中测试，未运行任何测试或启动发现。

`NativeDiscovery`在用户点击“发现局域网设备”后启动NWBrowser，发现`_deskfuse2._tcp`，最多展示64个结果。TXT仅接受版本2、完整合法DeviceID、<=128字节有效名称及pairing/main用途；隐藏自己，main广告的目标peer必须等于本机。列表仅为定位/显示提示，已保存设备仍以实际mTLS证书和pin认证，发现名称或TXT身份不能授予信任。

用户主动开启配对/主连接等待时，未绑定loopback等指定测试host的NWListener发布DNS-SD服务。配对窗口过期/关闭停止广告，active main建立后停止listener广告。手动IPv4/IPv6/端口路径保留。Bonjour endpoint保留本地接口作用域，不把远端scope编号当本机接口；pinned配对重连和Bulk连接仅使用实际已认证连接解析出的host，不接受远端任意重定向地址。

普通App配对后自动连接：接受端本地允许、pinned Complete事务保存后，开始仅针对该peer的main listener；用原pinned配对连接发送绑定context的MainEndpoint(port)。发起端等待本机信任提交后才处理该端口，用同一个实际host建立pinned main。双Ready后停止pairing资源。弹窗允许仍不自动开启键鼠/剪贴板/文件接收权限。旧fullFingerprint PoC不启用此产品后续动作。

开发bundle加入NSLocalNetworkUsageDescription和NSBonjourServices。仅改构建脚本，没有打包/启动或触发系统权限。关设备窗口停止browser和未建立的listener/配对资源，active main保留；App退出一并停止。失败提供手动连接回退。

当前不包含自动持久在线重连、路径选择/切换策略、QUIC业务或Windows发现端。集中检查需覆盖本地网络拒绝、TXT伪造、同名/不同接口、IPv6 link-local、取消/过期、配对主连接提交竞态、main双Ready后pair关闭、睡眠/唤醒和跨Mac；不能用编译成功替代它们。

执行：`swift build --package-path native/macos`（只构建全部产品，不运行测试）。未push/tag/发布或替换安装。
