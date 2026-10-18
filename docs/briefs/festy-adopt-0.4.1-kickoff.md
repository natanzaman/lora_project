# Kickoff: festy adopts MeshKit 0.4.1 (written by lora hub chat 9, 2026-10-17; NOT started)

Plan: `docs/briefs/release-0.4.1-plan.md` (Task 2). Starts after MeshKit `0.4.1` is tagged (or `0.5.0` if the plan's version rule forced it: use that tag and its doc section).

## Purpose
festy_app uses MeshKit for off-grid crew texting and locations. MeshKit `0.4.0` (fable-40 Phase 2: `MeshClient`, `PairingState`, crew epoch, API reshape, store on `AtomicJSONFile`) and 0.4.1 (unified location policy, reconnect fix) are tagged; festy still pins `0.3.0` (exactVersion). This phase moves festy straight to `0.4.1`, replaces festy's own host glue with `MeshClient` where the doc says so, and replaces festy's location policy with MeshKit's. The lora hub (local_257350c5) is the one report recipient unless Natan names a festy hub.

## Where it runs
- Repo `~/festy_app` (its own CLAUDE.md wins). Worktree branch `festy-adopt-meshkit-041`. Never edit `~/lora_project`; a MeshKit bug is fixed in MeshKit (memory "fix-where-bug-lives"): report it to the lora hub.
- Model: Opus medium orchestrator (integration lifecycle glue); Opus high exit review from this brief plus the diff.

## Read first
- `~/lora_project/docs/festy-integration.md`, section "0.4.0 breaking changes" (the finished list; each item says what festy does) and "Cross-cutting 0.4.0 notes" and the "0.4.1" section (location policy, F40-FR-1 fixed).
- `~/lora_project/decisions.md` "Deferred findings": F40-FR-1, F40-FR-4, F40-FR-6, F40-FR-7, F40-2B-6.

## Scope
1. Bump the MeshKit pin to exactVersion `0.4.1`; fix every breaking source change (`DeliveryUpdate.record(DeliveryRecord)`, `MessagePayload`, renamed/reshaped APIs) per the doc.
2. Crew epoch rule: follow the doc on switching crews (old delivery file removed for good; `send` may throw `noCrew` briefly during a switch or after a failed pairing: retry, do not show a node error, F40-FR-4).
3. Subscribe to `events()` before `start()` (events before the subscription are not replayed).
4. Pairing storage: `FilePairingStateStore` only if nothing else festy reads lives in that file; it writes only the pairing keys and two writers on one URL quarantine each other. Otherwise keep one writer (wrap festy's own store, as the demo's `DemoPairingStore`) or give pairing its own URL.
5. Location: move festy onto MeshKit's policy (`LocationSourceSelector` with the 2E policy) and delete the policy in `festy_app/App/Mesh/MyLocationDirector.swift` (keep only host wiring).
6. Snapshot v4: a 0.4.0 build rewrites the delivery file as v4, which a 0.3.0 build moves aside (downgrade loses the queue). Note it in festy's release notes.
7. Location policy rule 15 (`docs/briefs/location-policy-draft.md`, Natan 2026-10-17): never hide an old position, mine or a crew member's; after 15 min label it "last seen <time>" (simple label; richer style later). Crew markers are festy's map.
8. Share a radio fix with festy's ± estimate (`MeshAccuracy`) instead of `horizontalAccuracy: -1` (`App/CrewModel.swift` `publishNodeFix`), so crew members and the arrival check get an accuracy.

## Done when
- festy builds with 0 warnings and its own test command passes (run it yourself); `swift package resolve` shows MeshKit 0.4.1.
- Opus high review findings fixed (fix re-check for serious ones); committed on the branch; handoff written; one report to the recipient.

## Not covered (Task 3, phone tests, in the plan)
- Invite/PIN after the store swap, receipt `want_ack` under load, real BLE restore, background reconnect after a same-launch pairing (F40-FR-1), the location policy on the map.
