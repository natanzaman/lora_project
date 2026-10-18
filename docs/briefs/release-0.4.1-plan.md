# Plan: MeshKit 0.4.1 (2E location policy + reconnect fix), then festy adoption, then phone tests

Written by lora hub chat 9, 2026-10-17. Status: **plan, not started.** Report recipient for every task: the lora hub, local_257350c5.

Layout (Natan, 2026-10-17): one hub (local_257350c5) and one session per task; each session uses subagents for its work. Fable reviews: once after Task 1 (before the tag) and once after Task 2, not per step (each review starts with an empty cache, so per-step reviews repeat the start-up cost and miss cross-step interactions).

## Purpose
festy_app gets crew texting and locations from MeshKit. 0.4.0 (fable-40 Phase 2) is tagged. Next, in Natan's order (2026-10-17): (1) MeshKit 0.4.1 with the unified location policy (2E) and the fixes that belong with it; (2) festy adopts that release; (3) the phone tests. Steering: real bugs only, fix where the bug lives (MeshKit bugs in MeshKit), rebase on main before push or merge, the hub merges, gates, pushes and tags.

## Task 1: MeshKit 0.4.1 (lora_project)

### Precondition (Natan)
- `docs/briefs/location-policy-draft.md` was rewritten 2026-10-17 (chat 11) as a festy vs MeshKit comparison, 17 rules with a recommended value each; Natan decided rules 10, 15 and 17 in chat. Natan sets Status `ready` (or tells the hub).
- From the edited table the hub writes `docs/briefs/fable40-p2e.md` and sends Natan a short outline for a yes.

### In scope
| Item | What | Source |
|---|---|---|
| 2E policy | One pure policy type in `Sources/MeshKit/Location/`. Inputs: phone fix, node fix + accuracy, link state, crew match, time since last switch, arrow/finder open, time since reconnect. Output: chosen source + aging flag. One test per table row. `LocationSourceSelector` uses it. | draft table; chat 7 handoff "2E brief" |
| F40-2A-1 | Accuracy gate (closed by 2E). | decisions.md |
| Radio clock | Rule 17: on every connect, send the phone's clock to the paired radio (admin `set_time_only`, in `Sources/MeshProto`, unused today). Outside `Sources/MeshKit/Location/` (session/connect code): the brief names the files. | location-policy-draft.md rule 17 |
| F40-FR-7 | `positions(replayCurrent: true)` keeps the stored origin's trusted time (`Session.swift` ~356-366, `NodePosition.swift` ~58-66; `SessionPositionTests`). | decisions.md |
| F40-FR-1 | BLE connect bound only on a transport's first connect (`BLETransport.swift:276`, `BLENodeDiscovery.swift:75-84`); tests with fake central + manual clock (second connect still pending at 21 s; pair, drop, +25 s still connecting). Own commit, may be its own worktree `lora-fable40-fr1-reconnect-bound`. | decisions.md; final review FR-1 |
| F40-FR-6 | Emit `.storageFailed(file: .deliveryQueue, operation: .load, code: "quarantined")` when the no-engine read finds a quarantined file. Small, additive. | decisions.md |
| Parallel flake | `MeshClientCrewTests` per-test temp directory (test only). | decisions.md |
| Docs | festy-integration.md "0.4.1" section (what changed, festy follow-up per item); remove the F40-FR-1 known-issue line; close entries in decisions.md. | |

### Optional (orchestrator's call, say which in the report)
- F40-2B-6 deferred part (late `session.stop()`/`stopConnectGuard()` after `stop()`), F40-2A-2 age line via `trustedFixTimeMs` if `CrewMemberRow` is touched anyway.

### Out
- F40-FR-4 as code: a new `MeshClientError.crewSwitching` case breaks hosts that switch exhaustively over the enum, so it would force 0.5.0. Stays doc-only (already documented "retry").
- festy (Task 2), LIC1 (licensing, Natan's, before festy's public release), meshctl/NodeConfig/spec items.

### 0.4.1 or 0.5.0: the rule
**Update (Natan, 2026-10-17, chat 12):** festy is the only host and does not use the location selector yet, so P2E may change the location API freely where that is simpler for festy (no dead parameters kept); any public break makes the release 0.5.0, and the tag, Task 2 and these docs use that number. The original rule follows. MeshKit is pre-1.0 and has bumped the minor version for breaking changes (0.3.0 → 0.4.0). So **0.4.1 if every 0.4.0 host still compiles unchanged and keeps its data**; otherwise 0.5.0. Breaking means: a removed or renamed public symbol, a new case on a public enum hosts switch over (`LocationSourceSelector.Active`, `MeshClientError`, `MeshClientLink`, `DeliveryUpdate`, ...), a new init parameter without a default, a changed snapshot/file format an older build cannot read. Design rules that keep 2E at 0.4.1: the aging flag is a new property or stream, not a new `Active` case; new `LocationSourceSelector.init` parameters have defaults (today: `handoverDelayMs = 15_000`, `nodePaired = true`); FR-1 changes behaviour inside `BLETransport` (or adds a defaulted config field), not `connectTimeoutMs`'s type. Behaviour changes (accuracy gate, 60 s switch hold) are allowed in 0.4.1 and listed in the release notes. The orchestrator checks this before the exit review and states the verdict; if something must break, it stops and asks the hub (Natan decides 0.5.0).

