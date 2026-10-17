# Brief: post-Phase-4 Fable review of lora (fable-40 Phase 2 input)

Written by the lora hub (session local_257350c5), 2026-10-16. Start condition for fable-40 Phase 2 (`docs/briefs/fable40-plan.md` section 4).

## Goal
MeshKit `0.3.0` (tag on `5e7085d`, main `036dfc8`) closes Phase 4 (field reliability) and carries fable-40 Phase 1. Fable-40 Phase 2 reshapes the API and the host glue for festy (tag `0.4.0`). Before the hub writes the Phase 2 plan, review lora as it stands now, so Phase 2 is planned against the real code and not against the 2026-10-14 notes.

## Rules
- Read-only. Do not edit, stage, commit or build anything. The only file you write is the findings file below.
- Do not run `swift build`, `swift test` or `tools/check.sh` (each new build folder is a cold 0.5 GB build). Read and grep only.
- Do not open any Bluetooth or serial connection, and do not read `~/.torahai-*.env` or any secret.
- Read each file once; grep first, then read the sections you need.

## Read
1. `docs/briefs/fable40-plan.md` sections 1 (status table), 4 (Phase 2 groups 2A to 2D) and 5 (decisions).
2. `/Users/natanzamanzadeh/festy_app/build/handoff/lora-improvement-notes.md` (the source notes; read only).
3. `CLAUDE.md` (repo) Layout and Conventions only.
4. `decisions.md`: the Deferred findings section, and P4-18, F40-1 to F40-9, F40-D1, F40-D2.
5. The code areas Phase 2 touches, at `main`: `Sources/MeshKit/Delivery/`, `Session/`, `Location/`, `NodeConfig/` (listen-only, #20), `AppSupport/`, `Simulation/`, and `App/Model/MeshRuntime*.swift` (host glue, #1). For what Phase 4 changed, `git diff --stat efedf11 main -- Sources App` and then only the parts you need.

## Questions
1. For every Phase 2 item in section 4 (#1, #3, #5, #6 rest, #10, #12, #15, #16, #17, #18, #19, #20, #23, #24, #27, #28, #34, #38): is it still needed at `main`, and is its group and scope still right after Phase 4? Say "still needed", "partly done (what is left)", "done" or "drop (reason)", with file:line evidence.
2. New findings that Phase 2 should take in: API shape problems a host (festy) will hit, duplicated host logic, state machine or lifecycle hazards in the areas above, test-support gaps that block Phase 2. Each gets a proposed home: group 2A to 2D, a new group 2E, "Phase 4 / wire format: back to the lora hub", or "drop".
3. Ordering and risk: which group should go first, which ones share files (they must not run in parallel), and where the 2B design pass needs a decision from Natan.

Stay inside Natan's rule: wrap up and clean up existing work, only real bugs; new ideas become separate initiatives (mark them "separate initiative", do not fold them into Phase 2).

## Output
Write `docs/briefs/fable40-post-p4-review-findings.md`:
- Header: date, `main` hash you read, model you ran on.
- Table 1: Phase 2 item | status at main | evidence (file:line) | group (kept or moved) | note.
- Table 2: new finding id (R1, R2, ...) | severity (contract-breaking, security, data-loss, bug, minor, design) | file:line | what | why it matters | proposed home.
- Ordering and shared files: a short list.
- Open questions for Natan: numbered, each with your recommendation first and one line of why.

Then reply with at most 15 lines: the file path, counts per table, the top 3 findings, and the open questions.
