# DeskFuse v2 macOS 开发入口

鼠标档案同步与原始意图可靠输入已有实现，边界和待接硬件入口见 [MOUSE_INTENT_POC.md](poc/MOUSE_INTENT_POC.md)；尚未进行硬件或输入运行验收。

当前为 **Phase 0A 身份/配对模型、原生网络、输入与历史 App PoC**，最低声明 macOS 15 / Swift tools 6.2（Swift 6 语言模式，当前实测 Swift 6.4.2）。已有可运行的隔离开发 App，尚不能替换现用客户端。音频编码静态编译仓库内固定版本的 libopus（见 native/third-party/opus/PROVENANCE.md），不依赖 Homebrew 或运行时下载；不链接 v1 Rust、Go、WebView 或旧 App。v1 原目录、构建和发行入口保留。

```bash
swift test --package-path native/macos
swift run --package-path native/macos --configuration release deskfuse-input-poc
./interop/run-native-input-poc.sh
./interop/run-native-auth-poc.py
./interop/run-native-auth-poc.py --quic-channels
./interop/run-native-auth-poc.py --quic-channels --tcp-mux
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --clipboard
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --clipboard --history
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --clipboard --history --app
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --clipboard --history --app
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --input-platform --clipboard --history --app
# Explicit keyboard delivery to this test App process only; requires existing post-event permission.
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --input-platform --input-delivery --clipboard --history --app
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --pairing --input-platform --input-delivery --clipboard --history --app
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --pairing --pairing-ui --input-platform --input-delivery --clipboard --history --app
# Resource baseline: two five-minute OCR recovery windows, isolated test data.
./interop/run-native-auth-poc.py --quic-channels --tcp-mux --control --clipboard --history --app --resources
```

第三条命令运行输入测试、release 模型 PoC；第四条另执行 TCP/QUIC 真实 loopback mTLS。系统/SDK/编译器、源码哈希、原始日志及 JSON 结果保存在 `artifacts/v2-native/`；可以传入新目录，已有证据不会被覆盖。两个入口均不读取真实输入、不发送 CGEvent、不请求辅助功能权限。网络 PoC 只在 loopback 临时端口监听，结束时关闭；使用内存软件密钥，不写用户 Keychain，也不操作已安装的 v1 App。

## 原生开发 App

```bash
python3 interop/build-native-dev-app.py
open "artifacts/v2-native/DeskFuse Native Dev.app"
```

此入口只构建独立 bundle `cc.godd.deskfuse.v2.development`，ad-hoc 签名，版本 `0.0.0`，不安装或发布。输出路径禁止 `/Applications`，既有 App 必须标识匹配且未运行才替换。普通启动使用 `~/Library/Application Support/DeskFuse-v2-Development` 和专用 Keychain tag `cc.godd.deskfuse.v2.development.identity`；不读取 v1 数据。真实持久 Keychain 路径仍待交互验收。

本地签名安装包：`python3 interop/build-native-dev-app.py --lan`。ZIP 和 SHA-256 校验文件保存到 `dist/<版本>-build<构建号>/`，文件名为 `DeskFuse-<版本>-<架构>.zip`。构建不会安装或发布；显式指定 `--zip-output` 可覆盖 ZIP 路径。

从下载目录或磁盘映像打开发行版 `DeskFuse.app` 时会先显示安装窗口；点击「点击安装」，完成后点击「打开 DeskFuse」。已放在系统或个人「应用程序」文件夹的副本会直接打开主界面，开发版也不走安装流程。

菜单栏和 AppKit/SwiftUI 历史窗口支持**手动**记录当前 general pasteboard、分页搜索、收藏引用/离线收藏、文字/图片预览、复制及诊断/反馈。当前只接受单个文字、RTF/HTML、PNG/TIFF 项，本机采集总计不超过 128MiB，长期 provider 缓存仍不超过 8MiB；敏感标记、多项目和原始文件路径明确拒绝。未开启自动记录；输入控制只在显式授权/开始后开启，网络只在用户明确配对/连接时开启。外部应用的同步 pasteboard provider 读取发生在独立 actor，AppKit 返回数据后才能检查长度，尚不承诺外部 provider 的硬超时或内存上限。

