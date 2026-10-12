# Festy Mesh Protocol, version 1

Normative wire contract between MeshKit (Swift) and any other client (Python reference, future Kotlin/Android). Implement from this file and `spec/vectors/*.json`; you should never need to read the Swift code. The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

Status: Draft 8 (Draft 7 plus replies and read receipts, backward compatible on the wire with one limit for delivery state (section 5); P3-17). Draft 7 was Draft 6 plus two live-session decisions: a commit counts as applied only when the node answered it, or when a discard reboot sent after an unanswered commit is confirmed (13.4); while a discard reboot is pending nothing else is written to that node, an SOS waits for it, and a send is refused with `nodeRestarting` (13.4, 13.5, section 11). Draft 6 was Draft 5 plus five live-session decisions: a client sends a `PRIVATE_APP` packet only on channel 0 of a node that matches its crew (13.5, `notCrewChannel`); an interrupted SOS channel on a node that does not match the crew no longer blocks the next SOS (13.6, step 1); an SOS accepts its own leftover channel on any node, is cancellable only until its precondition has been checked and then always removes its channel (13.6); a cancelled configuration abandons the discard and still writes the first discard reboot once when it had opened the transaction (13.4); every unfinished text expires after 12 h (section 11). Draft 5 was Draft 4 plus two live-session decisions, both in section 13.5: the crew match also requires channel 0 to be PRIMARY, and a client sends no `PRIVATE_APP` packet and no direct packet while the crew match does not hold. Draft 4 was Draft 3 plus the payload ceilings measured on real nodes, section 6, with the text cap lowered from 180 to 160 bytes; and the Phase 2c node configuration rules: a required BLE PIN, device telemetry, the crew-match gate and the discard reboot. Section 13 stays provisional until Phase 0 signs it off; within Draft 8 its plan changed once, `position_broadcast_secs` 600 to 120 (13.3 row 6, P3-18, no version bump: the wire format is unchanged and a node set up with 600 s simply reports that setting as differing). Within Draft 8, section 11 also changed once (P3-17 follow-up, no wire or vector change): a read that meets a pending delivery receipt, and a re-receipt of a read text, go out in both `receipts` and `reads`, so a Draft 7 sender still sees every text delivered; a client MAY turn read entries off. Only the payload ceilings of section 6 and the fact that sealed envelopes cross the air and open (Phase 0, `docs/hardware.md` step 6) were checked on real radios; everything else is verified by software only (Swift tests, Python reference, shared vectors) and is **UNVERIFIED** on hardware.

## 0. Conventions

- Byte strings in this document and in vectors are **lowercase hex** with no `0x` and no separators.
- "BE" is big-endian. Protobuf fixed-width fields (`fixed32`, `fixed64`) are little-endian on the wire, as protobuf defines. Anything not protobuf (AAD, keyId, msgId interpretation) is big-endian, always stated explicitly.
- Timestamps are `int64` milliseconds since the Unix epoch (UTC). Coordinates, where they appear, are WGS84 `lat`/`lng` doubles (this version carries none; positions are native Meshtastic).
- Node numbers are Meshtastic `uint32` node numbers (`MeshPacket.from`).
- Text is UTF-8. Lengths are always in **bytes**, never characters. "Valid UTF-8" means RFC 3629: no overlong forms, no surrogate code points (U+D800 to U+DFFF), nothing above U+10FFFF, no truncated or stray continuation bytes. Noncharacters (such as U+FFFF) and U+FEFF are valid and are kept.
- Protobuf schema: `proto/festy_mesh.proto`. Meshtastic schema: `proto/meshtastic/` pinned to release tag `v2.7.26` (the stable firmware the nodes run).

## 1. Layering (informative)

| Layer | What it carries | Protection |
| --- | --- | --- |
| Meshtastic channel (the **crew channel**) | Everything below | Channel PSK = `channelPSK`, derived from the crew key (section 2); AES-256-CTR, done by the node firmware |
| Native `POSITION_APP` packets | Locations, broadcast by the node itself | Channel PSK only; not part of this spec |
| `PRIVATE_APP` (portnum 256) packets | One `FestyEnvelope` per packet: text, receipts, roster | Channel PSK, plus AES-256-GCM from this spec (end-to-end between phones) |

The node only ever holds `channelPSK`; the crew key itself stays on the phones. Native positions are therefore protected by the PSK alone: anyone holding the PSK (including a captured node) can read and forge positions, but cannot read or forge envelopes (section 12).

Packet profile for `FestyEnvelope` packets (what a client sets on the Meshtastic `MeshPacket`): `portnum = 256`, `channel =` the crew channel index, `to = 0xFFFFFFFF` (broadcast), `hop_limit = 3`. `Data.payload` is the serialized `FestyEnvelope`; every envelope Seal produces is at most **212 bytes**, under the node's measured ceiling of 231 bytes for a broadcast (section 6). Clients set only `portnum` and `payload` in `Data`. Every write to the node (each text attempt and each `Receipts` envelope) carries a fresh, non-zero, phone-chosen random `MeshPacket.id`: Meshtastic nodes drop a repeated `(from, id)` as a duplicate, so a retry gets a new packet id and the same payload bytes. The node's `QueueStatus.mesh_packet_id` and `Routing.request_id` refer to that id, which is how a result is matched to one attempt. `want_ack` handling, retries and receipt timing are policy, not wire format, and are described in section 11.

Receivers process every decoded `PRIVATE_APP` packet, whatever its channel index or `to`: the envelope's own `key_id` and authentication decide. (Conforming senders only use the crew channel, so this matters only for packets that would fail anyway.)

## 2. Crew key and derived values

The **crew key** is 32 bytes from a cryptographically secure RNG, created by the member who creates the crew and shared by QR (section 8). It is never used directly as a key for anything: every key is derived from it with HKDF, and the crew key MUST NOT be given to the node.

HKDF is RFC 5869 HKDF-SHA256 with an **empty salt** (identical to a salt of 32 zero bytes) and `ikm = crew key`. `info` is the ASCII string shown:

| Value | `info` | Output length | Use |
| --- | --- | --- | --- |
| `channelPSK` | `festy-mesh/v1/channel-psk` | 32 | Meshtastic crew channel PSK (`ChannelSettings.psk`; 32 bytes selects AES-256). The only key the node receives |
| `envelopeKey` | `festy-mesh/v1/envelope-key` | 32 | AES-256-GCM key |
| `keyId` bytes | `festy-mesh/v1/key-id` | 4 | `keyId = uint32` read **BE** from these 4 bytes |

Crew channel name for the node (`ChannelSettings.name`, firmware limit 12 bytes including terminator, so at most 11 characters): `"fm"` followed by `keyId` as 8 lowercase hex digits, 10 ASCII characters in total. Example: keyId `a1b2c3d4` gives `fma1b2c3d4`.

A `keyId` of 0 is legal (probability 2^-32; the vectors include such a key). Its protobuf field is then omitted (proto3 default) and decoders MUST treat an absent `key_id` as 0.

## 3. FestyEnvelope wire format

Schema (`proto/festy_mesh.proto`):

| Field | Number | Type | Wire type | Encoding |
| --- | --- | --- | --- | --- |
| `version` | 1 | `uint32` | 0 (varint) | MUST be `1` |
| `type` | 2 | `PayloadType` (enum) | 0 (varint) | `1` text, `2` receipts, `3` roster announce |
| `key_id` | 3 | `fixed32` | 5 (32-bit) | 4 bytes little-endian; omitted if 0 |
| `nonce` | 4 | `bytes` | 2 (length-delimited) | exactly 12 bytes |
| `ciphertext` | 5 | `bytes` | 2 (length-delimited) | AES-256-GCM output: encrypted body then the 16-byte tag |

### 3.1 Canonical encoding (encoders MUST produce exactly this)

Fields in ascending field-number order, no unknown fields, minimal varints, defaults omitted (only `key_id == 0` can be a default here). Byte layout for the common case where `key_id != 0`:

```
08 <version=01>
10 <type>
1d <key_id, 4 bytes little-endian>
22 0c <nonce, 12 bytes>
2a <len varint> <ciphertext>
```

`<len varint>` is 1 byte when the ciphertext is under 128 bytes and 2 bytes (`lo|0x80`, `hi`) otherwise. So the fixed overhead of an envelope is 24 bytes plus the length varint plus the ciphertext (19 plus those when `key_id == 0`).

### 3.2 Decoding rules (normative)

Decoders MUST implement exactly the rules below, for the envelope and for the bodies of section 5. They are a strict subset of what generic protobuf runtimes do: stock decoders differ on several of these points (varint overflow, field-number range, group handling, UTF-8 checking, repeated-field merging), so an implementation MUST NOT rely on a generic library's leniency or defaults. A small hand-written reader is the expected approach; a library MAY be used only behind explicit checks that make it follow these rules, and all vectors MUST pass. Decoders MUST NOT require canonical form; only encoders produce it.

The input is read as a sequence of fields from the first byte to the last. A **violation** is any of the following; in the envelope a violation is `malformed` (subject to the version rule of section 3.3), in a body it is `malformedBody`.

1. **Varint.** 1 to 10 bytes; every byte but the last has its high bit set. The value is the little-endian base-128 concatenation of the low 7 bits. A varint still unfinished after 10 bytes, or one whose value exceeds 2^64 - 1 (10 bytes with a 10th byte above `0x01`), is a violation. Non-minimal varints (redundant `0x80 ... 0x00` padding) are accepted, including for tags and lengths.
2. **Tag.** Each field starts with a varint tag. `field number = tag >> 3`, `wire type = tag & 7`. The field number MUST be 1 to 2^29 - 1 (so a tag value of 2^32 or more is a violation, as is field number 0).
3. **Wire types.** Only 0 (varint), 1 (8 bytes), 2 (length-delimited) and 5 (4 bytes) exist. Wire types 3 and 4 (groups) and 6 and 7 are violations, for known and unknown fields alike.
4. **Values.** Wire type 0 is a varint (rule 1). Wire types 1 and 5 need 8 and 4 more bytes. Wire type 2 is a length varint `L` followed by `L` bytes, and `L` (compared as a full **unsigned** 64-bit value, never narrowed or read as signed first: in Kotlin, `ULong` or `java.lang.Long.compareUnsigned`) MUST NOT exceed the bytes left. Input that ends inside a tag or a value is a violation. Every varint value in this spec is unsigned 64-bit, and every comparison on one is unsigned.
5. **Known fields** are exactly the fields of the message being decoded: `FestyEnvelope` (section 3), the body message selected by `type`, or `Receipt` inside a `receipts` entry, a `reads` entry or `reply_to` (section 5). A field number that belongs only to another message is unknown here (so field 4 inside a `TextBody` is unknown, even though field 4 is `node_num` in a roster body; field 3 is `reply_to` in a `TextBody` and `display_name` in a roster body). A known field with a wire type other than the one in its schema is a violation.
6. **Unknown fields** (any other field number) are skipped after reading their value with rule 4; their content is never inspected (for example, an unknown length-delimited field may hold invalid UTF-8).
7. **Order and repetition.** Fields may appear in any order. A singular known field that appears more than once takes the **last** value. For an embedded message (`reply_to`) the last occurrence replaces the earlier ones entirely: occurrences are never merged field by field, unlike the default of generic protobuf runtimes. The repeated fields `receipts` and `reads` each collect every occurrence in order.
8. **Absent fields** have their proto3 default (0 or empty) and then fail or pass the normal checks of section 7 (an absent `nonce` is `badNonceLength`; an absent `ciphertext` is `ciphertextTooShort`).
9. **Integers.** `version` and `type` are compared as the **full 64-bit** varint value, never truncated: a `version` of 2^32 + 1 is `unsupportedVersion`, a `type` of 2^32 + 1 is `unknownType`. `sent_at_ms` is the 64-bit value read as unsigned; the limit of section 5 (`< 2^42`) applies to that value, so a negative `int64` (a 10-byte varint) fails it.
10. **Strings** (`text`, `uid`, `display_name`): every occurrence of a known string field MUST be valid UTF-8 (section 0), including an occurrence that a later one replaces. Invalid UTF-8 is a violation (`malformedBody`).
11. **Embedded messages.** Each `receipts` entry, each `reads` entry and each occurrence of `reply_to` is a `Receipt` message parsed with these same rules; a violation inside any of them is a violation of the body, including inside a `reply_to` occurrence that a later one replaces (as for strings, rule 10).
12. **Size.** Open does not enforce any limit of section 6 on its input; those limits are a property of what is sent.

