# Designer Session × Durable AG-UI 连续性验收

**日期：** 2026-12-08（北京时间）
**结论：** PASS（隔离开发环境真实 UI 验收）
**范围：** iOS Today → 既有 Designer Session → 两轮 Durable Run → 同一 Ask Conversation 持续提交

## 验收环境

- iOS Simulator：iPhone 17，iOS 27.2
- iOS Scheme / Test Plan：`Walkthrough` / `CanonicalLiveStream`
- 测试：`RealDataSimulatorUITests.testNDurableDesignerSessionContinuityAcrossRuns`
- API：`http://127.0.0.1:18081`
- Compose project：`aidrobe-durable-v21`
- PostgreSQL：`aidrobe_durable_v21`
- Alembic revision：`0069_provider_request_ledger`
- 当前 live provider：Qwen（`qwen3.8-flash`）
- 数据：独立 disposable 开发测试用户及合成衣物；未访问主项目数据库或生产环境

测试先验证已安装 App 的 `AIDROBE_APP_ENV=development`、API base URL 与 disposable user ID 一致，然后才访问隔离 API。测试只对该 disposable 用户的测试衣物执行 PATCH：把锁定上衣与休闲牛仔裤设为 `all_season`，并将牛仔裤正式度设为 30，确保当前日期下的真实穿搭校验有可行解。

## 实际交互路径

1. 从 Today 当前穿搭进入「聊聊这套」，提交首轮设计请求。
2. 首轮请求带有 base-outfit 上下文，走现有 legacy Ask 入口，建立并持久化 Designer Session；锁定白色圆领 T 恤。
3. 同一 Ask 页面连续提交两轮修改。两轮均由 Durable controller 发起，不能退回 legacy `/v1/ask`。
4. 第二轮把下装调整为原色直筒牛仔裤，保留锁定上衣和白色运动鞋。
5. 第三轮继续保留三件衣物，只优化穿着舒适度。

## 真实运行证据

XCTest 结果包：`.build/ios-designer-session-continuity-20261208-strict-r6-2245.xcresult`

执行结果：

| 指标 | 结果 |
|---|---:|
| 测试数 | 1 |
| 通过 | 1 |
| 失败 | 0 |
| 总耗时 | 67.6 秒 |

可复现命令（在 iOS 仓库根目录执行）：

```bash
xcodebuild -quiet -project Aidrobe.xcodeproj -scheme Walkthrough \
  -destination 'id=DE16E965-2525-44F5-B4B8-C1173A727F2C' \
  -derivedDataPath .build/dd -testPlan CanonicalLiveStream \
  -only-testing:AidrobeUITests/RealDataSimulatorUITests/testNDurableDesignerSessionContinuityAcrossRuns \
  -skipPackagePluginValidation build-for-testing

xcodebuild test-without-building -project Aidrobe.xcodeproj -scheme Walkthrough \
  -destination 'id=DE16E965-2525-44F5-B4B8-C1173A727F2C' \
  -derivedDataPath .build/dd -testPlan CanonicalLiveStream \
  -only-testing:AidrobeUITests/RealDataSimulatorUITests/testNDurableDesignerSessionContinuityAcrossRuns \
  -resultBundlePath .build/ios-designer-session-continuity-20261208-strict-r6-2245.xcresult \
  -parallel-testing-enabled NO -skipPackagePluginValidation
```

### 后端持久化复核

- Ask Conversation：`26891547-39e1-4b97-b5d8-fc1eba6e0a2e`
- Durable Thread：`740E8FA2-5782-4424-B690-F728E1A0DD89`
- Durable Run 1：`E90DF229-C2D2-4650-B061-353E73504B65`
  - `completed / committed`
  - Conversation precondition：`expected_revision=1`
- Durable Run 2：`F44F8A2E-E686-4934-9988-68D03E1BAACE`
  - `completed / committed`
  - Conversation precondition：`expected_revision=2`
