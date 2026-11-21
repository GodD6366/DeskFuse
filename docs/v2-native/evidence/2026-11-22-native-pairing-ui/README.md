# 原生设备、完整指纹与本地信任界面

2026-11-22，Phase0A。实际开发App已有设备/配对窗口和本地trust管理；仍未接App主业务会话/输入/剪贴板网络，不把“本机已保存”叫在线或Ready。未发布/推送/替换安装，不触碰v1。

```bash
./interop/run-native-auth-poc.py artifacts/v2-native/pairing-ui-verified \
  --quic-channels --tcp-mux --control --pairing --pairing-ui --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

使用新输出目录。本目录复制最终成功原始输出，日志保留采集时artifacts路径。[environment.txt](environment.txt)记录系统/编译器，源码前后校验见 [source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。[summary.json](summary.json)记录147项测试/11个suite和完整统一回归。

## 原生动作自检

[pairing-ui-report.json](pairing-ui-report.json)使用实际DevicesModel与两个NSHosting/AppKit窗口，loopback/内存身份/临时目录，不写Keychain或general pasteboard：

- 错误完整指纹显示恢复提示、零信任；经过多个50ms timer仍可见。正确本地核验才清除；远端Confirm从不替本地验证。
- 双端确认后新pinned Complete、两端各自保存并重读同context。UI只称本机已保存，不承诺对端也已完成业务Ready。
- 明确的本地forget持久移除本机记录，不静默删对端；单元测试另检查其它peer保留、幂等forget和活跃writer lease拒绝。
- 关闭正在监听的窗口及准备中关闭都收尾，无残留model attempt/port。开始准备的异步Task会被close等待，不能在关窗后开启监听。
- 诊断不含双方完整指纹/用户输入，不复制fixture正文。UI复制诊断是显式用户动作，自检未点击它。

按键`Cmd-2`/菜单栏入口复用runtime持有的device model。普通identity只在首次打开窗口后台加载，使用开发专用Keychain tag；本批自检刻意不用持久路径，不能宣称已验证Keychain交互。

## 渲染与修正

[浅色核验窗口](pairing-awaiting.png)、[深色640×500错误状态](pairing-mismatch.png)、[本机已保存状态](pairing-saved.png)来自实际NSView缓存渲染。完整fingerprint按8组显示，最小宽度换行而不截断；多行原生输入区带明确OOB标签，mismatch靠近操作。

首轮截图发现状态tick清除错误，导致提示闪过；rounded TextField在macOS把长输入挤成单行。修正为保留错误到本地正确核验、原生TextEditor多行完整显示；没有缩短指纹或只比首尾。加高输入区后，最小窗的错误被推到首屏外，进一步将错误放到状态行后、诊断/反馈固定在底部。内容可滚动，恢复原因与反馈不用寻找。渲染/代码动作自检不替代人工指针、键盘、VoiceOver或真实带外屏幕核验。

第一次统一采集所有动作通过，但途中补Package文档exclude项，源码hash门禁正确拒绝，最终证据对固定源码重新采集。没有将那一轮混成最终通过。

## 未验证

两个fixture在同一App里自动输入对方已知指纹，因此`realOutOfBandUserVerification=false`；未证明双Mac/Windows/多接口、真实Keychain/SecureEnclave、续证、断电/重启不对称恢复或生产权限。主会话双Ready只在独立网络probe已验证，UI没有假连接按钮；全业务撤销路径随main/Bulk/输入接入继续补。

本批无新资源基线；此前空闲RSS候选值仍未通过，OCR冷初始化间歇未完成仍未消除。完整产品替换目标保持，源码/界面边界见 [PAIRING_POC.md](../../../../native/macos/PAIRING_POC.md)、[DEVICES_DESIGN.md](../../../../native/macos/DeskFuseApp/DEVICES_DESIGN.md)。