本机图片详情提供“识别图片文字”。只在显式点击时，按需派生同 bundle 的 `DeskFuseOCRWorker`，经匿名管道处理已校验的 PNG/TIFF；主 App 不链接 Vision，worker单次结果后退出/reap，30s超时或取消杀死并回收。图片头限制 <=40MP、每维 <=32768，识别解码最长边缩至 2560。结果最多 1024 行/64KiB UTF-8，文字总存储 <=32MiB；达到上限明确拒绝，不删除原始内容。派生文字与原剪贴板 Offer/Blob 分开，进入独立 FTS/短词搜索，原图与原文字复制语义不变；“复制文字”显式发布识别结果。未识别、无文字、失败与部分结果有各自状态，无法保证任意图片/语言识别准确率。

完整数据/取消/版本升级边界见 [OCR_POC.md](poc/OCR_POC.md)。首轮本进程Vision基线未达候选预算，当前按需helper尚属评估；它是相同用户权限的资源隔离，不是沙箱。最终资源预算尚未冻结，需同时报告主App/helper/系统成本。

窗口关闭释放视图详情，历史会话与 provider 随 App 常驻；只监测剪贴板所有权变化以解除旧保护。退出等待正在进行的启动、物化未读 promise，然后关闭历史库；失败保留窗口并提供恢复入口。`Cmd-1` 打开历史、`Shift-Cmd-C` 复制历史选项、`Cmd-H` 隐藏 App，文本框沿用系统编辑菜单。

`--app` 会构建真实 .app 并运行 `--self-check`：临时私有数据库、独立命名 pasteboard、内存身份，不写 Keychain、不读取 general pasteboard、不启动网络。检查手动记录/详情/收藏/复制、图片缩略图、窗口重建、退出物化和启动中退出；保存浅色、深色窄窗及错误恢复的原生渲染 PNG。此证据不替代手动键盘、VoiceOver、真实应用粘贴矩阵或资源基线。

`--ui-gallery --evidence-directory <dir>` 只渲染主窗口全部页面（浅色、深色、1000×660 窄窗）以及多显示器布局、迁移、虚拟麦克风组件和自动规则面板，输出 PNG 供设计评审；使用临时历史库和内存身份，并用 loopback 与一个临时对端配对以显示已连接状态。它不做交互断言，不写 Keychain、不读 general pasteboard，也不能替代实机验收。

`--ui-preview` 用同一临时历史库和内存身份打开可交互的主窗口，不写 Keychain、不读 general pasteboard，用于在真实窗口里检查菜单、快捷键、侧栏切页、sheet 和辅助窗口。它不连接真实设备，也不代替实机验收。

`--resources` 另运行 `--resource-check`：同进程两个 loopback mTLS Control 端点保持双 Ready/心跳，包含真实 AppKit/SwiftUI/SQLite。测量关窗空闲 30s、20 次窗口循环、首次及 5 张不同图片 OCR 后 30s/5min；使用 `task_info(TASK_VM_INFO)` 分别记录 resident_size 与 phys_footprint，弱引用验证窗口/controller/model 的释放。每笔worker另报退出前RSS/footprint和reap状态，不把跨时刻样本相加当同时总量，也不计系统 Vision/WindowServer 等服务成本；不把系统模型warm状态当系统冷启，也不把指标超限转换成预算通过。

`--input-delivery`另运行`--input-delivery-check`：固定向当前测试App的PID post带标记的键盘事件，在AppKit local monitor记录后消费，不进入文本框。检查主动断连、自然TTL、owner停止三条Shift/A释放路径；不发光标事件、不走全局HID、不设global monitor，不读取general pasteboard或写Keychain。只用既有post-event权限，缺少权限直接失败。当前进程回执不等于其他应用/真实硬件/双机投递验收。

`Cmd-2`或菜单栏“设备与配对”打开原生窗口，首次读取同一开发Keychain身份，不在开窗时启动网络。点击等待才开最多120s TCP pair窗口，在对端手动输入本机LAN IP/该端口；也可本机输入对端地址/端口连接。发起端点击连接后，对端弹窗选择允许或拒绝；产品流程不显示或核对指纹。后台仍验证身份并经新pinned连接Complete保存信任，随后自动交换主会话端口并建立双Ready连接；保存信任本身不等于业务已授权。

