# Brief: N45 Check node re-reads the node, N47 receipt and read log events (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort medium (two listed fixes, bug and minor). Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`). HEAD: the commit that added this file (or `ca9a4fd` plus this file, uncommitted).

## Context (read once)
- `decisions.md`: N45, N47 (with the user decisions of 2026-10-13), N39 (d) (a timed restart hold ends on a `want_config` re-read on a live link).
- `spec/PROTOCOL.md` section 13.4, only the paragraphs on the node's state (re-sending `want_config_id` gives a fresh dump without a reboot), check-only ("Check-only never waits") and readback. Section 11 "Read receipts" only if you need it. No wire change in this batch: nothing in `spec/` changes.
- N45: `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift` (`check` ~line 372, `completeState` ~1179, `refresh` ~1252, the restart hold and connect-guard counters `guardRereads` / `dumpReadAtDiscards`), `Sources/MeshKit/Session/Session.swift` `refreshConfig` (~291), the callers `App/Model/MeshRuntime+Actions.swift` `checkNode` (~178) and `Sources/meshctl/CLIConfigureNodeCommand.swift:35`.
- N47: `Sources/MeshKit/Delivery/DeliveryTypes.swift` (`DeliveryUpdate`, ~169), `Sources/MeshKit/Delivery/DeliveryEngine.swift` (inbound `.receipts(batch)` branch ~280, `flushChunk` ~928), `Sources/MeshKit/Diagnostics/DiagnosticMapper.swift` (`kinds(for: DeliveryUpdate)`), `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift` (`receiptsEnvelope` kind, already defined and formatted, no source yet), `App/Model/MeshRuntime+Events.swift` `handle(_ update:)` (~270), `Sources/meshctl/CLIFormat.swift` (~400-450, DeliveryUpdate text and JSON lines), `Sources/meshctl/CLIWatchCommand.swift:38`.
- Privacy rules for logs: `decisions.md` P3-14 ("Privacy line CONFIRMED"): counts, sizes, short node tags and msgIds only; never text.

## Files you may create or edit
- `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift`
- `Sources/MeshKit/Delivery/DeliveryTypes.swift`, `Sources/MeshKit/Delivery/DeliveryEngine.swift`
- `Sources/MeshKit/Diagnostics/DiagnosticMapper.swift` (and the doc comment on `receiptsEnvelope` in `DiagnosticEvent.swift`; no new kinds, no format change)
- `Sources/meshctl/CLIFormat.swift`, `Sources/meshctl/CLIWatchCommand.swift`
- `App/Model/MeshRuntime+Events.swift`
- `Sources/MeshKit/Simulation/SimulatedFirmware.swift`, `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`, only if a test needs a way to change the simulated node's config without the client (a button toggle)
- Tests: `Tests/MeshKitTests/NodeConfig/*.swift`, `Tests/MeshKitTests/Delivery/*.swift`, `Tests/MeshKitTests/Diagnostics/DiagnosticMapperTests.swift`, `Tests/MeshKitTests/Diagnostics/DiagnosticLeakTests.swift`, `Tests/MeshKitTests/Simulation/*.swift`; new test files in those folders are fine.
Nothing else. If a fix needs another file, stop and report it as an open question.

## 1. N45: Check node re-reads the node (user decision 2026-10-13, option a)
Today `check` diffs the dump of the last handshake, so a change made on the node itself (a triple-press GPS toggle) stays invisible until a reconnect. Change: inside `check`'s `exclusive` block, after the unconfirmed-mark check and before `completeState`, call the existing `refresh(watcher:)` (a fresh `want_config`, no reboot), then `completeState` and diff as now.
- Keep everything before the `exclusive` block as it is: `transactionPending` and `transactionUnconfirmed` still return at once without a re-read (spec 13.4: check-only never waits).
- While a restart hold is active (the node is restarting or a timed hold is running), do NOT re-read: a re-read ends a timed hold (N39 d). Diff the last dump as today in that case and say why in a short comment. If you find that `check` can never run while a hold is active, report that instead and skip this case.
- A re-read that fails (`notReady`, `timedOut`) makes `check` throw that error, as `completeState` does today; no fallback to the old dump.
- The connect guard's re-read counting (`guardRereads`) must stay correct: a check's re-read must not make the guard skip or double-run its own check. Read how `refresh` counts and confirm with a test.
- The App's GPS line and Fix GPS already refresh on `checkNode` exit (N42 fix); confirm by reading that the status after a check comes from the fresh dump. If it does not, report it (do not edit other App files).
- meshctl `configure-node --check-only` gets the extra re-read too (about 3 s); that is accepted.

Tests (simulated node or the NodeConfig rig, whichever the existing check tests use):
- the node's config changes on the node side after the handshake (e.g. `position.gps_mode` toggled), then `check` reports that setting as differing; a second toggle back, `check` reports matching
- `check` sends exactly one `want_config` (one extra handshake) and writes no packet
- marked unconfirmed / transaction open: no re-read, same reports as today
- restart hold active: no re-read (if reachable)
- re-read times out: `check` throws `timedOut`
- the connect guard after a check's re-read: the guard does not run a second time and does not miss its own run (whatever the existing guard tests assert; extend one)
Adjust existing tests that assumed `check` reads no dump; say which in the report.

## 2. N47: receipts and reads in the log (user decision 2026-10-13)
Inbound texts are already logged (`incomingText`). The gap is the receipts envelope in both directions.
- Add to `DeliveryUpdate`:
  - `receiptsSent(fromNode: UInt32, receipts: Int, reads: Int)`: emitted in `flushChunk` only after `sender.send` returned without throwing (the envelope was handed over); `fromNode` is `myNode`; counts are `batch.receipts.count` and `batch.reads.count`. Not emitted on the too-large / not-crew-channel path or on an error.
  - `receiptsReceived(fromNode: UInt32, receipts: Int, reads: Int)`: emitted in the inbound `.receipts(batch)` branch, for an envelope that passed Open and the replay window (same place as `applyReceipts`), counting the whole batch (all entries, not only the ones for our texts). Not for duplicates, stale or dropped envelopes.
  - Short `///` comments in the style of the existing cases.
- `DiagnosticMapper.kinds(for: DeliveryUpdate)`: map them to `.receiptsEnvelope(direction: .sent / .received, node: NodeTag(fromNode), receipts:, reads:)`. Update the kind's doc comment (it now has a source).
- `MeshRuntime+Events.swift` `handle`: the new cases do nothing beyond the existing `log.record` line.
- meshctl: print both in `watch` in the existing text and JSON style (counts and node only); follow how `memberHeard` and `roster` are formatted.

Tests:
- engine: one sent event per handed-over envelope with the right counts (a receipts-only batch, a mixed batch); none when the send throws or is too large
- engine: one received event for an authentic batch; none for a duplicate (replay) or a dropped envelope
- mapper: both cases give `receiptsEnvelope` with the right direction, node tag and counts
- leak test: include the new kinds if the leak test enumerates kinds
Adjust existing delivery tests that count updates exactly; say which in the report.

## Done when
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes with zero warnings (last full run, trimmed output in the report).
- The App builds: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|warning:|BUILD" | tail -20` (run `xcodegen generate` first only if the project file is missing).
- Report: what changed per file, the tests added and adjusted, the answers to the "confirm / report" points above, and open questions.
