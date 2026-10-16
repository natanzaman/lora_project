# Handoff report: Phase 4c-3 (receipt want_ack default, sleep(untilMs:) timer fix, N71), chats 1 and 2

- Commit(s): b1d068b "Phase 4c-3 chat 1: receipt want_ack default on (S3), sleep(untilMs:) timer fix (T2), N71"; the chat 2 commit (adds this file) "Phase 4c-3 chat 2: exit review fixes (F1 hold-off after gate query, M1 to M5)". Branch `lora-4c3-receipt-default-timers` (worktree `.claude/worktrees/lora-4c3-receipt-default-timers`, cut from main 4177a7e). Working tree clean? yes, except the untracked symlink `tools/ref_python/.venv` (never commit it). Not merged, not tagged, not pushed.
- Gate: `tools/check.sh` on the staged tree (HEAD b1d068b + chat 2 fixes), ALL CHECKS PASSED:
  ```
  PASS  swift build, 0 warnings
  PASS  swift test x3   (run 1: Executed 1875 tests, with 2 tests skipped and 0 failures; runs 2 and 3: 1874, 0 failures)
  PASS  iOS Simulator build, 0 warnings in Sources/
  PASS  xcodegen output reproducible
  PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
  PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
  PASS  Python unit tests: Ran 294 tests in 0.084s
  PASS  field report tests: Ran 34 tests in 0.017s
  PASS  secret scan
  SKIP  festy_app untouched (dropped 2026-10-14)
  ALL CHECKS PASSED
  ```
  After the gate only `plan.md`, `decisions.md` and this handoff changed (docs); `tools/check_secrets.py` was re-run on the staged tree: passed.
- What changed:
  - Chat 1 (b1d068b; details in `docs/handoff-2026-10-16-phase4c-3-chat1.md`): `DeliveryConfig.receiptWantAck` defaults to true (P4-18) and spec 11 Receipts says so, with the festival-load caveat; meshctl `--receipt-no-want-ack`; `MeshClock.sleep(untilMs:)` (protocol default) at `park`, the Session backoff (deadline captured in `endOfLink()`), the class A timer sites and `Session.armUnansweredExpiry`; N71 (the receipts send is a cancellable child task that `restore` cancels); 8 proof tests.
  - F1 (`DeliveryEngine.flushChunk`): the hold-off is re-checked right after the gate query, so a refusal handled during that query no longer lets the chunk be sealed and written inside the hold-off. Test `testAChunkWhoseGateQueryIsPendingWhenTheFirstIsRefusedIsNotWrittenInsideTheHoldOff` (failed on b1d068b at :536 "2 is not equal to 1").
  - M1 (`sendReceiptsCancellably`): the in-flight handle is cleared only if it is still this send. Test `testARefusalCancelsTheSendOfAFlushStartedWhileTheOldFlushWasStopping` (failed at :581).
  - M2 (meshctl `CLIArguments.swift`): `--receipt-want-ack` alone no longer prints the bench-knob warning; help text says so. Test `testReceiptWantAckAloneDoesNotWarnButOtherReceiptKnobsDo` in `CLISendBurstTests` (failed at :524).
  - M3 (test support `ManualClock`): an already-due `sleep(forMs:)` / `sleep(untilMs:)` returns before the hooks run, so it no longer uses up a `beforeNextSleep` hook or a jump. Test `testASleepThatIsAlreadyDueLeavesTheHooksForTheNextRealSleep` (failed at :263 to :265). Side effect: an already-due `ManualClock.sleep(untilMs:)` in a cancelled task returns instead of throwing, as `SystemClock` does.
  - M4 (`MeshClock` default `sleep(untilMs:)`): compares before subtracting; no overflow trap for a deadline near `Int64.min`. Test `testALegacyClocksDefaultSleepUntilReturnsAtOnceForTheEarliestDeadline` (old code: signal 5 trap).
  - M5: the N71 test body is a helper; sibling test `testAChunkCancelledByAShortHoldOffGoesOutAtItsEndNotAfterTheRetryBlock` (2 s hold-off, jitter 0) shows a cancelled send sets no 5 s block (failed at :517 with the block forced in).
  - Briefs: `docs/briefs/phase4c-3-exit-review.md`, `docs/briefs/phase4c-3-fixes.md`. `plan.md` status row + one 4c-3 Progress entry; `decisions.md` T2, N71, N74, P4-18 updated.
- Decisions I made (that the user should know about):
  - The fix re-check's `sendRepeat` race (the F1 gap for the development-only repeat) is folded into N74 and deferred, not fixed: the knob is off by default and Natan's rule is "only real bugs". Reverse: hold-off guard after the gate query in `sendRepeat` and send through `sendReceiptsCancellably`.
  - Implementer note 4 (meshctl `--every` burst spacing is a T2-pattern relative timer) left as is, recorded under T2: microseconds on `SystemClock`, does not accumulate; the fix needs an absolute form of `CLIRace.run`. Reverse: add that form and use it.
  - Implementer note 5 (`restore` puts a restored entry after same-age pending entries): not a bug; spec 11 "oldest first" sets no tie order and the hold-off end flushes everything at once. No change.
  - M4 only in the protocol default; the `SystemClock.sleep(forMs:)` nanosecond multiplication overflow (beyond about 1.8e13 ms) is pre-existing and unreachable, rejected.
  - Chat 1's decisions stand (N72 deferred again, the discard cutoff's 1 ms floor kept as `max(deadline, now + 1)`, `--receipt-want-ack` kept beside `--receipt-no-want-ack`, the test-side waits kept); see the chat 1 handoff.
