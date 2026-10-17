# Handoff: fable-40 P2B orchestrator, chat 1 (clear name: `fable40 p2b chat 1, 2026-10-16`)

## Purpose
I am the orchestrator session local_45589f2e-cffa-4f71-b4ee-067a20f6b87f for fable-40 Phase 2 group 2B in lora_project (MeshKit). 2B adds `MeshClient` (phone-host facade), moves `NodeDiscovery`/`BLENodeDiscovery`/scripted world into MeshKit, splits `PairingState` out of the demo's `AppState`, makes `BLETransport.restored(central:)` async, ports the demo app onto `MeshClient`. After 2B: Wave 3 Fable review, tag 0.4.0 on Natan's go, festy adopts. Report recipient (ONE waking SendMessage when done, with handoff path + 3-5 line result): hub `local_257350c5-88a4-4ace-b175-6f245b315498`. Group 2E (location policy) runs in parallel and owns `Sources/MeshKit/Location/*`.
Rules: the approved design `docs/archive/briefs/fable40-p2b-design.md` (section 10 = implementer split and done criteria; 11 risks; 12 Natan's answers); `docs/briefs/fable40-p2.md` sections 4-5; project `CLAUDE.md`; global rules in `~/.claude/CLAUDE.md`.
Hard boundaries: never edit `Sources/MeshKit/Location/*` (+ tests), `DeliveryEngine.swift`, `Sources/MeshKit/Session/*`, festy_app, `Sources/meshctl/`; leave the demo's location wiring behaviourally unchanged in the port. Commit on my branch only with explicit `git add <paths>`; never push, merge or rebase onto main (the hub does). A 2A bug found goes to the hub as a follow-up.

## Where things are
- Worktree (my cwd, entered with EnterWorktree): `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p2b-meshclient`, branch `lora-fable40-p2b-meshclient`, cut from main `eb6c745` (docs-only over `2763604`).
- Commit `a863e31` "P2B step 0": new `Sources/MeshKit/AppSupport/NodeDiscovery.swift` (public `DiscoveredNode`, `NodeDiscovery`), `PairingStateStore.swift` (`PairingState` without Codable, `PairingStateStore`, `InMemoryPairingStateStore`), briefs `docs/archive/briefs/fable40-p2b-common.md`, `-i1.md`, `-i2.md`, `-i3.md`, `-i4.md`. Working tree clean except `tools/ref_python/.venv` (my untracked symlink to the main checkout's venv, needed by the gate; NEVER `git add` it).
- Status note (hub reads it): `/Users/natanzamanzadeh/lora_project/.claude/notes/status-local_45589f2e-cffa-4f71-b4ee-067a20f6b87f.md` (exists, `state: working`; update with `printf ... >` through Bash; the Write tool refuses that path from the worktree).

## Gate result for step 0 (full `tools/check.sh` on the staged tree)
PASS swift build 0 warnings; PASS swift test x3; PASS iOS Simulator build; PASS xcodegen reproducible; PASS demo app iOS build; PASS Python vectors 1224 cases; PASS Python unit tests 294; PASS field report tests 34; secret scan PASS after adding `<!-- check-secrets: allow (file paths, not a key) -->` to the file-list line in the i1 brief (long path lists trip the 32-byte-base64 rule; do the same in any brief/handoff with a long list of test file names).
Earlier run of the same tree: `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds` timed out in 2 of 3 runs (line 95, `.ready` wait, 3.7 s) under load average 11; it passed in the rerun and 40/40 alone, even under CPU load. Hub's fix `43b4aef` is already in. It is a 2A test flake: if it fails again in a gate, tell the hub (test-only fix; do not edit `Sources/MeshKit/Session/*`).

## Environment lessons (this session)
- The Bash hook refuses compound commands with heredocs/pipes-with-redirects in this worktree ("too complex"): use the Write/Edit tools for files and plain single commands in Bash. Background gate: `tools/check.sh 2>&1 | tail -16` with `run_in_background`; a haiku `waiter` agent can wait on its output file (the session is notified of completion anyway).
- `isolation: "worktree"` is not used. Implementers run in THIS worktree with separate build folders; they get the ABSOLUTE worktree path and brief path in their prompt. Launch `meshkit-implementer` with `model: "opus"` and `effort: "high"` explicitly (its frontmatter says sonnet).
- Orchestrator scratch build folder: `.build-orch`.

## Plan and state (design section 10)
- [x] Step 0 (commit a863e31).
- [ ] Round 1, in parallel, `.build-impl-1/2/3`: I-1 rig + MeshClient (`docs/archive/briefs/fable40-p2b-i1.md`); I-2 lean pairing state (`-i2.md`); I-3 BLENodeDiscovery + `restored async` (`-i3.md`; it also edits `App/Model/NodeDiscovery.swift` one spot). Prompt for each: "You are meshkit-implementer. Worktree (the only checkout you may edit): <abs path>. Read <abs path>/docs/briefs/fable40-p2b-common.md then <abs path>/docs/briefs/fable40-p2b-iN.md and do it." After each returns: `git status --short` (no edits outside the brief's file list), then full `tools/check.sh` once all three are in, `git add` explicit paths, commit.
- [ ] Round 2: I-4 scripted world + F40-2A-2 (`-i4.md`, build folder `.build-impl-1`). F40-2A-2 decision: `CrewMemberRow.rows` stamp = `position.trustedFixTimeMs` (>0) else 0 -> "unknown"/stale; drop the `lastHeardMs` fallback (Natan/hub decision not needed; recorded in the brief). Gate, commit.
- [ ] Round 3: I-5 demo port (`.build-impl-1`): write brief `docs/archive/briefs/fable40-p2b-i5.md` FIRST from design section 10 round 3 (files: `App/Model/*.swift`, `App/Debug/*.swift`, `App/MeshKitDemoApp.swift`, `App/Platform/AppStorage.swift`, `AppState.swift` (remove forwarding properties only), `AppStateTests.swift`; new `App/Model/DemoPairingStore.swift`; `BLENodeDiscovery.shared(restoreIdentifier: "com.natanzaman.meshkitdemo.central")`; `App/Debug/SimulatedWorld.swift` becomes a factory returning MeshKit's `SimulatedWorld` (renamed `DemoWorld`); delete the listed runtime plumbing and `App/Model/NodeDiscovery.swift`; keep location wiring as is; `xcodegen generate` rerun; done criteria incl. `grep -rn "ProbingTransport\|refetch:" App Sources` empty). Gate (iOS build), simulated run `-SimulatedNode -SimScenario configured -SimAutoScript 1` (no SOS, never show an invite or PIN) logged as run or UNVERIFIED.
- [ ] Orchestrator docs after round 3: `docs/festy-integration.md` (MeshClient section; 2B items in "0.4.0 breaking changes"), `CLAUDE.md` layout lines (AppSupport, Simulation), `docs/testing-map.md`, `decisions.md` (F40 entries for design 2.6, 3, 4, 5; mark F40-2A-2 fixed), `plan.md` Progress log.
- [ ] Exit review: `meshkit-code-reviewer` Opus high (fresh context, brief + diff only: design doc + `git diff main..HEAD --stat` excluding generated), triage per project CLAUDE.md, all confirmed findings to ONE implementer (tests first), fix re-check (Opus medium, diff + finding only) for any pairing-state (data-loss) fix. Gate on the final staged tree, commit.
- [ ] Final: this handoff's successor `docs/handoff-2026-10-XX-fable40-p2b.md` in the project's handoff-report format (see project CLAUDE.md), `agent_usage.py` cost line, status note `state: done`, then ONE SendMessage to the hub.

## Decisions I made (reverse by editing the brief/commit)
- Branch/worktree created by me with `git worktree add -b lora-fable40-p2b-meshclient ... main` (the session started in the main checkout); base `eb6c745` includes the hub's handoff doc, otherwise identical to `2763604`.
- F40-2A-2 strict rule (above), assigned to I-4's slot.
- Round 1 file ownership exactly as design section 10; `AppState` init compatibility is left to I-2 to choose (reported).

## Not verified
Real Bluetooth restore/`shared` (UNVERIFIED on device by design); the demo simulated run (round 3); 2E interplay (hub merges later).

## Next chat
Scope: Round 1 to the end (above). Precondition: read this file, then run `git status --short` and `git log --oneline -3` in the worktree. Report recipient: hub `local_257350c5-88a4-4ace-b175-6f245b315498`.
