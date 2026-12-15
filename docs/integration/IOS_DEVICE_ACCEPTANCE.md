# iOS 真机验收清单（Durable Agent OS v2.1）

> **当前状态：`NOT YET EXECUTED`（尚未在物理 iPhone 真机执行）**
>
> 本清单定义 Aidrobe iOS 客户端（分支 `feat/durable-agent-os-v2.1`）在接通实际运行的 Durable Agent OS v2.1 后端服务后，必须在物理 iPhone 真机上逐项执行并留痕的验收场景。离线 fixtures 与 iOS Simulator 集成测试结果仅作为前置门禁，不替代以下真机实测。

## 前置条件与记录头（执行时必填）

执行前必须核对并填妥以下信息：

- **执行状态**：`NOT YET EXECUTED`
- **真机型号 / iOS 版本**：`<待填，例如 iPhone 17 / iOS 26.x>`
- **iOS 客户端 Commit / Build**：`<待填>`
- **后端环境 / Commit / 迁移版本**：`<待填；需确认迁移 0062-0068 已执行且具备 live 后端>`
- **`GET /platform/v1/products/aidrobe/capabilities` 实测返回**：
  - `protocol_version`：`1.0`
  - `delivery_profile`：`durable/1`
  - `schema_digest`：`4b5c93226838a0e72d88e6c5df20633c686c49fcb75d9be2815c6cbf9e48e71a`
  - `bindings` / `capabilities`：`<粘贴实测值>`
- **实测耗时基线**：
  - 已有 live Thread `first-activity` 延迟：`<待测 ms>`
  - 冷建连首事件延迟：`<待测 ms>`
  - Track B 首字延迟：`<待测 ms>`

---

## 真机验收场景（全部 `NOT YET EXECUTED`）

### 场景 1：强制杀进程与重启恢复（Force-Quit / Relaunch）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：游标与世代原子持久化、D-26、D-27
- **前置条件**：登录测试账号 A，在「问问」页打开或新建一个 Durable Thread 并完成至少一轮已确认保存的问答（或处于流式输出中途）。
- **复现步骤**：
  1. 记录当前 Thread ID、`thread_generation`、已显示的衣物卡片与文案前缀以及服务端日志中的最新 `seq_id`（设为 `N`）。
  2. 上滑进入系统多任务视图，强制上滑杀掉 Aidrobe App 进程。
  3. 重新点击桌面图标启动 App，切回「问问」页并打开同一 Thread。
  4. 在服务端再触发一条新事件（`seq_id = N + 1`）或在客户端再发送一条提问。
- **通过判据**：
  - 重启后本地直接还原原 `state_projection`、`messages_projection`、`thread_generation` 与 `appliedSeq = N`，无闪烁回退或旧草稿覆盖。
  - 抓包 / 服务端日志确认新建立的唯一 `GET /platform/v1/threads/{thread_id}/events` 请求携带 `after_seq=N`（或等价 `Last-Event-ID`）与原 `X-Durable-Thread-Generation`。
  - 未出现重复事件应用、重复消息或 `after_seq=0` 全量重拉（除非服务端返回 410 并走原子 Snapshot Resync）。

---

### 场景 2：切后台挂起与回前台恢复（Background / Foreground）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：iOS 后台挂起与前台追赶、单订阅防重、D-26
- **前置条件**：在「问问」页发起一个耗时 Run，在收到 `RUN_STARTED` 和首条进度 Activity 后（终态前）操作。
- **复现步骤**：
  1. 按 Home / 上滑退到桌面，保持 App 在后台运行 30 秒以上（覆盖系统挂起 TCP 连接），期间让服务端继续推进并产出事件至终态。
  2. 期间检查服务端日志与抓包，确认客户端未发出 `POST /platform/v1/runs/{run_id}/cancel`。
  3. 切回 App 前台，随后快速在「今日 / 衣橱 / 问问」Tab 之间来回切换 3 次，并锁屏/解锁一次。
- **通过判据**：
  - 退后台后服务端 Run 继续执行，零自动 `POST /cancel`。
  - 回前台后先完成必要鉴权刷新，再从后台前最后应用的 `after_seq` 建立**唯一一条** `GET /events` 订阅并无损补齐后台期间全部事件。
  - 反复切换 Tab / 多次回到前台期间，服务端观测该 Thread 活跃连接数始终为 `1`（无重复订阅）。

