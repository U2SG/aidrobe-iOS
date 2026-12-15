# Stable Ask timeline and first-Run recovery — 2026-12-07

## Scope

Continuation of iOS PR #48 (baseline 5c91c53) and Backend PR #234 (baseline 4d434dc).
No backend code, protocol schema, production configuration, Web or MCP integration changed.

## Implementation

- Remove the 250 ms product hydration dwell from the uncommitted predecessor.
- Use the submitted Run UUID as the timeline row identity while the answer streams and
  carry it into the canonical Ask entry. Hydration updates native answer components
  in place; prior answer entry identities are retained across conversation refreshes.
- Keep the canonical reader/writer capability gates, verified garment deduplication,
  focus routing, cancellation semantics and legacy answer fallback.
- Persist the active Ask recovery pointer before dispatch, scoped by server/account/product.
  It contains the original Thread, Run, question, prior projection identities and
  creation date. The existing PersistedThreadRecord remains the authority for the
  applied cursor, pending idempotent HTTP intent and receipts.
- Startup can restore the first Ask before any business conversation ID exists;
  it only opens the original Thread and reads status, never automatically creates a
  second Run. Offline startup blocks accidental legacy fallback until recovery or
  explicit new conversation. Account clearing and explicit detach remove the pointer.
- TestL now checks the stable question row and single native garment card without
  forcing a transient screenshot to appear. The opt-in
  AIDROBE_DURABLE_CANONICAL_RELAUNCH_UI mode terminates the simulator app before
  the displayed domain commit and checks the original question after relaunch.

## Verified

| Evidence | Outcome |
|---|---|
| App-hosted tests, latest implementation | 24/24 (DurableAskIntegrationTests 20, TodayReadinessTests 4) |
| AidrobeKit Swift tests, latest implementation | 148/148, 23 suites |
| Stable identity integration test | Submitted, streamed and hydrated rows share one UUID; one canonical conversation GET |
| First-Ask process recreation test | File-backed store reopened without conversation ID; after_seq=3; one Run POST; continued text; offline recovery blocks resubmission |
| Legacy/reader-only and background/foreground regressions | Pass in App-hosted suite |
| Real provider iOS UI, stable-identity implementation before recovery additions | PASS, 1/1; no forced 250 ms dwell; L01/L02/L03 attachments; same question ID; one garment card |
| Real simulator termination/relaunch | Partial evidence only; same Thread, one POST (202), resumed GET events after_seq=7 (200). Final structured answer assertion FAILED due to isolated account LLM cost guard. |

Result bundles/logs (local, gitignored):
- .build/ios-stable-run-identity-20261207.xcresult
- .build/ios-stable-run-live-20261207-r3.xcresult
- .build/ios-recovery-offline-guard-20261207.xcresult
- .build/ios-recovery-offline-guard-20261207.log
- .build/ios-recovery-kit-20261207.log
- .build/ios-first-ask-live-process-recovery-20261207.log

The first two attempts to launch the real stable-identity UI test were stopped by
the test account assertion before a business request. Reinstalling the Debug
build with the already designated isolated fixture account resolved the mismatch.
The successful UI test lasted 39.466 s (whole XCTest including navigation, not
a first-token latency measurement). It captured all three phases, including live
narrative before structured hydration.

Real relaunch evidence: thread 255969C4-DDD5-45E5-99D3-634A2F4ECCC3 had one
business Run POST at 14:29:00 UTC and a subsequent event GET from cursor 7.
Worker logged cost_guard.exhausted at 14:29:01 UTC (limit=50000, used=53870,
projected=54315). This run did not deliver a confirmed answer. The original
UI test ultimately failed its final structured-answer assertion. The overlapping
result-bundle-path warning also means that bundle is not valid pass evidence.
No cost guard reset, limit change, or production request was made.

## Remaining acceptance

- Repeat the successful-response real relaunch/interrupt test against the isolated
  stack once its configured allowance permits it. Verify server Run/model call
  counts, terminal status, answer and components; also test a real network loss
  during delivery. Do not equate the single POST evidence with a successful
  model-completion recovery claim.
- Investigate the successful 14:21 UTC worker log: get_weather and search_wardrobe
  each returned once, but validate_outfit produced ToolPolicyError twice; five
  rounds, two reads, zero cache hits. Remove the unnecessary policy-error
  tool attempts and compare tokens on the same fixture. No token reduction is
  claimed yet.
- Measure first Activity, first text delta and hydrated component timing separately
  with monotonic timestamps; XCTest total runtime is not a latency benchmark.
- Keep the remote PR baselines unchanged until successful live recovery acceptance.
- Prior local Walkthrough scheme/test-plan changes and screenshot directories are
  not included in the implementation commit (test plan contains machine-local
  configuration).
