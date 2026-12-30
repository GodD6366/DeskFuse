# 安全反馈与信任边界

请通过 [GitHub 私密漏洞报告](https://github.com/GodD6366/DeskFuse/security/advisories/new) 提交受影响版本、平台、最少复现步骤和可能影响。请用合成内容代替真实密码、剪贴板、文件、配对身份和密钥。入口不可用时，可发起仅请求私下联系的 Issue，勿公开未修复漏洞的复现细节。

Please [report vulnerabilities privately](https://github.com/GodD6366/DeskFuse/security/advisories/new). Include the version, platform, minimal reproduction using synthetic data and likely impact. If unavailable, open a contact-only issue. Keep sensitive details, credentials, clipboard contents and identity files out of public reports.

当前主要跟进开发分支与最新发行版。旧实验版本没有长期支持或响应时限承诺。

## 设备信任

- 发现信息与设备名称仅用于识别候选设备。首次直接配对由一端发起，另一端允许。请在两端确认请求时间及设备，防止误接。已信任的设备可以引入其他成员，详见[隐私说明](PRIVACY.md)。
- v2 使用 P-256 设备身份。业务连接通过 TLS 双向认证校验设备公钥指纹，发现记录不能代替认证。换密钥需要重新配对。详见[协议](docs/v2-native/PROTOCOL_SPEC.md)。
- Mac 正式版身份文件位于 `~/Library/Application Support/DeskFuse-v2/identity.p256.key`，Windows 默认身份文件位于 `%APPDATA%\DeskFuse\identity\identity.pem`。不要上传身份目录或删除密钥排查连接故障。如误配，请解除配对并检查网络内其他设备的信任关系。
- 键鼠共享可作用于锁屏界面。敏感剪贴板标记可排除历史记录，仍可能允许同步。手机扫码传输使用局域网 HTTP。各功能的边界与关闭方法见[隐私说明](PRIVACY.md)。

## 贡献和分发

外部 PR 运行静态检查。维护者应先检查工作流和依赖变更，禁止在持有签名材料或可访问内网的自托管执行器运行不可信代码。凭据只使用受控环境或独立的本地凭据存储。签名和公证要求见[发行指南](docs/RELEASING.md)。Windows Beta 安装器目前没有 Authenticode 签名，校验和只能核对文件一致性。