---

### 场景 3：断网 / 弱网恢复与只读 503 保护（Network Loss）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：指数退避重连、断线不取消 Run、EOF 截断与 503 `ledger_unavailable` 保护
- **前置条件**：已有活跃 Thread 且正在接收 Run 流式事件。
- **复现步骤**：
  1. 开启飞行模式（或关闭 Wi-Fi 与蜂窝数据）15 秒，观察页面顶部连接状态提示。
  2. 确认断网期间未触发服务端取消，页面保留已应用内容与衣物卡片。
  3. 关闭飞行模式恢复网络，观察自动重连与事件追赶。
  4. （配合后端故障注入）在相同游标处连续触发 2 次 200 响应头后直接 EOF 截断，并让 `POST /replay` 返回 `503 ledger_unavailable`。
- **通过判据**：
  - 断网期间显示「连接已断开，正在重连…」提示，未将 Run 误判为终态，未自动重复 POST 业务命令。
  - 恢复网络后按指数退避 + jitter 自动从最后已应用游标续订并补齐缺失帧。
  - 故障注入 503 时界面提示账本校验暂不可用、保留当前投影与游标，且服务端确认零重复业务 POST。

---

### 场景 4：切账号 / 注销 / 清空数据隔离（Account Switch / Logout / Clear-Data）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：`(serverURL, accountId, productCode, threadId)` 隔离、本地缓存清除
- **前置条件**：准备两个测试账号 A、B；账号 A 在「问问」页已有持久化 Thread 游标、衣物卡片与本地记录。
- **复现步骤**：
  1. 使用账号 A 进入「数据与隐私」→ 点击「清空衣橱和记录」，确认后切回「问问」页检查是否残留账号 A 之前的消息、游标或衣物卡片。
  2. 再次用账号 A 产生一条新 Thread 记录，然后退出登录并登录账号 B。
  3. 账号 B 打开「问问」页（若后端允许同名 Thread ID，使用同名 ID 复测），核对 `GET /events` 请求游标与界面展示。
  4. 强制杀进程重开，确认账号 B 仍看不到账号 A 的任何历史投影、衣物或工具回执。
- **通过判据**：
  - 「清空衣橱和记录」与「退出登录 / 注销」均调用 `AccountLocalData.clear()`，清除了 `AidrobeDurableThreads` 目录与会话书签。
  - 账号 B 不会复用账号 A 的任何游标、`thread_generation`、投影消息或 `handledToolCalls`。

---

### 场景 5：多设备版本冲突 Interrupt 与跨设备自动收起（Multi-Device Interrupt）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：`RUN_FINISHED(outcome.type="interrupt")`、`GET /platform/v1/interrupts/{id}`、`durable.interrupt.resolved`
- **前置条件**：两台设备（设备 1 为本真机 iPhone，设备 2 为另一台真机或模拟器）登录同一测试账号，并打开同一 Thread。
- **复现步骤**：
  1. 触发 `revision_conflict`，使服务端以 `RUN_FINISHED(outcome.type="interrupt")` 结束原 Run（含 `keep_current` / `retry_current` 选项）。
  2. 核对设备 1 弹出原生 `DurableInterruptSheet`，并通过 `GET /platform/v1/interrupts/{interrupt_id}` 校验状态与过期时间。
  3. **子用例 A（跨设备解决）**：在设备 2 上提交选择（生成新 Run 并发出 `CUSTOM durable.interrupt.resolved`），观察设备 1。
  4. **子用例 B（本机过期与完整覆盖）**：触发含过期项的 Interrupt，验证「确认选择」不可提交已过期项，只能通过「取消本次操作」提交完整覆盖（全部 interrupt ID 均带 `status`）的新 Run。
- **通过判据**：
  - 设备 2 解决后，设备 1 在收到 `durable.interrupt.resolved` 时自动收起原生确认 sheet，不再提示过时冲突。
  - 原 Run 保持 `interrupted`，新 Run 使用新 `runId` 与新 `Idempotency-Key`；遇 409 时自动刷新快照。

---

