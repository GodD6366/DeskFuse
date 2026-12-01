# 虚拟麦克风 App 一键管理入口

团队签名与正式发布包在打包阶段（`interop/build-native-dev-app.py`）会自动编译并用与主 App 相同的证书签名 `DeskFuseAudioBroker`、`DeskFuseV2AudioDriver.driver` 与 `DeskFuseAudioBroker.build.json`，随 `manage-v2-audio.sh` 与 `com.deskfuse.v2.audio.broker.plist` 一起内置到 `Contents/Resources/AudioTools/`。

主窗口的“麦克风共享 → 使用端”直接显示驱动状态和安装按钮；“设置 → 故障排查与维护”也进入同一页面。安装、升级和修复只出现一次 macOS 管理员授权，不另开 DeskFuse 窗口或确认。被控端弹出授权框时，DeskFuse 不会主动交还键鼠控制。卸载在页面内确认。

- 安装后重启系统音频服务；只有 broker 已加载、驱动声明了读取音频所需的服务且 Core Audio 能找到 v2 输入 UID，页面才显示就绪。旧版动态命名麦克风不触发 v2 音频共享；迁移后可在应用中选择 DeskFuse Mic，也可在页面内设为系统默认输入。
- 安装、升级和修复在同一授权事务中暂存通过路径、bundle ID 和签名校验的 v1 HAL 驱动（`/Library/Audio/Plug-Ins/HAL/DeskFuseMicrophone.driver`），等新服务和 v2 输入设备都成功注册后删除备份。若服务无法加载、系统音频服务无法重启或 v2 设备未注册，则恢复原驱动和服务。身份不符的文件和符号链接不会移除；取消授权不会进行文件操作。
- 本机键鼠、剪贴板和其他 DeskFuse 会话不需要关闭。
- CLI 运维工具 `scripts/v2-audio.py` 仍保留在仓库中供命令行调试与 CI 检验使用。
