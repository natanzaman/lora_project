# Brief: F40-2B-6, MeshClient stop() waits for in-flight teardowns (fable-40, before 0.4.0)

Hub: local_257350c5. Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-f40-2b6-stop-teardown` (branch `lora-fable40-f40-2b6-stop-teardown`, from main `73ed567`). Work only in this worktree. Do not commit; the hub commits. Natan approved fixing F40-2B-6 before the 0.4.0 tag (2026-10-17).

## Goal
`decisions.md` F40-2B-6 (exit review of 2B) lists several challenges. This brief fixes two of them:

1. **Real bug: `stop()` returns while a teardown is still running.** `MeshClient.stop()` (`Sources/MeshKit/AppSupport/MeshClient.swift` ~139) awaits `teardownTail`, but not a teardown that started inside an intent: `unpairNow` (~394, its `stopContext(ctx)`), `pairNow` (~381, when it replaces a context), and `setCrewNow` (~422, its `detachCrew(ctx)`). So after `stop()` returns, an engine can still be saving its delivery queue. Fix: after `stop()` returns, no teardown that began before or during `stop()` is still running (track in-flight teardowns the way `teardownTail` is tracked, or route them through the same tail; pick the smallest change that keeps the existing ordering guarantees: intents still run one at a time, the `.pairingChanged(_, crewEpoch:)` switch point and `CrewEpochGate` behaviour unchanged).
2. **Documentation: `pair` / `setCrew` / `unpair` before `start()` do nothing.** Keep the behaviour (no new event, no API change). Document it in the doc comments of those three methods and of `start(crew:)` ("calls before `start()` are ignored; pass the latest invite to `start(crew:)`"), add one line to `docs/festy-integration.md` in the 2B part of "Coming in 0.4.0", and add a test that pins the no-op.

Out of scope (stay deferred in `decisions.md`, do not change): the failed-pairing teardown behind a `pair(X)` to the same node skipping `release(X)`; `removeDeliveryFile` ignoring errors (F40-D1); the N32 guard removal across `setCrew`; F40-2B-5, F40-2B-7.

## Read
- `Sources/MeshKit/AppSupport/MeshClient.swift` (whole file: the change depends on how the intent queue, `enqueue`, `teardownTail`, `stopContext` and `detachCrew` fit together)
- `Sources/MeshKit/AppSupport/MeshClientTypes.swift` (as needed)
- `Tests/MeshKitTests/MeshClient/MeshClientRig.swift`, `Tests/MeshKitTests/MeshClient/MeshClientTeardownTests.swift`
- `decisions.md` entries F40-2B-3, F40-2B-4, F40-2B-6 (grep them)
- `docs/festy-integration.md` lines ~138 to ~175 ("Coming in 0.4.0")

## Files you may edit
- `Sources/MeshKit/AppSupport/MeshClient.swift`
- `Tests/MeshKitTests/MeshClient/MeshClientTeardownTests.swift` (add tests here; a new test file in `Tests/MeshKitTests/MeshClient/` is fine if it reads better)
- `Tests/MeshKitTests/MeshClient/MeshClientRig.swift` (only if the rig needs a hook to hold a teardown open, e.g. a store whose save blocks until released)
- `docs/festy-integration.md` (the one line in item 2)
- `decisions.md`: change the F40-2B-6 entry to say which parts are fixed (by this change) and which stay deferred

## Tests first
Write the regression tests before the fix and show they fail on `73ed567`:
- `unpair()` with a teardown held open (store save blocked), then `stop()`: `stop()` does not return until the save finishes (assert order with a recorder, not with sleeps).
- the same for `setCrew(...)` (detachCrew) and for `pair(...)` replacing a live context.
- `pair` / `setCrew` / `unpair` before `start()`: no events, no store writes, and `start(crew:)` with the latest invite works normally.
No real-time sleeps for ordering; use the rig's clock and explicit gates.

## Commands
- Iterate: `swift test --scratch-path .build-impl-2 --filter MeshClient`
- Final: `tools/check.sh` in this worktree, ALL CHECKS PASSED. Copy the summary lines.

## Done
- New tests fail before and pass after (show both); existing MeshClient tests unchanged and green; full gate green.
- Report: files changed, a diff summary, the commands and results (copied), any ordering question you could not settle (report it, do not decide it). No commit.
