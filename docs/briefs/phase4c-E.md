# Brief 4c-E: field_report.py reads the new receipt fields (2026-10-14)

Agent: `implementer`, Sonnet, effort medium. No Swift build folder (Python only). Plan: `docs/briefs/phase4c-plan.md` "Harness ... Phone side (C5)"; decision P4-14 in `decisions.md`.

## Why
Batch C made the phone log name the receipts it sends and receives, so the 4c bench can join the phone log with `meshctl send-text --log-packets` output from the other node and tell "B's radio never heard the receipt envelope" from "heard, not applied". `tools/field_report.py` must summarise the new fields.

## Read once
- `tools/field_report.py`, `tools/field_report_test.py` (how logs and meshctl JSON are loaded, `analyse_*` sections, text rendering, the test style).
- The new phone-log kinds, from `DiagnosticEvent.swift` and `DiagnosticFormat.swift` (folder `Sources/MeshKit/Diagnostics/`) (JSON keys are the Swift labels; nil optionals are left out of a line):
  - `receiptsEnvelope`: `direction` (`sent`/`received`), `node`, `receipts`, `reads` (counts, as before), new optional `packetId` (uint32), `receiptIds` and `readIds` (arrays of 16-hex msg ids), `isRepeat` (bool, sent only, from the bench repeat knob).
  - `receiptsRequeued`: `packetId`, `receipts`, `reads` (a receipt envelope the node refused; its entries were put back).
  - `sessionNote` with code `queue_probe` (the phone probed a full node queue). Check the exact JSON of a `sessionNote` line in `DiagnosticFormat.swift`.
- meshctl JSON from batch A1 (`Sources/meshctl/CLIFormat.swift`, `CLIWatchCommand.swift`, `CLISendTextCommand.swift`): `{"event":"receiptEnvelope","direction":...,"packetId":...,"receipts":[hex],"reads":[hex]}` lines and the `--log-packets` packet lines (`id`, `from`, `port`, `portNum`, `hops`, `snr`, `rssi`, `payloadBytes`, `t`).

## Files you may create or edit
- `tools/field_report.py`, `tools/field_report_test.py`. Nothing else. Never commit, stage, stash or checkout; other agents are editing Swift files in this checkout.

## Changes (tests first)
1. A **Receipts** section: envelopes sent and received (count, total receipt and read entries, repeats), refused envelopes (`receiptsRequeued` count and entries put back), queue probes (`queue_probe` notes), and for outbound texts: delivered vs failed and the time from first `handedToNode` to `delivered` (if an existing section already does this, extend it rather than duplicate).
2. **Join** (optional input `--meshctl-packets FILE`, a `--log-packets` file from the other node): for each phone `receiptsEnvelope` with `direction: sent` and a `packetId`, whether a packet with that `id` appears in FILE (heard by the other node) and, if a meshctl `receiptEnvelope` `received` line file is given via the existing meshctl input, whether it was applied. Summary: sent N, heard by other node H, applied A, never heard N-H; list up to 20 packet ids never heard (ids only, never bodies).
3. Old logs (no new keys) still produce the report; the new section says "no receipt ids in this log" instead of failing.
4. Never print text bodies, keys, PINs or invites (the inputs should not contain them; do not add any field that could).

## Done when
- New tests in `field_report_test.py` for 1 to 3 with small hand-written JSON lines; `python3 tools/field_report_test.py` (or the way `tools/check.sh` runs it: grep `field_report_test` in `tools/check.sh`) passes; `python3 tools/field_report.py --help` shows the new option.
- Report: files changed, tests added, CLI options exactly as implemented, results copied.
