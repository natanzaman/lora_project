# Handoff: Phase 4c-3 chat 1 (build; exit review is chat 2)

- Commit: the commit that adds this file ("Phase 4c-3 chat 1: ..."), on branch `lora-4c3-receipt-default-timers` (worktree `.claude/worktrees/lora-4c3-receipt-default-timers`, cut from main 4177a7e). Working tree clean except the untracked symlink `tools/ref_python/.venv` (to main's venv, for check.sh; never commit it). Not merged, not tagged, not pushed.
- Brief: `docs/briefs/phase4c-3.md` (items A, B, C).

## Gate
`tools/check.sh` on the staged tree (HEAD 4177a7e + this change), ALL CHECKS PASSED:
```
PASS  swift build, 0 warnings
PASS  swift test x3   (run 1: Executed 1869 tests, with 2 tests skipped and 0 failures; runs 2 and 3: 1868, 0 failures)
PASS  iOS Simulator build, 0 warnings in Sources/
PASS  xcodegen output reproducible
PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
PASS  Python unit tests: Ran 294 tests in 0.083s
PASS  field report tests: Ran 34 tests in 0.019s
PASS  secret scan
```
After the gate only this handoff's gate/commit lines changed; `tools/check_secrets.py` was re-run on it.

## What changed
- **S3 / P4-18 (item A):** `DeliveryConfig.receiptWantAck` defaults to `true`. spec 11 Receipts now says `want_ack = true` and adds a caveat: R3a measured 8 of 20 envelopes ending `MAX_RETRANSMIT`, 6 of them wasted, and festival load is UNTESTED. The section 11 preamble and the Draft 9 status history were updated to match. `docs/festy-integration.md` gets the same caveat. meshctl `CLIReceiptKnobs.wantAck` is now `Bool?`, with new `--receipt-no-want-ack`; giving both flags is a usage error. No Python or vector change: section 11 has no vectors, and the Python reference does not model `want_ack`.
- **Spec adversary** (Opus high, scoped to the Receipts paragraph): 4 minor findings, all applied to the spec by the orchestrator.
  - A1: the preamble said UNVERIFIED while the paragraph cites a bench.
  - A2: a receiving client MUST process either `want_ack` value alike; a sender MAY send `false` for any envelope.
  - A3: a `Routing` reply never ends the 15 s wait. This matches the engine (`.heardOnMesh`/`.failed` return without removing).
  - A4: internal labels dropped; the bench is described plainly.
  - 19 cases (none fit vectors). 16 checklist properties R1 to R16, in `.build-orch/spec-adversary-4c3/` (gitignored; not yet mapped to tests).
- **T2 timer fix (item B):**
  - `MeshClock.sleep(untilMs:)`, with a protocol-extension default.
  - Used at `DeliveryEngine.park`. The Session backoff deadline is captured in `endOfLink()`; `nextReconnectAtMs`.
  - Class A sites: Session probe timer and probe answer timer; `DeliveryEngine.sendUntilExpiry`; NodeConfigExecutor discard cutoff (`max(deadline, now + 1)`), watcher expiry and hold timer; meshctl `CLISendTextCommand` ack window.
  - `Session.armUnansweredExpiry`.
  - `ManualClock`: `sleep(untilMs:)`, `beforeNextSleep`, `jumpAtFirstTouch`, `jumpBeforeEachSleep`, `waitForSleeper(after:)`.
  - New `Tests/MeshKitTests/Support/SleepUntilProofTests.swift` (8 tests). The implementer checked each one fails on the old sources: park :37/:43, backoff :62, unanswered :91, probe :133/:142, send expiry :167, watcher :186, hold :208.
- **N71 (item C):** the receipts send is a cancellable child task, and `restore` cancels it when the hold-off starts. A cancelled send keeps its entries pending without the 5 s block. The flush loop keeps `flushAllAfterHoldOff` if a hold-off started during the write; this guard is defensive and untested. Test: `DeliveryReceiptRefusalTests.testAChunkWaitingForASlotWhenTheFirstIsRefusedIsNotWrittenInsideTheHoldOff` (failed at :487/:496/:498/:504 before the fix). Fake sender gains `setSlotWait(afterWrites:)`.
- **N72:** deferred again, with its reason in `decisions.md`. Fixing it needs a new public `PacketSender` signal.
- **N74:** new deferred minor. The development-only receipt repeat can still be written inside a hold-off.
- `decisions.md`: T2, N71 and P4-18 are marked done in 4c-3; N72 has its deferral reason; N74 is added. `plan.md` is NOT updated yet; chat 2 does it after the exit review.

## Decisions made (orchestrator)
- **N72 deferred, not fixed.** Reverse: add a link-generation signal to `PacketSender` and end the connection only on a real link loss.
- **The 1 ms floor on the discard cutoff is kept as `max(deadline, now + 1)`.** Reverse: use a plain `sleep(untilMs: deadline)`.
- **meshctl `--receipt-want-ack` is kept as an explicit "on" flag, alongside the new `--receipt-no-want-ack`.** Reverse: drop the old flag.
- **The test-side waits in `SessionRestartHoldTests` and `DeliveryPersistenceTests` are kept**, as the proof recommended.

## Subagents
- `meshkit-spec-adversary`, Opus high: 46k tokens. All 4 findings are real minor wording issues, all applied.
- `meshkit-implementer`, Opus high (per P4-17, which puts 4c implementers on Opus): 201k tokens, 79 tool uses. Its full suite: `Executed 1869 tests, with 2 tests skipped and 0 failures`.
- Implementer open notes, for chat 2 to triage:
  - (3) N74.
  - (4) The burst spacing in `CLISendTextCommand.swift:403` is a relative timer and was not in the list; it was left alone.
  - (5) `restore` puts a restored entry after pending entries of the same age; spec 11's "oldest first" does not decide ties.
  - The brief told it to run `check.sh --quick`, but its own rules forbid that. It did not run it; the orchestrator ran the gate.

## Not verified
- Everything on air: `want_ack` receipts at festival load, and the timers on a real phone.
- The adversary checklist R1 to R16 is not mapped to tests.
- No exit review yet.

## Next chat (4c-3 chat 2): scope and preconditions
In this worktree:
1. Run the `meshkit-code-reviewer` exit review (Opus, effort high) on `git diff 4177a7e HEAD -- Sources Tests`. Leave out spec and docs unless a finding needs them. The brief is `docs/briefs/phase4c-3.md`.
2. Triage every finding.
3. Fixes go to `meshkit-implementer`, with a regression test each. A contract-breaking fix gets a fix re-check.
4. Triage the implementer's open notes 4 and 5 (above).
5. Run `tools/check.sh`.
6. Update the `plan.md` Progress log and status row, and `decisions.md`.
7. Commit with explicit `git add`.
8. Write the final handoff in the repo CLAUDE.md format.
9. Send ONE SendMessage to the lora hub (`local_257350c5-88a4-4ace-b175-6f245b315498`) with the branch, the commit and the handoff path.

Do not merge, tag or push: the hub does that.
