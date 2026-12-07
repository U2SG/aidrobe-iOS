# iOS Durable Agent OS v2.1 接入验收记录

## 环境与基线

- **客户端仓库 / Worktree**：`aidrobe-ios-durable-agent`（分支 `feat/durable-agent-os-v2.1`，基线 `cd42fe0`）
- **后端契约对照**：见 [IOS_BACKEND_INTEGRATION_MATRIX.md](IOS_BACKEND_INTEGRATION_MATRIX.md)（13 个 API operation 逐项核对与源码证据）
- **固定 Schema Digest**：`4b5c93226838a0e72d88e6c5df20633c686c49fcb75d9be2815c6cbf9e48e71a`
- **协议 / 交付配置**：AG-UI `1.0`、`durable/1`、Envelope v1、`SwiftProtobuf` `1.29.0`（`types`/`patch`/`events`/`envelope.pb.swift` 已生成入仓）
- **工具链（本轮实测）**：Apple Swift `6.4.2`（`swiftlang-6.4.2.1.9 clang-2100.4.1.1`，Swift 6 strict concurrency）、Xcode `27.2`（Build `27B52`）、Deployment Target iOS `26.0`
- **API 环境**：离线 fixtures 与 Mock Transport（尚未接通 live 后端、无真实 LLM/试穿 Provider 响应、无真机验证）

## 本轮实测结果（仅记录本轮实际执行的命令）

### 1. `AidrobeKit` Swift Package 测试（`cd Packages/AidrobeKit && swift test`）

- **基线运行**：`134 tests in 23 suites passed`（`0.413s`）
- **本轮修复并补测后运行**：**`138 tests in 23 suites passed`**（`0.450s`，0 failures）
  - 测试运行平台：`arm64e-apple-macos14.0`（Swift Testing Library `2403`）

| 覆盖项 | 测试文件 | 结果（离线） |
| --- | --- | --- |
| 4 种传输向量（`standard.sse`、`standard.bin`、`durable.sse`、`durable.bin`，含 64 位游标 `9007199254740993` > 2⁵³） | `DurableWireVectorTests` | 通过 |
| 二进制分片（单 chunk 多帧、逐字节、截断 EOF 报错且不判终态、>16 MiB 帧拒绝） | `DurableWireVectorTests` | 通过 |
| 增量 UTF-8（`衣橱 🧥` 逐字节分片零乱码、心跳注释忽略、digest/归属不匹配拒绝） | `DurableWireVectorTests` | 通过 |
| 98 个官方 canonical Protobuf 字节语料（解码 + oneof 核对 + round-trip 重编码 + 规范 JSON 逐字段对齐） | `DurableWireVectorTests` | 98/98 通过 |
| `interleaved-runs.json`（顺序 + 乱序/重复双送达序列、游标 16 与全部 JSON Pointer 断言） | `DurableScenarioTests` | 通过 |
| `frontend-tool.json` + 2 个 RFC 6902 patch variants（`device-declined`、`device-error`） | `DurableScenarioTests` | 通过 |
| `interrupt-resume.json` | `DurableScenarioTests` | 通过 |
| `domain-commit-states.json`（含 D-29 `pending_sync` 与 D-30 `reconciling`/`failed` 状态及写入抑制） | `DurableScenarioTests` | 通过 |
| `domain-sync-run.json`（服务端发起跨库同步 Run，无本机 POST） | `DurableScenarioTests` | 通过 |
| `input-compatibility.json`（保留字段对齐 + 4 条坏类型拒绝 + 1.x minor / 2.0 major 版本规则） | `DurableScenarioTests` | 通过 |
| `http/exchanges.json`（全部 13 个 OpenAPI 3.1 operation + 409/410/412/503 分类 + opaque ID `~` base64url + ETag） | `DurableScenarioTests` | 通过 |
| RFC 6902 安全红线（`__proto__`/`constructor`/`prototype`、越界索引、未知根路径、写盘失败原子回滚） | `DurableScenarioTests` | 通过 |
| **本轮新增**：v2.1.1 `ToolManifest`（`product_code` + `write_irreversible`）解码与按产品码过滤交集 | `DurableScenarioTests` | 通过 |
| **本轮新增**：Durable SSE 显式 `null` 的 `primary_domain_revision` / `domain_commit_id` 容错 | `DurableScenarioTests` | 通过 |
| **本轮新增**：Track B `RUN_ERROR(narrative_provider_error)` 清空 `openMessages` 且保留 `confirmed` 提交与已显示前缀 | `DurableScenarioTests` | 通过 |
| D-26（已有 Thread 恢复 cursor=8，单订阅 + 2 次 POST）、D-27（新 Thread 并发 POST+GET 补齐） | `DurableSessionRecoveryTests` | 通过 |
| 410 Snapshot Resync + `thread_generation` 变更（清旧待发/设备回执、从 `through_seq_id` 续订） | `DurableSessionRecoveryTests` | 通过 |
| 旧版存储迁移（非零 cursor 缺 `thread_generation` 强制先安装快照） | `DurableSessionRecoveryTests` | 通过 |
| 重复 EOF 截断触发只读 `POST /replay` 诊断 503 `ledger_unavailable`（保留旧投影与游标，不重发业务 POST） | `DurableSessionRecoveryTests` | 通过 |
| 412 `precondition_mismatch`（带 `If-Match` 冲突时拉取最新快照交由用户决策） | `DurableSessionRecoveryTests` | 通过 |
| 401 流鉴权复用 `APIClient` 单飞刷新 + Durable Protobuf 实时订阅 | `DurableSessionRecoveryTests` | 通过 |
| Frontend Tool（`GET /tools` 交集、`RUN_FINISHED` 后单次执行、去重、回执 Run 提交与清理） | `DurableSessionRecoveryTests` | 通过 |
| Interrupt 过期/整组覆盖校验、资源观察（`observe.import`）、后台挂起不取消与账号存储隔离 | `DurableSessionRecoveryTests` | 通过 |
| Standard `/agui/v1/agent` Protobuf 流解码与 `TEXT_MESSAGE_CHUNK` 展开 | `DurableSessionRecoveryTests` | 通过 |
| **本轮新增**：Track B 断线重连（从 `after_seq=4` 追赶 `RUN_ERROR`，保留 confirmed 卡片与前缀、清空 `openMessages`、零重复写 POST） | `DurableSessionRecoveryTests` | 通过 |

