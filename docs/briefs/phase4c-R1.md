# Phase 4c review 1 (exit review, plan section 5): B, C, S and the risky part of D

Reviewer: `meshkit-code-reviewer` method, Opus, effort high. Read-only.

**Repo:** the worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-phase4c-chat2-review` (branch `claude/lora-phase4c-chat2-review`). Work only there, not in `/Users/natanzamanzadeh/lora_project` (that checkout is `main` without this work). Your agent file names the main checkout; read it as this worktree.

**What changed:** Phase 4c chat 1, commit `2201a8b` on top of `77f10f0`. Diff: `git diff 77f10f0..2201a8b -- <paths>`. Leave out `Sources/MeshProto/` and `spec/vectors/` (none changed).

## Read first (once each)
- `.claude/agents/meshkit-code-reviewer.md`: your method, severity scale and report format.
- `CLAUDE.md` Conventions and Working rules; `decisions.md` (the "Phase 4c decisions" section P4-7 to P4-17, N56 to N70 are this phase's settled decisions and open items).
- `docs/briefs/phase4c-plan.md` sections 2 (findings and fixes: B1, B5, S2, B6, B13, B12/knobs) and 8 (user decisions).
- `docs/briefs/phase4c-B.md` and `docs/briefs/phase4c-C.md`: the batch briefs the code was written from.
- `spec/PROTOCOL.md` section 11 (Delivery policy) whole, and its diff `git diff 77f10f0..2201a8b -- spec/PROTOCOL.md` (S: spec 11 re-receipt 20 s, refused-envelope restore, hold-off and flush, 15 s tracking, inclusive 30 min drop).

## Paths under review
- **B (Session slot gate, reserve, probe):** `Sources/MeshKit/Session/Session.swift` (read whole: actor state machine), `Sources/MeshKit/Session/SessionTypes.swift`.
- **C (receipt re-queue, knobs, receipt ids):** `Sources/MeshKit/Delivery/DeliveryEngine.swift` (read whole), `DeliveryTypes.swift`, `PacketSender.swift`; `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift`, `DiagnosticFormat.swift`, `DiagnosticMapper.swift`; `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`.
- **D, risky part:** `Sources/MeshKit/Transport/BLE/BLETransport.swift`, `BLECentral.swift`, `BLETransportConfig.swift` (B8: with Bluetooth powered off, `connect` waits with no timeout and can be cancelled), `Sources/MeshKit/AppSupport/AirtimePolicy.swift` (B13: raised level 4 attempts, factor 2).
- **Tests for these** (check they assert what they claim; do not hunt for more bugs by running them): `Tests/MeshKitTests/Session/SessionQueueProbeTests.swift`, `SessionTestSupport.swift`; `Tests/MeshKitTests/Delivery/DeliveryReReceiptLimitTests.swift`, `DeliveryReceiptRefusalTests.swift`, `DeliveryReceiptKnobTests.swift`, `DeliveryLateReceiptTests.swift` and the changed Delivery tests; `Tests/MeshKitTests/Diagnostics/*` changed tests; `Tests/MeshKitTests/BLE/BLETransportPowerWaitTests.swift`, `BLETransportConnectTests.swift`; `Tests/MeshKitTests/AppSupport/AirtimeRaisedLevelTests.swift`; `Tests/MeshKitTests/Simulation/SimulatedNodeDeliveryTests.swift`.

## Focus
- Session: reserve gating (cap at a quarter of the reported queue length, length 0 = unknown), probe timing and backoff 15/30/60 s, probe never sent while something is unanswered, probe nonce never 0 or 1, reconnect/epoch resets, cancellation of probe tasks, actor reentrancy around `await`.
- DeliveryEngine: S1 20 s boundary (20 000 ms), S2 restore (no duplicates, age kept, not an arrival, no re-receipt clock start), `10 s x J` hold-off then flush-all freshly sealed, 15 s tracking window within one connection (connection epoch), inclusive 30 min drop; knobs default to the spec behaviour; diagnostics carry packet id and msg ids but never keys or plaintext.
- Spec vs code: if they disagree, say which looks wrong and quote spec 11.
- Already open, do not re-report unless you have something new: N69 (Session forgets a packet after a `Routing` failure, so a later refusal never reaches the engine) and N70 (the repeat knob re-sends reads). If you have a view on fixing N69 (size, risk), add it under the decision challenges.
- B and C were written by Opus, the same model as you: be deliberate about assumptions you would share with the author.

## Rules
- Run tests only in `--scratch-path .build-review` (cold build: expect minutes), one filtered test per timing/order claim. The orchestrator's gate is running in `.build-check`; never use it, never run `tools/check.sh`, never run `meshctl` against a port or `--ble`, never touch Bluetooth or serial.
- Never print an invite, PIN or key. Do not edit, stage or commit anything.
- Report in the agent file's format.
