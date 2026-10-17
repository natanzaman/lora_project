# Handoff: lora hub chat 8, 2026-10-17 (2B merged; flake + F40-2B-6 in flight; then Fable review, docs, push, tag 0.4.0)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 reshapes the API and adds `MeshClient`; it ships as annotated tag `0.4.0`. This hub (local_257350c5, cleared, never replaced) merges and runs the waves; it is the one report recipient.
- Full to-tag plan: 2B's handoff `~/Library/Application Support/Claude/side-session-notes/local_257350c5-88a4-4ace-b175-6f245b315498/handoff-2026-10-17-fable40-2b-done-to-tag.md` (items 1-8; copy it into `docs/` as `docs/archive/handoff-2026-10-17-fable40-2b-done-to-tag.md` with the next main commit). Plan: `docs/briefs/fable40-p2.md` section 4 (Wave 3).
- Steering: real bugs only; fix where the bug lives; rebase on main before push/merge (global hooks); do not touch `~/festy_app`.
- This conversation's clear name: "lora hub chat 8, 2026-10-17".

## Natan's decisions (word for word, chat 8)
- "1. Yes, push main and the 0.4.0 tag at the end. After passes every check."
- "2.. Yeah, fix the F42B6 before the tag"
- "3/. And we'll do the location policy right after. Shipping 0.4.0 in a separate release version." (2E = after 0.4.0, its own release, e.g. 0.4.1/0.5.0; festy keeps `MyLocationDirector`'s policy until then.)
- On restored(): "Yes to number one." (cancelled/timed-out `restored` still returns a transport; relayed to 2B, recorded there.)
- Merge 2B: Natan merged it himself: main `73ed567` (`--no-ff`, parents `eb6c745` + `ace2267`), NOT pushed (origin/main `eb6c745`).
- Hub decision (tell Natan, reversible): F40-2B-6 pre-start calls stay no-ops, documented + pinned by a test, no new event.

## State
- main `73ed567` local, tree clean except this file. Main gate: Natan ran `tools/check.sh` in his own shell (not the app terminal); hub never saw the result (2B saw build PASS, run 1 2044 tests 0 failures). Hub's own run was stopped to avoid two gates in one checkout. Treat main's gate as unverified; the final gate before push covers it.
- Worktree A `.claude/worktrees/lora-fable40-session-connect-flake`, branch `lora-fable40-session-connect-flake` from 73ed567: Opus high meshkit-implementer (background agent of this chat) fixing `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds` (line ~95). Brief (untracked, commit with the fix): `docs/archive/briefs/fable40-flake-session-connect.md` in that worktree. Checkpoint: `.build-impl-1/checkpoint.md` there. Not reported yet.
- Worktree B `.claude/worktrees/lora-fable40-f40-2b6-stop-teardown`, branch `lora-fable40-f40-2b6-stop-teardown`: commits `9727c8f` (stop() waits for teardowns from unpair/setCrew/replacing pair; pre-start no-ops documented; brief committed) and `c1260f6` (review finding 1: startEngine tracked via beginInFlight/endInFlight). Opus high review of 9727c8f: 1 should-fix (fixed in c1260f6), late session.stop()/stopConnectGuard deferred in decisions.md F40-2B-6. Fix re-check of c1260f6 (Opus medium, background agent) running.
- Branch B gate (c1260f6): swift build PASS 0 warnings; swift test x3 "Executed 2050 tests, with 2 tests skipped and 0 failures" / 2049 / 2049; iOS + demo builds PASS; xcodegen PASS; field report 34 PASS; secret scan PASS; FAIL only "Python venv missing at .../lora-fable40-f40-2b6-stop-teardown/tools/ref_python/.venv/bin/python" (worktree has no venv; main has one; the main gate covers it).
- Hub status note: `.claude/notes/status-local_257350c5.md` (current).

## If the background agents' reports do not reach the cleared chat
- Flake: read worktree A's `git status --short`, `git diff`, and `.build-impl-1/checkpoint.md`; if unfinished, start a fresh Opus high meshkit-implementer with the brief plus the checkpoint.
- Re-check: rerun it (Opus medium meshkit-code-reviewer, "fix re-check, do not run tests, do not read CLAUDE.md or decisions.md", only `git show c1260f6` + the finding: late `engine.stop()` in startEngine saved the delivery file after stop() returned).

## Next hub chat (in order)
1. Read this file only (plus the 2B to-tag handoff items 5-7 when you get there).
2. Re-check of c1260f6 DONE: closes the finding on both paths, no new race/deadlock, rename complete. Hub checked its unverified note: `DeliveryEngine.start()` waits only on bounded steps (store load returns false on failure, retry is in the attempt loop; sender's first event is the current state). Branch B is ready to merge. One minor test gap left for the step 6 Sonnet pass: `assertStopWaitsForTheEngineStartOf` in `Tests/MeshKitTests/MeshClient/MeshClientTeardownTests.swift` should also `XCTAssertTrue(log.contains("save \(rig.deliveryURL(crew.crewKey.keyId).lastPathComponent)"))` so it cannot pass without the late save.
3. Flake report: verify the root cause and before/after numbers, commit on branch A with explicit paths (incl. the brief), require two green gates in A (Python venv step may fail only for the missing venv).
4. Merge into main: in ~/lora_project, `git merge --no-ff refs/heads/lora-fable40-f40-2b6-stop-teardown`, then rebase A on main in its worktree (`git rebase --rebase-merges main`) and `git merge --no-ff refs/heads/lora-fable40-session-connect-flake`. Copy the 2B to-tag handoff into docs/ and commit it. Then `tools/check.sh` on main TWICE in a row, both ALL CHECKS PASSED (proves the flake fix). Never run two gates in one checkout; check `ps` for Natan's gate first.
5. Wave 3 Fable review (2B to-tag handoff item 5): one read-only Agent, model fable, effort high, over `efedf11..main`, output `docs/briefs/fable40-final-review.md`; triage each finding; fixes to meshkit-implementer (Sonnet for clear fix lists, Opus high for state machines); fix re-check for serious ones.
6. Docs check (item 6): `docs/festy-integration.md` "Coming in 0.4.0" becomes a finished "0.4.0 breaking changes" list (2A, 2B incl. MeshClient, PairingState, crew epoch, CrewEpochGate, async restored, F40-2B-6 stop() guarantee and pre-start no-ops, 2D); plan.md Progress/status; decisions.md deferred list (F40-2B-5, -7, F40-D1, late session/guard stops, LIC1). Sonnet implementer is fine.
7. Push and tag (Natan approved, after every check passes): `git fetch`; `git merge-base --is-ancestor origin/main main`; final `tools/check.sh` ALL CHECKS PASSED on the exact tree; `git push origin main`; `git tag -a 0.4.0 -m "MeshKit 0.4.0: ..."` on the pushed tip per project CLAUDE.md; `git push origin 0.4.0`. Do NOT touch festy_app or its exactVersion. Write (do not start) the festy-adoption kickoff and the 2E kickoff (2E outline: chat 7 handoff "2E brief").
8. Housekeeping on Natan's yes: archive 2A local_89d26369, 2D local_ac63269c, 2B local_45589f2e, festy bump local_e9292e0d, rule fork local_4c0ee412 (remove untracked `tools/ref_python/.venv` symlinks in worktrees first; check `git status` clean); remove worktrees A and B after merge.
9. Rules review is due (CLAUDE.md VALIDATE: >5 switches logged); Natan has not answered whether to run it (recommended: fresh Opus high session after the tag). Log this clear in memory `context-switch-comparison`.

## Open questions to Natan (unanswered)
1. Archive the finished sessions (list in step 8)? Recommended yes.
2. Run the rules review after the tag? Recommended yes.

## Not verified
- Main 73ed567 gate result (Natan's run). Demo app not run after I-6/I-8 or F40-2B-6. On a phone: festy invite/PIN after the store swap; receipt want_ack under load; coarse accuracy vs firmware; real BLE restore.