### 2. 本轮审计发现并已修复的 iOS 侧偏差

1. **`ThreadReducer.swift`（Track B `openMessages` 残留）**：`RUN_ERROR` 与 `RUN_FINISHED` 终态未清空已存在的 `openMessages`；现已清空为 `[]`，确保 Track B 中途报错时与后端矩阵断言一致。
2. **`DurableAPI.swift` & `DurableThreadSession.swift`（`GET /platform/v1/tools` v2.1.1 `product_code`）**：`ToolManifest` 补齐可选 `productCode`（`product_code`），`FrontendToolRegistry.intersect(serverCatalog:productCode:)` 按 `scope.productCode` 隔离产品工具。
3. **`StreamDecoders.swift`（Durable SSE 显式 `null` 元信息）**：`DurableSSEDecoder` 对 `primary_domain_revision: null` / `domain_commit_id: null` 原先误报 `protocolViolation`，现已按缺省 `nil` 处理。
4. **`DurableThreadSession.swift`（`cancelRun` 410 错误透传）**：410 触发 Snapshot Resync 后透传服务端原始 `DurableHTTPFailure`，不再以硬编码文本覆盖。

## 权威契约 Fixtures 同步与最新全量实测（2026-12-05）

### 1. 字节级契约同步溯源（`Fixtures/Durable/SOURCE.md`）

- 后端工作树 `aidrobe/.claude/worktrees/durable-agent-os-v2.1`（分支 `feat/durable-agent-os-v2.1`，基线 commit `14b4d1276af6c59bacad15f5ef9b7670e0728947`，2026-12-05）的 7 份权威契约文件已字节级同步至 `Packages/AidrobeKit/Tests/AidrobeKitTests/Fixtures/Durable/`，`shasum -a 256` 逐项核验与 [SOURCE.md](../../Packages/AidrobeKit/Tests/AidrobeKitTests/Fixtures/Durable/SOURCE.md) 一致：
  - `durable-profile/frontend-tools.json`（`20f0369c83002efd4c470ce248ee806b9fa114b54b6d1d94eae76d3dc51cefc0`）
  - `durable-profile/tool-manifest.schema.json`（`e85d843f85f703b98a1d3468e509a95fd304ed6b1107c8391dc40ba9c2f9194d`）
  - `durable-profile/delivery-profile.schema.json`（`131cc16a33f4cf0b32e3992bbe56df5cce1914071d170125df42197e73ba9a41`）
  - `durable-profile/envelope.proto`（`cc5ed93a1441a2e40f151d424fb118f96fc9e5f1438e085c62c33edb60d928cb`）
  - `fixtures/http/exchanges.json`（`a19ae69917dc88f9c9dd1735c888746e8f45efde6eeb144e49fc9e366458d0e3`）
  - `fixtures/scenarios/README.md`（`ce7c7313964ae84f61daff1cfa7e647d4013b0aea9d6601ce47ea2bb04dd7589`）
  - `fixtures/scenarios/verified-stream-error.json`（`98d9591c3506eaeafbe1f2ec0fa6b3b2e093df18cbf7f36bf4a14d0287d824cb`）

### 2. `AidrobeKit` Swift Package 测试

- **实测命令**：`cd Packages/AidrobeKit && swift test`
- **结果**：**143 tests in 23 suites passed**（0 failures，`0.494s`）。
- **本轮新增 / 强化的权威 Fixture 测试（`DurableScenarioTests`）**：
  - `verifiedStreamErrorScenario`：直接消费权威 `fixtures/scenarios/verified-stream-error.json` 经 `runScenario` 跑完 11 帧与全部 6 条 `expect_at_seq` 断言（seq 5 `confirmed`、seq 7 `"已保存"`、seq 8 `openMessages=[]`、seq 11 Run `failed` 且保留 `confirmed` 与 `"已保存"`）。
  - `decodesAllHttpExchangeFixtureResponsesAndErrors`：断言权威 `exchanges.json` 中 `listTools` 响应正确解码 `aidrobe.ask` `v2.1.1`（`product_code="aidrobe"`、`side_effect_class="write_irreversible"`、`execution_target="server"`）及 `ui.focus_garment_slot`（`product_code="aidrobe"`、`execution_target="frontend"`、`side_effect_class="device_local"`）。
  - `decodesAuthoritativeFrontendToolsCatalogWithProductCode`：直接将权威 `durable-profile/frontend-tools.json` 解码为 `[ToolManifest]` 并校验 `product_code="aidrobe"`、`timeout_ms=8000` 等字段。
  - `authoritativeToolManifestSchemaDefinesProductCodeAndWriteIrreversible`：校验权威 `durable-profile/tool-manifest.schema.json` 定义了 `product_code`（`type: "string"`, `minLength: 1`）且 `side_effect_class.enum` 包含 `write_irreversible` 与 `device_local`。
  - 既有内联测试 `decodesV211ToolManifestWithProductCodeAndWriteIrreversible`（跨产品过滤隔离）与 `trackBNarrativeFailureClearsOpenMessagesAndPreservesConfirmedCommitAndPrefix`（无 `TEXT_MESSAGE_END` 的中途 `RUN_ERROR`）予以保留，形成互补覆盖。
