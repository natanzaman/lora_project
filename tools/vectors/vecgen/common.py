"""Shared primitives, bodies, envelope helpers, the independent oracle and the test keys.

Sections of the original generator: primitives, bodies, envelope, oracle, keys (spec 2, 4, 5, 6).
"""


import argparse
import hashlib
import json
import os
import struct

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

MAX_AGE_MS = 86_400_000
# Spec section 6.2: text cap, seal guard, and the largest valid envelope.
MAX_TEXT_BYTES = 160
MAX_REPLY_TEXT_BYTES = 144  # a text with reply_to (spec 5, 6.2)
MAX_ENVELOPE_BYTES = 219
MAX_VALID_ENVELOPE = 212
MAX_FUTURE_MS = 600_000
TYPES = {"text": 1, "receipts": 2, "roster_announce": 3, "event": 4}
# Spec section 5, Draft 9 event limits and per-kind presence (ref, code, eta_min): True required, False absent, None optional.
MAX_REF_BYTES = 96
MAX_PREMADE_CODE = 65535
MAX_EVENT_ETA_MIN = 1440
GOING, MAYBE, HERE, CHECKED_IN, CLEARED, MESSAGE, SHARING_PAUSED, SHARING_RESUMED = range(1, 9)
EVENT_PRESENCE = {
    GOING: (True, False, None),
    MAYBE: (True, False, False), HERE: (True, False, False), CHECKED_IN: (True, False, False), CLEARED: (True, False, False),
    MESSAGE: (None, True, False),
    SHARING_PAUSED: (False, False, False), SHARING_RESUMED: (False, False, False),
}

# ---------------------------------------------------------------- primitives


def varint(n: int) -> bytes:
    assert n >= 0
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def tag(field: int, wire: int) -> bytes:
    return varint((field << 3) | wire)


def f_varint(field, value):
    return tag(field, 0) + varint(value)


def f_ld(field, data: bytes):
    return tag(field, 2) + varint(len(data)) + data


def f_fixed32(field, value):
    return tag(field, 5) + struct.pack("<I", value)


def f_fixed64(field, value):
    return tag(field, 1) + struct.pack("<Q", value)


def hkdf(ikm: bytes, info: str, length: int) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=None, info=info.encode()).derive(ikm)


def envelope_key(key: bytes) -> bytes:
    return hkdf(key, "festy-mesh/v1/envelope-key", 32)


def channel_psk(key: bytes) -> bytes:
    return hkdf(key, "festy-mesh/v1/channel-psk", 32)


def key_id(key: bytes) -> int:
    return int.from_bytes(hkdf(key, "festy-mesh/v1/key-id", 4), "big")


def hx(b: bytes) -> str:
    return b.hex()


def vpad(n: int, length: int) -> bytes:
    """Varint for n padded to `length` bytes with redundant continuation bytes (non-minimal)."""
    v = varint(n)
    assert len(v) <= length <= 10
    if len(v) == length:
        return v
    return v[:-1] + bytes([v[-1] | 0x80]) + b"\x80" * (length - len(v) - 1) + b"\x00"


# 10-byte varint whose 10th byte is 0x02: the value would need 65 bits (spec 3.2 rule 1).
VARINT_OVERFLOW = b"\xff" * 9 + b"\x02"


def det(label: str, n: int) -> bytes:
    """Deterministic pseudo-random bytes for names, so vectors are reproducible."""
    out = b""
    i = 0
    while len(out) < n:
        out += hashlib.sha256(f"{label}/{i}".encode()).digest()
        i += 1
    return out[:n]


# ---------------------------------------------------------------- bodies


def enc_text(b):
    out = (f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b"") + f_ld(2, b["text"].encode())
    if "reply_to" in b:  # presence is by occurrence: a zero ref is `1a 00`
        out += f_ld(3, enc_receipt(b["reply_to"]))
    return out


