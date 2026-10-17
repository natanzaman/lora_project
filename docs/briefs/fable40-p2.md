# Plan: fable-40 Phase 2 (API reshape and host glue, tag `0.4.0`)

Hub: lora hub, session local_257350c5. Written 2026-10-16 against `main` `036dfc8` (tag `0.3.0` on `5e7085d`). Supersedes `fable40-plan.md` section 4. Inputs: `fable40-plan.md` (sections 1, 4 to 6), the post-Phase-4 Fable review `docs/briefs/fable40-post-p4-review-findings.md` (Table 1 = item status with file:line evidence, Table 2 = findings R1 to R15; group briefs cite it instead of retyping). **Status: approved by Natan 2026-10-16 (section 6); Wave 1 started.**

## 1. Start conditions

| Condition | State |
|---|---|
| 4c-3 committed, `0.3.0` tagged and pushed | done (`108109a`, tag on `5e7085d`) |
| Phase 1 merged | done (in `0.3.0`) |
| Post-Phase-4 Fable review done, findings named | done (`fable40-post-p4-review-findings.md`) |
| festy on `0.3.0` | done: festy main `214e9e9` (merge, not pushed; festy gate on the merge 260 tests 0 failures, Simulator build succeeded) |

## 2. Decisions (Natan, 2026-10-16)

Word for word: "1. okay sounds good. 2. okay 3. okay 4. okay sound good. the more paraleling we can do the better , while staying efficient and accurate/correct. (automation is amazing too) 5. okay great fix. i think if this is a fix that can slide into our plugin, then yeah probably. that should be our MO most of the time anyways I'd say. unless its better put in festy alone?"
- 1: #20 (listen-only guard) dropped; group 2C is gone. A separate initiative only if festy ships a listen-only mode.
- 2: #27 (roster vectors without `from_node 0`) dropped.
- 3: `Session` keeps the last connect `Error`; `ProbingTransport` is deleted; only the `NodeDiscovery` protocol and `BLENodeDiscovery` move into MeshKit.
- 4: run as much in parallel as stays correct (section 4 waves).
- 5: R1 is fixed in MeshKit (2A). Standing rule, now in lora and festy `CLAUDE.md`: fix a bug where it lives; festy never works around a MeshKit bug.

## 3. Items and findings, triaged

Phase 2 items (status from Table 1; all re-checked at `036dfc8`, none done):

| # | Item | Group |
|---|---|---|
| 3, 28, 34 | Payload enum in `OutboundMessage`, one `DeliveryUpdate.record` case, body table in `attempt()` | 2A-del |
| 38 | `AnnounceResult.cancelled` (additive) | 2A-del |
| 16, 18 | async `positions(replayCurrent:)` with an origin tag | 2A-pos |
| 5 | `altitudeM` to `Double?`, coarse `accuracyM` from `precisionBits` | 2A-pos |
| 6 rest | `FileDeliveryStore` onto `AtomicJSONFile` | 2D |
| 15 | `Friend.positionTimeMs` (also sets `lastHeard`) | 2D |
| 1 | `MeshClient` facade for phone hosts | 2B |
| 12 + 24 | `NodeDiscovery` + `BLENodeDiscovery` (one central per process) into MeshKit | 2B |
| 10 | Scripted world into `MeshKit/Simulation` (entries, scan, friends, `setCrew`) | 2B |
| 17 + 23 | Lean pairing state split from the demo's `AppState` | 2B |
| 19 | `BLETransport.restored(central:) async` | 2B |
| 20, 27 | dropped (decisions 1, 2) | none |

Review findings:

| Id | Triage |
|---|---|
| R1 `handleInbound` not gated on `stopped` | 2A-del, test first (stop, feed a packet, assert no persist) |
| R2 festy-integration.md 60 s | done by the hub (`docs/festy-integration.md:67`) |
| R3 stale node fix shown as fresh | 2A-pos, solved by #18's origin tag; test pins it |
| R4 three origins | 2A-pos: origin cases `nodeInfo`, `packet`, plus `replayed` if replay is kept |
| R5 host refetches `nodes()` per position | 2B design input |
| R6 meshctl stays on the primitives | 2B scope: `MeshClient` is for phone hosts only |
| R7 `OutboundMessage` persisted verbatim | 2A-del done criterion: snapshot version 4, a committed v3 fixture (and v1, v2 if the decoder keeps them) loads with queue and replay window intact |
| R8 connect error lost in `Session` | split: 2A-pos adds the last connect `Error` on `Session` (additive); 2B deletes `ProbingTransport` |
| R9, R10 | dropped with #20, #27 |
| R11, R12 | merged into #12 and #10 (2B) |
| R13 lean `AppState` is a new on-disk shape | 2B done criterion: today's `app-state.json` fixture loads into the lean type |
| R14 no Session+engine+executor rig | 2B first step: `MeshClientRig` in `Tests/` |
| R15 `PacketSender` link states | dropped (stays with B14); 2A must not widen `PacketSender` |

