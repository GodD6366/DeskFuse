# 输入路由首轮回归：拒绝错误类别回归

首轮177项测试通过，统一执行到ControlPoC时失败，未继续后面的App等门禁，不计完整通过。

[control-report.json](control-report.json)的`unexpectedStream`场景为`passed=false`：真实连接仍在零active时关闭，但直接错误为`transport: notReady`，预期为`unexpectedStream`。新增输入流分支在拒绝非input channel前先检查session，遮住了不支持的通道错误分类。其余六个Control场景通过；不是TLS授权绕过或输入注入。

首次修复只把通道白名单放到session检查之前，仍不足：原场景发送inputControl而本机未开放input能力，第二轮仍返回notReady。继续把本机能力白名单也放在session前检查，未开放的input stream保持unexpectedStream。两次拒绝均为零active；不放宽Ready/能力门禁。保留此轮固定源码hash与原始输出；修复后的完整回归在[最终证据](../2026-11-22-input-wire-routing/README.md)单独采集。此目录没有完成source-verification，不能当作当前源码验证。