已保存设备可单独等待/连接主会话，需使用对端主连接等待端口；真实pinned mTLS、双Ready及当前信任重读通过才显示“已连接·TCP”。已配对设备连接就绪且双方支持时默认自动同步剪贴板，可在设备详情单独暂停，重连按保存的设置恢复。键鼠控制仍有独立授权和启动流程。关窗保留active main，但停止未建立的等待/连接；解除配对先关目标关联main/pairing再移除本机记录，远端EOF关闭。详情及信任变更轮询边界见 [MAIN_SESSION_POC.md](poc/MAIN_SESSION_POC.md)。

双方都已配对、在线并开启剪贴板同步时，在一台 Mac 复制文件或文件夹，另一台 Mac 即可在 Finder 按 ⌘V 下载到当前文件夹；收到剪贴板清单时不会自动下载。首次使用会请求 Finder 自动化权限，按键监听沿用现有的辅助功能和输入监控权限。拒绝授权后，可在「系统设置 → 隐私与安全性 → 自动化」允许 DeskFuse 控制 Finder，或到「剪贴板」页点「下载并复制」，再到 Finder 粘贴。下载可取消；校验通过才保存，同名文件或文件夹自动追加「副本」序号，不覆盖现有文件。菜单栏右键菜单的「文件暂存抽屉」可收纳本机文件引用、整批拖出或发送到在线设备；可在「设置 → 通用」录制快捷键。

关设备窗口立即stop配对监听/连接，等待已开始的身份/会话准备收尾，防止关窗后才开始监听；App退出也等待清理。已保存信任位于独立开发目录的`Peers/trusted-peers.json`，只有显式“解除配对”确认后本地移除；它不删除对端记录。当前App的main/pairing解除前均关闭；Bulk/输入已接入同一撤销与收尾路径。身份Keychain持久读取和对端确认的双机流程仍待集中验收。

`--pairing-ui`另启动`--pairing-ui-check`，使用两套内存身份/临时私有目录和loopback，通过实际DevicesModel/窗口走完整核验动作，验证错误提示跨timer保持、单端Confirm不配对、双端保存/重读、本地forget与远端记录分离、关窗及准备中关闭回收，并生成浅色核验/深色窄窗错误/保存状态PNG。fixture自动提供已知指纹，不是人工带外核验或鼠标/键盘/VoiceOver验收；不点击写general pasteboard的诊断复制按钮。

## 当前代码

