# Brief: fable-40 Phase 1 (additive helpers and docs)

Written by the fable-40 hub, 2026-10-15. Plan approved by the user 2026-10-15. You are the **Phase 1 orchestrator** (Sonnet 5.5, high). You run in your own worktree of `/Users/natanzamanzadeh/lora_project`, branch `lora-fable40-p1-additive`, cut from `main` `efedf11`. Project `CLAUDE.md` and `.claude/agents/meshkit-*.md` load from your worktree: use `meshkit-implementer`, `meshkit-code-reviewer`, `meshkit-verifier` by type.

## Read first (once each)
1. The plan, section 2 (Phase 4 file set) and section 3 (your batches, file lists, tests, merge checklist): `/Users/natanzamanzadeh/lora_project/docs/briefs/fable40-plan.md` (main checkout; untracked there, so not in your worktree).
2. The review that shaped section 3: `/Users/natanzamanzadeh/lora_project/docs/briefs/fable40-plan-review.md`.
3. Your worktree's `CLAUDE.md`. Source notes (read only, never edit festy_app): `/Users/natanzamanzadeh/festy_app/build/handoff/lora-improvement-notes.md`.
Then copy `fable40-plan.md`, `fable40-plan-review.md`, `fable40-plan-brief.md` and this file into your worktree's `docs/briefs/` so they are committed with Phase 1 (the hub deletes the untracked copies in the main checkout before merging).

## Scope (items; full spec per batch in plan section 3)
- P1-A #6 `AtomicJSONFile` + `AppStateStore` + `NodeMarkStore` onto it (DeliveryStore stays: Phase 2). **Opus, high.**
- P1-B #9 `SystemKeychainSecretStore` in MeshKit; demo switches; App copy deleted. **Opus, high.**
- P1-C #13/#22 `FailureExplainer` parameter hook, #36 `RosterAnnouncePolicy.onReadyIfNeeded`, #29 event diagnostic kinds (+ `APP_KINDS` in `tools/field_report.py`). Sonnet, high.
- P1-D #30 `sealEvent` into new `Tests/MeshKitTests/Delivery/DeliveryEventTestSupport.swift`. Sonnet, medium.
- P1-E #25 split `tools/vectors/generate.py`; `spec/vectors` byte-identical. Sonnet, medium.
- P1-F #7 vendor the Meshtastic protos (with `nanopb.proto`, LICENSE, VERSION), drop the submodule. You plus a Haiku script run.
- P1-G docs: #2, #21, #37, #39 lines in `docs/festy-integration.md`; #26/#33 checklist `docs/briefs/checklist-enum-cases.md` linked from `CLAUDE.md`. You.
- Not in scope: #14 (dropped by the user: not necessary), every Phase 2 item, anything in the Phase 4 file set.

Decisions already made (user, 2026-10-15): merge after the 4c bench and before 4c-3 so `0.3.0` carries Phase 1 (fallback `0.3.1`); protos vendored; two stores now; models as above (overrides `CLAUDE.md` "Opus implementer only for Crew/", like P4-17). Do not reopen them; report new questions instead.

## Rules
- Never edit a Phase 4 file (plan section 2). The one allowed exception is P1-C's `APP_KINDS` lines plus one test row in `tools/field_report_test.py`. If any batch needs another P4 file, stop that batch and report.
- At start: `git diff --stat efedf11 main -- <P4 set>` and check whether a 4c bench handoff exists in the main checkout's `docs/`; if its 4c-3 scope names a Phase 1 file, stop and tell the hub.
- No device connections (Bluetooth, serial, devicectl, meshctl on a port). Never edit `/Users/natanzamanzadeh/festy_app`. Never commit `tools/ref_python/.venv` (a symlink may be needed for the gate: link it to the main checkout's venv, leave it unstaged).
- At most three implementers at once, build folders `.build-impl-1` to `.build-impl-3`; no two on one file.
- Commit only when the user asks, with explicit `git add <paths>`. Do not merge into `main`: the hub merges on the user's go.

## Done criteria
1. All Phase 1 items in, tests first per plan section 3.
2. `tools/check.sh` ALL CHECKS PASSED on the staged final tree; `git diff --exit-code efedf11 -- spec/vectors Sources/MeshProto` clean; `git diff --stat efedf11..HEAD` lists no P4 file except the allowed field_report lines.
3. Exit review: `meshkit-code-reviewer`, Opus, high, over the Phase 1 diff (leave out vectors, MeshProto, vendored protos); every finding triaged; fixes by `meshkit-implementer` with a regression test; fix re-check (Opus medium) for any security or data-loss fix.
4. `plan.md` Progress log entry and `decisions.md` entries (F40-n ids) in the worktree; `docs/testing-map.md` if suites were added.
5. Committed on the branch when the user asks; handoff per project `CLAUDE.md` saved as `docs/handoff-2026-10-xx-fable40-p1.md`, including the merge checklist from plan section 3 and the festy follow-ups from plan section 6.
6. Report back with one `SendMessage` to the session that started you (the fable-40 hub; its `local_` id is in your linked-sessions note): handoff path and a 3 to 5 line result.
