# Festy Mesh Protocol, version 1

Normative wire contract between MeshKit (Swift) and any other client (Python reference, future Kotlin/Android). Implement from this file and `spec/vectors/*.json`; you should never need to read the Swift code. The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

Status: Draft 1. Everything here is verified by software only (Swift tests, Python reference, shared vectors). Nothing has crossed real radio hardware yet (**UNVERIFIED**).

## 0. Conventions

- Byte strings in this document and in vectors are **lowercase hex** with no `0x` and no separators.
- "BE" is big-endian. Protobuf fixed-width fields (`fixed32`, `fixed64`) are little-endian on the wire, as protobuf defines. Anything not protobuf (AAD, keyId, msgId interpretation) is big-endian, always stated explicitly.
- Timestamps are `int64` milliseconds since the Unix epoch (UTC). Coordinates, where they appear, are WGS84 `lat`/`lng` doubles (this version carries none; positions are native Meshtastic).
- Node numbers are Meshtastic `uint32` node numbers (`MeshPacket.from`).
- Text is UTF-8. Lengths are always in **bytes**, never characters.
- Protobuf schema: `proto/festy_mesh.proto`. Meshtastic schema: `proto/meshtastic/` pinned to release tag `v2.8.1`.

## 1. Layering (informative)

| Layer | What it carries | Protection |
| --- | --- | --- |
| Meshtastic channel (the **crew channel**) | Everything below | Channel PSK = the crew key (AES-256-CTR, done by the node firmware) |
| Native `POSITION_APP` packets | Locations, broadcast by the node itself | Channel PSK only; not part of this spec |
| `PRIVATE_APP` (portnum 256) packets | One `FestyEnvelope` per packet: text, receipts, roster | Channel PSK, plus AES-256-GCM from this spec (end-to-end between phones) |

Packet profile for `FestyEnvelope` packets (what a client sets on the Meshtastic `MeshPacket`): `portnum = 256`, `channel =` the crew channel index, `to = 0xFFFFFFFF` (broadcast), `hop_limit = 3`. `Data.payload` is the serialized `FestyEnvelope`, at most **233 bytes** (`Constants.DATA_PAYLOAD_LEN`, firmware limit). `want_ack` handling, retries and receipt timing are policy, not wire format, and are described in section 11.

## 2. Crew key and derived values

The **crew key** is 32 bytes from a cryptographically secure RNG, created by the member who creates the crew and shared by QR (section 8). It is used directly as the Meshtastic crew channel PSK (32 bytes selects AES-256 in Meshtastic). It is never used directly as an AES-GCM key; two values are derived with HKDF.

HKDF is RFC 5869 HKDF-SHA256 with an **empty salt** (identical to a salt of 32 zero bytes) and `ikm = crew key`. `info` is the ASCII string shown:

| Value | `info` | Output length | Use |
| --- | --- | --- | --- |
| `envelopeKey` | `festy-mesh/v1/envelope-key` | 32 | AES-256-GCM key |
| `keyId` bytes | `festy-mesh/v1/key-id` | 4 | `keyId = uint32` read **BE** from these 4 bytes |

Crew channel name for the node (`ChannelSettings.name`, firmware limit 12 bytes including terminator, so at most 11 characters): `"fm"` followed by `keyId` as 8 lowercase hex digits, 10 ASCII characters in total. Example: keyId `a1b2c3d4` gives `fma1b2c3d4`.

A `keyId` of 0 is legal (probability 2^-32). Its protobuf field is then omitted (proto3 default) and decoders MUST treat an absent `key_id` as 0.

## 3. FestyEnvelope wire format

Schema (`proto/festy_mesh.proto`):

| Field | Number | Type | Encoding |
| --- | --- | --- | --- |
| `version` | 1 | `uint32` | varint; MUST be `1` |
| `type` | 2 | `PayloadType` (enum) | varint; `1` text, `2` receipts, `3` roster announce |
| `key_id` | 3 | `fixed32` | 4 bytes little-endian; omitted if 0 |
| `nonce` | 4 | `bytes` | exactly 12 bytes |
| `ciphertext` | 5 | `bytes` | AES-256-GCM output: encrypted body then the 16-byte tag |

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

### 3.2 Decoding (decoders MUST accept these)

Standard protobuf parsing: any field order, repeated singular fields (last wins), non-minimal varints, and unknown fields (skipped by wire type, never an error). Decoders MUST NOT require canonical form; only encoders produce it. Edge cases, pinned so independent decoders agree:

- Wire-type mismatch for a known field, truncation, or a length that runs past the end of the input is `malformed`.
- Wire types 3 and 4 (groups), 6 and 7 (reserved), and field number 0 are `malformed`, even for unknown fields.
- A varint longer than 10 bytes is `malformed`.
- `version` and `type` are compared as the **full 64-bit** varint value, not truncated to 32 bits: a `version` of `2^32 + 1` is `unsupportedVersion`, not version 1; a `type` of `2^32 + 1` is `unknownType`.
- An absent field has its proto3 default (0 or empty) and then fails the normal checks in section 7 (an empty input is `unsupportedVersion`; an absent `nonce` is `badNonceLength`; an absent `ciphertext` is `ciphertextTooShort`).
- The same tolerance and the same edge cases apply to the plaintext bodies of section 5 (a failure there is `malformedBody`).
- Open does not enforce the 233-byte limit on its input; that limit is a property of what is sent. Bytes that follow a version bump (section 3.3) are the way to make incompatible changes, not unknown fields.

### 3.3 Version

`version` MUST be 1 in this spec. A receiver seeing any other value stops with `unsupportedVersion` before touching the other fields.

## 4. Message id, nonce, AAD and AES-GCM

- **nonce**: 12 bytes from a CSPRNG, fresh for every envelope sealed under a key. (Tests inject fixed nonces; production code MUST NOT.)
- **msgId**: `uint64` read **BE** from `nonce[0..8]`. It is not a separate field. Because the nonce is random, msgIds are random 64-bit values, unique per sender with overwhelming probability. A msgId is identified together with its sender node number: `(fromNode, msgId)`.
- **AAD** (additional authenticated data), exactly 10 bytes, built from values, not from serialized bytes:

  | Offset | Size | Value |
  | --- | --- | --- |
  | 0 | 1 | `version` |
  | 1 | 1 | `type` |
  | 2 | 4 | `keyId`, BE |
  | 6 | 4 | `fromNode`, BE (the Meshtastic `MeshPacket.from` of the packet carrying the envelope) |

  Binding `fromNode` means a captured envelope re-sent under another node number fails authentication.
- **AES-256-GCM**: key `envelopeKey` (section 2), the 12-byte nonce, the AAD above, **128-bit tag**, tag appended to the ciphertext. Plaintext is the serialized body for `type` (section 5). Standard GCM, e.g. `CryptoKit.AES.GCM`, Android `AES/GCM/NoPadding` with `GCMParameterSpec(128, nonce)`, Python `cryptography` `AESGCM`.

## 5. Bodies (the plaintext)

Every body begins with `sent_at_ms` so one freshness check covers all types. A body MUST satisfy its limits both when sealing (sender) and after decrypting (receiver); violating them is `invalidBody`.

Canonical encodings (same rules as section 3.1: field order, minimal varints, defaults omitted; for the body messages, a zero value is omitted):

| `type` | Message | Fields (number, wire) | Limits |
| --- | --- | --- | --- |
| 1 text | `TextBody` | `sent_at_ms` (1, varint), `text` (2, string) | `0 <= sent_at_ms < 2^42`; `text` valid UTF-8, **1 to 180 bytes** |
| 2 receipts | `ReceiptsBody` | `sent_at_ms` (1, varint), `receipts` (2, repeated `Receipt`) | `0 <= sent_at_ms < 2^42`; **1 to 10** receipts |
| 3 roster announce | `RosterAnnounceBody` | `sent_at_ms` (1, varint), `uid` (2, string), `display_name` (3, string), `node_num` (4, fixed32) | `0 <= sent_at_ms < 2^42`; `uid` 1 to 64 bytes; `display_name` 1 to 32 bytes; both valid UTF-8; `node_num != 0` |

`Receipt` is `from_node` (1, fixed32) then `msg_id` (2, fixed64, little-endian on the wire like all protobuf fixed64; `msg_id` is the **numeric** msgId, i.e. the BE reading of `nonce[0..8]` of the acknowledged envelope). A zero field is omitted, so a receipt is at most 14 bytes of content, 16 with its own tag and length. Receipt entries are an unordered set to the receiver; senders SHOULD keep the order given by the caller. A receipt whose `from_node` or `msg_id` is 0 is valid (a fully zero receipt encodes as the empty entry `12 00`).