Not in Phase 2 (unchanged): B14 + FR1, FR2, T1, AL1, N72, N74, busy-channel receipt test (P4-18), multi-crew (#41).

## 4. Waves

**Wave 1, in parallel (3 workers):**
- **2A** session `(fable-40) P2A: API reshape`, worktree branch `lora-fable40-p2a-api-reshape`. Orchestrator Sonnet high (project rule); implementers **Opus high** (delivery state machine; `fable40-plan.md` decision 5 overrides the project's Sonnet default), two in parallel on disjoint files:
  - 2A-del: `Delivery/DeliveryTypes.swift`, `Delivery/DeliveryEngine.swift`, `DeliverySnapshot` in `Delivery/DeliveryStore.swift` (version and decoder only, above the `FileDeliveryStore` doc comment), every `.record` switch site from `docs/briefs/checklist-enum-cases.md` (Diagnostics, `meshctl/CLIFormat.swift`, `App/Model/MeshRuntime+Events.swift:277-310`), tests, v3 fixture under `Tests/MeshKitTests/Fixtures/`.
  - 2A-pos: `Session/Session.swift`, `SessionTypes.swift`, `SessionMapping.swift`, `Location/*`, `AppSupport/NodeGpsState.swift`, `StatusSummary.swift`, the `NodePosition` users in `meshctl/CLIFormat.swift` (after 2A-del, same file: sequential), `App/Model/MeshRuntime+Events.swift` position lines (after 2A-del), `App/Platform/CoreLocationProvider.swift`, `App/Debug/SimulatedPhoneLocationProvider.swift`, tests. `NodePosition` stays decodable from today's JSON (an Int altitude decodes into the new type: fixture test).
  - Large phase: two chats per project `CLAUDE.md` (implement + gate, then exit review + fixes). Exit review `meshkit-code-reviewer` Opus high. `docs/festy-integration.md` gets a "0.4.0 breaking changes" section; `checklist-enum-cases.md` gains the new cases.
- **2D** session `(fable-40) P2D: store and simulator`, branch `lora-fable40-p2d-store-sim`. Orchestrator Sonnet high; implementers in parallel: store move **Opus high** (data-loss class; keep the store's own policy: quarantine a newer version, F40-4, F40-D1), #15 Sonnet high. Files: `FileDeliveryStore` part of `Delivery/DeliveryStore.swift` only (never `DeliverySnapshot`), `Simulation/SimulatedNode.swift`, `SimulatedNode+Firmware.swift` (Friend and dump time only, not `NodePosition` construction, which 2A-pos may change), tests. Exit review Opus high.
- **2B design pass** by the hub: one read-only Agent (Opus, high) writes `docs/archive/briefs/fable40-p2b-design.md`: `MeshClient` API (one event stream; R5, R6), lean pairing state and its migration (R13), `NodeDiscovery` in MeshKit and `ProbingTransport` removal (R8), scripted world shape (#10, R12), `restored(central:) async` (#19), the `MeshClientRig` (R14), the implementer split and files. It designs against the 2A target shapes in this brief. The hub checks it against 2A's merged result; Natan approves it before 2B starts.

**Shared file between 2A and 2D:** `Delivery/DeliveryStore.swift`, disjoint regions as listed. The hub merges 2A first, then 2D, and reruns the full gate on each merge. Docs (`docs/festy-integration.md`, `decisions.md`, `plan.md`, `checklist-enum-cases.md`): each group edits only its own section; the hub resolves by hand.

**Wave 2:** **2B** session `(fable-40) P2B: MeshClient and host glue`, branch `lora-fable40-p2b-meshclient`, from `main` after 2A and 2D are merged. Orchestrator Sonnet high; implementers **Opus high**, in parallel where the design's file split allows (at most three, `.build-impl-1..3`): rig + `MeshClient`; lean pairing state; `NodeDiscovery` move + `restored async`; scripted world. Then one implementer ports the demo App onto `MeshClient` and deletes the ported code. 2B never edits `DeliveryEngine` or `Session`; anything needed there goes back to the hub as a 2A follow-up. Two chats; exit review Opus high.

**Wave 3:** the final Fable review (`fable40-plan.md` section 5: one read-only Agent, Fable, high, over `efedf11..` the 2B merge, against the festy notes file) into `docs/briefs/fable40-final-review.md`; the hub triages it (fix chat or deferred). Then tag `0.4.0` and push on Natan's go. Then a festy phase adopts 0.4.0 (`fable40-plan.md` section 6 second bullet, plus festy's deferred roster-overwrite follow-up, `festy_app/docs/mesh-integration-plan.md` Phase 10).

## 5. Every group

- Starts from the hub's current `main`; the session prompt names this file, its group section, the findings file and the report recipient local_257350c5. Session names and branches as above.
- Tests first for every behaviour change; `tools/check.sh` full gate on the staged tree before commit; exit review triaged per project `CLAUDE.md`; fix re-check (Opus medium) for any data-loss fix.
- Commits on its branch only, never pushes, never merges. Handoff per project `CLAUDE.md`; one SendMessage to the hub with the handoff path and a 3 to 5 line result.
- The hub reads the diff and the handoff, rebases the branch on current `main` in the group's worktree (`git rebase --rebase-merges main`; for 2D this brings in 2A), reruns the full gate there, then merges with `git merge --no-ff` and reruns the gate on `main`. Standing go-ahead (section 6): no ask per merge. Global git hooks refuse a merge into `main` that is not rebased.

## 6. Natan's answers (2026-10-16, word for word)

1. Standing go-ahead for merges (the hub merges each group into lora `main`, no push, after its gate, exit review and the hub's gate on the merge, then starts the next wave without asking): "yes please".
2. 2B design approval: "give me a brief outline maybe of the simple things and a simple (tiny more informative than brief) of more complicated things, but report what was done/chosen". So the hub sends Natan the design as an outline (one line per simple choice, a few lines per complex one, each saying what was chosen) and waits for his yes before 2B starts.
3. Pushing: "make sure to rebase on main before pushing to main (always rebase on main before pushing to main, same with merging always. if this isnt enforced ,it should be.)". Pushed lora `310ed8a` and festy `214e9e9` (both fast-forwards of origin). The rule is in the global `CLAUDE.md` Git section, enforced by global git hooks.
