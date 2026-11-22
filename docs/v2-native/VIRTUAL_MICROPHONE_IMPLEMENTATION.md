# 一期虚拟麦克风驱动与共享内存

> 状态：v2 独立 HAL 插件、root XPC broker、按用户隔离且创建后立即 unlink 的 POSIX shm、固定槽 SPSC PCM 队列、AppSupport 发布端和 `AudioRenderSink` 适配已实现；**只完成双架构编译、Swift 6 类型检查和 clang 静态分析**。没有加载驱动、启动 broker、创建共享内存、打开音频设备、启动 App、运行测试或 PoC，也没有安装/签名/公证或双机实机验收。编译通过不等于驱动可用。

## 1. 范围与结论

本阶段新增或修正：

- `native/macos/AudioDriver/**`：raw `AudioServerPlugIn` C11 驱动，独立 bundle 身份 `com.deskfuse.v2.audio.driver`，设备 UID `com.deskfuse.v2.virtual-microphone`；
- `native/macos/CAudioRing/**`：C11 固定槽单写单读 PCM 队列、fd 采纳、布局封印、epoch/心跳/代次和失败静音；
- `native/macos/AudioBroker/**`：root XPC broker、严格最小协议、按 uid 的 publisher lease、跨进程 `flock`、LaunchDaemon plist；
- `native/macos/DeskFuseAppSupport/NativeVirtualMicrophone.swift`：显式 `open/write/close` 发布端、主 session 端点绑定、`AudioRenderSink` 适配和非 RT 合同；
- `scripts/build-v2-audio-driver.sh`、`scripts/build-v2-audio-broker.sh`：只构建/stage；
- `scripts/install-v2-audio-broker.sh`：带显式 `--confirm-install` 的安装草案，本阶段未执行；
- 本文档。

未修改 `native/macos/Package.swift`，因此新目标尚未进入 SwiftPM 产品路径。`NativeVirtualMicrophone.swift` 用 `#if canImport(CAudioRing)` 包住；在 Package.swift 增加依赖前，该文件在当前 App target 中编译为空，不会破坏既有 SwiftPM 构建，但这些 API 也尚不可用。未修改其它音频 Core、App、Transport 或旧驱动源码。

本轮修正的主 Agent 审查项：

1. 删除 `0666` 命名 shm 和“nonce 当作 auth”的错误模型；
2. 用固定槽 SPSC 队列替换覆盖写的普通 float 槽；
3. 用 broker lease + `flock` + 连接生命周期替换 heartbeat 抢占；
4. 在 mmap 前限制 fd 大小并校验 owner/mode，所有边界使用封印的不可变布局；
5. 用 RT 非阻塞 `trylock` 串行化 `DoIOOperation`，StopIO/maintenance 用阻塞侧回收 reader；
6. 修正 Swift `Mutex` 的 RT-safe 错误宣称；
7. 确认源码中的异常符号只是显示层混淆，原始字节仍是系统随机函数；修正重复 overrun 计数。

## 2. 固定旧源码与协议引用

旧版 DeskFuse 麦克风驱动来自仓库历史提交 `2d5471c0` 的 `vendor/roc-vad/`，其来源和修改记录见该提交中的 `vendor/roc-vad/DESKFUSE-MODIFICATIONS.md`：

- 上游 Roc VAD v0.0.4，commit `19d621a8364b0d6f44969c340bdc59fe891981c8`；
- DeskFuse 私有 bundle/设备身份来自 `resources/microphone/driver-identity.json`：
  - v1 bundle：`com.deskfuse.microphone.driver`
  - v1 UID：`com.deskfuse.microphone.input`
  - v1 CFPlugIn UUID：`E88452E3-1C2E-42C1-A1A4-7B496BC3D527`
- 旧驱动安装入口 `resources/microphone/manage-driver.sh` 只按 Bundle ID 校验后安装/卸载，并执行 `codesign --verify --deep --strict`、`chown root:wheel`、`chmod u=rwX,go=rX` 和可选的 `killall coreaudiod`。

本实现直接参考的旧代码位置：

| 旧文件 | 本实现保留的边界 |
|---|---|
| `vendor/roc-vad/driver/request_handler.cpp` 的 `OnReadClientInput` | HAL 输入读回调只从有界历史/PCM 源取数据；旧实现按 HAL 时间戳从 `RingBuffer` 读，欠载保持静音 |
| `vendor/roc-vad/driver/ring_buffer.cpp` | 有界绝对帧历史、请求大于历史时保留最新样本、越界读补静音 |
| `vendor/roc-vad/driver/device.cpp` | 48 kHz、Float32、packed、native-endian、mono/stereo 的 stream format；`CanBeDefault`、`CanBeDefaultForSystemSounds`、`EnableMixing` |
| `vendor/roc-vad/driver/Info.plist.in` | `CFPlugInFactories`、`CFPlugInTypes`、`AudioServerPlugIn_MachServices`、`sandboxSafe` 的 bundle 结构 |
| `vendor/roc-vad/driver/receiver.cpp` | 旧驱动在 HAL 读路径里调用 Roc 接收；v2 **不**把网络/编解码放回 RT 回调，改由 App 发布已解码 PCM |

旧驱动在 HAL 读回调内调用 `net_transceiver_->read()`，其中 receiver 会进入 Roc 网络读取。v2 明确拆开：网络、Opus、jitter/PLC、授权和主 session 属于 App/Core；HAL 回调只读取已写入共享内存的 PCM。

v1 与 v2 身份独立，因此 v2 不会与仍安装的 v1 驱动共用 CFPlugIn UUID 或设备 UID；两者可以同时被 coreaudiod 看到。用户侧是否显示两个输入设备、默认设备选择如何迁移，不属于本阶段验证。

## 3. 进程与数据流

