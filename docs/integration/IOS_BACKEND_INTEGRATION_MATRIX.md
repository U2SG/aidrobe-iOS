# iOS ↔ Backend Durable Agent OS v2.1 集成核对矩阵

本文档仅针对 iOS 侧实现（worktree：`aidrobe-ios-durable-agent`，分支：`feat/durable-agent-os-v2.1`，基线 commit：`cd42fe0`）逐一核对后端 Durable Agent OS v2.1 契约的全部 13 个 API operation、4 种 wire binding 及核心恢复语义。

> 证据边界声明：以下“契约 / 离线状态”基于仓库内源码审阅、离线 fixtures 与 `AidrobeKit` 单元测试实测结果；**所有 live 后端联调、真实模型 Provider 响应、数据库迁移 `0062-0068` 执行与 iOS 真机验收均尚未具备条件，明确标为 `BLOCKED`**，不把离线通过推定为 live 联调通过。

## 固定协议锚点

| 锚点 | 后端契约值 | iOS 源码核对 | 状态 |
| --- | --- | --- | --- |
| AG-UI Protocol Version | `1.0`（同 major 新 minor / 不可解析放行，不同 major 拒绝） | `DurableProtocol.protocolVersion = "1.0"`；`AGUICompatibility.acceptsPeerVersion(_:)`（`DurableProtocol.swift:6, 320-333`） | `PASS` |
| Delivery Profile | `durable/1` | `DurableProtocol.deliveryProfile = "durable/1"`（`DurableProtocol.swift:7`） | `PASS` |
| Envelope Version | `1`（`uint32`） | `DurableProtocol.envelopeVersion = 1`；`Durable_Agui_V1_DurableEventFrame`（`DurableProtocol.swift:8`、`Generated/envelope.pb.swift:26-101`） | `PASS` |
| Schema Digest (SHA-256) | `4b5c93226838a0e72d88e6c5df20633c686c49fcb75d9be2815c6cbf9e48e71a` | `DurableProtocol.pinnedSchemaDigest` + `Fixtures/Durable/ag-ui/1.0/schema.sha256`（`DurableProtocol.swift:10`、`DurableWireVectorTests.swift:24-28`） | `PASS` |
| Opaque ID 路径编码 | 匹配 `[A-Za-z0-9_-][A-Za-z0-9._-]*` 原样使用，其余 `~` + 无 padding base64url（≤512 UTF-8 bytes） | `DurableIdentifier.encodePathSegment(_:)` / `decodePathSegment(_:)`（`DurableProtocol.swift:28-97`） | `PASS` |
| 64-bit 游标编码 | JSON/SSE 十进制字符串（`Int64`，绝不转 `Double`），覆盖 `> 2^53`（`9007199254740993`） | `DurableCursor.parse(_:allowZero:)` / `format(_:)`（`DurableProtocol.swift:101-124`） | `PASS` |

## 全部 13 个 API Operations 核对表

