# 输入流拒绝类别第二轮

177项测试通过，ControlPoC unexpectedStream场景仍失败。第一轮仅增加channel白名单，原夹具用未开放input能力的inputControl，仍先遇到未Ready判断。最终补本机input能力检查，未开放stream保持原unexpectedStream；没有放宽协商能力或Ready。原始报告与固定源码保留，尚未完成后续App回归或source-verification。

见[第一轮说明](../2026-11-22-input-wire-routing-rejected/README.md)及[最终完整回归](../2026-11-22-input-wire-routing/README.md)。
