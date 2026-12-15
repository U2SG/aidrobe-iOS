# iOS 模拟器与隔离 Durable 后端联调

## 2026-12-07 · 简洁助手、即时问题与多衣物体验优化

**客户端本轮验收：PASS；真实多衣物模型首次超时保留为 FAIL，简洁问题复验 PASS。** 本轮只修改 iOS worktree；后端 API、事件、账本、工具回执与协议保持原样。Debug 仍使用隔离服务 127.0.0.1:18081 和独立测试账号。

### 实现

- AskAssistantFeedback/Row 将业务 Run 的状态收敛到当前会话末尾。已完成回执、子任务不生成额外状态行；以权威 receipt_run_id 识别回执，对 RUN_STARTED 到 resolved CUSTOM 之间尚未识别的空回执根做展示保护。成功显示单一「已保存」；待保存、核对、失败、停止、Interrupt、连接恢复仍明确展示。停止只针对真实业务任务，不针对回执。原始 Run/Activity/Tool 仍在本地投影及后端账本，不删除。
- SubmittedTurn 使用实际提交 Run ID、本轮问题及之前答复/消息 ID 区分连续问答。问题立即展示，直到正确 canonical answer 接管。HTTP 202 不视作完成；任务执行及不确定 admission 期间防止新请求覆盖原请求。安全重试仍走原幂等意图。
- 对正文读取只接受匹配 answer_id 的业务答复，正常路径复用 controller 已取得的认证会话响应，避免再次 GET 同一 conversation。未加载时保留真正的已投影文本与衣物；仅已知服务端确认语语法作为元数据处理，不把它当模型正文。
- 继续复用 AskGarmentPresentation 和 AskGarmentRow；多衣物共用横向行，目标聚焦时根据行内容变化重新定位，覆盖衣橱晚到的状态。流式长度变化合并为 110 ms 尾缘跟随，用户拖动时取消自动跟随，已存在的高亮优先；定位动画尊重 Reduce Motion。无障碍标记仍能定位唯一真实卡片。
- 当前规范的 AskConversationMessage、AskHistoryItem 只有正文和衣物/搭配等引用，并没有可持久化的独立天气对象。因此天气仍展示权威回答中的天气文字，不靠自由文本猜测并执行天气组件；结构化天气卡及真正的逐 token 模型正文流属于后续契约与实测范围。

### 本轮验证

| 范围 | 实测结果 |
|---|---|
| Aidrobe scheme 全量 | **166/166 PASS**，0 failed、0 skipped（AidrobeKit 146、App-hosted 20，其中 DurableAskIntegrationTests 16） |
| 浅色单衣物真实 Qwen UI | 1/1 PASS，61.324 s（本轮中间版本；其后复用了正文响应、收敛了输入框状态） |
| 深色四衣物真实 Qwen UI 最终复验 | 1/1 PASS，58.777 s |
| 合约 / OpenAPI / git diff --check | PASS |

新增状态/确认语、流式跟随键、晚到衣物聚焦键的 4 项确定性回归。原有测试同时增加 HTTP 202 后禁止重复提交、保留 Track B 文本、正常会话只读取一次的断言。iPhone 17 Simulator / iOS 27.2。

### 真正的多衣物链路

独立账号原有 1 件 T 恤，使用真实 presign/upload/import/confirm 接口增加 3 件合成上装，总计 4 件 wearable。仍是 Fake Vision，仅验证真实导入业务和衣物引用，不验证视觉模型准确性。一次浅蓝衬衫确认后属性 PATCH 404，随后 GET 确认该件可穿且已持久化；未删除或重建已创建衣物。

首次多衣物问题带四个具体名字，真实 Qwen 进行了 9 次 search_wardrobe，4 轮后 TimeoutError，保存保守回答、item_refs=[]，UI 测试因没有可聚焦衣物失败。原始失败日志、回答与 worker 证据保留。没有放宽四件衣物断言。复验改成比较已有四件上装、不必重复搜索、不需要整套搭配或天气；真实 Qwen 用已有上下文一次完成，权威 answer item_refs 与 projection 的 4 个 UUID 完全一致。

- Thread：3F0A43C6-E9F9-4CF7-9427-66AF928CB63B
- Ask Run：9EBFD894-83D3-43F5-96D7-D088D3DFD58A
- Receipt Run：1A932F3A-1CEC-4A86-A329-EE606BB11A8B
- 业务和回执均 completed，工具 ui.focus_garment_slot completed，pendingToolCallIds=[]，初始订阅 after_seq=0，后台恢复、历史重开均 after_seq=19（200），窗口内仅两个 POST runs（202）。
- 无障碍层级与截图证实四张独立原生卡，首件藏青条纹衫高亮，位于可操作区域；末件黑色长袖衫通过水平拖动从屏幕外移入完整可见区域；恢复及历史重开四张卡依然存在且无重复高亮。当前服务端 focus 固定选 item_ids[0]；真正的服务端非首项自动聚焦仍需独立验证，不能把手动水平拖动当成该工具测试。