| # | Operation (`operationId`) | Method & Path | 请求 / Header / Body / 状态码核对要点 | iOS 契约状态（离线） | Live 联调状态 | 精确源码与测试证据 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | `runStandardAgent` | `POST /agui/v1/agent` | 裸 `RunAgentInput` JSON；`Content-Type: application/json`；`Accept` 支持 `text/event-stream` 与 `application/vnd.ag-ui.event+proto` 协商；200 按 `Content-Type` 选 `StandardSSEDecoder` / `StandardProtobufDecoder`；401 走 `APIClient.openStream` 单飞刷新；非 200 走 `DurableError.classify`。 | `PASS` | `BLOCKED`（无 live 后端 / 无真实 LLM Provider 响应） | `DurableAPI.swift:731-790`、`StreamDecoders.swift:167-193, 361-379`、`APIClient.swift:255-278`、`DurableSessionRecoveryTests.swift:840-883` |
| 2 | `getCapabilities` | `GET /platform/v1/products/aidrobe/capabilities` | 路径编码 `productCode`；200 解码 `product_code` / `protocol_version` / `delivery_profile` / `schema_digest` / `bindings` / `capabilities`；`requireCompatibleSchema()` 校验固定 `schema_digest` 与 major 版本，不匹配触发 `.upgradeRequired`。新增可选能力 `aidrobe.canonical_answer_stream/1`，缺失时走旧版即时 conversation hydration；存在时先展示 TEXT_MESSAGE_CONTENT，Run 成功终态后再 hydrate 结构化数据。 | `PASS (local)` | `BLOCKED`（后端功能开关关闭、无 live CI 证据） | `DurableAPI.swift:364-416, 483-487`、`DurableAskController.swift:646-689`、`DurableAskIntegrationTests.swift:testCanonicalAnswerStreamRendersBeforeStructuredHydration` |
| 3 | `listTools` | `GET /platform/v1/tools` | 200 解码 `{"tools": [ToolManifest]}`。`ToolManifest` 支持 v2.1.1 `product_code` 与 `write_irreversible`，并在 `FrontendToolRegistry.intersect(serverCatalog:productCode:)` 中按 `scope.productCode` 过滤；已直接消费同步自后端的权威 `exchanges.json`、`frontend-tools.json` 与 `tool-manifest.schema.json`。 | `PASS` | `BLOCKED`（无 live 后端实例） | `DurableAPI.swift:316-362, 490-493`、`DurableThreadSession.swift:53-62, 256-261`、`DurableScenarioTests.swift:335-456` |
| 4 | `createThread` | `POST /platform/v1/threads` | 请求体 `{}` 或 `{"thread_id", "product_code"}`；201 解码 `ThreadInfo`（`thread_id`, `product_code`, `latest_seq_id` `Int64`, `home_region`, `status`, `thread_generation` UUID）；世代变化时清空旧游标/投影/回执/待发意图。 | `PASS` | `BLOCKED`（迁移 `0062-0068` 未执行 / 无 live 后端） | `DurableAPI.swift:5-47, 496-503`、`DurableThreadSession.swift:278-293`、`DurableSessionRecoveryTests.swift:179-231` |
| 5 | `getThread` | `GET /platform/v1/threads/{thread_id}` | `thread_id` 经 `DurableIdentifier.encodePathSegment` 编码；200 解码 `ThreadInfo`（6 个必填字段，十进制 `latest_seq_id`）。 | `PASS` | `BLOCKED`（无 live 后端） | `DurableAPI.swift:21-47, 506-510`、`DurableScenarioTests.swift:323-324` |
| 6 | `acceptRun` | `POST /platform/v1/threads/{thread_id}/runs` | 请求体 `DurableRunRequest { input, execution?: { domain_preconditions?, observe? } }`；发送 `Idempotency-Key`（1..160 可打印 ASCII）、可选 `If-Match`（强 ETag `"0".."9007199254740991"`）与已知 `X-Durable-Thread-Generation`；两者并传校验一致；`observe` 校验空 `messages` 且无 `tools`/`resume`/前提；202 解码 `AcceptedRunResponse`（`accepted_seq_id` 十进制 `Int64`）；处理 409/410/412/413/421/429/503/401。 | `PASS` | `BLOCKED`（无 live 后端；试穿生产 Provider 缺失，observe.tryon 可能返回 503） | `DurableAPI.swift:49-139, 513-567`、`DurableProtocol.swift:128-180, 261-288`、`DurableThreadSession.swift:325-410, 660-721`、`DurableSessionRecoveryTests.swift:580-701` |
| 7 | `subscribeThread` | `GET /platform/v1/threads/{thread_id}/events` | 支持 `after_seq` 查询参数或 `Last-Event-ID` header；发送 `X-AGUI-Delivery-Profile: durable/1`、已知 `X-Durable-Thread-Generation` 与 `Accept`（Durable Protobuf / SSE）；校验 200 响应头 `X-Durable-Thread-Generation`（必填）、`X-AGUI-Delivery-Profile` 与 `X-AGUI-Schema-Digest`；按 `Content-Type` 分发 `DurableProtobufDecoder` / `DurableSSEDecoder`；410 触发原子 Snapshot Resync；401 走单飞刷新。**本轮修复**：`DurableSSEDecoder` 兼容 `durable:` 中显式 `null` 的 `primary_domain_revision` / `domain_commit_id`。 | `PASS`（本轮修复原 `MISMATCH`） | `BLOCKED`（无 live 后端） | `DurableAPI.swift:570-664`、`StreamDecoders.swift:197-278, 383-398`、`DurableThreadSession.swift:749-919`、`DurableSessionRecoveryTests.swift:123-387, 704-751` |
| 8 | `getSnapshot` | `GET /platform/v1/threads/{thread_id}/snapshot` | 支持按 `threadId` 构造路径或直接使用 410 返回的 `snapshot_url`；200 解码 `ThreadSnapshotResponse` 并经 `ThreadProjectionState.validated` 严格校验 `state_projection` / `runtime_projection`；原子替换投影、游标与世代；503 `ledger_unavailable` / `snapshot_unavailable` 保留现有游标与投影。 | `PASS` | `BLOCKED`（无 live 后端） | `DurableAPI.swift:173-202, 667-675`、`ThreadReducer.swift:254-289`、`ThreadPersistence.swift:342-360`、`DurableSessionRecoveryTests.swift:234-387` |
| 9 | `replayThread` | `POST /platform/v1/threads/{thread_id}/replay` | 请求体 `ReplayRequest { after_seq?, through_seq?, limit?(1..256), allow_archive? }`；发送已知 `X-Durable-Thread-Generation`；200 解码 `ReplayResponse`（`through_seq` / `next_after_seq` `Int64`、`has_more`、`events: [DurableDeliveryFrame]`、`thread_generation`）；重复 EOF 截断触发只读诊断并正确保留 503 `ledger_unavailable` / `archive_unavailable` 状态。 | `PASS` | `BLOCKED`（无 live 后端 / 无归档存储环境） | `DurableAPI.swift:260-314, 678-693`、`DurableThreadSession.swift:605-630, 946-980`、`DurableSessionRecoveryTests.swift:390-433` |
| 10 | `getRun` | `GET /platform/v1/runs/{run_id}` | `run_id` 经 `DurableIdentifier.encodePathSegment` 编码；200 解码 `RunStatusInfo`（`thread_id`, `run_id`, `status`, `outcome_code?`, `start_seq_id` `Int64`, `end_seq_id?` `Int64`）。 | `PASS` | `BLOCKED`（无 live 后端） | `DurableAPI.swift:141-171, 696-700`、`DurableScenarioTests.swift:329-330` |
| 11 | `cancelRun` | `POST /platform/v1/runs/{run_id}/cancel` | 显式取消才调用（页面消失/后台/断网不调用）；发送已知 `X-Durable-Thread-Generation`；202 解码 `RunStatusInfo` 后继续消费流至终态；410 触发 Snapshot Resync 并保留原始服务端错误体（本轮修复）。 | `PASS`（本轮修复错误透传） | `BLOCKED`（无 live 后端） | `DurableAPI.swift:703-713`、`DurableThreadSession.swift:591-602`、`DurableSessionRecoveryTests.swift:529-577` |
| 12 | `listCheckpoints` | `GET /platform/v1/runs/{run_id}/checkpoints` | `run_id` 经 `DurableIdentifier.encodePathSegment` 编码；200 解码 `CheckpointListResponse`（`checkpoints[].{checkpoint_id, through_seq_id(Int64), schema_version, created_at}`）。 | `PASS` | `BLOCKED`（无 live 后端） | `DurableAPI.swift:234-258, 716-721`、`DurableScenarioTests.swift:331-332` |
| 13 | `getInterrupt` | `GET /platform/v1/interrupts/{interrupt_id}` | `interrupt_id` 经 `DurableIdentifier.encodePathSegment` 编码；200 解码 `InterruptInfo`（`thread_id`, `run_id`, `interrupt_id`, `reason`, `response_schema`, `status`, `expires_at`），提供 `isExpired` 与 `supportedDecisions` 供原生确认页消费。 | `PASS` | `BLOCKED`（无 live 后端） | `DurableAPI.swift:204-232, 724-728`、`DurableAskViews.swift:316-508`、`DurableScenarioTests.swift:333-334` |

