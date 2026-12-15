# Durable Ask — uncapped isolated live acceptance (2026-12-07/08)

## Scope and configuration

Backend #236: 3604ebe (development-only uncapped Ask and English prompt correction),
27b4092 (bounded final JSON repair). iOS #49: 2807fb2 plus the canonical-weather
acceptance assertion change in this branch. The original #234 and #48 remain
untouched. Only the loopback development API and Durable Worker were restarted.

The existing isolated provider overlay explicitly sets LLM_ASK_UNLIMITED_DEV=true.
Runtime verification in both containers: APP_ENV=dev, ENABLE_COST_GUARD=true,
effective llm_ask limit=None, OCR limit=100, canonical stream enabled.
The override cannot remove caps in test/prod; usage remains recorded.
No production deployment, budget ledger reset, secrets change, database reset,
or other paid-service guard change.

## Real provider results

The same synthetic wardrobe, development account and single-top question were
used. Earlier historical rows from the same day recorded 13,380 / 13,475 /
13,612 / 13,403 tokens with one item. The latest baseline had five provider
rounds and two failed validate_outfit calls.

| Scenario | Provider tokens | Rounds | Result |
|---|---:|---:|---|
| Recent baseline | 13,403 | 5 | One item, two policy errors |
| Optimized normal UI | 4,803 | 2 | PASS, weather only, one item |
| First uncapped process relaunch | 4,882 | 2 | Original Run resumed and committed; invalid JSON suppressed item refs, final garment assertion failed |
| Process relaunch after JSON repair implementation | 4,825 | 2 | PASS; no repair needed |
| Real UI, repair triggered | 9,048 | 4 | PASS; one invalid final envelope repaired, no repeat execution of previous tools |
| API interruption, first injection | 6,462 | 3 | Recovery and item presentation succeeded; old static weather assertion failed (current conditions vs forecast); JSON repair triggered |
| API interruption, canonical-weather assertion | 7,487 | 3 | PASS; original Run resumed, one item and authoritative weather |

These are actual recorded token totals, not a statistical or controlled latency
benchmark. Model sampling and weather evidence vary. The normal optimized run
used 64.2% fewer tokens than the last recorded baseline. The additional repair
is part of the original business Run, bounded by its remaining rounds and
deadline; a reconnect never initiates a new decision.

## Monotonic client observations (ms)

| Milestone | Uninterrupted 895BBCD4 | API drop 1DC0FA28 |
|---|---:|---:|
| First Activity | 673 | 475 |
| First native component | 4854 | 5951 |
| First stream text | 4951 | 6072 |
| Terminal | 5302 | 6245 |
| Canonical hydration | 5379 | 6283 |
| Canonical components presented | 5462 | 6307 |

The interrupted run recorded interrupted=true after the connection drop.
These are client-observed model/transport/UI milestones, not provider TTFT
or pixel/image-load timing.

## Recovery proof

- Process termination: Run 2877730C-FCF8-4635-9407-189597A181BC,
  Thread D0226489-A098-4842-9A97-C4AA78D952A4. Original stream from cursor 0;
  relaunch before visible commit; GET events after_seq=4; one committed
  business Run plus one frontend receipt Run. UI test passed with stable
  question identity, canonical narrative, weather and exactly one garment.
- Transport interruption: Run 1DC0FA28-7542-49E9-BAB9-053A5FFD857C,
  Thread 949BB77D-2423-4BD8-8781-FBD05A084638. Restarted only the isolated
  API after Activity seq 4 at 2026-12-07 16:03:16 UTC. Worker start time
  remained unchanged. GET events resumed after_seq=4; one business Run
  completed/committed at seq 14, one frontend receipt completed at seq 18.
  Final XCTest passed, including comparison of exact Run ID, server snapshot,
  committed conversation answer, item references and canonical weather
  (daily forecast, thunder showers, 27 C, 80%).
- Earlier fault-injection attempt did not hit the active execution window:
  the UI passed but it is not counted as a transport failure test.
- The earlier injected outage at 15:59 UTC resumed correctly but failed
  the hard-coded small-rain/28 C expectation; actual canonical current
  weather was cloudy/24 C/70%. The new test validates the canonical response
  instead of assuming which weather mode the provider will choose. No
  expected garment or business Run assertion was relaxed.

## Raw local evidence (not committed)

- .build/ios-p1-unlimited-live-20261207.xcresult
- .build/ios-p1-unlimited-recovery-jsonfix-20261207.xcresult
- .build/ios-p1-api-drop-r2-20261207.xcresult
- .build/ios-p1-api-drop-dynamic-20261207.xcresult
- .build/ios-p1-api-drop-dynamic-fault-20261207.json
- .build/ios-p1-api-drop-dynamic-20261207.log
- docs/integration/ios-p1-api-drop-dynamic-20261207/ (local screenshots)

Remaining: latest backend full CI; broader samples across ordinary outfit
and designer sessions; distinguish measured provider decision time from
user-visible event transport. Do not treat small sample token improvements
as a fleet-wide performance claim.
