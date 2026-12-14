# 衣然 Native AG UI：当前唯一开发线

iOS: `feat/ask-execution-details` / `.worktrees/ask-execution-details`。
Backend: `feat/ask-thinking-process` / `.claude/worktrees/ask-thinking-process`。
后端当前路线见 `docs/AGENT-DEVELOPMENT-CURRENT.md`（Backend 仓库）。

既有 Durable Ask、恢复、Memory Evidence UX、Trust Calibration、执行过程和候选方案比较已经吸收。
不回到旧版 Ask，也不创建新的平行记忆或状态管理。以当前分支代码及 CI 为准。
下一步：素材作为 AG-UI 用户消息的受权引用，照片/文档用于本次分析，衣橱导入由用户明确选择；素材处理事实、引用和结果与当前 Run 精确绑定。先在原生 iOS 交付。
历史分支、旧报告仅保留溯源，不作为开发入口。禁止强制删除有未提交改动的旧工作树；待汇总 PR 全量 CI 通过后再替换旧堆叠 PR。

素材第一片已接入普通 Ask：服务端能力开启后可选择 UTF-8 TXT / Markdown / CSV，最多 3 份、合计 16 KiB / 6000 字符，发送前可移除。素材随当前用户消息提交，使用既有 Run 恢复；不进入长期偏好，公开过程只展示已准备份数。仍待 CI 与真实场景验收。图片参考、PDF 原件/扫描件及视觉布局、Word、已有 Designer 草稿内素材及私有素材生命周期是后续片，不得标记为已交付。

PDF 文字层：由系统 PDFKit 在设备上提取，最多 10 MiB / 20 页，文字仍受现有材料合计上限约束；原件不上传、图片/扫描页与布局不被理解。页面覆盖元数据随原始 Run 幂等恢复，能力由服务端 aidrobe.ask_pdf_text/1 控制。文件读取在后台执行，账号/会话切换后丢弃晚到结果。\n\n图片参考：仅普通 Ask 当前轮 1 张图，最多 96 KiB/1024 px，设备本机转换并去元数据，与文档共用最多 3 份材料。服务端 capability aidrobe.ask_image_materials/1 开启后，参考素材菜单提供参考图片/文档，衣橱导入仍为独立操作。显示视觉模型观察到的服饰类别/配色/风格而非推理链，提交前校验现有 256 KiB 请求上限，重试保留原请求且后续不重传历史附件。暂不支持扫描/OCR、已有 Designer 草稿和多图比较。\n

扫描 PDF / Word：PDFKit 无文字层页由本机 Vision OCR（最多 4 个无文字层页，1800 px，保留 OCR 页与原生文字页的独立覆盖记录）。DOCX 通过固定 ZIPFoundation 0.9.21 内存读取受限正文 XML，不解压到磁盘、不读取宏或外部关系；不包含页眉页脚、批注、图像和排版。两类原件 <=10 MiB，继续共享 3 份/16 KiB/6000 字符文本限制，随原 Run 恢复；界面明确显示 OCR 不确定性和正文范围。新增 capabilities 与后端同步，原生包 159/159、App 42/42 本机通过。

当前对话素材保留：服务端 aidrobe.ask_material_scope/1 能力开启后可明确选择继续参考或替换现有来源，原生客户端读取权威 Thread 来源摘要；后续发送复用精确 source Run ID，不重传旧材料，移除在下一轮业务提交成功后生效（不等同历史物理删除）。源状态不明、跨会话或失效时不静默降级。已有 Designer 草稿继续走当前工具链，初次 setup 不接触素材正文。原生 Swift 包 161/161、App 43/43 已通过，abdddf2 远端 CI 全绿；后端 d585e73 全量 2801 passed / 16 skipped。

Designer Runtime/2：后端真实隔离环境首次设计及后续只换下装均提交完整 3 件衣物、3 轮文本调用；第二轮沿用已保留图文、0 次新视觉调用，精确保持上衣及鞋子的原 ID。新增 design_setup_rejected 的用户可读提示，保留旧搭配，不展示内部错误内容。旧版 v1 策略与原有校验不变。远端新提交 CI 以实时结果为准。

