# Handoff: 4c flake hardening, final (chat 3)

- Worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-4c-flake-hardening`, branch `lora-4c-flake-hardening`, HEAD = main `efedf11`. **No commits** (none asked for). Dirty: 12 modified test files (`git diff --stat`: 12 files changed, 173 insertions(+), 43 deletions(-)). Untracked: the brief, the chat 1, chat 2 and this handoff, and `tools/ref_python/.venv` (never commit it, nor `.build*`).
- Nothing in Sources/, App/ or spec/ changed.
- Earlier chats: `docs/handoff-2026-10-15-flake-hardening-chat1.md`, `docs/handoff-2026-10-15-flake-hardening-chat2.md`. Brief: `docs/briefs/phase4c-flake-hardening.md`.

## Done criteria: all met
1. Seven brief tests, 50 in a row under load (alongside soak 3 and 16 CPU spinners, load ~40-68): `ALL 50 GREEN` (`.build-orch2/flake-scripts/seven2.txt`).
2. `CHECK_TEST_RUNS=10 tools/check.sh` through the verifier: `ALL CHECKS PASSED`, EXIT=0, all 10 runs `0 failures` (run 1: 1803 tests incl. the sweep, runs 2-10: 1802; 1 skipped each).
3. Opus high review (meshkit-code-reviewer brief, Opus high): "no test checks less". Fix re-check (Opus medium) of the chat 3 edits: nothing serious; its one minor was fixed.
4. Final `tools/check.sh` (copied):
```
PASS  swift build, 0 warnings
PASS  swift test x3
PASS  iOS Simulator build, 0 warnings in Sources/
PASS  xcodegen output reproducible
PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
PASS  Python unit tests: Ran 294 tests in 0.078s
PASS  field report tests: Ran 33 tests in 0.014s
PASS  secret scan
SKIP  festy_app untouched (dropped 2026-10-14)
ALL CHECKS PASSED
```

## Soaks (full suite, `.build-orch2`, built with `-warnings-as-errors`)
- Soak 2 (chat 2 diff), 6 suites x 3 rounds, load 35-36: 17/18 green. r3-6 failed two tests outside the seven:
  - `DeliveryPersistenceTests.swift:242 testUnreadableStoreIsNeverOverwrittenAndTheLoadIsRetried`: `("2") is less than ("3")`
  - `IntegrationSoakTests.swift:209-211 testSoakBlackoutWindowDoesNotStrandAnything`: 0 of 10 delivered, in 0.044 s
- Soak 3 (chat 3 diff), 6 x 3, load 40-68: 18/18 `Executed 1803 tests, with 1 test skipped and 0 failures`.
- The two fixed tests alone, 100 runs at load ~35: 0 failures.
- Logs: scratchpad `/private/tmp/claude-501/-Users-natanzamanzadeh-Documents-claude/01c8c422-9355-415c-8eed-c4ba4b5046da/scratchpad/` (`soak3.txt`, `soak3/`, `check10.txt`, `check-final.txt`), chat 2's soak 2 under `.../c5634269-.../scratchpad/soak2*`.

## What changed in chat 3 (on top of chat 2's list)
1. `DeliveryPersistenceTests.testUnreadableStore…`: after `startEngine`, `h.parked(at: now + sendErrorRetryDelayMs)`. The attempt loop's own failed load must finish (and clear `loadTask`) before the test's send and inbound, otherwise they can join that load and the failed loads are not one per call. Assertion unchanged (`>= 3`; it is now deterministically 4).
2. `IntegrationSoakTests.testSoakBlackoutWindowDoesNotStrandAnything`: runs under `IntegrationSerialExecutor.run` with `IntegrationMesh.make(seed: 5)` and shuts the mesh down on both paths, like the seeded soaks. The fingerprint quiesce could call the mesh quiet before the attempt loops re-parked, after which `advance(until:)` jumped the clock 900 s with no events. Assertions unchanged. The reviewer found no production stranding path.
3. Review minors: `CLIProcess.drain` now XCTFails if the pipes are not at EOF 10 s after exit. `expectExpiryExactly` asserts the first park and each re-park. `LocationSourceSelectorTests` uses `waitHandled()` at the four "nothing happened" spots that only had `settle()`, and keeps `settle()` after it where a handover timer would register from its own task.
- Left alone on purpose: the `AvailabilityFeed` retain cycle (`[unowned self]` could crash if the Rig drops first), the CLIBasicTests 100 ms sleeps, and the CLIEndToEnd elapsed upper bounds.

## Production follow-ups (not changed: out of scope, need the user's go)
1. **Relative-sleep park.** `DeliveryEngine.park` (`Sources/MeshKit/Delivery/DeliveryEngine.swift` ~1488/1496) and Session's reconnect backoff use a relative `clock.sleep(forMs:)` after reading the clock. If the clock moves in between, the timer fires late by the size of the move (microseconds on a real clock, a whole jump on ManualClock). Tests narrow the window but cannot close it. Proposed fix: `MeshClock.sleep(untilMs:)`.
2. **Stale failed load reused** (minor bug, found by the re-check). In `DeliveryEngine.ensureLoaded` (:493-501), only the caller that created `loadTask` clears it after a failure. A call that arrives after the load finished but before the creator resumes gets the stale `false` without reading the store, so `send` throws `storageFailed` or an inbound text is dropped (the peer retries, no data is lost). This breaks the doc's "a failed load is retried on the next call". Fix: clear `loadTask` inside the task body on failure. Test: with loads failing, a `handleInbound` right after a `send` that joined the loop's load must add its own failed load.
3. Optional, test-only: the Persistence assertion could be tightened from `>= 3` to `== 4` after a check that no other API loads on that path.

## Decisions (reversible by reverting the file)
- Condition and exact-park waits only; no margin widened, no asserted time moved.
- The blackout test moved onto the serial executor rather than getting a longer quiesce.

## Subagents
- code-reviewer as meshkit-code-reviewer, Opus high, ~112k tokens: no test checks less; 5 minors (1, 2 and 5 fixed, 3 left alone with the reason above, 4 = follow-up 1).
- code-reviewer fix re-check, Opus medium, ~54k tokens: fixes correct; minor A fixed; found follow-up 2.
- verifier as meshkit-verifier, Haiku, ~24k tokens: the 10-run gate soak, green.

## Not verified
- Behaviour after a rebase onto post-bench main. If the bench changes a Delivery, Session or CLI test, rebase and rerun the soak (brief).

## Next (lora hub)
- Merge after the 4c bench, on the user's go: 4c bench, then this branch, then fable-40 P1, then 4c-3, then tag 0.3.0. Commit with explicit paths (the 12 test files, plus the brief and the handoffs if wanted). Never commit `.venv` or `.build*`.
- Put follow-ups 1 and 2 to the user (production changes).