```text
远端 PCM
  -> DeskFuseCore AudioSinkSession（授权/主 session/jitter/Opus/漂移/DSP）
  -> NativeVirtualMicrophoneRenderSink
  -> NativeVirtualMicrophonePublisher
  -> XPC: app -> root broker（cookie-cutter 最小协议）
  -> broker: 创建 shm，chown _coreaudiod，chmod 0600，立即 shm_unlink
  -> broker: 把 fd 交给 App
  -> App: mmap、封印 header、写入固定槽 SPSC 队列
  -> XPC: coreaudiod -> broker（reader 角色）
  -> broker: 把同一对象的 dup fd 交给 coreaudiod
  -> DeskFuseV2AudioDriver.driver（coreaudiod 托管）
  -> DoIOOperation(ReadInput)
  -> 使用虚拟麦克风的应用
```

约束：

- 网络、Opus 编解码、抖动缓冲和授权都不进入 HAL 驱动；
- HAL 驱动只做 ring 映射、原子读、声道适配和静音回退；
- App 端不是实时线程；`Swift.Mutex` 可能阻塞，`write` 合同明确不是 RT-safe；
- 驱动不读取 `/Library/Audio/Plug-Ins/HAL` 中已有驱动，不扫描 CoreAudio 设备，不安装或更新系统组件；
- broker 不存在、未安装、未签名或未配置 peer requirement 时，App 和驱动都失败关闭，不会退回到世界可写的 shm。

## 4. 安全模型

### 4.1 威胁

旧实现的 `/deskfuse.v2.virtual-microphone.pcm` 以 `0666` 创建，本机任意用户都能打开并写入 PCM。`nonce` 只有诊断意义；驱动无法预知 nonce，因此 nonce 不能作为认证或防注入机制。

### 4.2 生产路径

生产路径只允许 broker 中介：

- broker 以 root 运行，LaunchDaemon 身份 `com.deskfuse.v2.audio.broker`；
- App 连接 `com.deskfuse.v2.audio.broker.app`，coreaudiod 连接 `com.deskfuse.v2.audio.broker.coreaudio`；两个 listener 分别绑定不同的代码签名 requirement；
- App listener 还要求 `xpc_connection_get_euid(peer) == 当前 console user`；reader listener 要求 euid 为 `_coreaudiod`；
- broker 用 `shm_open(name, O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC, 0600)` 创建对象，`ftruncate` 到封印布局大小，`fchown` 给 `_coreaudiod`，`fchmod 0600`，然后立即 `shm_unlink(name)`；
- 之后对象没有可解析的名字，只有 broker、通过代码签名验证的 App 和 coreaudiod 持有 fd；其他本机进程既不能按名字打开，也没有 fd；
- App 和 driver 都在 `mmap` 前 `fstat`：大小必须等于封印布局且 `<= 64 MiB`，group/other 权限位必须为 0，owner 必须是 root、当前 euid 或 `_coreaudiod`；
- header 带 `DFAR_SECURITY_BROKER|DFAR_SECURITY_LAYOUT_SEALED` 和布局 checksum；broker 在 `ready` 阶段用 `pread` 验证 magic、版本、大小、槽参数、owner、lease token、broker generation 和 checksum；不匹配就撤销 lease；
- `nonce` 只用于诊断和区分对象，不参与认证。

### 4.3 单写者与跨进程互斥

- broker 在串行队列里维护每个 uid 唯一的活动 lease；
- lease 创建时 broker 在 `/var/run/deskfuse-v2-audio/<uid>.lock` 上持有 `flock(LOCK_EX|LOCK_NB)`，直到 App 显式 release 或 XPC 连接失效；
- App 只能在 lease 有效期内拿到 fd；第二个 publisher 在同一 uid 上得到 `DFAB_ERR_BUSY`；
- broker 是唯一的创建者和撤销者，不存在“publisher 按名字匹配后 unlink”的 TOCTOU；
- App 端 XPC lease 连接失效时，`dfab_lease_is_valid` 变为 false，`publisher_is_current` 返回 closed；`write`/`keepalive` 得到 `DFAR_ERR_CLOSED`，App 不会继续把旧 ring 当成有效发布目标；
- 心跳只用于 App 异常退出后让 reader 在 750 ms 内静音；它不授予所有权，也不作为互斥；
- App 正常 `close` 先标记 `publisher_state=closed`、清 `writer_epoch`，再释放 lease；broker 在 release/invalidation 时也会在自己的 fd 上把 `publisher_state` 置 closed、清 `writer_epoch` 和 heartbeat，然后关闭 lease fd。对象在 App/reader 的 fd 都关闭后回收，reader 在心跳停止后静音。

### 4.4 默认门禁

- 未安装 broker：`dfar_publisher_open`/`dfar_reader_open` 返回 broker/security 错误，不创建 ring；
- broker 的 peer requirement 为空或不匹配：连接被拒绝；
- 不是 console user 的 App publisher：拒绝；
- 不是 `_coreaudiod` 的 reader：拒绝；
- fd 大小、owner、mode、header 封印、layout checksum 任一不符：拒绝；
- 没有通过 `DFAR_ENABLE_INSECURE_DIRECT_SHM` 之类的运行时开关放宽权限；源码中不存在命名 shm 直连路径。
- 旧实现的 `/deskfuse.v2.virtual-microphone.pcm` 不再被任何新代码打开；它不会自动变成新 ring。升级后可由管理员确认无旧进程使用后手动 `shm_unlink`/重启清理，不能把它当作兼容入口。

### 4.5 仍然缺失的系统证据

