# 衣然 Native AG UI：当前唯一开发线

iOS: `feat/ask-execution-details` / `.worktrees/ask-execution-details`。
Backend: `feat/ask-thinking-process` / `.claude/worktrees/ask-thinking-process`。
后端当前路线见 `docs/AGENT-DEVELOPMENT-CURRENT.md`（Backend 仓库）。

既有 Durable Ask、恢复、Memory Evidence UX、Trust Calibration、执行过程和候选方案比较已经吸收。
不回到旧版 Ask，也不创建新的平行记忆或状态管理。以当前分支代码及 CI 为准。
下一步：素材作为 AG-UI 用户消息的受权引用，照片/文档用于本次分析，衣橱导入由用户明确选择；素材处理事实、引用和结果与当前 Run 精确绑定。先在原生 iOS 交付。
历史分支、旧报告仅保留溯源，不作为开发入口。禁止强制删除有未提交改动的旧工作树；待汇总 PR 全量 CI 通过后再替换旧堆叠 PR。

素材第一片已接入普通 Ask：服务端能力开启后可选择 UTF-8 TXT / Markdown / CSV，最多 3 份、合计 16 KiB / 6000 字符，发送前可移除。素材随当前用户消息提交，使用既有 Run 恢复；不进入长期偏好，公开过程只展示已准备份数。仍待 CI 与真实场景验收。图片参考、PDF 原件/扫描件及视觉布局、Word、已有 Designer 草稿内素材及私有素材生命周期是后续片，不得标记为已交付。

PDF 文字层：由系统 PDFKit 在设备上提取，最多 10 MiB / 20 页，文字仍受现有材料合计上限约束；原件不上传、图片/扫描页与布局不被理解。页面覆盖元数据随原始 Run 幂等恢复，能力由服务端 aidrobe.ask_pdf_text/1 控制。文件读取在后台执行，账号/会话切换后丢弃晚到结果。