Wire tags for reference: `08` sent_at_ms; text `12`; receipts entries `12` (each followed by a length); roster `12` uid, `1a` display_name, `25` node_num; inside `Receipt` `0d` from_node, `11` msg_id.

The `2^42` bound on `sent_at_ms` (year 2109) caps its varint at 6 bytes, which the size budget (section 6) depends on. Strings MUST be valid UTF-8 (a decoder that finds invalid UTF-8 reports `malformedBody`, because protobuf parsers reject it before limits are checked) and MUST NOT be normalised or trimmed by the protocol layer; UI may validate more.

## 6. Size budget

`Data.payload` is at most 233 bytes. Worst cases with `key_id != 0` and a 6-byte `sent_at_ms` varint:

| Body | Plaintext | Ciphertext (+16) | Envelope |
| --- | --- | --- | --- |
| Text, 180 bytes | 7 + 1 + 2 + 180 = 190 | 206 | 24 + 2 + 206 = **232** |
| Receipts, 10 entries | 7 + 10 x 16 = 167 | 183 | 24 + 2 + 183 = 209 |
| Roster, uid 64 + name 32 | 7 + 2 + 64 + 2 + 32 + 5 = 112 | 128 | 24 + 2 + 128 = 154 |

The text cap of 180 bytes leaves exactly **1 byte** of headroom. Senders MUST reject, before sealing, any body that exceeds its limits (`invalidBody`); there is no chunking. Sealing MUST also fail with `payloadTooLarge` if the serialized envelope would exceed 233 bytes (unreachable with valid bodies; it guards future edits).

## 7. Seal and open

**Seal(crewKey, fromNode, type, body, nonce) -> envelope bytes**

1. Validate `body` against section 5, else `invalidBody`. (This check comes before the nonce-length check: an invalid body with a bad nonce reports `invalidBody`; a test nonce that is not 12 bytes reports `badNonceLength`.)
2. Derive `envelopeKey`, `keyId` (section 2).
3. Serialize body canonically; build AAD; AES-256-GCM encrypt with `nonce`.
4. Serialize the envelope canonically (section 3.1). If longer than 233 bytes, `payloadTooLarge`.

**Open(crewKey, fromNode, envelope bytes) -> (type, msgId, body)**. Checks run in this order and stop at the first failure:

| # | Check | Error |
| --- | --- | --- |
| 1 | Protobuf parse of the envelope fails | `malformed` |
| 2 | `version != 1` | `unsupportedVersion` |
| 3 | `type` not 1, 2 or 3 | `unknownType` |
| 4 | `nonce` length is not 12 | `badNonceLength` |
| 5 | `key_id` differs from this crew's `keyId` | `keyIdMismatch` |
| 6 | `ciphertext` shorter than 17 bytes | `ciphertextTooShort` |
| 7 | GCM authentication fails (wrong key, wrong `fromNode`, any tampered byte of nonce, ciphertext, version, type or key_id) | `authFailed` |
| 8 | Body protobuf parse fails, including invalid UTF-8 in a string field (proto3 strings must be valid UTF-8) | `malformedBody` |
| 9 | Body violates section 5 limits | `invalidBody` |

Open does **not** check freshness or duplicates; the caller then runs the replay window (section 9) with the returned `sent_at_ms` and `(fromNode, msgId)`, and only inserts into the window after Open succeeded. A message that fails to open MUST NOT touch the window.

Error identifiers are the exact strings above (they appear in vectors).

## 8. Crew QR payload

A single URI string, encoded in a QR code:

```
festymesh://join?v=1&id=<keyId, 8 lowercase hex>&k=<crew key, base64url>&n=<crew name, percent-encoded>
```

- `k`: RFC 4648 section 5 base64url **without padding**: exactly 43 characters for 32 bytes.
- `n`: the crew name, UTF-8, **1 to 32 bytes**, no control characters (U+0000 to U+001F, U+007F). Encoders percent-encode every byte that is not an unreserved character (`A-Z a-z 0-9 - . _ ~`) as `%` plus two **uppercase** hex digits. Space is `%20`; `+` is `%2B`.
- Encoders MUST emit the parameters in the order `v`, `id`, `k`, `n`, with nothing before `festymesh://join?` and nothing after `n`'s value.

Decoder rules (strict; no whitespace trimming, no fragment, no authority other than `join`). Checks run **in the order of the table**, and the first failure is the reported error:

| Step | Failure | Error |
| --- | --- | --- |
| Starts with exactly `festymesh://join?` | no | `badScheme` |
| Contains `#` | yes | `malformed` |
| Split everything after `?` on `&`; each item is `name=value` with a non-empty name (so an empty query, an empty item such as a trailing `&`, and an item without `=` are all violations); a parameter name appears twice, even an unknown one | violation | `malformed` |
| `v`, `id`, `k`, `n` all present (other parameters are ignored) | missing | `missingField` |
| `v == "1"` | no | `unsupportedVersion` |
| `k` is valid unpadded base64url (alphabet `A-Za-z0-9-_`) decoding to exactly 32 bytes (decoders accept a final character whose unused low bits are non-zero; encoders always emit zero bits) | no | `badKey` |
| `id` is exactly 8 hex digits (either case) and equals the derived `keyId` | no | `keyIdMismatch` (if not 8 hex digits: `malformed`) |
| `n` percent-decodes (`%XX`, either case; `+` is a literal `+`, never a space) to 1 to 32 valid UTF-8 bytes without control characters | no | `badName` (a bad `%` escape is `badName`) |

Only `n` is percent-decoded; `v`, `id` and `k` are compared as written. In `n`, a raw (unescaped) space, `/` or non-ASCII character is accepted as is. Control characters means exactly U+0000 to U+001F and U+007F (C1 controls are allowed).

The QR carries the key in the clear: showing it is an invitation. Rotating the crew key means a new QR; there is no in-band rekey in version 1.

## 9. Replay and duplicate window

Radio links deliver duplicates (relays, retries) and an attacker can replay recorded packets. Receivers keep a bounded cache of seen `(fromNode, msgId)` pairs. Constants: `MAX_AGE_MS = 86_400_000` (24 h), `MAX_FUTURE_MS = 600_000` (10 min), `CAPACITY = 4096` (parameter in tests).

`check(fromNode, msgId, sentAtMs, nowMs) -> accept | stale | future | duplicate`, where `nowMs` is the receiver's wall clock. Steps, in order:

1. **Expire**: remove every entry whose stored `sentAtMs < nowMs - MAX_AGE_MS`.
2. If `sentAtMs < nowMs - MAX_AGE_MS`: return `stale` (no state change beyond step 1).
3. If `sentAtMs > nowMs + MAX_FUTURE_MS`: return `future`.
4. If `(fromNode, msgId)` is present: return `duplicate`.
5. Insert the pair with its `sentAtMs` and an increasing insertion sequence number. While size exceeds `CAPACITY`, remove the entry with the smallest `(sentAtMs, insertion sequence)`. Return `accept`.

Step 1 runs on every call, including calls that return `stale` or `future`. A new entry that is the oldest at capacity is inserted and then immediately evicted by step 5; the verdict is still `accept`, and a later copy is accepted again. Boundaries: a message exactly `MAX_AGE_MS` old is accepted; exactly `MAX_FUTURE_MS` ahead is accepted. Verdict strings are exact. The window SHOULD be persisted by the app so a restart does not reopen the replay hole; its serialization is not part of the wire contract.

## 10. Test vectors

Files in `spec/vectors/`, all JSON, UTF-8. Top-level key `"format": 1`. Hex fields are lowercase. 32-bit values (`from_node`, `node_num`) are JSON integers; 64-bit msgIds are 16-digit hex strings (JSON numbers cannot hold them); `sent_at_ms` is a JSON integer (it is below 2^42). `key_id` is an 8-digit hex string.

**`crew_key.json`**: `{"format":1, "cases":[{"name", "crew_key", "key_id", "envelope_key", "channel_name"}]}`. A checker derives the last three from `crew_key` and compares.

**`envelope.json`**: `{"format":1, "seal_open":[...], "open_ok":[...], "open_errors":[...], "seal_errors":[...]}`.

- `seal_open` case: `{"name", "crew_key", "from_node", "nonce", "type", "body", "msg_id", "body_plaintext", "aad", "ciphertext", "envelope", "envelope_length"}`. `type` is `"text"`, `"receipts"` or `"roster_announce"`. `body` per type: text `{"sent_at_ms", "text"}`; receipts `{"sent_at_ms", "receipts":[{"from_node", "msg_id"}]}`; roster `{"sent_at_ms", "uid", "display_name", "node_num"}`. A checker MUST (1) seal with the given `nonce` and compare `body_plaintext`, `aad`, `ciphertext`, `envelope` byte for byte, (2) open `envelope` and compare `type`, `msg_id`, `body`, and (3) assert `envelope_length == len(envelope) <= 233`.
- `open_ok` case: `{"name", "crew_key", "from_node", "envelope", "type", "msg_id", "body"}`. Envelopes (and authenticated bodies) in valid but non-canonical protobuf encodings (section 3.2); opening MUST succeed and return exactly `type`, `msg_id` and `body`. Only decoding is checked; there is no re-seal.
- `open_errors` case: `{"name", "crew_key", "from_node", "envelope", "expect_error"}`; opening MUST fail with exactly `expect_error`.
- `seal_errors` case: `{"name", "crew_key", "from_node", "nonce", "type", "body", "expect_error"}`; sealing MUST fail with exactly `expect_error`.

