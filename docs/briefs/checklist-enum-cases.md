# Checklist: adding a case to a public enum (fable-40 #26, #33)

Briefs that add a case to `EnvelopeBody`, `DeliveryUpdate`, `DiagnosticKind` or `AnnounceResult` must list every exhaustive `switch` by file, found with the grep below at brief-writing time (line numbers drift; file names do not). An implementer who finds one the brief missed reports it. Swift only warns about a missing case in a `switch` without `default:`; a `default:` hides the new case, so the review also greps for `default:` in these files.

Run from the repo root. Each command lists files with a count; open each hit and decide: handle the case, or write down why it does not apply.

## `EnvelopeBody` (`Crew/EnvelopeBody.swift`; wire format, so spec first)
```
grep -rnE 'case \.(text|receipts|rosterAnnounce|event)\b' Sources App Tests --include='*.swift' | grep -v MeshProto
```
Known homes (2026-10-15): `Crew/EnvelopeBody.swift` (`sentAtMs`, `validate(fromNode:)`, the type tag), `Crew/CrewCipher.swift` (seal and open), `Delivery/DeliveryEngine.swift` (`body(of:)`, inbound dispatch), `Simulation/SimulatedNode+Firmware.swift` (`friendResponse`), `meshctl/CLIFormat.swift` (decode output), `Diagnostics/DiagnosticFormat.swift`. Beyond Swift: `spec/PROTOCOL.md` section 5 table, `proto/festy_mesh.proto`, `spec/vectors/` and `tools/vectors/` generators, `tools/ref_python/`, size-budget tests (`Tests/MeshKitTests/Crew/SizeBudgetTests.swift`), `VectorTests.swift`.

## `DeliveryUpdate` (`Delivery/DeliveryTypes.swift`)
```
grep -rnE '\.(record|outbound|incomingEvent|incomingText|memberHeard|receiptsSent|receiptsReceived|dropped)\b' Sources App Tests --include='*.swift' | grep -v MeshProto
```
Since 0.4.0 (fable-40 2A) the four record cases are ONE case, `DeliveryUpdate.record(DeliveryRecord)`, with `DeliveryRecord` = `outbound(OutboundMessage)` (text or event, by `payload`), `incomingText`, `incomingEvent`. A new kind of record goes into `DeliveryRecord` (and `MessagePayload` if it is a sendable body); a new non-record update is a `DeliveryUpdate` case. Check both enums' switches.
Known homes: `Delivery/DeliveryEngine.swift` (emitters), `Diagnostics/DiagnosticMapper.swift` (one mapping per case), `meshctl/CLIFormat.swift` and `CLIWatchCommand.swift`, `App/Model/MeshRuntime+Events.swift`, `AppSupport/ConversationTimeline.swift` if it reads updates. festy_app has its own consumers (`MeshRuntime+Events.swift`); festy has no exhaustive `switch` over it (grep 2026-10-15), so a new case is additive but list the festy follow-up.

## `DiagnosticKind` (`Diagnostics/DiagnosticEvent.swift`)
```
grep -rnE '\.(positionReceived|memberHeard|rosterAnnounce|txQueue|packetResult)\b' Sources App Tests tools --include='*.swift' --include='*.py'
```
Known homes: `DiagnosticEvent.swift` (the level switch and the "reviewers check this switch" privacy switch), `DiagnosticFormat.swift` (the name switch, the field switch), `DiagnosticMapper.swift` (the mapping and its `previous` dedupe), `DiagnosticRedaction.swift`, `tools/field_report.py` `APP_KINDS` plus a row in `tools/field_report_test.py` (an unknown kind is counted as "skipped" otherwise), version-pin tests in `Tests/MeshKitTests/Diagnostics/` (`DiagnosticFormatTests`, `DiagnosticLeakTests`: a leak test per new kind proving no text, key or PIN reaches the log line), `docs/` field-report docs.

## `AnnounceResult` (`Delivery/DeliveryTypes.swift`)
```
grep -rnE 'AnnounceResult|\.(notReady|gated)\b' Sources App Tests --include='*.swift' | grep -v MeshProto
```
Since 0.4.0: `.cancelled` (the calling task was cancelled; nothing sent). Known homes: `Delivery/DeliveryEngine.swift` (`announce`), `AppSupport/FailureExplainer.swift`, `Diagnostics/DiagnosticRedaction.swift`, `meshctl/CLIConfigureNodeCommand.swift`. festy matches it with `if case .sent` only (`MeshAnnounceDriver.swift`), so a new case does not break festy.

## Also, for every new case
- Doc line in `docs/festy-integration.md` (the case table) and a note under "festy follow-ups" in the handoff.
- A test per switch site that fails without the new case (a test that only compiles is not a test).
- Gate: `tools/check.sh` compiles with `-warnings-as-errors`, so a missing case in a `default:`-less switch fails the gate; one behind `default:` does not, hence the grep.
