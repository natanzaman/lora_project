# Handoff: lora hub, Phase 4 wrap-up chat 2 (2026-10-16)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa nodes; festy pins it to a tag. Phase 4 (field reliability) makes delivery and receipts hold up in the field; 4c fixes the receipt path found on the bench.
- This hub merges the finished pieces, keeps the gate green, and gets 0.3.0 tagged (it carries 4c and Fable-40 P1) so festy can bump to it.
- Steering rule (Natan): wrap up and clean up existing work, add only real bugs; new ideas become separate initiatives.
- Full picture: CLAUDE.md (repo), plan.md (roadmap and Progress), decisions.md (why each choice), festy_app/docs/mesh-integration-plan.md.

## Commits and tree
- main 4177a7e, nothing pushed, no tag. Tree clean except this file, which is uncommitted.
  - 4177a7e Merge `claude/lora-fable40-p1-additive-c40994`: Fable-40 Phase 1 (conflicts resolved per an Opus review)
  - 7e3ba39 Docs: 4c bench results (R1 to R5), hub handoff, P4-18 receipt default want_ack on, AL1 airtime-level log
  - 22d9d70 Merge `lora-ensureloaded-stale-load`
  - 53cce45 Merge `lora-4c-flake-root-cause` (it replaces the flake-hardening branch)
- The `proto/meshtastic` submodule is deinitialised and `.git/modules/proto/meshtastic` is removed in the main checkout; P1 vendors the protos. Older worktrees still have it.
- The `lora-merge-verify` worktree and branch are removed. The untracked duplicate briefs in main (phase4c-flake-hardening, fable40-*) were checked identical to their branch copies, then deleted.

## Checks (tools/check.sh, full gate, about 8 min a run)
- 22d9d70: ALL CHECKS PASSED (swift build 0 warnings, swift test x3, iOS Simulator builds 0 warnings, xcodegen reproducible, Python vectors 1224 cases, Python unit 294, field report 33, secret scan; festy SKIP).
- 7e3ba39 (staged tree): ALL CHECKS PASSED (same lines).
- 4177a7e (staged merge): ALL CHECKS PASSED (same, field report 34 tests).

## What changed
- decisions.md:
  - P4-18 (Phase 4c section): want_ack default ON, with the burst cost and "festival load UNTESTED" caveat.
  - AL1 (Deferred findings): log airtime level changes in the phone log, for a later phase.
