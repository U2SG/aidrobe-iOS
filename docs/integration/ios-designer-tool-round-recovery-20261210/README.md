# Designer tool-round process-relaunch acceptance

**Scope:** iOS client continuity only; stacked on PR #49. No API or user-facing UI change is required.

## Scenario

The backend emits an `ACTIVITY_SNAPSHOT` with `activityType=agent.progress`, `messageId={runId}/activity` and `content.stage=consulting_wardrobe` while the existing Durable Ask activity is consulting the wardrobe and executing the Designer tool loop.

The integration test drives this real event shape, then simulates process termination before the domain commit:

1. Admit one Ask and receive `RUN_STARTED`.
2. Apply the in-flight `consulting_wardrobe` activity and a partial assistant message.
3. Persist the active Ask pointer, background the first controller and finish its stream.
4. Restore offline, proving the pending Run remains unsettled and a new Ask is disabled.
5. Restore with a new controller and store instance; resume the same Thread and Run from applied cursor 4.
6. Verify the activity projection and partial message survive, then continue the stream to `RUN_FINISHED`.
7. Assert the HTTP transport observed exactly one Run-admission POST.

## What this proves

- Activity state is scoped to the original Run and survives the persisted projection/cursor boundary.
- Process relaunch reconnects from the last applied sequence without re-admitting the business action.
- The same Run can finish after the client has been recreated.
- The user cannot accidentally submit another Ask while the original Run is unsettled.

## What this does not prove

This is a deterministic client-contract test using a stubbed stream and HTTP transport. It does not execute a real Provider or prove backend journal recovery. Backend PR #240 separately adds opt-in Qwen/OpenAI tool-round crash/recovery acceptance; normal CI intentionally makes no paid Provider calls.
