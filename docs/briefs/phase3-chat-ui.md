# Plan: WhatsApp-style Texts tab: in-bubble times, replies, Message info, read receipts

Planner: Opus (planning chat, read-only). Executor: a NEW chat with Sonnet as orchestrator, using the project agents in `~/lora_project/.claude/agents/`. Kickoff prompt: `docs/next-chat-prompt-chat-ui.md`.

**Checked against the P3-15/P3-16 work (commits 6f4e642..ba051da, 2026-10-09):** no contradiction. That chat did not touch `TextsTab`, `ConversationTimeline` or `PresentationFormat`, and its handoff names this plan as the next step. The only clash was the number: P3-16 is that chat's card work, so this plan's decision is **P3-17**. Line anchors in `MeshRuntime+Events.swift`/`+Actions.swift` have shifted; grep for the named functions.

## Context
P3-15 item (8), "message updates", is the user's request. They want the demo app's Texts tab (`App/Views/TextsTab.swift`) to behave like WhatsApp; their screenshots are described in "UI spec" below. The work:
- **Time inside every bubble.** This replaces the P3-10 swipe-left time reveal and supersedes P3-15 item (2).
- **Drag a bubble RIGHT to reply.** The composer shows the quoted message. The sent reply carries a quote you can tap to jump to the original.
- **Drag a bubble LEFT to open Message info.** The page slides in from the right and follows the finger. It shows READ BY and DELIVERED TO with times.

**User decisions (2026-10-08 and 2026-10-09, binding):**
- swipe directions as in the screenshots: right = reply, left = info;
- **add read receipts over the air.**
- (2026-10-09) **An inbound bubble shows the time it was RECEIVED** (`receivedAtMs`, phone clock). The sender's time goes on the Message info page. An outbound bubble shows when it was queued (`sentAtMs`).
- (2026-10-09) **Track three stages for every outbound text: Sent, Delivered, Read.** "Sent" = the time the text first left the phone (the node accepted it); "Delivered" and "Read" are per member. Message info shows all three.
- (2026-10-09) **The ticks turn coloured only when everyone has read the text**: every known crew member, not just the ones that delivered.
- (2026-10-09) The read-receipt toggle is deferred (to be discussed); build none.

**Out of scope:** P3-15 items (1) to (7). They are handled separately; do not touch `InviteReveal`, banners, the node/Crew cards or the map. Do not touch `/Users/natanzamanzadeh/festy_app`.

**Wire impact:**
- Replies and reads add fields to existing bodies. Both are backward compatible: rule 6 of §3.2 skips unknown fields, so an old client shows a reply as a plain text and ignores read entries.
- Envelope `version` stays 1, and the vector `"format"` stays 1.
- The spec is normative: change the spec and vectors first, then the code.

---

## Part A: Spec, schema, vectors (orchestrator; files it owns)

### A1. `proto/festy_mesh.proto`, then `tools/gen-proto.sh` (regenerates `Sources/MeshProto/`; never hand-edit)
- `TextBody`: add `Receipt reply_to = 3;`, a reference to `(from_node, msg_id)` of the text being answered. `Receipt` is reused because it has the same layout, so no new message type is needed (Android has one codec less). Add a comment saying so.
- `ReceiptsBody`: add `repeated Receipt reads = 3;` for texts this member has read. A read entry also means delivered.

### A2. `spec/PROTOCOL.md` edits
- **§5 table.**
  - Text row: fields gain `reply_to (3, 2, Receipt)`; limits: `text` is 1 to 160 bytes without `reply_to` and **1 to 144 bytes (`MAX_REPLY_TEXT_BYTES`) with it**.
  - Receipts row: fields gain `reads (3, 2, repeated Receipt)`; limits become **1 to 10 entries in total across `receipts` and `reads`**. A reads-only body is valid; both empty is `invalidBody`.
  - Tags line: text `1a` = reply_to; receipts `1a` = each reads entry.
- **§5 prose.**
  - `reply_to` presence is by occurrence: absent means not a reply. A present but fully zero ref encodes as `1a 00` and is valid, like a zero receipt.
  - A repeated `reply_to` takes the last value (rule 7).
  - `reads` entries are a list on the wire and a set to the receiver, like `receipts`. The same `(from_node, msg_id)` in both lists is valid; it counts as read.
