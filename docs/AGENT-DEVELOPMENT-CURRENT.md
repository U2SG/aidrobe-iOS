# 衣然 Native AG UI：当前唯一开发线

iOS: `feat/ask-execution-details` / `.worktrees/ask-execution-details`。
Backend: `feat/ask-thinking-process` / `.claude/worktrees/ask-thinking-process`。
后端当前路线见 `docs/AGENT-DEVELOPMENT-CURRENT.md`（Backend 仓库）。

既有 Durable Ask、恢复、Memory Evidence UX、Trust Calibration、执行过程和候选方案比较已经吸收。
不回到旧版 Ask，也不创建新的平行记忆或状态管理。以当前分支代码及 CI 为准。
下一步：素材作为 AG-UI 用户消息的受权引用，照片/文档用于本次分析，衣橱导入由用户明确选择；素材处理事实、引用和结果与当前 Run 精确绑定。先在原生 iOS 交付。
历史分支、旧报告仅保留溯源，不作为开发入口。禁止强制删除有未提交改动的旧工作树；待汇总 PR 全量 CI 通过后再替换旧堆叠 PR。