- **既有恢复与生命周期测试（`DurableSessionRecoveryTests`）**：
  - `processRecreationRestoresProjectionGenerationAndResumesFromLastAppliedSeq`：使用两个独立 `DurableThreadFileStore` 实例和同一临时持久化目录模拟进程重建；恢复 `thread_generation`、完整投影和 `appliedSeq=4`，新订阅从 `after_seq=4` 开始，并继续应用 seq 5–7；无重复业务 POST。
  - `backgroundThenForegroundResumesSingleSubscriptionWithoutCancelOrDuplicates`：后台保存 cursor=2 且不发送 `/cancel`；前台只建立一条新订阅并从 `after_seq=2` 恢复；重复及并发 `enterForeground()` / `open()` 不产生重复连接。

### 3. iPhone 17 Simulator App 集成与全量测试

- **实测命令**：`xcodebuild test -project Aidrobe.xcodeproj -scheme Aidrobe -destination 'platform=iOS Simulator,id=DE16E965-2525-44F5-B4B8-C1173A727F2C' -derivedDataPath .build/dd -resultBundlePath .build/ios-durable-v2.1-fixtures-sync-20261205-134307.xcresult -disableAutomaticPackageResolution -skipPackagePluginValidation -parallel-testing-enabled NO`
- **结果**：**150 tests passed / 0 failed / 0 skipped**（`** TEST SUCCEEDED **`）：
  - **`AidrobeAppTests`（App-hosted）：7/7 通过**（`0.223s`）
    - `DurableAskIntegrationTests`（3/3 通过）：
      - `testControllerBackgroundForegroundResumesFromPersistedCursorWithoutCancelOrDuplicates`（0.109s）：验证 `DurableAskController` 附着已有 Thread（seq 0 → 2）、`enterBackground()` 立即切至 `.backgrounded` 且 `isViewVisible == false`、持久化 `appliedSeq = 2`、零 `POST /cancel`；`enterForeground()` 仅建立第 2 条订阅并携带 `after_seq=2` 与同世代 `X-Durable-Thread-Generation`；重复及并发调用 `enterForeground()` 后总订阅数仍恒为 2 且 `isViewVisible == true`。
      - `testGarmentResolutionDomainCommitFocusToolAndCrossDeviceInterruptDismissal`（0.093s）
      - `testSchemaDigestMismatchTriggersUpgradeRequired`（0.001s）
    - `TodayReadinessTests`（4/4 通过，0.019s）
  - **`AidrobeKitTests`：143 tests in 23 suites passed**（`0.889s`）
- **由 App-hosted 集成测试暴露并修复的缺陷**：
  - `DurableAskController.enterBackground()`（`App/Sources/Features/Ask/DurableAskController.swift:195-201`）原先在 `await session?.enterBackground()` 返回后依赖异步 `updatesTask` 延迟回写 `snapshot`，导致切后台返回瞬间 `controller.connectionState` 仍短暂滞留 `.live`。现改为在 `await session.enterBackground()` 后立即同步 `applySnapshot(await session.currentSnapshot())`，确保退后台返回时 UI 状态与持久化游标即时一致。
- **设备 / 工具链**：iPhone 17 Simulator（`DE16E965-2525-44F5-B4B8-C1173A727F2C`），iOS 27.2（Build 24B8117），Xcode 27.2（Build 27B52），Apple Swift 6.4.2。
- **结果包**：`.build/ios-durable-v2.1-fixtures-sync-20261205-134307.xcresult`。

### 4. 仓库契约与文案红线检查

- `./scripts/check-contracts.sh`：通过（exit 0）。
- `python3 scripts/normalize-openapi.py --check`：通过（exit 0）。
- 文案红线（`显瘦|遮肉|减龄|数字分身|AI 虚拟试衣`）：0 违规。

## 未执行项与阻塞项（明确区分证据层级）

- **真机验收（`BLOCKED`）**：`docs/integration/IOS_DEVICE_ACCEPTANCE.md` 已补齐 7 个可复现的物理 iPhone 场景，但目前全部标记为 `NOT YET EXECUTED`。进程重建测试是使用独立文件存储实例模拟，不等同于真实 iOS 系统杀进程验收。
- **Live 后端联调（`BLOCKED`）**：后端迁移 `0062-0068` 未执行、无后端 CI 证据、无真实 OpenAI/Qwen Provider 响应验收、生产试穿 Provider 缺失；因此尚无 live `GET /capabilities`、first-activity / 冷建连 / Track B 首字耗时及 D-22/23/25/28 后端故障注入证据。
- **GitHub CI（`BLOCKED`）**：本机 Xcode 27.2 全量模拟器测试已通过，但 GitHub `macos-26`（Xcode 26.6）门禁尚未运行。

## 账号失效与清理生命周期验收（2026-12-05）

### 实现与顺序保证

- `AppModel` 注册活跃的 `DurableAskController`，使用弱引用登记，避免持有 Ask 页面生命周期。
- 手动退出、账号注销、Token 过期 / deactivated 与清空数据统一先调用 `invalidateForAccountChange()`，等待 `DurableThreadSession.invalidate()` 结束订阅并排空持久化，再清 Token 或删除 `AidrobeDurableThreads`。
- `invalidateForAccountChange()` 是本地 session teardown，不发送 `POST /platform/v1/runs/{run_id}/cancel`；服务端 Run 不因用户退出或清理本机数据而被误取消。
- AskView 观察 `accountDataGeneration`。清空数据成功后，旧 AskModel / DurableAskController 被丢弃，页面按新 generation 重建；旧世代回调、迟到事件和重连不能重新创建旧账号存储。
- PrivacyView 的清空数据路径改由 `AppModel.clearAccountData()` 统一执行；手动退出和 Session expired/deactivated 统一走异步 `AppModel.signOut()`。

### 新增 App-hosted 验收