- **§3.2 rule 5, 7 and 11 wording.** `reply_to` and each `reads` entry are embedded `Receipt` messages parsed under rule 11. `reads` is a repeated field collected in order, like `receipts`.
- **§6.2 table.** Add rows:
  - reply text with 144 bytes: plaintext 7 + 16 + 1 + 2 + 144 = 170, envelope **212** (145 bytes would give 213);
  - receipts with 10 entries split across both fields: still **209**.
  - Update the prose: "every envelope Seal produces is at most 212 bytes" still holds.
- **§11, new "Read receipts" paragraph** (reference behaviour; the MUST rules interoperate):
  - A client MAY send a read entry for an accepted text once its user has seen it. A client MUST send at most one read entry per `(sender node, msgId)`, apart from re-receipts.
  - **Upgrade:** if the delivery receipt for that pair is still pending, it becomes a read entry in the same batch, so there is no extra packet.
  - **Otherwise:** the read entry is queued like a receipt (same 3 s / 10 s batching, 10 entries per envelope counting both kinds, dropped after 30 min).
  - **Old texts:** a client SHOULD NOT send reads for texts received more than 30 min ago; those are marked read locally only. This bounds the burst when an old conversation is opened.
  - **Re-receipt:** for a text already read, it is sent as a read entry.
  - **Sender side:** a read entry counts like a receipt (it must name the reader's own node, as in the existing receipt rule) and also marks that member as having read it. Senders MAY record per-member delivered and read times, in their own clock, when the entry arrives.
  - Reads are never tracked or retried beyond the receipt rules.
- **§12 threat model, one line.** Read entries reveal when a member viewed a text, to crew members only (encrypted like everything else).
- **§10 `envelope.json` format.**
  - text `body` gains an optional `"reply_to": {"from_node", "msg_id"}`;
  - receipts `body` gains an optional `"reads": [...]`;
  - when either key is absent, the field is absent on the wire.

### A3. New vector cases (`tools/vectors/generate.py`, then regenerate `spec/vectors/envelope.json`)
`generate.py` is independent of both implementations; extend its own encoder (`enc_text`, `enc_receipts`, the oracle around lines 270 and 337). Add:
- **`seal_open`:**
  - `text_reply` (a normal reply);
  - `text_reply_max_144` (envelope 212, assert this);
  - `text_reply_zero_ref` (`1a 00`);
  - `receipts_with_reads` (2 receipts + 2 reads);
  - `reads_only` (3 reads);
  - `receipts_reads_mixed_10` (5 + 5, envelope 209).
- **`seal_errors`** (`invalidBody`):
  - `text_reply_145`;
  - `text_reply_empty_text`;
  - `receipts_reads_11` (6 + 5);
  - `receipts_and_reads_empty`.
- **`open_ok`:**
  - reply_to before sent_at_ms (non-canonical order);
  - reply_to repeated (last wins);
  - reads interleaved with receipts (each list keeps its wire order);
  - the same pair in both lists;
  - an unknown field 4 in a text body (still accepted).
- **`open_errors`:**
  - a 145-byte text with reply_to → `invalidBody`;
  - 11 mixed entries → `invalidBody`;
  - reply_to with wire type 0 → `malformedBody`;
  - a reads entry with a bad inner wire type → `malformedBody`.
- Existing cases must be **byte-identical** after regeneration; check with `git diff --stat spec/vectors`, where only additions are expected.

---

## Part B: MeshKit library (one implementer; tests included)

**Files it may edit:**
- `Sources/MeshKit/Crew/EnvelopeBody.swift`, `CrewCipher.swift`;
- `Sources/MeshKit/Delivery/DeliveryTypes.swift`, `DeliveryStore.swift`, `DeliveryEngine.swift`;
- `Sources/MeshKit/AppSupport/AppState.swift`, `ConversationTimeline.swift`, `PresentationFormat.swift`, `DraftText.swift`;
- `Sources/MeshKit/Simulation/SimulatedNode*.swift`;
- `Sources/meshctl/*` (display only);
- the matching tests under `Tests/MeshKitTests/`.

### B1. Codec (`EnvelopeBody.swift`, `CrewCipher.swift`)
- `TextMessage.replyTo: Receipt?`, with `nil` meaning absent. Synthesized Codable is fine for Optionals.
- `ReceiptBatch.reads: [Receipt] = []`.
- `CrewCipher.maxReplyTextBytes = 144`.
- `validate()`: text length range depends on `replyTo`; receipts need `1...maxReceipts` total.
- Seal: encode field 3 (`1a`, len, receipt bytes; zero fields omitted, so a zero ref is `1a 00`).
- Open (`CrewCipher.swift` ~lines 201–222): add the `(3, .bytes)` cases using the existing `parseReceipt`; a `(3, _)` wire mismatch throws.
- Existing encodings stay byte-identical.

### B2. Delivery types and persistence
- **New struct** `RecipientStatus { node: UInt32; deliveredAtMs: Int64?; readAtMs: Int64? }` (Sendable, Codable, Equatable).
- **`OutboundMessage`:**
  - add `replyTo: Receipt?` and `recipients: [RecipientStatus]`;
  - keep `deliveredTo` and keep it in sync, since tests and `DeliveryPresentation` use it;
  - add `handedAtMs: Int64?` (first time the node accepted it: the "Sent" time) and `heardAtMs: Int64?` (first `heardOnMesh`). Each is set once, the first time the state reaches that level or beyond, and never cleared. A text that jumps straight to delivered also gets `handedAtMs` set to that moment if it was nil;
  - write a custom `init(from:)` that uses `decodeIfPresent(...) ?? []` for `recipients`. Synthesized Codable would throw on old `delivery-<keyId>.json` files.
- **`PendingReceipt`:** add `read: Bool = false`, with a custom decode (`decodeIfPresent ?? false`).
- **`DeliverySnapshot`:** add `readPairs: [Receipt]` (pairs already sent as read, newest last, capped at `config.maxPendingReceipts` = 500) with `decodeIfPresent ?? []`. Keep `currentVersion = 1`.
- **`IncomingText`:** add `replyTo: Receipt?`.
- **`StoredIncomingText`** (`AppState.swift:10`): add `replyTo: Receipt?` and `readAtMs: Int64?`. Add an `AppState` mutation `markRead(fromNode:msgId:atMs:) -> Bool`, which returns false if the text is already read or unknown. `incoming` has a private setter.
- **Test:** a JSON fixture from the current format (no new keys) decodes into all three types.

### B3. `DeliveryEngine.swift`
- **`send(text:replyTo: Receipt? = nil)`:** validate with the right limit and seal `replyTo` into the `TextBody`. `MeshRuntime` passes it.
- **Stage times:** in `raise(_:to:)` (~line 418), when a record first reaches `handedToNode` or beyond, set `handedAtMs = now` if nil; when it first reaches `heardOnMesh` or beyond, set `heardAtMs = now` if nil. A receipt that delivers it sets both if nil. `raise` needs `now`; pass it from the callers.
- **Inbound text** (`handleInbound` ~line 222): put `replyTo` on `IncomingText`.
- **`applyReceipts`** (~line 442): process `receipts` and `reads`, counting only entries whose `fromNode` is my node (the existing rule).
  - For each, find or create the `RecipientStatus` for the sending node.
  - Set `deliveredAtMs = now` if nil; a read also sets `readAtMs = now` if nil.
  - Raise to delivered as today (a read raises too).
  - Emit an update when anything changed.
- **New public `markRead(fromNode:msgId:receivedAtMs:now:)`:**
  - If the pair is in `readPairs`, do nothing.
  - If `now - receivedAtMs > config.receiptMaxAgeMs` (the existing 30 min field in `DeliveryConfig`), just record it in `readPairs` and send nothing.
  - Otherwise, if a pending entry for the pair exists, set `read = true` (the upgrade). If not, append `PendingReceipt(read: true)`.
  - Persist.
- **`queueReReceipt`** (~line 721): if the pair is in `readPairs`, queue it with `read = true`.
- **`flushChunk`** (~line 768): take the oldest `CrewCipher.maxReceipts` pending entries and split them into `ReceiptBatch.receipts` (`read == false`) and `.reads` (`read == true`). A pair sent as a read goes into `readPairs`.

### B4. App-support presentation
- **`PresentationFormat`:**
  - `bubbleTime(ms:timeZone:locale:)`: hours and minutes only (no seconds, user rule), in the phone's 12/24 h style (`Date.FormatStyle` `.hour().minute()`);
  - `dayLabel(ms:nowMs:timeZone:locale:)`: "Today", "Yesterday", weekday name within 6 days, otherwise a medium date;
  - `infoTime(ms:nowMs:...)`: date plus time, e.g. "6/14/26 11:25 AM" (screenshot style).
- **`ConversationItem`** (`ConversationTimeline.swift`):
  - add `id: String` (stable: `"o-\(msgId)"` or `"i-\(node)-\(msgId)"`; the view uses it instead of array offsets);
  - add `replyTo: Receipt?`, `quote: Quote?` and `tick: Tick`;
  - add `replyRef: Receipt?`, the reference used when the user replies to THIS row: inbound → `(node, msgId)`; outbound → `(sealedFromNode ?? myNodeNum, msgId)`; nil if no node is known, which disables reply on that row;
  - add `isRead: Bool` for inbound rows;
  - add `bubbleTimeMs: Int64` (outbound `sentAtMs`, inbound `receivedAtMs`; user 2026-10-09);
  - remove `timeLines` and its tests.
- **`Quote`:** `{ senderName: String?, text: String, targetId: String?, isMine: Bool }`. Resolved by looking `replyTo` up in incoming (`fromNode`, `msgId`) or outbound (`fromNode == myNodeNum` or a record's `sealedFromNode`). When it isn't found, return `Quote(senderName: nil, text: "Original message not available", targetId: nil, isMine: false)`.
- **`Tick`** (outbound only; nil for inbound):

  | Delivery state | Tick |
  | --- | --- |
  | `queued`, `handedToNode` | `.pending` (clock) |
  | `heardOnMesh` | `.sent` (one check) |
  | `delivered` with any recipient not read | `.delivered` (two grey checks) |
  | `delivered` and EVERYONE has read: every node in `crewNodes` (the other known members, passed into `items(...)` as a new `crewNodes: Set<UInt32> = []` parameter) has `readAtMs`, and so has every recipient. With an empty `crewNodes`, every recipient has read | `.read` (two checks, accent colour) |
  | `failed` | `.failed` |

- **`MessageInfo`** (new, same file or `MessageInfo.swift`), built by a static `ConversationTimeline.info(for item:, outbound:, incoming:, crew: [CrewMemberRow], myNodeNum:, nowMs:, nameFor:)`:
  - **Outbound:**
    - `queuedAtMs` (= `sentAtMs`), `sentAtMs: Int64?` (= `handedAtMs`, nil while not yet sent), `heardAtMs`;
    - `delivery: DeliveryPresentation` (label, detail, retry: moved here from the bubble);
    - `readBy: [Row]` (name, readAtMs, deliveredAtMs);
    - `deliveredTo: [Row]` (delivered, not read);
    - `waiting: [Row]` (members in `crew` that are not me and have no entry);
    - rows from legacy `deliveredTo` with no `RecipientStatus` show with nil times;
    - sort by time, then name.
  - **Inbound:** sender name, `sentAtMs` (sender's clock), `receivedAtMs`, `hopsAway`.
- **`DraftText`:** add `maxBytes(replying: Bool)`. `isSendable` is unchanged.
- **`SimulatedNode`:**
  - with `autoReceipts` on, each friend sends a read entry `readDelayMs` (new property, default 8 s) after its receipt. One friend reads and the other only delivers, so Message info shows both sections.
  - `-SimAutoScript` gains one inbound friend text that replies to the phone's first text.
- **`meshctl`** (display plus two test hooks, so node B on the Mac can act as a full peer in the hardware acceptance):
  - `decode` and `watch` print, for a text: from node (`!xxxxxxxx`), msgId (16 hex digits), and `reply_to !node:msgid` when present; for a receipts body: each `receipts` entry and each `reads` entry, labelled. They never print text content beyond what they print today.
  - `watch --read-after SECONDS` (optional, off by default): for each text accepted while watching, call `DeliveryEngine.markRead(fromNode:msgId:receivedAtMs:now:)` SECONDS after it arrived, and print `marked read <msgid>`. `0` means at once.
  - `send-text --reply-to !NODE:MSGID` (crew mode only; node as `!` + 8 hex digits, msgId 16 hex digits): seals the text with `replyTo` and applies the 144-byte limit. A bad value is a usage error, exit 2, nothing sent.
  - Update the `meshctl` usage text, and add CLI tests (argument parsing and a usage error) next to the existing ones in `Tests/MeshKitTests/CLI/`.

### B5. Tests (extend the existing files)
- **`Crew/CrewCipherTests`, `SizeBudgetTests`, `PayloadLimitTests`:**
  - round trips;
  - 144/145 limits;
  - 10/11 mixed entries;
  - a reads-only body;
  - old bodies byte-identical;
  - a 144-byte reply envelope is 212.
- **`Crew/VectorTests`:**
  - it loads cases by section (`seal_open`, `open_ok`, … ~line 198), so the new cases run automatically;
  - raise the `requireAtLeast` minimums (~lines 202–203: 35 and 53) by the number of cases added, so a lost case fails the test;
  - make sure the JSON-to-body mapping reads the optional `reply_to` and `reads` keys.
- **`Delivery/` (the engine tests):**
  - a read upgrading a pending receipt gives ONE envelope with a `reads` entry and no `receipts` entry;
  - a read after the flush queues one read and never a second;
  - a read older than 30 min sends nothing;
  - an incoming read marks delivered and sets both times;
  - an incoming read naming another node is ignored;
  - a re-receipt of a read pair goes out as a read;
  - 12 mixed pending entries flush as 10 + 2;
  - old snapshot JSON loads.
- **`AppSupport/ConversationTimelineTests`:**
  - quote found (inbound, outbound) and missing;
  - stable ids;
  - every tick, including `.read` only when all `crewNodes` have read;
  - `bubbleTimeMs` (inbound = received);
  - stage times: `handedAtMs`/`heardAtMs` set once, never cleared, set on a direct jump to delivered;
  - `MessageInfo` grouping, waiting and legacy rows.
- **`AppStateTests`:** `markRead` and old JSON.
- **`DraftTextTests`:** reply limit.
- **`PresentationFormat`:** a 12 h and a 24 h locale, and the day labels.
- **`Simulation/`:** reads and the scripted reply.

---

## Part C: Python reference (one `meshkit-python-reference` agent, in parallel with B)
- **Files:** `tools/ref_python/festy_mesh/envelope.py` (+ `protobuf_min.py` if needed), `tools/ref_python/check_vectors.py`, `tools/ref_python/tests/test_envelope.py`.
- **Inputs:** spec §3.2, §5 and §6.2 only. **Do not read the Swift sources** (CLAUDE.md independence rule).
- **Done when:** `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` passes all old and new cases, and the unit tests pass.

---

## Part D: Demo app UI (one implementer, after B is merged)

**Files it may edit:**
- `App/Views/TextsTab.swift`;
- new files `App/Views/Texts/MessageBubble.swift`, `MessageInfoView.swift`, `ReplyPreviewBar.swift`, `InfoSlideContainer.swift` (then run `xcodegen generate`);
- `App/Views/RootView.swift` (pass the selected tab only);
- `App/Model/AppModel.swift`, `AppModelTypes.swift`, `MeshRuntime+Actions.swift`, `MeshRuntime+Events.swift`.

### UI spec (from the user's WhatsApp screenshots)
1. **Bubble.**
   - Text, then the time (`bubbleTime`, caption, secondary) and the tick icon in the bottom-right corner inside the bubble. Short texts put the time on the same line, trailing; long ones on a final line.
   - Inbound bubbles show the sender name on top (as today) and no tick.
   - Colours: outbound accent tint, inbound grey (as today).
2. **Day separators:** a centred capsule (`dayLabel`) before a row whose bubble time (below) falls on a different day from the previous row's. The row order stays as `ConversationTimeline` gives it (by `sentAtMs`).
   - **Bubble time:** outbound = `sentAtMs` (queued); inbound = `receivedAtMs` (user, 2026-10-09). `ConversationItem` gets `bubbleTimeMs` so the view never chooses.
3. **Status under the bubble** only when something needs attention:
   - failed: one red line, `delivery.label` (e.g. "Failed: no receipt"), tap → Message info;
   - unfinished with `textsHeldReason`: "Waiting: <reason>" (caption).
   - Retry countdowns, detail text and the "N hops away" line move to Message info.
4. **Quote block** (a reply bubble):
   - a rounded inner box with a coloured leading bar;
   - the sender name ("You" if mine), then the quoted text with `lineLimit(2)`;
   - tap → `ScrollViewReader.scrollTo(targetId, anchor: .center)` and flash the target bubble (a highlight overlay that fades out over 1 s);
   - when the original is missing, the text is italic and secondary and not tappable.
5. **Drag RIGHT → reply.**
   - The bubble follows the finger, capped at 80 pt.
   - A reply-arrow circle fades in at the leading edge.
   - At 60 pt: one `UIImpactFeedbackGenerator(.light)` haptic.
   - On release past 60 pt: set `replyTarget = item` and focus the composer. Spring back always.
   - Disabled when `item.replyRef == nil`.
6. **Drag LEFT → Message info** (screenshot 7: the chat slides left while the info page comes in from the right).
   - **Container:** `InfoSlideContainer` is a ZStack of the conversation (offset `x = -progress * width`) and `MessageInfoView` (offset `x = width - progress * width`). This needs a custom container: a `NavigationStack` push cannot follow the finger.
   - **Dragging:** a bubble drag left sets the container's `infoItem` and `progress = -dx / width`.
   - **Release:** open fully if `progress > 0.35` or the predicted end translation is more than half the width; otherwise spring back to 0 and clear `infoItem`.
   - **Back:** a back chevron in the info header, or a drag right that starts within 24 pt of the leading edge, mirrors the same interaction. Dismiss the keyboard when info opens.
7. **Gesture rules.**
   - Keep the existing sideways filter (`abs(dx) > abs(dy) * 1.5`, `minimumDistance` 16), so vertical scrolling and `.scrollDismissesKeyboard(.interactively)` still work.
   - Decide the direction once, at the first sideways movement.
   - Remove the old time-reveal code.
8. **Message info page.**
   - Header "Message info" and the bubble repeated at the top (no gestures).
   - **Outbound:**
     - a "READ BY" section (double-check icon, accent) with rows: name, then the read time on the right (`infoTime`); the delivered time is a second smaller line if it differs;
     - a "DELIVERED TO" section (grey double check) with rows: name and delivered time;
     - a "WAITING FOR" section (clock) with names only, shown only if non-empty;
     - then a "Status" section with `delivery.label`, `detail` and `retry`.
     - Legacy rows with no time show "time not recorded".
   - **Outbound top section "Sent":** Queued (time), Sent (the time the node took it, or "Not sent yet"), Heard on mesh (time, or omitted). Then READ BY, DELIVERED TO and WAITING FOR as above, so all three stages (sent, delivered, read) are visible.
   - **Inbound:** "From" (name), "Received" (phone clock; it is the bubble time), "Sent" (sender's clock, with the note "sender's clock"), "Hops".
   - The page refreshes with the existing 2 s `TimelineView` tick.
9. **Composer.**
   - When `replyTarget != nil`, a `ReplyPreviewBar` shows above the field: leading accent bar, name ("You" or sender), the text with `lineLimit(2)` and truncation, and an X button that clears it.
   - The field keeps `lineLimit(1...4)`.
   - The byte counter shows `of 144` while replying.
   - Send passes `replyTarget.replyRef` and clears the target on `.queued`.
10. **Marking read.**
    - An inbound bubble calls `model.markRead(item)` in `.onAppear`, but only when `scenePhase == .active`, `selectedTab == .texts`, the info page is closed and `!item.isRead`.
    - Rows that are already visible are marked read again when the tab or scene becomes active (re-check the visible set on `onChange` of those).
11. **Accessibility and fallback.**
    - Each bubble gets `.accessibilityAction(named: "Reply")` and `.accessibilityAction(named: "Message info")`.
    - Each bubble gets a `.contextMenu` with Reply, Message info and Copy text.
    - The accessibility value is time plus status.

### Model and runtime glue
- **`AppModel`:**
  - `send(text:replyTo:)`;
  - `markRead(_ item: ConversationItem)`;
  - `messageInfo(for:nowMs:) -> MessageInfo?`;
  - `static maxReplyTextBytes = CrewCipher.maxReplyTextBytes`;
  - `preview()` gains a reply, a read and a failed example.
- **`MeshRuntime+Actions`:**
  - `send(text:replyTo:)` → the engine;
  - `markRead` → `appState.markRead` (persist via the existing store path) and, if that returns true, `deliveryEngine.markRead(fromNode:msgId:receivedAtMs:now:)`.
- **`MeshRuntime+Events`:**
  - store `replyTo` with incoming texts (~line 231);
  - `timeline(nowMs:)` (~line 278) passes what the new `items(...)` needs, including `crewNodes` (node numbers of the other known crew members, from the same source as the Status tab's `CrewMemberRow`s);
  - add `info(...)` using the crew rows the Status tab already builds (`CrewMemberRow`).

---

## Part E: Docs (orchestrator)
- **`decisions.md`:** new **P3-17** (DECIDED 2026-10-08, user):
  - wire change: `reply_to`, `reads`, the 144-byte reply cap and backward compatibility;
  - swipe right = reply, left = info;
  - read receipts with no user toggle. Privacy note: crew can see when you read; a toggle can be added later as a client-only change.
  - Update P3-15: (2) superseded by P3-17; (8) addressed.
- **`plan.md`:** Progress log entry and status table row.
- **Brief:** this file copied to `docs/briefs/phase3-chat-ui.md`, committed with the batch.

## Execution order
The kickoff prompt (`docs/next-chat-prompt-chat-ui.md`) holds the step-by-step order, the agent prompts and the user checkpoints. In short:
1. Part A and the spec adversary.
2. B and C in parallel.
3. D.
4. E.
5. The gate.
6. Simulator checks.
7. Commit on the user's word.
8. Phone acceptance with the user.
9. Handoff.

The exit review (`meshkit-code-reviewer`) runs in the next chat, per CLAUDE.md.

## Verification
- **Gate:** `tools/check.sh` passes:
  - zero-warning build including tests, `swift test` x3, iOS Simulator build;
  - Python vectors and unit tests;
  - secret scan;
  - festy_app untouched.
- **Vectors:** `git diff spec/vectors` shows only added cases.
- **Simulator** (Debug, simulated node; never confirm SOS; never screenshot the invite):
  - Run `xcrun simctl launch <udid> com.natanzaman.meshkitdemo -SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1`, then drive and screenshot with the iOS Simulator tool.
  - Check, each with a screenshot:
    1. time in each bubble and a day separator;
    2. a sent text's ticks go clock → one check → two checks → accent (the simulated read);
    3. drag right shows the arrow and the composer bar with 2 lines and an X;
    4. the sent reply shows a quote and tapping it scrolls and flashes the original;
    5. the scripted friend reply shows its quote;
    6. a partial drag left peeks the info page and springs back; a full drag opens it with READ BY and DELIVERED TO and times;
    7. back works by button and by edge swipe;
    8. vertical scrolling and the keyboard dismiss still work.
- **Phone acceptance** (only when the user says the phone is plugged in; node A with the phone, node B on the Mac running `meshctl watch --read-after 20` as the crew peer). Steps H1 to H8 are in the kickoff prompt.
- **UNVERIFIED** (log it in `plan.md` and the handoff, unless the phone acceptance covered it):
  - replies and reads between two real phones over nodes;
  - mixed old/new client interop on real radios;
  - airtime of read entries;
  - read marking on a locked or backgrounded phone.

---

## Kickoff prompt
See `~/lora_project/docs/next-chat-prompt-chat-ui.md` (paste everything below its line into a new Sonnet chat).
