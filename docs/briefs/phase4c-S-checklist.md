# Phase 4c batch S: property checklist (section 11 Receipts / Re-receipts / Read receipts, S1 and S2)

Every property is behaviour (timing or event order), so none is exercised by `spec/vectors/` (section 11 has no vectors). "Vectors" column: no = not exercised. Properties marked (A#) depend on a finding being settled first; test them after the spec wording is fixed.

| # | Property | Section | Vectors |
|---|----------|---------|---------|
| P1 | For each `(sender node, msgId)`, two consecutive re-receipts are queued at least 20 s apart (no two re-receipt entries of a pair queued less than 20 000 ms apart). | 11 Re-receipts | no |
| P2 | A duplicate of an accepted text or event that arrives 20 s or more (boundary per A8) after the pair's previous re-receipt was queued, and matches no pending entry, queues exactly one receipt entry (both kinds if the text was read and reads are on). | 11 Re-receipts, Read receipts Re-receipt | no |
| P3 | The receipt for the first accepted copy never delays the first re-receipt: a duplicate at any time after acceptance (and after that receipt left the pending set) queues a re-receipt. | 11 Re-receipts | no |
| P4 | A duplicate never shows the text again or re-applies the event. | 11 Re-receipts | no |
| P5 | A duplicate that matches a pending entry adds nothing, does not start the 20 s clock, and restarts the 3 s flush timer. | 11 Receipts, Re-receipts | no |
| P6 | A duplicate absorbed by the 20 s limit changes nothing: no entry, no timer restart, no clock change. | 11 Receipts | no |
| P7 | The 20 s clock is one per pair, whatever the kind (receipt, read, or both). | 11 Read receipts Re-receipt | no |
| P8 | Events and texts follow the same re-receipt rule; no read entry is ever queued for an event, including on restore. | 11 Events | no |
| P9 | With retries at the scheduled times (J in [0.75, 1.25], no slot wait), every attempt from the 2nd on that reaches the receiver triggers a re-receipt (none absorbed). | 11 Re-receipts, Retry schedule | no |
| P10 | A written Receipts envelope answered with a QueueStatus whose `mesh_packet_id` is its packet id and whose `res` is neither 0 nor 7 restores every entry it carried, each as the kind it was. | 11 Receipts | no (proposal receipts_write_result.json) |
| P11 | Answer `res` 0, `res` 7, a Routing failure, or no answer: no entry of that envelope is ever written again because of it. | 11 Receipts, 6.3 | no (proposal) |
| P12 | A QueueStatus whose `mesh_packet_id` matches no tracked Receipts envelope changes no receipt state. | 11 Receipts | no |
| P13 | A restored entry keeps its original queue time: it is dropped when 30 min have passed since it was first queued, never later (a read added to a pending receipt carries the receipt's time). | 11 Receipts, Read receipts Otherwise | no |
| P14 | Restoring never duplicates a pending entry of the same pair and kind. | 11 Receipts | no |
| P15 | No Receipts envelope containing a restored entry is written earlier than 10 s x J after the refusal that restored it (J in [0.75, 1.25], so never before 7.5 s). | 11 Receipts | no |
| P16 | A re-sealed envelope has a fresh nonce (new msgId), a fresh non-zero packet id, the current node number as fromNode, and is a broadcast on the crew channel like every Receipts envelope (A4). | 11 Receipts, 1, 4 | no |
| P17 | Every Receipts envelope, re-sealed or not, has 1 to 10 entries across `receipts` and `reads`. | 5, 11 Receipts | partly (vectors check the body limit at Seal, not the batcher) |
| P18 | Restoring is not an arrival: it does not restart the 3 s timer and does not start or move the pair's 20 s clock. | 11 Receipts | no |
| P19 | A client keeps a written envelope's entries for at least 15 s after the write: a refusal arriving at 14.9 s restores them. | 11 Receipts | no |
| P20 | A refusal arriving after the client stopped tracking the write changes nothing (no restore, no crash). | 11 Receipts | no |
| P21 | A Receipts batch refused by the client as `notConfiguredForCrew` or `nodeRestarting`, or finding no free slot, keeps its entries (as kinds) and writes nothing; refused as `notCrewChannel` or under 6.3 it is dropped with its entries. | 11 Receipts, Node restarting, Not the crew channel | no |
| P22 | The text and event refusal rules (refund, 10 s x J, 10th refusal fails) are unchanged by S2 and never applied to Receipts envelopes (A11 on caps). | 11 Node refusals | no |
| P23 | Only the first answer for a packet id is acted on; a second QueueStatus or a later Routing reply for the same id restores nothing again (A2). | 11 Receipts | no |
| P24 | A refused and restored read entry does not break "at most one read entry per pair" as amended (A3), and no read entry is written while reads are off, including restored ones. | 11 Read receipts | no |
| P25 | Upgrade: a read that meets its pending receipt goes in the same envelope as both kinds; a read for a receipt already sealed is queued reads-only; a restored receipt and a pending reads-only entry of the pair are kept in one envelope (MeshKit SHOULD). | 11 Read receipts Upgrade | no |
| P26 | Batching: an envelope is flushed 3 s after the last arrival and no later than 10 s after its first pending entry, subject to the hold-off of P15 as settled in A1. | 11 Receipts | no |
| P27 | A link loss between a write and its answer neither restores the entries from a QueueStatus of a later session nor blocks sending (A5). | 11 Receipts, 6.3 own node | no |
| P28 | A refusal answering an envelope whose pair was already carried by a later written envelope does not re-add the pair (if A6 is settled that way). | 11 Receipts | no |
| P29 | A receiver never sends a receipt for an envelope that failed Open, a stale or future verdict, or a Receipts or roster envelope; restore never adds such an entry. | 11 No receipt | no |
| P30 | A restored entry whose 30 min has passed at refusal time is dropped, not written. | 11 Receipts | no |

30 properties; 30 not exercised by the current vectors (P17 only partly, through the Seal body limit).