- `testAccountClearDataInvalidatesControllerBeforeClearingStorageBlocksOldControllerAndRecreatesCleanScope`：验证 stream termination 先于本地清理；零 `/cancel`；旧 generation 的迟到事件不能重建记录；旧 Controller 无法发送 / 重新订阅；新 Controller 从空投影与 `after_seq=0` 开始。
- `testSignOutAndExpiredSessionInvalidateActiveStreamBeforeTokenAndStorageClearWithoutCancel`：验证 stream 在 Token 清除前结束；本地清理发生时 Token 已清除；手动 sign-out 与 Session expired 都使 Controller 失效；零 `/cancel`。
- 两项测试同时覆盖重复 / 并发 invalidation 的幂等性。

### 本轮实测

- `cd Packages/AidrobeKit && swift test`：**143 tests in 23 suites passed**，0 failures。
- 完整 iPhone 17 Simulator 命令：

  `xcodebuild test -project Aidrobe.xcodeproj -scheme Aidrobe -destination 'platform=iOS Simulator,id=DE16E965-2525-44F5-B4B8-C1173A727F2C' -derivedDataPath .build/dd -resultBundlePath .build/ios-durable-v2.1-account-teardown-fixed.xcresult -disableAutomaticPackageResolution -skipPackagePluginValidation -parallel-testing-enabled NO`

- 结果：**152 tests passed / 0 failed / 0 skipped**；App-hosted **9/9**，其中 `DurableAskIntegrationTests` 5 项、`TodayReadinessTests` 4 项；`AidrobeKitTests` 143 项。
- 本轮新增 App-hosted 测试设备：iPhone 17 Simulator，iOS 27.2（Build 24B8117）；Xcode 27.2（Build 27B52）；Swift 6.4.2。
- xcresult：`.build/ios-durable-v2.1-account-teardown-fixed.xcresult`。
- `./scripts/check-contracts.sh`：通过；`python3 scripts/normalize-openapi.py --check`：通过；`git diff --check`：通过。

### 证据边界

- 本轮证明的是 Mock Transport + InMemory / Recording Storage 下的 AppModel / Controller teardown 顺序与隔离；不等于物理 iPhone 的系统级杀进程或账号切换实测。
- Live 后端、数据库迁移 `0062-0068`、真实 Provider、生产试穿 Provider、GitHub CI 与物理 iPhone 验收仍为 `BLOCKED` / `NOT YET EXECUTED`。

## Ask 业务闭环与 Interrupt Resume 验收（2026-12-05）

### 新增 App-hosted 场景

- `testAskRunKeepsConfirmedGarmentAndVisiblePrefixAfterTrackBNarrativeErrorWithoutDuplicatePost`：在已有 Thread 上先建立唯一 Thread 订阅，再调用一次 `sendQuestion`；断言 POST Run 携带 `Idempotency-Key` 与 `X-Durable-Thread-Generation`，且没有第二条订阅。随后注入 `RUN_STARTED`、`ACTIVITY_SNAPSHOT`、已确认的 `STATE_SNAPSHOT`、`TEXT_MESSAGE_START`、`TEXT_MESSAGE_CONTENT` 和发生在 `TEXT_MESSAGE_END` 前的 `RUN_ERROR(narrative_provider_error)`。验证 Run=`failed`、Domain Commit 仍为 `confirmed`、已验证衣物仍可解析、可见文字前缀保留、`openMessages=[]`、Activity 阶段独立保留，且只有一次业务 POST、没有 `/cancel`。
- `testNativeInterruptResumeCreatesNewRunAndCoversEveryPendingInterruptExactlyOnce`：一个原 Run 带两个 pending interrupt 并以 `RUN_FINISHED(outcome.type=interrupt)` 结束；原生提交两个决策后，验证 Resume 以新的 `runId` 发送新 Run、`resume` 数组恰好覆盖两个 interrupt ID 各一次、状态分别为 `resolved` / `cancelled`、复用现有 Thread 订阅，不在原 Run 上原地续跑，也不发送 `/cancel`。
- 同一 Ask 业务测试同时校验 Domain Commit 四态原生文案：`pending_sync`、`confirmed`、`reconciling`、`failed`。

### 本轮实测

- `cd Packages/AidrobeKit && swift test`：**143 tests in 23 suites passed**（0 failures）。
- 完整 iPhone 17 Simulator 命令：

  `xcodebuild test -project Aidrobe.xcodeproj -scheme Aidrobe -destination 'platform=iOS Simulator,id=DE16E965-2525-44F5-B4B8-C1173A727F2C' -derivedDataPath .build/dd -resultBundlePath .build/ios-durable-v2.1-interrupt-resume.xcresult -disableAutomaticPackageResolution -skipPackagePluginValidation -parallel-testing-enabled NO`

- 结果：**154 tests passed / 0 failed / 0 skipped**；App-hosted **11/11**，其中 `DurableAskIntegrationTests` 7 项、`TodayReadinessTests` 4 项；`AidrobeKitTests` 143 项。
- 设备 / 工具链：iPhone 17 Simulator、iOS 27.2（Build 24B8117）、Xcode 27.2（Build 27B52）、Swift 6.4.2。
- xcresult：`.build/ios-durable-v2.1-interrupt-resume.xcresult`。
- `./scripts/check-contracts.sh`、`python3 scripts/normalize-openapi.py --check`、`git diff --check`：全部通过。

### 证据边界

- Ask Run、Track B 失败保留已确认结果、Interrupt Resume 的本轮结果来自 App-hosted Mock HTTP / Stream Transport 与 iPhone 17 Simulator；不是 live Provider 回包或真实后端执行。
- 物理 iPhone、多设备真实并发、后台系统挂起/杀进程、Live 后端与 GitHub CI 仍未验收。
## 2026-12-05 · 有真实衣橱数据的 iPhone 17 交互与视觉验收

