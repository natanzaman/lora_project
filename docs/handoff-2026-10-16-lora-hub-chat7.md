# Handoff: lora hub chat 7, 2026-10-16 (Wave 1 merged and pushed; 2B proposed; 2E waits on Natan)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 reshapes MeshKit's API and adds `MeshClient` (tag `0.4.0`). This hub (local_257350c5, cleared, never replaced) merges the groups and runs the waves.
- Plan: `docs/briefs/fable40-p2.md` (sections 4-6). 2B design: `docs/archive/briefs/fable40-p2b-design.md` (sections 9, 10, 12). Location policy draft: `docs/briefs/location-policy-draft.md`.
- Steering (Natan): wrap up existing work, real bugs only; parallelize where correct; fix a bug where it lives; always rebase on main before pushing to or merging into main (global hooks enforce).
- This conversation's clear name: "lora hub chat 7, 2026-10-16".

## Commits and tree (all pushed to origin/main, tip `2763604`; tree clean)
- `43b4aef` fix flaky `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds`: `await sessionAssertTrue(await clock.waitForSleepers(1))` before `clock.advance(byMs: 600_000)` (the advance raced the reconnect sleep's registration; diagnosis from chat 6 confirmed).
- `da3f8be` `docs/briefs/location-policy-draft.md` (chat 6's combined table, for Natan to edit).
- 2D: rebased on main, gate FAILED 3/3 on one test: `DeliveryFileStoreAtomicTests.swift:67 ... ("4") is not equal to ("3") - add the new version's file here` (2D's test listed v1-v3; 2A made v4). Fixed on the 2D branch `0a0145b` (hand-written v4 file uses `"payload":{"kind":"text","text":"kept"}`); merged `--no-ff` as `5bc4548` (tree identical to the branch, so the main gate covers the branch gate).
- `2763604` 2B design section 9: "Checked 2026-10-16 ... D1 to D7 hold, no 2A follow-ups".
- Both `tools/ref_python/.venv` symlinks removed (2A and 2D worktrees).
- Local only: `.claude/notes/` added to `.git/info/exclude`; hub status note `.claude/notes/status-local_257350c5.md`.

## Checks (copied)
- Fixed test alone, 25 runs: "Executed 3 tests, with 0 failures" x25.
- Main gate on `43b4aef`: ALL CHECKS PASSED; run 1 "Executed 1920 tests, with 2 tests skipped and 0 failures", runs 2-3 "Executed 1919 tests ... 0 failures".
- Main gate on `5bc4548` (2D merged): ALL CHECKS PASSED; run 1 "Executed 1934 tests, with 2 tests skipped and 0 failures", runs 2-3 "Executed 1933 tests ... 0 failures"; secret scan "902 tracked files, 0 finding(s)" before the last push.

## Natan's decisions (word for word, kickoff of chat 7)
1. "if we can, and it wont interupt anuything, i will make my changes and revisions to the location policy that will be adopted into both"
2. "if it is safe and accurate while more efficient to run 2E with 2B , then yes"
- Hub reading: (1) he edits `docs/briefs/location-policy-draft.md` himself; it touches nothing 2B uses. (2) 2E runs alongside 2B: safe because 2E stays in `Sources/MeshKit/Location/*` + its tests and 2B is barred from them; demo location rewiring waits until 2B's demo port is merged. 2B design Q1 taken as settled (selector not owned by `MeshClient`); reversible later as an additive change.

## Sessions
- 2B: proposed card task_2920400f "(fable-40) P2B: MeshClient and host glue" (Sonnet high orchestrator, Opus high implementers, fresh, own worktree from main). The app refused a direct start (turn was an automated event), so it waits for Natan's click or "start 2B" (then `start_session` with `proposal_id: task_2920400f` only). The card dropped branch_name: once it starts, ask it to name its branch `lora-fable40-p2b-meshclient` if the app named it otherwise (or accept the generated one; record it). Report recipient in its brief: this hub.
- 2E: not started; needs Natan's edits first, then a 2E brief from the revised table for his approval.
- 2A local_89d26369, 2D local_ac63269c: DONE, merged, pushed, .venv removed. Archivable on Natan's yes (branches merged; worktrees clean? check `git -C <wt> status` before archiving).
- local_e9292e0d (festy bump), local_4c0ee412 (rule fork, reported idleCompaction checked, no settings changed): done; archivable on Natan's yes.

## 2E brief, when Natan's table is ready (outline to fill)
- Session "(fable-40) P2E: unified location policy", branch `lora-fable40-p2e-location-policy`, from main; orchestrator Sonnet high (or Opus medium: it is a state machine for what the map shows, so Opus high implementer).
- Scope: one pure policy type in `Sources/MeshKit/Location/` (inputs: phone fix, node fix + accuracy, link state, crew match, time since switch, arrow/finder open; output: chosen source + aging flag), tests for every row of Natan's table; `LocationSourceSelector` uses it (keep its public API compiling, since 2B's demo port still calls it); F40-2A-1 (accuracy) closed by it.
- Out: demo wiring (after 2B merge, small follow-up), festy (festy phase after 0.4.0; delete `festy_app/App/Mesh/MyLocationDirector.swift`'s own policy then). Never edit 2B's files.
- Exit review Opus high; report to this hub.

## Next hub chat (in order)
1. Read this file only (plus the sections it names).
2. If Natan said to start 2B: `start_session` with `proposal_id: task_2920400f`; update the status note.
3. When Natan says the policy draft is ready: read `docs/briefs/location-policy-draft.md`, write `docs/briefs/fable40-p2e.md` from the outline above, send Natan an outline for his yes, then start 2E.
4. On 2B's report: read its handoff and diff; in its worktree `git rebase --rebase-merges main`, `tools/check.sh`; then in ~/lora_project `git merge --no-ff <branch>`, `tools/check.sh`, push (`git fetch`, `git merge-base --is-ancestor origin/main main`, `git push origin main`). Same for 2E (whichever lands second rebases on the first).
5. Then Wave 3 per plan section 4 (Fable review), tag 0.4.0 on Natan's go.
6. Log this clear in memory `context-switch-comparison`.

## Not verified
- On a phone: festy invite/PIN after the store swap; receipt want_ack under load; coarse accuracy vs firmware. 2D's simulator/store change was gated only, not run in the demo app.