- 没有实际安装/签名/公证 broker，也没有 `launchctl bootstrap`；
- 没有验证显式 requirement 字符串与真实 App/coreaudiod 签名完全匹配；
- 没有验证 coreaudiod 内加载的 HAL 插件能否连接该 Mach service（sandbox/entitlement 可能阻止）；
- 没有验证 `shm_open` → `fchown _coreaudiod` → XPC fd passing → App/coreaudiod `mmap` 的真实权限行为；
- Fast user switching、多登录用户、无 console user、锁屏/登录窗口切换未验证；当前 broker 只服务 console user，driver 也不会在 console user 变化时主动切换已 attach 的 ring，旧 reader 要等 StopIO 或心跳失效才会重新 attach；
- 没有验证 App 沙盒下的 Mach lookup entitlement；未配置 entitlement 时预计失败关闭。

## 5. CAudioRing 共享内存布局（版本 2）

### 5.1 默认身份与容量

| 项 | v2 值 |
|---|---|
| 驱动 bundle | `com.deskfuse.v2.audio.driver` |
| 设备 UID | `com.deskfuse.v2.virtual-microphone` |
| 模型 UID | `com.deskfuse.v2.audio.model` |
| CFPlugIn UUID | `8C4E2B71-5D3A-4F96-A0C7-2E9B6D1483F5` |
| 采样率 | 固定 48 kHz |
| 声道 | 1 或 2，Float32 interleaved |
| 默认容量 | 24,000 帧（500 ms） |
| 容量范围 | 480...480,000 帧 |
| 槽帧数 | 固定 240 帧（5 ms） |
| 槽数 | `ceil(requested_capacity / 240)`，最少 2，最多 2000 |
| 实际容量 | `slot_count * 240`，向上取整 |
| 心跳超时 | 750 ms |
| 写者接管阈值 | 心跳超时的 4 倍（约 3 s，仅用于崩溃 reader 的 epoch 接管） |
| resync 预填 | 240 帧（1 个槽） |
| 单对象上限 | 64 MiB |

`capacity_frames` 在 broker 计算布局时向上取整到 240 的倍数；App 的请求值不直接作为共享内存的容量。

### 5.2 头部布局（版本 2，384 字节）

| 偏移 | 大小 | 字段 | 语义 |
|---:|---:|---|---|
| 0 | 8 | `magic` | `0x444641523250434D`（`DFAR2PCM`） |
| 8 | 4 | `version` | 固定 2 |
| 12 | 4 | `header_bytes` | 固定 384 |
| 16 | 8 | `total_bytes` | 头部 + 槽描述符 + PCM 数据总字节数 |
| 24 | 8 | `capacity_frames` | 实际槽容量帧数（`slot_count * slot_frames`） |
| 32 | 4 | `sample_rate` | 固定 48000 |
| 36 | 4 | `channel_count` | 1 或 2 |
| 40 | 4 | `bytes_per_sample` | 固定 4 |
| 44 | 4 | `flags` | bit0 writer open，bit1 stereo |
| 48 | 64 | `device_uid` | NUL 结尾的设备 UID |
| 112 | 32 | `nonce` | 每次创建 ring 的随机值；仅诊断，不是 auth |
| 144 | 8 | `audio_session_id` | 当前媒体 session |
| 152 | 8 | `main_session_id` | 主 session |
| 160 | 8 | `main_generation` | 主 session generation |
| 168 | 8 | `publisher_pid` | 发布进程 pid（诊断用） |
| 176 | 8 | `writer_epoch` | 写者唯一 epoch；0 表示没有合法写者 |
| 184 | 8 | `reader_epoch` | 读者唯一 epoch；0 表示没有读者 |
| 192 | 8 | `created_ticks` | `mach_absolute_time` |
| 200 | 8 | `writer_generation` | 写者代次 |
| 208 | 8 | `heartbeat_ticks` | 写者心跳 |
| 216 | 8 | `reader_heartbeat_ticks` | 读者心跳 |
| 224 | 8 | `write_frame_index` | 已发布槽对应的累计帧数（含槽内静音填充） |
| 232 | 8 | `read_frame_index` | 读者已完全释放的槽边界帧数 |
| 240 | 8 | `overrun_frames` | writer 因队列满丢弃的帧数（与 `dropped_frames` 同步一次，不是 reader 重复计数） |
| 248 | 8 | `underrun_frames` | reader 欠载补零帧数 |
| 256 | 4 | `publisher_state` | 0 closed，1 open |
| 260 | 4 | `reader_state` | 0 none，1 attached |
| 264 | 8 | `dropped_frames` | writer 丢弃帧总数 |
| 272 | 8 | `layout_checksum` | 封印布局的 FNV-1a checksum |
| 280 | 4 | `slot_frames` | 固定 240 |
| 284 | 4 | `slot_count` | 槽数 |
| 288 | 8 | `slots_offset` | 槽描述符数组偏移（384） |
| 296 | 8 | `data_offset` | PCM 数据偏移（64 字节对齐） |
| 304 | 4 | `owner_uid` | broker `fstat` 得到的对象 owner uid |
| 308 | 4 | `owner_gid` | 对象 owner gid |
| 312 | 4 | `security_flags` | bit0 broker，bit1 layout sealed |
| 316 | 4 | `reserved_flags` | 0 |
| 320 | 8 | `discarded_frames` | reader 为追赶近实时丢弃的帧数 |
| 328 | 8 | `overrun_events` | writer 丢弃整包的次数 |
| 336 | 8 | `broker_generation` | broker lease generation |
| 344 | 8 | `lease_token` | broker lease token；只用于匹配，不是 auth |
| 352 | 32 | `reserved` | 置零 |
| 384 | ... | `dfar_slot[]` | `slot_count` 个 32 字节槽描述符 |
| `data_offset` | ... | PCM | `slot_count * 240 * channel_count` 个 Float32 |

槽描述符：