Bytes that follow a version bump (section 3.3) are the way to make incompatible changes, not unknown fields.

### 3.3 Version (checked first)

`version` MUST be 1 in this spec. The version is checked before any other property of the envelope, so that a future version with a different layout is reported as `unsupportedVersion` rather than `malformed`:

1. Read fields with the rules of section 3.2 until the end of the input or the first violation, remembering the value of every `version` field read without a violation.
2. If at least one `version` field was read and the last one read is not 1: `unsupportedVersion`, whether or not a violation followed.
3. Otherwise, if a violation was found: `malformed`.
4. Otherwise (the whole input parsed): if `version` is not 1, including when it is absent: `unsupportedVersion`. An empty input is therefore `unsupportedVersion`.

So a version-2 envelope that is truncated, or that uses a field number or wire type this version rejects, is `unsupportedVersion`; garbage before any `version` field is `malformed`.

## 4. Message id, nonce, AAD and AES-GCM

- **nonce**: 12 bytes from a CSPRNG, fresh for every envelope sealed under a key. (Tests inject fixed nonces; production code MUST NOT.)
- **msgId**: `uint64` read **BE** from `nonce[0..8]`. It is not a separate field. Because the nonce is random, msgIds are random 64-bit values, unique per sender with overwhelming probability. A msgId is identified together with its sender node number: `(fromNode, msgId)`.
- **fromNode**: the sender seals with its **own Meshtastic node number as learned from the node in the handshake** (`MyNodeInfo.my_node_num`), never 0 and never a placeholder. A client MUST NOT seal before it knows that number. Receivers use the `MeshPacket.from` of the packet carrying the envelope; the node firmware stamps its own number there, so the two agree. Seal itself (section 7) is a pure function and does not check `fromNode`; the rule is enforced by the client.
- **AAD** (additional authenticated data), exactly 10 bytes, built from values, not from serialized bytes:

  | Offset | Size | Value |
  | --- | --- | --- |
  | 0 | 1 | `version` |
  | 1 | 1 | `type` |
  | 2 | 4 | `keyId`, BE |
  | 6 | 4 | `fromNode`, BE |

  Binding `fromNode` means a captured envelope re-sent under another node number fails authentication.
- **AES-256-GCM**: key `envelopeKey` (section 2), the 12-byte nonce, the AAD above, **128-bit tag**, tag appended to the ciphertext. Plaintext is the serialized body for `type` (section 5). Standard GCM, e.g. `CryptoKit.AES.GCM`, Android `AES/GCM/NoPadding` with `GCMParameterSpec(128, nonce)`, Python `cryptography` `AESGCM`.

## 5. Bodies (the plaintext)

Every body begins with `sent_at_ms` so one freshness check covers all types. It is the sender's wall clock (Unix ms, UTC; not node or GPS time): for a text, when the user queued it, unchanged across retries (so the 12 h expiry of section 11 keeps it inside the 24 h replay window); for `Receipts` and roster bodies, when the envelope is sealed. A body MUST satisfy its limits both when sealing (sender) and after decrypting (receiver); violating them is `invalidBody`.

Canonical encodings (same rules as section 3.1: field order, minimal varints, defaults omitted; for the body messages, a zero value is omitted). Bodies are decoded with the rules of section 3.2.

| `type` | Message | Fields (number, wire type) | Limits |
| --- | --- | --- | --- |
| 1 text | `TextBody` | `sent_at_ms` (1, 0), `text` (2, 2), `reply_to` (3, 2, `Receipt`) | `0 <= sent_at_ms < 2^42`; `text` **1 to `MAX_TEXT_BYTES` = 160 bytes without `reply_to`, 1 to `MAX_REPLY_TEXT_BYTES` = 144 bytes with it** |
| 2 receipts | `ReceiptsBody` | `sent_at_ms` (1, 0), `receipts` (2, 2, repeated `Receipt`), `reads` (3, 2, repeated `Receipt`) | `0 <= sent_at_ms < 2^42`; **1 to 10 entries in total across `receipts` and `reads`** (a body with only `reads` is valid; none in either is `invalidBody`) |
| 3 roster announce | `RosterAnnounceBody` | `sent_at_ms` (1, 0), `uid` (2, 2), `display_name` (3, 2), `node_num` (4, 5) | `0 <= sent_at_ms < 2^42`; `uid` 1 to 64 bytes; `display_name` 1 to 32 bytes; `node_num != 0` |

`Receipt` (also the message reference of `reply_to`) is `from_node` (1, wire type 5, fixed32) then `msg_id` (2, wire type 1, fixed64, little-endian on the wire like all protobuf fixed64; `msg_id` is the **numeric** msgId, i.e. the BE reading of `nonce[0..8]` of the acknowledged envelope). A zero field is omitted, so a receipt is at most 14 bytes of content, 16 with its own tag and length. A receipt whose `from_node` or `msg_id` is 0 is valid (a fully zero receipt encodes as the empty entry `12 00`).

**Receipt entries are a list on the wire and a set to the receiver.** Open returns the entries of each list exactly as decoded, in wire order, duplicates included; the 1-to-10 limit counts the entries of `receipts` and `reads` together, as encoded, duplicates included. Duplicate entries are valid. A receiver applies the entries as a set: a duplicate has no further effect. Senders SHOULD NOT emit duplicates and SHOULD keep the order given by the caller. `reads` is the same kind of list: texts the sending member has read, each entry naming `(from_node, msg_id)` of the text as in `receipts`. A read entry also means delivered. The same `(from_node, msg_id)` in both lists is valid and counts as read.

**`reply_to`** names the text this one answers, by the `(from_node, msg_id)` it was sent with (`from_node` is the node number the original was sealed with, section 4; `msg_id` is its numeric msgId, as in a receipt). Presence is by occurrence: absent means the text is not a reply, and a present but fully zero reference encodes as the empty entry `1a 00` and is valid, like a zero receipt. A repeated `reply_to` takes the last occurrence (rule 7 of section 3.2). The protocol does not check that the referenced text exists, and a receiver that does not know it shows the reply without a quote. A quote shows only the referenced text, never that text's own quote.

**Draft 7 decoders.** A Draft 7 decoder skips field 3 of a text (rule 6) and shows a reply as a plain text. It skips `reads` the same way, so it never sees reads, and a `ReceiptsBody` with only `reads` has no `receipts` entries and is `invalidBody` to it. A Draft 8 sender therefore never lets a read stand in for a delivery receipt that is still owed: a read that meets a pending receipt, and a re-receipt of a read text, carry the pair in both lists (section 11, Upgrade and Re-receipt), and a reads-only envelope carries only reads whose receipt already went out. A Draft 7 sender thus sees every text delivered and none read; that is the one limit of Draft 8 with Draft 7 clients. Conversely, Draft 8 makes field 3 of `TextBody` and `ReceiptsBody` known: a body that a Draft 7 decoder opened with arbitrary content in field 3 is `malformedBody` under Draft 8 unless that content is a valid `Receipt`. No conforming Draft 7 sender emits field 3.

Wire tags for reference: `08` sent_at_ms; text `12`, `reply_to` `1a`; receipts entries `12`, reads entries `1a` (each followed by a length); roster `12` uid, `1a` display_name, `25` node_num; inside `Receipt` `0d` from_node, `11` msg_id.

The `2^42` bound on `sent_at_ms` (year 2109) caps its varint at 6 bytes, which the size budget (section 6) depends on. Strings MUST be valid UTF-8 (rule 10 of section 3.2; invalid UTF-8 is `malformedBody`, never `invalidBody`) and MUST NOT be normalised or trimmed by the protocol layer; UI may validate more.

## 6. Size budget

### 6.1 What the node accepts (measured)

Measured on firmware 2.7.26 (T1000-E, `PRIVATE_APP` on the crew channel, `hop_limit` 3, written as in section 1 with only `portnum` and `payload` in `Data`; `docs/hardware.md` step 6, **VERIFIED**) and explained by the firmware source:

