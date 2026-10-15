# Kickoff prompt: Phase 4c chat 1 (receipt path, burst limits, meshctl harness)

The user approved `docs/briefs/phase4c-plan.md` and answered its section 8 decisions on 2026-10-14 (filled in below). Paste everything below the line into a new chat in `/Users/natanzamanzadeh/lora_project` (orchestrator: Sonnet 5.5, high effort, unless the user picks another model).

---

You are the orchestrator for **Phase 4c chat 1** of MeshKit (`/Users/natanzamanzadeh/lora_project`). Goal: fix the receipt path the Phase 4b bench found broken (texts arrive, confirmations do not), add the tooling the next bench session needs, and leave the tree gated and handed off. Chat 2 does the exit review; do not run it here.

**User decisions (2026-10-14):** S1 yes (re-receipt limit 20 s); S2 yes (a refused receipt envelope's entries rejoin the pending list and are resealed into a new envelope written to the phone's own node); B12: knobs now, bench arms choose the default later; B13 yes (raised level: 4 attempts, factor 2); slot reserve yes (4 slots kept for receipts); B1 probe yes; N50 fallback limit yes; models: **no Fable anywhere, every Fable role runs on Opus** (table below); receipt ids in the phone log yes; B11 yes; tag `0.3.0` after 4c-3. Record each in `decisions.md` with how to reverse it.

## Read first (once each; grep, then the sections you need)
1. `CLAUDE.md` (agents, models, briefs in `docs/briefs/`, gate, handoff format) and `docs/hardware.md` standing rules (never print or screenshot an invite, PIN or key).
2. `docs/briefs/phase4c-plan.md` (the plan: findings with file:line, batches, file ownership, tests, decisions). It is the source of truth for scope.
3. `docs/phase4-bench-session.md` sections "Findings" and F1/F2b, read-only. If it or `docs/handoff-2026-10-14-phase4b.md` is missing in your tree, read it from `/Users/natanzamanzadeh/lora_project/docs/` and do not commit it (another chat owns it).
4. `spec/PROTOCOL.md` section 11 ("Receipts", "Re-receipts", "Text send"), `decisions.md` (N50, Deferred findings, the 2026-10-14 notes), `docs/testing-map.md`.

## Rules for this chat
- No hardware: no `meshctl` against a port, no `devicectl`, no serial, no Bluetooth. Tests use `MockTransport`, ptys and the BLE fakes.
- Raw bench logs in `~/lora_hw_private/phase4b/` are read by structure only (kinds, timestamps, counts, ids); never print text bodies, keys, PINs or invites.
- Spec first (CLAUDE.md "Spec changes"): write S1 and S2 into section 11, run `meshkit-spec-adversary` once on those paragraphs only, settle its findings (spec fix or a question for the user) before batch C starts, and pass its checklist path to batch C's implementer. No vectors change, so no Python reference run; say so in the handoff.
- Write each batch brief to `docs/briefs/phase4c-<batch>.md` (goal, files to read with spec section numbers, the exact files it may edit, tests first, done criteria, commands, its build folder). Never let two implementers edit the same file. Implementers report questions; they do not change decisions.
- Commit nothing until the user says so; stage your new files with explicit `git add <paths>` before the final gate (the secret scan reads the index). Never `git add -A`.