```c
typedef struct dfar_slot {
    _Atomic uint64_t sequence; // 0 空；发布后为绝对槽序号 + 1
    uint64_t reserved[3];
} __attribute__((aligned(32))) dfar_slot;
```

编译期静态断言冻结 `sizeof(dfar_header) == 384`、`sizeof(dfar_slot) == 32`，并要求 32/64 位原子在目标架构 lock-free。

### 5.3 不可变布局

`dfar_layout` 在 broker 创建对象时计算，并作为 fd 授权的一部分传给 App 和 reader：

```text
slots_offset = 384
data_offset  = align64(slots_offset + slot_count * 32)
total_bytes  = data_offset + slot_count * 240 * channels * 4
```

- publisher 和 reader 都缓存 `capacity_frames`、`slot_frames`、`slot_count`、`slots_offset`、`data_offset`、`channels`；
- 读写路径不再用 header 中的可变字段计算指针或边界；
- reader 每次读取前后比较 magic/version/总大小/槽参数和 `layout_checksum`；不匹配时整块静音；
- 即使 header 被授权进程突变，也不会因为容量或偏移变化越界；最坏结果是静音/重新 attach。

## 6. 固定槽 SPSC 协议

### 6.1 为什么不是覆盖写

旧实现让 writer 直接覆盖 reader 可能正在 `memcpy` 的普通 float 槽，再用“复制后检查 write index”试图检测撕裂。该检查无法消除 C 数据竞争：writer 和 reader 仍可能同时访问同一段样本内存。

v2 使用固定槽队列：

- 每个槽 240 帧；
- writer 只写 `write_slot % slot_count`，reader 只读 `read_slot % slot_count`；
- writer 在写一个槽之前读取 `read_frame_index`（release/acquire）；reader 只有在完整消费一个槽后才把 `read_frame_index` 推进到下一个槽边界；
- 当 `write_slot - read_slot >= slot_count` 时队列满，writer **整块丢弃新包**，绝不覆盖未释放槽；
- writer 写槽数据后以 release 语义发布槽 `sequence`，再以 release 发布 `write_frame_index`；reader 以 acquire 读取，因此样本写入 happens-before reader 读取；
- reader 完成槽 `memcpy` 后才 release 发布 `read_frame_index`，因此 writer 的槽复用 happens-after reader 读取；
- reader 读槽前检查 `sequence == read_slot + 1`；不匹配时整块静音，作为防御性撕裂检测。

这不是“多写者队列”，也不提供每写者独立队列。broker lease 保证同一 uid 只有一个活动 writer。

### 6.2 满与追赶

- writer 永不阻塞 reader；
- 一个写调用需要的槽数 `ceil(frames / 240)` 大于空闲槽数时，整个包丢弃：`dropped_frames += frames`、`overrun_frames += frames`、`overrun_events += 1`，写入结果 `frames_written=0`；
- reader 的 `read_frame_index` 只表示“已完全释放的槽边界”，不表示当前正在读的字节；
- reader 落后到队列满时，可以丢弃整槽并跳到 `write_slot - 1` 附近，最多保留 1 个预填槽，随后继续读近实时数据；丢弃帧计入 `discarded_frames`；
- 欠载时 reader 只补零当前请求的剩余部分，不重放尾部；计入 `underrun_frames`；
- `overrun_frames`/`overrun_events` 只由 writer 在丢包时更新一次；reader 不回写 overrun，避免同一事件重复计数。`overrun_frames` 是 `dropped_frames` 的兼容别名。

### 6.3 生命周期

- publisher `open`：broker 创建 lease 和 fd → App `mmap` → 封印 header → 发 `ready`；broker 校验 header 后 reader 才能拿到 fd；
- publisher `close`：标记 closed、清 writer epoch、unmap/close、release lease；broker 关闭最后一个 fd，匿名对象被回收；
- publisher 崩溃：XPC 连接失效，broker 释放 lease；reader 在心跳超时后静音；
- reader `open`：broker 返回 console user 活动 lease 的 dup fd；reader 用 CAS 抢占 `reader_epoch`；已有存活 reader 时返回 `DFAR_ERR_BUSY`；崩溃 reader 超过接管阈值后允许接管；
- reader `close`：清自己的 epoch、unmap/close；
- generation 变化：reader 重置到最新槽附近并静音一块；
- 任何一端关闭后，另一端输出静音，不播放残留 PCM。

### 6.4 心跳与 nonce

- 心跳超时 750 ms 是“writer 可能已死”的静音条件，不是所有权；
- 写者所有权由 broker lease、`flock` 和 fd 授权决定；
- `nonce` 每次创建随机生成，只用于诊断；驱动无法预知 nonce，不能把它当作访问控制；
- `lease_token` 只用于 broker 在同一连接内匹配 `ready`/`release`，不是跨进程 auth。

## 7. AudioServerPlugIn 驱动

### 7.1 Bundle 与对象

| 对象 | ID | 说明 |
|---|---:|---|
| plugin | 1 | `kAudioObjectPlugInObject`，暴露设备列表和 UID 翻译 |
| device | 2 | 输入-only 虚拟设备 |
| stream | 3 | 单个输入流，48 kHz Float32 |

驱动入口为 `DeskFuseV2AudioEntryPoint`，由 CFPlugIn factory 调用；`CFPlugInTypes` 只注册 `443ABAB8-E7B3-491A-B985-BEB9187030DB`。`Info.plist` 的 `AudioServerPlugIn_MachServices` 为空；broker 连接由驱动在 `StartIO`/maintenance 线程主动发起，不依赖 HAL Mach service。

### 7.2 设备与流属性

已实现的属性包括：