## 本轮审计发现的 iOS 侧偏差与修复记录

| 编号 | 类别 | 原偏差（MISMATCH） | 本轮修复与验证 |
| --- | --- | --- | --- |
| F-1 | `ThreadReducer` / Track B 失败语义 | `ThreadReducer.swift` 在 `RUN_ERROR`（及 `RUN_FINISHED`）终态时未清空 `openMessages`，若 Track B 在未收到 `TEXT_MESSAGE_END` 时发生 `narrative_provider_error` / `narrative_mismatch`，`openMessages` 会残留未关闭消息 ID，不符合矩阵“保留已显示前缀、清空 `openMessages`、Run 变为 `failed`、原 `domain_commit` 仍为 `confirmed`”的断言。 | 已在 `ThreadReducer.swift:741-756` 终态时将已存在的 `openMessages` 清空为 `[]`，并新增 `trackBNarrativeFailureClearsOpenMessagesAndPreservesConfirmedCommitAndPrefix` 与 `trackBReconnectAfterDisconnectPreservesConfirmedCommitPrefixAndAvoidsDuplicatePost` 测试验证。 |
| F-2 | `GET /platform/v1/tools` v2.1.1 兼容 | `ToolManifest`（`DurableAPI.swift`）未解码 v2.1.1 新增的 `product_code` 字段，且 `FrontendToolRegistry.intersect` 未按产品码隔离。 | 已在 `ToolManifest` 增加可选 `productCode`（`product_code`），在 `FrontendToolRegistry.intersect(serverCatalog:productCode:)` 与 `DurableThreadSession.refreshToolCatalog()` 中执行产品码过滤，并新增 `decodesV211ToolManifestWithProductCodeAndWriteIrreversible` 测试验证。 |
| F-3 | Durable SSE 可选字段容错 | `StreamDecoders.swift` 中 `DurableSSEDecoder` 将 `durable:` 元信息中显式为 `null` 的 `primary_domain_revision` / `domain_commit_id` 误判为类型错误并抛出 `protocolViolation`。 | 已在 `StreamDecoders.swift:239-256` 忽略 `.null` 可选字段，并新增 `durableSSEAcceptsExplicitNullOptionalMetadataFields` 测试验证。 |
| F-4 | `cancelRun` 410 错误透传 | `DurableThreadSession.cancelRun` 在收到 410 并完成 Snapshot Resync 后，用硬编码 `DurableHTTPFailure` 覆盖了服务端原始 410 错误体。 | 已在 `DurableThreadSession.swift:595-601` 透传服务端原始 `failure`。 |