### 补充复验（11:13）· 已保存的真实四衣物回答与横向浏览

本次补充复用另一条已成功完成的真实 Qwen Thread，不再消耗模型预算：

- Thread：`A53842C0-C9E4-4F7A-8C45-B51B1C96FFEA`，快照 `through_seq_id=18`。
- Ask Run：`9154898D-CB45-4F87-9705-B9A4350FB959`，completed / success。
- Focus Tool：`ui.focus_garment_slot`，call `01a24e67-d20d-7d17-a173-6a8e507c41c7`，目标黑色长袖衫 `14dd85ca-3304-4b61-b111-de83b1ad95df`，completed。
- Receipt Run：`F1BD4263-41B1-45CD-ACC5-F0141391B6A8`，completed / success，`pendingToolCallIds=[]`。
- 权威 Ask answer：`c5852312-2036-41ad-9999-604cfd729416`；conversation：`fa9848a7-11b2-438a-90db-39631e50155f`；`item_refs` 与 projection 一致，恰好四件衣物。

最初的 provider-backed UI 运行已由真实 Qwen 返回四件衣物、显示四张原生卡片，并聚焦到黑色长袖衫；测试失败点是断言错误地假定模型返回顺序等于 UI 视觉顺序。无障碍层级证实黑色卡片实际在首位且已聚焦。之后修正为按屏幕坐标排序，并将横向手势方向改为右到左展示末端、左到右返回首端。

- 新增的 `RealDataSimulatorUITests.testJDurableRestoredMultiGarmentConversationCanScrollBothDirections` 在 iPhone 17 / iOS 27.2 上 **1/1 PASS，28.881 秒**。
- 该测试恢复当前已保存的 Ask 会话书签（Ask History 列表本身会排除当前正在打开的会话），断言四张唯一原生卡片，右到左滑动后最右卡片完整可见，再左到右恢复最左卡片；未重放之前的瞬时 focus，也未提交新 Run。
- 测试前后 Thread snapshot 均为 `through_seq_id=18`；UI 验收窗口没有新的 `POST /runs`，恢复订阅 `GET events?after_seq=18` 返回 200。

**模型预算边界**：隔离账号的日成本保护为 50,000 tokens，日志显示已用 50,567，后续新 Qwen Run 被 `cost_guard.exhausted` 拒绝。没有修改限额、绕过保护或继续消耗主项目密钥。因而本次横向滚动 UI 使用已保存的真实 Qwen 回答；不把成本保护拦截后的尝试算作 provider 通过。此前单衣物真实 Qwen、以及上面这条四衣物真实 Qwen 的服务端执行与工具回执仍有独立证据。

- [真实 Qwen 聚焦黑色长袖衫](ios-experience-20261207/01-qwen-focused-black.png) · [四件原生卡片](ios-experience-20261207/02-qwen-four-cards.png) · [聚焦自动清除](ios-experience-20261207/03-qwen-focus-cleared.png)
- [恢复后的四件卡片](ios-experience-20261207/04-restored-four-cards.png) · [滑至最右侧](ios-experience-20261207/05-rightmost-visible.png) · [返回最左侧](ios-experience-20261207/06-leftmost-restored.png)
- [Thread snapshot](ios-experience-20261207/qwen-thread-snapshot.json) · [权威回答](ios-experience-20261207/qwen-answer.json) · [API 日志](ios-experience-20261207/qwen-api-thread.log) · [成本保护日志](ios-experience-20261207/provider-and-budget.log)
- [多衣物浏览 UI 测试汇总](ios-experience-20261207/multi-scroll-ui-summary.json) · [全量 iOS 汇总](ios-experience-20261207/full-ios-test-summary.json)

此处真实 focus 目标是模型返回的四件衣物中的第一项；横向滚动已验证首尾可达，但**工具自动聚焦非首项衣物**仍未独立验收。多衣物新 provider 调用需等待隔离预算恢复或获得明确的额外预算授权。物理 iPhone 与 GitHub CI 也未验收。

### 证据

