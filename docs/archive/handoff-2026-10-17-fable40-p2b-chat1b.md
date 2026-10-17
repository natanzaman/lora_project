# Handoff: fable-40 P2B orchestrator, chat 1b (clear name of the outgoing chat: `fable40 p2b chat 1b, 2026-10-17`; supersedes `docs/archive/handoff-2026-10-16-fable40-p2b-chat1.md`)

## Purpose
I am the orchestrator session local_45589f2e-cffa-4f71-b4ee-067a20f6b87f for fable-40 Phase 2 group 2B in lora_project (MeshKit). 2B adds `MeshClient` (phone-host facade), moves `NodeDiscovery`/`BLENodeDiscovery`/scripted world into MeshKit, splits `PairingState` out of the demo's `AppState`, makes `BLETransport.restored(central:)` async, ports the demo app onto `MeshClient`. After 2B: Wave 3 Fable review, tag 0.4.0 on Natan's go, festy adopts. Group 2E (location policy) runs in parallel and owns `Sources/MeshKit/Location/*`.
Report recipient (ONE waking SendMessage when done, with handoff path + 3-5 line result): hub `local_257350c5-88a4-4ace-b175-6f245b315498`.
Docs: design `docs/archive/briefs/fable40-p2b-design.md` (section 10 split, 11 risks, 12 Natan's answers), `docs/briefs/fable40-p2.md` sections 4-5, project `CLAUDE.md`, global `~/.claude/CLAUDE.md`.
Hard boundaries: never edit `Sources/MeshKit/Location/*` (+ tests), `DeliveryEngine.swift`, `Sources/MeshKit/Session/*`, festy_app, `Sources/meshctl/`. Commit on my branch only with explicit `git add <paths>`; never push, merge or rebase onto main (the hub does). A 2A bug goes to the hub as a follow-up.

## Where things are
- Worktree (my cwd): `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p2b-meshclient`, branch `lora-fable40-p2b-meshclient`, cut from main `eb6c745`. HEAD `c4cc010`. Working tree clean except `tools/ref_python/.venv` (my untracked symlink for the gate; NEVER `git add` it).
- Status note: `/Users/natanzamanzadeh/lora_project/.claude/notes/status-local_45589f2e-cffa-4f71-b4ee-067a20f6b87f.md` (update with `printf ... >` through Bash; the Write tool refuses that path). It still says `state: working`; it needs one line per commit below at the end.

## Commits on the branch (all gated with full `tools/check.sh`: ALL CHECKS PASSED each time)
- `a863e31` step 0 (NodeDiscovery, PairingStateStore declarations, briefs I-1 to I-4)
- `c90290d` round 1: `MeshClient` + `MeshClientTypes` + rig/tests (I-1), `PairingState` Codable + `FilePairingStateStore` + `AppState` embeds `pairing` (I-2), `BLENodeDiscovery` + async `BLETransport.restored` (I-3)
- `e3bbb35` round 2: `SimulatedWorld` in MeshKit/Simulation, F40-2A-2 fixed in `CrewMemberRow.rows` (I-4)
- `8fc8dd7` brief I-5; `728367d` round 3: demo port onto `MeshClient`, `App/Model/DemoPairingStore.swift`, `DemoWorld` factory, `App/Model/NodeDiscovery.swift` deleted, `AppState` forwarding properties removed (I-5, I-5b)
- `c4cc010` docs: `docs/festy-integration.md` 2B section, `docs/testing-map.md`, `CLAUDE.md` layout, `decisions.md` F40-2B-1 to 5, `plan.md` Progress entry.
Last gate numbers (round 3): swift build 0 warnings; swift test x3 (2010 tests per run, 0 failures, 2 skipped); iOS Simulator build and demo app build 0 warnings; xcodegen reproducible; Python vectors 1224 cases; Python unit tests 294; field report tests 34; secret scan 0 findings. Code is unchanged since that gate (the docs commit only ran `python3 tools/check_secrets.py`: 0 findings).
`grep -rn "ProbingTransport\|refetch:" App Sources` is empty.

## Decisions I made (reverse by editing the brief/commit)
- F40-2A-2 strict rule (`trustedFixTimeMs` else unknown) done in I-4.
- Resume with the node missing keeps the pairing (design 2.3 over the comment in 2.2); intents run one at a time; `pair`/`setCrew`/`unpair` before `start()` are no-ops; `derive` also takes `firstPairing` and `myNode` (F40-2B-4).
- Hub and Natan (2026-10-16, "Yes to number one"): a cancelled or timed-out `restored(central:)` still returns a transport when the restore list has an id. No code change (in festy-integration and F40-2B-2).
- I-5 resume stalled at 240k tokens; I asked it for a handoff only, then did the remaining item (forwarding properties) with a fresh Sonnet-medium implementer.
- SimulatedWorld clamps `scanIntervalMs` to at least 1; duplicate entry ids: first wins.

## Decisions needed (recommendation first)
1. **Crew-switch event gate (F40-2B-3):** the demo drops old-crew `.delivery`/`.connectGuard` events after `setCrew` until the key id of the next `.pairingChanged` matches. Recommend: ask the exit reviewer; if confirmed as a real race, stamp events with a crew generation inside `MeshClient` (fix where the bug lives), remove the gate from the demo, note it in festy-integration. Alternative: leave it host-side (every host must copy it).
2. `model.pairedNodeName` not cleared on unpair (F40-2B-5, demo only): recommend defer.

## Not verified / UNVERIFIED
Real Bluetooth restore and `BLENodeDiscovery.shared` on a device; the demo ran only on the simulated node (I-5: two runs of `-SimulatedNode -SimScenario configured -SimAutoScript 1`, pair and save, then relaunch and resume; no SOS confirmed, nothing sensitive shown). I did not re-run the simulated run myself after the final commit. The crew gate in the demo is not unit tested (app target has no tests). Interplay with 2E (hub merges later).

## Subagents used (all Opus high unless noted; tokens are the agents' own totals)
I-1 MeshClient+rig 259k (1998 tests in its run, 4 extra tests of its own); I-2 pairing state 87k; I-3 discovery 107k; I-4 world+F40-2A-2 83k; I-5 demo port 249k (stalled once, past the 226k resume limit); I-5b (Sonnet, medium) 36k. No exit reviewer run yet. Run `python3 tools/agent_usage.py --logs ~/.claude/projects/-Users-natanzamanzadeh-Documents-claude --match lora_project --since 2026-10-16 --total` for the cost line.

## Next chat: exit review, fixes, final report
Kickoff: "read docs/archive/handoff-2026-10-17-fable40-p2b-chat1b.md, then continue." Preconditions: `git status --short` (only the venv symlink) and `git log --oneline -3` show `c4cc010` on top. Steps:
1. Exit review: `meshkit-code-reviewer` (Opus, effort `xhigh`: 2B touched `Crew/`-adjacent persisted pairing state and crew switch; at least `high`), fresh context, brief = a new file `docs/archive/briefs/fable40-p2b-exit-review.md` naming the design doc, `git diff --stat eb6c745..HEAD` (exclude generated), focus: pairing-state data loss (flat encoding drift, quarantine/newerVersion, DemoPairingStore saving), crew switch order R1 and the stale-event gate, generation checks in pumps, stop-during-restore, `restored async` cancellation, I-5's behaviour changes (reconnect link row, unpaired queue after crew switch), the `FilePairingStateStore` vs `FileAppStateStore` policy parity. Do not pass findings between reviewers (Cursor cross-reviewer is not run from Claude Code). <!-- check-secrets: allow (archive file path, not a key) -->
2. Triage every finding (confirm / reject with reason / needs decision) in the final report table; all confirmed findings to ONE `meshkit-implementer` (Opus high; tests first); for any pairing-state (data-loss) fix send just the fix diff + finding to `meshkit-code-reviewer` Opus medium as a fix re-check (no tests, no CLAUDE.md read). Resolve decision 1 above.
3. Gate: `tools/check.sh` in the background on the final staged tree (`tools/check.sh 2>&1 | tail -16`, `run_in_background`), commit with explicit paths.
4. Update `plan.md` Progress line, `decisions.md` (review outcome), status note `state: done`; write the final handoff report in the project CLAUDE.md format as `docs/archive/handoff-2026-10-17-fable40-p2b.md`; add the `agent_usage.py` cost line; then ONE SendMessage to the hub with the path and 3-5 lines.
Environment lessons: the Bash hook refuses heredocs and complex pipes in this worktree (use Write/Edit; single plain commands); implementers run in this worktree with their own `.build-impl-N` folders and get the ABSOLUTE worktree and brief paths; launch `meshkit-implementer` with `model: "opus"`, `effort: "high"` explicitly; do not resume a subagent past about 226k tokens; a long path list in a brief or doc needs `<!-- check-secrets: allow (file paths, not a key) -->`. If `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds` flakes in a gate, tell the hub (2A test; do not edit `Session/*`).