## 离线契约 Fixtures 同步溯源与外部阻塞项（只记录、不修改后端）

1. **权威契约 Fixtures 字节级同步完成**：后端工作树 `aidrobe/.claude/worktrees/durable-agent-os-v2.1`（分支 `feat/durable-agent-os-v2.1`，基线 commit `14b4d1276af6c59bacad15f5ef9b7670e0728947`，2026-12-05 未提交契约）的 7 份权威文件已字节级拷贝至 `Packages/AidrobeKit/Tests/AidrobeKitTests/Fixtures/Durable/`，完整 SHA-256 校验记录于 [SOURCE.md](../../Packages/AidrobeKit/Tests/AidrobeKitTests/Fixtures/Durable/SOURCE.md)：
   - `durable-profile/frontend-tools.json`（SHA-256 `20f0369c…cefc0`）
   - `durable-profile/tool-manifest.schema.json`（SHA-256 `e85d843f…9194d`）
   - `durable-profile/delivery-profile.schema.json`（SHA-256 `131cc16a…a9a41`）
   - `durable-profile/envelope.proto`（SHA-256 `cc5ed93a…928cb`）
   - `fixtures/http/exchanges.json`（SHA-256 `a19ae699…8d0e3`）
   - `fixtures/scenarios/README.md`（SHA-256 `ce7c7313…d7589`）
   - `fixtures/scenarios/verified-stream-error.json`（SHA-256 `98d9591c…287d824cb`）
   - 此前记录的离线 fixture 滞后项已清零，`DurableScenarioTests` 现已直接断言上述权威文件（`verifiedStreamErrorScenario`、`decodesAllHttpExchangeFixtureResponsesAndErrors` 中的 `aidrobe.ask` v2.1.1 / `product_code=aidrobe` / `write_irreversible` + `ui.focus_garment_slot`、`decodesAuthoritativeFrontendToolsCatalogWithProductCode`、`authoritativeToolManifestSchemaDefinesProductCodeAndWriteIrreversible`）。