- [全量结果](ios-quiet-assistant-20261207/full-test-summary.json)
- [浅色即时问题](ios-quiet-assistant-20261207/light/H01b-question-submitted.png) · [浅色回答](ios-quiet-assistant-20261207/light/H03-answer-and-garment.png)
- [深色即时问题](ios-quiet-assistant-20261207/dark-multi/H01b-question-submitted.png) · [四件聚焦](ios-quiet-assistant-20261207/dark-multi/H02-focused.png) · [滑至最后一件](ios-quiet-assistant-20261207/dark-multi/H04b-last-garment-visible.png) · [历史重开](ios-quiet-assistant-20261207/dark-multi/H06-history-reopened.png)
- [最终快照](ios-quiet-assistant-20261207/dark-multi/thread-snapshot.json) · [真实请求](ios-quiet-assistant-20261207/dark-multi/api-thread.log) · [模型调用日志](ios-quiet-assistant-20261207/dark-multi/worker-tools.log) · [真实 UI 汇总](ios-quiet-assistant-20261207/dark-multi/ui-test-summary.json)
- [首次失败日志](ios-quiet-assistant-20261207/multi-first-attempt/ui-test.log) · [超时工具证据](ios-quiet-assistant-20261207/multi-first-attempt/worker-tools.log) · [保守回答](ios-quiet-assistant-20261207/multi-first-attempt/ask-answer.json) · [独立衣橱](ios-quiet-assistant-20261207/multi-wardrobe.json)

本轮未修改后端、Web/RN 或生产配置，未提交或部署。仍需真机、GitHub CI、真实视觉供应商，以及后端重复搜索/超时、非首项自动 focus 和结构化天气/真正模型正文流验证。

## 2026-12-06 15:10–15:13（上海）· 单一原生衣物组件与精准聚焦

**PASS（本轮优化）**：此前 12:47 验收发现的同轮重复衣物卡片及聚焦贴近顶部栏问题，已在浅色和深色真实 UI 复验中消失。

### 实现与范围

- `AskGarmentPresentation`（AskModel.swift）按已确认 answer ID 选择唯一答复归属，将已验证的 projection item IDs 对应原生组件合并到同一回答。正文尚未读取时暂存于会话尾部的候选回答区；读取完成后由正式回答接管。去重限定在单轮回答，历史不同轮的同一衣物仍保留。当前整套搭配已展示的同轮单品不额外重复。
- `AskGarmentRow`（AskView.swift）统一原生衣物行、详情导航、边框高亮和无障碍值。垂直定位以回答所属衣物行为目标，行内水平定位到指定衣物；临时区转为正式回答时重新计算目的地，防止自动定位新问题覆盖工具聚焦。
- 状态区保留连接、Activity、Domain Commit、Interrupt 与提交回执信息，不再额外渲染「关联衣物」卡片。没有修改服务端投影、协议、Tool 执行/幂等/回执机制，也未引入任意模型文本驱动的组件执行。
- 新增 2 项确定性测试：临时投影到正式回答的单行合并、多轮同衣物独立保留、正文暂不可用/旧历史断开时的保留策略。扩展 opt-in Live UI test，严格断言单一原生卡片、聚焦卡片位于顶部工具栏与输入框之间、恢复及重新打开历史不重复高亮且正文一致。

### 实测结果

| 项目 | 结果 |
| --- | --- |
| DurableAskIntegrationTests | 12/12 PASS |
| Aidrobe 全量 scheme | 162/162 PASS（AidrobeKit 146、App-hosted 16），0 failed、0 skipped |
| iPhone 17 / iOS 27.2 浅色 Live UI | 1/1 PASS，55.046 s |
| iPhone 17 / iOS 27.2 深色 Live UI | 1/1 PASS，53.254 s |
| contracts / OpenAPI / git diff --check | PASS |

两轮均使用隔离 API `127.0.0.1:18081`、原独立测试账号和同一合成衣物 `d716fa99-a04a-4b2a-9da2-a7e572d2c07e`，实际调用 Qwen。浅色模型直接利用已有衣橱上下文，深色模型调用了 search_wardrobe；两轮均返回正确 item_refs、confirmed projection 和 frontend focus tool。没有用 Mock 流代替真实 UI。原始无障碍层级、截图与 API 日志均交叉核验：每轮恰好一次业务 Run、一次工具回执 Run，两个 Run 均 completed；首次从 0 订阅，回前台与历史重开两次均从 19 续订（200）。每轮的同一衣物只出现一个可操作的卡片，焦点高亮自动消退，未重复触发。

| 模式 | Thread | Ask Run | Receipt Run |
| --- | --- | --- | --- |
| 浅色 | A193D21E-F2B0-4517-AD25-01CE5EE0450A | 4A2A1672-99B1-4707-AF7A-112A44885F89 | A9438576-1DB2-438A-AF61-CC5268E8940F |
| 深色 | FF557D09-9885-482C-A777-5F664D2E91F2 | 924F5BBB-1659-4C0B-9A8A-6755424C0150 | 272B9BDB-9AFC-40EE-9FAC-3D05F530B7A3 |

### 原始证据

