# Brief: fable-40 Phase 2 group 2A exit review

Reviewer: `meshkit-code-reviewer`, Opus, effort high. Read each named file once, then report. Do not edit. Build folder `.build-review`.

## Scope
`git diff main..HEAD -- Sources App Tests/MeshKitTests docs/festy-integration.md decisions.md` (HEAD of branch `claude/lora-fable40-p2a-api-reshape-d40009`, main = 4292c94 at branch time; skip `Tests/Fixtures/` content except to check it matches what the tests claim, skip `spec/vectors` and `Sources/MeshProto`). Briefs: `docs/archive/briefs/fable40-p2a-del.md` (delivery) and `docs/archive/briefs/fable40-p2a-pos.md` (position); findings they implement: `docs/briefs/fable40-post-p4-review-findings.md` rows 18, 28 and R1, R3, R7. Decisions in `decisions.md` are not to be re-litigated; the Phase 2 plan is `docs/briefs/fable40-p2.md`. Gate passed on HEAD (1916 tests x3).

## What changed
- DELIVERY (DATA-LOSS and state-machine class): `OutboundMessage.payload: MessagePayload` replaces stored `text`/`event` with a hand-written JSON codec (v4 writes only the tagged shape; v1 to v3 read via legacy keys; corrupt combinations rejected); `DeliverySnapshot.currentVersion` 4; fixtures `Tests/Fixtures/delivery/snapshot-v{1,2,3}.json` and `DeliverySnapshotFixtureTests`. Check: every field of a v1/v2/v3 record survives load, requeue and re-save (attempts, nonce, `sealedFromNode`, `recipients`, receipts, `replyTo`, failure, timestamps), retry resends the SAME bytes, an old file is never quarantined or emptied, a v4 file cannot be misread by a v3 build in a way that loses data (it should be quarantined by version), no key combination decodes to the wrong payload kind.
- `DeliveryUpdate.record(DeliveryRecord)` replaces four cases; `DeliveryRecord` enum; every exhaustive switch (use `docs/briefs/checklist-enum-cases.md`); `DiagnosticMapper.kinds(for: DeliveryRecord, previous:)` and `DiagnosticOutboundTracker` (a `default:` was replaced by an explicit list; check no diagnostic kind or leak changed: `DiagnosticLeakTests`).
- `DeliveryEngine`: one `DeliveryClass`/`ClassPolicy` table now drives max attempts, max age, queue caps, terminal retention and `body(of:)` (values must be unchanged: compare with `git show main:Sources/MeshKit/Delivery/DeliveryEngine.swift`); `handleInbound` gated on `stopped` before and after `ensureLoaded()` (R1: no save, no emission, no receipt queued after `stop()`); `announce` returns `.cancelled` for task cancellation (check it cannot leave a half-sealed or half-sent state, and that only `CancellationError` maps to it).
- POSITION: `PositionOrigin`, `NodePosition.origin`, `altitudeM: Double?` with a lenient decoder (0.3.0 JSON: no `origin`, integer altitude, must still decode), `coarseAccuracyM`, `trustedFixTimeMs` (R3) used by `NodeLocationSource`, `StatusSummary.fixText`, `PositionAccuracySampler`; `Session.positions(replayCurrent:)` (snapshot and subscribe in one actor turn: check no missed or doubled position, ordering, cancellation of the stream's task); `Session.lastConnectError()` (set and clear points against the connect, supersede, `stop()` and cancel paths in `Session.swift`).
- App/CLI: `App/Model/MeshRuntime+Events.swift` (three case lines), `meshctl/CLIFormat.swift`, `CLISendTextCommand.swift`, `CLIWatchCommand.swift`.
- Docs: `docs/festy-integration.md` "Coming in 0.4.0": check every claim against the code (signatures, defaults, ordering, the downgrade note, `trustedFixTimeMs` rule).

## Also list separately
Anything that changes the on-disk JSON of `OutboundMessage`, `IncomingText`, `IncomingEvent`, `MeshNode` or `NodePosition` beyond what the docs state; any change to `PacketSender`; any behaviour change in the delivery limits table.

## Severity scale and format
As in your agent file.