def enc_receipt(r):
    return (f_fixed32(1, r["from_node"]) if r["from_node"] else b"") + (
        f_fixed64(2, r["msg_id"]) if r["msg_id"] else b""
    )


def enc_receipts(b):
    out = f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b""
    for r in b["receipts"]:
        out += f_ld(2, enc_receipt(r))
    for r in b.get("reads", []):
        out += f_ld(3, enc_receipt(r))
    return out


def enc_roster(b):
    return (
        (f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b"")
        + f_ld(2, b["uid"].encode())
        + f_ld(3, b["display_name"].encode())
        + f_fixed32(4, b["node_num"])
    )


def enc_event(b):
    """Presence is by value (spec 5): an empty ref or a zero code / eta_min is the absent field."""
    out = f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b""
    if b["kind"]:
        out += f_varint(2, b["kind"])
    if b.get("ref"):
        out += f_ld(3, b["ref"].encode())
    if b.get("code"):
        out += f_varint(4, b["code"])
    if b.get("eta_min"):
        out += f_varint(5, b["eta_min"])
    return out


ENC = {"text": enc_text, "receipts": enc_receipts, "roster_announce": enc_roster, "event": enc_event}


def ref_json(r):
    return {"from_node": r["from_node"], "msg_id": f"{r['msg_id']:016x}"}


def event_json(b):
    """`kind` always present; `ref`, `code`, `eta_min` only when the body carries the field (spec 10)."""
    out = {"sent_at_ms": b["sent_at_ms"], "kind": b["kind"]}
    for k in ("ref", "code", "eta_min"):
        if b.get(k):
            out[k] = b[k]
    return out


def body_json(type_name, b):
    """Vector JSON form of a body (msg_id as 16 hex digits). `reply_to` and `reads` appear only when given."""
    if type_name == "receipts":
        out = {"sent_at_ms": b["sent_at_ms"], "receipts": [ref_json(r) for r in b["receipts"]]}
        if "reads" in b:
            out["reads"] = [ref_json(r) for r in b["reads"]]
        return out
    if type_name == "event":
        return event_json(b)
    out = dict(b)
    if type_name == "text" and "reply_to" in b:
        out["reply_to"] = ref_json(b["reply_to"])
    return out


# ---------------------------------------------------------------- envelope


def aad(version, type_id, kid, from_node):
    return bytes([version, type_id]) + kid.to_bytes(4, "big") + from_node.to_bytes(4, "big")


def env_bytes(version=1, type_id=1, kid=0, nonce=b"", ct=b"", *, raw_fields=None):
    """Canonical envelope encoding; raw_fields lets tests supply custom bytes in any order."""
    if raw_fields is not None:
        return raw_fields
    out = b""
    if version:
        out += f_varint(1, version)
    if type_id:
        out += f_varint(2, type_id)
    if kid:
        out += f_fixed32(3, kid)
    if nonce:
        out += f_ld(4, nonce)
    if ct:
        out += f_ld(5, ct)
    return out


def gcm(key, nonce, plaintext, a):
    return AESGCM(envelope_key(key)).encrypt(nonce, plaintext, a)


def seal(key, from_node, type_name, body, nonce):
    type_id = TYPES[type_name]
    kid = key_id(key)
    pt = ENC[type_name](body)
    a = aad(1, type_id, kid, from_node)
    ct = gcm(key, nonce, pt, a)
    env = env_bytes(1, type_id, kid, nonce, ct)
    return {"pt": pt, "aad": a, "ct": ct, "env": env}


def seal_raw_body(key, from_node, type_id, plaintext, nonce, *, kid=None):
    """Authenticated envelope around arbitrary plaintext bytes (for body-level negative/tolerance tests)."""
    kid = key_id(key) if kid is None else kid
    a = aad(1, type_id, kid, from_node)
    ct = gcm(key, nonce, plaintext, a)
    return env_bytes(1, type_id, kid, nonce, ct), ct