- 对象基础：`BaseClass`、`Class`、`Owner`、`Name`、`Manufacturer`、`OwnedObjects`、`ControlList`；
- plugin：`BundleID`、`DeviceList`、`TranslateUIDToDevice`、`ResourceBundle`；
- device：`DeviceUID`、`ModelUID`、`PlugIn`、`TransportType`（virtual）、`ClockDomain`、`DeviceIsAlive`、`DeviceIsRunning`、`DeviceIsRunningSomewhere`、`CanBeDefaultDevice`、`CanBeDefaultSystemDevice`、`Latency`（`buffer_frames + 240` 帧）、`SafetyOffset`（0）、`ZeroTimeStampPeriod`（当前 buffer 帧数）、`BufferFrameSize`、`BufferFrameSizeRange`（32...4096）、`NominalSampleRate`（固定 48 kHz）、`AvailableNominalSampleRates`、`Streams`、`StreamConfiguration`、`PreferredChannelLayout`、`PreferredChannelsForStereo`、`IsHidden`、`SupportsMixing`、`HogMode`、`RelatedDevices`、`ElementName`、`ElementCategoryName`；
- stream：`IsActive`、`Direction`（1 = input）、`StartingChannel`（1）、`TerminalType`（microphone）、`Latency`（0）、`VirtualFormat`、`PhysicalFormat`、`AvailableVirtualFormats`、`AvailablePhysicalFormats`。

stream format 固定为：

```text
mSampleRate      = 48000
mFormatID        = kAudioFormatLinearPCM
mFormatFlags     = Float | NativeEndian | Packed
mBitsPerChannel  = 32
mChannelsPerFrame= 1 or 2
mFramesPerPacket = 1
mBytesPerFrame   = 4 * channels
mBytesPerPacket  = 4 * channels
```

`VirtualFormat`/`PhysicalFormat` 只允许 48 kHz、1/2 声道、Float32；运行时（`io_running == true`）修改返回 `kAudioHardwareIllegalOperationError`。`NominalSampleRate` 只接受 48,000，其它值拒绝。

属性表是编译产物的一部分，**没有**在真实 coreaudiod 中逐项读取验证；HAL 主机可能要求本表未覆盖的属性或更严格的 scope/element 语义，这是后续驱动验收项。

属性变更通知通过私有串行 `dispatch_queue` 异步投递到 host。旧驱动 `DESKFUSE-MODIFICATIONS.md` 记录过同步 `PropertiesChanged` 在 `set_property_data` 调用栈内与 coreaudiod 互锁的事故；v2 不在 `SetPropertyData`/`StartIO`/`StopIO` 栈内同步调用 host。

### 7.3 DoIOOperation 与 RT 并发

`WillDoIOOperation` 只对 `kAudioServerPlugInIOOperationReadInput` 返回 true，并要求 in-place 主缓冲区。`DoIOOperation`：

1. 校验 device/stream object ID；
2. 取 `inIOBufferFrameSize`，上限 4096 帧；
3. 读取 driver 的当前 stream 声道数（1/2）；
4. 用 `pthread_mutex_trylock` 获取 `io_lock`；失败时整块静音并返回，不等待；
5. 无 reader、`io_running == false`、无 `AudioServerPlugInIOCycleInfo` 时整块静音；
6. 用 `mInputTime.mSampleTime` 和 StartIO 时建立的 anchor 计算 ring 绝对帧位置；
7. `dfar_reader_read_at` 读取到预分配的 `driver->scratch`（最多 4096 × 2 Float32）；
8. 按 ring 声道和 stream 声道做 mono→stereo 复制或 stereo→mono 平均；
9. 返回 `kAudioHardwareNoError`，即使欠载/追赶/心跳失效也只输出静音。

`io_lock` 是 `PTHREAD_MUTEX_ERRORCHECK`：

- `DoIOOperation` 只 `trylock`，永不阻塞；同一线程重入或其它线程占用时返回非零，输出静音；
- `StartIO`、`StopIO`、maintenance 和 `Release` 使用阻塞 `lock`，等待当前回调完成后再替换/释放 reader；
- 因此 `driver->scratch`、anchor、reader cursor 不会并发共享；
- 不再有 `retired_readers` 上限；reader 交换后立即 close 是安全的，因为交换发生在持有 `io_lock` 时，且 DoIO 不可能同时持有旧指针。

回调内没有阻塞 mutex、`malloc`、文件、socket、XPC、CoreAudio 枚举或日志。`trylock` 是唯一的锁操作；ring 的 XPC/`mmap` 只在 `StartIO` 或 maintenance 线程执行。竞态下的代价是静音，不是 tearing 或 UAF。

驱动在 StartIO 后以 200 ms 周期尝试 attach；publisher 晚于 HAL 启动时，第一次 StartIO 可能先静音，之后由 maintenance 线程补上。reader 被替换或 StopIO 时，旧 reader 在 `io_lock` 保护下 detach，随后 close；不存在“回调仍在使用 mapping 时 munmap”的窗口。

### 7.4 时钟

`StartIO` 记录 `mach_absolute_time` anchor 和 seed。`GetZeroTimeStamp` 只用原子读和算术：

```text
sampleTime = (nowTicks - startAnchorTicks) / ticksPerSecond * 48000
hostTime   = nowTicks
seed       = StartIO 递增的 seed
```

`mach_timebase_info` 只在入口计算一次。没有使用 `mach_absolute_time` 以外的系统时钟，也没有网络时间同步。

### 7.5 覆盖/欠载重锚

`DoIOOperation` 在 reader 返回 `DFAR_READ_OVERRUN` 或 `DFAR_READ_UNDERRUN` 时，把 anchor 重设为当前 `write_frame_index - frames + 240` 和 `sampleTime + frames/48000`，使下一次读取回到 `write - frames`（一个完整 HAL 块），避免永久滞后、永久欠载或重放尾部。ring 被替换时 `try_attach_reader` 会清除 anchor valid，下一次回调重新对齐。

## 8. Broker 协议与实现

