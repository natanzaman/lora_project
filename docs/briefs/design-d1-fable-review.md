# Brief: Fable review of the D1 exit review findings and proposed fixes

## Goal
Natan asked for a Fable review before deciding. Independently judge the 11 exit review findings on spec Draft 10 (commit 26bf98e, branch claude/individual-node-messaging-nvksk6) and the orchestrator's proposed fixes and recommendations, so Natan can answer four questions:
1. Apply the clarifications for findings 1, 3, 6, 7, M1, M2, M4 and the M3 vector/test cleanup as proposed?
2. Finding 2: key the replay window by (key role + keyId, fromNode, msgId) instead of one shared (fromNode, msgId) window (this overturns chat 1's decision 1)?
3. Finding 4: (a) never attribute Meshtastic PKI packets in Draft 10, or (b) attribute only when `MeshPacket.public_key` matches the host registry's key for that node?
4. Finding 5: a scanned friend invite's key stays "unverified" until the host confirms it, SHOULD ask the host when reachable, host disagreeing refuses it?

## Read (once each)
- docs/design-d1-exit-review-findings.md (the findings table, verdicts and proposed fixes).
- spec/PROTOCOL.md: section 9 (replay window), 11 "Draft 10: audiences and many receivers", 12 "Draft 10: personal keys", 13.5 (crew match and send gate), 15, 16 in full; 8.1 (friend invite). Use grep to find them; read other sections only where a finding cites them.
- Context only if needed: docs/briefs/design-d-spec.md (D1 scope), docs/per-person-broadcast.md sections 1 and 3c (design D and the stock-firmware choice), docs/design-d1-adversary/cases.md (settled adversary findings A1-A25).

## For each finding (1-7, M1-M4)
- Is the finding real? Say how you checked (spec lines read, a quick `python3 -I -c` run against tools/ref_python if useful).
- Is the proposed fix right, minimal and consistent with the rest of the spec (Draft 9 vectors must still hold; 16.5 promises Seal, Open and the replay window are unchanged; consider whether finding 2's fix breaks that promise and how to word it)?
- Your recommendation on questions 2-4, with the trade-off in one or two lines. For finding 2, say whether per-key CAPACITY shares are worth it.
- Anything the fix would break elsewhere in the spec, and anything the exit review missed in 15/16 that is security- or contract-relevant (brief; only real issues).

## Rules
- Do not edit any file. Do not run tools/check.sh. Reading and small throwaway Python only.
- Report: one table (finding | real? | fix OK? | your change, if any), then answers to questions 1-4 with a recommendation each, then new issues (severity, spec section, fix). Under about 120 lines.
