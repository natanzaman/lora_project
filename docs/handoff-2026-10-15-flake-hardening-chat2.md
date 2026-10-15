# Handoff: 4c flake hardening, chat 2 (stopped by the context hook at ~188k)

- Worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-4c-flake-hardening`, branch `lora-4c-flake-hardening` (from main `efedf11`). **No commits.** Dirty: 10 modified test files (below), untracked brief, chat 1 and chat 2 handoffs, `tools/ref_python/.venv` symlink (never commit it).
- Starter: lora hub `local_07236021-44dc-4b6a-af53-3201378db2b1`. The final handoff `docs/handoff-2026-10-15-flake-hardening.md` and the one SendMessage to the hub are still to do.
- Bench rule unchanged: pause soaks when the hub says a timed bench run starts.

## Checks run (copied)
- `swift build --build-tests --scratch-path .build-orch -Xswiftc -warnings-as-errors` with chat 1's 4 edits: `Build complete! (50.47s)`.
- After all chat 2 edits, `--scratch-path .build-orch2 -Xswiftc -warnings-as-errors`: `Build complete! (39.22s)`.
- Touched classes on `.build-orch2` (xctest per class): Expiry 9, ReadReceipt 32, ReceiptEvents 5, ReceiptChecklist 7, ReceiptBatching 11, SessionRestartHold 10, LocationSourceSelector 42: all `0 failures`.
- Soak 1, `.build-orch` (chat 1 edits + Location fix, without the Delivery fixes), 5 full suites in parallel, rounds 1 and 2: 10 of 10 `Executed 1803 tests, with 1 test skipped and 0 failures`. **Load was only 3.6 to 5**: full suites alone do not load the CPU. Round 3 was still running.
- Soak 1 round 3 (old `.build-orch`, no Delivery fixes), load 36.46: 4 of 5 green. `r3-4`: `DeliveryExpiryTests.swift:57: … testAQueuedTextExpiresAtExactlyTheAgeWhateverBlocksIt : the loop is not waiting for the expiry instant: next Optional(4999), now -1` plus `:62 not expired at exactly the age`. This is the gated 5 s poll re-parking late after the jump, which is the case that change 8 below (the re-park wait after each `wakeNext`) targets. It shows the old build fails under load. Whether `.build-orch2` fixes it is up to soak 2 and the next soak.
- Seven brief tests, 50 runs in a row on `.build-orch2`, run alongside soak 2 and 16 CPU spinners (load ~35): `ALL 50 GREEN`. Log: `.build-orch2/flake-scripts/seven1.txt`. **Done criterion 1 is met** for the current diff. Rerun it if the diff changes.
- Soak 2, `.build-orch2`, 6 full suites × 3 rounds at load ~26 to 36: still running at the handoff. Output went to `/private/tmp/claude-501/-Users-natanzamanzadeh-Documents-claude/c5634269-9b19-4315-9bff-06ebbb8b1bc8/scratchpad/soak2.txt` and its logs to `soak2/`. Read it if it is still there; otherwise rerun.

## Scripts (copies in `.build-orch2/flake-scripts/`; they are not tracked)
- `soak.sh K ROUNDS OUTDIR [filter]`: K parallel `xcrun xctest` runs of `$BUNDLE` (default `.build-orch`). Prints the summary and `error:` lines per run.
- `seven.sh N OUTFILE`: the seven brief tests N times in a row against `$BUNDLE` (default `.build-orch2`). Stops at the first failure.
- `spin.sh N SECONDS`: N `perl` busy loops that each exit after SECONDS. Use this for load, because a full suite alone is not CPU-heavy. The 32 orphaned `yes` processes from chat 1 were gone by 14:05. The auto-mode classifier refused my `pkill`, so do not plan on killing load you did not start.

## What changed (all test-only; nothing in Sources/, App/ or spec/)
1. Chat 1's 4 edits compile as written: CLIProcess reader threads, the Batching `eventually`, `ManualClock.hasSleeper/waitForSleeper(at:)`, and the SessionRestartHold backoff waits.
2. `Support/ManualClock.swift`: `hasSleeper(at:after:)` and `waitForSleeper(at:after:)` (sleeper id > `registrations` mark, which tells a fresh park from a stale one with the same deadline), plus `hasSleeper(after:)`.
3. `Delivery/DeliveryTestSupport.swift`: `DeliveryHarness.parked(at:after:)` asserts a park at exactly that deadline.
4. `Location/LocationSourceSelectorTests.swift`: `AvailabilityFeed` (an `AsyncStream(unfolding:)` over an inner stream that counts pulls; pulls > yielded means every value was handled) and `Rig.waitHandled()`. Used before the advance in the three rapid-flapping tests, replacing `settle()`. In `EndingUnavailable` the `waitForSleepers` result is now also asserted.
5. `DeliveryReceiptEventsTests.testNoSentEvent…`: exact parks at +3000 and at +`sendErrorRetryDelayMs`. Before, the second advance had no park wait at all.
6. `DeliveryReceiptChecklistTests.testP21…`: exact parks at +3000 and at +5000 in place of `parked()`.
7. `DeliveryReadReceiptTests.testAReadAdded…`: exact parks at t0+maxAge, taken after each markRead (one at a time), and the 10 min + 1 ms advance split into 10 min, then the park at t1+maxAge, then 1 ms. The asserted times are unchanged.
8. `DeliveryExpiryTests.expectExpiryExactly`: waits for a first park, then after each `wakeNext` waits for a re-park (`hasSleeper(after: mark)`) in place of 100 yields. Affects 7 callers.

## Decisions (reversible by reverting the file)
- Exact-deadline waits instead of yield counts. The fix waits for a condition and does not widen any margin.
- I did not change the CLI decode tests' `Task.sleep(100 ms)` (CLIBasicTests:289 and :398). MockNode's handshake replies may be async, so a correct wait condition needs more reading. Change them only if a soak flags them.
- I left alone the CLI elapsed-time upper bounds (< 5 s and < 10 s in CLIEndToEndTests). Widening them would check less.

## Production issue to report (not changed, out of scope)
- `DeliveryEngine.park` (Sources/MeshKit/Delivery/DeliveryEngine.swift:1488) and `Session`'s reconnect backoff both use a relative `clock.sleep(forMs:)`. If the clock moves between the read and the registration, the timer is late. Under a real clock that is microseconds; under ManualClock it is the size of the jump. Tests can narrow this window but cannot close it (for example, a sticky wake signal makes a stale park). The deterministic fix is `MeshClock.sleep(untilMs:)`, which is a production change and needs the user's go.

## Subagents
- None.

## Not verified
- Soak 2 result. The CLIProcess fix against CLIEndToEnd under real load. The full suite at load ≥ 30 with the Delivery fixes.

## Next chat (Opus, medium effort), same worktree
1. Read soak 2. Then run `spin.sh 16 1500 &` plus `BUNDLE=.build-orch2/... soak.sh 6 3 …` and fix any new cross-suite flake the same way (exact park or condition wait).
2. Done criteria 2 to 4: a `tools/check.sh` soak with `CHECK_TEST_RUNS=10` through meshkit-verifier, an Opus high meshkit-code-reviewer review of `git diff` (no test checks less), and a green `tools/check.sh`. Rerun the 50x seven if the diff changed.
3. Write `docs/handoff-2026-10-15-flake-hardening.md` and send one SendMessage to the hub.
