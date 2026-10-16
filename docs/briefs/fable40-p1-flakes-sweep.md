# Brief: sweep the "advance without parked()" race in the delivery tests (test-only)

Written by the Phase 1 orchestrator, 2026-10-15. Follows `docs/briefs/fable40-p1-flakes.md`. Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p1-additive-c40994`. Build folder: `.build-impl-1` (`swift test --scratch-path .build-impl-1 ...`). Do not commit, do not run `tools/check.sh`, do not touch `Sources/`.

## The race
`DeliveryHarness.advance(_:)` moves the `ManualClock`. A timer only fires if a task is already sleeping on the clock. `await h.parked()` (`DeliveryTestSupport.swift`) waits until a task is sleeping and settles. A test that advances without a `parked()` first can lose the advance when the loop under test has not reached its sleep yet (slow or loaded host), and then a later `eventually { ... }` times out. Three gate runs in a row failed one such test each, always in `swift test` pass 1, never the same test:
1. `DeliveryReadReceiptTests.testAReadAddedToAReceiptKeepsTheReceiptsAgeAndAQueuedReadAgesFromItsOwnStart`, line 239: the last `await h.advance(1)` (the "30 min exactly: dropped" step) follows an `await h.settle()` with no `await h.parked()` before it. Fix this one first, with a `parked()` before that advance.
2. `DeliveryReceiptEventsTests.testNoSentEventWhenTheSendThrowsOrTheEnvelopeIsTooLarge`: already fixed (staged), a `parked()` before the second advance. Use it as the model.
3. `DeliveryReceiptChecklistTests.testP21...`: already fixed (staged).

## Do
1. Fix test 1 above.
2. Sweep `Tests/MeshKitTests/Delivery/*.swift` (all files; `DeliveryTestSupport.swift` only if the cause is in a shared helper) for the same pattern: an `h.advance(...)` that is meant to fire a timer, where no `parked()` (or equivalent wait on the sleeper) comes between the last event that could re-arm the timer and the advance. Typical shapes: advance, then `settle()`, then another advance; advance after a `handleInbound`/`emit`/`setGate`/`setFailure` with no `parked()`.
3. Add `await h.parked()` only where a sleeper is guaranteed at that point. `parked()` asserts (and fails the test) if nothing is sleeping, so do NOT add it after the last timer has fired or where the loop ends. For each change decide that from the engine code (read-only) and say so in the report. If you cannot tell, do not change the test; list it as an open question.
4. Do not change what any test asserts, its name, or its structure; do not reformat or move code (Phase 4c-3 also edits this directory). One added line per fix, with at most a one-line comment saying why.
5. Do not edit `Tests/MeshKitTests/CLI/*` or other directories. If the same pattern exists there, list the tests in the report only.

## Verify
- Unloaded: `swift test --scratch-path .build-impl-1 --filter 'MeshKitTests.<Class>'` for each class you touched, plus `DeliveryReceiptChecklistTests`, `DeliveryReceiptEventsTests` and `DeliveryReadReceiptTests`: all pass.
- Loaded: with 32 `yes > /dev/null &` processes running, run each touched class at least 40 times from the built `.xctest` in parallel batches of about 20 workers (as in the first flake brief), 0 failures. Stop `yes` afterwards (`pkill yes`, check `pgrep yes`); do not kill any process that is not yours (another session may be running).
- Whole delivery directory once unloaded: `--filter 'MeshKitTests.Delivery'` (or the class list) passes.

## Report
Per change: file:line, why a sleeper is guaranteed there. Tests you left alone and why. Same-pattern tests outside the Delivery directory (names only). Commands run, load used, runs and failures before (if you reproduced) and after. Open questions.
