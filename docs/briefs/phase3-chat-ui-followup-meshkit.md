# Brief: P3-17 follow-up, MeshKit part (review fixes, interop option (a), read-receipt toggle, known crew members)

Agent: `meshkit-implementer`, Sonnet, effort high (the delivery flush is state logic). Build folder `.build-impl-1/`. Do not commit.

## Goal
Apply the confirmed findings of the P3-17 exit review (`docs/briefs/phase3-chat-ui-exit-review.md`; findings quoted below), build interop option (a) and the read-receipt toggle in the engine, and add a pure "known crew members" helper. The App part (UI, `App/` glue) is a separate brief that runs after this one; do not touch `App/`.

Write each test first and run it red, then make it pass.

## Read first
- `CLAUDE.md` (conventions), `docs/hardware.md` only if a secret question comes up.
- `spec/PROTOCOL.md` sections 5 ("Draft 7 decoders" paragraph and the `ReceiptsBody` row) and 11 ("Receipts" and "Read receipts"). Section 11 changed in this chat (uncommitted, `git diff spec/PROTOCOL.md`): that diff is the contract for option (a), the toggle and the dropped-read rule.
- `decisions.md` P3-17 (the 2026-10-12 entries).

## Files you may edit
- `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `DeliveryStore.swift`, `DeliveryTypes.swift`
- `Sources/MeshKit/Crew/EnvelopeBody.swift` (finding m4 only: decoding, no wire change)
- `Sources/MeshKit/AppSupport/AppState.swift`, `ConversationTimeline.swift`
- `Sources/meshctl/CLIWatchCommand.swift` (and `CLIFormat.swift` if the JSON line needs a helper)
- `Sources/MeshKit/Simulation/SimulatedNode*.swift` only if a simulated read needs the new API
- Tests: `Tests/MeshKitTests/Delivery/DeliveryReadReceiptTests.swift`, `DeliveryFileStoreTests.swift`, `DeliveryPersistenceTests.swift`, `DeliveryTestSupport.swift`, in `Tests/MeshKitTests/`: `AppSupport/AppStateTests.swift`, `AppSupport/ConversationTimelineTests.swift`, `Tests/MeshKitTests/Crew/CrewCipherTests.swift`, `Tests/MeshKitTests/CLI/CLIEndToEndTests.swift`, `CLIBasicTests.swift`, `Tests/MeshKitTests/Simulation/SimulatedNodeDeliveryTests.swift`; new test files under those folders if cleaner.

Nothing else. If something outside this list must change, stop and report it. The App will not compile against a changed public API until the App brief runs; that is expected. Keep public changes small and list each one in your report.

## Work items

### 1. Finding 1 (security): persisted delivery file version 2
Reviewer: running an older build on a newer delivery file re-seals a queued reply without `reply_to` under the same nonce (AES-GCM nonce reuse; also breaks spec 11 "a retry MUST re-send the identical envelope bytes"). `DeliveryStore.swift:42` keeps `currentVersion = 1`; `:159` loads only `version == currentVersion`.
- Write `DeliverySnapshot.version = 2`; `FileDeliveryStore.load` accepts 1 and 2 (v1 decodes with defaults, as now); 3 or more is still quarantined as today.
- Add a `///` comment at `currentVersion`: any persisted field that changes the sealed plaintext bumps the version.
- Tests: save, read the raw JSON, expect `"version":2`; the existing v1 fixture still loads; a version-3 file is quarantined.

### 2. Finding 3 (bug): reads must not be lost
Reviewer: a read entry dropped by the 30 min age rule never reaches `readPairs` (`DeliveryEngine.swift:833`), so a later re-receipt goes out as a plain receipt (`:817`); `markRead` returns silently when the engine is stopped or not loaded (`:780`).
- In `flushPass`, when an entry carrying a read is dropped by age, call `recordReadPair` for it (spec 11 "Otherwise", last sentence).
- `markRead` returns `Bool`: false when the engine is stopped or its store is not loaded (the caller will then not mark the text read locally); true otherwise, including when nothing is sent (old text, already read, toggle off).
- Tests: the reviewer's sequence: ready harness, receive text 1 and flush; make the sender unavailable; `markRead`; advance 30 min + 1 ms; bring the link back; re-deliver text 1 as a duplicate: the batch has the pair as a read (with option (a): in both lists). A stopped engine's `markRead` returns false.

