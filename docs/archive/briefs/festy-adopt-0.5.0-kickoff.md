# Kickoff: festy adopts MeshKit 0.5.0 (retargeted from the 0.4.1 kickoff by lora hub chat 12, 2026-10-17)

Plan: `docs/briefs/release-0.4.1-plan.md` (Task 2). MeshKit came out as `0.5.0`, not 0.4.1: the location API broke (Natan let it break: festy is the only host). Starts once tag `0.5.0` is on origin.

## Purpose
festy_app uses MeshKit for off-grid crew texting and locations; MeshKit is built for festy. festy pins `0.3.0` (exactVersion, `project.yml`). This phase moves festy straight to `0.5.0`: 0.4.0's reshape (`MeshClient`, `PairingState`, crew epoch, store on `AtomicJSONFile`) and 0.5.0's shared location policy (rules 1-17, radio clock, FR-1/6/7) plus the Fable review fixes. festy's own location policy is replaced by MeshKit's. Next comes Task 3 (phone tests, Natan on hardware), then a Fable review. Report recipient: the lora hub, local_257350c5 (one report, see below).

## Where it runs
- Repo `~/festy_app` (its own CLAUDE.md wins). Worktree branch `festy-adopt-meshkit-050`. festy `main` has an uncommitted `docs/multi-crew-plan.md` that belongs to another chat: do not touch, stage or commit it.
- Never edit `~/lora_project`; a MeshKit bug is fixed in MeshKit (memory "fix-where-bug-lives"): report it to the lora hub and wait, do not work around it in festy.
- Model: Opus medium orchestrator (integration glue); Opus high for the location switching and session lifecycle pieces; Opus high exit review from this brief plus the diff.

## Read first
- `~/lora_project/docs/festy-integration.md`: "0.4.0 breaking changes" (finished list; each item says what festy does), "Cross-cutting 0.4.0 notes", and "0.5.0 changes" with its **"What festy must do in Task 2"** list (items 0-5). That list is the location scope.
- `~/lora_project/decisions.md`: "Deferred findings" F40-FR-4, F40-2B-6 (F40-FR-1 is fixed in 0.5.0; background reconnect is a Task 3 phone test); P2E entries and "0.5.0 Fable review triage".
- `~/lora_project/docs/briefs/location-policy-draft.md` (rules 1-17; rule 15 "last seen").

## Scope
1. Bump the MeshKit pin to exactVersion `0.5.0`; fix every breaking source change per the doc (0.4.0 and 0.5.0 lists).
2. Crew epoch: follow the doc on switching crews (old delivery file removed for good; `send` may throw `noCrew` briefly during a switch or after a failed pairing: retry, no node error, F40-FR-4).
3. Subscribe to `events()` before `start()`.
4. Pairing storage: `FilePairingStateStore` only if nothing else festy reads lives in that file; else keep one writer (wrap festy's store, as the demo's `DemoPairingStore`) or give pairing its own URL.
5. Location, per "What festy must do in Task 2" items 0-3: `setsRadioClock: true` on festy's `Session.init` (or adopt `MeshClient`), a **done criterion**; build `NodeLocationSource` + `LocationSourceSelector` from the session; wrap `LocationManager` as the phone `LocationSource` (`fixTimeMs` never 0); push all setters on change; replace `MyLocationDirector`'s switching and delete `MyLocationPolicy`. Decide whether festy keeps seeding "my location" from its own NodeDB position on connect (today's `MeshSeedPolicy`): if yes, build `NodeLocationSource` with `session.positions(replayCurrent: true)`; record the choice.
6. Crew markers (item 4, rule 15): `NodePosition.checkedFixTimeMs(nowMs:)`; "last seen <time>" after 15 min (`LocationPolicy.lastSeenAfterMs`); never hide an old position.
7. Item 5: publish radio fixes with their accuracy (`accuracyM`), not -1 (`CrewModel.publishNodeFix`).
8. Snapshot v4: a 0.4.0+ build rewrites the delivery file as v4, which a 0.3.0 build moves aside (downgrade loses the queue). Note it in festy's release notes.

## Done when
- festy builds with 0 warnings and its own test command passes (run it yourself); package resolution shows MeshKit 0.5.0; `setsRadioClock: true` is set.
- Opus high review findings fixed (fix re-check for serious ones); committed on the branch (not merged to festy main: the lora hub asks Natan); handoff written; one report (SendMessage) to local_257350c5 with the handoff path and a 3-5 line result.

## Not covered (Task 3, phone tests)
- Invite/PIN after the store swap, receipt `want_ack` under load, real BLE restore, background reconnect (F40-FR-1), the location policy on the map, firmware accepting `set_time_only`, own-position cadence and GPS stamps (decisions.md UNVERIFIED list), and a fixed-position node whose `Position.timestamp` is set once now reading "last seen <days>" (RV-3).