- `DeskFuseCore/Input/`：接收端租约、绑定、累计位移/滚动、可靠屏障、最终快照和释放模型。
- `InputExecutionThread`/`MacInputEventBuilder`/`MacCGEventSink`：专用线程+有界命令/遥测队列、单调timer、溢出/失败的撤权和独立紧急释放；物理HID映射、真实CGEvent批次构造、modifier/拖动/滚动精度。默认probe不post，实际OSsink尚未接App或网络，详见 [INPUT_PLATFORM_POC.md](poc/INPUT_PLATFORM_POC.md)。
- `DeskFuseCore/Identity/`：Security.framework 软件 P-256、短期自签证书、标准 SPKI SHA-256、完整指纹与证书有效性/自签名校验；另提供 v2 专用 Keychain tag 的加载入口，持久 Keychain 路径尚待 App 内实测。
- `DeskFuseCore/Pairing/`：双端确认、受限 PendingPin、新 pinned 连接 Complete、本地原子信任文件，以及独立的双端 Ready 门禁。只持久化已提交/撤销 pin，不保存 pending 状态。
- `PairingSession`/`NativePairingNode`/`NativePairingChannel`：本地窗口、受限消息、当前socket身份绑定、FIFO本地核验/网络事件、独占trust写者、新pinned连接Complete实际写回执、事务化提交、取消/期限/资源回收。DevicesModel/View已接原生核验/信任列表/本地forget；main双Ready仍由独立网络探针验证，见 [PAIRING_POC.md](poc/PAIRING_POC.md)。
- `DeskFuseCore/Clipboard/`：不可变 Offer/representation/Blob 元数据与内容 hash，<=16KiB UTF-8 内联，下载长度/哈希验证，有界本地内存缓存；真实 `NSPasteboardItemDataProvider` 在同步回调中只读取缓存，miss/过期等通过独立状态记录。后台准备完成后检查完整 Offer 与 pasteboard generation 才回写。
- `ClipboardHistoryStore`：actor 单写 SQLite WAL/FTS5 trigram，系统 `libsqlite3`，无第三方运行时；内容去重的历史与不可变 Offer 映射分离，<=64KiB 内容存库，其余按 SHA-256 存外部文件。保留承诺、当前剪贴板、收藏和活跃读取受保护，容量不足明确拒绝；同目录 flock 防止多实例恢复/GC 冲突。本机完整准备支持 <=128MiB；远端大对象已接流式写盘，整库物理磁盘预算尚未完成。
- `DeskFuseAppSupport/`：独立于窗口的历史会话、手动剪贴板捕获、后台校验/缩略图、受控OCR worker client、收藏分页和恢复文案；`DeskFuseOCR/`/`DeskFuseOCRWorker/`仅负责单张本地识别；`DeskFuseApp/` 提供实际菜单栏与原生窗口，见 [界面约束](../../DeskFuseApp/DESIGN.md)。
- `DeskFuseCore/Transport/`：TCP/QUIC TLS 1.3 参数、双向证书与 pin 校验、配对窗口期限；未知身份不能使用业务 ALPN。
- TCP 传输提供增量帧解析、OPEN 双向窗口、独立逻辑字节流、FIN/RESET fence、消费返还信用、加权调度和有界队列。`NativeTCPPeer` 持有真实 socket、计时器、read 和单笔 write；上层 `NativeControlPeer` 已接双 Ready，租约及各类业务路由仍待接入。
- `ControlMessage`/`ControlSession`/`NativeControlPeer`：4B 长度前缀有界重组、Hello 版本/能力/方向接收上限、随机 session/generation 与双 Ready；从当前 TLS socket metadata 重新检查实际证书 pin，不以监听器共享 observer 关联身份。基础默认只开放心跳；字节投递探针显式启用且不授予业务权限。App剪贴板使用独立能力和类型化消息，输入/文件仍未接入。详见 [控制会话边界](poc/CONTROL_POC.md)。
- `Tests/DeskFuseCoreTests/`：故障与边界测试。
- `Tests/InputPoC/`：可独立执行的报告程序，包含 1,000 个固定种子的丢包/乱序/重复/未来屏障轨迹，以独立事件接收器积分核对结果。
- `Tests/InputPlatformPoC/`：release模式在专用线程构造真实CGEvent，检查idle TTL、断连、128条队列溢出与不支持键；未post、未捕获或提示权限，不代表目标应用投递已验证。
- `Tests/NetworkPoC/`：本机 TCP/QUIC 的正常双向 pin、两端错误 pin、缺少客户端证书、有效/过期配对窗口；正向检查双方实际 TLS 1.3 和 ALPN，再验证回显。
- `Tests/QUICChannelsPoC/`：三个独立双向探针流、1MiB Bulk 和 Datagram 同连接往返。使用公开 Network C 接口取得实际 flow 类型并完成收发，不依赖私有对象桥接。写入按 <=32KiB 单笔完成回调节流。
- `Tests/TCPMuxPoC/`：真实 mTLS 上 1MiB 分片/信用恢复、Control/Input 回显、服务端偶数 ID 流、取消及 FIN 结算；对照哈希和队列峰值。探针字节不是冻结后的业务消息。
- `Tests/ControlPoC/`：真实 pinned mTLS 上双 Ready、1MiB 完整控制消息、方向接收预算、双向 Pong、本地撤销/远端 EOF；恶意/不完整握手和未支持流明确关闭，不把 TLS `.ready` 计作业务已就绪。
- `Tests/PairingPoC/`：真实初次pair TLS→双端本地核验→新pinned pair Complete→双端durable trust→新main双Ready；另覆盖单端确认/取消/到期/已知pin拒绝。fixture本地核验不算人工带外核验或双机验收。
- `Tests/ClipboardPoC/`：独立命名 pasteboard + 并发子进程，验证缓存命中、未下载返回 nil、显式物化后重试、过期/离线和新复制隔离；不读取或覆盖用户当前 general pasteboard，子进程有超时回收。
- `Tests/HistoryPoC/`：10,000 条、2,000 张 ImageIO 实际编码 PNG，真实 WAL/FTS、外部 Blob、旧 Offer/去重、重开和历史到原生 provider 的验证；分开记录首次查询、100 次热搜索 P95，不冒充冷盘或 UI 性能。