| Constant | Bytes | Where it comes from |
| --- | --- | --- |
| `MAX_BROADCAST_PAYLOAD` | **231** | A LoRa frame is 255 bytes and the packet header 16, so the encoded `Data` holds at most 239 bytes. For portnum 256 that is 3 bytes of portnum, 3 bytes of payload tag and 2-byte length, the payload, and a 2-byte `bitfield` field that the firmware adds to every packet it originates (`Router::perhapsEncode`): 239 - 3 - 3 - 2 = 231. A broadcast of 232 or 233 bytes comes back as `TOO_LARGE` |
| `MAX_DIRECT_PAYLOAD` | **219** | A direct packet to a node whose public key the sending node holds is PKI-encrypted, which costs 12 more bytes (`MESHTASTIC_PKC_OVERHEAD`): 231 - 12. A direct packet of 220 bytes comes back as `TOO_LARGE`. (Without the destination's key the firmware refuses the direct packet, `PKI_SEND_FAIL_PUBLIC_KEY`; source only, untested) |
| `MAX_TORADIO_PAYLOAD` | **233** | `Constants.DATA_PAYLOAD_LEN`, the size of the `payload` field when the node decodes a client's `ToRadio`. A longer payload is dropped **without any answer**: no `QueueStatus`, no routing result (236 and 239 seen), so a client waiting for a result would wait forever |

`TOO_LARGE` arrives within 0.3 s as a `ROUTING_APP` packet from the client's **own** node (`MeshPacket.from` = its node number) with `Data.request_id` = the packet id and `Routing.error_reason` = `TOO_LARGE` (7). The node also reports it in the packet's `QueueStatus`, as `res` = 7, most likely before the routing packet (firmware source: `Router::send` returns the routing error, and `MeshService::sendToMesh` puts it into `QueueStatus.res`; the Phase 0 measurement did not record the `QueueStatus`, so this is **UNVERIFIED** on a node). Either one is the `TOO_LARGE` result.

Drafts 1 to 3 assumed a 233-byte ceiling and allowed 180-byte texts, whose envelope is 232 bytes ("1 byte of headroom"). Phase 0 measured 231, so such a text could not be sent; Draft 4 lowers the text cap to 160 bytes. Draft 3 and Draft 4 clients do not fully interoperate: a Draft 3 text of 161 to 179 bytes (an envelope of 213 to 231 bytes) does go out, but a Draft 4 receiver drops it as `invalidBody`, with no receipt, under the same envelope version 1. No Draft 3 client was ever deployed.

### 6.2 Worst-case envelopes

Worst cases with `key_id != 0` and a 6-byte `sent_at_ms` varint:

| Body | Plaintext | Ciphertext (+16) | Envelope |
| --- | --- | --- | --- |
| Text, `MAX_TEXT_BYTES` = 160 bytes | 7 + 1 + 2 + 160 = 170 | 186 | 24 + 2 + 186 = **212** |
| Reply text, `MAX_REPLY_TEXT_BYTES` = 144 bytes, full-size `reply_to` | 7 + 1 + 2 + 144 + 16 = 170 | 186 | 24 + 2 + 186 = **212** |
| Receipts, 10 entries | 7 + 10 x 16 = 167 | 183 | 24 + 2 + 183 = **209** |
| Receipts and reads, 10 entries in total in any split | 7 + 10 x 16 = 167 | 183 | 24 + 2 + 183 = **209** |
| Roster, uid 64 + name 32 | 7 + 2 + 64 + 2 + 32 + 5 = 112 | 128 | 24 + 2 + 128 = **154** |

So **every envelope Seal produces is at most 212 bytes** (Open accepts longer ones, section 3.2 rule 12): 19 bytes under `MAX_BROADCAST_PAYLOAD` and 7 under `MAX_DIRECT_PAYLOAD`, so an envelope fits whichever way it is sent. The text cap is the largest that keeps 212 (a 161-byte text gives 213). A `reply_to` costs 16 bytes at most (a full-size reference is 14 bytes plus its tag and length), so a reply text is capped at 144 bytes (a 145-byte reply text gives 213). An 11th entry in `receipts` and `reads` together would give 225 bytes, so 10 stays the limit. The roster limits keep 58 bytes of room and are unchanged.

`MAX_ENVELOPE_BYTES` = 219, the smaller of the two node ceilings. Senders MUST reject, before sealing, any body that exceeds its limits (`invalidBody`); there is no chunking. Sealing MUST also fail with `payloadTooLarge` if the serialized envelope would exceed `MAX_ENVELOPE_BYTES` (unreachable with valid bodies; it guards future edits of the limits).

### 6.3 Send limits (client MUST)

A client MUST check the size of every packet it writes to the node, of any port, **before** writing it, and refuse it with an error to the caller (nothing is written, and the refusal is final: not retried):

- a broadcast (`to = 0xFFFFFFFF`) whose `Data.payload` is longer than `MAX_BROADCAST_PAYLOAD` (231);
- a direct packet (`to` neither the broadcast address nor the client's own node) whose payload is longer than `MAX_DIRECT_PAYLOAD` (219);
- any packet whose payload is longer than `MAX_TORADIO_PAYLOAD` (233), including one to the client's own node (admin messages, section 13).

The client's **own node** is `MyNodeInfo.my_node_num` from the current session's handshake (never a number remembered from an earlier session or another node). A client writes no packet before it knows it.

The limits are measured for portnum 256. A portnum below 128 takes 1 byte less in `Data`, so for such ports they are 1 byte conservative; that is accepted. A packet that also sets `want_response` (position requests) carries 2 more bytes in `Data`; its payloads are far below the limits.

A `TOO_LARGE` result for a packet the client wrote (a `QueueStatus` with `res` = 7, or a `TOO_LARGE` routing result from the client's own node) is **permanent**: the client MUST NOT retry that packet (for texts, section 11), and a `QueueStatus` with `res` = 7 is not a refusal in the sense of section 11. A client never writes a payload above 233 bytes, so it never waits on a packet the node drops in silence.

## 7. Seal and open

**Seal(crewKey, fromNode, type, body, nonce) -> envelope bytes**. Steps, in order; the first failure is the result:

1. Validate `body` against the limits of section 5 (lengths in UTF-8 bytes, entry count, `sent_at_ms` range, `node_num != 0`), else `invalidBody`. A string that is not a sequence of Unicode scalar values (for example a Java/Kotlin `String` holding an unpaired surrogate), or byte input that is not valid UTF-8, is also `invalidBody`: Seal MUST NOT use a replacing encoder (Kotlin's `toByteArray(UTF_8)` silently turns an unpaired surrogate into `?`; use a `CharsetEncoder` set to `REPORT`). (This step comes before the nonce check: an invalid body with a bad nonce reports `invalidBody`.)
2. If `nonce` is not exactly 12 bytes: `badNonceLength`.
3. Derive `envelopeKey` and `keyId` (section 2). Serialize the body canonically (section 5), build the AAD (section 4), AES-256-GCM encrypt with `nonce`.
4. Serialize the envelope canonically (section 3.1). If it is longer than `MAX_ENVELOPE_BYTES` (219 bytes, section 6.2): `payloadTooLarge`.

Seal does not validate `fromNode` (section 4).

**Open(crewKey, fromNode, envelope bytes) -> (type, msgId, body)**. Checks run in this order and stop at the first failure:

| # | Check | Error |
| --- | --- | --- |
| 1 | Version and envelope parse, exactly as in section 3.3 | `unsupportedVersion` or `malformed` |
| 2 | `type` not 1, 2 or 3 | `unknownType` |
| 3 | `nonce` length is not 12 | `badNonceLength` |
| 4 | `key_id` differs from this crew's `keyId` | `keyIdMismatch` |
| 5 | `ciphertext` shorter than 17 bytes | `ciphertextTooShort` |
| 6 | GCM authentication fails: wrong key, wrong `fromNode`, or (once checks 1 to 5 pass) any changed value of the nonce, ciphertext, tag, `version`, `type` or `key_id` | `authFailed` |
| 7 | The decrypted body violates section 3.2 (including invalid UTF-8 in a string field) | `malformedBody` |
| 8 | The body violates the limits of section 5 | `invalidBody` |

A ciphertext of exactly 16 bytes would be an empty body plus a tag; it is still `ciphertextTooShort`, because every valid body is at least 1 byte.

Envelope bytes are malleable outside the authenticated values: anyone holding the channel PSK can add unknown fields or pad varints without any error. Identify an envelope only by `(fromNode, msgId)`, never by its bytes.

Open does **not** check freshness or duplicates; the caller then runs the replay window (section 9) with the returned `sent_at_ms` and `(fromNode, msgId)`, and only inserts into the window after Open succeeded. Every envelope that opens, of every type (text, receipts, roster), goes through the window, and only an `accept` is acted on: a `duplicate`, `stale` or `future` receipt or roster envelope is ignored. A message that fails to open MUST NOT touch the window.

Error identifiers are the exact strings above (they appear in vectors).

## 8. Crew QR payload

A single URI string, encoded in a QR code:

```
festymesh://join?v=1&id=<keyId, 8 lowercase hex>&k=<crew key, base64url>&n=<crew name, percent-encoded>
```

- `k`: RFC 4648 section 5 base64url **without padding**: exactly 43 characters for 32 bytes.
- `n`: the crew name, UTF-8, **1 to 32 bytes**, no control characters (U+0000 to U+001F, U+007F). Encoders percent-encode every byte that is not an unreserved character (`A-Z a-z 0-9 - . _ ~`) as `%` plus two **uppercase** hex digits. Space is `%20`; `+` is `%2B`; `=` is `%3D`; `&` is `%26`.
- Encoders MUST emit the parameters in the order `v`, `id`, `k`, `n`, with nothing before `festymesh://join?` and nothing after `n`'s value.

Decoder rules (strict everywhere: no whitespace trimming, no fragment, no authority other than `join`, nothing decoded except the value of `n`). Checks run **in the order of the table**, and the first failure is the reported error:

| Step | Failure | Error |
| --- | --- | --- |
| Starts with exactly `festymesh://join?` | no | `badScheme` |
| Contains `#` | yes | `malformed` |
| Split everything after `?` on `&`. Each item MUST contain exactly one `=`, with a non-empty name before it: an empty query, an empty item (such as a trailing `&`), an item without `=`, an empty name, and an item with a second `=` (a raw `=` inside a value) are all violations. A parameter name that appears twice, even an unknown one, is a violation | violation | `malformed` |
| `v`, `id`, `k`, `n` all present (other parameters are ignored) | missing | `missingField` |
| `v == "1"` | no | `unsupportedVersion` |
| `k` is valid unpadded base64url (alphabet `A-Za-z0-9-_`) decoding to exactly 32 bytes (decoders accept a final character whose unused low bits are non-zero; encoders always emit zero bits) | no | `badKey` |
| `id` is exactly 8 hex digits (ASCII `0-9 a-f A-F`) and equals the derived `keyId` | no | `keyIdMismatch` (if not 8 hex digits: `malformed`) |
| `n` percent-decodes (`%XX`, either case; `+` is a literal `+`, never a space) to 1 to 32 valid UTF-8 bytes without control characters | no | `badName` (a bad `%` escape is `badName`) |

Decoders work on the UTF-8 bytes of the scanned string and accept the parameters in any order. Parameter names are compared exactly as written, byte for byte and case-sensitively: they are never percent-decoded, so `%76=1` is an unknown parameter named `%76`, not `v`, and `V` is not `v`. The values of `v`, `id` and `k` are also used as written (never percent-decoded): `v` is compared as a string, `k` is decoded as base64url, and `id` is read as 8 hexadecimal digits in either case and compared numerically with `keyId` (so `A1B2C3D4` matches keyId `a1b2c3d4`). Only the value of `n` is percent-decoded; in it, a raw (unescaped) space, `/`, `?` or non-ASCII character is accepted as is, while a raw `=` is a violation of the split step. Control characters means exactly U+0000 to U+001F and U+007F (C1 controls are allowed).

An encoded payload is pure ASCII (every other byte is percent-encoded); put it in a byte-mode QR symbol without an ECI header, so scanners do not guess a character set. A raw non-ASCII character in a scanned `n` counts as its UTF-8 bytes.

The QR carries the crew key in the clear: showing it is an invitation (section 12). Rotating the crew key means a new QR; there is no in-band rekey in version 1.

## 9. Replay and duplicate window

Radio links deliver duplicates (relays, retries) and an attacker can replay recorded packets. Receivers keep a bounded cache of seen `(fromNode, msgId)` pairs. Constants: `MAX_AGE_MS = 86_400_000` (24 h), `MAX_FUTURE_MS = 600_000` (10 min), `CAPACITY = 4096` (parameter in tests).

`check(fromNode, msgId, sentAtMs, nowMs) -> accept | stale | future | duplicate`, where `nowMs` is the receiver's wall clock. Steps, in order:

1. **Expire**: remove every entry whose stored `sentAtMs < nowMs - MAX_AGE_MS`.
2. If `sentAtMs < nowMs - MAX_AGE_MS`: return `stale` (no state change beyond step 1).
3. If `sentAtMs > nowMs + MAX_FUTURE_MS`: return `future`.
4. If `(fromNode, msgId)` is present: return `duplicate`.
5. Insert the pair with its `sentAtMs` and an increasing insertion sequence number. While size exceeds `CAPACITY`, remove the entry with the smallest `(sentAtMs, insertion sequence)`. Return `accept`.

Step 1 runs on every call, including calls that return `stale` or `future`. A duplicate does not refresh the stored `sentAtMs` or sequence number. A new entry that is the oldest at capacity is inserted and then immediately evicted by step 5; the verdict is still `accept`, and a later copy is accepted again. Boundaries: a message exactly `MAX_AGE_MS` old is accepted; exactly `MAX_FUTURE_MS` ahead is accepted. Verdict strings are exact.

The window MUST be persisted so a restart does not reopen the replay hole. Making an `accept` durable before acting on it (showing, receipting) is RECOMMENDED; an implementation that saves just after acting (MeshKit does) can show that one text a second time if it stops between the two. Its serialization is not part of the wire contract, but a stored window MUST be validated when loaded (entry count within capacity, no duplicate pairs); a stored window that fails validation is discarded and replaced by an empty one. What the window does not cover is listed in section 12.

## 10. Test vectors

Files in `spec/vectors/`, all JSON, UTF-8. Top-level key `"format": 1`. Hex fields are lowercase. 32-bit values (`from_node`, `node_num`) are JSON integers; 64-bit msgIds are 16-digit hex strings (JSON numbers cannot hold them); `sent_at_ms` is a JSON integer (it is below 2^42; seal-error cases may hold a negative value). `key_id` is an 8-digit hex string. Case names are unique within a file. JSON strings may contain any Unicode scalar, including a leading U+FEFF; a checker MUST use a JSON parser that keeps it.

**`crew_key.json`**: `{"format":1, "cases":[{"name", "crew_key", "key_id", "channel_psk", "envelope_key", "channel_name"}]}`. A checker derives the last four from `crew_key` and compares, and asserts that `channel_psk`, `envelope_key` and `crew_key` are pairwise different.

**`envelope.json`**: `{"format":1, "seal_open":[...], "open_ok":[...], "open_errors":[...], "seal_errors":[...]}`.

- `seal_open` case: `{"name", "crew_key", "from_node", "nonce", "type", "body", "msg_id", "body_plaintext", "aad", "ciphertext", "envelope", "envelope_length"}`. `type` is `"text"`, `"receipts"` or `"roster_announce"`. `body` per type: text `{"sent_at_ms", "text"[, "reply_to": {"from_node", "msg_id"}]}`; receipts `{"sent_at_ms", "receipts":[{"from_node", "msg_id"}][, "reads":[{"from_node", "msg_id"}]]}`; roster `{"sent_at_ms", "uid", "display_name", "node_num"}`. When `reply_to` is absent from a body the field is absent on the wire (the text is not a reply); a `reply_to` of zeros is a present reference. `receipts` is always present in a receipts body (an empty list when only reads are sent), and `reads` is present only when the case has read entries, except in a `seal_errors` case, which may hold `"reads": []`; an absent `reads` and an empty one both mean no read entries on the wire. A checker MUST (1) seal with the given `nonce` and compare `body_plaintext`, `aad`, `ciphertext`, `envelope` byte for byte, (2) open `envelope` and compare `type`, `msg_id`, `body`, and (3) assert `envelope_length == len(envelope) <= 212` (section 6.2).
- `open_ok` case: `{"name", "crew_key", "from_node", "envelope", "type", "msg_id", "body"}`. Envelopes (and authenticated bodies) in valid but non-canonical encodings (section 3.2); opening MUST succeed and return exactly `type`, `msg_id` and `body` (the entries of `receipts` and of `reads`, each list in wire order, duplicates included; `reply_to` is the last occurrence). Only decoding is checked; there is no re-seal.
- `open_errors` case: `{"name", "crew_key", "from_node", "envelope", "expect_error"}`; opening MUST fail with exactly `expect_error`.
- `seal_errors` case: `{"name", "crew_key", "from_node", "nonce", "type", "body", "expect_error"}`; sealing MUST fail with exactly `expect_error`.

**`qr.json`**: `{"format":1, "encode":[{"name","crew_key","crew_name","qr"}], "decode_ok":[{"name","qr","crew_key","key_id","crew_name"}], "decode_errors":[{"name","qr","expect_error"}]}`. Encoders must reproduce `qr` exactly; decoders must return the key, keyId and name (compared as UTF-8 bytes), or the exact error.

**`replay.json`**: `{"format":1, "max_age_ms", "max_future_ms", "scenarios":[{"name", "capacity", "steps":[{"now_ms", "from_node", "msg_id", "sent_at_ms", "expect", "expect_size"}]}]}`. Each scenario starts with an empty window of the given `capacity`; for each step the checker calls `check` and compares the verdict to `expect`, then compares the number of entries stored to `expect_size`.

**`node_config.json`** (section 13, provisional): `{"format":1, "layout":"crew-only", "plan":[...], "plan_errors":[...], "diff":[...], "connect":[...], "transaction_abort":[...], "send_gate":[...], "commit_outcome":[...], "sos":{"add", "remove"}, "sos_precondition":[...]}`.

- Operations are JSON objects with an `"op"` key: `{"op":"set_channel", "index", "role", "name", "psk", "position_precision", "uplink_enabled", "downlink_enabled"}` (`psk` hex; a removal is `{"op":"set_channel", "index", "role":"DISABLED"}` with no other keys); `{"op":"remove_channels_above", "index"}`; `{"op":"begin_edit_settings"}`; `{"op":"set_config", "section", "fields":{...}}` and `{"op":"set_module_config", "section", "fields":{...}}` (protobuf field names; enum values as names; the fields are the planned fields of that section); `{"op":"set_owner", "fields":{"long_name", "short_name"}}`; `{"op":"commit_edit_settings"}`; `{"op":"reboot", "seconds"}` (the discard reboot of section 13.4, `AdminMessage.reboot_seconds`). `options` holds any of `ble_pin` (integer), `development_keep_node_pin` (`true`), `owner_long_name` and `owner_short_name`; an absent key is not given (and `development_keep_node_pin` absent means off; the vectors never contain it as `false`).
- `plan` case: `{"name", "crew_key", "options", "steps":[op...]}`. A checker builds the plan and compares the operations in order, every key and value.
- `plan_errors` case: `{"name", "crew_key", "options", "expect_error"}`; building the plan MUST fail with exactly `missingPin`, `badPin` or `badOwnerName`.
- `diff` case: `{"name", "crew_key", "options", "node", "differs":[setting id...], "writes":[op...]}`. `node` is the node's state: `{"channels":[{"index", "role", "name", "psk", "has_module_settings", "position_precision", "uplink_enabled", "downlink_enabled"}], "config":{"device":{...}, "lora":{...}, "position":{...}, "bluetooth":{...}}, "module_config":{"telemetry":{...}}, "owner":{"long_name", "short_name"}}`, where any absent key, section or channel has its protobuf default (DISABLED for a channel, `has_module_settings` false, the name of enum value 0 for an enum, and 0, false or empty otherwise). The value-0 names (pinned protobufs `v2.7.26`): `device.role` `CLIENT`, `device.rebroadcast_mode` `ALL`, `lora.region` `UNSET`, `lora.modem_preset` `LONG_FAST`, `position.gps_mode` `DISABLED`, `bluetooth.mode` `RANDOM_PIN`, channel `role` `DISABLED`. `position_precision` counts only when `has_module_settings` is true. Values have their protobuf field's JSON type (bools `true`/`false`, integers, enum names as strings, bytes as lowercase hex); `1` is not `true`. Every channel entry has an `index` from 0 to 7 and no index appears twice; anything else is an invalid vector. Keys the plan does not check (such as `lora.tx_power`, or a whole `security` section) may appear and MUST be ignored. A write operation lists only the planned values; merging them into the node's current message (section 13.3) is not part of the vector. A checker computes the checks of section 13.4 and compares `differs` (setting ids in plan order: the `channel[0]` checks in the order listed in 13.4, extra channels by ascending index, then operations 4 to 9 in the order their fields are listed in the 13.3 table), then the writes in order (removals expanded highest index first; `differs` empty means `writes` empty). A readback is the same computation on the state after writing: operation 1 leaves channel 0 with `has_module_settings` true and exactly the listed values, a removal leaves `{index, role: DISABLED}` with empty settings, and a section write sets the listed fields.
- `connect` case (section 13.5): `{"name", "crew_key", "node", "crew_match", "writes":[op...]}`, `node` as in `diff`. A checker computes the crew match (`true` or `false`) and the writes on connect: the removals of every enabled channel at index 1 to 7, highest index first, when `crew_match` is true, and `[]` when it is false (whatever channels are enabled).
- `send_gate` case (section 13.5): `{"name", "crew_key", "node", "packet":{"portnum", "to", "channel"}, "refusal"[, "node_restarting"]}`. `node` holds only `channels` (all 8 slots, except in the cases that test a missing slot). A channel index absent from `node.channels` is a slot the dump did not carry: it counts as enabled for the direct-packet rule, and an absent slot 0 never matches. Within a carried entry an absent key has its protobuf default, so an entry without `role` is DISABLED. This differs from `diff` and `connect`, where an absent channel is DISABLED. `packet.to` is `"broadcast"`, `"own"` (the client's own node) or `"other"` (a direct packet to another node). `refusal` is what the client says about writing that packet to that node: `null` (allowed), `"notConfiguredForCrew"` (the send gate), `"notCrewChannel"` (the crew-channel rule, checked second), `"extraChannelEnabled"` (the direct-packet rule, checked third) or `"nodeRestarting"` (checked last). `packet.channel` is the `MeshPacket.channel` index. `node_restarting` is optional (absent means `false`; when present it is a JSON bool): `true` means the node is restarting (section 13.4) and the packet is not the discard reboot; `nodeRestarting` then refuses every packet whatever its port, `to` and channel, those the send gate exempts included, after the other three reasons.
- `transaction_abort` case (section 13.4): `{"name", "crew_key", "options", "node", "fail_at", "sent":[op...]}`. Take the `writes` the diff gives for `node` and `options` and let the write at 0-based index `fail_at` fail. `sent` is every write the client sends, in order: the writes up to and including the failing one, then `{"op":"reboot", "seconds":2}` if the failing write is `begin_edit_settings` or anything after it, and nothing more otherwise (a failed channel write ends the run). `sent` ends with the first discard reboot: repeats and the confirmation of section 13.4 are behaviour, not vector content. The failing write was handed to the node and failed (a non-zero `res`; for any write but the commit also a missing `QueueStatus`). A case may carry `"outcome":"unknown"` (the only value; absent means the write failed with a non-zero `res`), only with `fail_at` at the index of `commit_edit_settings` in `writes` (always the last write; a case with `outcome` elsewhere, or with any other value, is an invalid vector, not a client error): the commit was handed over and no answer came in time, and `sent` is the writes up to and including the commit, then `{"op":"reboot", "seconds":2}` (section 13.4). A delivered commit is not a failure and has no case here (see `commit_outcome`).
- `commit_outcome` case (section 13.4, "The commit"): `{"name", "answer", "link_lost_at_ms", "outcome"}`. `answer` is `null` (no `QueueStatus` for the commit ever arrived) or `{"at_ms", "res"}`; `link_lost_at_ms` is `null` or the time the link loss was processed; both are milliseconds from the hand-over (`null` also stands for "not within the case"). `outcome` is `"delivered"`, `"failed"` or `"unknown"`: delivered when `res` is 0 and `at_ms` is at most 10 000 and, if there is a loss, at most `link_lost_at_ms`; failed when `res` is not 0 under the same time conditions; unknown otherwise. `at_ms` and `link_lost_at_ms` are integers of at least 0 and `res` is an integer (anything else is an invalid vector); any non-zero `res` is a refusal. A write the client could not hand over is not a case.
- `sos`: `add` and `remove` are the two `set_channel` operations of section 13.6.
- `sos_precondition` case (section 13.6, step 1): `{"name", "crew_key", "node", "precondition"}`, `node` lists all 8 channel slots, as a complete dump (an incomplete dump is not a precondition case, section 13.4); within an entry an absent key has its protobuf default (an entry without `role` is DISABLED), and `position_precision` counts only when `has_module_settings` is true. `precondition` is `"ok"` or `"extraChannelsPresent"`; the crew match does not change the result. A checker computes step 1 of section 13.6.

## 11. Delivery policy (reference behaviour of MeshKit)

Not wire format, so no vectors, but a client that wants to interoperate with tracked delivery MUST follow the rules marked MUST; the numbers are the reference defaults and SHOULD be matched so crews behave alike. Everything here is verified by software only (**UNVERIFIED** on real radios, in particular `want_ack` on a broadcast).

**Text send.** A text goes out as one envelope on the crew channel, `to = 0xFFFFFFFF`, `hop_limit = 3`, `want_ack = true`, sealed with the sender's node number (section 4). States, in order: `queued` (accepted by the app, persisted) → `handedToNode` (the node's queue accepted it) → `heardOnMesh` (a Meshtastic `Routing` reply with `error_reason = NONE` for the packet id: on a broadcast only that a neighbour was heard relaying it) → `delivered` (a `Receipts` envelope from another member lists `(our node, msgId)`). A state never goes back; `failed` is terminal except that a later receipt turns it into `delivered`.

- A retry MUST re-send the identical envelope bytes (same nonce, so the same msgId): receivers dedupe on `(fromNode, msgId)`.
- A nonce MUST NOT be reused under a different `fromNode` (the AAD binds `fromNode`; GCM nonce reuse is unsafe). A text is sealed once, for the node number known at its first send, and that number is persisted before the envelope is first written to the node. If the node number later changes, the text fails instead of being re-sealed. While the node number is unknown, nothing is sealed.
- **Retry schedule**, measured from the start of the last attempt (when it is sealed, before any wait for a free node slot): `delay(n) = min(300 s, 20 s x 2^(n-1)) x J`, where `n` = attempts so far and `J` is uniform in [0.75, 1.25]. The 300 s cap applies **before** the jitter, so a capped delay lies in [225 s, 375 s]. At most 5 attempts; once the delay after the 5th has passed with no receipt, the text is `failed(noReceipt)`. With `J = 1` the attempts are at 0, 20, 60, 140 and 300 s and the failure at 600 s.
- **Node refusals.** A refusal (`QueueStatus.res != 0` for the packet, except `res` = 7, which is "too large" below) means it never left the node: the attempt is refunded (not counted) and the text is retried after `10 s x J`. The 10th refusal of the same text fails it (`failed(rejectedByNode)`); refusals are counted per text, over its whole life. A refusal that answers an older attempt of the text while a newer attempt is already in flight still refunds that older attempt and counts toward the 10, but does not reschedule anything: the newer attempt's timer stands. (A late refusal can arrive more than 15 s after its attempt.)
- **Too large.** A text fails at once as `failed(tooLarge)`, with no further attempt, when the client refuses its packet under section 6.3, or when the node reports `TOO_LARGE` for one of its attempts: a `QueueStatus` with `res` = 7, or a `Routing` reply with `error_reason = TOO_LARGE` from the client's own node (`MeshPacket.from` = its node number), whichever comes first. A `TOO_LARGE` routing reply from any other node changes nothing. Both are unreachable with valid bodies (section 6.2); the rule guards against a node with a smaller ceiling and against future edits, so a too-large text never retries for 10 minutes. A refusal under section 6.3 counts no attempt. A later receipt still turns `failed(tooLarge)` into `delivered`, as for every `failed`.
- **Not this crew's node.** A send refused by the client under the send gate of section 13.5 (`notConfiguredForCrew`) never left the phone: no attempt is counted, the text keeps its current state (`queued` if it was never handed to the node) and is tried again later, while the gate allows it (MeshKit tries again every 5 s; the retry schedule is unchanged), and it expires after 12 h like any unfinished text (below).
- **Node restarting.** A send refused with `nodeRestarting` (section 13.5) never left the phone: no attempt is counted, the text keeps its current state and is tried again (MeshKit tries again every 5 s, as for the send gate), the retry schedule is unchanged, and it expires after 12 h like any unfinished text. A client shows "node restarting" meanwhile. A `Receipts` batch refused this way keeps its entries.
- **Not the crew channel.** A text refused under the crew-channel rule of section 13.5 (`notCrewChannel`) fails at once as `failed(notCrewChannel)`, with no attempt counted; a `Receipts` batch refused this way is dropped with its entries, as under section 6.3. Both are unreachable for MeshKit's own engine, which writes envelopes on channel 0.
- A `Routing` reply with any other `error_reason` (such as `MAX_RETRANSMIT` or `NO_CHANNEL`), or a `TOO_LARGE` from any other node, changes nothing: the retry schedule continues.
- There is no resend of a failed text: sending it again is a new text (fresh nonce, new msgId), which receivers show again.
- While the node link is down nothing is attempted and no attempt is counted; a send that was due while the link was down goes out as soon as it is back.
- **Expiry.** Every text that is not `delivered` and not `failed` fails (`failed(expired)`) when the sender's wall clock is at least 12 h (43 200 000 ms) after the time the text was queued, inclusive, whatever its state (`queued`, `handedToNode`, `heardOnMesh`) and whatever kept it from finishing (the send gate refusing, the link down, no free node slot, an unknown node number, a pending discard), so that a text that is blocked without counting attempts cannot live forever. The check also runs when the client starts, before any write. Expiry wins over a retry that falls due at the same instant; after it nothing more of the text is written, and late `QueueStatus` and `Routing` results change nothing. 12 h is safely inside the 24 h replay window of section 9 (a text is sealed no earlier than it was queued). A later receipt still turns `failed(expired)` into `delivered`, as for every `failed`.
- **Queue limit.** At most 200 unfinished (not `delivered`, not `failed`) texts. Queuing a 201st is rejected with an error to the caller; nothing already queued is dropped.
- The outbound queue is persisted before the first send and after every transition. If it cannot be saved when a text is queued, queuing fails and the text is never sent. If the stored state cannot be read (as opposed to being corrupt), nothing is written until a read succeeds.

**Receipts.** For every text accepted by the replay window the receiver records `(sender node, msgId)` and sends batched `Receipts` envelopes: a batch is flushed 3 s after the last arrival, but no later than 10 s after its first pending entry (an arrival is an accepted text, or a duplicate that queues a re-receipt or matches an entry already pending; a duplicate absorbed by the 60 s limit below is not an arrival); at most 10 entries per envelope, counting `receipts` and `reads` entries together (several envelopes if more); `want_ack = false`; pending receipts older than 30 min are dropped. A `Receipts` envelope is sealed when it is written to the node, and its entries stay pending until that write succeeds: a batch that could not be written (link down, no free slot, or refused as `notConfiguredForCrew` or `nodeRestarting` under section 13.5) keeps its entries (each as a receipt or a read), not its bytes, and is sealed afresh later. Once written, a `Receipts` envelope is not tracked or retried, even if the node then refuses it: the sender's retry and the re-receipt below repair a lost one. A `Receipts` envelope the client refuses under section 6.3 (unreachable: at most 209 bytes) is dropped with its entries instead of being retried.

- **No receipt** for an envelope that fails Open, for any reason, including an authentic envelope whose body is `malformedBody` or `invalidBody`, nor for `stale` or `future` verdicts, nor for `Receipts` or roster envelopes. A sender of a text that keeps failing validation sees `failed(noReceipt)`.
- **Re-receipts.** On a `duplicate` of a text it already accepted, the receiver MUST send a receipt again (without showing the text twice): the sender's retry means the earlier receipt was probably lost. To bound airtime, it MUST send **at most one re-receipt per `(sender node, msgId)` per 60 s**, measured from when the previous re-receipt was queued; the receipt for the first accepted copy does not count against this limit. Duplicates arriving inside that window are absorbed without a receipt. A duplicate that matches an entry already pending is not added twice, and it neither counts as a re-receipt nor starts the 60 s clock; the clock starts only when a duplicate adds a new pending entry.
- A receipt or read entry counts only when its `from_node` is the node number of the phone reading it (the number its texts are sealed with). One receipt or read from any other member marks the text `delivered`; implementations MAY track the set of recipients.
- An envelope of any type whose `MeshPacket.from` is the receiver's own node number (an echo, or another phone on the same node) is ignored after Open and does not touch the replay window.

**Read receipts** (reference behaviour; the MUST rules are what interoperates).

- A client MAY send a read entry for an accepted text once its user has seen it. It MUST send at most one read entry per `(sender node, msgId)`, apart from the re-receipt rule below and from a crash between a successful write and the save that records it (receivers apply entries as a set, so a repeat changes nothing). This is remembered across restarts for as long as the client keeps the text (MeshKit: the last 500 pairs). A client MAY let its user turn read entries off: while they are off it sends none (re-receipts are then receipts, below), and turning them on again sends no reads for texts read meanwhile.
- **Upgrade.** If the delivery receipt for that pair is still pending, the read joins it in the same batch: the pair is sent in BOTH `receipts` and `reads` of the same envelope (two of the 10 entries), so a read adds no packet and a client that does not know `reads` still gets the receipt. MeshKit keeps the two entries of a pair in one envelope. An entry that belongs to an envelope already sealed for writing is not changed: the read is queued as a new entry, in `reads` only.
- **Otherwise** the read entry is queued like a receipt: the same 3 s / 10 s batching, 10 entries per envelope counting both kinds, dropped after 30 min. Queuing a read entry is an arrival (it restarts the 3 s timer); adding a read to a pending receipt is not. A queued read entry ages from the time it was queued; a read added to a pending receipt keeps that receipt's age. A read entry dropped by age still counts as the pair's read for the rules here (it is not queued again, and a later re-receipt of the pair is sent as a read).
- **Old texts.** A client SHOULD NOT send a read entry for a text it received more than 30 min ago; it marks such a text read locally only. This bounds the burst when an old conversation is opened.
- **Re-receipt.** A re-receipt (above) for a text that the user has read is sent in both `receipts` and `reads`, as for the Upgrade, unless this client does not send read entries, in which case it is a receipt only. The 60 s limit is unchanged and is counted per pair, whatever the kind.
- **Sender side.** A read entry counts like a receipt (it counts only when its `from_node` is the receiving phone's own node) and also marks the member whose envelope carried it as having read the text; it implies delivered. Senders MAY record per-member delivered and read times, in their own clock, when the entry arrives. A text shows as read by everyone only when every other crew member the client knows (identified by node number) has read it. Reads are never tracked or retried beyond the receipt rules.

**Flow control with the node** (not wire, but part of the contract with the node). The phone writes at most as many packets as the node last reported free in `QueueStatus`; until the first `QueueStatus` of a session the count is unknown and writes are not limited. A write whose `QueueStatus` has not come back within **5 s** stops counting against the free slots, so a node that never answers blocks sending for at most 5 s per write. A send that finds no free slot waits at most **30 s**; if none frees up, that send fails without counting an attempt and is tried again after 5 s.

## 12. Threat model

The crew key is the trust boundary. Anyone who has seen the crew QR (section 8) holds the crew key and is an **insider** (a crew member). Everyone else is an **outsider**, including someone who has captured or bought a configured node.

**In scope: outsiders without the crew key.** Version 1 is designed to hold against:

- **Sniffing.** Envelope bodies are AES-256-GCM encrypted under `envelopeKey`, which an outsider cannot derive. Without the channel PSK an outsider sees only the Meshtastic packet header (sender node number, packet id, hop counts, channel hash).
- **Replay.** A recorded envelope replayed within 24 h is a `duplicate` (section 9) as long as its entry is still in the window; older, it is `stale`. A replay that changes `MeshPacket.from` fails authentication (the AAD binds `fromNode`). Limit: the window holds `CAPACITY` (4096) entries and every accepted envelope of every type takes one, so a receiver that accepts more than 4096 envelopes within 24 h evicts entries younger than 24 h, and an outsider holding the channel PSK can then replay one of those envelopes and have it accepted (shown and receipted) again. Version 1 accepts this; crew traffic is expected to stay far below 4096 envelopes a day.
- **Forgery and tampering.** Any change to the nonce, ciphertext, tag, `version`, `type`, `key_id` or the carrying node number fails GCM authentication.
- **A captured node.** A node holds only `channelPSK` and the channel name, never the crew key, and HKDF is one-way, so the PSK does not reveal the crew key or `envelopeKey`. With a captured node an outsider can decrypt the Meshtastic layer, so they can see `FestyEnvelope` headers (`version`, `type`, `key_id`, nonce, sizes) and drop, delay or replay `PRIVATE_APP` packets (replays are caught as above). They cannot read or forge envelopes.

**Residual risk inside scope: native positions.** `POSITION_APP` packets are protected by the channel PSK only. Anyone holding the PSK (a captured node, or someone who read it off a node) can read every member's position and forge positions. This is accepted for version 1, because positions must be broadcast by the node without the phone.

**Residual risk inside scope: read receipts.** A read entry tells the crew when a member viewed a text. The entries are encrypted like every body, so only crew members learn which texts were read. Anyone holding the channel PSK sees when a node sends a `Receipts` envelope (the `type` is in the clear), and one that does not follow a text by 3 to 10 s is most likely a batch of reads, which reveals when a member opened the conversation. A client that does not want to reveal reads simply does not send read entries (they are a MAY, section 11). An insider can forge read entries under any node number (no per-member authentication, below).

**Out of scope, documented and accepted.** Version 1 has no per-member authentication: an insider can seal envelopes under any node number. In particular, an insider can:

- flood or evict the replay window: 4096 fresh envelopes push older entries out, after which a recorded older envelope is accepted again;
- suppress messages by msgId prefix: knowing the key, an insider can pre-empt or replay a `(fromNode, msgId)` pair before the real sender;
- forge delivered or read status for any member: receipts and reads are sealed under any node number the insider chooses;
- exploit forward clock jumps: a receiver whose clock jumps more than 24 h ahead empties its window, and if the clock is later corrected, recorded envelopes from before the jump are accepted again (an outsider can replay them too, but only with such a clock fault).

The send gate (section 13.5) trusts the client's view of channel 0: another client that rewrites channel 0 during a connection (a second phone, a button factory reset) is not seen until the next dump. It also ignores `uplink_enabled` on channel 0, which the plan writes as false; a node with uplink on and MQTT encryption off could publish decoded envelope headers to a broker. Both are accepted for version 1.

Also out of scope: radio jamming and denial of service, traffic analysis of the Meshtastic headers, a compromised phone (it holds the crew key), and anyone who photographs the QR (they become an insider).

## 13. Node configuration

> **Pending Phase 0 decision.** This section describes the layout Phase 0 chose on 2026-10-07 (`crew-only`, `docs/hardware.md`). Phase 0 has not signed it off, and none of the steps below has been run by MeshKit against a real node (MeshKit's plan does match the configuration Phase 0's `configure-node.sh` wrote on a real node, checked against the committed capture). Until Phase 0 records its sign-off here, this section is **provisional**: implementations follow it and its vectors, but it may still change without a version bump. Firmware facts are read from the Meshtastic firmware source at tag `v2.7.26.54e0d8d` (file names given) and are **UNVERIFIED** on air unless `docs/hardware.md` says otherwise.

A client configures the node it is connected to (USB serial or BLE) so that a crew's nodes interoperate whichever client configured them. The node only ever receives `channelPSK` and the channel name (section 2), never the crew key.

### 13.1 Layout `crew-only`

The node holds exactly one enabled channel, the **crew channel**, as the PRIMARY channel at index 0. Every channel at index 1 to 7 is DISABLED. Consequences (informative):

- Everything the node sends by itself (positions, NodeInfo, device telemetry, replies) is encrypted with `channelPSK`. Positions go out on the lowest-index channel with a non-zero `position_precision` (`PositionModule::sendOurPosition()`), here the crew channel.
- The node still relays strangers' LongFast packets it cannot decrypt (`rebroadcast_mode` ALL), because `lora.channel_num` pins the public US LongFast frequency slot. With `channel_num` 0 the slot would come from a hash of the primary channel's name (`RadioInterface.cpp`).
- With no public default channel, the firmware's default-channel minimums (position interval at least 3600 s, telemetry at least 30 min; `NodeDB.cpp`, at boot) do not apply.
- A direct packet written with `channel` 0 is sent on the channel the destination was last heard on (`Router.cpp`, `sendLocal`: 0 means "no channel requested"). With channel 0 the only enabled channel, that can only be channel 0 (section 13.5).

### 13.2 Inputs

- The crew key (section 2), giving `channelPSK` and the channel name `fm<keyId>`.
- A **BLE PIN, required**: an integer from **100000 to 999999** that is **not 123456**, else `badPin`. (The firmware turns `fixed_pin` into the pairing code with a decimal conversion, `std::to_string` in `NRF52Bluetooth.cpp`, so a leading zero would be lost and the code would have 5 digits; 123456 is the firmware default, `defaultBLEPin` in `NodeDB.cpp`, which anyone can guess.) A missing PIN is `missingPin`, unless the user has explicitly turned on the **development option `keep node PIN`** (vector option `development_keep_node_pin`): the plan then sets `bluetooth.mode` FIXED_PIN without `fixed_pin`, so the node keeps whatever `fixed_pin` it has stored: on a factory node the public 123456, and possibly a value outside the range above, which the plan does not check. A client MUST NOT turn that option on by itself, MUST warn whenever it is used, and MUST NOT persist it: it applies to one run. How the PIN is chosen (per node, random) and shown to the user is not specified here (section 14).
- The PIN is a pairing secret: a client MUST NOT log, print, echo or persist it, including in error messages and reports (it is compared without being shown, like the PSK). The same holds for the node's stored `bluetooth.fixed_pin` read from the dump.
- Optional owner long name and short name, set together or not at all (only one given is `badOwnerName`). Long name: 1 to 39 UTF-8 bytes; short name: 1 to 4 UTF-8 bytes (`User.long_name` and `short_name` hold 40 and 5 bytes including the terminator). Neither may consist only of ASCII whitespace (space, tab, LF, VT, FF, CR; the firmware rejects that, `AdminModule.cpp`) or contain a control character (U+0000 to U+001F, U+007F). Any violation is `badOwnerName`. Names are neither normalised nor trimmed: the limits apply to the UTF-8 bytes of the name as given. Only the ASCII whitespace above counts, so a name of only U+00A0, U+3000 or U+0085 is valid. A name that is not a sequence of Unicode scalar values (a lone surrogate) is `badOwnerName` and MUST NOT be repaired by a replacing encoder.
- The PIN is range-checked on its full integer value, before any narrowing to the `uint32` field (2^32 + 104711 is `badPin`). A PIN entered as text MUST be exactly six ASCII digits `0` to `9` (no sign, whitespace, separators or digits of other scripts; a client reading it from a file may drop one trailing line ending first), else `badPin`; it is then parsed and range-checked, so `012345` is 12345 and `badPin`.

A plan is built only from valid inputs; the first failing check is the error, in this order: a missing PIN (`missingPin`), a bad PIN (`badPin`), then the owner names (`badOwnerName`). With `development_keep_node_pin` on and a PIN given, the PIN is used and checked as usual (the option only allows a missing one).

### 13.3 The plan

The plan is an ordered list of operations. Every write is a Meshtastic `AdminMessage` (`admin.proto`). Operation names and the JSON form used by the vectors:

| # | Operation | Contents |
| --- | --- | --- |
| 1 | `set_channel` index 0 | role `PRIMARY`; `settings.name` = `fm<keyId>`; `settings.psk` = `channelPSK` (32 bytes); `settings.module_settings.position_precision` = 32 (the `module_settings` message present); `settings.uplink_enabled` = false; `settings.downlink_enabled` = false |
| 2 | `remove_channels_above` 0 | every channel at index 1 to 7 whose role is not DISABLED is written as `{index: i, role: DISABLED}` with empty settings, **highest index first** |
| 3 | `begin_edit_settings` | `AdminMessage.begin_edit_settings = true` |
| 4 | `set_config` `device` | `role` = `CLIENT`, `rebroadcast_mode` = `ALL` |
| 5 | `set_config` `lora` | `region` = `US`, `use_preset` = true, `modem_preset` = `LONG_FAST`, `hop_limit` = 3, `channel_num` = 20 |
| 6 | `set_config` `position` | `gps_mode` = `ENABLED`, `gps_update_interval` = 120, `position_broadcast_secs` = 120, `position_broadcast_smart_enabled` = true, `broadcast_smart_minimum_distance` = 25 |
| 7 | `set_config` `bluetooth` | `enabled` = true, `mode` = `FIXED_PIN`, `fixed_pin` = the PIN (omitted only under `development_keep_node_pin` with no PIN) |
| 8 | `set_module_config` `telemetry` | `environment_measurement_enabled` = false, `environment_screen_enabled` = false, `device_telemetry_enabled` = true, `device_update_interval` = 1800 |
| 9 | `set_owner` | `long_name`, `short_name`, only if given |
| 10 | `commit_edit_settings` | `AdminMessage.commit_edit_settings = true` |

Field names are the protobuf field names of `config.proto`, `module_config.proto`, `channel.proto` and `mesh.proto` (`User`); enum values are the protobuf enum value names. Slot 20 is the US LongFast slot (906.875 MHz): `djb2("LongFast") mod 104 + 1`, as in `RadioInterface.cpp`. Fields the plan does not name are never changed: `lora.tx_power`, `device.node_info_broadcast_secs` and `position.broadcast_smart_minimum_interval_secs` keep the node's values, and the plan never writes `security` (writing it would mean sending the node's private key back).

Device telemetry (operation 8): the node broadcasts its battery and device metrics every 1800 s (30 min). A factory reset leaves `device_telemetry_enabled` false and `device_update_interval` 2147483647 ("never", seen on a real T1000-E, `docs/hardware.md`), so both are written. The firmware sends it with no channel set (`DeviceTelemetryModule`), that is on channel 0, which in this layout is the crew channel: it is readable by the crew only. (The node also reports device metrics to its connected client every minute regardless; that never goes on air.) On-air timing is **UNVERIFIED**.

**Order is normative.** Channels (operations 1 and 2) MUST be written before the configuration transaction. At boot the firmware raises `position_broadcast_secs` to at least 3600 and `broadcast_smart_minimum_interval_secs` to at least 300, and saves them, when the first channel with a non-zero `position_precision` is the public default channel (`NodeDB.cpp`; seen on a real node in Phase 0). The factory channel is such a channel, so a transaction committed while it is still in place turns 120 s into 3600 s at the reboot.

**Writes replace whole messages.** `set_config` replaces the whole section (`config.device = c.device` in `AdminModule::handleSetConfig`) and `set_channel` replaces the whole channel slot (`Channels::setChannel`). Every write is therefore the node's **current** message (from the latest config dump, section 13.4) with only the planned fields overwritten. Two writes are exact instead, with nothing merged: a channel being removed is written as `{index: i, role: DISABLED}` with empty settings, and the SOS channel (13.6 step 2) is written with only the listed values.

**Deleting channels.** Removal sets the slot to DISABLED in place; the firmware does not move other channels. (The Meshtastic Python client's `deleteChannel` instead shifts every later channel down one index, which is why deletion goes highest index first; going highest first makes both behaviours give the same result.)

### 13.4 Reading the node, the diff and readback

The node's state is the configuration it sends in its config dump after `want_config_id` (`FromRadio.channel`, `.config`, `.moduleConfig`, and the own `NodeInfo.user` for the owner names). A client MAY re-send `want_config_id` on a live link to get a fresh dump without a reboot (`PhoneAPI::handleStartConfig` restarts the dump). The dump includes `config.security.private_key`; a client MUST NOT log or persist it (section 12).

**Checks.** Each planned value is compared with the current one. Setting ids (used in the vectors and in reports):

- `channel[0].role`, `channel[0].name`, `channel[0].psk` (compared as bytes, never shown), `channel[0].position_precision` (a channel without `module_settings` counts as precision 0 and also differs, because the firmware's boot check ignores a channel without it), `channel[0].uplink_enabled`, `channel[0].downlink_enabled`;
- `channel[i].role` for each index 1 to 7 whose role is not DISABLED (it differs);
- `<section>.<field>` for each field of operations 4 to 8 (for example `lora.channel_num`, `telemetry.device_update_interval`); `bluetooth.fixed_pin` whenever a PIN is given (always, outside `development_keep_node_pin`);
- `owner.long_name`, `owner.short_name` only when given (compared as UTF-8 bytes).

A channel slot missing from the dump counts as DISABLED with empty settings. A missing config section counts as all defaults. These defaults define the computation (and the vectors); a client MUST NOT write, or report a node as configured, on the strength of a real dump that lacks any of the 8 channel slots or the node's own `NodeInfo.user`. The firmware always sends all 8 slots, so a gap means lost frames and the slot may be enabled; without the own user, `set_owner` would have to guess `is_licensed` (see "Writes replace whole messages"). The client re-reads the dump once and, if it is still incomplete, fails without writing.

**Writes (idempotent).** Only what differs is written, in plan order: operation 1 if any `channel[0]` check differs; operation 2's removal for each extra enabled channel, highest index first; and, if any check of operations 4 to 9 differs, `begin_edit_settings`, then one write per differing section (operations 4 to 9 in order, each the current message with all of that section's planned fields applied), then `commit_edit_settings`. Sections that match are not written. If nothing differs, nothing is written. In **check-only** mode a client computes and reports the checks and writes nothing, not even the removal of section 13.5. Check-only builds the same plan, so it needs the same inputs (a PIN, or the development option).

**A write that fails inside the transaction.** Inside the transaction the node keeps every section in RAM and saves nothing until `commit_edit_settings` (`AdminModule::saveChanges`). If any write from `begin_edit_settings` up to and including `commit_edit_settings` fails (a non-zero `res`, no `QueueStatus` in time, or a write the client could not hand to the node), the client MUST NOT write anything more of the plan, in particular not `commit_edit_settings`: a partial plan is never committed. Instead it **discards the transaction by rebooting the node**: one `AdminMessage` with `reboot_seconds` = 2 (field 97; same packet profile as the other admin messages, below). The firmware then resets after 2 s without saving (`AdminModule::reboot` sets `rebootAtMsec`; `Power::reboot` resets the chip and nothing saves on the way), so the node comes back with its saved configuration and no open transaction. The reboot is **delivered** only when the node has answered that write with a `QueueStatus` of `res` 0 whose `mesh_packet_id` is the id of that write (the node answers within a fraction of a second, long before the 2 s are up). Every reboot write, repeats included, is a new `MeshPacket` with a fresh random non-zero id. A **connection** runs from a completed handshake to the next link loss; a `want_config_id` re-sent on a live link does not start a new one. After a delivered reboot the client waits for the node to restart: the link goes down (not because the client closed, cancelled or stopped it) at least 1 000 ms after that `QueueStatus`, and the first handshake completed after that loss is the **new handshake**. The reboot is **confirmed** only by that sequence. A link loss, or a handshake, with no delivered reboot on the connection before it confirms nothing: the frame may have been written into a link that was already dead, and the node then has not restarted and still holds the open transaction (seen on a real node, live session F1, `docs/live-session.md`). If the reboot could not be written, was refused (a non-zero `res`), got no `QueueStatus` within 10 s, or the link went down before its answer, the discard is still pending. A pending discard belongs to the node whose transaction failed (its `my_node_num`): it is written, and confirmed, only on connections to that node, and as the first thing written after a completed handshake (the completeness rule of this section does not apply to it). While the link stays up, the client writes it again when it was refused, unanswered for 10 s, or delivered but followed by no link loss within 10 s of its answer, no more than once every 10 s. Repeats continue until the reboot is confirmed or 90 s have passed since the failure was detected (the refusal, the missing `QueueStatus` or the link loss); then the discard is abandoned and no further reboot is written. The client then reports the configuration as failed, naming the step that failed and the reboot's state: confirmed; delivered but no restart seen; or never delivered. In the last two it says that the node may still hold the open transaction until it restarts (a power cycle). **Cancelling.** If the caller cancels the configuration while a discard is pending, the client stops writing the reboot at once, abandons the discard exactly as the 90 s limit does (no reboot is written for that failure on this or any later connection; the section 13.5 check runs on the next completed handshake, not on the current connection), and reports the state reached when the cancel was handled (answers that arrive later are not reported), saying that the run was cancelled; the node may still hold the open transaction until it restarts. A cancel after `begin_edit_settings` was handed over and before `commit_edit_settings` was handed over counts as a failure of the next write: nothing more of the plan is written and the client writes the discard reboot once, even though it was cancelled, so that the node does not keep running on a half-written configuration, but never repeats it. That one reboot is written like any write: if the link is down at that moment nothing is written (the discard is abandoned and the report says the reboot was not sent), and it waits for a free node slot (section 11, at most 30 s, and never past the 90 s limit). A cancel before `begin_edit_settings` stops after the write in flight (channel writes already accepted are saved and stay); a commit that was refused (non-zero `res`) is a failure in its own right, so a cancel does not stop its one discard reboot; a cancel after the commit was handed over and not refused writes nothing more for the commit: no discard reboot is written because of the cancel (one already delivered stays as reported, one that was never written is `neverDelivered`, "not sent: run cancelled"), a commit whose answer has not come is reported as `unconfirmed` with the state reached, saying the run was cancelled, and the node is marked unconfirmed; after a delivered commit the client stops waiting, does no readback, and marks the node unconfirmed until it has seen the node restart. A reboot sent twice is harmless (the node restarts once more). A pending discard reboot (including one whose delivery was not acknowledged) is the first thing written after a new handshake, before the check of section 13.5 or any other write (a write into the still-open transaction would not be saved); the section 13.5 check waits while a discard is pending for this node, and runs on the new handshake after the reboot is confirmed, or on the first handshake after the discard was abandoned. Channel writes (operations 1 and 2) come before the transaction and are saved at once; the reboot does not undo them. A failed channel write ends the run with no reboot.

**Node restarting.** The node is **restarting** (for the client's purposes) in these periods, and a client MUST NOT write any `ToRadio.packet` to it in them other than the discard reboot itself (a packet sent by any other means is refused with `nodeRestarting`, section 13.5; `want_config_id`, `heartbeat` and `disconnect` are not packets and are not affected):

- from the moment `commit_edit_settings` is handed over until the commit is known to have failed (the discard reboot below then takes over), or the node is seen to restart (a link loss not caused by the client, then the next completed handshake), or the commit is treated as unknown (below);
- from the moment a failure of the transaction is detected until the discard ends. A confirmed discard ends it at the new handshake. An abandoned or cancelled discard ends it at the later of that moment and the earlier of the next link loss and 10 s after the later of the last reboot's hand-over and the answer to the last delivered reboot, because a reboot delivered just before the 90 s limit still resets the node about 2 s later.

A configuration, removal or SOS run waits for the restarting period to end (runs are one at a time anyway: a run that is requested while another is in progress starts when it has ended, and so after any restarting period inside it) and then runs; if the period ended with a link loss, the run first waits for the next completed handshake with that node, at most 90 s (past that it fails as `notReady` does); an SOS therefore has no timer of its own beyond that, and a client shows "node restarting" while it waits. Check-only never waits: it writes nothing, so while a transaction is open (from the hand-over of `begin_edit_settings` until the run ends, a restarting period included) it reports `transactionPending` at once without comparing anything, because the dump of a node that holds an open transaction shows unsaved values. A node reported with `transactionPending` or `transactionUnconfirmed` (below) is never reported as configured.

**An unconfirmed node.** When a discard ends without confirmation (abandoned or cancelled), or a commit ends unconfirmed (below), the node may still hold the open transaction, and its dump may show values that were never saved. The client marks that node (its `my_node_num`) **unconfirmed** for the life of its process. While it is marked, check-only reports `transactionUnconfirmed` without comparing anything, and a configuration run on it starts by writing the discard reboot, as a new run (not a repeat of the abandoned one), and waits for its confirmation with all the rules of this section before it reads the dump it compares; if that reboot is not confirmed the run fails without writing. A confirmed restart clears the mark: a confirmed discard, or a delivered commit followed by the restart (below). SOS and the section 13.5 removal are not blocked by the mark. What a client remembers beyond the life of its process is not specified in version 1 (section 14).

**The commit.** The commit drops the link on purpose (BLE at once, serial at the reboot, below), so its `QueueStatus` may never arrive; and a commit written into a link that was already dead looks the same from the client: the node never received it, still holds the open transaction, its dump shows the unsaved values, and everything reverts at the next power cycle. A link loss followed by a new handshake does not show otherwise (the same sequence follows a write into a dead link; the discard reboot above has the same rule). Times are milliseconds from the moment the commit was handed over. There are three outcomes, decided by the commit's `QueueStatus` (the one whose `mesh_packet_id` is the commit's id):

- *Delivered*: a `QueueStatus` with `res` 0 that arrived at most 10 000 ms (inclusive) after the hand-over, and not after the link loss was processed; frames the client had already received when it processed the loss count.
- *Failed*: a `QueueStatus` with a non-zero `res` that arrived in the same time, or the client could not hand the commit to the node. The client sends the discard reboot as above.
- *Unknown*: anything else: no such answer in 10 000 ms, or the link was lost first. Unknown is fixed at that moment (the loss, or 10 000 ms): a `QueueStatus` for the commit that arrives later is ignored.

A **delivered** commit has reached the node: it saves everything at once and restarts 7 s later. The client waits for the link to go down (not because the client closed, cancelled or stopped it), at most 20 s, and then for the next completed handshake, at most 90 s (no handshake in time is `timedOut`). The fresh dump is the node's saved configuration and the readback decides. If the link stays up for those 20 s the node was not seen to restart: the commit is then treated as unknown from that moment.

An **unknown** commit: the client MUST NOT report success from a readback unless the node was shown to restart afterwards. It treats the commit, from the moment it became unknown, as a failed write of the transaction and runs the discard reboot of this section with all its rules (first write after each handshake with that node, repeats, the 90 s limit counted from that moment, confirmation, cancelling), even if the commit did reach the node and the node is restarting by itself (a reboot sent twice is harmless). If the reboot is confirmed, the dump of the new handshake is the node's saved configuration whether the commit arrived or not: the client reads it back and reports what differs (a lost commit shows as differing setting ids, and the client does not retry by itself). If the reboot is not confirmed (delivered but no restart seen; never delivered, including not sent) the client reports the commit as **unconfirmed** with the reboot's state, never as a success, says that the node may hold unsaved values until it is power cycled, and marks the node unconfirmed (above).

The report states how the commit is known: `answered` (delivered), `verifiedByRestart` (unknown, then a confirmed reboot) or `unconfirmed`. The reboot's states are `confirmed`, `deliveredNoRestartSeen` and `neverDelivered` (a reboot that was not sent counts as never delivered, and the reason says so). A time-based rule (a loss "at least 7 s after the commit") is not evidence, because the client may notice a dead link long after the write and BLE is shut down at the commit itself.

**Readback.** After writing, the client reads a fresh dump (after the reboot that follows the commit, or by re-sending `want_config_id` if only channels were written) and computes the checks again. The configuration succeeded only if none differs; otherwise the client reports the differing setting ids and does not retry by itself. (A firmware coercion such as `position_broadcast_secs` turning into 3600 shows up here as a difference.)

**Sending admin messages.** Each `AdminMessage` is the payload of one `MeshPacket` with `to` = the node's own number (`MyNodeInfo.my_node_num`), `channel` 0, `Data.portnum` = `ADMIN_APP` (6), `want_response` false, `want_ack` false, and a fresh random non-zero packet id. A client writes one message at a time and waits for the node's `QueueStatus` for it (`MeshService::sendToMesh` sends one per client packet, including packets to the node itself) before writing the next; a non-zero `res`, or no `QueueStatus` within 10 s, fails the configuration. Configuration, removal and SOS runs are never interleaved: a client runs one at a time. No session passkey is needed: the node stamps `from = 0` on client packets (`MeshService::handleToRadio`), and `AdminModule::handleReceivedProtobuf` checks the passkey only when `from != 0`. A node with `security.is_managed` ignores local admin messages; the readback then fails.

**Reboots and links (informative, firmware source).** `set_channel` saves at once and never reboots. Inside a transaction nothing is saved until `commit_edit_settings`, which saves everything and reboots the node 7 s later (`DEFAULT_REBOOT_SECONDS`). Commit also shuts BLE down at once (`disableBluetooth()`), so a BLE client loses the link at the commit and a serial client at the reboot; the client then reconnects and handshakes as usual. Outside a transaction, every `set_config` except some lora, device, power, display and security changes, and every `set_module_config`, would reboot (and shut BLE down) on its own, which is why the plan uses one transaction.

### 13.5 On every connect, the send gate and direct packets

After every completed handshake that follows a connect or a node restart, a client MUST check the channels and, **only on a node configured for this crew**, remove every enabled channel at index 1 to 7 (operation 2 alone, highest index first, then a readback), whether or not it then runs the whole plan. This covers an SOS interrupted by a crash or a lost link, and an extra channel added by another client to a crew node.

**Crew match.** A node is configured for this crew when its channel 0 has `settings.name` equal to `fm<keyId>` of this crew, `settings.psk` equal to this crew's `channelPSK` (both compared as bytes) **and role `PRIMARY`**. The other channel 0 settings do not count. A slot 0 missing from the dump has an empty name and PSK and never matches; a slot 0 that carries this crew's name and PSK but is `DISABLED` or `SECONDARY` does not match either, so the removal above can never leave a node with no enabled channel (it never touches index 0). The dump must be complete first, as in section 13.4 (re-read once, then fail without writing). On any other node (a factory node, another crew's node, a node set up for something else) the client MUST write nothing on connect and report it as **not configured for this crew** (`notConfiguredForCrew`), so it never wipes channels it does not own. Running the configuration (section 13.3) is a deliberate user action and still overwrites such a node. Check-only (section 13.4) writes nothing in either case. The rules below apply as follows (the node-restarting rule always): the send gate only where the crew match does not hold, the crew-channel rule only where it holds, and the direct-packet rule whether it holds or not.

**Send gate.** A client that acts for a crew (it holds that crew's key) MUST NOT write either of the following while the crew match does not hold:

- any packet whose `Data.portnum` is `PRIVATE_APP` (256), which includes every `FestyEnvelope`, whatever its `to` and `channel`;
- any direct packet (`to` neither the broadcast address nor the client's own node) of any port, which includes position requests.

The gate applies to `ToRadio.packet` only: `want_config_id`, `heartbeat` and `disconnect` are never gated. Only `0xFFFFFFFF` is the broadcast address; any other `to` that is not the client's own node is a direct packet. The crew of a `PRIVATE_APP` packet is the crew whose key sealed it; for any other packet it is the crew the client currently acts for, and the match is evaluated for that crew only. It refuses the packet before writing, with `notConfiguredForCrew`: nothing is written, the refusal is not final for the caller (the match may hold later) and it counts no delivery attempt (section 11). The reason is that on a node that is not this crew's, channel 0 may be the public channel, where an envelope's header (`key_id`, nonce, sizes) and a position request would be readable by strangers. The match is evaluated at the moment of the write, from slot 0 alone, on the client's view of channel 0 for the current connection: the dump of the latest completed handshake with the client's own `set_channel` writes applied once the node has accepted them (`QueueStatus.res` 0). A slot 0 from an earlier connection or another node never counts. With no completed handshake yet, or a dump that lacks slot 0, it does not hold. A dump that carries slot 0 is enough whatever other slots it lacks (a missing slot 1 to 7 is handled by the direct-packet rule below); the completeness requirement of section 13.4 governs the plan's writes, the connect removal and reporting a node as configured, not this gate. Not gated: packets to the client's own node whose portnum is not `PRIVATE_APP` (the admin messages of sections 13.4 to 13.6: configuration, the connect removal, the discard reboot and the SOS channel writes) and the SOS text of section 13.6, which is a broadcast of `TEXT_MESSAGE_APP` on the SOS channel and carries no envelope. Broadcasts of any other port are not covered by this gate; a client acting for a crew sends none in version 1 (positions come from the node itself). A refused text keeps its current state and a refused `Receipts` batch keeps its entries (section 11). A tool that has no crew key (a development command that sends plain text) is not a client acting for a crew, is not gated, and SHOULD say so. When a packet is refused by both this gate and the rule below, the reason is `notConfiguredForCrew`.

**Crew channel.** A client that acts for a crew MUST also refuse a packet whose `Data.portnum` is `PRIVATE_APP` and whose `channel` is not 0 (`notCrewChannel`), on a node whose crew match holds. In layout `crew-only` the crew channel is always index 0; a higher index is where the SOS channel (public LongFast) lives, where an envelope's header would be readable by strangers. The refusal is final (a caller error: it is not retried and counts no delivery attempt); MeshKit's own engine never produces it. When several rules refuse the same packet the reason is, in this order, `notConfiguredForCrew` (the crew match does not hold), `notCrewChannel`, `extraChannelEnabled`, `nodeRestarting` (below). The size limits of section 6.3 are checked before all of these (a packet that is too large is permanently so, whatever the node).

**Node restarting.** While the node is restarting (section 13.4: from the commit's hand-over, or the detection of a failure of the transaction, until the periods defined there end), a client MUST NOT write any `ToRadio.packet` to it other than the discard reboot, and refuses it with `nodeRestarting`: nothing is written, the refusal is not final for the caller and counts no delivery attempt (section 11). It holds for every packet, including the packets the send gate does not cover (admin messages to the own node, the SOS text) and whether or not the client acts for a crew: the node is about to reset and a packet queued in it would be lost.

**Direct packets and extra channels.**

A client MUST NOT write a direct packet (`to` not the broadcast address and not its own node) while any channel at index 1 to 7 is enabled on its node (it refuses it with `extraChannelEnabled`; on a node whose crew match holds, the crew-channel rule above also applies to `PRIVATE_APP` packets and takes precedence; this refusal is not final, because the channel may be removed later): the firmware may re-route it to the channel the destination was last heard on, which can be the public one. A slot the latest dump did not carry counts as enabled. A `set_channel` that enables a slot counts from the moment it is written; one that disables a slot counts once the node has accepted it (`QueueStatus.res` 0) or a dump shows it. Position requests (`POSITION_APP` with `want_response`, `channel` 0) are direct packets. Informative: a node answers at most one position request every 3 minutes (`PositionModule::allocReply`), so silence is not proof of being out of range, and the node drops a client's `POSITION_APP`, `TELEMETRY_APP`, `WAYPOINT_APP` or `ALERT_APP` packet sent within 10 s of the previous one of the same port while still reporting `QueueStatus.res` 0 (`PhoneAPI::handleToRadioPacket`).

### 13.6 SOS

An SOS is the only thing a crew node sends where strangers can read it. Steps, in order:

1. Precondition: the dump must be complete first, as in section 13.4 (re-read once, then fail without writing), and no channel at index 1 to 7 is enabled (section 13.5), with one exception, on any node: the SOS channel itself may sit at index 1, that is a channel with role `SECONDARY`, `settings.name` exactly the bytes `4c6f6e6746617374` (`LongFast`), `settings.psk` exactly the single byte `01`, and position precision 0 (a channel without `module_settings` counts as precision 0, as in section 13.4); the other fields do not count. That is what an SOS interrupted by a crash or a lost link leaves, and the connect removal of section 13.5 does not run on a node whose crew match does not hold (on a crew node it removes it, but an SOS must not be refused while that removal has not run). Step 2 then writes the same values again and step 4 removes the channel. Any other enabled channel at index 1 to 7 refuses the SOS (`extraChannelsPresent`) before anything is written. The text check (1 to 200 bytes) comes before this step. Step 1 does not start while the node is restarting (section 13.4): it starts when that period has ended, with no timer of its own, and on the dump of the node as it is then (after the section 13.5 check, which runs first on a crew node; the latest dump with the client's accepted `set_channel` writes applied, and re-read first if a discard ended since it was read).
2. `set_channel` index 1: role `SECONDARY`; `settings.name` = `LongFast`; `settings.psk` = the single byte `01` (the public default key); `settings.module_settings.position_precision` = 0; `uplink_enabled` and `downlink_enabled` false. Wait for its `QueueStatus`.
3. Send the SOS as `TEXT_MESSAGE_APP` (portnum 1), `to` = broadcast, `channel` 1, `hop_limit` 3, `want_ack` false, payload the UTF-8 text (1 to 200 bytes; anything else is refused before step 2, never truncated). Send it only if step 2's `res` was 0. Wait for its `QueueStatus` with `res` 0. The firmware encrypts a packet before queuing it (`Router::send`), so the channel can go as soon as the packet is queued.
4. `set_channel` index 1 to DISABLED (operation 2). Once step 2 has been attempted, this step MUST be attempted whatever happened in steps 2 and 3.
5. Readback: no channel at index 1 to 7 is enabled.

**Cancelling.** If the caller cancels before step 1 has finished (waiting for the node to stop restarting included), nothing is written and no SOS is sent (a leftover SOS channel that step 1 would have accepted is left as it was). From the end of step 1 on the SOS can no longer be cancelled: steps 2 to 5 run to the end (step 4 as above), so a cancel never leaves a channel that this SOS added enabled.

No direct packet may be written between steps 2 and 5 (section 13.5). The SOS text format is not specified here. Over USB, adding and removing the channel took about 0.2 and 0.3 s with no reboot (Phase 0, VERIFIED); over BLE, and an SOS on air, are UNVERIFIED.

## 14. Not yet specified (later revisions)

- Roster behaviour as a whole: when and how often a client announces, `want_ack` for announces, whether `node_num` must equal the sealing `fromNode`, how `uid` is formed and compared, and conflict handling (one uid claiming several nodes, node reuse). Version 1 defines only the roster body's wire format; no client sends announces yet.
- What a client remembers across restarts of its own process about a node that may still hold an open transaction (a discard abandoned or cancelled unconfirmed, a commit unconfirmed, a discard still pending when the process died), and how it uses that.
- The BLE transport, whether the BLE PIN is randomised per node, and how the app shows it to the user (Phase 3).
- The SOS text format, and an app-level ping that the friend's phone answers instead of the node.
- App-layer DM encryption (Meshtastic PKI is used for DMs first).