- P1 conflict resolution:
  - DeliveryExpiryTests and DeliveryReceiptEventsTests: main's side.
  - DeliveryTestSupport: both sides.
  - DeliveryReceiptChecklistTests:211 and DeliveryReadReceiptTests:248: upgraded to exact `parked(at:)` waits (the review's optional edits).
  - Review: code-reviewer, Opus medium, 48k tokens. Verdict: no helper dropped, nothing calls a missing helper.

## Decisions (Natan, this chat)
- "wait for timed bench run to end. then merge to main." Done after the bench reported.
- On P1: "in-short, what are the diffs? please run a quick opus review on the conflicts. please use the optimal path found from the review". Done. Reverse: `git revert -m 1 4177a7e`.
- "yes, on. and make note for untested festial load" (receipt default). Recorded as P4-18; 4c-3 implements it. Reverse: default off in 4c-3.
- "yes please" (commit the bench docs). Done in 7e3ba39.
- Bench session relayed Natan's yes on AL1, for a later phase, not 4c-3.
- Process (2026-10-16), now in ~/.claude/CLAUDE.md: "project hub stays one session across the plan, unless directed otherwise. so hubs -> clear or compact (depending on what is better - model should help make an informed decision and tell user which to do and a simple "why"). non hubs -> these stay "prefer new session to compacting", unless the existing session is required/necessary. (but also, we should make a strong note somewhere to test and compare this too). add short but very helpful and informative "purpose" section to any handoff." The test log is memory note context-switch-comparison. This hub is cleared at about 213k (the first entry to log).
- Open, not decided: Natan asked whether non-hub sessions should also `/clear` instead of starting a new session; the hub recommended `/clear` as the default for all sessions, with a new session only for unattended work or a model/effort/worktree change. Natan forked this chat (local_4c0ee412) to continue that topic there.

## Sessions
- 4c bench (local_289ffc3a, chats 2 to 4 = local_a59de698, local_73ab7e18, local_de3dbe44): DONE.
  - F1 PASS, F2 PASS, B5 PASS; B10 PASS for one run; B1 not exercised; no B15+ findings.
  - Handoff: docs/handoff-2026-10-15-phase4c-bench.md.
  - The phone (Jewsy) still runs the app with the `-ReceiptWantAck 1` Debug knob.
- 4c-3 (local_283a06d6-2099-4331-acea-e9ae8fd00677, started by this hub, reports to local_257350c5):
  - Chat 1 committed b1d068b on branch `lora-4c3-receipt-default-timers`, gate green: want_ack default, sleep(untilMs:) timer fix, N71 fix; N72 deferred again.
  - Chat 2 (local_133783aa) ran the exit review and reported DONE to this hub (section below). Both chats are idle.
- fable-40 hub local_b654b821: archived. P1 session local_1508ce18: merged, can be archived on Natan's yes.

## 4c-3 reported DONE (chat 2 local_133783aa, 2026-10-16)
- Branch `lora-4c3-receipt-default-timers`: b1d068b (chat 1) + 5aab36c (chat 2, exit-review fixes). Handoff `docs/handoff-2026-10-16-phase4c-3.md` in worktree `.claude/worktrees/lora-4c3-receipt-default-timers`.
- Its gate: ALL CHECKS PASSED (tests 1875/1874/1874, 0 failures, 0 warnings, 1224 vectors, 294 Python, secret scan clean).
- Exit review (Opus high): F1, a contract-breaking race (a refusal during flushChunk's gate query let a chunk be written inside the hold-off), plus M1 to M5. All six fixed with failing-first tests; the fix re-check (Opus medium) confirms them. The same race in the dev-only sendRepeat (off by default) is deferred as N74. plan.md and decisions.md are updated on the branch.
- Not merged, tagged or pushed. Its worktree is clean except an untracked .venv symlink (so removing that worktree later needs `--force`).
- Hub check: the branch already contains main 4177a7e and `git merge-tree` shows no conflicts.

## Next hub chat
1. The hub stays session local_257350c5 (cleared or compacted, not replaced), so 4c-3 and its chat 2 (local_133783aa) already report here; no redirect needed.
2. 4c-3 has reported (section above). Merge it now:
   - Check its diff and handoff; keep the untracked sleep-until handoff in worktree lora-4c-sleep-until-proof until 4c-3 is merged.
   - `git merge --no-ff` its branch into main, run the gate, commit.
3. Tag 0.3.0 (P4-16; carries P1, F40-1) and push, on Natan's go only.
4. Then clean up, on Natan's yes: worktrees lora-4c-flake-hardening, lora-4c-flake-root-cause, lora-ensureloaded-stale-load, lora-4c-sleep-until-proof, the fable-40 P1 worktree and the 4c-3 worktree, plus their branches; archive the done sessions.
5. After 0.3.0: Fable-40 Phase 2 needs the post-Phase-4 Fable review and the hub's rewrite of plan section 4 (P1 handoff line 12). Festy follow-ups are listed in the P1 handoff line 11, for a festy phase.

## Deferred (not Phase 4)
- B14 background reconnect (own initiative; FR1 goes with it), FR2 single-reader stream, T1 wait-by-time helpers, AL1 airtime-level log, N72 (per 4c-3).
- Multi-crew brainstorm: no decision, three questions open.
- Natan's rule: wrap up and clean up existing work; add only real bugs; new ideas become separate initiatives.

## Not verified
- B14 cause; B10 cause (one loss in three force-quit runs); B1 probe on hardware; festival load for want_ack.
- 4c-3's diff and handoff: the hub has read only its reports so far (step 2 reads them before merging).