**整体未达到 Durable Agent OS v2.1 模拟器验收标准。** 深圳当日第 2、3 套推荐的保暖程度与回包中的气温、体感不相称。现有真实服务支撑四个 Tab 和普通 Ask；它未提供 Durable API。本节的页面结论来自安装后的 App、原生触控、截图和同一服务的响应。

- 验收设备为 iPhone 17，UDID `DE16E965-2525-44F5-B4B8-C1173A727F2C`，iOS 27.2（24B8117），Xcode 27.2（27B52）。代码来自本 worktree 的 `feat/durable-agent-os-v2.1`，含验收开始时已有的未提交改动。
- 测试环境为已运行的 `aidrobe-e1-restart`，API 为 `http://localhost:18080`。从另一台现有安装核对开发账号与服务地址，再在指定 iPhone 17 安装相同配置。验收前读取到 29 件衣物，最近 5 条历史均有对话 ID 和答复。初次误用的临时 fixture 已停止，其截图与测试结果排除在本节之外。[服务探针](simulator-real-20261205/service-check.json)
- `GET /platform/v1/products/aidrobe/capabilities` 返回 HTTP 404，服务的 OpenAPI 含 `/v1/ask`，Durable 路由数为 0。真实历史与界面中的「版本」属于普通 Ask 设计记录。下表将需要 Durable 事件、写入回执或服务端 Run 的场景逐项计为 BLOCKED。

### 实际交互、状态与截图

| 场景 | 结果 | 观察与证据 |
| --- | --- | --- |
| A · 安装、冷启动、开发账号进入、引导 | PASS | 安装后从启动屏进入欢迎页，点击测试账号，经过三步引导，首套从真实衣橱取图，再进入 Today。[欢迎页](simulator-real-20261205/01-welcome.png) · [引导首套](simulator-real-20261205/02-onboarding-outfit.png) |
| A · Today 显示与滚动 | PASS | 气温、体感、城市、三套轮播、单品图与底部操作可见。纵向滚动可到搭配理由，底部按钮保持可用。[今日](simulator-real-20261205/A01-today.png) · [滚动](simulator-real-20261205/A02-today-scroll.png) |
| A · Today 推荐适配当天气温 | **FAIL** | 深圳多云 26°C、体感 28°C、湿度 79%、降雨概率 70%。第 2 套为长袖针织、羊毛西装外套和羊毛西裤，第 3 套同样的外套、西裤叠灰色针织毛衣。第 1 套是背心、运动短裤和帆布鞋。第 2、3 套的理由没有说明保暖需求。[第 2 套](simulator-real-20261205/A01-variant-2.png) · [第 3 套](simulator-real-20261205/A01-variant-3.png) |
| A · Wardrobe、详情、返回 | PASS | 两列照片、分类计数与 29 件衣物可见。点米白色纽扣针织上衣打开同名单品与大图，再返回衣橱。[衣橱](simulator-real-20261205/A03-wardrobe.png) · [详情](simulator-real-20261205/A04-garment-detail.png) |
| A · Ask、Profile、切 Tab、确认弹窗 | PASS | 四个 Tab 可切换。Profile 显示 29 件衣服、2 次穿着记录；进入隐私页，打开清空确认框后点背景取消。主账号只预览了清空操作。[Ask](simulator-real-20261205/A05-ask.png) · [Profile](simulator-real-20261205/A09-profile.png) · [原生确认框](simulator-real-20261205/A10-clear-preview.png) |
| A/B · 软件键盘、输入框、安全区与收起 | PASS | 浅色输入中文，另在深色 Ask 实际展开完整系统键盘。两行文字、附件和发送按钮完整位于候选栏上方，打开历史 Sheet 后键盘收起。浅色截图为硬件键盘输入状态。[中文输入](simulator-real-20261205/A06-keyboard.png) · [软件键盘展开](simulator-real-20261205/G03-software-keyboard.png) · [收起](simulator-real-20261205/G04-keyboard-dismissed.png) |
| B · 空状态、输入、发送、处理中反馈 | PASS | 空页显示可选问题、输入框和禁用的发送按钮；输入中文后发送，出现本人问题和「正在翻你的衣橱…」。[空状态](simulator-real-20261205/B01-new-conversation.png) · [首次发送](simulator-real-20261205/B02-first-sent.png) |
| B · 普通 Ask 连续问答、长内容与滚动定位 | PASS | 新对话连续发送散步穿搭和傍晚加外套两个问题，第二条进入可见区域，能滚动回看。真实服务记录了新条件并说明尚未生成新搭配。第二条答复给出更轻便的防风外套建议，5 个 item_refs 全部在同一衣橱中解析成功，截图能辨认短款黑色夹克、卡其灰连帽夹克等单品。历史长会话重开后定位至最近一问，可跳回第 11 版搭配。[衣物卡片](simulator-real-20261205/B05-conversation-scroll.png) · [5/5 衣物核对](simulator-real-20261205/service-check.json) · [第一条反馈](simulator-real-20261205/B02-first-observed.png) · [追问](simulator-real-20261205/B04-followup-observed.png) · [历史长会话](simulator-real-20261205/A08-history-reopened.png) |
| B · 普通 Ask 历史恢复、已保存衣物卡片与图片 | PASS | 点「之前问过」选中苏州历史记录，恢复历史答复和关联搭配。点击「当前这一套」可看到 4 件真实单品。该记录明确标注 11 月 19 日、苏州、11°C。[历史 Sheet](simulator-real-20261205/A07-history.png) · [已保存搭配](simulator-real-20261205/A08b-recommended-outfit.png) |
| B · Durable Thread、推荐 item_ids、Activity、Subagent、Run 处理中/失败/完成、断点续读 | BLOCKED | 当前服务没有相应端点或事件。普通 Ask 的加载与答复无法证明 Durable 投影、卡片解析或 Run 状态。 |
| C · pending_sync | BLOCKED | 无真实 pending_sync 提交，无法观察状态条或带有效输入时的重复写入抑制。 |
| C · confirmed | BLOCKED | 无真实 confirmed 提交，无法验证成功文案、颜色和恢复可写。 |
| C · reconciling | BLOCKED | 无真实 reconciling 事件，无法验证核对中样式及禁用状态。 |
| C · failed | BLOCKED | 无失败提交回执，无法验证失败详情、按钮恢复与是否重复 POST。 |
| D · Interrupt Sheet、选项、确认与取消 | BLOCKED | 没有返回待决 Interrupt 的 Run，无法打开真实决策 Sheet。隐私确认框只验证了普通原生弹窗。 |
| D · 多 Interrupt 完整覆盖、Resume 后新 Run | BLOCKED | 缺少真实中断组、Resume 端点与后续 Run，无法核对覆盖、请求幂等键及新 Run 状态。 |
| D · 另一设备 resolved 后 Sheet 自动收起 | BLOCKED | 当前服务没有跨设备 resolved 事件源。 |
| E · Ask 保持挂载时清空数据、重入 Ask | PASS | 同一服务创建独立开发账号，在 App 发送问题，核对该账号的服务端历史已落盘。由 Ask 切到 Profile 执行清空，看到「已清空」，再切回 Ask 时旧消息消失，服务端历史回到 0 条。主账号复查仍有 29 件衣物。[清空前](simulator-real-20261205/E01-before-clear-observed.png) · [确认](simulator-real-20261205/E02-clear-confirmation.png) · [清空结果](simulator-real-20261205/E03-clear-result.png) · [重入 Ask](simulator-real-20261205/E04-ask-after-clear.png) |
| E · 退出与重新以测试账号进入 | PASS | 点退出后回到无 Tab 的欢迎页，再走引导进入 Ask，输入框和历史展示恢复为空。[退出后](simulator-real-20261205/E05-signed-out.png) · [重新进入](simulator-real-20261205/E06-after-reentry.png) |
| E · 清理真实 Durable 游标、已有 Durable 衣物卡与工具回执 | BLOCKED | 无可生成这些数据的 Durable 服务。独立账号清理前已有真实问答、衣橱为空；未在空衣橱上宣称完成“既有卡片删除”验收。 |
| F · Home、回前台与普通 Ask 页面恢复 | PASS | 实际按 Home 再 activate。回前台后的问题、答复、衣物卡片与滚动位置保持一致；另采集了约 14 秒的画面，抽样中从系统桌面直接回到原对话，未观察到内容回退或白屏。[离开前](simulator-real-20261205/F01-before-background.png) · [回来后](simulator-real-20261205/F02-after-foreground.png) |
| F · Durable 前后台连接数、服务端 Run 继续运行、零自动 cancel | BLOCKED | 实际服务未建立 Durable 订阅或 Run，无法据此证明活跃连接数和服务端执行状态。 |