2. **`subscribeThread` 200 响应头严格度说明**：OpenAPI 3.1 将 `X-AGUI-Delivery-Profile` 与 `X-AGUI-Schema-Digest` 标为 200 必填响应头；iOS 目前强制校验 `X-Durable-Thread-Generation` 存在，并对 `X-AGUI-Delivery-Profile` 与 `X-AGUI-Schema-Digest` 在存在时严格校验（同时对每一帧继续强制校验 `envelope_version` 与 `schema_digest`），兼顾反向代理透传场景与帧级安全。
3. **Live 后端与真机阻塞项**：后端分支尚未执行数据库迁移 `0062-0068`、尚无后端 CI 证据、无真实 OpenAI/Qwen Provider 响应验收、生产试穿图像 Provider 缺失，且当前尚未进行真机前后台挂起/被杀重启/跨设备实测。

## App 账号生命周期核对（2026-12-05）

| 场景 | iOS 本地 / Simulator 证据 | 状态 | Live / 真机状态 |
|---|---|---|---|
| 手动退出 | AppModel 先等待所有注册 DurableAskController.invalidateForAccountChange，再清 Token 和本地目录；App-hosted 测试断言 stream termination 发生在本地清理之前 | `PASS` | `BLOCKED`（未接 live 后端） |
| Session expired / deactivated | API SessionEvent 进入异步 AppModel.handle -> signOut；关闭流后再清 Token / Durable 存储 | `PASS` | `BLOCKED`（未接 live 后端） |
| 清空账号数据 | PrivacyView 通过 AppModel.clearAccountData；AskView 观察 accountDataGeneration 并重建干净 AskModel / Controller | `PASS` | `BLOCKED`（未接 live 后端） |
| 迟到旧世代事件 | invalidated Controller 不再处理事件、发送 Run、重新订阅或写回旧 storage；测试确认记录仍为空且 save count 不增加 | `PASS` | `BLOCKED`（未接 live 后端） |
| 服务端 Run 取消语义 | 账号 teardown 只关闭本机 subscription / workflow observer，不调用 POST /runs/{id}/cancel | `PASS` | `BLOCKED`（需 live 服务端日志确认） |
| 新账号 / 清空后新 Controller | 新 Controller 使用更新后的 accountDataGeneration 与空 projection，从 after_seq=0 开始 | `PASS` | `BLOCKED`（未接 live 后端） |

本地证据：`App/Tests/DurableAskIntegrationTests.swift` 中 `testAccountClearDataInvalidatesControllerBeforeClearingStorageBlocksOldControllerAndRecreatesCleanScope` 与 `testSignOutAndExpiredSessionInvalidateActiveStreamBeforeTokenAndStorageClearWithoutCancel`；iPhone 17 Simulator 全量 152/152 通过（App-hosted 9/9）。这些结果证明 Mock Transport / Recording Storage 下的客户端顺序与隔离，不等于真实服务器或物理设备验收。

## Ask Run 与 Interrupt Resume 端到端语义（2026-12-05）

| 场景 | iOS 本地 / Simulator 证据 | 状态 | Live / 真机状态 |
|---|---|---|---|
| 已有 Thread 上发送 Ask | `sendQuestion` 只产生一次 POST Run；携带 Idempotency-Key 与 generation；复用已有唯一 Thread subscription | `PASS` | `BLOCKED`（未接 live 后端） |
| Track B 叙事中途失败 | confirmed Domain Commit 与已解析衣物保留；可见文字前缀保留；Run=`failed`；openMessages 清空；没有第二次业务 POST 或 `/cancel` | `PASS` | `BLOCKED`（未接 live Provider） |
| Activity 与文本状态分离 | `ACTIVITY_SNAPSHOT` 的阶段进度保留在 Run activities；Run 错误不会把 Activity 当作文本消息或重新触发业务动作 | `PASS` | `BLOCKED`（未接 live Provider） |
| Domain Commit 四态 | App-hosted 测试断言 pending_sync / confirmed / reconciling / failed 原生文案；pending_sync / reconciling 的写入抑制由 Kit 逻辑覆盖 | `PASS` | `BLOCKED`（未接 live 后端） |
| 双 Interrupt 完整 Resume | 原 Run 以 outcome.type=interrupt 终止；新 Run ID；resume 精确覆盖两个 interrupt ID 各一次；resolved / cancelled 状态正确；复用原 Thread stream | `PASS` | `BLOCKED`（未接 live 后端） |

本地证据：`testAskRunKeepsConfirmedGarmentAndVisiblePrefixAfterTrackBNarrativeErrorWithoutDuplicatePost`、`testNativeInterruptResumeCreatesNewRunAndCoversEveryPendingInterruptExactlyOnce`；iPhone 17 Simulator 全量 154/154 通过（App-hosted 11/11）。这证明 Mock HTTP / Stream Transport 下的客户端业务状态与请求语义，不代表真实 Provider 或服务器行为。

