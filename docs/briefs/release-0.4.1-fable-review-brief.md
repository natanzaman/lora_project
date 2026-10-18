# Brief: Fable review of MeshKit 0.5.0 (P2E, before the tag)

Written by the lora hub (session local_257350c5), 2026-10-17, chat 12. Step "Fable review" of `docs/briefs/release-0.4.1-plan.md` (Natan: "add a Fable review after task one"). The release is 0.5.0, not 0.4.1: Natan let P2E break the location API (festy is the only host and does not use the selector yet).

## Goal
MeshKit gives festy_app off-grid crew texting and locations over Meshtastic LoRa. P2E (merged on local `main` at `168e1c3`, not pushed or tagged) adds one shared location policy (17 rules) to MeshKit, sets the radio's clock on connect, and fixes F40-FR-1 (reconnect bound), FR-6, FR-7 and a test flake. festy adopts it next (Task 2) and deletes its own policy. This is the last review before tag `0.5.0`. Real bugs only: what would hurt festy, freeze or misplace "my location", hide or misdate a crew position, break reconnects, or lose data. Not style.

## Rules
- Read-only for code. Do not edit, stage, commit or build anything. The only file you write is `docs/briefs/release-0.4.1-fable-review.md`.
- Do not run `swift build`, `swift test` or `tools/check.sh` (a gate is running in this checkout). Read, grep and `git` read commands only.
- No Bluetooth or serial connections; do not read `~/.torahai-*.env` or any secret; do not edit anything under `/Users/natanzamanzadeh/festy_app` (reading festy's `Sources/FestyCore/MyLocationPolicy.swift`, `MeshFix.swift`, `MeshSupport.swift`, `App/Mesh/MyLocationDirector.swift` for comparison is fine).
- Grep first, then read the sections you need; read each file once.

## Read
1. `docs/briefs/location-policy-draft.md` (the policy of record: 17 rules, Natan's decisions on rules 10, 15, 17).
2. `docs/briefs/fable40-p2e.md` (the brief, with Natan's API rule) and `docs/handoff-2026-10-17-fable40-p2e.md` (what was built, decisions, exit review table, UNVERIFIED list).
3. `docs/briefs/fable40-p2e-review-fixes.md` (exit review findings 1-7, all fixed in `4b9ce63`; do not re-report unless the fix is wrong) and `decisions.md` entries P2E and P2E-D1.
4. `docs/festy-integration.md`, the "0.5.0 changes" section: what festy will code against.
5. The diff: `git diff --stat 0.4.0..main -- Sources App Tests`, then the parts you need. Priority: `Sources/MeshKit/Location/` (`LocationPolicy`, `LocationSourceSelector`, `NodePosition` time helpers, `NodeLocationSource`), `Session/Session.swift` (radio clock, FR-7 replay), `Transport/BLE/BLETransport.swift` (FR-1), `AppSupport/MeshClient.swift` (FR-6, clock switch), the demo wiring under `App/Model/`.

## Questions
1. Policy vs the draft: does the code do each of the 17 rules as the draft says (with the decisions in the P2E handoff: rule 6 judged by precision bits when present, 60 m only without bits; rule 10 split into `checkedFixTimeMs` for crew and `myFixTimeMs` for my own radio)? List every rule the code gets wrong or misses, with file:line.
2. Selector state machine: races between source start/stop, the 15 s re-check timer, the 60 s hold wake, setters called during a switch, stop during a switch; can both GPS sources run at once; can "my location" freeze or go blank; is `ShownLocationFix` aging / "last seen" correct across switches and restarts.
3. Time trust (rule 10): can a fast or wrong radio clock make an old fix look fresh, for my own radio or for a crew member; can a genuinely live position be dropped or dated wrong; are NodeDB copies handled as rule 15 wants (old positions stay, never shown as live).
4. Radio clock (rule 17) and FR-1: ordering vs the handshake and `NodeConfigExecutor`, the owed write after a restart hold, reconnect behaviour; FR-1 bound only before a transport's first link, and any path where a reconnect now hangs for ever where it should fail.
5. The P2E handoff's own challenges: crew markers clamp genuinely old GPS stamps on live packets; rules 10/17 not in `spec/PROTOCOL.md`; P2E-D1 (a)-(e): agree or not, and severity.
6. API and docs: is the 0.5.0 list of breaking changes complete (vs tag `0.4.0`); does `docs/festy-integration.md` tell festy everything it needs for Task 2; do doc comments disagree with the code.

## Output: `docs/briefs/release-0.4.1-fable-review.md`
- First line `# Fable review of MeshKit 0.5.0 (0.4.0..<main short hash>)`, then a 3-line summary.
- Numbered findings `RV-1`, `RV-2`, ... Each: severity (blocker / should-fix / minor), file:line, what goes wrong in a concrete scenario, how you confirmed it (code read, trace, or "plausible, not traced"), whether it is a **policy or product question for Natan** rather than a bug (say so explicitly), a proposed fix, and a regression test idea. Most severe first.
- A short "Checked and fine" list and a "Not checked" list.
Reply to the hub with the file path and the count of findings per severity, nothing more.
