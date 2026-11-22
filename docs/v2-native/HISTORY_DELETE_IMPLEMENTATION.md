# 历史条目删除入口

历史行右键和详情操作菜单现可删除单条记录。确认框固定显示对应 historyID，确认期间选择其他记录不会误删新的选择。操作通过 HistoryModel → HistorySession → ClipboardHistoryStore.remove，沿用已有保护检查、事务删除、孤立 Blob 回收、checkpoint 和有界空闲页回收。

收藏、列表成员、当前剪贴板、活跃读写或未到期 Offer 不会被强制删除；失败时显示具体保护范围与处理建议。删除成功更新共享 historyRevision，其他历史窗口/浮窗重新读取。删除不读写系统剪贴板，不撤回仍有效的网络分享承诺。

验证：`swift build --package-path native/macos --build-tests` 通过，只编译未运行测试。未运行 App、删除真实历史、访问系统剪贴板或启动 helper。右键/确认框交互、保护解除与跨窗口刷新仍需人工验收。