### 两个可复现的问题

1. **今日推荐温度适配未通过。** 三套都是 12 月 5 日第 1 版。相同请求关联标识的服务日志显示，17:29:31 首套引导生成方案，记录的评分层为 static；17:29:43 首次观测到本轮实时天气查询成功，Today 继续返回同一版。第一套的背心和短裤还带有“不太适合 winter”的季节警告。可以确认过暖组合来自服务回包，且天气和推荐的取数时间不同。现有日志没有选衣器的完整输入，无法确认生成时是否读取过缓存天气。保留原始推荐供后端复现。[三套单品、评分、理由、季节提示与事件时间线](simulator-real-20261205/today-weather-check.json)
2. **Ask 的未发送草稿会进入另一条历史对话，已修复。** 在空对话输入「看看今天的穿搭」，打开历史并选择苏州记录。修复前输入框仍带有那句话，发送键可用；修复后异会话切换清空文本、待发送照片和选择器状态，发送键恢复禁用。只查看并关闭历史时保留草稿。新增的 UI 回归从实际输入框核对同一路径。[修复前](simulator-real-20261205/before-history-draft.png) · [修复后](simulator-real-20261205/A08-history-reopened.png)

### Xcode 结果与复核入口

| 本轮运行 | 结果 | 本地 Xcode 结果包 |
| --- | --- | --- |
| Walkthrough · 真实主账号 · 导航和历史、连续问答、Home 恢复 | **3/3 PASS**，0 跳过 | [real-final.xcresult](../../.build/simulator-acceptance/real-final.xcresult) |
| Walkthrough · 同一真实服务上的独立账号 · 清空、退出、重新进入 | **1/1 PASS**，0 跳过 | [disposable-verified.xcresult](../../.build/simulator-acceptance/disposable-verified.xcresult) |
| Aidrobe · 修复后的全量回归 | **154/154 PASS**，0 跳过。App-hosted 11/11，AidrobeKit 143/143 | [full-regression.xcresult](../../.build/simulator-acceptance/full-regression.xcresult) |

两处测试执行偏差也已复核。首轮导航测试在 iOS 27 原生确认弹窗中寻找「取消」按钮而失败，实际点弹窗外即可关闭。独立账号初次执行在 XCTest 安装新构建前检查到了主账号的旧安装，于清空前停止。后续运行先启动指定构建、核对开发账号身份，并在真实服务历史里确认刚刚创建的问题，随后才执行清空。

原尺寸截图为 1206 × 2622。最后已将指定 iPhone 17 恢复到原真实测试服务、29 件衣物的开发账号并启动 App。主账号在两轮实际发送操作中各新增了一段两问的普通 Ask 历史，清空操作仅作用于独立账号。本轮未更改后端、RN/Web、数据库结构或部署状态，未提交或推送。[全部截图和脱敏探针](simulator-real-20261205/)