双图比较：aidrobe.ask_multi_image_materials/1 开启时允许逐张添加 2 张不同参考图，与文档总计不超过 3 份。图片单份 96 KiB、合计 144 KiB，原 256 KiB Run 请求限制不变。界面与传输保持文档在前、图片选取顺序在后，使用素材编号；同轮源材料按原始字节幂等恢复。展示真实的双图来源、各自配色/风格/正式程度与确定性交集，未知或不一致的比较事实不呈现。复用同一会话已保留来源，不重新上传。Swift Package 162/162 本机通过；本轮 App 模拟器命令被安全检查拦截，App 完整验收依 GitHub CI，不声称本机通过。

大衣橱候选调度：后端 runtime/3 新增候选抽样和 position identity 校验；iOS 只读呈现 candidate_shortlist 的筛选数量/初步组合数量，明确未通过真实验证前不显示已核实。仍沿用既有素材、搭配比较及提交证据机制。新增 UI 解析回归，完整验收依 GitHub CI。

素材生命周期：新增原生管理参考资料页，显示当前引用与按时间分页的历史素材元数据；每次撤销精确指向原始输入 Run，明确确认，不发送 Ask，不删除历史回答。使用 Thread generation、账号与 attachment token；撤销期间禁用发送，响应未知时重新获取权威状态。旧服务端继续支持旧下次发送移除机制。Swift Package 164/164 本机通过；最新 App 构建由 GitHub CI 核验。

天气敏感设计依据：显示服务端记录的 outfit_limits 布尔证据，区分已参考天气与未核实天气；两者都不代表实际保暖、防风防水或体感得到验证。场合/天气校验标签不再暗示实物性能保证。新增 App evidence 解析回归；普通对话保持原体验。完整验证以最新 CI 为准。

明确单日日期：服务端 runtime/6 固定原始请求的明确日期；新增 design_date_expired 用户反馈，要求重新指定日期，不把过期任务静默改成当天。

旅行行李：沿用现有 scenes 顺序传递逐日场合（旧的循环方案继续可读），逐天展示日历日期、未安排日及服务端天气来源和待确认原因。勾选时以服务端清单/计划为准，不恢复已清除的陈旧计划。日期场合冲突有可操作反馈；最新 App CI 待确认。

## 发布前原生交互验收（2026-12-14）

后端 4c94410 最新全量 2911 passed / 16 skipped，恢复专项 389 passed，CI 12/12；iOS 32916d8 CI 2/2。原生行李页补充逐日理由，仅在保存单品 ID 集及场合与对应 plan 完全一致时显示，明确清单不随新设计自动改动。App-hosted 全部 51/51（.build/native-acceptance-app-1797219826.xcresult）。真实 iPhone 17 Simulator / 隔离 Qwen 验收 testOReleaseCandidateRestoresTripAndContinuesDesign 1/1（.build/native-real-final-1797220584.xcresult；94.673s），恢复已有北京三日清单、显示第 2 天沿用原设计、原生输入局部修改、实际流式文本、已提交设计、重启恢复均通过。真实 Run 57AF0C0A-7D86-44DA-9F77-E33F748E91BC completed/committed；qwen3.8-flash 三轮 13408 文本 token；revision 3→4，目标日 2026-12-15 保持，只换白上衣为蓝色羊毛上衣，其他三件 ID 完全不变；已保存 packing cbfcf7ea-9d8a-52e1-a67c-7cdc33a1bd94 的 12 条记录、原 styling revision 引用保持不变。验收前环境 guard 正确拦截旧账号安装，修正实际安装和衣橱 API envelope 后成功；重复启动发现 revision 已为 4，安全拒绝，不重复提交。该 opt-in 用例会消耗一次真实模型请求，仅允许明确的隔离合成夹具；复验需准备新夹具，不能重置现有会话以掩盖结果。旧 snapshot / 历史 plan 不自动覆盖，天气仍未配置实际供应商。此次无后端生产代码修改、无迁移、未合并或正式部署。最新 iOS 远端 CI 仍须按提交核验。
