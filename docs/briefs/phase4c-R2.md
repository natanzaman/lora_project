# Phase 4c review 2 (exit review, plan section 5): A1, A2, E and the rest of D

Reviewer: `meshkit-code-reviewer` method, Opus, effort medium (test tooling and display code; plan section 5). Read-only.

**Repo:** the worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-phase4c-chat2-review` (branch `claude/lora-phase4c-chat2-review`). Work only there, not in `/Users/natanzamanzadeh/lora_project` (that checkout is `main` without this work). Your agent file names the main checkout; read it as this worktree.

**What changed:** Phase 4c chat 1, commit `2201a8b` on top of `77f10f0`. Diff: `git diff 77f10f0..2201a8b -- <paths>`.

## Read first (once each)
- `.claude/agents/meshkit-code-reviewer.md`: your method, severity scale and report format.
- `CLAUDE.md` Conventions and Working rules; `decisions.md` "Phase 4c decisions" (P4-7 to P4-17, N56 to N70).
- `docs/briefs/phase4c-plan.md` sections 2 (B4, B8, B11; harness H1 to H5) and 8 (user decisions).
- Batch briefs: `docs/briefs/phase4c-A1.md` (A1 and A2), `phase4c-D.md`, `phase4c-E.md`.
- `spec/PROTOCOL.md` section 11 only where a finding needs it (receipt knobs are development-only and must not change defaults).

## Paths under review
- **A1, A2 (meshctl bench harness):** `Sources/meshctl/CLIArguments.swift`, `CLIFormat.swift`, `CLIIO.swift`, `CLISendTextCommand.swift`, `CLIWatchCommand.swift`; tests `CLIBenchHarnessTests.swift` and `CLISendBurstTests.swift` (in the CLI test folder). Changes: `--no-resume`, utilization in `nodes --json`, receipt ids in `watch --json`, line-by-line `send-text --json`, `--log-packets`, the receipt knob flags (`--receipt-jitter-ms`, `--receipt-want-ack`, `--receipt-repeat-after-ms`, `--receipt-priority`; need `--crew-file`, warn on stderr), `CLIPacketLog.finish()`.
- **E (field report):** `tools/field_report.py`, `tools/field_report_test.py` (Receipts section, `--meshctl-packets` join). Known open item, do not re-report: its "applied" count includes envelopes meshctl's engine dropped as replays (slight over-count); if you see a cheap fix, say so under decision challenges.
- **D, the rest:** `Sources/MeshKit/AppSupport/ConversationTimeline.swift` (B11 `arrivedLabelMs`), `Sources/MeshKit/AppSupport/ReceiptKnobs.swift` (launch-argument parsing); `App/Model/LaunchOptions.swift`, `App/Model/MeshRuntime.swift`, `App/Model/MeshRuntime+Events.swift`; `App/Views/Texts/MessageBubble.swift` (B4 failed mark, B11 label), `App/Views/DebugPanel.swift`; `App/Debug/AppModel+Simulation.swift`, `App/Debug/SimulationDriver.swift` (held-text button). Tests: `Tests/MeshKitTests/AppSupport/ConversationTimelineTests.swift`, `ReceiptKnobsTests.swift`.
- Not yours (review 1 has them): `Session/`, `Delivery/`, `Diagnostics/`, `Simulation/`, `Transport/BLE/`, `AirtimePolicy.swift`.

## Focus
- meshctl: argument validation (knob flags without `--crew-file`, bad numbers, conflicts), output that a script parses (JSON lines flushed per line, no mixed stderr/stdout), the packet log closed on every exit path, no secret (crew key, PSK, PIN) in any output or log line.
- field_report.py: parsing robustness on partial or malformed lines, join correctness, counts.
- App/D: knobs reach `DeliveryConfig` only in Debug/development paths; release defaults unchanged; timeline label boundary (more than 60 s).
- Tests that pass without checking anything.

## Rules
- Review statically by default. If a claim needs a test run, use `--scratch-path .build-cross-review` (review 1 uses `.build-review`; the orchestrator's gate uses `.build-check`); never run `tools/check.sh`, never run `meshctl` against a port or `--ble`, never touch Bluetooth or serial. Python: `tools/ref_python/.venv/bin/python tools/field_report_test.py` is fine.
- Never print an invite, PIN or key. Do not edit, stage or commit anything.
- Report in the agent file's format.