### 3. Interop option (a) (spec 5 and 11, changed in this chat)
- **Upgrade:** a read that meets a pending (not in-flight) receipt for the same pair makes that pending entry go out in BOTH `receipts` and `reads` of the same envelope. It keeps the receipt's age and is not an arrival.
- **Re-receipt** of a pair in `readPairs` (or a pair whose read is pending): both lists, same 60 s rule.
- **Fresh read** (receipt already written, or the receipt is in flight): `reads` only, as today.
- **Chunking:** a both-lists entry counts as two of the 10 entries; the two entries of a pair are never split across envelopes. Order inside each list follows the pending order.
- Represent the kind however is cleanest (for example `PendingReceipt.read` plus a field for "with receipt", or an enum). Old stored entries with `read == true` decode as reads-only. Keep custom decoders tolerant of missing keys.
- After a successful write, a pair sent as a read (either kind) goes into `readPairs` as today.
- Two existing tests pin the old conversion and must change on purpose: `DeliveryReadReceiptTests.testAReadUpgradesThePendingReceiptIntoOneEnvelopeWithOnlyAReadsEntry` and `CLIEndToEndTests.testWatchReadAfterSendsOneReadEntryAndShowsReferences`. Rename them to say what they now check.
- Tests: upgrade gives both lists in one envelope; 6 upgraded pairs give two envelopes (5 pairs = 10 entries, then 1 pair), no pair split; a mix of 9 plain receipts and 1 upgraded pair splits so the pair stays together; re-receipt of a read pair gives both lists; a fresh read after the receipt was written gives reads only; failed write keeps each entry's kind.

### 4. Read-receipt toggle (client only; spec 11 first bullet and Re-receipt)
- `AppState`: a persisted `sendReadReceipts: Bool`, default true, `decodeIfPresent ?? true`.
- `DeliveryEngine`: a way to set it (for example `setSendsReads(_:)`, default true; the App will call it at start and on change; it does not need to persist inside the engine). While off:
  - `markRead` queues nothing and records nothing in `readPairs` (returns true: the App still marks the text read locally);
  - re-receipts are plain receipts even for pairs in `readPairs`;
  - pending entries carrying a read: a both-lists entry flushes as a plain receipt; a reads-only entry is dropped.
  - Turning it on again sends no reads for texts read while it was off.
- Tests for each bullet.

### 5. Known crew members (finding 2; user decision 2026-10-12, recorded in decisions.md P3-17)
Reviewer: the coloured tick and the Message info "Waiting for" list use NodeDB rows that have a position (`MeshRuntime+Events.swift:321,328`), so the relay node and leftover nodes keep ticks grey forever, and a member without a GPS fix is left out.
User decision: a known crew member is a node that has proved it is in this crew by sending this phone an authenticated crew envelope (a text, a receipts envelope, or a roster announce that passed Open and the replay window; never the phone's own node or echo), AND did so within the last 12 h (43 200 000 ms, the text expiry) so it can currently respond. Nodes only seen in the NodeDB never count.
- `DeliveryEngine`: emit a new `DeliveryEvent` case (for example `.memberHeard(node: UInt32, atMs: Int64)`) for every such envelope. Keep existing events unchanged.
- `AppState`: persisted `memberLastHeard: [UInt32: Int64]` (decodeIfPresent ?? [:], range-checked like `readAtMs`), a mutation `recordMember(node:atMs:) -> Bool` that keeps the latest time and returns whether it changed. Cap it (for example the 64 most recent nodes). It belongs to the crew: wherever `AppState` is rebuilt for a new crew it must start empty (check how `incoming` is reset and match it; if that reset lives in `App/`, report it for the App brief).
- `ConversationTimeline`: a pure `knownMembers(lastHeard:myNodeNum:nowMs:windowMs:) -> Set<UInt32>` (window default 43 200 000), excluding `myNodeNum`. Change `items(... crewNodes:)` callers' input only if needed; change `info(for:...crew:...)` so "Waiting for" and READ BY/DELIVERED TO use the known-member set with names from `nameFor`, not `[CrewMemberRow]`. List the signature changes in your report.
- Tests: a node with a position but no envelope does not keep the tick grey and is not "waiting"; a member who sent a text within 12 h, has no position and has not read keeps it grey; a member last heard 12 h + 1 ms ago does not count; my own node never counts; the event fires for text, receipts and roster envelopes and not for an own-node echo.

### 6. Minor findings
- m1 `CLIWatchCommand.swift:143-145`: `watch --json --read-after` writes plain text into the JSON stream and prints "marked read" even when nothing was queued. In json mode emit a JSON object; print the line only when `markRead` reported that a read was queued (extend the return value if `Bool` is not enough, but keep the App's use simple).
- m4 `EnvelopeBody.swift:42-54`: `ReceiptBatch` JSON written before `reads` existed must decode (`reads` defaults to `[]`). Fix `CrewCipherTests.testTextAndReceiptModelsDecodeJSONWrittenBeforeRepliesAndReads` to also decode an old `ReceiptBatch` / `EnvelopeBody`.
- m5 Test names: `DeliveryReadReceiptTests.testQueuedReadsAndConvertedReceiptsAgeFromTheirOwnStart` must actually upgrade a receipt (upgrade at +20 min; gone at +30 min + 1 ms after the receipt's arrival). `SimulatedNodeDeliveryTests.testTheScriptedReplyAnswersThePhonesFirstTextOnceAndNeedsTheCrew` must test the no-crew case or be renamed. Range-check `handedAtMs`, `heardAtMs` and `recipients[*]` times in `DeliverySnapshot.init(from:)` the same way `AppState` checks `readAtMs`.

## Done when
- `swift build --build-path .build-impl-1` with 0 warnings, and `swift test --build-path .build-impl-1` passes (all of it, not only the new tests).
- Report: every public API change, each work item with its tests (red then green), anything you could not do, open questions. Do not decide anything this brief leaves open; report it.
