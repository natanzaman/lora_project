# Handoff: 4c flake hardening, chat 1 (stopped at ~185k context)

- Brief: `docs/briefs/phase4c-flake-hardening.md`. It was copied in from the main checkout and is untracked here; commit it only if the user asks.
- Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-4c-flake-hardening`, branch `lora-4c-flake-hardening`, cut from main `efedf11`. **No commits.** The tree is dirty: 4 modified test files (listed below), plus untracked `docs/briefs/phase4c-flake-hardening.md`, this handoff, and a `tools/ref_python/.venv` symlink to the main checkout's venv. The symlink is there only so the gate can run. Never commit it.
- Started by the lora hub, session `local_07236021-44dc-4b6a-af53-3201378db2b1` ("(lora) {return at oct 15th 5pm} Phase 4a exit review fixes"). When the brief is done, send it one SendMessage with the final handoff path (`docs/handoff-2026-10-15-flake-hardening.md`) and a 3 to 5 line result.
- Hub answer, 13:4x PDT: no 4c bench run is active, so 50x loops and the CHECK_TEST_RUNS=10 soak are allowed. The hub will message before a timed bench run starts. When that happens, finish or pause the soaks. If a test fails, record the load average at that moment and rerun it once at lower load before treating it as a real failure. Report both runs.

## Checks run (copied)
- `swift build --build-tests` in `.build`: `Build complete! (90.07s)`. Run before any edits.
- Seven tests together (`swift test --skip-build --filter …`), 5 runs at load ~47: all `Executed 7 tests, with 0 failures`. Alone they pass even under heavy load. They fail only inside a full suite.
- Baseline soak, unmodified code, 3 full suites in parallel via `xcrun xctest .build/debug/MeshKitPackageTests.xctest`, load ~72. Round 1 of 3 finished; I stopped rounds 2 and 3 at the handoff. Logs are in `.build/flake-baseline/r1-*.log`:
  - `r1-1 Executed 1803 tests, with 1 test skipped and 1 failure` → `CLI/CLIBasicTests.swift:328: testReplyToNeedsACrewAndAWellFormedReference : XCTAssertTrue failed` (stderr was empty although status was 2)
  - `r1-2 … 1 failure` → `Delivery/DeliveryInboundTests.swift:229: DeliveryReceiptBatchingTests.testFlushesAfterDebounceWithCorrectEnvelope : XCTAssertEqual failed: ("Optional(1)") is not equal to ("Optional(0)")`
  - `r1-3 … 0 failures`
- None of the edits below has been compiled or run yet.

## Tooling notes
- `swift test` takes a lock on the build folder: two `swift test` runs on `.build` take turns and do not overlap. For parallel load, call the bundle directly: `xcrun xctest [-XCTest MeshKitTests.Class/testName] .build/debug/MeshKitPackageTests.xctest`. The CLI tests work that way too.
- `.build/flake-baseline/soak.sh K ROUNDS OUTDIR [filter]` runs K suites in parallel for ROUNDS rounds and prints the summary and `error:` lines for each run. Don't rebuild `.build` while it runs. For iterating, use `.build-orch`, or wait for the soak to finish.
- A full suite takes ~160 s at load 50 and ~225 s at load 72 (the soak sweep is included).

## What changed (uncompiled)
1. `Tests/MeshKitTests/CLI/CLIProcess.swift`: the stdout and stderr `readabilityHandler`s are replaced by one detached reader thread per pipe, which reads to end of file and leaves a `DispatchGroup`. `drain()` now waits on that group (10 s cap) instead of nil-ing the handlers and calling `readToEnd`. When the process has ended, `waitForOutput` calls `drain()` instead of sleeping 50 ms. Cause: a handler that had already taken bytes could append them after `drain` returned, so the test read an empty stderr. This fixes the CLIBasicTests flake and is the likely cause of `CLIEndToEndTests.testCrewSendReachesDelivered`, which asserts on stdout right after exit. Unproven.
2. `Tests/MeshKitTests/Delivery/DeliveryInboundTests.swift` (`testFlushesAfterDebounceWithCorrectEnvelope`): the immediate `pendingReceipts.count == 0` check is now `eventually`. The engine saves the store after `send` returns, and the fake sender records the packet inside `send`. Before relying on that, confirm the order in `DeliveryEngine` (flush path).
3. `Tests/MeshKitTests/Support/ManualClock.swift`: new `hasSleeper(at:)` and `waitForSleeper(at:)`, which poll through `eventually`.
4. `Tests/MeshKitTests/Session/SessionRestartHoldTests.swift` (`testATimedHoldEnds…UntimedOneStays`): before each `advance(30_000)`, it now waits for `.waitingToReconnect(attempt: 1)` and then for the backoff timer at `now + quietConfig.reconnectDelayMs(attempt: 1, random: 0.5)`. Cause: `Session` (Sources/MeshKit/Session/Session.swift ~613) sets the state in `endOfLink()`, then arms `Task { clock.sleep(forMs: delay) }`, which is a relative sleep. An advance made before that timer registers wakes nothing, and the timer then parks against the moved clock. The first half of the test had no wait at all.

## Diagnosis of the rest (planned, not done)
- `LocationSourceSelectorTests.testRapidFlappingFromNodeEndsOnNodeWithPhoneNeverStarted`: 10 yields to the availability stream, then `settle()` (100 `Task.yield`s), then `advance(60_000)`. If the selector loop has not handled every value yet, a handover armed by a `false` can fire before the following `true` is handled, and the phone starts. Planned fix: in the `Rig`, build `nodeAvailability` as `AsyncStream(unfolding:)` over an inner stream, counting pulls. The selector's `for await` asks for the next value only after `handle(available:)` returns, so pulls ≥ n+1 means n values were handled. Add `waitHandled(n)` and use it before the advance; the startOnNode value counts too. The other flapping and blip tests in that file that do yield → settle → advance have the same pattern (47 `availability.yield` sites).
- `DeliveryReceiptEventsTests.testNoSentEventWhenTheSendThrows…`: after the first failure it calls `advance(sendErrorRetryDelayMs)` without `parked()`. The engine parks on absolute deadlines (`park(_:until:)`), so a late park is usually harmless. A remaining hole: `park` computes `ms = deadline - now` in a child task and `ManualClock.sleep` registers at `now + ms` later, so a clock jump between the two makes the deadline late. Check the failure mode under the soak before fixing.
- `DeliveryExpiryTests.testAQueuedText…`, `DeliveryReadReceiptTests.testAReadAdded…` and `DeliveryReceiptChecklistTests.testP21…` rely on `parked()` (sleeperCount ≥ 1, which a stale sleeper about to be cancelled can satisfy), on `settle()` (150 yields) and on `ManualClock.advance` (20 yields between wakes). The deterministic direction: wait for an exact `clock.hasSleeper(at:)` deadline, or for the state, instead of yield counts. Never widen production margins. Sources/, App/ and spec/ are off limits; if a production change is needed (for example the relative backoff sleep), stop and report.
- Shared: `eventually` and `waitForSleepers` cap at 2000 × 1 ms sleeps. Consider a wall-clock cap of about 10 s. First check the tests that assert an `eventually` is *false*, because a longer cap slows them.
- Expect more cross-suite flakes than the seven. The baseline already found two outside the list.

## Decisions
- I used xctest directly for parallel load, because SwiftPM's lock made concurrent `swift test` runs take turns. Reversible: use separate scratch paths instead.
- CLIProcess now uses blocking reader threads. Reversible: restore the handlers and add in-flight tracking.

## Subagents
- None used.

## Not verified
- Any of the 4 edits compiles or fixes its flake.
- The CLIEndToEnd root cause.

## Next chat (Opus, medium effort)
- Same worktree and branch. First build in `.build-orch`: `swift build --build-tests --scratch-path .build-orch -Xswiftc -warnings-as-errors`. Fix compile errors in the 4 edits.
- Do the Location fix and the remaining Delivery fixes, run the soak to find any others, and then meet the brief's done criteria: each of the seven 50x under load, a CHECK_TEST_RUNS ≥ 10 soak through meshkit-verifier, an Opus high review by meshkit-code-reviewer of the test diff, and a green `tools/check.sh`.
- Write `docs/handoff-2026-10-15-flake-hardening.md` and message the hub (`local_07236021-44dc-4b6a-af53-3201378db2b1`).
