# Memory Evidence UX 1.4

**Scope:** make learned wardrobe preferences understandable and correctable in the native iOS client.

## Contract dependency

- Backend contract source: `U2SG/aidrobe-BE@bfc56298c3d3bcffbe73837eecce212109feea99` (PR #243).
- iOS snapshot is copied from the backend `docs/openapi.json`; generated `Wire.MemoryItemResponse` remains the only wire model.
- `confidence_score`, `evidence_count`, and `last_observed_at` are optional in the generated client. This allows the iOS client to read older backend payloads before the backend stack is deployed.
- `expires_at` remains optional. No client-side inference is made for unknown historical evidence.

## Memory row

Each preference shows:

- Positive, negative, and neutral preferences are grouped separately; neutral items are never presented as preferences the app will actively seek. Legacy `like`/`dislike` values are mapped to positive/negative so older records remain visible.
- The server-authored preference sentence and scope.
- Evidence-strength bucket only. The numeric score is a bounded learner heuristic, not a calibrated probability, and is not displayed.
- Evidence count, distinguishing explicit statements, feedback events, and history-derived observations.
- Provenance: explicitly told, feedback-derived, or inferred from history records.
- Latest record date, falling back to record creation date for legacy rows; it is not assumed to be a wear observation.
- Expiry date, or a clear statement that explicit memories are retained until the user removes them.

Legacy rows show unavailable evidence as unknown instead of fabricating a count or timestamp.

## User controls

- **This is wrong:** calls the existing `mark-wrong` endpoint; the row is removed only after the server confirms the correction, and the backend blocks implicit behavioral relearning of that global key until memory is cleared or the user explicitly states it again. A later explicit statement lifts the prior correction block. Scoped memories are removed from their stated scope without blocking a broader global preference.
- **Delete:** calls the existing delete endpoint; the row is removed only after the server confirms deletion. Fresh independent evidence may still relearn it after the normal threshold.
- **Forget all:** calls the existing collection delete endpoint and clears current memories and prior correction restrictions only after success.
- Per-row in-flight state prevents duplicate mutations.
- A mutation revision prevents an older in-flight list read from restoring a row after a successful correction or deletion.

No new endpoint or client-side memory store is introduced.

## Verification

- `swift test` in `Packages/AidrobeKit`: 149 tests passed.
- iOS simulator `AidrobeAppTests`: 25 tests passed on iPhone 17 / iOS 27.2.
- OpenAPI contract comparison and normalized generator-input check passed.
- The local screenshot walkthrough was not run because the local backend at `127.0.0.1:8000` was not running. The simulator build and app-hosted tests do not require that service.

## Rollout order

This iOS change is stacked on iOS PR #50 and pins the backend contract from Backend PR #243. Deploy the UI together with the backend dependency chain (#241 → #242 → #243); until then, optional decoding keeps older payloads readable.