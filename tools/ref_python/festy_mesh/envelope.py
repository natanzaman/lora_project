"""FestyEnvelope seal/open and the four body types (spec sections 3-7).

Dict form of bodies (mirrors the "body" objects of the vector JSON, except that
msg_id is an int here, not a 16-hex string):

    text:            {"sent_at_ms": int, "text": str[, "reply_to": {"from_node": int, "msg_id": int}]}
    receipts:        {"sent_at_ms": int, "receipts": [{"from_node": int, "msg_id": int}, ...]
                      [, "reads": [...same...]]}
    (reply_to is absent when the text is not a reply; "reads" is returned by open only when
    non-empty, and sealing accepts it absent or empty.)
    roster_announce: {"sent_at_ms": int, "uid": str, "display_name": str, "node_num": int}
    event:           {"sent_at_ms": int, "kind": int[, "ref": str][, "code": int][, "eta_min": int]}
    (presence is by value, spec 5: an absent key, None, "" and 0 all mean the field is absent;
    open returns only the fields present on the wire. EventBody is the typed form; seal
    accepts either.)
"""

from __future__ import annotations

import os
import struct
from dataclasses import dataclass
from typing import Any

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from . import protobuf_min as pb
from .crew import CrewKey

VERSION = 1
MAX_ENVELOPE_BYTES = 219
MAX_BROADCAST_PAYLOAD = 231
MAX_DIRECT_PAYLOAD = 219
MAX_TORADIO_PAYLOAD = 233
BROADCAST_NODE = 0xFFFFFFFF
NONCE_LEN = 12
TAG_LEN = 16
MAX_SENT_AT_MS = 1 << 42  # exclusive

TYPE_IDS = {"text": 1, "receipts": 2, "roster_announce": 3, "event": 4}
TYPE_NAMES = {v: k for k, v in TYPE_IDS.items()}

MAX_TEXT_BYTES = 160
MAX_REPLY_TEXT_BYTES = 144
MAX_RECEIPTS = 10
MAX_UID_BYTES = 64
MAX_NAME_BYTES = 32
MAX_REF_BYTES = 96
MAX_PREMADE_CODE = 65535
MAX_EVENT_ETA_MIN = 1440
MAX_EVENT_KIND = 8

# EventKind of proto/festy_mesh.proto without its EVENT_KIND_ prefix; 0 (UNSPECIFIED) is never valid.
EVENT_KINDS = {"GOING": 1, "MAYBE": 2, "HERE": 3, "CHECKED_IN": 4, "CLEARED": 5,
               "MESSAGE": 6, "SHARING_PAUSED": 7, "SHARING_RESUMED": 8}
EVENT_KIND_NAMES = {v: k for k, v in EVENT_KINDS.items()}

REQUIRED, OPTIONAL, ABSENT = "required", "optional", "absent"
# Spec section 5 presence table: kind -> (ref, code, eta_min). Every deviation is invalidBody.
EVENT_PRESENCE = {
    1: (REQUIRED, ABSENT, OPTIONAL),
    2: (REQUIRED, ABSENT, ABSENT),
    3: (REQUIRED, ABSENT, ABSENT),
    4: (REQUIRED, ABSENT, ABSENT),
    5: (REQUIRED, ABSENT, ABSENT),
    6: (OPTIONAL, REQUIRED, ABSENT),
    7: (ABSENT, ABSENT, ABSENT),
    8: (ABSENT, ABSENT, ABSENT),
}

ERROR_CODES = (
    "malformed", "unsupportedVersion", "unknownType", "badNonceLength",
    "keyIdMismatch", "ciphertextTooShort", "authFailed", "malformedBody",
    "invalidBody", "payloadTooLarge",
)


