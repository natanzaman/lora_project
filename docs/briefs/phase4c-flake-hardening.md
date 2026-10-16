# Brief: Phase 4 item, harden the wall-clock-sensitive tests (before the 0.3.0 gate)

Added by the lora hub on 2026-10-15, on a hand-off from the fable-40 hub. The fix belongs to Phase 4 because every test involved is in Phase 4 code (Delivery, Session, Location, CLI).

## Evidence
- The fable-40 Phase 1 tree ran `tools/check.sh` five times. Every step other than `swift test` passed each time. In each gate, 1 to 3 of the three `swift test` passes failed one test that depends on wall-clock time, and the failing test changed between runs. Each test passes when run alone. Load average was 3.5 to 10 during these runs (a game client and Xcode were open).
  - `DeliveryExpiryTests.testAQueuedTextExpiresAtExactlyTheAgeWhateverBlocksIt`
  - `DeliveryReadReceiptTests.testAReadAddedToAReceiptKeepsTheReceiptsAgeAndAQueuedReadAgesFromItsOwnStart` (failed twice)
  - `DeliveryReceiptEventsTests.testNoSentEventWhenTheSendThrows...`
  - `LocationSourceSelectorTests.testRapidFlappingFromNodeEndsOnNodeWithPhoneNeverStarted`
  - `DeliveryReceiptChecklistTests.testP21ABatchTheClientRefuses...`
  - `CLIEndToEndTests.testCrewSendReachesDelivered`
- The same thing happens on main: the unmodified `efedf11` failed 1 of 6 `swift test` runs, in `SessionRestartHoldTests.testATimedHoldEndsWhenTheSessionLeavesReady...`. The lora hub's own gate on `efedf11` passed (swift test x3).
- Source: `docs/handoff-2026-10-15-fable40-p1.md` in the worktree `.claude/worktrees/lora-fable40-p1-additive-c40994` (line 3, the gate entry).

## Scope
- A test-only pass over the tests that wait on real time (sleeps, deadlines, `Task.sleep` polling). Start from the seven tests above, then grep for the same patterns in `Tests/MeshKitTests/Delivery/`, `Session/`, `Location/`, `CLI/` and in the shared test support.
- Preferred fix: drive time through the clock the code already takes as a parameter (a test clock or manual clock) instead of the wall clock. Where real time is unavoidable, wait for a condition with a generous timeout rather than a fixed sleep. Never fix a flake by widening a margin in production code.
- If a test can only be made deterministic by changing production code (for example, a missing clock injection), stop and report; do not make that change.

## Done criteria
- Each of the seven tests passes 50 times in a row under load. Run them in parallel with another `swift test` or a build.
- A soak run of `tools/check.sh` with `CHECK_TEST_RUNS` of at least 10, through `meshkit-verifier`, has 0 failures.
- An Opus high review by `meshkit-code-reviewer` of the test diff finds no test that now checks less than it did before.

## Placement (user, 2026-10-15)
- **Start now** in its own worktree (branch `lora-4c-flake-hardening`): tests only, no hardware. The session runs on Opus, medium effort.
- **Merge into `main` after the 4c bench.** The order is: 4c bench, then merge this pass, then merge fable-40 Phase 1 (its merge bar is a green gate, which this pass makes meaningful), then 4c-3, then tag `0.3.0`. Merges happen only on the user's go, made by the lora hub.
- **While the bench is running:** do not start long soak runs (50x loops, `CHECK_TEST_RUNS` of 10 or more) during a timed bench run (R1 to R5). A load average of 10 on the Mac can delay `meshctl`'s timers and skew the bench numbers. Ask the lora hub whether a run is in progress, or do the soak runs before or after the bench.
- **If the bench changes a Delivery, Session or CLI test,** rebase onto `main` after the bench and rerun the soak.