## 2026-12-07 · Canonical Ask answer stream follow-up

- CapabilitiesResponse.supportsCanonicalAnswerStream recognizes the optional aidrobe.canonical_answer_stream/1 capability.
- When the capability is present, DurableAskController does not race the canonical text stream with an immediate GET /v1/ask/conversations/{id}. For a live submitted turn, it hydrates only after that Run completes successfully; cancellation/failure preserves the delivered prefix and does not silently fetch the rest. A manual retry can still request the canonical answer. On reopened Threads without a local submission, it waits until all known Runs are terminal. Then it performs the existing authenticated conversation hydration once to populate AskModel, weather, styling, trip intent and history metadata.
- The existing ThreadReducer and AskView already render the normal TEXT_MESSAGE_CONTENT deltas. No alternate chat transcript or event type is introduced. The server's generic saved acknowledgement remains filtered from user-facing text; a real canonical answer is not filtered.
- If the capability is absent or cannot be read, the legacy immediate-fetch behavior remains unchanged.
- Added deterministic integration coverage to assert: exact streamed text is visible before the conversation API read; no conversation read occurs before RUN_FINISHED; one structured hydration follows the terminal event; AskModel receives the canonical response.
- Local evidence: AidrobeKit swift test passed 147 tests; xcodebuild app-hosted AidrobeAppTests passed 20/20, including testCanonicalAnswerStreamRendersBeforeStructuredHydration. The date-only AskWeatherContext decoding test also passed. Live backend still depends on the backend feature flag, backend CI and isolated provider validation.

### Weather date decoding correction · 2026-12-07

The generated AskWeatherContext.date is a String in OpenAPI format=date (YYYY-MM-DD), not a timestamp. The weather card now formats that calendar value directly as month/day instead of applying a Date formatter to it. The package test verifies that the generated weather model decodes the date string, and the app-level canonical-stream test covers weather hydration, native weather/narrative composition and removal of the duplicated weather summary prefix. Both test suites passed locally: AidrobeKit 147 tests; app-hosted 20 tests.

## 2026-12-07 14:35 · Canonical answer stream compatibility and failure gates

- Added explicit old-server fallback integration coverage. When capabilities omit aidrobe.canonical_answer_stream/1, the controller continues to hydrate the confirmed Ask conversation immediately, before RUN_FINISHED, preserving the pre-v2.1 server behavior.
- Added failure/retry coverage: RUN_ERROR keeps the confirmed garments and visible prefix, does not silently fetch the undisplayed answer suffix, displays the retry affordance, and performs one authenticated fetch only after explicit user retry.
- Canonical stream success coverage includes an interleaved foreign Run, exact text display before hydration, one post-success structured hydration, structured weather_contexts decoding, weather-card composition, and weather-summary de-duplication.
- Verification: AidrobeKit swift test 148/148; App-hosted Xcode tests 21/21 (DurableAskIntegrationTests 17/17; TodayReadinessTests 4/4) on iPhone 17 Simulator. Local API at 127.0.0.1:18081 currently omits the canonical capability; live new-path verification is therefore still blocked. No Qwen call was made.

## 2026-12-07 14:50 · Reader capability retained during writer rollback

The backend contract now treats aidrobe.canonical_answer_stream/1 as a reader capability, not a writer switch. When the new reader is deployed and Ask is available, the capability remains advertised even if DURABLE_CANONICAL_ANSWER_STREAM_ENABLED=false stops new reference writes. This prevents a new client from treating historical canonical Threads as legacy and fetching their full answer before the text event stream has been consumed.

The client regression test testCanonicalReaderCapabilityFallsBackAfterSuccessWhenWriterFlagIsOff verifies the corresponding compatibility behavior: a reader-capable server that emits only the legacy generic acknowledgement does not hydrate before RUN_FINISHED; after successful completion it performs exactly one authenticated fetch and displays the canonical saved answer.

Verification: the new focused test passed 1/1; full App-hosted suite passed 22/22 (DurableAskIntegrationTests 18/18; TodayReadinessTests 4/4) on iPhone 17 / iOS 27.2. Backend database tests remain assigned to GitHub CI and have not been run locally.
