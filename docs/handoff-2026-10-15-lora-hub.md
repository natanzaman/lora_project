# Handoff: lora hub, Phase 4 wrap-up (2026-10-15, after F4)

## Commits and tree
- main at `36fb0ee` (bench log: F4 close-out and B14), on top of `4a04cde` (4c chat 1 handoff correction), on `efedf11`. Nothing pushed, no tag.
- main tree: only untracked files that belong to other sessions: `docs/briefs/fable40-*.md` (fable-40 hub) and `docs/briefs/phase4c-flake-hardening.md` (byte-identical to the copy committed on the flake branch; delete main's copy right before merging, or git refuses the merge).
- This handoff file is uncommitted.

## Branches waiting to merge (Natan: "wait for timed bench run to end. then merge to main.")
| Branch | Commit | Contents | Status |
| --- | --- | --- | --- |
| `lora-4c-flake-hardening` | a2dce3a + 821ab3f | 12 test files; decisions T1 (wait-by-time helpers) and T2 (relative-sleep timers) | merge go given, after the bench |
| `lora-ensureloaded-stale-load` | 12b50df | DeliveryEngine: a failed load is retried by every later caller; regression test | merge go given, after the bench |
| `lora-4c-flake-root-cause` | 2205e94 (on 821ab3f) | test-only root-cause of 2 soak flakes (IntegrationScenario peak 4, SimulatedCrewAttach:113); decisions FR1, FR2 | merge go given (Natan: in place of the flake branch); tip now 56e7757 |
| `claude/lora-fable40-p1-additive-c40994` | 7c520e6+ | fable-40 Phase 1 | after the 4c fixes, before 4c-3; needs `git submodule deinit -f proto/meshtastic` per checkout first |
- Trial merges (`git merge-tree`): flake + ensureLoaded clean; root-cause + ensureLoaded clean.
- Not for merge: `lora-4c-sleep-until-proof` (proof only; remove after 4c-3 copies its SleepUntilProofTests).

## Checks run
- Gate on efedf11 by the hub (earlier): ALL CHECKS PASSED.
- Peer sessions report (not rerun by the hub): flake branch `CHECK_TEST_RUNS=10 tools/check.sh` ALL CHECKS PASSED 10/10; ensureLoaded branch tools/check.sh ALL CHECKS PASSED; root-cause branch check.sh ALL CHECKS PASSED, new tests 20/20; sleep(untilMs:) proof: control 50/50 fail, fixed 50/50 pass, load 4.7 to 71.
- The hub runs tools/check.sh itself on main after each merge.

## F4 (done, committed 36fb0ee)
- PASS. A 91 % to 49 % in 24.2 h (1.7 %/h, about 57 h from 100 %); B 101 % to 56 % in 24.9 h (1.8 %/h, about 55 h). Raw: `~/lora_hw_private/phase4b/f4end/`, `~/lora_hw_private/phase4b/jewsy-f4end/`.
- B14 (background reconnect gap): the phone died overnight (45 % at 23:27, 5 % charging at 12:38); about 5 h without a reconnect attempt before that stays unexplained. **Natan: not Phase 4; its own initiative later** (long-run locked-phone connection test).

## Decisions (Natan, 2026-10-15), word for word where quoted
- Go for the one-pattern timer fix in 4c-3: park, backoff deadline captured in endOfLink, the 7 class-A sites, armUnansweredExpiry; test-side waits stay (full soak could not separate fixed from control).
- "wait for ensureloaded stale fix to go in before doing 4c-3".
- "wait for timed bench run to end. then merge to main."
- Wrap up and clean up existing work; stop adding to it unless it is a real bug; new ideas become independent initiatives.
- Multi-crew brainstorm (shapes: switch, slots, carrier+key list, linked crews): no decision; the hub recommended stage 0 in festy now, slots after 0.3.0 as 0.4.0. Three questions open.

## Pending decisions for Natan (recommendation first)
1. Merge `lora-4c-flake-root-cause` too, after the bench (recommended: yes; it contains the flake branch, so merge it in place of the flake branch).
2. FR1 option P (production change for sends before the first QueueStatus): defer past 0.3.0 (recommended; wrap-up rule).

## Order from here
1. Natan charges A (wall) and B (Mac); says when full.
2. 4c bench R1 to R5 (`docs/briefs/phase4c-plan.md` section 6) as a new session, Opus high; before it starts, message any session that runs soaks.
3. After the bench (the hub merges; the flake session needs no message): message the fable-40 hub `local_b654b821-c396-4568-bdef-25bd8d7783c7`; merge root-cause (or flake), then ensureLoaded; gate.
4. Merge fable-40 P1 (submodule deinit first); gate.
5. 4c-3: S3 receipt default, N71/N72, the timer fix, bench fixes; gate; commit; tag 0.3.0 and push on Natan's go.
6. Post-Phase-4 Fable review, fable-40 Phase 2, final Fable review.

## Sessions
- Peer sessions done and idle: flake chats (`local_4ee0f32c-…`, `local_7dd54747-…`, `local_1f23cc1c-…`), proof `local_0d3a2c77-…`, ensureLoaded `local_6079e5de-…`. fable-40 hub `local_b654b821-…` waits for the bench end.

## Not verified
- B14 cause (timer suspended in background) is a hypothesis.
- Peer gate results above were not rerun by the hub.

## Next chat
- The hub stays one session (hub rule): compact here and continue from this file. Preconditions for the bench: both nodes full, no soak running.

## Update 18:05
- Trial merge root-cause (56e7757) + ensureLoaded (12b50df) onto main in worktree `lora-merge-verify` (c0777bf), no conflicts; gate running (log in the hub scratchpad). After the bench: merge the same two branches into main, gate, remove `lora-merge-verify`.
- Bench card task_81954c1c spawned (Opus high); it asks the hub for a go before R1.
- Bench session local_289ffc3a-60f1-4250-86c4-b3d520ea7000 asked for a go before R1; hub replied wait (gate running). **Send it "go" when the merge-verify gate ends.**
- 18:2x: merge-verify gate (c0777bf) ALL CHECKS PASSED (swift build 0 warnings; swift test x3; iOS sim; xcodegen; demo app; Python vectors 1224; unit 294; field report 33; secret scan). Bench sent "go". No soak or gate until the bench reports done.
