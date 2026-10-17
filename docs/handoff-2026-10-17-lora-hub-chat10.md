# Handoff: lora hub chat 10, 2026-10-17 (0.4.0 tagged and pushed, housekeeping done; next: 0.4.1)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 shipped as tag `0.4.0`. Next, in Natan's order: (1) MeshKit 0.4.1 = 2E unified location policy + F40-FR-1 reconnect fix + F40-FR-7 (0.5.0 only if a public API must break); (2) festy adopts that release; (3) phone tests.
- This hub (local_257350c5, cleared, never replaced) is the one report recipient. Steering: real bugs only; fix where the bug lives; rebase on main before push/merge (global hooks); the hub merges, gates, pushes, tags.
- Full picture: `docs/briefs/release-0.4.1-plan.md` (the plan for all three tasks), `docs/briefs/location-policy-draft.md`, `decisions.md` "Deferred findings", `plan.md` status table.
- This conversation's clear name: "lora hub chat 10, 2026-10-17".

## Natan's decisions (word for word)
- Chat 10 kickoff: "FR-1: defer." / "turned off P2b awake. unpinned chats."
- Chat 10: "after the tag, let's do some housekeeping. I guess we'll stop after that and ... make a handoff or plan to look into the 0.4.1 changes that include the 2E release and the location policy stuff. Basically everything that's going to go into 0.4.1, unless the 2E changes need to go into 0.5.0. And then we'll do the Festi adoption and the phone tests all after all that. So there should be three-ish next tasks."
- Earlier, still standing: push main + tag after every check passes (chat 8, done); "we'll do the location policy right after. Shipping 0.4.0 in a separate release version." (chat 8); "yes archive finished sessions please" (chat 9).

## Commits (all on main)
- `4b58fc1` docs: defer F40-FR-1 (known-issue line in festy-integration.md, decisions.md entry), two flake entries. **Pushed** (origin/main `eb6c745..4b58fc1`); annotated tag `0.4.0` (object `690b13f`) on `4b58fc1`, **pushed**.
- `df413ff` 0.4.1 plan, festy 0.4.1 kickoff, plan.md state after 0.4.0 (+ 0.4.1 row, Phase 1 row "merged"), owners for F40-2B-5/-7/F40-D1, "Coming in 0.3.0" heading renamed, `tools/archive_docs.py` (copied from TorahAI).
- `69b98f4` archived 28 finished Phase 2 docs into `docs/archive/` (`docs/archive/INDEX.md`), links rewritten by script in 27 files.
- `825ec10` marked four archive-path secret-scan false positives (`check-secrets: allow` comments).
- Plus this handoff's commit. Docs-only after the gate; pushed with this handoff if the push below succeeded (see report).
- Tree clean after commit. Status note `.claude/notes/status-local_257350c5.md` (gitignored) updated.

## Checks (copied)
- Final gate on `4b58fc1`: "PASS swift build, 0 warnings"; "run 1: Executed 2050 tests, with 2 tests skipped and 0 failures", "run 2: Executed 2049 tests, with 2 tests skipped and 0 failures", "run 3: Executed 2049 tests, with 2 tests skipped and 0 failures"; iOS Simulator build, xcodegen, demo PASS; "Python vectors: PASS: 1224 cases checked in 5 file(s)"; "Python unit tests: Ran 294 tests"; "field report tests: Ran 34 tests"; "check_secrets: 945 tracked files, 0 finding(s)"; "ALL CHECKS PASSED". No flake recurred.
- After the docs commits: `python3 tools/check_secrets.py` "949 tracked files, 0 finding(s)" (on 825ec10). No full gate after `4b58fc1` (docs and an untested tools script only).

## Housekeeping done
- Worktrees removed (all merged, clean): f40-2b6-stop-teardown, final-docs (venv symlink removed first), p2a-api-reshape-d40009, p2b-meshclient, p2d-store-sim-508171, session-connect-flake. Branches deleted: those four named ones (`-d`), `claude/lora-fable40-p2a-api-reshape-d40009`, `claude/lora-fable40-p2d-store-sim-508171` (`-d`), and with `-D` `worktree-agent-a2269f1a9d60e80dd` (1ee9421) and `worktree-agent-a4131d00c486b05c8` (6954d96), whose patches `git cherry` showed already in main ("-"). Only `main` is left locally; origin has only main.
- Sessions: P2B local_45589f2e archived. Rules fork local_4c0ee412: archive blocked by the app's auto-mode classifier; Natan archives it from the sidebar.
- Rules review: settled earlier on 2026-10-17 (Natan approved all 8; memory "efficiency-decisions"; already in ~/.claude/CLAUDE.md).
- Not archived (left in place on purpose): `docs/briefs/fable40-p2.md`, `docs/briefs/fable40-final-review.md` (phase record, linked from plan.md), Phase 1/3/4 briefs and older hub handoffs (session ids unknown, predate the archive rule).

## Decisions made (reversible)
- 0.4.1 vs 0.5.0 rule written in the plan: 0.4.1 if every 0.4.0 host compiles unchanged and keeps its data; a new case on a public enum, a removed/renamed symbol, an undefaulted init parameter or an unreadable file format forces 0.5.0. Hence F40-FR-4 stays doc-only (a `MeshClientError.crewSwitching` case would break exhaustive switches). Reverse: edit the plan.
- festy goes straight from 0.3.0 to 0.4.1 (kickoff renamed `festy-adopt-0.4.1-kickoff.md`) and drops its own `MyLocationDirector` policy then. Reverse: retarget the kickoff to 0.4.0.
- F40-FR-6 and the `--parallel` flake fix put in 0.4.1 scope (small, additive). Reverse: move to "Optional" in the plan.

## Decisions needed from Natan
1. Edit `docs/briefs/location-policy-draft.md` (accept or change the *new* rows: accuracy gate and its threshold, "fresh" 4 vs 5 min, aging marker) and say it is ready. Blocks Task 1.
2. Archive the rules fork (local_4c0ee412) from the sidebar.

## Next hub chat (in order)
1. Read this file only (plus `docs/briefs/release-0.4.1-plan.md`).
2. If Natan says the draft is ready: read it and `git log -- docs/briefs/location-policy-draft.md`; write `docs/briefs/fable40-p2e.md` from the plan's Task 1 and his table; send Natan a short outline for a yes; then propose the session ("(fable-40) P2E: unified location policy (0.4.1)", worktree `lora-fable40-p2e-location-policy`, Opus medium orchestrator, Opus high implementer and exit review, report to local_257350c5).
3. On its report: rebase its branch on main in its worktree, `tools/check.sh`; in ~/lora_project `git merge --no-ff <branch>`, `tools/check.sh` (check `ps aux | grep "[c]heck.sh"` first), push (`git fetch`; `git merge-base --is-ancestor origin/main main`; `git push origin main`), `git tag -a 0.4.1 -m "MeshKit 0.4.1: ..."`, `git push origin 0.4.1`.
4. Then Task 2 (festy adoption, kickoff in docs/briefs) as its own session in ~/festy_app; then Task 3 (phone tests checklist, Natan on hardware).

## Not verified
- tools/archive_docs.py in lora has no tests here (TorahAI copy; ran 4 times without error). Demo app not run after I-6/I-8 or F40-2B-6. On a phone: festy invite/PIN after the store swap; receipt want_ack under load; coarse accuracy vs firmware; real BLE restore; FR-1 background stall.