### 8.1 Mach service

| 服务 | 允许的 peer | 操作 |
|---|---|---|
| `com.deskfuse.v2.audio.broker.app` | App 代码签名 requirement + console user euid | `acquire`、`ready`、`release` |
| `com.deskfuse.v2.audio.broker.coreaudio` | coreaudiod 代码签名 requirement + `_coreaudiod` euid | `reader` |

两个 listener 都用 `xpc_connection_set_peer_code_signing_requirement` 绑定 peer requirement。App 的默认 requirement **故意为空**：只写 `anchor apple generic` 会让任意 Developer ID 团队签出同 identifier 的二进制通过，因此生产构建必须显式提供同时固定 signing team 和 identifier 的字符串；为空时 broker 拒绝启动服务。默认 coreaudiod requirement 为 `identifier "com.apple.audio.coreaudiod" and anchor apple`。构建脚本支持 `--app-requirement`/`--core-requirement` 覆盖。

### 8.2 请求与回复

`acquire`：

```text
App -> broker: op=acquire, channels, capacity_frames, sample_rate, device_uid(optional)
broker -> App: status, fd, lease_token, broker_generation, ring_name,
               channels, capacity_frames, sample_rate, slot_frames, slot_count,
               total_bytes, slots_offset, data_offset, layout_checksum
```

- broker 只接受 1/2 声道、48 kHz、480...480000 帧；
- broker 计算布局，创建 0600 匿名 shm，`fchown _coreaudiod`，`shm_unlink`，持有 `flock`；
- `ring_name` 只用于诊断；对象已经不可按名字打开；
- lease 与 XPC 连接绑定；连接失效自动释放。

`ready`：

```text
App -> broker: op=ready, lease_token, layout_checksum
broker: pread 384 字节 header，验证封印、owner、token、generation、state、epoch、checksum
broker -> App: status
```

只有 `ready` 成功后，`reader` 才会返回 fd。这样 reader 不会在 publisher 初始化 header 的中途 attach。

`release`：

```text
App -> broker: op=release, lease_token
broker: 关闭 lease fd、释放 flock、回 OK
```

`reader`：

```text
coreaudiod -> broker: op=reader
broker -> coreaudiod: status, fd, layout..., broker_generation, ring_name
```

broker 只返回当前 console user 的、已 `ready` 的 lease；没有活动 publisher 时返回 `DFAB_ERR_NOT_OPEN`。reader 连接在收到 fd 后立即取消，broker 不跟踪 reader 生命周期；reader 的 epoch CAS 仍由 ring 负责。

### 8.3 资源与失败模式

- 每个 uid 最多一个活动 lease；全局最多 8 个 uid；
- `flock` 文件位于 root-owned 0700 的 `/var/run/deskfuse-v2-audio`；
- `shm_open` 使用短名 `/df2.<uid>.<generation>.pcm`，创建后立即 unlink；
- broker 重启后 generation 从 1 开始；`O_EXCL` 防止覆盖未清理对象，失败时门禁关闭而不是复用未知对象；
- XPC 请求有 2 s 回复超时；超时后客户端取消连接，不会在 `StartIO` 无限等待；
- App `release` 失败或 broker 无响应时，连接取消由 broker invalidation 兜底；reader 最迟在心跳超时后静音。

### 8.4 安装边界

`native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist` 是 LaunchDaemon 草案：

- 程序路径 `/Library/PrivilegedHelperTools/com.deskfuse.v2.audio.broker`；
- MachServices 同时声明 app/coreaudio 两个服务；
- `RunAtLoad`、`KeepAlive`、`Umask 077`。

`scripts/install-v2-audio-broker.sh` 只在显式 `--confirm-install` 且 root 下工作，要求目标二进制已通过 `codesign --verify --strict`，然后复制 binary/plist 并 `launchctl bootstrap`。**本阶段没有运行该脚本，也没有安装任何系统组件。**

## 9. AppSupport 发布端

### 9.1 显式生命周期

`NativeVirtualMicrophonePublisher`：

- `init()` 不打开 shm、不连接 broker、不分配 ring、不枚举设备；
- `open(endpoint:configuration:)` 校验端点/配置后调用 `dfar_publisher_open`；重复 open 抛 `alreadyOpen`；
- `write(_ frame:)` 要求 48 kHz、与配置一致的 1/2 声道和完整帧；不做隐式重采样/声道转换；
- `write(_:ifBoundTo:)` 在同一个锁内确认 endpoint 未变化后再写入；`AudioRenderSink.render` 使用该入口，避免 close/reopen 与旧 sink 写入竞态；
- `writeSilence(frames:)` 推进时间线并写零；
- `keepalive()` 只刷新心跳，不授予所有权；
- `statistics` 返回容量、槽参数、写入/丢弃/追赶帧数、reader 是否在线等诊断；
- `close()` 幂等，标记 writer closed、释放 broker lease、解除 mapping；`deinit` 兜底 close。

`open` 是唯一创建 shm 的入口；静态初始化、类型构造和 `NativeVirtualMicrophoneRenderSink` 初始化都不会创建共享内存或音频设备。`NativeVirtualMicrophoneConfiguration` 不再接受调用方指定的 `ringName`；对象名由 broker 生成并立即 unlink。

### 9.2 RT 合同

`Swift.Mutex` 不是 RT-safe 原语，可能阻塞。以下入口都只允许在音频 pipeline 线程调用，禁止从 `DoIOOperation` 或任何 HAL 实时回调调用：

- `NativeVirtualMicrophonePublisher.write`
- `NativeVirtualMicrophonePublisher.writeSilence`
- `NativeVirtualMicrophonePublisher.keepalive`
- `NativeVirtualMicrophoneRenderSink.render`