所有类型目前用于探索草案，不是 Phase 0B 的冻结合同；网络解码必须经过对应有界边界校验，不得把内存模型或fixture当作冻结的对外协议。暂不创建只有空目录的 App、HAL、Windows 工程或 `spec/`；对应 PoC 开始时加入可运行实现。

新增主连接剪贴板支持：设备窗口每连接默认拒收，明确开启后接收历史引用；用户手动发送当前剪贴板、下载 <=1MiB 内容并复制。到达和下载均不自动覆盖general pasteboard，显式重分享新建当前发送者的不可变Offer。绑定/队列/保留期和未完成范围见 [CLIPBOARD_EXCHANGE_POC.md](poc/CLIPBOARD_EXCHANGE_POC.md)。`--pairing-ui`现在同时验证实际App的这一闭环。

输入租约消息与独立可靠/Motion通道路由见 [INPUT_WIRE_POC.md](poc/INPUT_WIRE_POC.md)。只有显式协商input的开发owner可用；App设备窗口已接显式授权入口；路由fixture本身不授予本机控制或OS输入权限。

本机授权Target和线程受理回执见 [INPUT_TARGET_POC.md](poc/INPUT_TARGET_POC.md)。统一脚本`--app --network-input`只启用pinned loopback到同一App进程的标记键盘投递，验证默认拒绝、线程Grant、断连/TTL/本地撤回释放；普通App已有显式input入口，但自动自检没有全局捕获/投递。

源端租约与可靠屏障见 [INPUT_CONTROLLER_POC.md](poc/INPUT_CONTROLLER_POC.md)：显式Request、保守本地TTL/自动续约、累计Motion与可靠Transition、释放确认；`--network-input`同时验证真实源端owner到自有App队列。普通App输入UI与捕获入口已接入，平台行为仍待实机验收。

系统捕获基础见 [INPUT_CAPTURE_POC.md](poc/INPUT_CAPTURE_POC.md)：独立截止门禁、有界队列/相邻Motion合并、物理事件转换与紧急返回。当前仅构建和合成测试，不自动启动tap；普通App控制UI已接入，TCC/真实捕获仍待验收。源端增加50ms可靠快照，模拟丢弃最终Motion可补齐累计位移。

设备窗口的显式接收/开始/返回、本机所选显示器公告和权限入口见 [INPUT_CONTROLS_POC.md](poc/INPUT_CONTROLS_POC.md)。启动/连接不自动捕获；自动自检只验证默认拒绝和界面，不开启global tap/HID，真实双Mac及应用矩阵仍缺。

流式Blob接收存储见 [STREAMING_BLOB_POC.md](poc/STREAMING_BLOB_POC.md)：已有Offer按64KiB分块写盘/hash/完整后原子登记，4个writer/超时/保护/回滚恢复。网络独立 Bulk 已接入；当前 App 完整准备上限128MiB，provider长期缓存8MiB，详见 [LARGE_CLIPBOARD_POC.md](poc/LARGE_CLIPBOARD_POC.md)。

独立TCP Bulk绑定见 [BULK_SESSION_POC.md](poc/BULK_SESSION_POC.md)：相同peer重新mTLS，绑定当前main session/generation/ticket并经main确认，之后才开放有界载荷；主关闭同步停child。普通App尚不协商bulk，也未接Blob/file业务，1MiB下载限制仍保留。

## 调用责任

`bindAuthenticatedSession`、`grant` 和 `renew` 是后续认证及本地授权层的调用边界，**没有实现 mTLS、配对、跨 Target 仲裁或来源认证**。不能将网络输入直接映射成这些调用；`DeviceID` 的 32 字节检查也不证明私钥持有。

状态机由一个输入执行线程同步拥有；返回的 `injections` 是不可交错的有序批次。所有调用结果中的释放事件都必须执行，包括拒绝包、计时器和换代路径。实际 sink 必须在队列满或注入失败时撤权并执行紧急释放，不能把批次中的 KeyUp 静默丢掉。当前专用线程和原生sink已可构造，默认PoC只检查CGEvent字段，不post；因此仍不宣称真实按键已释放。

`NativeTLS` 负责证书层，不能替代 `PeerTrustStore`、配对状态及 `SessionReadiness`。网络适配器必须只在本地开启窗口时创建配对监听器/接受未知 pin，到期关闭监听；配对 ALPN 只路由配对消息。身份撤销后还必须关闭已有连接、撤回输入并取消数据访问。单端 `.ready` 不代表对端已经接受本机证书；loopback 中确实观测到客户端 `.ready` 后服务端仍拒绝客户端证书。