- [优化前：重复卡片及顶部聚焦](ios-focus-20261206/attachments/F667AD87-B589-4A13-8013-842D15D0667F.png)
- [优化后：浅色聚焦](ios-single-garment-20261206/light/H02-focused.png) · [浅色历史重开](ios-single-garment-20261206/light/H06-history-reopened.png)
- [优化后：深色聚焦](ios-single-garment-20261206/dark/H02-focused.png) · [深色历史重开](ios-single-garment-20261206/dark/H06-history-reopened.png)
- [浅色快照](ios-single-garment-20261206/light/thread-snapshot.json) · [深色快照](ios-single-garment-20261206/dark/thread-snapshot.json) · [全量回归](ios-single-garment-20261206/full-test-summary.json)
- 本机结果包：`.build/ios-durable-v2.1-single-garment-focused-20261206.xcresult`、`.build/ios-durable-v2.1-single-garment-light-20261206.xcresult`、`.build/ios-durable-v2.1-single-garment-dark-20261206.xcresult`、`.build/ios-durable-v2.1-single-garment-full-20261206.xcresult`。

### 边界与后续

本轮只优化 iOS 展示和定位，仍通过已验证 item ID 复用应用原生组件，而非新增任意 UI/Markdown 执行协议。只实测一件衣物的通用 Ask 场景，多个衣物的横向滚动、真实设备触摸、多设备异常及真实视觉供应商另需验证；已存在的顶部技术状态仍会分别显示业务与回执 Run 的「处理完成」，应作为独立体验简化项。Swift 编译仍有之前存在的 onGeometryChange 隔离捕获警告。本轮未改后端、Web/RN 或生产，未提交、推送或部署。保留历史验收记录。

## 2026-12-06 12:47（上海）· 真实衣物、原生 Focus 与回执闭环

**PASS：已在隔离 Durable 后端及真实 Qwen 上完成端到端验收。** 之前空衣橱造成的 focus 业务验证缺口已补齐。本节只证明本次指定衣物与客户端的真实调用，不替代其他系统级门禁。

### 环境、导入与测试

- iPhone 17 Simulator，iOS 27.2；Debug API：`http://127.0.0.1:18081`；独立测试账户 `d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048`。
- 从 0 件衣物开始，使用项目已有的合成 T 恤绘图，通过 presign、隔离 MinIO 上传、import-tasks、confirm、属性 PATCH 真实接口导入 1 件「聚焦验收白色圆领T恤」，状态 wearable。Import task：`649a30c3-3f2e-4e13-b2cf-f611df50e688`；item：`d716fa99-a04a-4b2a-9da2-a7e572d2c07e`。视觉识别是隔离环境的 Fake Vision，不宣称真实视觉识别已验收。
- 新增光学/无障碍状态一致的卡片 accessibilityValue（已聚焦），及 opt-in XCTest `RealDataSimulatorUITests.testHDurableLiveGarmentFocusAndReceipt`，严格核对隔离地址、测试账号，并验证衣物卡片、瞬时聚焦、自动清除、真实答复、回前台不重复聚焦。固定测试衣物 ID 与独立账号只用于此次验收；测试不默认调用真实服务。
- Live UI：1/1 passed，0 failed，0 skipped，48.983 s；全量 Aidrobe scheme：160/160 passed（App-hosted 14，AidrobeKit 146），0 failed，0 skipped。contract check、OpenAPI normalize check、git diff --check 均通过。

### 关联证据与断言

| 对象 | ID / 状态 |
| --- | --- |
| Thread | `0D81EA33-A87D-4084-9348-E4BE72594720` |
| Generation | `441d0fad-35b4-4727-9e99-28dc8e169d5c` |
| Ask Run | `4E11331F-0BC9-4F33-A95D-175F0B206313` completed / success |
| Domain Commit | confirmed |
| Ask answer | `56c7f733-3f2f-4ed5-93fb-b6da286ca802` |
| Conversation | `6224d879-0351-47dd-ba0a-417266a27bcc` |
| Frontend tool | `ui.focus_garment_slot`，call `01a249ad-710a-7f6f-bd9f-105c767d2450` |
| Receipt Run | `D89AE4ED-5960-479F-8415-4BC45288A4D5` completed / success |

- Worker 实际执行 search_wardrobe 和 get_weather，共 3 轮。保存的回答引用恰好是导入衣物 UUID；服务端 confirmed projection 与 tool args 均是同一 UUID。
- 原生界面识别到衣物卡片且 accessibilityValue 为「已聚焦」，截图显示强调色边框；之后高亮消退，后台/前台恢复后无重复高亮。
- 服务端 tool 状态 completed，receipt_run_id 对应独立成功 Run，pendingToolCallIds=[]；客户端持久化记录 content={"acknowledged":true}、submitted=true。
- 验收窗口仅两个 POST /runs，分别为业务 Run 和回执 Run，均 HTTP 202；初始 GET events after_seq=0 和恢复 GET events after_seq=19 均 HTTP 200。服务端 snapshot through_seq_id=19，客户端 applied_seq=19。
- 本轮发现一个非阻塞 UX 问题：同一衣物在上方「关联衣物」和下方问答正文中重复渲染；自动聚焦时上方卡片靠近固定顶部栏。两处实际截图可见。未擅自修改既有信息架构。

