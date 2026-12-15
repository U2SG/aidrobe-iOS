# Durable Ask P1: client latency observations — 2026-12-07

## Baseline and boundary

Built on local iOS recovery commit 1b1e2d2 and the original CI-green
PR #48 head 5c91c53. Keep #48 unchanged; validate on a stacked draft
branch. Backend P1 is independently reviewed in PR #236.

## Measurements

All milestones use the same process-local ContinuousClock start recorded
at submission, before thread provisioning and admission. Each milestone
is recorded once for the submitted Run.

| Milestone | Meaning |
|---|---|
| first_activity | First applied Activity belonging to the submitted Run |
| first_stream_text | First nonblank, nongeneric assistant content whose message identity has been observed in that Run's open-message set; canonical writer only |
| first_answer_text | First attributable streamed text, or successful canonical answer hydration when there was no attributable stream observation |
| terminal | First observed terminal Run projection |
| canonical_hydration | Matching verified answer data resolved from conversation or history |
| first_structured_component | First non-narrative native component composition presented for the matching timeline entry |
| canonical_components_presented | Non-narrative component composition presented by the canonical timeline entry after hydration |

These are client observations, not provider TTFT, first painted pixel or
remote image-download durations. A missing observation is absent, not zero.
A text-only answer need not have a component milestone. Snapshot-only
catch-up that does not expose an attributable open-message ID may leave
first_stream_text absent; first_answer_text can still measure hydration.
Process relaunch never reconstructs a monotonic start from a wall-clock
timestamp. Background or delivery interruption flags affected observations.
The opaque Run ID, milestone, elapsed milliseconds and interruption flag
are logged locally via the AskTiming OSLog category; no question, answer,
user ID, garment data or credentials are logged.

## Verification

- App-hosted tests: 24/24 passed (20 Durable Ask, 4 Today) on iPhone 17
  simulator. Result: .build/ios-ask-p1-timing-20261207.xcresult.
- Extended canonical answer integration test: foreign Run Activity does not
  set any current Run milestone; own Activity precedes first text; canonical
  terminal precedes hydration; the matching view callback records components
  once and rejects unrelated entry IDs.
- Process recovery integration test: restored Run has no fabricated timing
  record from the previous process.
- Existing legacy capability, account cleanup, interruption, garment and
  recovery regressions passed in the same suite.
- No new real paid Provider request. Previous live recovery failed its final
  answer assertion after the isolated test account exceeded its existing
  daily cost guard; its one-POST and resumed-cursor evidence remains valid.
- Actual Provider before/after latency and token spend are still unmeasured.
  Use the same explicit single-top question and fixture once the existing
  configured allowance permits; record the AskTiming logs and backend
  provider_tokens/rounds/tool errors. Do not change the daily guard.

No server schema changes, production config changes, deployments, Web or
MCP integration. The machine-local Walkthrough plan and prior screenshot
directories remain uncommitted.