- 最终 `styling_revision=3`
- 最新 Durable Domain Commit：`confirmed`
- Conversation 共 6 条消息：3 条 user、3 条 assistant；底层有 3 条 turn-level AskSession 记录（每轮一条），它们不是 3 个 Designer Session
- 三条 assistant 消息各有 3 个 `item_refs`，且每个引用均有 authoritative `item_ref_snapshots`
- 每轮引用类别均为 `top / bottom / shoes`
- 两轮 Durable 回复均保留锁定上衣和明确要求的休闲牛仔裤
- 最终 `needs_outfit_update=false`
- XCTest 对 Ask history 做前后差集，确认本次三轮交互只新增一个 Ask Conversation / Designer Session

### 截图

- 上一轮截图保存在本机结果包与原本的本地截图目录；下方 12 月 9 日复验提供当前入仓截图。

## 通过的能力

- legacy Ask Conversation 可由首个 Durable Thread 通过显式 revision precondition 接管。
- 后续 Durable Runs 保持同一 Thread 与同一 Ask Conversation 绑定。
- Run 级别的 domain precondition 按 1 → 2 前进，最终会话 revision 到 3。
- 设计 brief、锁定衣物、临时设计目标和衣物引用可以跨轮保留。
- Durable 回复中的衣物引用不仅是文本 ID，还能返回对应的 authoritative item snapshots。
- 完成一次设计修改后，`needs_outfit_update` 正确归零。
- 三轮交互没有重复创建额外 Designer Session / Ask Conversation。

## 边界与未完成事项

1. 这是 Qwen live provider 下的隔离 UI 验收，不代表 OpenAI provider 已通过。OpenAI Responses API 的 Durable 请求、stored response 与 read-only retrieval 是下一项验收。
2. 首轮仍通过现有 legacy Ask 入口建立 Designer Session；本次证明的是后续两轮 Durable adoption/continuity，不证明所有新 Designer Session 都能直接从 Durable 空白 Thread 创建。
3. Backend 的 `plugin.py` 与 `test_designer_session_continuity.py` 仍有本地未提交修改；本次运行使用的是已加载该本地代码的隔离容器。尚未推送，因此不能把这次结果等同于远端 PR CI。
4. 后端仓库 `AGENTS.md` 要求相关 pytest / Ruff / Mypy 由 GitHub CI 执行；本轮没有绕过该约束在本机运行后端测试。
5. 不包含生产部署、合并或发布。

## 本地状态

- iOS 新增严格 opt-in UI 验收，并保留原有 live test plan 与截图。
- Backend adoption 逻辑及对应测试仍在原 PR #236 worktree，未提交、未推送。
- 没有删除或清理其他 session 留下的工作树文件、测试计划、截图或结果包。


## 2026-12-09 · 只读夹具预检与跨 Conversation 防误发复验

- UI 验收前只读确认合成上衣与牛仔裤、季节标签、正式度和可穿状态，不再自动 PATCH 衣物。
- DurableThreadSession 拒绝将明确选中的不同 Conversation 发送到已绑定的旧 Thread；同一 Conversation 的有效 revision 仍以已确认的 projection 为准。
- AidrobeKit：149/149（23 suites）；AidrobeAppTests：24/24；真实 Qwen iPhone 17 Simulator 三轮设计验收：1/1（69.480 秒）。
- 真实 UI 执行仍使用既有隔离 Qwen 服务，不能把其结果等同于新 OpenAI ToolCallingLlm 或尚未完成的 Backend CI 镜像验收。
- 结果包：`.build/ios-provider-phase-app-20261209-001635.xcresult`、`.build/ios-designer-readonly-qwen-20261209-002255.xcresult`；Package 日志：`.build/ios-designer-provider-kit-regression.log`。

后端复核（合成数据）：

| 指标 | 实测 |
| --- | --- |
| Ask Conversation | c64440e9-402f-4b8b-91e8-f7718d79a2a8 |
| Durable Thread | B6A3518B-D65E-456C-869B-48ECBC1CB3F1 |
| 设计 revision | 1 → 2 → 3 |
| 历史 | 6 条消息，3 条完整 outfit 回复 |
| Durable Run 1 | 3B5C6197-CD81-4777-8D27-E062CCB503B2 |
| Durable Run 2 | 78247CBD-EF58-4E57-AD5D-24CB61AADF95 |
| Run 1 / Run 2 | completed / committed |
| Run 1 / Run 2 provider rounds | 3 / 4 |
| Run 1 / Run 2 provider total tokens | 11,645 / 15,387 |
| Run 1 / Run 2 server duration | 5,796 / 8,275 ms |