配对的 `verifyLocally`/`cancelLocally` 只连接本地用户操作；远端 Confirm/Cancel/Complete 使用带 context、已认证身份及本地 connection ID 的独立入口。持久化写入先同步临时文件，再原子替换并同步目录，写入失败不在内存发布信任；断电耐久性尚需故障实测，不能只以单元测试替代。

适配层必须使用接收端同一个单调时钟，并在无流量时持续调用 `tick`；仅靠来包检查 TTL 无法保护对端强杀。断连、权限/拓扑变化、代理死亡和队列溢出调用撤权入口；路径更换会释放旧状态，新 lease + Enter 才开放输入。

剪贴板回调不等待网络、MainActor 或磁盘；需要下载的内容由上层提供明确操作，下载完成后重新发布/重试。已 materialize 的缓存不会仅因来源保留期结束而丢失；撤销也不能撤回 AppKit/目标应用已取得的字节。历史从磁盘读取并校验后才进入内存缓存/provider；每份 PreparedClipboard 缓存仍限8MiB；超过此限、总计<=128MiB的内容完成校验后用非promise的系统数据发布，不保留大provider缓存。流式Blob与文件传输引用已有独立路径，文件尚未并入历史；OCR仅处理本地已校验内容。

历史库使用独立 v2 目录，`close()` 后释放目录锁；已存在的 lock 文件不代表进程在线。`protectCurrent` 的 token 在重启后仍保留，App 必须重新核对 pasteboard generation 并释放过时保护。活跃读取 token 只属于当前进程；重启清理遗留读取 pin，所有未撤回 Offer 保守重新保留完整期限，避免用墙钟跳变提前清理。网络 BlobPull 仍需独立会话授权，再使用有保留期检查的读取 token；`prepare(historyID)` 仅用于本地历史访问。

`HistoryLimits.bytes` 当前计数唯一内容的 payload 字节，不含数据库/FTS/WAL 开销，不能当最终整库磁盘上限。元数据条目、Offer alias、当前保护与活跃读取均有独立数量限制；大对象流式落盘、可用磁盘空间预检及整库预算是后续门禁。读到损坏 Blob 会去掉本地可用记录并抛完整性错误，收藏选择保留，UI 应展示需重新下载/失败。

历史 schema 2 在事务内为 schema 1 增加 `history_ocr` 与独立 FTS；重开保持原 Offer/Blob/文本索引。历史淘汰同步清除派生文字和 OCR FTS。OCR 64KiB/条与 32MiB 总量只是派生 payload 上限，仍不等同完整 SQLite/FTS/WAL 磁盘预算。

## PoC 临时决策（尚未冻结）

- 每 lease 的首个 epoch 为 1，可靠 Transition 每次加 1；全 lease 的 motion/control 序号独立递增，跨 epoch 不归零。最大 u64 值保留，禁止回绕。
- 累计四维量每 epoch 归零。Transition 必须提供不早于已应用水位的最终样本；同一水位的累计量必须相同。无运动 epoch 可沿用 motion 水位并提供零累计；零序号快照只允许零累计。
- 未来样本每 epoch 仅保留最新一份，最多未来 64 个 epoch，100ms 从**首个样本**到达计算。替换不能无限续期；超限/超时请求快照，单 lease 累计三次异常即撤权。
- TTL 为接收端单调毫秒，上限暂取 2,000ms，Motion 不续期。时钟倒退撤权。结束/重置/撤权后不允许原 lease 重新 Enter。
- 同 session 记录最多 4,096 个用过的 lease ID，拒绝复用；到限必须重新建立随机 session，防止历史集合无界增长。真实 session/lease ID 必须使用 CSPRNG；报告固定 ID 仅为复现模型。
- 有限数值与资源范围暂用于 PoC 防护，不代表正式坐标、滚动单位或性能预算；鼠标配置意图、平台 HID 映射和原生注入另做验证。
- 可靠流回放、非法屏障和互相矛盾的最终累计值按故障撤权；旧/重复 Motion 丢弃，绑定不符不改变当前控制者状态。

下一步及设备门禁见 [开发状态](IMPLEMENTATION_STATUS.md)。

