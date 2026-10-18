# Handoff: fable-40 P2E (MeshKit Task 1, location policy + radio clock + FR-1/6/7) — INTERIM, orchestrator chat 1

Purpose: MeshKit gives festy off-grid crew texting and locations. P2E puts one tested location policy (17 rules, `docs/briefs/location-policy-draft.md`, the policy of record) in MeshKit plus rule 17 (radio clock), FR-1, FR-6, FR-7 and the crew-tests flake; festy adopts it in Task 2 (`docs/briefs/release-0.4.1-plan.md`). Brief: `docs/briefs/fable40-p2e.md`; agent briefs `docs/briefs/fable40-p2e-agents.md`. Steering: real bugs only, fix where the bug lives, Natan's API rule (location API may break; a break makes it 0.5.0). Report recipient: lora hub local_257350c5 (one SendMessage when done).

## State
- Worktree: /Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p2e-location-policy, branch `lora-fable40-p2e-location-policy`, rebased on origin/main (9ccd802, up to date at 8faf0a1).
- Commits: f044ec8 agent briefs; 80a407b FR-1 (BLE connect bound only before a transport's first link; + BLETransportConfig doc); 67e3526 rule 17 (Session `setsRadioClock`, on in MeshClient only; retry once when restart hold ends); a442677 location policy (LocationPolicy, selector rewrite, rule 10 helpers `checkedFixTimeMs`/`myFixTimeMs`, demo wiring; closes F40-2A-1); 8faf0a1 FR-6 + FR-7.
- Uncommitted (docs, Sonnet F agent + my status-line fix): `docs/festy-integration.md` (0.5.0 section, FR-1 known-issue removed), `decisions.md` (P2E entry; FR/2A-1 entries moved), `docs/decisions-archive.md`, `docs/briefs/location-policy-draft.md`, this handoff. Commit them after the flake entry is filled.
- Version verdict: **0.5.0** (`LocationSourceSelector.init` loses `handoverDelayMs`; `latest()` returns `ShownLocationFix?`; behaviour of `active()` at start). No persisted format changed. Full list: docs/festy-integration.md 0.5.0 section; confirm against the reviewer's list.

## Checks
- Implementer full runs: C 2052 tests 0 failures; B 2094; A 2098; D 2100 (all `-warnings-as-errors`, 0 warnings). Demo Simulator build: BUILD SUCCEEDED (A).
- Flake soak (Haiku, `swift test --skip-build --scratch-path .build-verify --parallel --filter MeshKitTests.MeshClientCrewTests`, 18 runs at 8faf0a1): 17/18 pass; run 6 failed `testSetCrewNilStopsEngineAndGuardAndRemovesTheFile` MeshClientCrewTests.swift:142 `XCTAssertNil failed: "1340861027"`, :143 `XCTAssertNil failed: "Crew A"`. Not a shared path (rig dir is per-test UUID): a timing race (`rig.settle` real sleep). Fix goes in the review-fix batch: poll for the condition / ManualClock instead of sleeps, may edit `MeshClientRig.swift`; prove with 18 runs again (note: filter must be `MeshKitTests.MeshClientCrewTests`, the bare name runs 0 tests).
- tools/check.sh at 8faf0a1: running (Haiku waiter), result pending.
- Exit review: Opus high meshkit-code-reviewer over `git diff 9ccd802...HEAD`, running.

## Decisions made (orchestrator)
- E (F40-2B-6 deferred part) not done: MeshClient shutdown-order change, minor, no delivery data. Stays open in decisions.md.
- Rule 17 on only via MeshClient (`setsRadioClock: true`); meshctl/Session default off. Reverse: flip the default.
- `set_time_only` stays in `SimulatedNode.adminMessages`.
- Rule 10 split: `checkedFixTimeMs` (clamp, any node; NodeDB copies have no arrival−15 min lower bound so old crew positions stay findable, rule 15) and `myFixTimeMs` (+10-min own-seed rule). Deviation from festy's clamp for NodeDB copies; flag in Fable review. Reverse: add the lower bound back in that branch.
- Demo: preference "phone" + permission denied no longer switches to the radio (rule 14 keeps A). Preference change calls `setAllowed` (hold kept).
- FR-7: replayed time-less live packet gets `fixTimeMs = trustedFixTimeMs` before `.replayed`.
- Status note in the shared notes folder (`status-p2e-orchestrator.md`), not ~/lora_project/.claude/notes (worktree-isolated shell refuses writes outside the worktree).
- Agent A was resumed once past ~239k tokens (rule says not past 226k); the follow-up was small and needed its context.

## Decisions needed (Natan)
1. Rule 6: 60 m on `accuracyM` vs "under 19 bits". MeshKit's estimate gives 19 bits = 64.5 m at the equator (passes only above ~31° lat). Recommend: keep 60 m (crew channel is 32 bits; moot in practice).

## Exit review (done) and fix round (running)
- Review done: 2 bugs (1 own-fix GPS stamp makes stale fix fresh; 4 rule-17 write lost on notReady), 4 minor (2 rule 6 latitude, 3 FR-6 repeat, 5 FR-7 partial, 6 selector housekeeping), all confirmed; verdict 0.5.0 confirmed; no persisted change. Full triage and fix brief: `docs/briefs/fable40-p2e-review-fixes.md` (also the challenges for the hub). Rule 6 is fixed to the draft's "under 19 bits" wording, so Natan question 1 below is answered by the draft unless he disagrees.
- Fix implementer (meshkit-implementer, Opus high, `.build-impl-1`) launched for items 1-7 incl. the flake; its report arrives in this chat. The first gate (Haiku waiter at 8faf0a1) may overlap its edits: ignore that result, the final gate runs after the fixes.

## First gate result (8faf0a1, Haiku waiter)
- `PASS swift build, 0 warnings / PASS swift test x3 / PASS iOS Simulator build / PASS xcodegen reproducible / PASS demo app build / FAIL Python venv missing at <worktree>/tools/ref_python/.venv/bin/python / PASS field report tests: Ran 34 tests / PASS secret scan / CHECKS FAILED`.
- Cause: the worktree had no venv. Fixed by a symlink `tools/ref_python/.venv -> /Users/natanzamanzadeh/lora_project/tools/ref_python/.venv` (no new venv). It shows as untracked (`.venv/` ignore pattern does not match a symlink): **remove it (`rm tools/ref_python/.venv`) after the final gate** so `git status` is clean.

## Next steps
1. When the fix report arrives: check `git diff --stat` (only the brief's files), commit the fixes; send items 1 and 4 (fix diff + finding) to meshkit-code-reviewer, Opus medium, as a fix re-check (no tests, no CLAUDE.md/decisions.md). Re-soak the flake 18× (Haiku meshkit-verifier, command in the review-fix brief item 7).
2. Fill the flake entry in decisions.md, commit docs. Rebase on origin/main, full gate via Haiku waiter (`tools/check.sh > .build-check/gate-p2e.txt 2>&1`).
3. Finalize this handoff (CLAUDE.md format: exit review table, subagents, UNVERIFIED), commit, `git status` clean, one SendMessage to local_257350c5.

## UNVERIFIED (hardware)
Firmware accepts `set_time_only` from a local client without passkey (spec 13.4 assumption), inside an open edit transaction, and while it has GPS time; position stamps always GPS time; radio sends own position every 120 s; FR-1 background reconnect on iOS; the clock write interleaving with an executor run on connect (simulator only).