### 结果与截图

- [真实 UI 测试汇总](ios-focus-20261206/ui-test-summary.json) · [全量测试汇总](ios-focus-20261206/full-test-summary.json) · [UI 测试日志](ios-focus-20261206/ui-test.log)
- [衣物导入后衣橱](ios-focus-20261206/attachments/76CCEFE3-BF72-4C9B-B67A-BE8B694C7BF1.png)
- [聚焦高亮截图](ios-focus-20261206/attachments/F667AD87-B589-4A13-8013-842D15D0667F.png) · [聚焦无障碍层级](ios-focus-20261206/attachments/C73D5DFF-841B-4CC3-B955-C9A6DAA8F4B8.txt)
- [回答与衣物](ios-focus-20261206/attachments/D2C3BA99-4872-4A1E-8A6E-A41B89D8F071.png) · [高亮清除](ios-focus-20261206/attachments/DDE21042-017C-4A4E-BD92-0AC5BAE44257.png) · [回前台](ios-focus-20261206/attachments/E0D5FAF1-C8C2-4C7D-B9C2-529030D9A4A9.png)
- [服务端快照](ios-focus-20261206/thread-snapshot.json) · [权威 Ask 回答](ios-focus-20261206/ask-answer.json) · [客户端落盘回执](ios-focus-20261206/client-receipt.json) · [请求日志](ios-focus-20261206/api-thread.log) · [真实工具调用](ios-focus-20261206/worker-tools.log)
- 本地结果包：`.build/ios-durable-v2.1-garment-focus-20261206.xcresult` 与 `.build/ios-durable-v2.1-focus-full-20261206.xcresult`。复验时仅使用隔离服务，未清空主账号，未改 backend / Web / RN，未部署或提交。保留这件测试衣物用于后续复验。

> **最新复验（2026-12-06 10:47–10:48，上海）：iOS Durable Ask 关键路径通过。** 原即时回答和历史重开两个缺陷已修复，并在 iPhone 17 / iOS 27.2 上通过真实 Qwen + 隔离 Durable API 的 UI 验收。DurableAskIntegrationTests 10/10 通过；真实 UI 测试 1/1 通过。以下 01:03–01:17 记录保留为修复前历史。

## 最新复验：即时回答与历史 Thread 恢复（10:47）

| 项目 | 最终结果 |
| --- | --- |
| UI 测试 | Walkthrough / RealDataSimulatorUITests.testGDurableLiveSingleAskAndReconnect：**1 passed / 0 failed / 0 skipped**，55.5 秒 |
| 全量 iOS 测试 | Aidrobe scheme：**160 passed / 0 failed / 0 skipped**（xcresult 汇总） |
| Durable Ask 集成测试 | DurableAskIntegrationTests：**10/10 passed**；两项针对即时回答与 Thread 恢复的测试也单独通过 |
| 设备 | iPhone 17，iOS 27.2，DE16E965-2525-44F5-B4B8-C1173A727F2C |
| 隔离用户 | d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048 |
| Debug API | http://127.0.0.1:18081；Release 仍解析为 production / https://api.aidrobe.app |
| Durable Thread | 1778D329-F423-4250-92BE-C12E805112CA |
| Durable Run | 27772364-C3B6-4E2B-903A-EBE956188F26，completed / success |
| Ask conversation / answer | ab1c07cf-b37d-4d57-bf66-1f437a5b959e / 9443a731-9c3d-4f00-b45c-ca49d8a841ef |
| 事件游标 | Thread snapshot through_seq_id=11；后台恢复与历史重开均从 after_seq=11 续接 |

### 已修复的问题

1. **即时回答**：Durable 的 TEXT_MESSAGE_CONTENT 仍是通用确认语「已保存这条回答。」；客户端现在将其保留为提交元数据，读取 STATE_SNAPSHOT.aidrobe.answer_id，通过已有 Ask conversation API 获取已保存的权威回答，并在当前对话立即显示。UI 测试验证实际显示内容与历史重新打开后的正文完全相同。
2. **历史重开**：客户端持久化并恢复 business ask_conversation_id → Durable thread_id / generation / cursor 映射。验收先发送并保存一条 Ask，再点「新对话」主动 detach，最后从「之前问过」重新打开同一条记录。客户端正确恢复原 Thread 1778D329-F423-4250-92BE-C12E805112CA，没有把业务 Conversation ID 拼入 Durable Thread URL。

