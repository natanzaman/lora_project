# Phase 4c batch S: case table (section 11, S1 re-receipt 20 s, S2 refused Receipts envelope)

Scope: spec/PROTOCOL.md section 11 paragraphs Receipts, Re-receipts, Events (receipt sentence), Read receipts (Upgrade, Otherwise, Re-receipt), with 6.3 and the rest of section 11 as context. Section 11 has no vectors (section 10 lists none), so every case below is "not covered" by `spec/vectors/`. "Spec result" says whether the text gives one unambiguous result; the finding number refers to the report.

Times: t in ms; "RR clock" = time the previous re-receipt of the pair was queued.

| # | Case | Vectors | Spec result | Finding | Proposal |
|---|------|---------|-------------|---------|----------|
| 1 | Duplicate 19 999 ms after RR clock | no | absorbed | - | - |
| 2 | Duplicate exactly 20 000 ms after RR clock | no | AMBIGUOUS (inside the window or not) | A8 | - |
| 3 | Duplicate 20 001 ms after RR clock | no | re-receipt queued, clock restarts | - | - |
| 4 | First duplicate after the first accepted copy, 1 s after its receipt was written | no | re-receipt (first receipt does not count) | - | - |
| 5 | Duplicate while the first receipt is still pending | no | not added, is an arrival (3 s timer restarts), no RR clock | - | - |
| 6 | Duplicate while the first receipt is written but unanswered (in the keep period) | no | new pending entry, starts RR clock (in-flight is not pending); later refusal adds nothing twice | - | - |
| 7 | Duplicate absorbed by the 20 s limit | no | not an arrival (no timer restart) | - | - |
| 8 | Event, 3 attempts at scheduled gaps (15-25 s, 30-50 s): receiver re-receipts the 2nd and 3rd | no | defined | - | - |
| 9 | Sender's 2nd attempt delayed by a free-slot wait (up to 30 s) or a longer relay path; 2nd-to-3rd arrival gap below 20 s | no | 3rd absorbed; contradicts the "no genuine retry is absorbed" rationale | A7 | - |
| 10 | 1st-to-2nd scheduled gap of 15 s vs "shortest gap ... 30 s" | no | rationale text wrong (15 s is the shortest gap) | A7 | - |
| 11 | Peer still on the 60 s limit (Draft 9 before Phase 4c) receiving an event | no | non-conforming but no wire change; consequence unstated | A12 | - |
| 12 | Re-receipt of a read text: both kinds, one RR clock per pair | no | defined | - | - |
| 13 | Duplicate when only a reads-only entry of the pair is pending (read queued after the receipt was sealed) | no | AMBIGUOUS (match per pair or per pair and kind) | A9 | - |
| 14 | Written envelope answered QueueStatus res 0 | no | done | - | receipts_write_result.json |
| 15 | Answered res 7 | no | dropped with entries | - | receipts_write_result.json |
| 16 | Answered res 1, 6, 8 | no | restore | - | receipts_write_result.json |
| 17 | Answered negative res | no | restore (non-zero, non-7) | - | receipts_write_result.json |
| 18 | QueueStatus whose mesh_packet_id matches no tracked Receipts envelope | no | nothing | - | - |
| 19 | Routing failure (e.g. NO_CHANNEL from own node) arrives BEFORE the refusing QueueStatus | no | AMBIGUOUS ("done with" on Routing vs restore on refusal) | A2 | receipts_write_result.json (assumes first answer) |
| 20 | Refusing QueueStatus first, Routing failure after | no | restore; whether the Routing reply then cancels is unstated | A2 | - |
| 21 | Two QueueStatus for the same packet id (refusal twice, or 0 then refusal) | no | AMBIGUOUS (second one restores again?) | A2 | - |
| 22 | Routing TOO_LARGE from own node for a Receipts envelope, no res 7 | no | done (equal in effect to drop) | - | receipts_write_result.json |
| 23 | Refusal 14 s after the write | no | restore (inside the 15 s minimum) | - | - |
| 24 | Refusal 16 s or 5 min after the write | no | client-dependent (MAY keep longer; reference length unstated) | A5 | - |
| 25 | Link lost after the write, refusal never comes; or a matching QueueStatus arrives in the next session | no | AMBIGUOUS (does a new session's QueueStatus match; do entries wait 15 s across reconnect) | A5 | - |
| 26 | Refusal when the entry is already >= 30 min old | no | dropped on restore; boundary "older than 30 min" vs "30 min after" | A8 | - |
| 27 | Restored entry when the same pair and kind is already pending | no | not added; which age the merged entry keeps is unstated | A11 | - |
| 28 | Restored entry when the same pair and kind was carried by a LATER envelope (in flight, or answered res 0) | no | AMBIGUOUS (re-added, since it is not "pending") | A6 | - |
| 29 | Restored receipt plus a pending reads-only entry of the same pair | no | both pending; one envelope only as MeshKit SHOULD | - | - |
| 30 | 10 restored entries plus 5 other pending entries | no | two envelopes; which entries go first unstated; text says "a new Receipts envelope" (singular) | A1 | - |
| 31 | Other pending entries' 3 s / 10 s timer fires during the 10 s x J hold-off | no | AMBIGUOUS (flush them without the restored ones, or hold the whole batch) | A1 | - |
| 32 | Hold-off ends | no | AMBIGUOUS (flush at once, or wait for a 3 s / 10 s timer; the restored entries' 10 s deadline has passed) | A1 | - |
| 33 | Duplicate matching a restored pending entry during the hold-off | no | is an arrival (3 s timer restarts); interaction with hold-off unstated | A1 | - |
| 34 | Restore does not start or count the RR clock; duplicate 21 s after the original re-receipt was queued while its restored entry is pending | no | matches pending, not added, no clock | - | - |
| 35 | Restored batch refused by the client as nodeRestarting / notConfiguredForCrew at re-seal | no | keeps entries; retry time "later" undefined; hold-off restart undefined | A10 | - |
| 36 | Restored batch refused as notCrewChannel | no | dropped with entries | - | - |
| 37 | Restored batch refused under 6.3 | no | dropped (unreachable) | - | - |
| 38 | Restored batch finds no free slot for 30 s | no | keeps entries | - | - |
| 39 | Same entries refused 10+ times | no | no cap stated (texts fail at the 10th); bounded only by 30 min | A11 | - |
| 40 | Two Receipts envelopes refused at different times | no | hold-off per refusal or from the latest unstated | A1, A11 | - |
| 41 | Fresh J per refusal | no | implied ("J as in the retry schedule"), not explicit | A11 | - |
| 42 | Restored read entry while the user has turned read entries off | no | AMBIGUOUS ("as the read it was" vs "while off it sends none") | A3 | - |
| 43 | Restored read entry vs "MUST send at most one read entry per pair" | no | CONTRADICTION (refusal not in the exception list) | A3 | - |
| 44 | Restored entries after the node number changed | no | sealed with the current node number (sealed when written) | - | - |
| 45 | Restored entries get a new nonce and a new non-zero packet id | no | defined | - | - |
| 46 | "written to the client's own node like any batch" read as `to = my_node_num` | no | AMBIGUOUS wording vs the 6.3 term "own node" | A4 | - |
| 47 | Restoring is not an arrival (no 3 s restart, no 10 s deadline start) | no | arrival: defined; 10 s deadline: unstated | A1 | - |
| 48 | Text and event refusal handling unchanged by S2 | no | defined | - | - |
| 49 | App restart between refusal and re-seal | no | spec silent on persistence of pending receipts (pre-existing, not raised) | - | - |

Totals: 49 cases, 49 not covered by vectors (section 11 has none); 25 are tied to a finding (no single unambiguous result, or a wrong rationale).

Proposals: 1 file, `/tmp/meshkit-spec-proposals/phase4c-S/receipts_write_result.json` (classification of the answer to a written Receipts envelope; adding it needs a section 10 entry, since section 11 says "no vectors").
