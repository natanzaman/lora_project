# Brief: P3-17 chat UI batch, exit review

Agent: `meshkit-code-reviewer`, Opus, effort xhigh (the commit touched `Sources/MeshKit/Crew/` and the wire format).

## Scope
Review commit 62809b5 (base 62809b5^). Get the diff with:

    git diff 62809b5^ 62809b5 -- . ':!spec/vectors/' ':!Sources/MeshProto/' ':!docs/' ':!plan.md' ':!decisions.md'

Read `spec/vectors/envelope.json` only if a finding needs it. Read each named file once, then report. Later commits touched some of these files (P3-18 work); review the code as it is at HEAD, but only the lines 62809b5 added or changed.

## What changed
- Wire (spec Draft 8, envelope version stays 1): `TextBody.reply_to = 3` (a `Receipt`), reply text capped at 144 bytes instead of 160; `ReceiptsBody.reads = 3` (repeated `Receipt`), at most 10 entries in total across `receipts` + `reads`. `proto/festy_mesh.proto`, `Sources/MeshKit/Crew/EnvelopeBody.swift`, `CrewCipher.swift`.
- Delivery (`Sources/MeshKit/Delivery/`): `RecipientStatus`, per-member delivered/read times, `handedAtMs` / `heardAtMs` stage times, `PendingReceipt.read`, `DeliverySnapshot.readPairs` (last 500 pairs sent as read), custom decoders for old stored files; `DeliveryEngine.markRead` (Upgrade of a pending receipt, 30 min rule, in-flight guard, once per pair), re-receipts of read texts as reads, the flush splitting a chunk into `receipts` and `reads`.
- App support: `AppState` incoming `replyTo` / `readAtMs` and `markRead`; `ConversationTimeline` (reply and quote resolution, `Quote`, `Tick`, `MessageInfo`, day labels); `PresentationFormat` (`bubbleTime`, `dayLabel`, `infoTime`); `DraftText` reply limit.
- Simulation: simulated reads and a scripted reply. meshctl: `send-text --reply-to`, `watch --read-after`, decode/format of replies and reads.
- App UI (`App/Views/Texts/`, `TextsTab.swift`, model glue): bubbles, ticks, swipe right = reply, swipe left = Message info, quote jump, read marking.
- Python reference and vector generator (`tools/ref_python/`, `tools/vectors/generate.py`): reply and reads codec and the vectors.

## Focus
1. `CrewCipher` / `EnvelopeBody` size caps: a reply's text at most 144 bytes, a sealed envelope at most 212 bytes, at most 10 entries across `receipts` + `reads`, enforced on seal and on open (spec 5, 6). Decoding follows spec 3.2 rules 5, 7, 10, 11 for `reply_to` and `reads` (last occurrence wins and is never merged; every occurrence validated).
2. `DeliveryEngine` read and receipt flush: the Upgrade path (a pending receipt converted to a read; an entry already sealed for writing is not converted), the 30 min rule, the once-per-pair rule across restarts, re-receipts of read texts and the 60 s limit, chunking at 10 entries, ages of converted entries, entries kept when a write fails.
3. `DeliveryStore` / `DeliveryTypes` persistence of read state: old files without the new keys decode; `readPairs` cap and order; nothing lost or duplicated on save and reload.
4. `ConversationTimeline` reply and quote resolution: unknown parent, the parent being a reply itself (only the direct parent is quoted), own vs other node, the coloured tick only when every known crew member has read.
5. The meshctl changes: argument parsing and validation of `--reply-to` and `--read-after`, output formatting.
6. The tests in `DeliveryReadReceiptTests`, `ConversationTimelineTests`, `CrewCipherTests`, `WireDecodingTests`, `SizeBudgetTests`, `PayloadLimitTests`, `SimulatedNodeDeliveryTests`, `CLI*Tests`: do they assert what they claim?

Known and decided, not findings: the Upgrade conversion makes a read invisible to a Draft 7 sender (spec 5 says so); the user chose to send the pair in both lists, which the next step of this chat builds. Read receipts have no toggle yet (also built next).

Spec sections: `spec/PROTOCOL.md` 3.2, 5, 6 and 11 only. Context: `docs/briefs/phase3-chat-ui.md`; the P3-17 entry in `decisions.md`.

## Rules
Do not edit the repo. Build or test only in `.build-review/`.