### 服务端请求证据

- 新 Thread 创建：POST /platform/v1/threads → **201**。
- 初始订阅：GET /platform/v1/threads/1778D329-F423-4250-92BE-C12E805112CA/events?after_seq=0 → **200**。
- Run 提交：POST /platform/v1/threads/1778D329-F423-4250-92BE-C12E805112CA/runs → **202**。
- canonical Ask conversation 读取：GET /v1/ask/conversations/ab1c07cf-b37d-4d57-bf66-1f437a5b959e → **200**。
- 后台恢复及历史重开：同一 Durable Thread 的 GET …/events?after_seq=11 → **200**。
- 本次验收窗口内未发现 Durable Thread events / runs 的 **404**。

Qwen 在最终复验中返回了有效的结构化回答，已保存到 Ask history，并由 UI 立即展示。一次较早的中间复验曾出现 ask.structured_output.parse_failed，服务端按安全策略返回保守 fallback；最终复验成功，但结构化输出的偶发不稳定仍值得在后续模型评测中跟踪。

### 最新证据文件

- [02 问问入口](ios-preflight-20261206-1048/02-ask-opening.png)
- [05 即时回答](ios-preflight-20261206-1048/05-ask-settled.png)
- [07 后台恢复](ios-preflight-20261206-1048/07-after-foreground.png)
- [08 历史列表](ios-preflight-20261206-1048/08-history.png)
- [09 历史重开后的同一回答](ios-preflight-20261206-1048/09-history-reopened.png)
- [验收后保持运行的 App](ios-preflight-20261206-1048/10-app-left-running.png)
- [UI 测试结果](ios-preflight-20261206-1048/ui-test-summary.json) · [完整 UI 测试日志](ios-preflight-20261206-1048/ui-test.log)
- [全量 iOS 测试汇总（160/160）](ios-preflight-20261206-1048/full-unit-test-summary.json) · [全量测试日志](ios-preflight-20261206-1048/full-unit-test.log)
- [Thread snapshot](ios-preflight-20261206-1048/thread-snapshot.json) · [Ask canonical answer](ios-preflight-20261206-1048/latest-ask.json) · [API 订阅日志](ios-preflight-20261206-1048/api-history-reopen.log)

本轮只修改 iOS 工作树和本地验收文档/截图，未修改 backend、Web/RN、生产配置；未提交、推送或部署。


2026-12-06 01:03–01:17（上海）。**部分通过。** 从「问问」提交一次真实问题，App 创建了 Thread，Run 已提交并完成。前后台切换后，同一 Thread 从游标 11 续订。用户在即时页看到「已保存这条回答。」，需从「之前问过」打开该问题才能看到正文。历史页恢复正文后，以业务 conversation ID 订阅 Durable 事件时收到了 404。

## 构建和环境

| 项目 | 本次实测 |
| --- | --- |
| 工作树 | `aidrobe-ios-durable-agent`，分支 `feat/durable-agent-os-v2.1`，HEAD `cd42fe0`，构建时包含工作树已有改动 |
| 构建 | `Walkthrough` / Debug，`CODE_SIGNING_ALLOWED=NO`，全新 `/tmp/aidrobe-ios-live.8KH5UP/DerivedData`。构建、安装、启动成功，PID `46753`。构建记录含 AskView.swift:291 的两项 Swift 并发警告 |
| 目标 | iPhone 17，iOS 27.2，`DE16E965-2525-44F5-B4B8-C1173A727F2C`，结束时保留在已打开的回答页 |
| Debug | 已核实 `Config/Debug.local.xcconfig` 受 Git 忽略。产物 Info.plist 中 `AIDROBE_API_BASE_URL=http://127.0.0.1:18081`、`AIDROBE_DEV_USER_ID=d3a7b8c1-4e92-4f6b-8d31-7a2c9e5f1048`、`CFBundleIdentifier=app.aidrobe.ios`；模拟器持久化的 Thread 也记录了这个端点和账号 |
| Release | Xcode 解析为 `production`、`https://api.aidrobe.app`、`app.aidrobe.ios`。Release.xcconfig 中开发用户为空。本次只运行 Debug |

[构建命令和结果](ios-preflight-20261206-0105/build-summary.log) · [Debug 产物配置](ios-preflight-20261206-0105/debug-plist.txt) · [Release 解析值](ios-preflight-20261206-0105/release-settings.txt) · [启动日志](ios-preflight-20261206-0105/launch.log)。完整构建结果位于 `/tmp/aidrobe-ios-live.8KH5UP/Build.xcresult`。

## UI 操作和事件