剪贴板 >1MiB 内容已接按需独立 Bulk 下载：当前 main 确认 ticket 后，按已公告 Offer/Blob 授权，16KiB stop-and-wait 流式写入；完整 hash/fsync/事务后才发完成回执，显式复制前不覆盖本机剪贴板。撤权、超时、Bulk EOF 与退出清理临时写入；Bulk 故障保留 main/输入，并可显式重新下载。存储对象可分块重新分享，普通捕获现支持128MiB，provider缓存仍为8MiB；较大内容使用非promise发布，见 [LARGE_CLIPBOARD_POC.md](poc/LARGE_CLIPBOARD_POC.md)。详情见 [CLIPBOARD_BULK_POC.md](poc/CLIPBOARD_BULK_POC.md)。

文件/文件夹发送端已加入不可变相对清单与私有完整快照、固定块读取、配额/目录独占/读取保护，包含12MiB分块验证。尚未接App/网络或目标端物化，不把它当成已能跨设备传文件；见 [TRANSFER_SOURCE_POC.md](poc/TRANSFER_SOURCE_POC.md)。

2026-11-22 配对流程修订：发起端请求，接受端原生弹窗允许/拒绝；不再显示/输入指纹，名称仅作显示，后台保留证书身份/context/pinned Complete及主会话双Ready。此前文档中的双端指纹交互为历史实现。当前仅编译检查，新弹窗与拒绝/取消/到期等统一留待集中测试，不沿用旧证据作为本次通过结论。

文件网络业务已接入当前main公告/Bulk对象路由和设备窗口的显式发送/下载/续传/取消/复制本地文件/清理入口；配对不等于文件接收授权，开关每次默认关闭。App级存储保留进度跨连接恢复，文件URL只在完整物化后发布。当前仅编译，集中测试未开始，不能据此称实际双机文件功能已验收；见 [TRANSFER_NETWORK_POC.md](poc/TRANSFER_NETWORK_POC.md)。

自动历史记录与每连接自动剪贴板同步已加入显式开关，默认关闭；开启后250ms观察新复制，敏感/自身origin跳过，接收下载按generation/同步epoch防止覆盖本机新复制。默认手动模式不变，文件仍显式操作。仅编译检查，未运行实际监听或测试；见 [AUTOMATIC_CLIPBOARD_POC.md](poc/AUTOMATIC_CLIPBOARD_POC.md)。

局域网发现已接NWBrowser和用户主动等待时的DNS-SD广告，列表可直接请求配对/连接；配对保存后自动经context绑定端口建立main，双Ready后停止pair资源。手动地址保留，发现名称不授予信任。仅编译未启动或测试；见 [DISCOVERY_POC.md](poc/DISCOVERY_POC.md)。

输入现公告最多16个本机接收显示器，仍只有一个活跃lease；新增显式方向/屏幕选择的自动跨屏，边缘比例映射、按住不切换、返回等远端释放确认再复位。仅全部产品编译，未运行全局tap或光标操作；见 [SCREEN_CROSSING_POC.md](poc/SCREEN_CROSSING_POC.md)。

最新设置与登录项入口见 [SETTINGS_POC.md](poc/SETTINGS_POC.md)；自动历史可显式开启并持久保存。上文早期PoC证据仅代表当时版本，后续功能进度以 `docs/v2-native/IMPLEMENTATION_STATUS.md` 为准。

QUIC业务与独立Bulk的当前入口和限制见 [QUIC_BUSINESS_POC.md](poc/QUIC_BUSINESS_POC.md)；全部产品仅构建通过，旧通道echo不代表当前业务已验收。

输入执行回执的协商、采样和测量边界见 [INPUT_RECEIPTS_POC.md](poc/INPUT_RECEIPTS_POC.md)。

同一进程已知端点的有界重连与授权边界见 [RECONNECT_POC.md](poc/RECONNECT_POC.md)。

配对/main/Bulk/重连的精确接口约束见 [NETWORK_ROUTES_POC.md](poc/NETWORK_ROUTES_POC.md)。

「设置 → 通用 → 保持唤醒」默认关闭。可在键鼠控制或被控制期间保持唤醒，也可手动选时长；菜单栏右键可快速开关，开启时使用上次手动时长（默认 30 分钟）。手动保持唤醒不会随 App 重启恢复。