class EnvelopeError(Exception):
    """code is one of ERROR_CODES (the exact spec strings)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


# ---- event body (type 4) ----------------------------------------------------

@dataclass(frozen=True)
class EventBody:
    """Spec section 5 EventBody. None, "" and 0 all mean "absent" (presence is by value)."""

    sent_at_ms: int
    kind: int
    ref: str | None = None
    code: int | None = None
    eta_min: int | None = None

    def as_dict(self) -> dict:
        """Dict form with only the present fields (what open returns)."""
        out: dict = {"sent_at_ms": self.sent_at_ms, "kind": self.kind}
        if self.ref:
            out["ref"] = self.ref
        if self.code:
            out["code"] = self.code
        if self.eta_min:
            out["eta_min"] = self.eta_min
        return out

    @classmethod
    def from_dict(cls, body: dict) -> "EventBody":
        return cls(sent_at_ms=body.get("sent_at_ms", 0), kind=body.get("kind", 0) or 0,
                   ref=body.get("ref") or None, code=body.get("code") or None,
                   eta_min=body.get("eta_min") or None)

    def validate(self) -> None:
        """Raise EnvelopeError('invalidBody') unless this body satisfies section 5."""
        validate_body("event", self.as_dict())

    def encode(self) -> bytes:
        """Validate, then the canonical plaintext (section 5). Raises invalidBody."""
        return encode_body("event", self.as_dict())

    @classmethod
    def decode(cls, plaintext: bytes) -> "EventBody":
        """Strict decode (section 3.2, malformedBody) then validate (section 5, invalidBody)."""
        return cls.from_dict(decode_body("event", plaintext))


# ---- body validation --------------------------------------------------------

def _is_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _u(v: Any, bits: int) -> bool:
    return _is_int(v) and 0 <= v < (1 << bits)


def _utf8_len(s: Any, lo: int, hi: int) -> bool:
    """True if s is a str whose UTF-8 form (must be encodable) is lo..hi bytes."""
    if not isinstance(s, str):
        return False
    try:
        return lo <= len(s.encode("utf-8")) <= hi
    except UnicodeEncodeError:  # lone surrogates are not valid UTF-8
        return False


def _valid_ref(r: Any) -> bool:
    return isinstance(r, dict) and _u(r.get("from_node"), 32) and _u(r.get("msg_id"), 64)


def _encode_ref(field: int, r: dict) -> bytes:
    content = _opt_fixed32(1, r["from_node"]) + _opt_fixed64(2, r["msg_id"])
    return pb.encode_bytes_field(field, content)  # an all-zero reference is still an entry


def _has_control(s: str) -> bool:
    """U+0000..U+001F and U+007F (spec 5 and 8); C1 controls are allowed."""
    return any(ord(c) < 0x20 or ord(c) == 0x7F for c in s)


def _or_absent(v: Any, absent: Any) -> Any:
    return absent if v is None else v


def _validate_event(body: dict) -> None:
    """Spec section 5, event row and presence table. Presence is by value: "" and 0 are absent."""
    bad = EnvelopeError("invalidBody")
    kind = _or_absent(body.get("kind"), 0)
    # 0 (the absent field) and anything above 8 alike; the full value, never truncated to 32 bits
    if not (_is_int(kind) and 1 <= kind <= MAX_EVENT_KIND):
        raise bad
    ref = _or_absent(body.get("ref"), "")
    if not isinstance(ref, str):
        raise bad
    if ref and (not _utf8_len(ref, 1, MAX_REF_BYTES) or _has_control(ref)):
        raise bad
    code = _or_absent(body.get("code"), 0)
    if not (_is_int(code) and 0 <= code <= MAX_PREMADE_CODE):
        raise bad
    eta = _or_absent(body.get("eta_min"), 0)
    if not (_is_int(eta) and 0 <= eta <= MAX_EVENT_ETA_MIN):
        raise bad
    for rule, present in zip(EVENT_PRESENCE[kind], (ref != "", code != 0, eta != 0)):
        if (rule == REQUIRED and not present) or (rule == ABSENT and present):
            raise bad


def validate_body(type_name: str, body: Any) -> None:
    """Raise EnvelopeError('invalidBody') unless body satisfies spec section 5.

    The roster rule that node_num equals fromNode is checked by seal and open, which
    know fromNode (spec 7, step 1 and check 9).
    """
    bad = EnvelopeError("invalidBody")
    if type_name not in TYPE_IDS:
        raise EnvelopeError("unknownType")
    if isinstance(body, EventBody):
        body = body.as_dict()
    if not isinstance(body, dict):
        raise bad
    sent = body.get("sent_at_ms")
    if not (_is_int(sent) and 0 <= sent < MAX_SENT_AT_MS):
        raise bad
    if type_name == "text":
        has_reply = "reply_to" in body
        if has_reply and not _valid_ref(body["reply_to"]):
            raise bad
        if not _utf8_len(body.get("text"), 1, MAX_REPLY_TEXT_BYTES if has_reply else MAX_TEXT_BYTES):
            raise bad
    elif type_name == "receipts":
        rs = body.get("receipts")
        reads = body.get("reads", [])
        if not isinstance(rs, (list, tuple)) or not isinstance(reads, (list, tuple)):
            raise bad
        if not 1 <= len(rs) + len(reads) <= MAX_RECEIPTS:
            raise bad
        for r in (*rs, *reads):
            if not _valid_ref(r):
                raise bad
    elif type_name == "event":
        _validate_event(body)
    else:
        if not _utf8_len(body.get("uid"), 1, MAX_UID_BYTES):
            raise bad
        if not _utf8_len(body.get("display_name"), 1, MAX_NAME_BYTES):
            raise bad
        node = body.get("node_num")
        if not (_u(node, 32) and node != 0):
            raise bad


def validate_send_payload_size(payload_len: int, to_node: int, own_node: int) -> None:
    """Section 6.3 send limits; raise ValueError if payload_len must be refused."""
    if not _is_int(payload_len) or payload_len < 0:
        raise ValueError("payload_len must be a non-negative integer")
    if not _u(to_node, 32):
        raise ValueError("to_node must be a uint32")
    if not _u(own_node, 32):
        raise ValueError("own_node must be a uint32")
    if payload_len > MAX_TORADIO_PAYLOAD:
        raise ValueError(f"payload exceeds ToRadio limit ({MAX_TORADIO_PAYLOAD})")
    if to_node == BROADCAST_NODE:
        if payload_len > MAX_BROADCAST_PAYLOAD:
            raise ValueError(f"payload exceeds broadcast limit ({MAX_BROADCAST_PAYLOAD})")
    elif to_node != own_node and payload_len > MAX_DIRECT_PAYLOAD:
        raise ValueError(f"payload exceeds direct limit ({MAX_DIRECT_PAYLOAD})")


# ---- body encoding / decoding ------------------------------------------------

def _opt_varint(field: int, v: int) -> bytes:
    return pb.encode_varint_field(field, v) if v != 0 else b""


def _opt_fixed32(field: int, v: int) -> bytes:
    return pb.encode_fixed32_field(field, v) if v != 0 else b""


def _opt_fixed64(field: int, v: int) -> bytes:
    return pb.encode_fixed64_field(field, v) if v != 0 else b""


def _opt_str(field: int, s: str) -> bytes:
    return pb.encode_bytes_field(field, s.encode("utf-8")) if s else b""


def encode_body(type_name: str, body: dict) -> bytes:
    """Validate, then canonical plaintext (spec section 5). Raises invalidBody."""
    validate_body(type_name, body)
    out = _opt_varint(1, body["sent_at_ms"])
    if type_name == "text":
        out += _opt_str(2, body["text"])
        if "reply_to" in body:
            out += _encode_ref(3, body["reply_to"])
    elif type_name == "receipts":
        for r in body["receipts"]:  # keep caller order
            out += _encode_ref(2, r)
        for r in body.get("reads", []):
            out += _encode_ref(3, r)
    elif type_name == "event":
        out += _encode_event_fields(body)
    else:
        out += (_opt_str(2, body["uid"]) + _opt_str(3, body["display_name"])
                + _opt_fixed32(4, body["node_num"]))
    return out


def _encode_event_fields(body: dict) -> bytes:
    """Canonical event fields 2..5 WITHOUT validation (encode_body validates first).

    Kept separate so the invalid upper bound of spec 6.2 (all five fields at their
    maxima, 156 bytes) can be computed from the same encoder.
    """
    return (_opt_varint(2, _or_absent(body.get("kind"), 0))
            + _opt_str(3, _or_absent(body.get("ref"), ""))
            + _opt_varint(4, _or_absent(body.get("code"), 0))
            + _opt_varint(5, _or_absent(body.get("eta_min"), 0)))


def _expect(wt: int, want: int) -> None:
    if wt != want:
        raise EnvelopeError("malformedBody")


def _decode_str(raw: int | bytes) -> str:
    try:
        return bytes(raw).decode("utf-8")  # strict: rejects invalid UTF-8
    except UnicodeDecodeError:
        raise EnvelopeError("malformedBody") from None


def _decode_receipt(raw: bytes) -> dict:
    r = {"from_node": 0, "msg_id": 0}
    for field, wt, val in pb.iter_fields(raw):
        if field == 1:
            _expect(wt, pb.WT_FIXED32)
            r["from_node"] = val
        elif field == 2:
            _expect(wt, pb.WT_FIXED64)
            r["msg_id"] = val
    return r


def decode_body(type_name: str, plaintext: bytes) -> dict:
    """Parse plaintext (malformedBody on failure), then validate (invalidBody).

    Unknown body fields are skipped uninspected (section 3.2 applied to bodies). Every
    occurrence of a string field must be valid UTF-8, even one a later occurrence replaces.
    Receipt entries come back in wire order with duplicates kept; they count toward the
    1..10 limit (spec 5).
    """
    try:
        body = _parse_body(type_name, plaintext)
    except pb.ProtoError:
        raise EnvelopeError("malformedBody") from None
    validate_body(type_name, body)
    return body


def _parse_event(plaintext: bytes) -> dict:
    """Event fields: 1 sent_at_ms, 2 kind, 3 ref, 4 code, 5 eta_min (spec 5); others unknown."""
    sent = kind = code = eta = 0
    ref = ""
    for field, wt, val in pb.iter_fields(plaintext):
        if field == 1:
            _expect(wt, pb.WT_VARINT)
            sent = val
        elif field == 2:
            _expect(wt, pb.WT_VARINT)
            kind = val  # full 64-bit value; validation compares it untruncated (rule 9)
        elif field == 3:
            _expect(wt, pb.WT_LEN)
            ref = _decode_str(val)  # every occurrence must be valid UTF-8, even a replaced one
        elif field == 4:
            _expect(wt, pb.WT_VARINT)
            code = val
        elif field == 5:
            _expect(wt, pb.WT_VARINT)
            eta = val
    body = {"sent_at_ms": sent, "kind": kind}
    if ref:  # presence by value: an empty ref on the wire is the absent field
        body["ref"] = ref
    if code:
        body["code"] = code
    if eta:
        body["eta_min"] = eta
    return body


def _parse_body(type_name: str, plaintext: bytes) -> dict:
    if type_name == "event":
        return _parse_event(plaintext)
    sent = 0
    text = uid = name = ""
    node = 0
    receipts: list[dict] = []
    reads: list[dict] = []
    reply: dict | None = None
    for field, wt, val in pb.iter_fields(plaintext):
        if field == 1:
            _expect(wt, pb.WT_VARINT)
            sent = val  # unsigned 64-bit (spec 3.2 rule 9): a negative int64 fails the < 2^42 limit
        elif field == 2:
            _expect(wt, pb.WT_LEN)
            if type_name == "receipts":
                receipts.append(_decode_receipt(val))
            elif type_name == "text":
                text = _decode_str(val)
            else:
                uid = _decode_str(val)
        elif field == 3 and type_name == "roster_announce":
            _expect(wt, pb.WT_LEN)
            name = _decode_str(val)
        elif field == 3 and type_name == "text":
            _expect(wt, pb.WT_LEN)
            reply = _decode_receipt(val)  # last occurrence replaces, never merged
        elif field == 3 and type_name == "receipts":
            _expect(wt, pb.WT_LEN)
            reads.append(_decode_receipt(val))
        elif field == 4 and type_name == "roster_announce":
            _expect(wt, pb.WT_FIXED32)
            node = val
    if type_name == "text":
        body = {"sent_at_ms": sent, "text": text}
        if reply is not None:
            body["reply_to"] = reply
        return body
    if type_name == "receipts":
        body = {"sent_at_ms": sent, "receipts": receipts}
        if reads:
            body["reads"] = reads
        return body
    return {"sent_at_ms": sent, "uid": uid, "display_name": name, "node_num": node}


# ---- envelope ----------------------------------------------------------------

def _check_node(from_node: int) -> None:
    if not _u(from_node, 32):
        raise ValueError("from_node must be a uint32")


def build_aad(version: int, type_id: int, key_id: int, from_node: int) -> bytes:
    """10 bytes: version, type, keyId BE, fromNode BE (spec section 4)."""
    return struct.pack(">BBII", version, type_id, key_id, from_node)


def msg_id_from_nonce(nonce: bytes) -> int:
    return int.from_bytes(nonce[:8], "big")


def encode_envelope(type_id: int, key_id: int, nonce: bytes, ciphertext: bytes) -> bytes:
    """Canonical envelope (spec 3.1); raises payloadTooLarge above MAX_ENVELOPE_BYTES."""
    out = pb.encode_varint_field(1, VERSION) + pb.encode_varint_field(2, type_id)
    out += _opt_fixed32(3, key_id)
    out += pb.encode_bytes_field(4, nonce) + pb.encode_bytes_field(5, ciphertext)
    if len(out) > MAX_ENVELOPE_BYTES:
        raise EnvelopeError("payloadTooLarge")
    return out


def seal_detailed(crew_key: CrewKey, from_node: int, type_name: str, body: dict | EventBody,
                  nonce: bytes | None = None) -> dict:
    """Seal and return every intermediate: keys type_id, msg_id, nonce, body_plaintext,
    aad, ciphertext (with tag) and envelope.

    `nonce` is for test vectors ONLY. Production callers MUST pass None so a fresh
    CSPRNG nonce is used; reusing a nonce under one key breaks AES-GCM.
    """
    _check_node(from_node)
    if isinstance(body, EventBody):
        body = body.as_dict()
    plaintext = encode_body(type_name, body)  # validates (step 1)
    if type_name == "roster_announce" and body["node_num"] != from_node:
        raise EnvelopeError("invalidBody")  # still step 1: an announce claims only its own node (spec 7, 11)
    if nonce is None:
        nonce = os.urandom(NONCE_LEN)
    elif len(nonce) != NONCE_LEN:
        raise EnvelopeError("badNonceLength")
    type_id = TYPE_IDS[type_name]
    aad = build_aad(VERSION, type_id, crew_key.key_id, from_node)
    ciphertext = AESGCM(crew_key.envelope_key).encrypt(bytes(nonce), plaintext, aad)
    envelope = encode_envelope(type_id, crew_key.key_id, bytes(nonce), ciphertext)
    return {
        "type_id": type_id, "msg_id": msg_id_from_nonce(nonce), "nonce": bytes(nonce),
        "body_plaintext": plaintext, "aad": aad, "ciphertext": ciphertext,
        "envelope": envelope,
    }


def seal(crew_key: CrewKey, from_node: int, type_name: str, body: dict | EventBody,
         nonce: bytes | None = None) -> bytes:
    """Seal a body into FestyEnvelope bytes. `nonce` is for test vectors only (see seal_detailed)."""
    return seal_detailed(crew_key, from_node, type_name, body, nonce)["envelope"]


def parse_envelope(data: bytes) -> dict:
    """Decode the outer frame (spec 3.2) with the version checked first (spec 3.3).

    Absent fields take proto3 defaults. Raises EnvelopeError('unsupportedVersion')
    if the last version field read before any violation is not 1 (or, with no
    violation, if version is not 1, absent included), else 'malformed' on a violation.
    """
    env = {"version": 0, "type": 0, "key_id": 0, "nonce": b"", "ciphertext": b""}
    wanted = {1: ("version", pb.WT_VARINT), 2: ("type", pb.WT_VARINT),
              3: ("key_id", pb.WT_FIXED32), 4: ("nonce", pb.WT_LEN),
              5: ("ciphertext", pb.WT_LEN)}
    last_version: int | None = None
    violation = False
    try:
        for field, wt, val in pb.iter_fields(bytes(data)):
            if field in wanted:
                name, want = wanted[field]
                if wt != want:
                    violation = True
                    break
                env[name] = val  # last wins
                if field == 1:
                    last_version = val
    except pb.ProtoError:
        violation = True
    if last_version is not None and last_version != VERSION:
        raise EnvelopeError("unsupportedVersion")
    if violation:
        raise EnvelopeError("malformed")
    if env["version"] != VERSION:
        raise EnvelopeError("unsupportedVersion")
    return env


def open_envelope(crew_key: CrewKey, from_node: int, data: bytes) -> tuple[str, int, dict]:
    """Open an envelope; returns (type_name, msg_id, body). Checks follow spec section 7 order.

    Freshness and duplicates are NOT checked here (see replay.ReplayWindow).
    """
    _check_node(from_node)
    env = parse_envelope(data)                                    # 1 unsupportedVersion / malformed
    if env["type"] not in TYPE_NAMES:                             # 2 (1..4; full 64-bit compare)
        raise EnvelopeError("unknownType")
    if len(env["nonce"]) != NONCE_LEN:                            # 3
        raise EnvelopeError("badNonceLength")
    if env["key_id"] != crew_key.key_id:                          # 4
        raise EnvelopeError("keyIdMismatch")
    if len(env["ciphertext"]) < TAG_LEN + 1:                      # 5
        raise EnvelopeError("ciphertextTooShort")
    aad = build_aad(env["version"], env["type"], env["key_id"], from_node)
    try:                                                          # 6
        plaintext = AESGCM(crew_key.envelope_key).decrypt(env["nonce"], env["ciphertext"], aad)
    except InvalidTag:
        raise EnvelopeError("authFailed") from None
    type_name = TYPE_NAMES[env["type"]]
    body = decode_body(type_name, plaintext)                      # 7, 8
    if type_name == "roster_announce" and body["node_num"] != from_node:  # 9
        raise EnvelopeError("invalidBody")
    return type_name, msg_id_from_nonce(env["nonce"]), body