# ---------------------------------------------------------------- oracle
# A straight transcription of spec sections 3.2, 3.3, 5, 7 and 8, used only to
# cross-check the expectations written by hand below (like `Model` for replay).


class Violation(Exception):
    pass


def o_varint(b, i):
    val = 0
    for k in range(10):
        if i >= len(b):
            raise Violation("input ends inside a varint")
        c = b[i]
        i += 1
        val |= (c & 0x7F) << (7 * k)
        if not c & 0x80:
            if val >= 1 << 64:
                raise Violation("varint above 2^64 - 1")
            return val, i
    raise Violation("varint longer than 10 bytes")


def o_fields(b):
    """Yields (field, wire, value) in order; raises Violation at the first broken field."""
    i = 0
    while i < len(b):
        t, i = o_varint(b, i)
        f, w = t >> 3, t & 7
        if f == 0 or f >= 1 << 29:
            raise Violation("field number out of range")
        if w == 0:
            v, i = o_varint(b, i)
        elif w in (1, 5):
            n = 8 if w == 1 else 4
            if len(b) - i < n:
                raise Violation("input ends inside a fixed value")
            v, i = b[i:i + n], i + n
        elif w == 2:
            n, i = o_varint(b, i)
            if n > len(b) - i:
                raise Violation("length runs past the end")
            v, i = b[i:i + n], i + n
        else:
            raise Violation("wire type %d" % w)
        yield f, w, v


def o_message(b, schema, repeated=(), strings=()):
    out = {}
    for f, w, v in o_fields(b):
        if f not in schema:
            continue
        if w != schema[f]:
            raise Violation("wrong wire type for field %d" % f)
        if f in strings:
            try:
                v = v.decode("utf-8")  # strict: rejects overlong, surrogates, > U+10FFFF
            except UnicodeDecodeError:
                raise Violation("invalid UTF-8")
        if f in repeated:
            out.setdefault(f, []).append(v)
        else:
            out[f] = v
    return out


def o_receipt(e):
    r = o_message(e, {1: 5, 2: 1})
    return {"from_node": struct.unpack("<I", r.get(1, bytes(4)))[0],
            "msg_id": struct.unpack("<Q", r.get(2, bytes(8)))[0]}


def o_body(type_id, pt):
    """Returns (type_name, body with int msg_ids); raises Violation or ValueError('invalidBody')."""
    if type_id == 1:
        m = o_message(pt, {1: 0, 2: 2, 3: 2}, repeated=(3,), strings=(2,))
        body = {"sent_at_ms": m.get(1, 0), "text": m.get(2, "")}
        # every occurrence of reply_to is parsed (rule 11); the last one is kept (rule 7)
        refs = [o_receipt(e) for e in m.get(3, [])]
        if refs:
            body["reply_to"] = refs[-1]
        ok = 1 <= len(body["text"].encode()) <= (MAX_REPLY_TEXT_BYTES if refs else MAX_TEXT_BYTES)
        name = "text"
    elif type_id == 2:
        m = o_message(pt, {1: 0, 2: 2, 3: 2}, repeated=(2, 3))
        entries = [o_receipt(e) for e in m.get(2, [])]
        reads = [o_receipt(e) for e in m.get(3, [])]
        body = {"sent_at_ms": m.get(1, 0), "receipts": entries}
        if reads:
            body["reads"] = reads
        ok = 1 <= len(entries) + len(reads) <= 10
        name = "receipts"
    elif type_id == 3:
        m = o_message(pt, {1: 0, 2: 2, 3: 2, 4: 5}, strings=(2, 3))
        body = {"sent_at_ms": m.get(1, 0), "uid": m.get(2, ""), "display_name": m.get(3, ""),
                "node_num": struct.unpack("<I", m.get(4, bytes(4)))[0]}
        ok = (1 <= len(body["uid"].encode()) <= 64 and 1 <= len(body["display_name"].encode()) <= 32
              and body["node_num"] != 0)
        name = "roster_announce"
    else:
        m = o_message(pt, {1: 0, 2: 0, 3: 2, 4: 0, 5: 0}, strings=(3,))
        body = event_json({"sent_at_ms": m.get(1, 0), "kind": m.get(2, 0), "ref": m.get(3, ""),
                           "code": m.get(4, 0), "eta_min": m.get(5, 0)})
        ok = event_ok(body)
        name = "event"
    if not (body["sent_at_ms"] < 1 << 42 and ok):
        raise ValueError("invalidBody")
    return name, body


