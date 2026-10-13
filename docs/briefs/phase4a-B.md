# Brief 4a-B: `meshctl send-text` bursts (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort medium. Build folder: `.build-impl-2/` (checkpoint `.build-impl-2/checkpoint.md`). Runs in parallel with 4a-A (`.build-impl-1/`) and 4a-D; touches none of their files. Plan: `docs/briefs/phase4a-field-instrumentation.md` part B; this brief replaces it where they differ. Used by field test F1 (`docs/field-tests.md`).

No change to the delivery engine, the spec or the wire. Tests never touch a real port or real Bluetooth (ptys and the fakes only).

## Context (read once)
- `Sources/meshctl/CLISendTextCommand.swift` (`runCrew`, `CrewProgress`, `validationError`), `Sources/meshctl/CLIArguments.swift` (`SendTextOptions`, `parseSendText`, the usage text ~562), `Sources/meshctl/CLIFormat.swift`.
- `Sources/MeshKit/Delivery/DeliveryTypes.swift`: `OutboundMessage` (`attempts`, `state`, `failure`), `DeliveryState`; `DraftText.maxBytes(replying:)` (the 160-byte crew limit).
- Tests: `docs/testing-map.md` row "meshctl"; `Tests/MeshKitTests/CLI/CLIBasicTests.swift` (argument parsing) and `CLIEndToEndTests.swift` (crew send on a pty with `CLINodeDriver`).

## Files you may create or edit
- `Sources/meshctl/CLISendTextCommand.swift`, `Sources/meshctl/CLIArguments.swift`, `Sources/meshctl/CLIFormat.swift`
- `Tests/MeshKitTests/CLI/CLIBasicTests.swift`, `Tests/MeshKitTests/CLI/CLIEndToEndTests.swift`; a new `Tests/MeshKitTests/CLI/CLISendBurstTests.swift` is fine
Nothing else. If something else needs changing, stop and report it.

## Behaviour (crew mode only; plain mode rejects the new flags with "needs --crew-file")
- `--count N`: 1 to 50, default 1. `--every SEC`: 0 to 600, default 2; given with `--count` 1 (or without `--count`) it is a usage error. `--json`: a flag.
- With `--count` above 1, text i (1-based) is `"<text> i/N"`. Before anything is sent (before connecting), check the longest numbered body against the crew limit (`DraftText.maxBytes(replying:)`, reply limit when `--reply-to` is set) and refuse with exit 2 and a message that names the limit and the suffix. With `--count` 1 the text is sent as today, unnumbered.
- One session and one `DeliveryEngine` for the whole run. Text i is queued at start + (i-1) * every (the CLI clock; tests use `ManualClock`). Stop sending on interrupt.
- The run waits (`--wait`, default 120 s, counted from the last text queued) until every text is `delivered` or `failed`, or the wait ends. Exit 0 only when all are delivered; otherwise 1 with one error line per text that was not (same wording as today's single-text errors).
- Without `--json`, keep today's progress lines (one per state change per text; they already carry the msg id).
- With `--json`, stdout carries only JSON, one object per line: per text, once it ends or the wait runs out, `{"i":1,"n":4,"msgId":"<as CLIFormat prints it>","bytes":42,"sentMs":…,"heardMs":…|null,"deliveredMs":…|null,"state":"delivered","attempts":2,"failure":null|"<raw>"}`, then one summary line `{"summary":{"n":4,"delivered":3,"failed":1,"pending":0}}`. `sentMs` is the CLI clock when the engine accepted the text; `heardMs`/`deliveredMs` are the CLI clock when the CLI first saw `heardOnMesh`/`delivered` for it (a text that goes straight to delivered gets `heardMs` equal to `deliveredMs`). Order the per-text lines by `i`. Warnings and errors stay on stderr. Never print the text body or the crew link.
- Usage text: the three flags with one line each.

## Tests
- Parsing: each flag's range and defaults, `--every` without `--count` above 1, the flags without `--crew-file`, `--json` combined with the single-text case.
- The length check: a body that fits alone but not with `" 50/50"` is refused before connecting (no bytes written to the pty).
- End to end on a pty: a burst of 3 with `--every 1` on `ManualClock` queues three numbered texts at the right times; with `--json`, three per-text lines plus the summary, all valid JSON with the keys above; one text that fails gives exit 1 and its line has `"state":"failed"`.
- Existing send-text tests pass unchanged.

## Done when
- `swift test --scratch-path .build-impl-2 -Xswiftc -warnings-as-errors` passes with zero warnings (last full run, trimmed output in the report).
- Report: files changed, tests added, a sample `--json` output from a test, open questions.