## Batches (order, agents and models as approved; defaults below)
| Batch | Scope | Agent / model / effort | Build folder |
| --- | --- | --- | --- |
| S | S1 + S2 in spec 11; spec adversary | orchestrator; `meshkit-spec-adversary`, Opus, high (the two paragraphs only) | none |
| D1 | Firmware notes Q1 to Q7 (read-only GitHub source, tag `v2.7.26.54e0d8d`) to `docs/briefs/phase4c-firmware-notes.md` | general-purpose, Sonnet, medium | none |
| A1 | meshctl H1 to H5 | `meshkit-implementer`, Sonnet, medium | `.build-impl-1` |
| B | B1 stale-zero probe (kind chosen from D1 Q1/Q5) + slot reserve | `meshkit-implementer`, Opus, high (state machine) | `.build-impl-2` |
| C | S1, S2, receipt knobs, B6 tests, receipt ids (C5), festy #32 | `meshkit-implementer`, Opus, high (S2 is data-loss class) | `.build-impl-2` (after B) |
| A2 | meshctl receipt knob flags | `meshkit-implementer`, Sonnet, medium | `.build-impl-1` (after A1) |
| D | B4, B8, B11, B13, app Debug launch args for the knobs | `meshkit-implementer`, Sonnet, high | `.build-impl-3` |
| E | `tools/field_report.py` new receipt fields | `implementer`, Sonnet, medium | none |

Start S, D1 and A1 in parallel. B starts when D1 has answered Q1 and Q5. C starts when S is settled and B's changes are in the tree. A2, D and E start after C (they use its knob and field names) and may run in parallel. Implementers that run in parallel use different build folders. After each batch, check `git status` shows only the files its brief allowed.

## Orchestrator-only work in this chat
- Structure-only log checks: which outbound record changed state at 11:01:02 in `jewsy-1107` (B6); packets received in the first 30 s after `ready` in the F3 force-quit runs (B10, `jewsy-1135`/`1140` vs `jewsy-1220`); `packet_heard` lines per hour across the phase4b logs (N55: close or keep).
- `decisions.md`: N-ids for B1 to B13, H1 to H5, S1, S2 (with the user's decisions and how to reverse each); the festy note #40 (NIDiscoveryToken archived is 297 bytes, over the envelope budget; over-mesh precise-find needs another design).
- `docs/festy-integration.md`: the `receiptsSent`/`receiptsReceived` shape change, the slot reserve, and the updated hand-over items 2 and 4.

## Gate and done criteria for chat 1
- `git rev-parse --short HEAD` and `git status --short`, then `tools/check.sh` (in the background if it blocks you). Iterate with `tools/check.sh --quick <TestFilter>`; the last full gate must be on the tree you hand off. On failure, send `meshkit-verifier` (Haiku) to pull the failing tests and first errors from `.build-check/logs/`.
- Done when: every batch's tests are written first and pass; the full gate passes (zero warnings, `swift test` x3, iOS Simulator build, Python vectors and unit tests, `field_report_test.py`, secret scan); the app builds; a Simulator check of the failed-no-receipt bubble and the B11 "arrived" label (`-SimulatedNode -SimReset -SimQuickJoin 1`; never confirm the SOS sheet, never screenshot an invite).
- Everything that needs a phone, a node or air is UNVERIFIED (B1 probe on firmware, every receipt arm, B8 on a phone, B10).

## Handoff (end of chat 1)
Stop after the gate and write one fenced markdown block, under about 60 lines, for chat 2: tree state (HEAD, uncommitted files by batch), gate result copied, spec 11 changes by paragraph with the adversary's findings and how each was settled, D1's answers to Q1 to Q7 (one line each), per batch the files changed and tests added, judgment calls, subagents (model actually used, tokens, real findings vs noise), UNVERIFIED items, and chat 2's scope: exit review per plan section 5 (review 1: `meshkit-code-reviewer` Opus high on B, C, S, `BLETransport.swift`, `AirtimePolicy.swift`; review 2: Opus medium on A1, A2, E and the rest of D; note that B and C share the reviewer's model; fixes Opus for B/C files and Sonnet otherwise, medium for bug/minor and high for data-loss or state-machine findings; fix re-checks Opus medium), fixes, gate, `plan.md` Progress log and cost line (`python3 tools/agent_usage.py --logs ~/.claude/projects/-Users-natanzamanzadeh-Documents-claude --match lora_project --total --since 2026-10-15`), commit, then the 4c bench chat (plan section 6).