def event_ok(b):
    """Section 5 event limits and per-kind presence, on the field values (kind, code, eta_min as full 64-bit values)."""
    kind, ref, code, eta = b["kind"], b.get("ref", ""), b.get("code", 0), b.get("eta_min", 0)
    if not 1 <= kind <= 8:
        return False
    rb = ref.encode()
    if rb and not (len(rb) <= MAX_REF_BYTES and not any(ord(c) < 0x20 or ord(c) == 0x7F for c in ref)):
        return False
    if code and not code <= MAX_PREMADE_CODE:
        return False
    if eta and not eta <= MAX_EVENT_ETA_MIN:
        return False
    present = (bool(rb), code != 0, eta != 0)
    return all(rule is None or rule == got for rule, got in zip(EVENT_PRESENCE[kind], present))


def oracle_open(key, from_node, env):
    """Returns (type_name, msg_id, body) or an error string."""
    schema = {1: 0, 2: 0, 3: 5, 4: 2, 5: 2}
    versions, fields = [], {}
    try:
        for f, w, v in o_fields(env):
            if f in schema:
                if w != schema[f]:
                    raise Violation("wrong wire type")
                if f == 1:
                    versions.append(v)
                fields[f] = v
    except Violation:
        return "unsupportedVersion" if versions and versions[-1] != 1 else "malformed"
    if fields.get(1, 0) != 1:
        return "unsupportedVersion"
    t = fields.get(2, 0)
    if t not in (1, 2, 3, 4):
        return "unknownType"
    nonce = fields.get(4, b"")
    if len(nonce) != 12:
        return "badNonceLength"
    if struct.unpack("<I", fields.get(3, bytes(4)))[0] != key_id(key):
        return "keyIdMismatch"
    ct = fields.get(5, b"")
    if len(ct) < 17:
        return "ciphertextTooShort"
    try:
        pt = AESGCM(envelope_key(key)).decrypt(nonce, ct, aad(1, t, key_id(key), from_node))
    except Exception:
        return "authFailed"
    try:
        name, body = o_body(t, pt)
    except Violation:
        return "malformedBody"
    except ValueError:
        return "invalidBody"
    if name == "roster_announce" and body["node_num"] != from_node:  # check 9 (spec 7)
        return "invalidBody"
    return name, int.from_bytes(nonce[:8], "big"), body


def oracle_seal_error(type_name, body, nonce, from_node):
    ts = body["sent_at_ms"]
    if type_name == "text":
        ok = 1 <= len(body["text"].encode()) <= (MAX_REPLY_TEXT_BYTES if "reply_to" in body else MAX_TEXT_BYTES)
    elif type_name == "receipts":
        ok = 1 <= len(body["receipts"]) + len(body.get("reads", [])) <= 10
    elif type_name == "roster_announce":
        # step 1 (spec 7): the limits of section 5 and node_num == the fromNode given to Seal
        ok = (1 <= len(body["uid"].encode()) <= 64 and 1 <= len(body["display_name"].encode()) <= 32
              and body["node_num"] != 0 and body["node_num"] == from_node)
    else:
        ok = event_ok(body)
    if not (0 <= ts < 1 << 42 and ok):
        return "invalidBody"
    if len(nonce) != 12:
        return "badNonceLength"
    return None


