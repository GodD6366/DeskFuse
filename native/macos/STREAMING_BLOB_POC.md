# 流式Blob接收存储

Phase 0A存储基础。网络Bulk owner尚未接入，现有App剪贴板仍限制主连接1MiB下载；不能把本地流式写入API当成大图片传输已完成。

`beginBlobWrite`只接受历史库已存在的不可变Offer/格式，创建本地随机token、0600/O_EXCL/O_NOFOLLOW临时文件和write保护。网络身份/session/来源/对象授权必须由后续owner独立执行；知道wire BlobID不能调用此内部API。最多4个writer，各自声明大小总和不超过历史payload配额；不把这个预算冒充整库或可用磁盘空间检查。

`appendBlobWrite`严格连续offset、每次非空<=64KiB、不超声明长度，写盘并增量SHA-256。只有文本额外保留最多1MiB UTF-8前缀供搜索，原始Blob不修改；图片不保留完整内存副本。错误立即取消writer/释放保护/删临时文件。超过10s未进展的writer会在append/finish/begin/collect/显式expire检查取消；后续网络owner必须持续调用维护，不只等来包。

finish先完整长度/hash、fsync文件，再将大Blob原子rename到内容hash、fsync目录，最后事务登记可用Blob、更新有界文本索引并执行配额淘汰。未完整校验不发布可用性。事务失败回滚，未引用文件按GC清理；已durable提交后可选GC失败只记maintenanceFailure，不谎报提交失败。write保护阻止历史淘汰/alias回收，运行中GC保留其它活跃writer临时文件。

withdraw取消对应writer；close先清临时文件和write保护再解锁库；重启在独占目录锁下清上进程遗留read/write保护并扫未引用临时/孤立文件，不把未完成下载恢复成可用。暂不做续传位图或断电耐久性声明。

6项新增测试验证：10MiB对象仅64KiB分块生成/写入/增量读回校验，超过prepared8MiB时仍存储可用但本地provider准备明确cacheLimit；hash/短写/错offset/超块/越界失败不发布；并行writer临时文件不被其它事务失败GC删除；保留期后write保护仍阻止删除；配额回滚保持原内容/withdraw取消；4个writer/预算/close重开与小文本索引；10s超时/重启清孤立partial。

读取侧有界完整校验/分块句柄已在后续加入（见下）；仍缺网络Bulk绑定/下载、真实磁盘满/断电/强杀、整库磁盘预算、流式源快照、大对象provider/图片预览/OCR策略、文件物化与续传。当前store.prepare仍受8MiB内存准备缓存约束，不能复制任意大图片。

## 有界读取句柄

后续加入`beginBlobRead`：先按未撤回且保留期内的Offer建立read保护，读取已登记的Blob，<=64KiB inline直接校验；外部文件以O_RDONLY/O_NOFOLLOW/O_NONBLOCK打开，fstat要求普通文件/精确大小，64KiB增量完整hash校验后才返回token。句柄保留已验证inode，路径重命名不会让后续读取切到其它文件。

每次`readBlobChunk`严格顺序offset、最大64KiB，外部文件在读前后复核dev/inode/size/mtime/ctime签名；在位修改/截断中止并撤销本地可用记录，接收方仍需最终hash。文件系统签名不是抵抗同权限恶意进程的隔离机制，不能替代最终内容校验。初次完整验证属于后台store actor IO，取消在每块检查；大文件扫描期间其它store调用会等待，不是实时路径。

最多4个reader、10s无读取进展超时，endRead/withdraw/close释放句柄和read保护；collect/显式维护回收过期reader。已被接纳并持续读取的token可以跨Offer保留期结束继续完成，新的读取仍在保留期后拒绝。token不会自动授予网络会话/历史全库访问，后续Bulk owner必须先核对其本次公告授权。

新增4项测试包括0字节/inline/外部/分块EOF、10MiB全流程有界读写、过期拒绝新token但活跃读继续、初始损坏/符号链接/在位修改拒绝、4reader容量/错offset取消/10s过期/withdraw/close无保护泄漏。网络Bulk仍未接入。
