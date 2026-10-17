# Handoff: lora hub chat 9, 2026-10-17 (everything merged; FR-1 decision, final gate, push, tag 0.4.0)

## Purpose
- MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 Phase 2 (2A, 2D, 2B `MeshClient`, F40-2B-6, flake fix, final review docs pass) is fully merged on local main and ships as annotated tag `0.4.0`. This hub (local_257350c5, cleared, never replaced) is the one report recipient.
- Steering: real bugs only; fix where the bug lives; rebase on main before push/merge (global hooks); do not touch `~/festy_app`.
- To-tag plan: `docs/archive/handoff-2026-10-17-fable40-2b-done-to-tag.md` items 7-8. Review: `docs/briefs/fable40-final-review.md`.
- This conversation's clear name: "lora hub chat 9, 2026-10-17".

## Natan's decisions (word for word)
- Chat 8: "1. Yes, push main and the 0.4.0 tag at the end. After passes every check." / "2.. Yeah, fix the F42B6 before the tag" / "3/. And we'll do the location policy right after. Shipping 0.4.0 in a separate release version."
- Chat 9: "1. yes archive finished sessions please" / "2. yes please, run rules review"

## State
- main `5200df4` local, NOT pushed (origin/main `eb6c745`). Tree clean except this file and the hub note. Commits this chat (all on main):
  - `ff31f87` 2B to-tag handoff copied into docs/
  - `8efdb64` merge F40-2B-6 (branch rebased to `ee07ef4`, `9f35497`; Sources/Tests identical to gated `c1260f6`)
  - `239454f` flake fix (test only: advance to the backoff deadline), merged `94a4a43`
  - `7d9a2ea` secret-scan false positive marked (43-char path in the 2B to-tag handoff)
  - `461ca06` final review + review brief + docs pass, merged `5200df4`
- Worktrees still present (all merged): `lora-fable40-session-connect-flake`, `lora-fable40-f40-2b6-stop-teardown`, `lora-fable40-final-docs` (has an untracked `tools/ref_python/.venv` symlink: `rm` it first), plus the archived sessions' `lora-fable40-p2b-meshclient` (P2B not archived yet, see below).
- Archived: 2A local_89d26369, 2D local_ac63269c, festy bump local_e9292e0d. NOT archived (app refused): P2B local_45589f2e ("Keep computer awake" on), rule fork local_4c0ee412 (pinned). Told Natan to clear the hold / unpin or archive from the sidebar.

## Checks (copied)
- Main gate 1 on `94a4a43`: swift build 0 warnings; "run 1: Executed 2050 tests, with 2 tests skipped and 0 failures", run 2 2049/0, run 3 2049/0; iOS, xcodegen, demo PASS; Python vectors 1224 PASS, Python unit 294 PASS; field report 34 PASS; FAIL only secret scan ("SECRET? docs/archive/handoff-2026-10-17-fable40-2b-done-to-tag.md:15: 32-byte base64 value next to a key word", a file path), fixed `7d9a2ea`.
- Main gate 2 (94a4a43 + 7d9a2ea): "ALL CHECKS PASSED"; swift test x3 2050/2049/2049, 0 failures; secret scan "941 tracked files, 0 finding(s)".
- Docs pass (Sonnet implementer, worktree): `swift build --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` "Build complete!", `swift test --filter MeshClientTeardownTests` "Executed 13 tests, with 0 failures", check_secrets 0 findings. NO full gate yet on `5200df4` (docs, `///` comments and one test assertion changed since gate 2).
- Flake implementer (Opus high): before 1 of 6 full serial runs failed, after 0 of 6 full serial + 10/10 alone.

## Review triage (docs/briefs/fable40-final-review.md)
- FR-1 should-fix, pre-existing since 0.3.0, confirmed by code read (`BLENodeDiscovery.swift:75-84`, `MeshClient.swift:409`): a same-launch `pair` keeps `BLETransportConfig()` 20 s connect bound on every reconnect of that launch; relaunch path is unbounded. **Pending Natan.** Hub recommendation: defer to 0.4.1 with 2E, add a "known issue" line in festy-integration.md 0.4.0 section + decisions.md entry F40-FR-1 (owner: 2E release). Alternative: Opus high implementer, bound only the first connect per transport (fake-central tests first), before the tag.
- FR-2..FR-7: closed by doc text in `461ca06`; deferred F40-FR-4, F40-FR-6, F40-FR-7 (owner 2E), F40-2B-6 late session/guard stop entry added.
- Implementer's open questions (hub, minor, can wait): owners "unowned" on F40-2B-5/-7/F40-D1; plan.md Phase 1 row still says "not merged"; "Coming in 0.3.0" heading still in festy-integration.md.

