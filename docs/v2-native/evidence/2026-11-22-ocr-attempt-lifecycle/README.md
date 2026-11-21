# OCR 尝试诊断与关闭回收

2026-11-22，Phase 0A。本批补上失败直接证据和退出顺序，不宣称已消除之前的间歇未完成。设备仍由系统自动选择，父/子30s watchdog保持不变。

```bash
./interop/run-native-auth-poc.py docs/v2-native/evidence/2026-11-22-ocr-attempt-lifecycle \
  --quic-channels --tcp-mux --control --input-platform --input-delivery --clipboard --history --app
python3 scripts/check-repository.py --worktree
git diff --check
```

使用新的输出目录。环境见 [environment.txt](environment.txt)，采集前后源码见 [source-sha256.json](source-sha256.json)、[source-verification.json](source-verification.json)。[summary.json](summary.json)记录135项测试/10个suite，原有网络/输入/历史/实际App/OCR/当前进程键盘投递全部回归。[app-report.json](app-report.json)新增检查成功attempt被记录、复制诊断不含fixture图片文字/剪贴板正文。

每个client仅一笔活跃操作、最多32个终态attempt；App诊断仅取最后6笔。记录最后工作阶段、完成或父/子watchdog、取消、启动/IO/协议/Vision失败，PID、字节数、elapsed、exit/signal/status与reap。无原文/图片/原始stderr/localizedDescription；worker错误域限制安全字符及已知系统命名，其余归other。124子watchdog退出分类为timeout；真实Vision错误另为recognitionFailed并保留数字错误码，图片解码错误仍为invalidImage。

新增测试通过实际子进程验证：

- 父watchdog中断read-reply，记录SIGKILL且PID已回收；子进程124退出独立分类。
- 8MiB写入遇到早退能返回错误，父进程不收SIGPIPE，不被自持管道端阻塞。
- client忙时不启动第二个worker；close即使从已取消的Task调用，仍等待原任务kill/wait并发布诊断，之后拒绝新工作。
- HistorySession关闭时先回收worker，再释放数据库目录锁；新session能打开，旧OCR不写入迟到文字。
- 模拟框架错误保留安全域/代码，不冒充图片解码失败，也不把伪返回文字放入诊断。

实际Vision识别和App界面自检同时通过。故障分支使用私有临时脚本制造确定退出/超时，这证明进程所有权和分类，不冒充复现了原先的系统模型初始化异常。没有跑新的冷启动稳定性矩阵或11分钟资源基线；原内存候选与跨设备门禁保留。无发布、推送、安装替换、general pasteboard读取或Keychain写入。