1. 在欢迎页点「开发版本：以测试账号进入」，经「跳过」「跳过」「直接进入」打开「问问」。产品 capabilities 和工具目录均返回 200。[欢迎页](ios-preflight-20261206-0105/01-launch.jpg) · [问问入口](ios-preflight-20261206-0105/02-ask.jpg)
2. 在输入框提交一次 “Why do breathable fabrics feel comfortable? Answer in one sentence.”。使用通用面料问题，便于在空衣橱上验证回答。App 发出 `POST /platform/v1/threads`（201）和该 Thread 的 `POST /runs`（202）。Run 状态查询为 `completed / committed`，序号 1–11。[发送前](ios-preflight-20261206-0105/03-draft.jpg) · [处理中](ios-preflight-20261206-0105/04-sent.jpg) · [Run](ios-preflight-20261206-0105/run.json)
3. 首次订阅 `GET …/events?after_seq=0` 返回 200。App 收到状态快照，展示进度、服务端确认保存和「处理完成」。第 5 帧是带 answer ID 的 `STATE_SNAPSHOT`，第 7 帧的正文为「已保存这条回答。」，第 11 帧是 `RUN_FINISHED`。即时页展示了这条确认消息，未展示面料问题的回答正文。[即时页](ios-preflight-20261206-0105/05-settled.jpg) · [模拟器持久化投影](ios-preflight-20261206-0105/client-thread.json)
4. 按 Home 进入主屏，再点「衣然」。App 回到同一结果页，同一 Thread 的 `GET …/events?after_seq=11` 返回 200。此期间日志只有一次创建 Run 的 POST。客户端落盘的 generation、cursor、Run 和消息与服务端一致。[主屏](ios-preflight-20261206-0105/06-home.jpg) · [回到前台](ios-preflight-20261206-0105/07-foreground.jpg) · [UI 操作期间的 API 日志](ios-preflight-20261206-0105/api-ui.log)
5. 点「之前问过」，打开本次问题。业务对话 GET 返回 200，屏幕显示完整回答，以「透气面料能让空气和水汽在皮肤与外界之间流动」开头。随后 App 以业务 conversation ID 订阅 `/platform/v1/threads/46e422aa-4251-4f01-a551-dd292917ddde/events?after_seq=0`，返回 404。历史页正文读取成功，历史入口恢复原 Durable Thread 的订阅未通过。[历史列表](ios-preflight-20261206-0105/08-history.jpg) · [回答正文](ios-preflight-20261206-0105/09-reopened.jpg) · [含历史访问和诊断请求的日志](ios-preflight-20261206-0105/api-with-history.log)

| 本次 UI 对象 | ID |
| --- | --- |
| Durable Thread | `36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A` |
| Thread generation | `898649d7-0781-423b-a56d-e6bab47864ad` |
| Durable Run | `DA6D879F-AC5F-4831-A9D3-B45B8300FF5A` |
| Ask conversation | `46e422aa-4251-4f01-a551-dd292917ddde` |
| Answer / Ask session | `b6491eb7-d225-4b63-8a84-5745d40a512f` |

## Snapshot、SSE 和 focus 的证据边界

- **Snapshot**。正常 UI 新建和续订路径通过事件更新投影。本轮未触发需要回补快照的条件。用同一专用账号只读 GET 该 Thread 的 `/snapshot` 得到 200，`through_seq_id=11`，与 App 的 `applied_seq=11` 一致。此 GET 由验收探针发出。[服务端 snapshot](ios-preflight-20261206-0105/server-snapshot.json) · [响应头](ios-preflight-20261206-0105/snapshot-headers.txt)
- **事件绑定**。原生客户端默认优先 Protobuf。UI 访问日志展示了两次订阅的游标和 200，未记录响应媒体类型。对同一 Thread 用 App 默认 Accept 做只读请求，服务端选中 `application/vnd.durable-ag-ui.event+proto`。另行显式请求 `text/event-stream`，返回 200、`durable/1` 和相同 generation，收到序号 1–11。此次验证了原生 UI 续订和服务端 SSE 交付；App 的 SSE 降级路径仍未经实测。[默认协商](ios-preflight-20261206-0105/app-preference-headers.txt) · [SSE 响应头](ios-preflight-20261206-0105/sse-headers.txt) · [SSE 事件原文](ios-preflight-20261206-0105/sse-events.txt)
- **衣物聚焦**。目录提供 `ui.focus_garment_slot`，需要可归属到当前用户衣橱或投影的衣物 UUID。本次 `item_ids=[]`、Run 的 `tools={}`，客户端 `handled_tool_calls={}`。没有可聚焦衣物或服务端工具调用，故聚焦、高亮和回执均未实测。[工具目录](ios-preflight-20261206-0105/catalog.json) · [客户端记录](ios-preflight-20261206-0105/client-thread.json)

