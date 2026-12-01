# 文件/文件夹清单与发送端快照 PoC

Phase 0A 文件功能的发送端基础。实现 `DeskFuseCore/Transfer/TransferManifest.swift`、`TransferDisk.swift` 和 `TransferSourceStore.swift`，不包含网络公告授权、接收端物化、文件剪贴板或 UI。它不构成一期文件功能已完成，也不建立冻结 schema。

## 不可变清单

`TransferManifest` 绑定 transfer UUID、固定 16KiB 分块、规范排序的相对目录树、文件大小及完整 SHA-256。目录和空文件显式保留；空文件对应一个长度为 0 的终止块。每次快照产生新的 transfer UUID，已形成的清单不可被后续源内容修改。JSON 仅包含相对名称及元数据，不包含源 URL、绝对路径或可执行指令。

候选上限为 4096 项、1MiB 编码、64 层/4096 UTF-8 字节路径、255 字节组件、8GiB 清单总 payload。实际 source store 默认 payload 配额为 1GiB，最多 8 个快照/16 个选取根项/4 个同时读取 token；这些是 PoC 边界，不是最终产品容量或完整磁盘预算。

每个父目录必须显式存在且类型匹配。拒绝绝对路径、空组件、`.`/`..`、反斜线、ADS/Windows 非法字符、控制字符、组件末尾点/空格、常见 DOS 设备名及编号设备名、大小写/Unicode 折叠后的冲突。路径采用字节级 NFC 验证：Swift 的 String `==` 自带规范等价，不能用于判断网络编码是否已经规范化。后续 Windows 实际物化仍需覆盖 NT 路径/卷策略及完整名称矩阵。

## 快照落盘

选取源文件/文件夹后，在独立 0700 source store 的随机 `.UUID.preparing` 目录中创建 0600 私有文件。目录树只存在于清单；磁盘 payload 使用内部生成的扁平 UUID/index 名，不用不可信相对路径作为存储位置。

- 后代使用 `openat` + `O_NOFOLLOW`，只接受普通文件和目录，拒绝符号链接/FIFO/设备/socket；不会复制硬链接关系、权限位、可执行属性、ACL 或资源 fork。文件字节会复制为独立普通文件。
- 每次最多读/写 64KiB，累计 SHA-256，不创建全文件 Data。源文件/目录复制前后比较设备/inode/类型/大小/mtime/ctime，检测形成快照期间的源变化。自身 store 目录不能递归捕获。
- 所有 payload 同步、清单写入并同步、目录同步后，原子 rename 成 transfer UUID 并同步父目录；只有完成后才向调用者返回 manifest。发生错误清理未完成快照；若 rename 后父目录同步失败则停止此 store，重新打开时重新计入配额，不让未登记文件绕过容量限制。
- 同一 source store 以目录 flock 独占。重启加载完整清单并校验固定文件集合；只清理符合内部命名的未完成扁平快照。unlinkat 不跟随其中的符号链接，也不递归删除未知目录。

原文件完成后再修改/删除不影响快照。一个快照中的不同文件仍有各自复制时刻；这不是文件系统级跨文件原子快照。形成过程中任一被遍历目录发生可检测变化，整个准备失败，不发布半份清单。

## 分块读取

`beginRead(transferID,manifestHash,fileIndex)` 校验本地清单绑定、普通私有单链接文件、长度及有界完整 SHA-256 后，保留同一 inode 的 FileHandle。`readChunk(token,chunkIndex)` 只返回清单规定的对齐块，前后检查文件签名；随机块序可支持后续接收位图恢复。无效块/在位变化会关闭读取 token。有活跃 reader 的快照不可删除；endRead/close 回收句柄，close 后释放目录独占锁，完整快照保留供重开。

这些是本地 API。知道 transfer UUID/hash 不能成为网络读取权限；后续 Transfer owner 必须绑定当前 main、已公告 transfer 与 peer，并在取消、断连或超时时关闭 token。

## 验证与缺口

10 项专项测试包含：嵌套目录/空目录/空文件、多根、NFC/路径/名称冲突、hash/长度/chunk schema 篡改、对齐与溢出、12MiB 只分块生成/快照/读取、原文件改写/删除后快照不变、重启、私有副本篡改/符号/硬链接、活跃读取删除保护、4-reader/8-job/配额/目录独占、孤立准备清理以及防止递归捕获自身 store。完整包回归与原始结果见 `docs/v2-native/evidence/2026-11-22-transfer-source/`。

尚缺接收端暂存/持久块位图/完整后原子物化、当前 main 的文件公告与双向 Bulk、取消/重试/故障持久状态、系统本地文件 URL 发布及引用生命周期、平台包/资源 fork/扩展属性策略、双机和断电验收。没有复制用户实际文件、操作 general pasteboard、改 UI、替换安装或发布。
