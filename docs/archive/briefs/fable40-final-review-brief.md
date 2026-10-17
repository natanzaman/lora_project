# Brief: final Fable review of fable-40 (before tag 0.4.0)

Written by the lora hub (session local_257350c5), 2026-10-17. Wave 3 of `docs/briefs/fable40-p2.md` section 4; asked for in `docs/briefs/fable40-plan.md` section 5 (Natan, answer 5).

## Goal
MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. fable-40 is the set of 41 notes festy wrote about lora (`/Users/natanzamanzadeh/festy_app/build/handoff/lora-improvement-notes.md`). Phase 1 shipped in `0.3.0`; Phase 2 (2A API reshape, 2D store and simulator, 2B `MeshClient` and host glue, plus F40-2B-6 and a test flake fix) is merged on local `main` and will ship as annotated tag `0.4.0`, which breaks festy's API. This is the last review before that tag. Real bugs only: we want what would hurt festy or lose data, not style.

## Rules
- Read-only for code. Do not edit, stage, commit or build anything. The only file you write is `docs/briefs/fable40-final-review.md`.
- Do not run `swift build`, `swift test` or `tools/check.sh` (a gate is running in this checkout; a new build folder is a cold 0.5 GB build). Read, grep and `git` read commands only.
- Do not open any Bluetooth or serial connection, and do not read `~/.torahai-*.env` or any secret. Do not edit anything under `/Users/natanzamanzadeh/festy_app`.
- Grep first, then read the sections you need; read each file once.

## Read
1. The notes file above (55 lines), and `docs/briefs/fable40-plan.md` section 1 (status table) and 5.
2. `docs/briefs/fable40-p2.md` sections 2 and 3 (decisions and triaged items) and 6 (Natan's answers).
3. `decisions.md`: F40-* entries (F40-1 to F40-9, F40-D1, F40-D2, F40-2A-*, F40-2B-*), and the Deferred findings section headers.
4. `docs/festy-integration.md`, the 0.4.0 / "Coming in 0.4.0" part and the `MeshClient` and crew epoch parts: this is what festy will code against.
5. The diff: `git diff --stat efedf11..main -- Sources App`, then the parts you need. Priority: `0.3.0..main` (Phase 2), which no whole-diff review has seen yet: `Sources/MeshKit/AppSupport/` (`MeshClient*`, `PairingState`, `CrewEpochGate`, `NodeDiscovery`), `Delivery/`, `Session/`, `Location/`, `Simulation/`, and the demo app's port onto `MeshClient` under `App/`. Earlier exit reviews (`docs/archive/briefs/fable40-p2a-exit-review.md`, `fable40-p2b-exit-review.md`) list what was already found and fixed; do not re-report those unless the fix is wrong. <!-- check-secrets: allow (archive file path, not a key) -->

## Questions
1. Notes coverage: for each of the 41 notes, is it done at `main` as the status table and `decisions.md` say? Only list the ones that are not (with file:line), plus any marked "done" whose fix is incomplete.
2. Bugs in the Phase 2 code: lifecycle and ordering hazards in `MeshClient` (start/stop/pair/unpair/setCrew/adopt, crew epoch switch points, teardown waits), delivery data loss or duplicate sends, store migration or quarantine mistakes, position and accuracy mapping errors, `restored(central:matching:)` timeouts, and anything in the demo port that shows a host would misuse the API.
3. API and docs: places where `docs/festy-integration.md` or doc comments disagree with the code, or where a host following the docs would get it wrong.

## Output: `docs/briefs/fable40-final-review.md`
- First line `# Final Fable review of fable-40 (efedf11..<main short hash>)`, then a 3-line summary.
- Numbered findings `FR-1`, `FR-2`, ... Each: severity (blocker / should-fix / minor), file:line, what goes wrong in a concrete scenario, how you confirmed it (code read, trace, or "plausible, not traced"), a proposed fix, and a regression test idea. Most severe first.
- A short "Checked and fine" list of the risky areas you read and found no problem in, so the hub knows what was covered.
- A "Not checked" list.
Reply to the hub with the file path and the count of findings per severity, nothing more.