## Other flakes seen (not fixed)
- `NodeConfigRestartTests.testACheckIsQueuedBeforeAnSOSWhoseHoldEndedAtALinkLossAndTheLinkIsBackAtOnce` failed once (flake worktree gate 1 run 1, lines 883-892, `extraChannelsPresent`); 0 in 6 main runs since. Record as deferred if it does not recur; fix at once if it fails in the final gate.
- `MeshClientCrewTests` (`testSetCrewNilStopsEngineAndGuardAndRemovesTheFile` 9/18, `testACrewSwitchWithAFriendTextInFlightRemovesTheOldFileForGood` 6/18) under `swift test --parallel` only (the gate is serial): likely a shared path across processes. Add a deferred decisions.md entry with the docs below.

## Rules review
Already run 2026-10-17 by local_195de138: `~/Documents/claude/research/report-rules-validation.md`. Its 8 questions ("Proposed CLAUDE.md changes", lines 133-144) were shown to Natan in chat 9, unanswered. When he answers, edit `~/.claude/CLAUDE.md` accordingly (rule change: only what he approved) and note it in memory `context-switch-comparison`. Chat 9's clear is logged there (seventh clear).

## Next hub chat (in order)
1. Read this file only.
2. Get Natan's FR-1 answer (if in the kickoff, use it). Defer: hub adds the known-issue line + F40-FR-1 entry (small docs edit on main). Fix: worktree `lora-fable40-fr1-reconnect-bound`, Opus high meshkit-implementer, brief in `docs/briefs/fable40-fr1-reconnect-bound.md`, files `Sources/MeshKit/Transport/BLE/BLETransport.swift`, `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift`, their tests; then Opus high review, fix re-check, merge.
3. Add the two flake entries (above) to decisions.md Deferred findings.
4. Final gate on the exact tree: check `ps aux | grep "[c]heck.sh"` first, then `tools/check.sh` in ~/lora_project, ALL CHECKS PASSED required.
5. Push and tag (approved by Natan, after every check passes): `git fetch`; `git merge-base --is-ancestor origin/main main`; `git push origin main`; `git tag -a 0.4.0 -m "MeshKit 0.4.0: fable-40 Phase 2 (MeshClient, PairingState, crew epoch, API reshape, store on AtomicJSONFile)"` on the pushed tip per project CLAUDE.md; `git push origin 0.4.0`. Do NOT touch festy_app or its exactVersion.
6. Write (do not start) two kickoffs into docs/briefs/: festy adoption of 0.4.0 (what changed: festy-integration.md "0.4.0 breaking changes", crew epoch rule, events() before start, FilePairingStateStore one-writer rule, keep `MyLocationDirector` policy until 2E) and 2E location policy (outline: chat 7 handoff "2E brief"; draft `docs/briefs/location-policy-draft.md`, check `git log` for Natan's edits; include FR-1 and F40-FR-7 if deferred). Release 0.4.1 or 0.5.0 per Natan.
7. Housekeeping: `git worktree remove` the three merged worktrees (rm the docs worktree venv symlink first), delete their branches with `git branch -d`; archive P2B and the rule fork once Natan has cleared the hold/pin; git-mv the finished sessions' briefs/handoffs into `docs/archive/` with `docs/archive/INDEX.md` lines (lora has no archive script yet; write a small one like TorahAI's `scripts/archive_docs.py`).
8. Report to Natan: tag pushed, festy untouched, kickoffs written.

## Not verified
- Full gate on `5200df4`. The new teardown assertion was not shown to fail without the late save. Demo app not run after I-6/I-8 or F40-2B-6. On a phone: festy invite/PIN after the store swap; receipt want_ack under load; coarse accuracy vs firmware; real BLE restore; FR-1 background stall.
