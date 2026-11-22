# 大剪贴板实现边界

2026-11-22，本阶段仅编译，未运行测试、App、系统剪贴板操作或两机验收。

## 数据与发布

- `MaterializedClipboard` 是经过长度及 SHA-256 校验的瞬时完整内容，所有格式合计不超过128MiB、最多32种表示。单项目文字、RTF/HTML、PNG/TIFF采集和历史复制使用这一入口；敏感标记、自身origin、文件路径、多项目拒收规则不变。
- `PreparedClipboard` 和同步 provider 的长期缓存仍最多8MiB。超过8MiB的完整内容通过无 promised 选项的 `NSPasteboardWriting` 提供实际 Data，一次 `writeObjects` 发布全部格式与origin。发布对象不保留大内容缓存；AppKit/系统服务可能复制及持有数据，不能据此承诺总RSS上限。系统调用失败也不保证此前剪贴板内容仍在。
- 历史外部Blob用64KiB分块读写，读取通过不跟随符号链接的文件描述符，校验前后文件签名、长度和哈希；下载仍流式写盘，不以128MiB内存缓存接收网络数据。磁盘容量、保留承诺及GC规则保持原有实现。
- 详情文本仅展示前1MiB并注明截断，全文索引也限前1MiB；缩略图先检查40MP/每维32768像素上限。复制仍保留全部原始字节，不把预览截断当内容截断。历史会话的采集、详情、复制准备和OCR对完整payload实行单任务准入，忙时返回可恢复错误，不排无限队列。App复制入口另限制一个发布准备操作。
- OCR管道、worker和识别入口的编码输入统一为128MiB；解码像素限制、降采样、30秒watchdog及worker退出回收规则不变。

## 接收与期限

- 收到合计超过128MiB的Offer时返回 `unavailable`，不登记为可下载历史，也不因本机容量限制断开主连接。独立Bulk准备入口再次检查容量。
- 自动同步总等待期限为 `15秒 + ceil(总字节数 / 256KiB)`，最多570秒；原Offer的600秒保留期和Blob活动超时仍独立生效。超时或被较新自动候选替换时取消当前下载；复制前重新检查剪贴板generation、同步epoch、接收授权和主连接。

## 仍未完成

外部应用的 `NSPasteboard.data(forType:)` 仍可能在返回前阻塞或分配超大数据，128MiB检查发生在返回后，尚无外部provider硬超时/隔离保证。ImageIO/AppKit/Vision内部开销也不受payload字节数限制。全App物理磁盘预算、多项目剪贴板、文件与历史整合、Quick Look、原生文件拖出仍待实现。实际eager发布、退出后粘贴、输入活跃限速下的大对象下载、取消/断线、OCR及内存峰值统一留待集中验收。

编译检查：`swift build --package-path native/macos`；格式检查：`git diff --check`。编译不代表上述系统行为已验收。
