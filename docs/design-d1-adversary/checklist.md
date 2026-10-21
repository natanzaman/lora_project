# Draft 10 property checklist (meshkit-spec-adversary, design D1)

Invariants every conforming Draft 10 implementation must satisfy, each tied to a spec section. "Vectors" says whether spec/vectors/ exercises it today: yes, partly, or no. Agreement of the Swift and Python implementations on vectors does not prove these: both can share one misreading. Properties marked (proposed, An) depend on the proposed wording of finding An.

46 properties: 2 exercised, 2 partly, 42 not exercised.

| # | Property | Section | Vectors |
| --- | --- | --- | --- |
| P1 | A personal key derives channelPSK, envelopeKey, keyId and the name fm<keyId> exactly as a crew key does | 2 | yes (crew_key.json) |
| P2 | Channel hash = X(name) xor X(psk) for any byte strings; X(empty) = 0; no name substitution and no key expansion inside the function (proposed, A21) | 15.1 | no |
| P3 | A key's channel hash uses the 10-byte name with keyId as 8 zero-padded lowercase hex digits and the 32-byte channelPSK | 15.1, 2 | no |
| P4 | Channel cipher: decrypt(encrypt(p)) = p and len(output) = len(input) for 0 to 239 bytes; encryption and decryption are the same operation | 15.2 | no |
| P5 | Counter block = id as u64 LE (bytes 4..7 zero even when id >= 2^31) then from as u32 LE then 4 zero bytes; later blocks increment big-endian | 15.2 | no |
| P6 | Changing packet id or from changes the whole keystream; changing one ciphertext byte changes only the same plaintext byte (no channel-layer integrity) | 15.2, 12 D10 | no |
| P7 | Valid Data: empty is invalid; absent or zero portnum is invalid; the last portnum occurrence decides; portnum compared as the full 64-bit value | 15.3 | no |
| P8 | Valid Data: each of the 9 known fields with any other wire type is invalid; unknown fields of wire type 0/1/2/5 are skipped without inspection | 15.3 | no |
| P9 | Valid Data applies rules 1 to 4 of 3.2 exactly as the envelope does (varint overflow, tag range, groups, truncation, unsigned length) | 15.3, 3.2 | no |
| P10 | Key selection gives the same result for every order of the keyring | 15.4 | no |
| P11 | At most one candidate is valid and bound; a from-to-key cache changes only trial order; no key is chosen by from alone | 15.4 | no |
| P12 | A channel value above 255 matches no key | 15.4 | no |
| P13 | noKey when no candidate is valid (or none exists); unboundNode when a candidate is valid but none is bound; ok carries the bound owner and plaintext | 15.4 | no |
| P14 | A packet with pki_encrypted true is never channel-decrypted; a packet the node decoded never runs key selection; PKI packets are attributed by the registry alone and never opened as envelopes (proposed, A10) | 15.4, 16.3 | no |
| P15 | A node number listed under two persons is registered to none; listed twice under one person it is that person's | 16.3 | no |
| P16 | An unboundNode packet is never opened, shown, receipted, applied to positions, or entered in the replay window; a warning to the user never shows its content | 16.3 | no |
| P17 | The registry comes only from the host; no mesh message (roster announce included) changes it | 16.3, 11 D10 | no |
| P18 | On P's channel only P's personal key and the client's crew keys are tried; no other personal key (proposed, A16: nor the client's own unless P is the client) | 16.4 | no |
| P19 | Audience table: a personal key opens only types 3 and 4, a crew key only 1, 2 and 4; anything else is wrongAudience, dropped with no receipt and no window entry | 16.4, 16.2 | no |
| P20 | keyIdMismatch when no allowed key has the envelope's key_id; an absent key_id is 0; Open's key-independent checks 1 to 3 run once before key selection (proposed, A14) | 16.4, 7 | no |
| P21 | Seal and Open behave identically whichever role the key has; open(seal(x)) = x; any single changed authenticated byte fails | 7 Draft 10 | yes (envelope.json) |
| P22 | A client seals each text or event with exactly one key; a status sent to friends and to a crew is two envelopes with two msgIds | 16.2 | no |
| P23 | A sender never seals a text or receipts with a personal key nor a roster announce with a crew key (proposed error wrongAudience, A18) | 16.2 | no |
| P24 | No receipt and no read entry for any envelope sealed with a personal key, duplicates included | 11 D10 | no |
| P25 | An event to all friends is written exactly twice (two counted attempts), identical bytes, the 2nd at 30 s x J after the 1st; it ends `sent` when the 2nd is handed over (proposed handling of a missing QueueStatus, A6) | 11 D10 | no |
| P26 | `sent` is terminal and finished: never expires, never superseded, never counted against the 50-event limit (proposed, A5) | 11 D10 | no |
| P27 | A Receipts envelope is sealed with the crew key of the envelopes it lists and lists only pairs opened with that key; batches, the 10-entry limit, hold-off and re-receipt limit are per crew key | 11 D10 | no |
| P28 | A receipt or read under one crew key never counts for an envelope sealed with another key | 11 D10 | no |
| P29 | Suppression drops only a first, still pending, unsealed receipt, on an accepted Receipts envelope under the same crew key from a third node; never a re-receipt, a read, or (proposed, A8, A20) an entry a duplicate matched or an Upgrade pair | 11 D10 | no |
| P30 | The quiet delay is drawn once per batch, uniform in [3 s, 8 s]; the 10 s cap from the first pending entry is unchanged | 11 D10 | no |
| P31 | Superseding applies only among unfinished status events sealed with the same key | 11 D10 | no |
| P32 | No stranger-rule announce in Draft 10; announces on each completed handshake and every 24 to 36 min, sealed with the personal key | 11 D10 | no |
| P33 | A roster announce only refreshes the display name of the registry's person for its node; (proposed, A12) one whose uid differs from that person's uid changes nothing | 11 D10, 16.3 | no |
| P34 | The friend-invite encoder emits exactly festymesh://friend?v=1&id=..&k=..&u=..&n=.. in that order, percent-encoding every non-unreserved byte with uppercase hex | 8.1 | no |
| P35 | decode(encode(key, uid, name)) returns the same key, keyId, uid and name bytes for every valid input | 8.1 | no |
| P36 | Friend-invite decoder check order: badScheme, # malformed, split malformed, missingField (v, id, k, u, n), unsupportedVersion, badKey, id (malformed/keyIdMismatch), badName, badUid | 8.1, 8 | no |
| P37 | The crew decoder answers any friend invite with badScheme and the friend decoder any crew invite | 8.1 | no |
| P38 | A key's role is fixed by how it arrived and stored with it; (proposed, A1) the same 32 bytes are never held twice, in either role or under two owners | 2, 16.1 | no |
| P39 | The keyring holds at most one key per person; (proposed, A2, A3) the client's own key is never replaced by an invite, and a scanned invite never silently replaces a held key | 16.1 | no |
| P40 | The node plan, connect removal and send gate use the client's own personal key, whichever key sealed the envelope being written | 13 D10, 13.5 | partly (node_config.json, with crew_key read as the personal key) |
| P41 | A crew key is never written to a node and never used to decrypt a channel layer | 16.1, 13 D10 | no |
| P42 | Every envelope a client writes goes on channel 0 of its own node, broadcast, whichever key sealed it | 1 D10, 13.5 | partly (send_gate notCrewChannel) |
| P43 | Every opened envelope that passes the audience check goes through one replay window shared by all keys; the echo rule runs before it (proposed, A15); failures of any kind never touch it | 9, 16.4 | no |
| P44 | A client never writes a pre-encrypted (channel-layer) packet | 14 | no |
| P45 | A decoded packet on a channel index other than 0 is never attributed or opened as an envelope (proposed, A11, amends section 1) | 15.4, 1 | no |
| P46 | Crew events and events to all friends together never exceed 50 unfinished; texts stay crew-only | 11 D10, 16.2 | no |
