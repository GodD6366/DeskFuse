# 原生设备窗口的显式键鼠控制

Phase 0A。设备窗口已连接真实InputController/Target和显式MacInputCapture入口，默认不接收、不捕获、不注入。当前只能从界面明确开始；没有自动跨屏切换。UI接入通过构建/状态自检，**真实全局tap/HID及双Mac仍未验收**。

## 操作

连接前选择“本机接收控制的显示器”；连上已配对设备后交换经过input能力/session校验的显示器描述。每端目前只公告所选接收屏幕，含id、名称、Quartz全局bounds和拓扑代次。源端选择对端显示器，target本机必须明确勾选“允许这次连接控制本机”；本机允许接收时不能同时作为控制源。

“开始控制对端”先检查本机辅助功能/输入监控，不自动弹TCC提示；发送显式Request并等待Target实际线程Grant。随后Source Enter、创建独立deadline的capture tap，事件经有界batch进入Source累计Motion/可靠Transition。原生窗口提供两个系统设置入口；权限不足、按键未释放、安全输入、对端拒绝、连接失败各有可操作中文反馈，底部诊断/反馈保持可达。

Ctrl+Option+Command+Esc或“返回本机”先同步停止本地捕获，再等远端线程释放的Revoked。请求中取消直接关main；不会开始未知状态的输入。关设备窗口继续持有已active的main/控制，紧急返回仍由capture侧处理。断连/unpair/退出同步停capture/source/target，再await tap线程/Target执行线程；之后才关历史库或改信任。

本机显示列表/geometry变化每250ms检测后停止并断main，提示确认布局后重连；不会带旧generation偷偷继续拖动。当前显示器选择在连接期间禁用，变更需断开选择后重连。接收权限每批sink preflight并有250ms后台补充检查；权限丢失时释放可能被系统拒绝，仍按Target失败回报，不声称物理键已释放。

显示描述最多16项、总消息8KiB，id/name各128 UTF-8字节、无控制字符、id唯一、bounds有限/范围合法。空本机localizedName使用“显示器”，不让虚拟/无名屏幕阻断整个主连接；名称控制字符剔除并按UTF-8预算截短。显示ID只在本session拓扑内使用，不当跨重启持久屏幕身份。

源端按目标bounds夹取坐标，使用**实际夹取后的delta**累计及生成可靠anchor，避免越界后下次barrier跳到屏幕外的理论位置。仍缺DPI/加速/旋转/跨屏边缘、鼠标恢复位置和滚动phase完整矩阵，不能以基础鼠标路径当跨屏功能验收。

## 自检与边界

App程序化自检仅核对两个真实model都具备input handler、默认接收关闭、所选显示器通过认证连接交换，以及Source显式Request收到默认拒绝且没有创建capture。保留配对、剪贴板和main关窗/unpair闭环。渲染浅色/深色窄窗，未操作真实global tap或全局HID；此前固定当前App进程的OS键盘自检继续独立运行。

新增核心测试验证显示描述完整往返/截断尾界/空或重复id/无效geometry，和真实pinned Source在目标边界先夹取再累计，可靠Down/Up后的位移不漂移。

仍缺真实用户操作、辅助功能/输入监控授权与撤回、EventTap实际启停/超时/安全输入/紧急键、全局键鼠/其他应用、sleep/path变化、双Mac、布局自动跨屏、QUIC业务及性能。本轮没有开启自检全局捕获，也不读取用户当前键鼠或general pasteboard；开发App入口虽存在，其平台行为不能冒称已验收。