## 已有 provider smoke 记录

按交接记录，隔离 worker 使用 Qwen `qwen3.8-flash` 和 QWeather。此前 Thread `qwen-smoke-20261206-001` 上，`qwen-smoke-run-20261206-002` 完成通用 Ask，`qwen-smoke-run-20261206-003` 完成 Qwen + QWeather。首次具体穿搭查询在空衣橱下因结构化输出解析失败而被保守抑制。三项均属既有后端记录。本次模拟器 Run 由上表单独标识，已有 UI、领域保存和事件证据；未取得逐 Run 的模型供应商调用日志。

## 2026-12-07 · Canonical Ask answer stream client integration (code-only)

The client now recognizes the optional aidrobe.canonical_answer_stream/1 capability. For servers that advertise it, the controller waits for the submitted Run to complete successfully before calling the existing Ask conversation endpoint for structured metadata. A cancelled or failed live delivery keeps its visible prefix; it is not silently replaced with the full saved answer. During the Run, the standard TEXT_MESSAGE_CONTENT projection is already the user-visible canonical answer; no second transcript is introduced. The existing API hydration remains necessary for structured weather, styling, trip intent and AskModel/history synchronization. Servers that omit the capability retain the prior immediate-hydration behavior.

The local regression suites now pass: AidrobeKit swift test 147/147 and xcodebuild app-hosted AidrobeAppTests 20/20 on an iPhone 18 Pro Simulator. The new canonical answer stream test passed. No real Qwen/QWeather, live Durable API, backend GitHub CI or physical-device acceptance was run for this change. The backend feature flag is still default-off; do not enable it until backend CI and coordinated API + Durable Worker rollout are complete.

### 2026-12-07 · Structured Ask weather hydration correction (code-only)

AskWeatherContext.date is generated as a String in OpenAPI date-only format. The weather card now formats the month/day directly from that value rather than applying a timestamp formatter. The canonical-stream integration fixture carries structured weather_contexts and checks native weather + narrative composition and summary de-duplication. The local AidrobeKit suite passed 147/147 and the iPhone 18 Pro Simulator app-hosted suite passed 20/20, including the canonical stream + structured weather integration case. No live backend or real Provider test was run.

Local test evidence, 2026-12-07: Packages/AidrobeKit swift test passed 147 tests; xcodebuild test -only-testing:AidrobeAppTests passed 20 app-hosted tests on iPhone 18 Pro Simulator. The new canonical answer stream test passed. No real Provider or live Durable backend request was made, and the backend feature flag remains off.

## 2026-12-07 14:35 · Legacy capability fallback and final iOS regression suite

- AidrobeKit swift test: **148/148 passed**, 23 suites.
- App-hosted Xcode suite: **21/21 passed** on iPhone 17 / iOS 27.2 (DurableAskIntegrationTests 17/17; TodayReadinessTests 4/4).
- New old-server compatibility test: when capabilities omit aidrobe.canonical_answer_stream/1, the client hydrates the confirmed Ask answer before RUN_FINISHED, preserving deployed-server behavior.
- Canonical path covers a foreign interleaved Run, exact streamed text, delayed structured weather hydration, native weather + narrative composition and de-duplication.
- Failure path covers confirmed garment retention, visible prefix preservation, no silent full-answer fetch after RUN_ERROR, and one explicit user-triggered recovery fetch.
- Final result bundle: .build/ios-app-hosted-canonical-answer-final-20261207.xcresult. The separate legacy test result is .build/ios-legacy-canonical-fallback-20261207.xcresult.

The currently running isolated API at 127.0.0.1:18081 returns a Durable capabilities response but does not advertise aidrobe.canonical_answer_stream/1. It is therefore still on the legacy path. No real Qwen/QWeather request was made; no daily quota guard was bypassed. The backend feature flag remains default-off until the updated backend is validated in GitHub CI and rolled out to the isolated API and all Durable workers together.

## 2026-12-07 14:50 · Reader capability remains stable across writer rollback

The backend contract now keeps aidrobe.canonical_answer_stream/1 advertised while the new reader is deployed, even if DURABLE_CANONICAL_ANSWER_STREAM_ENABLED is false. The flag controls only new reference writes. The client has an integration test for the resulting writer-off case: generic acknowledgement only, no early conversation GET, then one canonical-answer hydration after successful RUN_FINISHED.

Focused Xcode test: 1/1 passed. Full App-hosted suite: **22/22 passed** (DurableAskIntegrationTests 18/18; TodayReadinessTests 4/4), iPhone 17 / iOS 27.2. Result bundle: .build/ios-app-hosted-canonical-answer-final2-20261207.xcresult. This remains offline Mock HTTP / Stream evidence; the local 18081 API has not yet been updated to the new reader and does not advertise the capability.