def oracle_qr(s):
    """Returns (key, key_id, name) or an error string (spec section 8, steps in table order)."""
    prefix = "festymesh://join?"
    if not s.startswith(prefix):
        return "badScheme"
    if "#" in s:
        return "malformed"
    params = {}
    for item in s[len(prefix):].split("&"):
        if item.count("=") != 1:
            return "malformed"
        name, value = item.split("=")
        if not name or name in params:
            return "malformed"
        params[name] = value
    if any(p not in params for p in ("v", "id", "k", "n")):
        return "missingField"
    if params["v"] != "1":
        return "unsupportedVersion"
    k = params["k"]
    if len(k) != 43 or any(c not in B64URL_ALPHABET for c in k):
        return "badKey"
    import base64

    key = base64.urlsafe_b64decode(k + "=")
    assert len(key) == 32
    kid = params["id"]
    if len(kid) != 8 or any(c not in "0123456789abcdefABCDEF" for c in kid):
        return "malformed"
    if int(kid, 16) != key_id(key):
        return "keyIdMismatch"
    raw, n, i = b"", params["n"], 0
    while i < len(n):
        if n[i] == "%":
            hx2 = n[i + 1:i + 3]
            if len(hx2) != 2 or any(c not in "0123456789abcdefABCDEF" for c in hx2):
                return "badName"
            raw += bytes([int(hx2, 16)])
            i += 3
        else:
            raw += n[i].encode("utf-8")
            i += 1
    try:
        name = raw.decode("utf-8")
    except UnicodeDecodeError:
        return "badName"
    if not 1 <= len(raw) <= 32 or any(ord(c) < 0x20 or ord(c) == 0x7F for c in name):
        return "badName"
    return key, key_id(key), name


B64URL_ALPHABET = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")


def json_body_to_ints(type_name, b):
    def ints(r):
        return {"from_node": r["from_node"], "msg_id": int(r["msg_id"], 16)}

    if type_name == "text":
        out = dict(b)
        if "reply_to" in b:
            out["reply_to"] = ints(b["reply_to"])
        return out
    if type_name == "event":
        # a seal-error case may spell an absent field as "" or 0 (spec 10); the oracle reports absent fields by omission
        return event_json(b)
    if type_name != "receipts":
        return dict(b)
    out = {"sent_at_ms": b["sent_at_ms"], "receipts": [ints(r) for r in b["receipts"]]}
    # the oracle reports `reads` only when there is an entry; a seal-error case may carry an empty list
    if b.get("reads"):
        out["reads"] = [ints(r) for r in b["reads"]]
    return out


def verify_envelope(doc):
    """Every hand-written expectation must match the oracle."""
    for c in doc["seal_open"]:
        key, nonce = bytes.fromhex(c["crew_key"]), bytes.fromhex(c["nonce"])
        assert oracle_seal_error(c["type"], json_body_to_ints(c["type"], c["body"]), nonce, c["from_node"]) is None, c["name"]
        got = oracle_open(key, c["from_node"], bytes.fromhex(c["envelope"]))
        assert got == (c["type"], int(c["msg_id"], 16), json_body_to_ints(c["type"], c["body"])), (c["name"], got)
    for c in doc["open_ok"]:
        got = oracle_open(bytes.fromhex(c["crew_key"]), c["from_node"], bytes.fromhex(c["envelope"]))
        assert got == (c["type"], int(c["msg_id"], 16), json_body_to_ints(c["type"], c["body"])), (c["name"], got)
    for c in doc["open_errors"]:
        got = oracle_open(bytes.fromhex(c["crew_key"]), c["from_node"], bytes.fromhex(c["envelope"]))
        assert got == c["expect_error"], (c["name"], got, c["expect_error"])
    for c in doc["seal_errors"]:
        got = oracle_seal_error(c["type"], json_body_to_ints(c["type"], c["body"]), bytes.fromhex(c["nonce"]), c["from_node"])
        assert got == c["expect_error"], (c["name"], got)
    verify_roster_from_node(doc)