- Decisions needed from the user: none for 4c-3. The hub's merge, tag `0.3.0` and push wait on Natan's go.
- Contradictions with docs/plan/spec: CLAUDE.md says the orchestrator runs on Sonnet and implementers on Sonnet outside `Crew/`; this phase ran the orchestrator and implementers on Opus per the kickoff and P4-17. No spec contradiction.
- Exit review:

  | finding | severity | reviewer and model | verdict | fixed? |
  | --- | --- | --- | --- | --- |
  | F1 refusal during `flushChunk`'s gate query, chunk written inside the hold-off | contract-breaking (narrow race) | meshkit-code-reviewer, Opus 5.5 high | confirmed (orchestrator read the code) | yes, the chat 2 commit (adds this file); fix re-check (Opus medium): fixed |
  | M1 unconditional handle clear with overlapping flushes | minor | same | confirmed | yes, the chat 2 commit (adds this file); re-check: fixed |
  | M2 `--receipt-want-ack` alone still warns | minor | same | confirmed | yes, the chat 2 commit (adds this file) |
  | M3 `ManualClock` zero sleep uses up hooks | minor (test support) | same | confirmed | yes, the chat 2 commit (adds this file) |
  | M4 default `sleep(untilMs:)` overflow near `Int64.min`; `SystemClock` multiply overflow | minor | same | confirmed for the default; `SystemClock` part rejected (pre-existing, unreachable) | default yes, the chat 2 commit (adds this file) |
  | M5 N71 test cannot see a wrongly set 5 s block | minor (coverage) | same | confirmed | yes, the chat 2 commit (adds this file) (sibling test) |
  | `sendRepeat` has the F1 race and is not cancellable | bug (dev-only knob) | meshkit-code-reviewer fix re-check, Opus 5.5 medium | confirmed, deferred into N74 | no (deferred) |
  | Note 4: `--every` burst spacing is a T2 site | minor | implementer note; reviewer verdict | confirmed minor, left as is (T2) | no |
  | Note 5: restore tie order | not a bug | implementer note; reviewer verdict | rejected: spec sets no tie order | n/a |
  | Re-check side note: older of two overlapping sends not cancellable through the handle | minor | fix re-check | rejected: only in the start-during-stop window, and stop's cancellation reaches it | n/a |

- Subagents (this chat):
  - meshkit-code-reviewer, Opus 5.5 high (ran on Opus 5.5, it says): 147k tokens, 20 tool uses, ran no tests (cold build folder). 1 real narrow race (F1) plus 5 minor; all real; no noise.
  - meshkit-implementer, Opus 5.5 high (per P4-17; F1 is contract-breaking): 121k tokens, 55 tool uses; all 6 fixes with tests that fail on the old code; full suite 1875 tests, 0 failures. It saw `testOnlyTheFirstRefusalOfAnEnvelopeCounts` fail once (:182, "0 is not equal to 1") and pass on rerun: a pre-existing test that reads after `settle()`; not changed, see UNVERIFIED.
  - meshkit-code-reviewer fix re-check, Opus 5.5 medium: 25k tokens, 5 tool uses: F1 and M1 fixed; found the `sendRepeat` race (deferred into N74).
  - Chat 1: spec adversary (Opus high, 46k), implementer (Opus high, 201k).
  - Cost (`agent_usage.py --session`): chat 1 12.5M weighted (orchestrator Opus 5.9M, average context 157k; implementer 5.9M; adversary 0.7M); chat 2 about 8M (orchestrator Opus 3.6M, average context 135k; implementer 2.5M; reviewer and re-check 1.7M). One gate run per chat, no gate-fail loops.
- UNVERIFIED:
  - Everything on air: `want_ack` receipts at festival load, the timers on a real phone, the hold-off fixes against real firmware refusals.
  - The spec adversary checklist R1 to R16 (`.build-orch/spec-adversary-4c3/`, gitignored) is not mapped to tests.
  - `testOnlyTheFirstRefusalOfAnEnvelopeCounts` one-off failure in the implementer's run: not reproduced (the gate's 3 runs passed it).
  - No test for the NodeConfigExecutor discard cutoff or the meshctl ack window (T2); the flush loop guard that keeps `flushAllAfterHoldOff` is covered only through the F1 test.
  - No Cursor `meshkit-cross-reviewer` run yet.
- Deferred findings added to decisions.md: no new ids; N74 extended (the `sendRepeat` gate-query race); T2 records note 4.
- Next chat: the lora hub merges `lora-4c3-receipt-default-timers` (b1d068b and the chat 2 commit (adds this file) on top of 4177a7e) into main, runs the gate on main, then on Natan's go tags `0.3.0` and pushes; festy bumps `exactVersion` in its own phase. Optionally a Cursor `meshkit-cross-reviewer` run over `git diff 4177a7e the chat 2 commit (adds this file) -- Sources Tests` with `docs/briefs/phase4c-3-exit-review.md`. Out of scope: AL1, B14, FR1, FR2, T1, N72, N74.
