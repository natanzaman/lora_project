# Phase 4c fixes F2: review 2 findings (meshctl, field report)

Implementer: `meshkit-implementer` method, Sonnet, effort medium (bug and minor findings only). Regression test first for each finding, then the fix.

**Repo:** the worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-phase4c-chat2-review`. Work only there. Your agent file names the main checkout; read it as this worktree. Build folder: `--scratch-path .build-impl-2` only (another implementer may use `.build-impl-1`; the orchestrator's gate uses `.build-check`).

## Read first (once each)
- `.claude/agents/meshkit-implementer.md` (your method and report format), `CLAUDE.md` Conventions and Working rules.
- `docs/briefs/phase4c-A1.md`, `docs/briefs/phase4c-E.md` (what the code was written from); `docs/briefs/phase4c-plan.md` section 6 R1 (how the bench uses the join).
- The files you may edit (below).

## Files you may edit (nothing else)
`Sources/meshctl/CLIArguments.swift`, `CLIFormat.swift`, `CLIIO.swift`, `CLISendTextCommand.swift`, `CLIWatchCommand.swift`; `Tests/MeshKitTests/CLI/CLIBenchHarnessTests.swift`, `CLISendBurstTests.swift` (or a new `Tests/MeshKitTests/CLI/CLIReceiptAppliedTests.swift` if clearer); `tools/field_report.py`, `tools/field_report_test.py`. Do not edit `Sources/MeshKit/`; if a fix needs it, stop and report.

## Findings (reviewer's words, condensed) and the decided fix
1. **Bug: on a bench R1 run the report always says "applied 0".** `applied` is counted only from meshctl `receiptEnvelope` `received` lines, which only `watch --json` writes; `send-text --json` drops every update except `.outbound` (`CLISendTextCommand.swift` ~378), and `--log-packets` lines are not decrypted. `field_report.py` ~631 also prints "applied %d" with no meshctl file at all. The same mechanism causes the known over-count: raw `receiptEnvelope` `received` lines include envelopes meshctl's engine then dropped as replays.
   **Fix (decided):**
   - (a) `CLIFormat.deliveryJSON`: the `receiptsReceived` line also carries the envelope's `packetId` (the `DeliveryUpdate.receiptsReceived` case carries it; it is emitted only after Open and the replay window, so it means applied).
   - (b) `send-text --json` (crew mode) writes `receiptsReceived` lines from `DeliveryUpdate.receiptsReceived`, alongside its outbound lines, on stdout in the same JSON-lines stream. `watch --json` must write them too if it does not already (check).
   - (c) `field_report.py`: applied ids = `packetId` of `receiptsReceived` lines in the given meshctl files (`--meshctl` and `--meshctl-packets`), no longer the raw `receiptEnvelope` `received` lines. When no given file holds any `receiptsReceived` line with a `packetId`, print "applied n/a (no meshctl receiptsReceived lines given)" and write `applied: null` in the JSON output.
   - Tests: a CLI pty test where `send-text --json` gets a friend's receipts envelope and writes a `receiptsReceived` line with its packetId; a replayed copy of that envelope writes no second line (the over-count); `field_report_test.py` cases for "n/a"/None and for a replayed envelope not counted twice.
2. **Bug: `--receipt-repeat-after-ms 0` means "repeat now" in meshctl but "off" in the app** (`CLIArguments.swift` ~502 vs `Sources/MeshKit/AppSupport/ReceiptKnobs.swift` ~49). **Fix (decided):** 0 means off in meshctl too (`receiptRepeatAfterMs == nil`), matching the app; say so in the usage text. meshctl's own internal `struct ReceiptKnobs` shadows MeshKit's public `ReceiptKnobs`: rename it (e.g. `CLIReceiptKnobs`). Test: parse `send-text hi --crew-file f --receipt-repeat-after-ms 0` gives `receiptRepeatAfterMs == nil`.
3. **Minor: `--no-resume` deletes the previous no-resume run's file without counting it** (`CLISendTextCommand.swift` ~358). **Fix (decided):** say in the usage/help text that `--no-resume` starts from an empty state and discards the previous `--no-resume` run's state. No behaviour change.
4. **Minor:** `CLISendTextCommand.swift` ~308 doc says "nil when unreadable" but returns 0: make the doc match the code (or return nil and print "skipped unknown" if that is a one-line change; your call, say which).
5. **Minor:** `CLIIO.swift` ~221 `try? handle.write` drops packet-log write errors: warn once on stderr on the first failed write. Test if practical without a full disk (e.g. a closed handle); otherwise say why not.
6. **Minor:** `CLIFormat.swift` ~592, the `receiptsRequeued` JSON line writes both `"packet"` and `"packetId"`: keep only `"packetId"` (check `field_report.py` and tests for readers of `"packet"`).

## Done when
- Each finding has its test, written first and seen failing where it is a behaviour change.
- `swift build --scratch-path .build-impl-2` with 0 warnings; `swift test --scratch-path .build-impl-2 --filter CLI` passes; `tools/ref_python/.venv/bin/python tools/field_report_test.py` passes.
- Report: per finding, the test name and the change; files touched; open questions. Never run `meshctl` against a port or `--ble`, never touch Bluetooth or serial, never print a key, invite or PIN. Do not stage or commit.