### Session
- "(fable-40) P2E: unified location policy (0.4.1)", worktree branch/name `lora-fable40-p2e-location-policy`, from main.
- Models (Natan, 2026-10-17: "if some of them can be done with Sonnet without, you know, losing anything ... that's good"):

| Part | Model, effort | Why |
|---|---|---|
| P2E brief and outline | Hub (Opus high) | Judgment; hub has the context |
| Orchestrator | Opus medium | Splits and coordinates; little design |
| Location policy + selector (rules 1–17, what the map shows) | Opus high implementer | State machine |
| F40-FR-1 reconnect bound | Opus high implementer | Transport lifecycle |
| Radio clock on connect (rule 17) | Opus medium implementer | Small connect-path glue; order vs the handshake matters |
| F40-FR-6, F40-FR-7, parallel flake (one batch) | Sonnet medium implementer | Small, fully specified; one run, not three |
| Docs (festy-integration 0.4.1, decisions.md) | Sonnet medium | Written from the diff |
| `tools/check.sh`, soak runs, waits, failed-log reading | Haiku (`waiter`, `meshkit-verifier`) | Mechanical; keeps long output out of Opus |
| Exit review | Opus high `meshkit-code-reviewer`, fresh context, brief + diff | Standing rule |
| Fix re-check | Opus medium `meshkit-code-reviewer` | Small diff |

- Commands: a command with long output or a long wait (the gate, soak runs, builds) goes to Haiku, which returns only the result lines. A short command (git status, a grep, one quick test) stays in the agent that needs it: a Haiku agent start costs more than the call, and implementers run their own tests because they need the failures to fix them.
- Done: `tools/check.sh` ALL CHECKS PASSED on the branch rebased on main; review findings fixed; handoff; one report to the hub. Hub: merge `--no-ff`, gate, push. **No tag yet**: the Fable review below comes first.

### Fable review (after the merge, before the tag)
Natan, 2026-10-17: "add a Fable review after task one".
1. Hub writes `docs/briefs/release-0.4.1-fable-review-brief.md` (scope `0.4.0..main`, the 0.4.1 plan, the location policy draft, the P2E handoff) and launches a read-only reviewer subagent on Fable, high effort, like the fable-40 final review (`docs/briefs/fable40-final-review.md`). Findings use blocker / should-fix / minor, written to `docs/briefs/release-0.4.1-fable-review.md`.
2. Triage (Natan's rule):
   - **Blocker and should-fix**: fixed without asking, unless the finding is a real policy or product question; those go to Natan. Fixes: one `implementer` (Opus high for the location state machine or transport lifecycle, Sonnet for docs and simple fixes) in a worktree `lora-0-4-1-review-fixes`, regression test first; `code-reviewer` fix re-check (Opus medium) for each blocker or serious should-fix; hub merges, gates, pushes.
   - **Minor and nits**: not fixed; listed to Natan, who decides which to fix before the tag.
   - Hub reports to Natan: review passed or not, what was fixed (commits), the policy questions, the minor list.
3. Natan's go → hub tags `0.4.1` (or `0.5.0`) and pushes the tag. Only then Task 2 starts: Task 1 must be fully complete first.

## Task 2: festy adopts the new release (festy_app)
Kickoff: `docs/archive/briefs/festy-adopt-0.5.0-kickoff.md` (retargeted to 0.5.0: one jump from festy's 0.3.0 pin, includes the 0.4.0 breaking changes plus 0.5.0, and festy then deletes its own `MyLocationDirector` policy in favour of the MeshKit one). Starts after Task 1's tag (Fable review done, Natan's go).
- Fable review after Task 2 too (Natan, 2026-10-17): read-only, Fable high, scoped to festy's adoption diff (crew switching, pairing storage, location wiring: where the fable-40 review found FR-2/FR-3). Same triage as Task 1. Task 3 starts only after it.

## Task 3: phone tests (Natan, with a hub or test chat)
After Task 2 builds on a phone. Checklist written 2026-10-18: `docs/briefs/festy-task3-phone-tests-kickoff.md`, from: festy invite/PIN after the store swap; receipt `want_ack` under load; coarse accuracy vs firmware; real BLE state restore; background reconnect after a same-launch pairing (F40-FR-1, now fixed: verify); the 2E policy on the map (switch hold, aging marker, "last seen" after 15 min, arrow/finder → phone); whether the radio sends its own position on every 120 s fix; whether position timestamps are always GPS time (decides whether rule 10 can go); whether firmware accepts the phone's time (rule 17) while it has GPS time. Hardware steps as a numbered list; never print invites or PINs; never confirm an SOS.
