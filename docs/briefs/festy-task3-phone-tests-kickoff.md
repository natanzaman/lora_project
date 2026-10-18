# (lora 0.5.0) Task 3: phone tests with Natan (kickoff)

festy_app uses MeshKit for off-grid crew texting and locations. festy main d2b972f (pushed 2026-10-18) runs MeshKit 0.5.0: shared location policy (rules 1-17), radio clock write, FR-1/6/7, Fable review fixes, and festy's RV2-1 background GPS mode. Everything up to here is verified in tests and the simulator only. This task runs it on real phones and nodes with Natan, records the results, and fixes what breaks. It is the last step of Natan's 2026-10-17 order (MeshKit 0.5.0, festy adopts it, phone tests). Report recipient: the lora hub, local_257350c5-88a4-4ace-b175-6f245b315498 (one SendMessage when done, or earlier only when blocked on a decision).

## Read first
- `~/festy_app/CLAUDE.md` (build, device install, diagnostics log, push rule: push only when Natan says so).
- `~/festy_app/docs/mesh-acceptance.md`: the acceptance table (sections A-E, all UNVERIFIED). Results go in its Status cells: date, phones, result.
- `~/lora_project/docs/briefs/festy-adopt-0.5.0-fable-review.md` RV2-1 (hardware check B) and "Not checked".
- `~/lora_project/docs/hardware.md`: nodes A, B (T1000-E) and R (T-Echo Plus), layout crew-only, "Secrets handling".
- `~/lora_project/decisions.md`: the UNVERIFIED list of P2E and "0.5.0 Fable review triage".

## Rules
- Natan does every hardware step. Give them to him as a numbered list, one action per line, with what to look for. Keep each batch short; wait for his result before the next batch.
- Never print, photograph, log or copy an invite, QR, PIN, PSK or key. Raw captures stay in `~/lora_hw_private/`.
- Never send or confirm an SOS, and never ask Natan to.
- Fix a bug where it lives: a festy bug is fixed here (regression test first, Opus high review of the fix in a fresh context); a MeshKit bug goes to the hub with the evidence (log lines, steps), not patched in festy.
- Work in a festy worktree, branch `festy-task3-phone-tests`. festy main has another chat's uncommitted `docs/multi-crew-plan.md`: never touch it.
- Gate before any commit: FestyCore `swift test` and the iOS build, as festy's CLAUDE.md gives them.

## Step 0 (before Natan starts, simulator, no hardware)
The Fable review asked for this before Task 3: run the iPhone simulator with `-mock -mockCrew -mockMesh -meshNodePrimary` and confirm `my location source=node` in the diagnostics log (the selector's switch end to end; the mock node must send a stamped own position). If the mock node sends no stamp, say so and fix the mock (festy owns it). Record the result in the "Simulator checks" table.

## Hardware checks
Run the existing rows A-E that 0.5.0 touches first (A1-A5, B3, C1, C3), then add and run a section F for 0.5.0:

| # | What | Expected |
|---|---|---|
| F1 | Radio clock: a node with no GPS time (indoors, fresh boot) connects to a phone | festy writes `set_time_only`; the firmware accepts it without a passkey, inside the open edit transaction, and leaves it alone when it already has GPS time |
| F2 | Own-position stamps: node with a GPS lock, then moved indoors until it loses lock | position packets carry the GPS time; after lock is lost the old stamp is kept and the crew marker ages ("last seen") instead of looking live. Record whether stamps are always GPS time: it decides whether rule 10 can go |
| F3 | Own-position cadence | the node sends its own position about every 120 s (count packets in the log over 10 min) |
| F4 | Background reconnect (F40-FR-1), including right after a same-launch pairing: phone locked, node power-cycled or walked out of BLE range and back | the link comes back without opening festy; no connect timeout on the restored link (note how long it takes) |
| F5 | Check B (RV2-1): DEBUG build `-meshNodePrimary`, node ready, app in the background, node powered off for 6 min | `live/` and the `my location source=phone` log line resume without foregrounding; then node back on, source returns to node |
| F6 | Location policy on the map: one member seen both via mesh and the cloud | the newer fix wins; "via mesh" label right; accuracy circle matches the node's precision bits (`coarseAccuracyM`); the source switch holds (no flapping); a marker ages and reads "last seen" after 15 min; arrow and finder hand over to the phone fix when the node's fix goes stale |
| F7 | Fixed-position node (RV-3): set a fixed position once on node R | its marker reads "last seen <days>", not live |
| F8 | Store swap (0.4.0 `AtomicJSONFile`): a phone paired on the old build is updated to this build | still paired, same crew key, no re-pair asked |
| F9 | Receipts under load: 10 quick messages in a row between two offline phones | every message arrives once; receipts within the retry limit |

Not on this list but known: Precise finder (E1) is a separate design question; RV2-2 (`allowed` read at build) only matters once a UI toggle exists.

## Done
- Every row above has a Status cell with date, phones and result, or a written reason it could not run.
- Bugs found: festy ones fixed and gated on the branch; MeshKit ones reported to the hub.
- Branch merged into festy main (rebase first, `--no-ff`); push only on Natan's word.
- Handoff written; one report to the hub with the handoff path and a 3-5 line result.
