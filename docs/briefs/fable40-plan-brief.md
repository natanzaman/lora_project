# Brief: plan for the remaining festy "Fable-40" lora notes (1 plan, 2 phases)

Written by the lora hub, 2026-10-15. This chat is the **hub of this plan**: it writes the plan, gets it reviewed and approved, then runs it (phase sessions start from here). It does not touch the Phase 4 work (F4 close-out, 4c bench, 4c-3, tag 0.3.0); the lora hub runs that.

## Goal
Turn the open items of `/Users/natanzamanzadeh/festy_app/build/handoff/lora-improvement-notes.md` (41 items: 1 to 40 improvements, 41 a design item) into one plan with two phases:
- **Phase 1 (now):** items that are safe to do while Phase 4 is still open: additive, no public-API break, and outside the files Phase 4 still changes (list below).
- **Phase 2 (after Phase 4):** everything else that is worth doing: API reshapes, delivery/session changes, anything in the Phase 4 file set. Starts only after 4c-3 is committed and `0.3.0` is tagged, and after the post-Phase-4 Fable review of lora (that review may add or reshape Phase 2 items; the plan says how Phase 2 absorbs them).

## Known status on main `efedf11` (verify, do not trust)
- Done: #32, #35 (4c batch C: `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`, one per-body `answer`, comment "festy #32, #35"). #40 recorded in `docs/decisions.md` (~line 132). #8 fixed in lora phase 1.
- Partly: #34 (receipt update cases changed shape in P4-14; the four record cases are not unified).
- Not done (checked): #1/#12 (no MeshClient facade), #2/#18 (no positions replay or origin tag), #6 (no AtomicJSONFile), #9 (KeychainSecretStore only in App/Platform), #14 (no `CrewKey init?(bytes:)`), #15 (no `Friend.positionTimeMs`), #20 (no listen-only mode), #29 (`DiagnosticMapper.swift:102` still returns nothing for events), #30 (`sealEvent` still in a test file), #36 (`RosterAnnouncePolicy` unchanged).
- Unclear: #38 (announce cancel mapping).
- Not checked: #3-5, 7, 10, 11, 13, 16, 17, 19, 21-28, 31, 33, 37, 39. The plan's first step is a status table of all 41 against main (a Sonnet Explore agent can do the sweep; you check its "done" claims).

## Phase 4 file set (Phase 1 must not edit these)
4c bench fixes and 4c-3 still change: `spec/PROTOCOL.md` section 11 and `spec/vectors/`, `Sources/MeshKit/Delivery/DeliveryTypes.swift` (DeliveryConfig defaults), `DeliveryEngine.swift`, `PacketSender.swift`, `Sources/MeshKit/Session/Session.swift`, `SessionTypes.swift`, `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`, `Sources/MeshKit/AppSupport/AirtimePolicy.swift`, `Sources/meshctl/CLI*.swift`, `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime*.swift`, `Sources/MeshKit/Transport/BLE/*`. Source: `docs/briefs/phase4c-plan.md` sections 2, 5, 6. Re-check it, and the bench chat's handoff if one exists by then, before fixing the split.

Hub's starting suggestion for Phase 1 (judge it, do not copy it): #14, #15, #30, #25 (split `tools/vectors/generate.py`, vectors byte-identical), #6 (AtomicJSONFile), doc/log lines #2, #37, #39; process notes #26/#33 as a brief-template checklist. Phase 2: #1/#12, #3/#28/#34, #18, #19, #20, #21, #36, #38 and the rest.

## What the plan file must hold (`docs/briefs/fable40-plan.md`)
1. Status table: all 41 items, status on main, evidence (file:line), phase (1, 2, or none with reason). #41 is a design item: out of scope, one line pointing to a later design chat.
2. Per phase: items, files each may edit, API impact for festy (none / additive / breaking), tests, done criteria, model and effort per batch (house rules in `~/.claude/CLAUDE.md` and `CLAUDE.md`), review (Opus high exit review with `meshkit-code-reviewer`), gate `tools/check.sh`.
3. Phase 1 worktree and merge: own worktree, branch `lora-fable40-p1-<purpose>`. Merge point with a recommendation: before 4c-3 so `0.3.0` carries it (one festy bump), or after the tag as `0.3.1`. Merge only on the user's go.
4. Phase 2 start conditions and how it takes in the post-Phase-4 Fable review findings.
5. Decisions needed from the user, each with a recommendation.
6. Festy follow-ups each phase creates (festy edits happen only in a festy phase; list them, do not make them).

## Steps for this chat
1. Read: this brief, the notes file (read only), `CLAUDE.md`, `docs/plan.md` (Progress log tail), `docs/decisions.md`, `docs/briefs/phase4c-plan.md`, `docs/handoff-2026-10-15-phase4c-chat2.md`.
2. Status sweep, then write `docs/briefs/fable40-plan.md`.
3. **Fable review of the split** (the user asked for Fable by name): one Agent, `subagent_type: general-purpose`, `model: fable`, effort high, read-only (told not to edit anything). Give it this brief, the plan, the notes file and the Phase 4 file set; ask: is each item on the right side of the split, any Phase 1 item that touches the Phase 4 file set or breaks festy's API, missing or wrong statuses, sequencing and merge risks. Save its findings to `docs/briefs/fable40-plan-review.md`, fix the plan, and say which findings you did not take and why.
4. Show the user the plan summary and the decisions list; wait for approval. Ask questions in plain numbered text with a recommendation (no AskUserQuestion popup).
5. After approval: compact, then start Phase 1 as a **new session** (spawn_task chip; title `(fable-40) P1: <scope>`; Sonnet or Opus per the plan; worktree branch as above), with its brief saved at `docs/briefs/fable40-p1.md`. Phase 2 is proposed by this chat only once the lora hub reports `0.3.0` tagged and the Fable review done.
6. Report back to the lora hub (the session that started this chat) with one message when the plan is approved and Phase 1 has started, and again when Phase 1 is merged.

## Rules (standing)
- Never edit `/Users/natanzamanzadeh/festy_app`.
- Commit only on the user's ask, explicit `git add <paths>`, never `git add -A`; never commit `tools/ref_python/.venv` or the development team id.
- No device connections (Bluetooth, serial, devicectl, meshctl on a port) from this plan: Phase 4 owns the hardware.
- The main checkout is shared with the 4c bench chat: this chat only adds new files under `docs/briefs/` there; all code work is in the Phase 1 worktree.
