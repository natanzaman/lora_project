# Brief 4c-A1: meshctl bench harness H1 to H5 (2026-10-14)

Agent: `meshkit-implementer` method (`.claude/agents/meshkit-implementer.md`), Sonnet, effort medium. Build folder: `.build-impl-1/` (`swift build --build-path .build-impl-1`, `swift test --build-path .build-impl-1 --filter CLI`; checkpoint `.build-impl-1/checkpoint.md`). Runs in parallel with the spec work (orchestrator) and the firmware notes (D1). Batch B (`.build-impl-2/`, Session) may start while you run; you never edit its files. Plan: `docs/briefs/phase4c-plan.md` section 2 "Harness H1 to H5"; this brief replaces it where they differ.

No spec or wire change; nothing in `Crew/`, `Session/` or `Delivery/`. Software only: no Bluetooth, no real device, no real `/dev/cu.*` port (tests use ptys and the existing `CLINodeDriver`/`CLIProcess` helpers). Standing secrets rules: `docs/hardware.md` (never print an invite, PIN or key, in tests either).

## Why
The 4c bench session must tell "B's radio never heard the phone's receipt" from "B heard it and dropped it" (finding B12), and must run long unattended sends whose output survives a crash. Today `send-text` resumes old texts from its state dir, prints its JSON at the end, and `watch --json` logs receipt counts only.

## Read once
- `Sources/meshctl/CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLINodesCommand.swift`, `CLIFormat.swift`, `CLIArguments.swift`, `CLIIO.swift`, `CLISession.swift` (and `CLIMain.swift` for usage text).
- Public MeshKit API you consume (read, do not edit): `Sources/MeshKit/Session/SessionTypes.swift` (`MeshNode.channelUtilization`, `airUtilTx`, `SessionEvent`), `Sources/MeshKit/Delivery/PacketSender.swift` (`ReceivedPacket`), `Sources/MeshKit/Delivery/DeliveryTypes.swift` (`DeliveryUpdate`, receipt cases), `DeliveryEngine.swift` only where `send-text`/`watch` already hook into it.
- Tests: `Tests/MeshKitTests/CLI/CLISendBurstTests.swift`, `CLIEndToEndTests.swift`, `CLINodeDriver.swift`, `CLIProcess.swift`; `docs/testing-map.md` row for meshctl.

## Files you may create or edit
- `Sources/meshctl/CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLINodesCommand.swift`, `CLIFormat.swift`, `CLIArguments.swift`, `CLIIO.swift`, `CLISession.swift`, `CLIMain.swift` (usage text only)
- `Tests/MeshKitTests/CLI/*` (new files allowed)
Nothing else. If a public MeshKit API is missing (for example the receipt envelope's packet id or msg ids are not reachable from `DeliveryUpdate`), do not edit MeshKit: get what you can from the raw `SessionEvent.packet` stream in meshctl, and report what is missing. Batch C adds receipt ids to `DeliveryUpdate` later; A2 can switch to it.

## Changes (tests first for each)
1. **H1 `send-text --no-resume`.** Texts already in the state dir stay there untouched (not sent, not modified, not deleted); only the texts of this run are sent. The summary (text and JSON) says how many earlier texts were skipped. Without the flag, behaviour is unchanged.
2. **H2 `nodes --json`.** Each node object gains `channelUtilization` and `airUtilTx` (numbers, as the NodeDB device metrics report them) when known, own node included; absent keys when unknown. The text output may add them as columns; keep existing keys and order.
3. **H3 `watch --json` receipt lines.** For each receipt envelope, both directions (received from others; sent by this meshctl if watch sends receipts): the envelope's `packetId` (the `MeshPacket.id`, as an unsigned integer) and the msg ids it carries as `receipts` and `reads` arrays of 16-digit lowercase hex strings (same format the phone log uses for msg ids; check `DiagnosticFormat`/`DiagnosticRedaction` for `DiagnosticMsgId` and match it). Keep the existing count fields. Sender node is already logged in the existing form (`NodeTag`-style, never a full name); keep that.
4. **H4 line-by-line output.** `send-text --json` writes one JSON line per state change (queued, handedToNode, heardOnMesh, delivered, failed, plus the final summary line) as it happens, and flushes stdout after each line, so `nohup ... > file` keeps everything up to a crash. `watch --json` flushes after every line too. Check `CLIIO` for the writer and make flushing its default for JSON lines.
5. **H5 `send-text --log-packets FILE`.** While `send-text` runs, every packet the node hands to the phone is appended to FILE as one JSON line in `watch --json`'s format (same encoder, shared code in `CLIFormat`), including packets on the crew port that this meshctl cannot open (undecodable or another crew), with their `packetId`, `from` (as watch prints it), port, `hopsAway`, `rxSnr`/`rxRssi` when present, and receive time. Never the payload bytes or text bodies. The file is created or appended, flushed per line, and an unwritable path fails before anything is sent, with a clear error.

## Done when
- New tests for each of 1 to 5 pass (pty/driver tests, no real device): no-resume skip count and untouched state; nodes JSON keys present/absent; watch receipt line carries packetId and the hex msg ids; send-text JSON lines appear before the process exits (read the pipe incrementally in the test); `--log-packets` writes one line per packet including an undecodable crew-port packet, and refuses an unwritable path.
- `swift build --build-path .build-impl-1` with zero warnings and `swift test --build-path .build-impl-1 --filter CLI` pass. Do not run `tools/check.sh` (the orchestrator does).
- `git status --short` shows only files this brief allows (plus `.build-impl-1/`, gitignored).
- Report: files changed, tests added (names), any public API you missed (item 3), flags and JSON keys exactly as implemented (A2, E and the bench scripts use them), open questions. Do not commit.