### 场景 6：Track B 叙事流中途失败保留已确认衣物卡与前缀（Confirmed Card After Track B Failure）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：已确认决定后的文字流、`verified-stream-error.json`、`domain_commit.status = confirmed`
- **前置条件**：后端配合注入 Track B `narrative_provider_error` 或 `narrative_mismatch`（在发出 `STATE_SNAPSHOT(domain_commit.status="confirmed", aidrobe.item_ids=[...])` 与部分 `TEXT_MESSAGE_CONTENT` 之后触发）。
- **复现步骤**：
  1. 在真机「问问」页提交一次搭配请求。
  2. 观察收到 `confirmed` 快照后衣物卡（经 `AskModel.garments` + 现有衣橱资源接口渲染）与「服务端已确认保存。」立即展示。
  3. 在部分解释文字输出后，触发服务端断流重连并收到 `RUN_ERROR(code="narrative_provider_error" | "narrative_mismatch")`。
  4. 检查页面呈现与后端请求日志。
- **通过判据**：
  - 已核实衣物卡片与已显示文字前缀保持可见，`domain_commit.status` 仍为 `confirmed`（不回退）。
  - `openMessages` 清空，Run 状态变为 `failed` 并单独展示未能完成提示。
  - 服务端日志确认客户端**没有**重发业务写 POST。

---

### 场景 7：生产试穿 Provider 不可用降级与观察契约（Try-On Provider Unavailable）

- **当前状态**：`NOT YET EXECUTED`
- **对应契约 / D 编号**：`observe.tryon`、503 降级语义、前端不自动重试不可用能力
- **前置条件**：当前后端尚未接入生产试穿图像 Provider（`GET /capabilities` 或试穿创建接口返回 503 / 能力未开启）。
- **复现步骤**：
  1. 检查 `GET /platform/v1/products/aidrobe/capabilities` 返回中 `observe.tryon` 状态。
  2. 在「问问」/ 搭配卡片中触发整套效果图生成或 `observeTryOn(assetID:)`：
     - 若能力关闭或创建返回 503，观察 UI 提示与当前搭配页状态；
     - 若测试环境提供模拟 `observe.tryon` 资产 UUID，观察 `execution.observe = {"kind":"tryon","resource_id":"<uuid>"}` 的阶段推进（`queued` / `processing` / `quality_check` / `ready` / `rejected_by_quality_gate` / `failed`）及显式取消仅结束观察。
- **通过判据**：
  - 生产试穿 Provider 缺失返回 503 时，客户端不崩溃、不隐藏已保存搭配卡片、不进入死循环自动重试，且保持现有游标与投影完整。
  - 发起 `observe.tryon` 时请求体满足 `input.messages == []` 且不含 `tools` / `resume` / `domain_preconditions` / `If-Match`；取消观察仅结束观察 Run，不影响底层资产。

---

## 本机离线 / Simulator 前置证据（不替代真机）

- 2026-12-05，iPhone 17 Simulator（iOS 27.2 / Xcode 27.2）全量 App scheme：154/154 passed，App-hosted 11/11；AidrobeKit：143/143。
- App-hosted 已覆盖：账号清空 / sign-out / Session expired 的 stream teardown 顺序；Track B narrative error 后保留 confirmed garment 与文字前缀；两个 Interrupt 的完整 Resume 使用新 Run ID。
- 同日执行 `xcrun devicectl list devices`，当前可见设备全部为 Simulator；没有检测到物理 iPhone，因此本清单 7 个场景仍全部为 `NOT YET EXECUTED`。
- 后端 worktree 当前没有 `.env` / `.env.local`，迁移 `0062-0068` 未执行；本机尚无可用 live 后端与真实 Provider 回包。不得将 Mock Transport / Simulator 结果记为 Live 或真机通过。

## 真机验收汇总表（待填写）

| 场景 | 状态 | 执行日期 | 设备 / iOS | 观测游标 / 连接数 | 结论与备注 |
| --- | --- | --- | --- | --- | --- |
| 1. Force-Quit / Relaunch | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 2. Background / Foreground | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 3. Network Loss & 503 | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 4. Account Switch / Logout / Clear-Data | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 5. Multi-Device Interrupt | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 6. Confirmed Card After Track B Failure | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
| 7. Try-On Provider Unavailable | `NOT YET EXECUTED` | — | — | — | 待 live 后端与真机执行 |