这是同一合成衣橱的两个不同设计修改轮次，不是跨 Provider 的等价 A/B 样本。

截图（本次复验）：[第二轮](N01-designer-second-durable-run.png) · [第三轮](N02-designer-third-durable-run.png) · [最终会话](N03-designer-session-final-continuity.png)。

本地 CanonicalLiveStream 测试计划包含机器专属 UUID 与绝对路径，且同时有不同账号的 opt-in 开关；不将这个本地配置设为仓库默认方案。干净 checkout 可从 Walkthrough scheme 定向执行上述 test case，使用 Xcode test runner environment 提供：

- AIDROBE_REAL_UI=1
- AIDROBE_DURABLE_DESIGNER_LIVE_UI=1
- AIDROBE_DURABLE_DESIGNER_LIVE_USER_ID（独立合成账号，须与 Debug App 配置一致）
- AIDROBE_DURABLE_DESIGNER_LIVE_ITEM_ID、AIDROBE_DURABLE_DESIGNER_LIVE_ITEM_NAME
- AIDROBE_DURABLE_DESIGNER_LIVE_CASUAL_BOTTOM_ID
- WALKTHROUGH_DIR（本机截图目录，可选）

只在确认 Debug App 连向 127.0.0.1:18081 隔离服务且已准备全季适用上衣、正式度 30 的全季牛仔裤、白色运动鞋等合成衣物后启用。普通 CI 不运行付费 live UI。

## 2026-12-09 · OpenAI Provider 真实 iOS 联合验收

**结果：PASS · iPhone 17 Simulator · 97.05 秒**

- Test：`RealDataSimulatorUITests.testNDurableDesignerSessionContinuityAcrossRuns`
- Result bundle：`.build/ios-designer-openai-20261209.xcresult`
- XCTest：1/1 Success；0 issue
- iOS App → 隔离 API `127.0.0.1:18081` → Durable Worker → OpenAI Responses API，全链路使用 OpenAI Provider。

真实后端证据：

| 指标 | 结果 |
| --- | --- |
| Ask Conversation | `9d9f3867-8c3a-4f20-a81c-01b92f0ebff7` |
| Durable Thread | `B1D9E811-EE24-4F4E-8E23-655FAA374131` |
| Design revision | 1 → 2 → 3 |
| 历史消息 | 6（3 user + 3 assistant） |
| verified outfits | 3/3 |
| Run 1 | `A6B95D2A-2CB5-4E27-9A4D-C85811FD9632` · completed / committed · 3 provider rounds · 11,503 tokens |
| Run 2 | `87E8D957-1984-4E90-9BFA-8120BFAA8222` · completed / committed · 3 provider rounds · 12,341 tokens |

三个 assistant 消息各有 3 个经过验证的衣物引用和 authoritative garment snapshots；锁定上衣、下装与鞋履跨轮保持，最终 `needs_outfit_update=false`。

OpenAI UI 截图：
- [第二轮 OpenAI Durable Run](O01-openai-second-durable-run.png)
- [第三轮 OpenAI Durable Run](O02-openai-third-durable-run.png)
- [OpenAI 最终 Designer Session](O03-openai-designer-session-final.png)

## 2026-12-09 · Provider 实测结论

使用同一组 3 件合成衣物和同样的两轮设计要求，底层 live Provider comparison：

| Provider | Turn 1 | Turn 2 | 平均耗时 | 两轮 tokens |
| --- | ---: | ---: | ---: | ---: |
| Qwen 3.8 Flash | 4.79 s | 6.63 s | 5.71 s | 21,996 |
| OpenAI GPT-5.2 | 13.92 s | 13.46 s | 13.69 s | 20,920 |

两者均为 2/2 完整穿搭验证通过，均保留锁定衣物并将 revision 推进至 3。OpenAI 的实际 iOS UI 联合验收也已通过。

结论仅适用于当前测试提示、合成衣橱和模型版本：OpenAI 具备完整 Designer Session 的端到端能力，但本轮 Qwen 约快 2.4 倍、Token 数相近。价格估算另见 Backend 的 `OPENAI_DURABLE_LIVE_ACCEPTANCE_20261208.md`，不把单次样本外推为长期 SLA。
