# Brief: fable-40 Phase 2, group 2A-del (delivery API reshape)

Orchestrator: session for group 2A. Plan: `docs/briefs/fable40-p2.md` (sections 3, 4 "Wave 1" 2A, 5). Findings: `docs/briefs/fable40-post-p4-review-findings.md` (Table 1 rows 3, 28, 34, 38; Table 2 rows R1, R7, R15). Enum checklist: `docs/briefs/checklist-enum-cases.md`. Implementer: `meshkit-implementer`, Opus, high effort. Runs in its own git worktree (named in the prompt) in parallel with 2A-pos; the orchestrator merges both. Work and build ONLY in that worktree, with `--scratch-path .build-impl-1`.

## Goal
Reshape the delivery public API for 0.4.0. The wire format and `spec/` do NOT change; this is Swift API and the persisted snapshot only. Behaviour of the engine stays the same except R1 and #38.

## Tests first
For every behaviour change write the test, run it to show it fails (or does not compile for a pure API change), then make it pass. Each new test must fail without the change.

## Items

### D1. Payload enum in `OutboundMessage` (items 3, 28)
- New `public enum MessagePayload: Sendable, Equatable { case text(String), event(EventMessage) }` in `Delivery/DeliveryTypes.swift`. `OutboundMessage.payload: MessagePayload` replaces the stored `text` and `event`.
- Keep read-only conveniences so call sites and festy change little: `var text: String` (empty for an event, as today), `var event: EventMessage?`, `var isEvent: Bool`. `replyTo` stays a stored property of the record (text only, as today).
- Initialisers: `init(msgId:payload:...)` is the primary; keep `init(msgId:text:...)` for a text (same defaults as today). The old `event:` parameter is removed (breaking, documented).
- JSON: v4 encodes `"payload"` as a nested object with an explicit tag, `{"kind":"text","text":"..."}` or `{"kind":"event","event":{...}}` (event encoded as `EventMessage`'s own Codable form). The decoder reads v1 to v3 records (top-level `text`, optional `event`, as the current decoder does, including all its defaults for missing keys) and v4 records (`payload`). Choose by which key is present; a record with both `payload` and `event`/non-empty legacy `text` is corrupt (throw `DecodingError`). The encoder writes ONLY the v4 shape (no legacy `text`/`event` keys), so a v3 build quarantines a v4 file instead of misreading it (nonce-reuse hazard, see the `DeliverySnapshot.currentVersion` doc comment).
- Update the `DeliverySnapshot.currentVersion` doc comment: version 4 = payload enum; v1 to v3 still load.

### D2. Snapshot version 4 and fixtures (R7, data-loss class)
- Edit only the `DeliverySnapshot` region of `Delivery/DeliveryStore.swift` (everything ABOVE the `FileDeliveryStore` doc comment `/// One JSON file, written atomically`): `currentVersion = 4` and its doc. Do NOT touch `FileDeliveryStore` or anything below that comment (group 2D edits it in parallel). `FileDeliveryStore.load` already accepts `1...currentVersion`; do not change it, only prove it with a test.
- **Before changing any type**, generate the fixtures from the UNCHANGED code: a throwaway test (do not commit it) that builds a realistic snapshot and writes its JSON with the current encoder. Commit fixtures under `Tests/MeshKitTests/Fixtures/delivery/`: `snapshot-v3.json` (at least: a queued text with `replyTo`, a sent text with recipients/`handedAtMs`/`heardAtMs`, an event record with a `ref`, a terminal failed record, pending receipts incl. a `read` one, a replay window with several entries, `readPairs`), and `snapshot-v2.json` and `snapshot-v1.json` derived from it (v2: no `event` key and version 2; v1: also no `replyTo`/`recipients`/`handedAtMs`/`heardAtMs`/`readPairs` keys and `PendingReceipt` without `read`/`withReceipt`; match what those versions really wrote, per the decoder comments). Only obviously fake nonces/ids; the secret scan flags 32-byte hex values next to key words.
- Tests (new file `Tests/MeshKitTests/Delivery/DeliverySnapshotFixtureTests.swift`): each fixture decodes with the new decoder with every field intact (compare queue contents, states, nonces, `sealedFromNode`, `attempts`, `nextAttemptAtMs`, pending receipts, `readPairs`, and the replay window by its check verdicts: the entries it held still say `.duplicate`); loads through `FileDeliveryStore` from a temp file; a DeliveryEngine started on the v3 fixture retries the queued text with the SAME nonce/plaintext bytes it would have sealed before (assert the sealed bytes equal what the old `body(of:)` produced: build the expectation from `EnvelopeBody.text(TextMessage(sentAtMs:text:replyTo:))` sealed with the record's nonce); re-saving writes version 4 with the `payload` shape and no top-level `text`; a version 5 file is quarantined by `FileDeliveryStore` (existing behaviour, one assertion); round-trip encode/decode of v4 equals itself for text and event.

### D3. One `.record` case, `DeliveryRecord` (item 34)
In `DeliveryTypes.swift`: replace `DeliveryUpdate` cases `outbound`, `outboundEvent`, `incomingText`, `incomingEvent` with
```swift
case record(DeliveryRecord)
public enum DeliveryRecord: Sendable, Equatable {
    case outbound(OutboundMessage)       // text or event, by payload
    case incomingText(IncomingText)
    case incomingEvent(IncomingEvent)
}
```
`IncomingText` and `IncomingEvent` structs stay as they are. The other `DeliveryUpdate` cases (`roster`, `dropped`, `memberHeard`, `receiptsSent`, `receiptsReceived`, `receiptsRequeued`) stay unchanged. Add `DeliveryRecord.msgId` / `.isIncoming` style conveniences ONLY if a switch site needs one. Update every site: use the greps in `docs/briefs/checklist-enum-cases.md` ("DeliveryUpdate") and also grep `\.outbound\(` and `case \.outbound`. Known: `Delivery/DeliveryEngine.swift` (emitters; `update(for:)`), `Diagnostics/DiagnosticMapper.swift`, `DiagnosticFormat.swift`, `DiagnosticEvent.swift`, `DiagnosticRedaction.swift` if it matches, `AppSupport/ConversationTimeline.swift`, `Sources/meshctl/CLIFormat.swift`, `CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `App/Model/MeshRuntime+Events.swift:277-310` (+ `MeshRuntime.swift`, `MeshRuntime+Actions.swift`, `App/Views/Texts/MessageInfoView.swift` if they match), and the test files. List every `default:` that now swallows a case and decide each. `DiagnosticKind` does not change (the mapper maps each inner case to the same kinds as before; mapper tests prove it).
- `CLIFormat.swift` and `MeshRuntime+Events.swift` are ALSO edited by group 2A-pos (position lines, in another git branch). Touch only the `DeliveryUpdate` handling lines there; do not reformat or move code, so the merge is clean.

### D4. Body table in `attempt()` (items 3, 34)
Replace the scattered `record.isEvent ? ... : ...` policy lookups (`maxAttempts(for:)`, `maxAgeMs(for:)`, `body(of:)`, the unfinished-count caps in `send`, `housekeep` retention counted per kind, `update(for:)`) with one small internal table keyed by payload kind (e.g. `private enum DeliveryClass { case text, event }` with the per-class max attempts, max age, queue cap and terminal-retention bucket, plus `body(of:)` building the `EnvelopeBody` from the payload). Pure refactor: no behaviour change, no new config knobs, the existing delivery tests (events, expiry, retry, ordering, persistence) must pass untouched except for the API renames. Do not touch the announce path beyond D6.

### D5. `handleInbound` gated on `stopped` (R1, test first)
- Test: start an engine, `stop()`, feed a valid crew text via `handleInbound`; assert the store saw NO write (use the store's `saveCount` / a spy store), no `.record`/`.memberHeard` update was emitted, no pending receipt exists after a `start()` + load. A second test: `stop()` is requested while `handleInbound` is suspended in `ensureLoaded()` (use a store whose `load()` blocks on a continuation, release it after `stop()`); assert the packet is dropped with no persist.
- Fix: `guard !stopped else { return }` at the top of `handleInbound`, AND again right after `await ensureLoaded()` (the suspension point), before any state change. The comment "No await from here to the persist" must stay true. A packet dropped for `stopped` emits nothing (the crew is gone).

### D6. `AnnounceResult.cancelled` (item 38, additive)
Add `case cancelled` ("the calling task was cancelled before or while the sender wrote it: nothing was sent, not a link problem"). In `announce`, map `CancellationError` (the final `catch`) to `.cancelled` instead of `.notReady`; `.notReady` stays for stopped/no ready session/`PacketSendError.notReady`. Check `Task.isCancelled` handling around the `sendRefusal` query too, if it can throw cancellation. Update every site from the "AnnounceResult" grep in the checklist (`FailureExplainer`, `DiagnosticRedaction`, `NodeConfigExecutor` matches if exhaustive, `meshctl/CLIConfigureNodeCommand.swift`, tests). Each switch site gets a test that fails without the case. Tests in `RosterAnnounceTests.swift`: cancel a task suspended in the sender and assert `.cancelled`, plus that the sender saw no packet.

## Do not
- Do not widen `PacketSender` (R15) or touch `Session`, `Location/`, `NodePosition`, `SessionTypes`, `AppSupport/NodeGpsState.swift`, `StatusSummary.swift` (group 2A-pos).
- Do not touch `FileDeliveryStore` or anything below the doc comment `/// One JSON file, written atomically` in `DeliveryStore.swift`; `Simulation/`; `spec/`; `Package.swift`; `docs/`; `plan.md`; `decisions.md`; `docs/briefs/checklist-enum-cases.md` (the orchestrator edits those).
- Do not rename `IncomingText`/`IncomingEvent` or change `PendingReceipt`/`ReplayWindow` encodings.

## Files you may edit
`Sources/MeshKit/Delivery/DeliveryTypes.swift`, `Delivery/DeliveryEngine.swift`, the `DeliverySnapshot` region of `Delivery/DeliveryStore.swift`, `Sources/MeshKit/Diagnostics/*`, `Sources/MeshKit/AppSupport/ConversationTimeline.swift`, `Sources/MeshKit/AppSupport/FailureExplainer.swift`, `Sources/meshctl/CLIFormat.swift`, `CLISendTextCommand.swift`, `CLIWatchCommand.swift`, `CLIConfigureNodeCommand.swift`, `App/Model/MeshRuntime*.swift` (delivery lines only), `App/Views/Texts/MessageInfoView.swift`, and under `Tests/MeshKitTests/`: `Delivery/*`, `Diagnostics/*`, `Integration/*`, `Simulation/SimulatedNodeDeliveryTests.swift`, `AppSupport/FailureExplainer*Tests.swift`, `AppSupport/SetupFlowTests.swift`, `NodeConfig/*` and `Session/*` ONLY for mechanical renames of `DeliveryUpdate`/`AnnounceResult` use, `Crew/PayloadLimitTests.swift`, new `Fixtures/delivery/*.json`. If another file turns out to need a rename, edit that single line and report it. <!-- check-secrets: allow (file paths, not a key) -->

## Done
`swift build` and `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` pass with zero warnings; the App target's Swift files compile (you cannot run the Xcode build; read the changed App lines twice and say so). Report per the agent file, plus: (a) the full list of switch sites changed and every `default:` you found; (b) test names for D2 (fixtures), D5, D6; (c) anything in the old JSON that you could not reproduce for v1/v2; (d) the new public shapes exactly as declared (signatures) for the 0.4.0 breaking-changes doc.