### 缺陷跟踪 · 暖热天气仍推荐厚叠穿

**状态：OPEN，可复现。** 影响首次穿搭引导生成后，同日打开 Today 的用户。2026-12-05 深圳真实测试账号有 29 件衣物，26°C、体感 28°C，无用户指定的保暖场景。打开 Today，依次点「换一套」查看第 2、3 套，即可看到长袖针织或毛衣叠羊毛西装外套、下配羊毛西裤。[第 2 套](simulator-real-20261205/A01-variant-2.png) · [第 3 套](simulator-real-20261205/A01-variant-3.png)

修复需覆盖首次引导生成和 Today 复用同日结果两个入口。复验时用同一衣橱和天气检查三套接口回包与模拟器实际展示：有轻薄衣物可选时，两套默认方案不再出现上述过暖组合；背心、短裤的季节提示应与当天体感一致。同时以低温场景验证合适的保暖叠穿仍可入选。记录生成时实际使用的天气或回退依据，以区分选衣规则缺失和旧推荐复用。[原始证据与时间线](simulator-real-20261205/today-weather-check.json)

### 2026-12-05 · 天气推荐缺陷修复与复验

**本地修复通过真实衣橱与 iPhone 17 模拟器复验，尚未部署。** 上一节的 FAIL 和 OPEN 保留为修复前记录。Durable API 在原测试服务上仍为 BLOCKED，整体 v2.1 验收结论仍未通过。

首套引导在创建推荐时没有传入天气服务。Today 可以独立补取天气显示在页首，却继续复用先前选出的同日组合。选衣和季节告警还会使用日历上的冬季，暖天的款式多样性也可能把厚衣重新排进候选。以上问题发生在后端，iOS 展示的是服务返回的衣物。

本地修复让首套和 Today 使用实际参与选衣的天气。当天优先用日预报，预报不可用时使用实况；明天只用目标日期预报。普通暖天先从适合当下体感的衣物中组合，优先变换下装，跳过多余的外层。材质、袖型和季节标签共同参与判断，冷天和明确的可脱外层场景仍可叠穿。旧的自动推荐可升级一次，修复保留已有收藏、穿着、反馈和显式选择。

| 复验场景 | 结果 | 实际观察 |
| --- | --- | --- |
| 深圳当日暖湿天气，先开 Today 或先开首套引导 | PASS | 使用原测试账号 29 件衣物及观测到的 26°C、体感 28°C、湿度 79%、降雨概率 70%。两个入口均将旧第 1 版修成第 2 版。反复打开时推荐和衣物 ID 稳定。 |
| iPhone 17 · iOS 27.2 · 三套逐一截图 | PASS | 第 1 套为运动背心和运动短裤，第 2 套为白色背心和阔腿牛仔裤，第 3 套为运动背心和阔腿牛仔裤。三套均配米白色帆布鞋。原来的长袖针织／毛衣、羊毛西装和西裤叠穿消失。页面理由对应体感 28°C，降雨提示建议带伞。[第 1 套](simulator-real-20261205/weather-fixed-1.png) · [第 2 套](simulator-real-20261205/weather-fixed-2.png) · [第 3 套](simulator-real-20261205/weather-fixed-3.png) |
| 全新日期首次创建 | PASS | 隔离进程时间切到无历史推荐的 12 月 6 日，用同一衣橱回放暖天实况。首套创建第 1 版，Today 读取同一版。 |
| 真实 QWeather 日预报 | PASS | 天气服务返回 HTTP 200，深圳小雨，28°C，降雨概率 80%。三套组合与当日暖天回放一致。四组暖天场景共检查 12 次搭配展示，错季告警 0 次，外套 0 件。 |
| 同衣橱低温对照 | PASS | 仅将气温改为 5°C、体感改为 3°C，三套均保留外套，其中两套为针织上衣或毛衣搭羊毛西装和西裤。衣橱缺少标记为适合冬季的鞋，三套均保留鞋子的季节提示。 |

上述五组 API 验证均走真实推荐路由，用隔离缓存和最后回滚的数据库事务。原测试账号仍保留第 1 版。模拟器连接本地验证端口完成截图后已恢复原安装及 `localhost:18080`。未提交、推送或部署。此次只修改后端推荐代码，Xcode 最近一次结果仍是上节的 4/4 UI 验收和 154/154 回归。后端新增回归用例，Python 语法及差异格式检查通过，本次改动没有 GitHub CI 结果。[修复前证据](simulator-real-20261205/today-weather-check.json) · [五组复验及事务回滚记录](simulator-real-20261205/today-weather-recheck.json)

## 2026-12-06 · 真实 Durable 衣物聚焦与工具回执复验

**PASS（隔离本地后端，真实 Qwen，iPhone 17 Simulator）。** 合成衣物经实际导入接口创建，确认原生卡片、focus 高亮、自动清除、独立回执 Run 与游标 19 恢复；无重复 Run 提交。全量 160/160、真实 focus UI 1/1 通过。完整证据、边界与剩余 UX 问题见 [实时后端验收](IOS_LIVE_BACKEND_PREFLIGHT.md) 最新一节。此次视觉识别为 Fake Vision，不证明真实图像供应商、真机或 GitHub CI 验收。

## 2026-12-06 · 单一原生衣物组件优化

**PASS**：上一轮重复卡片已修复。按同一回答 ID 合并权威衣物投影与正式回答，临时卡片保留到回答接管；聚焦定位原生回答卡片，不覆盖历史其他回答。真实隔离 Qwen + iPhone 17/iOS 27.2 浅色、深色各 1/1，通过单卡片、焦点位置、前后台和历史重开断言；每次恰好一个业务 Run 与一个回执 Run。Durable Ask 12/12、全量 162/162，契约检查通过。详见 [实时后端验收](IOS_LIVE_BACKEND_PREFLIGHT.md) 顶部最新一节。真机、多衣物真实水平滚动与 GitHub CI 尚未验收。