# Spec 10 (Draft 9): every roster case is sealed and opened with from_node == node_num, so each roster error
# case isolates its own limit; only these cases carry the mismatch itself (or combine it with another fault).
ROSTER_MISMATCH_CASES = {
    "roster_node_num_not_from_node", "roster_node_num_differs_and_uid_65_bytes", "roster_node_num_differs_wins_over_empty_nonce",
    "body_roster_node_num_not_from_node", "body_roster_node_num_differs_and_uid_65_bytes_open",
    "body_roster_node_num_differs_and_invalid_utf8_uid_is_malformed", "body_roster_node_num_repeated_last_differs_from_from_node",
}


def verify_roster_from_node(doc):
    def check(name, node_num, from_node):
        assert (node_num == from_node) != (name in ROSTER_MISMATCH_CASES), (name, node_num, from_node)

    for sec in ("seal_open", "open_ok", "seal_errors"):
        for c in doc[sec]:
            if c["type"] == "roster_announce":
                check(c["name"], c["body"]["node_num"], c["from_node"])
    for c in doc["open_errors"]:
        key, env = bytes.fromhex(c["crew_key"]), bytes.fromhex(c["envelope"])
        try:
            fields = {f: v for f, w, v in o_fields(env)}
            if fields.get(2) != 3 or len(fields.get(4, b"")) != 12:
                continue
            pt = AESGCM(envelope_key(key)).decrypt(fields[4], fields[5], aad(1, 3, key_id(key), c["from_node"]))
        except Exception:
            continue  # not a roster envelope this crew and node can read; the mismatch is not what it tests
        node_num = 0
        try:
            for f, w, v in o_fields(pt):
                if f == 4 and w == 5:
                    node_num = struct.unpack("<I", v)[0]
        except Violation:
            pass  # the last node_num read before the violation is the one the case carries
        check(c["name"], node_num, c["from_node"])


def verify_qr(doc):
    for c in doc["decode_ok"]:
        got = oracle_qr(c["qr"])
        assert got == (bytes.fromhex(c["crew_key"]), int(c["key_id"], 16), c["crew_name"]), (c["name"], got)
    for c in doc["decode_errors"]:
        assert oracle_qr(c["qr"]) == c["expect_error"], (c["name"], oracle_qr(c["qr"]), c["expect_error"])
    for c in doc["encode"]:
        got = oracle_qr(c["qr"])
        assert got == (bytes.fromhex(c["crew_key"]), key_id(bytes.fromhex(c["crew_key"])), c["crew_name"]), c["name"]


def assert_unique_names(name, lists):
    seen = set()
    for lst in lists:
        for c in lst:
            assert c["name"] not in seen, (name, c["name"])
            seen.add(c["name"])


# ---------------------------------------------------------------- keys

K1 = bytes(range(32))
K2 = bytes(0xFF - i for i in range(32))
K3 = det("key3", 32)
K4 = bytes(32)  # all zero: legal, if silly
KEYS = [K1, K2, K3, K4]
# keyId == 0 (spec 2): found by search over b"festy-mesh/keyid0/test/." + 8-byte BE counter.
K0 = b"festy-mesh/keyid0/test/." + (4280099403).to_bytes(8, "big")
# keyIds with leading zero bytes, from the review: SHA-256 of b"proposal-crew-key-<n>".
KZ4 = hashlib.sha256(b"proposal-crew-key-88113").digest()  # keyId 00003fa3
KZ2 = hashlib.sha256(b"proposal-crew-key-121").digest()  # keyId 0040da74
assert key_id(K0) == 0 and key_id(KZ4) == 0x00003FA3 and key_id(KZ2) == 0x0040DA74


TS = 1_790_000_000_123  # 2026-09, 6-byte varint
TS_MAX = (1 << 42) - 1

NOW = 1_800_000_000_000

FN = 0x1234ABCD
KID1_LE = struct.pack("<I", key_id(K1))
TEXT_BODY = {"sent_at_ms": TS, "text": "adversarial"}
