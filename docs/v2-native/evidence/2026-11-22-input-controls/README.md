# 原生输入控制入口与显示描述

2026-11-22，Phase 0A。App有显式接收/开始/返回、显示器Picker和双权限设置入口，默认不控制。自动验证只测试默认拒绝/显示公告/界面及既有固定当前进程OS键盘路径，**没有启动全局EventTap或全局HID**。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-input-controls \
  --quic-channels --tcp-mux --control --pairing --pairing-ui \
  --input-platform --input-delivery --network-input --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

复跑选择新目录。[summary.json](summary.json)记录200项测试/18个suite与完整回归；[environment.txt](environment.txt)、[source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)关联固定源码及结束一致性。

新增2项核心测试核对显示描述的数量/唯一ID/字段和geometry界限、往返/截断/尾随拒绝，以及真实pinned Source按目标bounds先夹取再累计，可靠barrier不产生屏外位置漂移。

[pairing-ui-report.json](pairing-ui-report.json)新增实际DevicesModel检查：两端input handler建立、接收默认关闭、所选屏幕通过认证主连接公告、Source Request被默认拒绝且没有创建capture。原配对/关窗/main/unpair、剪贴板内联文本/112000字节下载/PNG/provider/历史重分享保持通过。[network-input-report.json](network-input-report.json)继续固定当前AppKit队列的网络授权/TTL/撤回/自动续约释放，不是全局HID回执。

[clipboard-received.png](clipboard-received.png)、[clipboard-dark-narrow.png](clipboard-dark-narrow.png)、[devices-connected.png](devices-connected.png)为实际原生窗口，显示输入Group、屏幕Picker、双权限入口和可滚动内容，底部诊断/反馈固定。检查浅色/深色640×500可读性，不代替指针/键盘/VoiceOver或物理捕获操作。

开发中本机虚拟屏幕的NSScreen.localizedName为空，原严格显示描述初始化拒绝连接。修复为本机空名回退“显示器”、剔除控制字符和128 UTF-8字节预算，不放宽网络id/geometry。首轮完整回归通过后，发现“两端分别允许”易误导用户两端都开接收（与Source互斥），改为先在对端开接收、再在本机开始。本目录重新采集固定最终源码；[首轮记录](../2026-11-22-input-controls-before-instruction-fix/README.md)独立保留。

显式控制、权限/capture/Source/Target收尾和单屏边界详见 [INPUT_CONTROLS_POC.md](../../../../native/macos/INPUT_CONTROLS_POC.md)。布局变化停止断连，未实现自动跨屏；普通启动不会自动捕获。真实tap/TCC/安全输入/紧急键/鼠标恢复、全局其它应用、双Mac、Windows、QUIC业务/性能仍未验收。

本轮不请求系统权限，不读写general pasteboard/v1，不写Keychain；没有安装替换、推送或发布。资源未重测，冷OCR和内存候选门禁保留。