`render` 的文档和代码注释已明确这一点；不再把 Swift 锁描述为 RT-safe。

### 9.3 端点与主 session 边界

`NativeVirtualMicrophoneEndpoint` 必须显式携带：

- `peer: AudioPeerID`（当前可信 peer）；
- `mainSessionID` 和 `mainGeneration`（当前主 session binding）；
- `audioSessionID`（本次媒体 session）；
- `direction == .playback`；
- `endpoint == .virtualMicrophone`。

这些值写入 ring header。App/Core 负责在 `bindMainSession` 变化、授权撤销或媒体 session 重建时关闭旧 publisher 并以新 endpoint 重新 open；本模块不读取发现缓存，也不把配对成功当作音频授权。HAL 驱动只校验设备 UID/版本/大小/封印/心跳，不知道也不验证主 session；主 session 的强制执行仍在 Core 的 `AudioAuthorization`/`AudioSession`。

### 9.4 AudioRenderSink 适配

`NativeVirtualMicrophoneRenderSink` 实现 `AudioRenderSink`：

```swift
public var integration: AudioIntegrationStatus
public func render(_ frame: AudioPCMFrame, nowNanos: UInt64) throws
```

- `integration.renderHALAttached` 表示 App 持有封印的 broker/publisher lease；它不是物理输出 HAL 的 attachment，代码注释已说明；
- `integration.virtualDriverAttached` 表示 ring 中检测到在线 reader；
- `codec` 由调用方传入，默认 `.notLinked`，不会把核心 codec 状态伪报为已连接；
- `render` 先检查 publisher 仍绑定同一 endpoint，再写入；不同主/媒体 session 的 sink 写入会被拒绝。

`isEndToEndCapable` 仍要求 codec、capture HAL、render HAL 和 virtual driver 同时为真；仅本文件编译通过不会把它变成 true。

## 10. 构建与验证

### 10.1 驱动和 broker

```bash
scripts/build-v2-audio-driver.sh universal
scripts/build-v2-audio-broker.sh universal

# 可选：指定真实签名 requirement
scripts/build-v2-audio-broker.sh universal \
  --app-requirement 'anchor apple generic and certificate leaf[subject.OU] = "TEAMID" and identifier "com.deskfuse.app"' \
  --core-requirement 'identifier "com.apple.audio.coreaudiod" and anchor apple'
```

脚本行为：

- 用 `xcrun --sdk macosx` 选择 clang 和 SDK；
- 驱动编译 `AudioDriver/DFVirtualMicrophoneDriver.c`、`CAudioRing/deskfuse_audio_ring.c`、`CAudioRing/deskfuse_audio_broker_client.c`；
- broker 编译 `AudioBroker/DeskFuseAudioBroker.c`；
- 生成 `target/v2-audio-driver/DeskFuseV2AudioDriver.driver` 和 `target/v2-audio-broker/DeskFuseAudioBroker`；
- 校验 `plutil -lint`、entry point 导出、`file` 架构和 `otool -L`；
- **不**执行 `codesign`、`sudo`、`ditto` 到 `/Library`、`launchctl bootstrap`、`killall coreaudiod`、App 启动或系统音频设置修改。

### 10.2 本轮实际通过的检查

- `scripts/build-v2-audio-driver.sh universal`：universal bundle 同时包含 `x86_64` 和 `arm64` Mach-O；只链接 CoreAudio、CoreFoundation、libSystem；
- `scripts/build-v2-audio-broker.sh universal`：universal 可执行文件同时包含 `x86_64` 和 `arm64`；只链接 SystemConfiguration、CoreFoundation、libSystem；
- clang `--analyze`：`deskfuse_audio_ring.c`、`deskfuse_audio_broker_client.c`、`DFVirtualMicrophoneDriver.c`、`DeskFuseAudioBroker.c` 在 arm64/x86_64 下均无诊断输出；
- Swift 6 类型检查：`NativeVirtualMicrophone.swift` 在 arm64/x86_64 下通过，使用临时 `CAudioRing` module map 和 `DeskFuseCore` 的 `AudioTypes.swift`、`AudioPacket.swift`、`AudioCodec.swift`；
- `git diff --check`（收尾时执行）。

### 10.3 SwiftPM 预期增量（本次未写入）

`Package.swift` 需要新增：

```swift
.target(
    name: "CAudioRing",
    path: "CAudioRing",
    sources: [
        "deskfuse_audio_ring.c",
        "deskfuse_audio_broker_client.c",
    ],
    publicHeadersPath: "include",
    cSettings: [.unsafeFlags(["-fblocks"])]
)
// DeskFuseAppSupport 的 dependencies 增加 "CAudioRing"
```

`AudioDriver` 和 `AudioBroker` 仍由脚本直接构建，不作为 SwiftPM 可执行 target。XPC/SystemConfiguration 符号在 libSystem/SystemConfiguration 中，不需要额外 `-lxpc`。在依赖加入前，`#if canImport(CAudioRing)` 让现有 App target 继续编译通过，但不会暴露虚拟麦克风 API。

## 11. 未验证与真实缺口

以下内容没有因为编译/静态分析通过而成立：

