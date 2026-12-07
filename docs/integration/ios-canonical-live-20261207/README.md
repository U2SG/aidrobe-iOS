# Canonical Ask Live Acceptance — 2026-12-07

## Scope

This acceptance validates the new backend's canonical Ask delivery against the native iOS Ask experience. It uses the isolated Compose project `aidrobe-durable-v21` and a synthetic user with one synthetic wardrobe item. No production account, wardrobe, database, or deployment was involved.

The API smoke made exactly one real Qwen Ask. The iOS UI test reopened that already-completed conversation from history; it did not submit another Ask or invoke Qwen again.

## Backend run

- Synthetic user: `231f0d19…`
- Thread: `01a24fda…`
- Run: `569e9f95…`
- Conversation: `53cf4da7…`
- Garment: `908e0990…` — 白色棉质衬衫
- Thread creation: HTTP 201
- Run admission: HTTP 202
- SSE: HTTP 200
- Conversation hydration: HTTP 200
- Final state: `completed / committed`
- Ask execution: `completed / confirmed`
- Provider usage: 13,380 tokens, one succeeded `llm_ask` job

The SSE replay returned 11 events, in sequence 1–11:

`RUN_STARTED → ACTIVITY_SNAPSHOT → SUBAGENT_STARTED → ACTIVITY_SNAPSHOT → STATE_SNAPSHOT → TEXT_MESSAGE_START → TEXT_MESSAGE_CONTENT → TEXT_MESSAGE_END → SUBAGENT_FINISHED → ACTIVITY_SNAPSHOT → RUN_FINISHED`

The single `TEXT_MESSAGE_CONTENT` event contained 93 characters. The conversation GET returned the same 93-character answer. Their SHA-256 digests matched:

`9b936a0799e6a10b892c093f10c2dc31df8af5897d192ca9fbb22a695926d1ad`

Structured hydration returned one weather context (2026-12-07, Shenzhen, daily forecast, 28°C, 小雨, 0.8 rain probability) and one item reference to the synthetic top. The tool trace records `get_weather:success` and `search_wardrobe:success`; the Ask execution was confirmed. The user had one Ask run and one successful `llm_ask` job after the UI test, confirming that UI restoration made no additional provider call.

## iOS Simulator

- Device: iPhone 18 Pro Simulator
- Test: `RealDataSimulatorUITests.testKDurableRestoredCanonicalAnswerAndWeather`
- Result: 1 passed, 0 failures, 0 skipped; 37.054 seconds
- Result bundle: `.build/ios-canonical-live-restore-20261207-run3.xcresult`

The test reopened the saved conversation through Ask history and verified:

- Durable Thread replay restored `ask.durable.domainCommit.confirmed`
- The canonical answer appeared in the native Ask timeline
- The weather data rendered as the native `ask.component.weather` component
- The referenced synthetic garment rendered as one native garment card
- No duplicate garment card appeared

The test is opt-in via `AIDROBE_DURABLE_RESTORE_UI=1`; it is not run by default in CI. The local Xcode test plan used for this acceptance is intentionally not checked in because it contains this machine's isolated test identifiers and output path.

## Screenshots

**Saved conversation in Ask history**

![Canonical Ask history](K01-live-canonical-history.png)

**Restored answer, weather component, and garment card**

![Canonical answer with structured components](K02-canonical-answer-weather-and-garment.png)

## Remaining work

- Backend Testcontainers full suite and Import Pipeline Regression CI were still running at the time of this record. Ruff, Mypy, OpenAPI, Alembic round-trip, Recommendation Eval, Durable Recovery, and Wire Contract checks had passed.
- iOS GitHub CI passed, including AidrobeKit tests, app-hosted Simulator tests, and contract snapshot verification.
- PRs remain Draft. No merge to main or production deployment was performed.