## 2026-12-07 · 简洁助手体验优化

**客户端 PASS**：实时问题、单一助手反馈、内部回执隐藏、已认证正文复用、滚动跟随与晚到衣物聚焦均完成。最新全量 166/166；浅色单衣物真实 UI 1/1（中间版本）、深色四衣物最终 1/1。首次四衣物请求真实 Qwen 重复搜索后超时，未判为通过；复验四张卡片、首项聚焦、手动滑至最后一件、后台和历史恢复及唯一回执均通过。证据及边界见 [实时后端验收](IOS_LIVE_BACKEND_PREFLIGHT.md) 顶部。结构化天气、真正模型正文流及服务端非首项 focus、物理设备、CI 未验收。
## 2026-12-07 · 四件衣物横向浏览补充验收
**PASS（使用已保存的真实 Qwen 回答，无新模型调用）。** iPhone 17 / iOS 27.2 的 restored conversation UI 测试 1/1 通过：四张原生衣物卡片唯一，右到左滑动可完整展示最右侧卡片，左到右返回最左侧；恢复过程不重复触发工具，Thread 游标保持 18，没有新 Run admission。Aidrobe 全量 166/166、Durable Ask 16/16，contracts/OpenAPI 检查通过。真实 Qwen 四件引用与 Focus 工具回执有独立服务端证据。新 Qwen 调用被 50,000 token 日成本保护拦截（已用 50,567），未绕过预算；非首项自动 Focus、物理 iPhone、GitHub CI 尚未验收。详见 [实时后端验收](IOS_LIVE_BACKEND_PREFLIGHT.md) 的 11:13 补充复验及 `ios-experience-20261207/` 证据。

## 2026-12-07 · Canonical Ask answer stream client integration

Implementation status: local regression tests passed; live integration pending. CapabilitiesResponse recognizes aidrobe.canonical_answer_stream/1. When advertised, the Ask screen displays the ordinary Durable TEXT_MESSAGE_CONTENT projection as the canonical answer while it streams. The controller waits for the live submitted Run to complete successfully before fetching the existing Ask conversation response for structured weather, styling, trip and history metadata. A cancelled or failed live delivery keeps its visible prefix rather than silently fetching the rest; a manual retry remains available. Reopened Threads use the terminal status of their known Runs. Older servers without the capability retain the legacy immediate hydration path.

testCanonicalAnswerStreamRendersBeforeStructuredHydration passed as part of the iPhone 18 Pro Simulator app-hosted suite (20/20). AidrobeKit swift test passed 147/147, including decodesDateOnlyWeatherContext. The canonical test verifies exact streamed text before the conversation API request, deferral until RUN_FINISHED, one structured hydration, and weather + narrative composition without duplicated summary text. No real provider request, live backend or physical-device acceptance was performed. Backend DURABLE_CANONICAL_ANSWER_STREAM_ENABLED remains default-off pending backend CI and coordinated API/Worker rollout.

### 2026-12-07 · Structured weather contract correction

The native Ask weather component and AskAnswerComposition were already present. A source audit confirmed that generated AskWeatherContext.date is a String in OpenAPI date-only format. The weather card now formats the calendar value directly as month/day rather than treating it as a Date timestamp. The canonical-stream integration fixture includes weather_contexts and asserts that hydration produces a weather component followed by narrative text without duplicating the weather summary. Local tests passed: AidrobeKit 147/147 and app-hosted AidrobeAppTests 20/20, including the canonical stream + structured weather integration case.

## 2026-12-07 14:35 · Legacy fallback and failure recovery verification

**Offline iOS acceptance PASS: 21/21 App-hosted tests.** Added a dedicated old-server compatibility test: when GET capabilities omits aidrobe.canonical_answer_stream/1, a confirmed Ask answer is hydrated immediately even while its Run is still running. This protects existing deployed servers.

The canonical-path tests now cover:
- successful streaming, including an interleaved foreign Run that must not hydrate into the submitted turn;
- exact streamed text visible before the conversation GET;
- structured weather_contexts hydrated only after successful RUN_FINISHED, rendered as a native weather component followed by narrative, with the duplicated weather summary removed;
- failed live delivery retaining confirmed garments and the visible prefix, no silent suffix fetch, and explicit user-triggered recovery.

Final local verification: AidrobeKit 148/148 (23 suites); App-hosted tests 21/21 (DurableAskIntegrationTests 17/17, TodayReadinessTests 4/4) on iPhone 17 / iOS 27.2. Result bundle: .build/ios-app-hosted-canonical-answer-final-20261207.xcresult. The live API on 127.0.0.1:18081 still advertises only the legacy capability set, so the new backend path has not been exercised against a live provider. No production request, Qwen spend, commit, push or deployment was made.

## 2026-12-07 14:50 · Reader-capability / writer-rollback compatibility

The canonical answer capability is now defined as reader support, independent of the feature flag that gates new canonical writes. This is important for rollback: after disabling writes, the updated server must continue advertising that it can safely read historical reference-backed answers. The iOS client then waits for the successful Run terminal event before fetching the saved answer when the writer is off and only a generic acknowledgement was emitted.

The new integration test testCanonicalReaderCapabilityFallsBackAfterSuccessWhenWriterFlagIsOff passed 1/1. It asserts no conversation GET before RUN_FINISHED and exactly one GET after success. Final App-hosted suite: **22/22 passed** (DurableAskIntegrationTests 18/18; TodayReadinessTests 4/4), iPhone 17 / iOS 27.2. The previous 148/148 AidrobeKit result remains unchanged; no package source changed in this follow-up. Backend DB/Temporal tests and live provider acceptance remain pending GitHub CI and coordinated isolated rollout.