- 没有把 `DeskFuseV2AudioDriver.driver` 放入 `/Library/Audio/Plug-Ins/HAL`，没有加载到 coreaudiod，没有验证设备出现、默认设备、属性读取、`StartIO`、`GetZeroTimeStamp` 或 `DoIOOperation`；
- 没有安装/启动 broker，没有验证 Mach service 注册、代码签名 requirement、euid 检查、fd passing、`fchown _coreaudiod` 和 `shm_unlink` 的真实行为；
- 没有验证 coreaudiod 内插件能否连接 broker（sandbox/entitlement 风险）；
- broker 崩溃/重启时，旧 App 的 XPC 连接会失效，客户端 invalidation 标志会让后续 `write`/`keepalive` 返回 closed；但没有自动重连/重新 open。旧 publisher 到检测到失效之前的窗口、driver 切换到新 ring 的时机未验证，属于已知生命周期缺口。
- XPC connection context/finalizer 和 invalidation 回调只有编译/静态检查，没有运行时验证；如果连接错误没有按预期投递，App 仍可能在旧 ring 上写到下一次 close。
- 没有签名、公证、安装身份校验、更新/回退、卸载后设备消失验证；
- 没有 TCC/麦克风权限、App/UI、Control `AudioSessionRequest/State`、Transport 或真实 Opus PCM 接入；
- 没有双机或本机回环音频、延迟、音质、欠载、爆音、时钟漂移测量；核心的 drift/jitter 尚未接到 publisher；
- 没有睡眠/唤醒、锁屏、用户切换、coreaudiod 重启、驱动崩溃/HAL 强杀恢复；
- 没有多显示器/多用户/多客户端并发读取验证；driver 最多跟踪 32 个 IO client，DoIO 竞争时输出静音而不是阻塞；
- broker 只服务 console user；fast user switching 和多登录用户未验证；
- 没有 44.1 kHz 或其它采样率支持；设备只暴露 48 kHz，HAL 端转换行为未验证；
- 没有输出/系统声音方向；只实现输入流；
- 没有 Windows VAD 对应实现；
- 没有把新 target 加入 `Package.swift`；当前 App target 通过 `#if canImport(CAudioRing)` 把本文件编译为空，因此 `swift build` 不会包含/暴露虚拟麦克风 API。当前 Swift 验证使用临时 module map 和单独类型检查。

### 安全与部署缺口（必须先解决再宣称可发行）

- App peer requirement 默认是空字符串，broker 因此拒绝服务；没有用真实 App/coreaudiod 签名验证。生产包必须通过 `--app-requirement` 固定 signing team + identifier，并通过 `--core-requirement` 固定 coreaudiod，然后在安装后做负向测试（错误签名必须被拒绝）。
- broker 未签名/未公证；`scripts/install-v2-audio-broker.sh` 只是受控草案，未执行。没有验证 LaunchDaemon 的 MachServices、KeepAlive、升级/回滚。
- 没有验证 App 沙盒下访问全局 Mach service 所需 entitlement；缺少时预计失败关闭。
- 没有验证 `shm_open` 在 macOS 上对 `_coreaudiod` owner、0600 mode 和 fd passing 的实际语义；如果 coreaudiod 无法 `mmap` 传入 fd，必须调整 owner/entitlement，不能改回世界可写。
- 驱动在 coreaudiod 进程内运行，没有 AudioServerPlugIn isolated host；崩溃会影响系统音频服务，必须实机故障注入后才能发行。
- HAL 属性表、CFPlugIn ABI 和 RT 约束只有编译/静态检查，没有运行时审计；`pthread_mutex_trylock` 在 coreaudiod RT 线程上的最坏延迟未测量。

## 12. 结论

本轮交付的是**安全门禁默认关闭、可独立编译的 v2 虚拟麦克风骨架**：

- 身份与旧驱动隔离；
- PCM 访问只通过 broker 授权的匿名 0600 shm fd；
- 固定槽 SPSC 队列消除 writer 覆盖 reader 正在复制的样本；
- 单写者由 broker lease + `flock` 保证，heartbeat 只负责崩溃静音；
- HAL 读路径只接触缓存布局、预分配 scratch、原子操作和 `memcpy`，并发时静音；
- Swift 发布端不再宣称 `Mutex` 是 RT-safe。

它还不能被描述为“虚拟麦克风已实现”或“驱动验收通过”；安装、broker 加载、共享内存实跑、音频链路和双机验收都仍是独立门禁。

## 主 Agent 集成审查增量

- `CAudioRing` 已加入 SwiftPM，`DeskFuseAppSupport` 真正导入并编译 publisher/sink，不再靠 `canImport` 空文件通过。
- broker 所有 request/reply 路径改用 `xpc_dictionary_create_reply`，client 同步等待和异步完成使用受锁的引用计数上下文，避免超时回调数据竞争；client 明确连接 system Mach service。
- broker peer 回调指定同一串行队列；控制台用户切换每秒撤回旧 uid 的 lease，旧 driver 映射通过关闭状态静音。尚未运行用户切换或权限验证。
- App 仅显式授权/协商后打开 publisher，默认签名 requirement 为空时仍拒绝服务，不以世界可写内存补偿。
- 完整包编译与 driver/broker universal 构建通过，不代表系统插件已安装或音频已验收。

HAL `GetZeroTimeStamp` 改为返回最近 buffer period 边界的 sample/host 对，避免把调用瞬间当零时间戳；只做 universal 构建，未加载 HAL 验证。

后续审查：ring version 3 在保留区新增 reader PID。reader 心跳过期仅用于静音，不再允许抢占仍存活进程；只有 kill(pid,0) 明确 ESRCH 才可接管。避免旧 reader 暂停后恢复与新 reader 同时读取、推进槽游标，间接允许 writer 覆盖仍在复制的槽。没有真实进程故障测试。

### HAL buffer and timestamp correction

`AudioServerPlugIn` 的 `ReadInput` 回调接收的是按流虚拟格式排列的原始 interleaved Float32 缓冲，不能解释成 `AudioBufferList`。本实现按已协商声道与帧数直接清零/写入原始缓冲，拒绝 non-interleaved 格式。`mInputTime.mSampleTime` 的单位是 sample frames，连续性与推进直接使用帧数，不能再次乘/除采样率。依据为本机 macOS SDK 的 `AudioServerPlugIn.h` ReadInput / DoIOOperation 契约。仍未加载 HAL 驱动进行真实回调验收。
