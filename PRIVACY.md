# DeskFuse 隐私说明

[English summary](#english-summary) · [安全问题反馈](SECURITY.md)

本文描述 `main` 分支的行为。已发布版本可能不同，尤其是密码管理器复制的内容。

**请只配对你愿意共享剪贴板和键鼠控制权的电脑。** 首次设置默认开启剪贴板和键鼠共享。基础协作无需注册，已配对电脑通过加密连接直接交换数据。手机扫码快传、更新检查和官网访问使用不同的连接，详见下文。

## 谁能连接我的电脑？

- 局域网发现会让附近设备看到设备名称等连接信息。首次直接配对需要对方允许。
- **配对会加入可信设备网络。** 如果 A 已与 B 配对，再与 C 配对，支持网络成员同步的 B 和 C 可以自动互信并直连，无需再次点击允许。启用哪些功能和授予哪些系统权限，决定了这些电脑能做什么。
- 在「设备」中选择「解除配对」可关闭本机与该设备的会话，阻止它通过其他成员自动重新加入本机。若要移除一台旧电脑，请在其他成员上分别解除与它的配对，并在旧电脑上清理数据。

参见[设备信任协议](docs/v2-native/PROTOCOL_SPEC.md)和[解除配对说明](DeskFuseApp/Pages/DevicesPage.swift)。

## 密码和验证码会同步吗？

**有可能。** 剪贴板同步开启时，普通文本、图片、文件信息等可发送到其他设备，并进入本地和对端历史。较大的内容可在需要时传输。收藏、自定义列表和其中的内容也可在重连后同步。

- 从 1.0.0 起，在两端都支持敏感剪贴板同步时，可以同步不超过 1 MiB 的**带敏感标记的内容**。两端均不写入 DeskFuse 历史。Mac 的采集进程会把内容以明文写入仅当前用户可读写的临时文件，处理结束后尝试删除，异常退出时可能残留。接收端会将内容放入系统剪贴板，其他有权限的应用仍可能读到。
- [v0.14.9](https://github.com/GodD6366/DeskFuse/releases/tag/v0.14.9) 不支持上述敏感同步能力。当前版本不会通过这条路径向不支持的旧端发送带标记的内容。
- 从网页、短信或其他应用复制的密码和验证码可能属于**未标记的普通文本**。DeskFuse 无法保证自动识别所有秘密。需要保密时，先关闭剪贴板功能，优先使用密码管理器自动填充。重新开启前，用无敏感信息的内容替换系统剪贴板。

参见[剪贴板协议](docs/v2-native/PROTOCOL_SPEC.md#51-不可变-offer)和[复制处理](DeskFuseCore/Clipboard/LocalClipboardCapture.swift)。

## 其他功能会共享什么？

| 功能 | 共享范围与控制方法 |
| --- | --- |
| Mac 上的 Wi-Fi 环境 | 读取当前连接的 Wi-Fi 名称需要系统定位授权。[环境观察器](DeskFuseAppSupport/NativeWifiEnvironment.swift)不会请求位置坐标或扫描周围网络。可在系统设置中撤销授权。 |
| 键鼠共享 | 跨屏时，键盘输入、鼠标移动和按键会发送给被控电脑。Mac 需要相应的辅助功能等权限。已授权的主控在系统允许时仍可操作锁屏界面，解锁由操作系统验证。离开前如需停止控制，请关闭键鼠共享。详见[锁屏说明](docs/v2-native/LOCK_SCREEN_INPUT.md)。 |
| 远程桌面和应用 | 开启后，目标电脑上的画面可能包含窗口、通知和其他私人信息。Mac 录屏权限用于采集画面，辅助功能权限用于执行远程输入。可在被控端停止共享并在系统设置中撤销权限。 |
| 麦克风 | 开启麦克风共享并授予权限后，对端应用使用共享麦克风时可接收声音。不需要时关闭共享。 |
| 文件与暂存抽屉 | 主动发送的文件可保存到接收端下载目录。参与共享抽屉的电脑可查看暂存清单并取走文件。关闭抽屉不会撤回已保存的副本。 |
| 手机扫码快传 | [Mac](DeskFuseAppSupport/NativeLanWebService.swift) 和 [Windows](native/windows/ui/MobileShareSession.cs) 都使用局域网 HTTP。传输没有 HTTPS 加密。仅在可信私有网络中使用。持有有效二维码或链接的人可以访问共享内容，可能包括剪贴板历史。不要转发链接，用完关闭服务。 |
| [iOS 开发版](native/ios/README.md) | 遥控和远程桌面使用加密配对。手机只查看电脑画面，默认只读，离开画面即停止控制。私钥保存在本机钥匙串，配对记录保存在应用目录。手机不会自动读取或同步系统剪贴板。 |
| iOS 系统分享 | 使用上面的 HTTP 快传服务。主动允许后，分享扩展可在两分钟内通过本机钥匙串取用目标地址和快传凭据。也可直接粘贴快传链接。文件在扩展临时目录中暂存，发送完成或取消时清理。扩展没有遥控配对私钥。 |
| Mac 上的 AI 集成 | 启用[本机 MCP 服务](DeskFuseApp/Pages/AIIntegrationPage.swift)后，持主密钥的客户端可检索、读取和写入剪贴板、导出图片或请求发送文件。安装配套技能也会开启服务。第三方客户端可能把结果发送到其服务商。通过应用复制密钥或配置时，DeskFuse 会跳过历史和设备同步，能读取系统剪贴板的本机应用仍可能读取这些内容。 |
| 交给 AI | [仅本次选中](DeskFuseApp/AISelectionStore.swift)使用单独的临时凭据，只允许读取预览确认的文字和 OCR 并写回一份草稿。15 分钟后、写回、撤销、停用服务或重置密钥时授权失效。已持有主密钥或能直接使用 CLI 的客户端仍有原有权限。只接入可信客户端。 |
| AI 传输回执 | MCP 发送文件需经客户端表单或本机确认。通过 AI 集成或 CLI 发送的[回执记录](DeskFuseApp/AITransferStore.swift)保存在本机，含编号、设备标识、数量、时间和状态，不存路径与正文。24 小时后不可再查，在下次访问时清理。重置主密钥会清除回执。 |

## 数据存在哪里，怎样删除？

正式版默认数据目录为 [macOS](DeskFuseAppSupport/NativeAppIdentity.swift) 的 `~/Library/Application Support/DeskFuse-v2/` 和 [Windows](native/windows/src/app/native_api.cpp) 的 `%APPDATA%\DeskFuse\`。目录包含设备身份和配对资料，请勿把整个目录上传到问题反馈区或发给他人。

1. 先停止设备之间的同步。若关闭剪贴板会隐藏历史页面，请在清理前断开设备连接，保留本机历史访问。
2. 在剪贴板历史中选择并删除记录。删除列表只会移除分组。可在设置中调整历史保留策略，收藏、命名或已加入列表的记录可能跳过自动清理。
3. 在所有接收设备上分别检查历史记录、系统剪贴板、下载目录和另存的副本。解除配对或卸载应用不会远程擦除已传出的数据。
4. 两端的诊断日志最多保留 7 天。导出的 ZIP 需要自行保管和删除。提交反馈前检查日志和截图，移除设备名称、文件路径、剪贴板正文和密钥等敏感信息。

## 什么时候会连接外部服务？

- 检查公开版更新时，[Mac](DeskFuseAppSupport/NativeGitHubUpdateClient.swift) 和 [Windows](native/windows/ui/Updates/WindowsUpdateService.cs) 查询 GitHub Releases，必要时访问 `deskfuse.godd.cc` 镜像。服务方能收到请求 IP、所请求的版本或文件路径等网络信息。
- 通过官网下载网关获取安装包，或点击复制 Homebrew 命令时，网站可记录事件。复制按钮发送事件名称和版本标签，不读取你原有的剪贴板内容。[统计服务](web/worker/index.ts)按日期、事件、平台、版本、安装包名、分发来源和国家或地区汇总次数和字节数，事件日志还包含边缘节点。下载请求次数不能代表安装人数。网站也可按[构建配置](web/vite.config.ts)启用 Cloudflare Web Analytics。

## English summary

Pair only computers you trust. Clipboard and input sharing are on by default during setup. Members of the same trusted device network can introduce one another without another prompt. An authorized controller may operate a locked screen where the OS permits it.

Starting with 1.0.0, two compatible devices can sync marked sensitive items to the system clipboard without adding them to DeskFuse history. On macOS, the capture helper writes a private, unencrypted temporary file. Cleanup runs after processing but may be interrupted by a crash. This sync capability is absent from v0.14.9. Unmarked passwords and codes can enter ordinary history. Disable clipboard sharing before copying secrets. macOS location authorization is used to read the connected Wi-Fi name without requesting coordinates. Unpair and remove stored copies on each device.

Paired desktop sessions use encrypted direct connections. Phone transfers use local HTTP. Connected AI tools may forward data to their providers. Public updates contact GitHub or the DeskFuse mirror. The website can count downloads and Homebrew copy clicks and use Cloudflare Web Analytics. See [SECURITY.md](SECURITY.md) to report a concern privately.
