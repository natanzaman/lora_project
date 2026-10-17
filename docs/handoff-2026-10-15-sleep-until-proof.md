# Handoff: sleep(untilMs:) proof (throwaway, 2026-10-15)

> Archived 2026-10-16 by the lora hub: the worktree and branch below are removed; Phase 4c-3 (merge 108109a, tag 0.3.0) implemented the fix. The uncommitted prototype diff, its test file and the raw logs are kept in `.build-orch/archive/sleep-until-proof/` (gitignored, main checkout only).

Branch `lora-4c-sleep-until-proof`, worktree `.claude/worktrees/lora-4c-sleep-until-proof`, cut from a2dce3a (flake-hardening). **Nothing committed; nothing here merges.** The tree also holds an untracked symlink `tools/ref_python/.venv` (to main's venv, for check.sh); never commit it.

## Verdict
**Proven.** A clock move between the last clock read and the sleep makes both timers late by exactly the move on the current code. `MeshClock.sleep(untilMs:)` removes that for `DeliveryEngine.park`. For the Session backoff it removes it only when the deadline is captured in `endOfLink()`, in the same actor turn as `setState(.waitingToReconnect)`. Capturing it inside the backoff Task still fails. Both proof tests are deterministic: 50/50 fail on the old code and 50/50 pass with the fix, at load 4.7 to 71.

The optional soak does **not** show that the fix alone makes the de-waited tests stable. The control bundle (old production code, same de-waited tests) also passed 50/50, because the race does not hit in isolation. The `parked(at:)` wait in DeliveryPersistenceTests guards load-sharing, not the clock, so `sleep(untilMs:)` would not replace it anyway.

## What changed (uncommitted)
- `Sources/MeshKit/Support/MeshClock.swift`: protocol gains `sleep(untilMs:)`. SystemClock implements it as `sleep(forMs: deadline - nowMs())`, which returns at once when the result is ≤ 0.
- `Sources/MeshKit/Delivery/DeliveryEngine.swift` `park`: the child task calls `clock.sleep(untilMs: deadline)`.
- `Sources/MeshKit/Session/Session.swift`: `endOfLink()` returns `clock.nowMs() + reconnectDelayMs(...)` (absolute), computed after `setState(.waitingToReconnect)`. `nextReconnectDelay` is renamed `nextReconnectAtMs`, and the supervisor sleeps `untilMs: reconnectAt`.
- `Tests/.../Support/ManualClock.swift`: `sleep(untilMs:)` registers at exactly `deadline`, or returns at once if `deadline <= now` at registration. Shared `register` helper. Test hooks: `beforeNextSleep(_:)` (a one-shot async hook at sleep entry, before registration) and `jumpAtFirstTouch(byMs:rank:)` (a one-shot jump at the first `nowMs()` or `sleep` from a task whose `ManualClock.rank` matches). Also `waitForSleeper(after:)`.
- `Tests/.../Diagnostics/DiagnosticTestSupport.swift`: SettableWallClock conforms.
- New `Tests/.../Support/SleepUntilProofTests.swift`:
  - (a) `testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep`: the loop settles on its load-retry park. The test then arms a 1000 ms jump at the next sleep entry and advances by the retry delay. The loop re-parks, and the test asserts the park registered at `t0 + 2*retry` and that advancing to that instant runs the retry.
  - (b) `testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask`: the session starts under a marker rank, which the supervisor and backoff Task inherit (the detached pump that runs `endOfLink` does not). The test arms a jump by the backoff at the backoff Task's first clock touch, drops the link, and asserts a reconnect with no further advance.
- For the soak only: removed the `waitForSleeper(at:)` waits (and the `backoff` local) in `SessionRestartHoldTests.testATimedHoldEndsWhenTheSessionLeavesReadyButAnUntimedOneStays`, and `parked(at:)` in `DeliveryPersistenceTests.testUnreadableStoreIsNeverOverwrittenAndTheLoadIsRetried`. Restore them before reusing this tree.

Note on the brief: (a) moves the clock at sleep entry, not on a `nowMs()` read. park reads the clock twice (check, then child), and a read-armed hook fires on an earlier read in the pass, which is not late. Sleep entry is exactly "after the last read, before the sleep". A first draft of (a) hooked the very first park; that park is woken at once by the signal `start()` leaves pending, so the test now hooks a later park, after the loop settles.

## Checks (copied; raw logs in .build-orch/archive/sleep-until-proof/proof-logs-sleep-until/ (gitignored, main checkout only))
Old production code (`quick-test.log`):
```
SleepUntilProofTests.swift:47: error: ... testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask : XCTAssertTrue failed - no reconnect at drop + 1000 ms; backoff timer parked at drop + 2000 ms
SleepUntilProofTests.swift:37: error: ... testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep : XCTAssertEqual failed: ("Optional(1700000011000)") is not equal to ("Optional(1700000010000)") - park registered at deadline + 1000 ms
SleepUntilProofTests.swift:43: error: ... XCTAssertTrue failed - the load retry did not run at its deadline
```
Park fixed, backoff deadline captured INSIDE the Task (`let until = clock.nowMs() + delay; sleep(untilMs: until)`):
```
SleepUntilProofTests.swift:62: error: ... testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask : XCTAssertTrue failed - no reconnect at drop + 1000 ms; backoff timer parked at drop + 2000 ms
	 Executed 2 tests, with 1 failure (0 unexpected) in 5.070 (5.070) seconds
```
Fix (park + endOfLink capture):
```
Test Case '-[MeshKitTests.SleepUntilProofTests testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask]' passed (0.007 seconds).
Test Case '-[MeshKitTests.SleepUntilProofTests testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep]' passed (0.004 seconds).
	 Executed 2 tests, with 0 failures (0 unexpected) in 0.011 (0.011) seconds
```
Soak: 50 runs per bundle, one `xcrun xctest` per run of the 4 tests, fixed and control in parallel, load 4.68 to 71.08 (others' jobs). Bundles: `.build-soak-fixed`, `.build-soak-ctrl`.
```
== fixed
  50 DeliveryPersistenceTests.testUnreadableStoreIsNeverOverwrittenAndTheLoadIsRetried passed
  50 SessionRestartHoldTests.testATimedHoldEndsWhenTheSessionLeavesReadyButAnUntimedOneStays passed
  50 SleepUntilProofTests.testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask passed
  50 SleepUntilProofTests.testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep passed
== ctrl
  50 DeliveryPersistenceTests.testUnreadableStoreIsNeverOverwrittenAndTheLoadIsRetried passed
  50 SessionRestartHoldTests.testATimedHoldEndsWhenTheSessionLeavesReadyButAnUntimedOneStays passed
  50 SleepUntilProofTests.testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask failed
  50 SleepUntilProofTests.testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep failed
```
Full gate `tools/check.sh` (fixed code, waits removed, HEAD a2dce3a + the uncommitted diff): **ALL CHECKS PASSED**, run 15:50-15:58, load 3.9 to 6.7:
```
PASS  swift build, 0 warnings
PASS  swift test x3   (last: Executed 1804 tests, with 1 test skipped and 0 failures (0 unexpected) in 142.146 (142.239) seconds)
PASS  iOS Simulator build, 0 warnings in Sources/
PASS  xcodegen output reproducible
PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
PASS  Python unit tests: Ran 294 tests in 0.083s
PASS  field report tests: Ran 33 tests in 0.015s
PASS  secret scan
ALL CHECKS PASSED
```

## Other read-then-sleep sites (not changed)
Class A, deadline already absolute and re-read in the Task (same micro-window as park; mechanical swap to `sleep(untilMs: deadline)`):
- Session.swift probe timer (HEAD :873, `due - clock.nowMs()`), probe answer timer (HEAD :909)
- DeliveryEngine.swift :922 `sendUntilExpiry` (`expiresAtMs - clock.nowMs()`)
- NodeConfigExecutor.swift :985 discard cutoff (`max(1, deadline - nowMs())`; keep the ≥1 if it matters), :1853 waiter expiry, :1674-1676 hold timer
- meshctl CLISendTextCommand.swift :172 ack window (`waitAckMs - (nowMs() - sentAtMs)`, i.e. until `sentAtMs + waitAckMs`)

Class B, relative delay armed in a Task of its own (the backoff pattern: the delay counts from registration, not from the state change). These need the deadline captured at arming:
- Session.swift HEAD :1279-1282 `armUnansweredExpiry` (the delay is computed from an absolute `sentAtMs + expiry`, then slept relatively in a Task: the clearest candidate)
- Plain relative timers, where "from registration" may be the intended meaning: Session handshake timeout (:679), heartbeat (:798), slot-wait timeout (:1399); LocationSourceSelector :146; BLETransport :283, :655; DiagnosticLog :385, :467; SimulatedNode :492; BLECentral :215.

## Decisions / for the user
- The production change needs Natan's go. The hub proposes landing it in 4c-3. Recommendation: land park + backoff, plus the class A swaps and `armUnansweredExpiry` in the same change, each with a proof test like the ones here. Keep the test-side waits: the soak cannot show they are redundant, and the Persistence one guards something else.
- One pattern, not two (recommended): "fix the absolute deadline in the arming actor turn, then `sleep(untilMs:)`" at every timer site (class A = swap only, class B = also move the capture), optionally removing `sleep(forMs:)` from timer code. Do it as part of 4c-3 (the hub schedules it), not in this throwaway chat.
- Reversal: delete the worktree and branch (`git worktree remove --force .claude/worktrees/lora-4c-sleep-until-proof && git branch -D lora-4c-sleep-until-proof`).

## Not verified
- A full-suite soak with the waits removed, fixed vs control (where the original flakes appeared). It could show whether the control fails there; it was not run.
- No code review of this diff.

## Next
Hub/Natan decide whether to land it (4c-3). If so: a fresh Opus implementer applies the change to the 4c-3 branch with the proof tests and ManualClock hooks, then an Opus high review.

## Full-suite soak, fixed vs control (Natan's go via hub, 16:14)
18 full suites, `xcrun xctest` on `.build-soak-fixed` / `.build-soak-ctrl`: 3 rounds x (3 fixed + 3 ctrl) in parallel, 8 perl spinners per round. Load was 12.3 to 13.6, below the 35 to 50 target (8 spinners were not enough). Logs, script and summary: `.build-orch/archive/sleep-until-proof/proof-logs-sleep-until/ (gitignored, main checkout only)fullsoak/` (`summary.txt`).
```
fixed: 9 suites, 1805 tests each; 8 x 0 failures, 1 x 1 failure
  SimulatedCrewAttachTests.swift:113 testASecondSessionOnTheSameMockTransportDoesNotHandshake (XCTAssertFalse failed)
ctrl:  9 suites; every suite has the 2 expected SleepUntilProofTests failures (3 assertion lines); beyond those:
  2 x SimulatedCrewAttachTests.swift:113 (same as fixed)
  1 x IntegrationScenarioTests.swift:486 testThirtyTextsPaceThroughASmallNodeQueueInOrder ("4" is not equal to "3")
Reruns at low load: all 3 distinct failures pass (Executed 1 test, with 0 failures).
SessionRestartHoldTests.testATimedHold...UntimedOneStays and DeliveryPersistenceTests.testUnreadableStore...: 0 failures in both arms.
```
Verdict: no evidence for dropping the test-side waits. The two de-waited tests never failed, not even on the old code, so the soak cannot separate the arms. Keep the waits; the fix stands on the deterministic proof tests. The SimulatedCrewAttach and IntegrationScenario flakes are outside this change (they occur in both arms, or are unrelated to these timers). (The rerun lines print `load={`: an awk bug in my script, cosmetic.)