**`qr.json`**: `{"format":1, "encode":[{"name","crew_key","crew_name","qr"}], "decode_ok":[{"name","qr","crew_key","key_id","crew_name"}], "decode_errors":[{"name","qr","expect_error"}]}`. Encoders must reproduce `qr` exactly; decoders must return the key, keyId and name, or the exact error.

**`replay.json`**: `{"format":1, "max_age_ms", "max_future_ms", "scenarios":[{"name", "capacity", "steps":[{"now_ms", "from_node", "msg_id", "sent_at_ms", "expect", "expect_size"}]}]}`. Each scenario starts with an empty window of the given `capacity`; for each step the checker calls `check` and compares the verdict to `expect`, then compares the number of entries stored to `expect_size`.

## 11. Delivery policy (reference behaviour of MeshKit 1a)

Not wire format, so no vectors, but a client that wants to interoperate with tracked delivery MUST follow the rules marked MUST; the numbers are the reference defaults and SHOULD be matched so crews behave alike. Everything here is verified by software only (**UNVERIFIED** on real radios, in particular `want_ack` on a broadcast).

**Text send.** A text goes out as one envelope on the crew channel, `to = 0xFFFFFFFF`, `hop_limit = 3`, `want_ack = true`. States, in order: `queued` (accepted by the app, persisted) → `handedToNode` (the node's queue accepted it) → `heardOnMesh` (a Meshtastic routing ack for the packet id: on a broadcast only that a neighbour was heard relaying it) → `delivered` (a `Receipts` envelope from another member lists `(our node, msgId)`). A state never goes back; `failed` is terminal except that a later receipt turns it into `delivered`.

- A retry MUST re-send the identical envelope bytes (same nonce, so the same msgId): receivers dedupe on `(fromNode, msgId)`.
- A nonce MUST NOT be reused under a different `fromNode` (the AAD binds `fromNode`; GCM nonce reuse is unsafe). If the node number changed before a queued text was first sealed for another node, the text fails instead of being re-sealed.
- Retry schedule, from the last send: `delay(n) = min(300 s, 20 s x 2^(n-1))` with +-25% jitter, `n` = attempts so far; at most 5 attempts, then `failed(noReceipt)` once the last delay passes. A node refusal (`QueueStatus` res != 0) refunds the attempt and retries after 10 s (+-25%), at most 10 times. While the node link is down nothing is attempted and no attempt is counted. Texts still `queued` after 12 h fail (`expired`), safely inside the 24 h replay window of section 9.
- The outbound queue (at most 200 unfinished texts) is persisted before the first send and after every transition; the replay window SHOULD be persisted (section 9).

**Receipts.** For every text received (including a duplicate, see below) the receiver records `(sender node, msgId)` and sends one batched `Receipts` envelope: flush 3 s after the last arrival, but no later than 10 s after the first pending one; at most 10 entries per envelope (several envelopes if more); `want_ack = false`; pending receipts older than 30 min are dropped. Receipts are not tracked or retried by their sender.

- A receiver MUST send a receipt again when it sees a duplicate of a text it already accepted (without showing the text twice): the sender's retry means the earlier receipt was probably lost. A text rejected as `stale`, `future` or unauthentic gets no receipt.
- A receipt only counts when its `from_node` equals the receiving sender's own node number. One receipt from any other member marks the text `delivered`; implementations MAY track the set of recipients.

**Not wire, but part of the contract with the node.** The phone writes at most as many packets as the node reports free in `QueueStatus`; a node that never answers must not block sending for more than a few seconds.

## 12. Not yet specified (later revisions)

- Roster conflict handling (one uid claiming several nodes, node reuse).
- Native `POSITION_APP` settings pushed to the node (`NodeConfig`), and the BLE transport.
- App-layer DM encryption (Meshtastic PKI is used for DMs first).
