# Memory Trust Calibration 1.6

**Scope:** make the native Memory screen describe evidence honestly and explain the behavioral difference between correction and deletion.

## Evidence language

- Display the backend confidence bucket as an evidence-strength category: 初步 / 中等 / 较强.
- Do not display `confidence_score` as a percentage. It is a bounded heuristic used by the learner, not a calibrated probability that the remembered preference is true.
- Evidence counts are source-specific: explicit statements, feedback events, or history-derived observations.
- Unknown legacy counts, sources, timestamps, and expiry dates remain explicitly unknown; the client does not infer them.
- The observation timestamp is labelled neutrally as a record date because it may be a statement or a feedback event, not necessarily a wear observation.

## Correction and deletion copy

- This is wrong: blocks the same global preference from being inferred again from behavior. A later explicit user statement intentionally restores it and lifts the previous behavioral block. Scoped memories are removed from their stated scope; they are not widened into a global learning block.
- Delete: removes the current memory; genuinely new independent evidence may relearn it after the normal threshold.
- Forget all: clears current memories and prior correction restrictions; learning restarts from post-clear evidence.
- The screen explains that evidence strength is not a probability and that the two row actions have different future effects.

## Compatibility

- Continue using the generated `Wire.MemoryItemResponse` as the only wire model.
- `confidence_score`, `evidence_count`, `last_observed_at`, and `expires_at` remain optional for older backend payloads.
- No new API endpoint, client-side persistence, or locally inferred evidence is introduced.

## Verification

- Swift unit coverage for feedback, inferred, explicit, legacy, and unknown-source memory payloads.
- Contract snapshot remains compatible with Backend PR #243; Memory correction semantics are implemented in Backend PR #245 without an OpenAPI schema change.
- GitHub CI remains the build and simulator-test gate.