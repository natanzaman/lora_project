#!/usr/bin/env python3
"""Generates spec/vectors/*.json straight from spec/PROTOCOL.md.

Deliberately independent of tools/ref_python/festy_mesh (and of the Swift code):
it uses `cryptography`'s own HKDF and AESGCM plus a minimal inline protobuf
writer, so a spec misreading in an implementation shows up as a vector mismatch
instead of being copied into the vectors. Deterministic: same output every run.

Run from the repo root:
  tools/ref_python/.venv/bin/python tools/vectors/generate.py [--out spec/vectors]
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

# ---------------------------------------------------------------- crew_key.json


def crew_case(name, k):
    psk, ek = channel_psk(k), envelope_key(k)
    assert len({k, psk, ek}) == 3, name
    return {
        "name": name,
        "crew_key": hx(k),
        "key_id": f"{key_id(k):08x}",
        "channel_psk": hx(psk),
        "envelope_key": hx(ek),
        "channel_name": f"fm{key_id(k):08x}",
    }


def gen_crew_key():
    cases = [crew_case(f"key{i}", k) for i, k in enumerate(KEYS, 1)]
    cases += [crew_case(f"random{i}", det(f"crewkey{i}", 32)) for i in range(5, 9)]
    cases.append(crew_case("key_id_zero", K0))
    cases.append(crew_case("key_id_two_leading_zero_bytes", KZ4))
    cases.append(crew_case("key_id_one_leading_zero_byte", KZ2))
    assert cases[-3]["channel_name"] == "fm00000000"
    return {"format": 1, "cases": cases}


# ---------------------------------------------------------------- envelope.json

TS = 1_790_000_000_123  # 2026-09, 6-byte varint
TS_MAX = (1 << 42) - 1


def mk_seal_open(name, key, from_node, type_name, body):
    nonce = det("nonce/" + name, 12)
    s = seal(key, from_node, type_name, body, nonce)
    msg_id = int.from_bytes(nonce[:8], "big")
    assert len(s["env"]) <= MAX_VALID_ENVELOPE, name
    return {
        "name": name,
        "crew_key": hx(key),
        "from_node": from_node,
        "nonce": hx(nonce),
        "type": type_name,
        "body": body_json(type_name, body),
        "msg_id": f"{msg_id:016x}",
        "body_plaintext": hx(s["pt"]),
        "aad": hx(s["aad"]),
        "ciphertext": hx(s["ct"]),
        "envelope": hx(s["env"]),
        "envelope_length": len(s["env"]),
    }


def R(from_node, msg_id):
    return {"from_node": from_node, "msg_id": msg_id}


def gen_seal_open():
    c = []
    T = lambda ts, text: {"sent_at_ms": ts, "text": text}
    c.append(mk_seal_open("text_hello", K1, 0x1234ABCD, "text", T(TS, "Hello, crew!")))
    c.append(mk_seal_open("text_one_char", K2, 1, "text", T(TS, "a")))
    c.append(mk_seal_open("text_ts_zero_omitted", K1, 7, "text", T(0, "no timestamp field on the wire")))
    c.append(mk_seal_open("text_ts_max", K3, 0xFFFFFFFF, "text", T(TS_MAX, "end of the 2^42 range")))
    c.append(mk_seal_open("text_ts_one", K3, 42, "text", T(1, "tiny timestamp, one byte varint")))
    c.append(mk_seal_open("text_unicode_mixed", K2, 0xDEADBEEF, "text", T(TS, "Café ☕ 你好 мир \U0001F389")))
    c.append(mk_seal_open("text_max_160_ascii", K1, 0x1234ABCD, "text", T(TS, ("0123456789" * 16))))
    c.append(mk_seal_open("text_max_160_two_byte", K2, 99, "text", T(TS, "é" * 80)))
    c.append(mk_seal_open("text_max_160_three_byte", K3, 99, "text", T(TS, "你" * 53 + "a")))
    c.append(mk_seal_open("text_max_160_four_byte", K4, 99, "text", T(TS, "\U0001F600" * 40)))
    for case in c[-4:]:
        assert len(case["body"]["text"].encode()) == MAX_TEXT_BYTES and case["envelope_length"] == MAX_VALID_ENVELOPE
    c.append(mk_seal_open("text_127_bytes_one_byte_len", K1, 5, "text", T(TS, "x" * 127)))
    c.append(mk_seal_open("text_128_bytes_two_byte_len", K1, 5, "text", T(TS, "y" * 128)))
    c.append(mk_seal_open("text_newline_tab", K1, 5, "text", T(TS, "line1\nline2\ttabbed")))

    c.append(mk_seal_open("receipts_one", K1, 0x0A0B0C0D, "receipts",
                          {"sent_at_ms": TS, "receipts": [R(0x11223344, 0x0102030405060708)]}))
    c.append(mk_seal_open("receipts_high_bit_msg_id", K2, 0x0A0B0C0D, "receipts",
                          {"sent_at_ms": TS, "receipts": [R(0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF), R(1, 0x8000000000000000)]}))
    c.append(mk_seal_open("receipts_zero_fields", K3, 3, "receipts",
                          {"sent_at_ms": TS, "receipts": [R(0, 0), R(0, 5), R(6, 0)]}))
    ten = [R(0x1000 + i, int.from_bytes(det(f"rid{i}", 8), "big")) for i in range(10)]
    c.append(mk_seal_open("receipts_max_10", K1, 0x0A0B0C0D, "receipts", {"sent_at_ms": TS_MAX, "receipts": ten}))
    c.append(mk_seal_open("receipts_ts_zero", K4, 0x0A0B0C0D, "receipts", {"sent_at_ms": 0, "receipts": ten[:3]}))

    c.append(mk_seal_open("roster_typical", K1, 0x1234ABCD, "roster_announce",
                          {"sent_at_ms": TS, "uid": "kT3xQ9mZpLw2YbN8sVd5cUeRfHa4", "display_name": "Ava", "node_num": 0x1234ABCD}))
    c.append(mk_seal_open("roster_max", K2, 0xFFFFFFFF, "roster_announce",
                          {"sent_at_ms": TS_MAX, "uid": "u" * 64, "display_name": "n" * 32, "node_num": 0xFFFFFFFF}))
    c.append(mk_seal_open("roster_unicode_name_32_bytes", K3, 8, "roster_announce",
                          {"sent_at_ms": TS, "uid": "uid-é", "display_name": "日本語の名前です" + "x" * 8, "node_num": 8}))
    assert len(("日本語の名前です" + "x" * 8).encode()) == 32
    c.append(mk_seal_open("roster_min", K4, 1, "roster_announce",
                          {"sent_at_ms": 0, "uid": "u", "display_name": "n", "node_num": 1}))
    return c


def err_case(name, key, from_node, env, code):
    return {"name": name, "crew_key": hx(key), "from_node": from_node, "envelope": hx(env), "expect_error": code}


def gen_open_errors():
    key, fn = K1, 0x1234ABCD
    kid = key_id(key)
    nonce = det("open_errors/nonce", 12)
    good = seal(key, fn, "text", {"sent_at_ms": TS, "text": "hello"}, nonce)
    env, ct = good["env"], good["ct"]
    E = []
    add = lambda n, e, code, k=key, f=fn: E.append(err_case(n, k, f, e, code))

    # malformed envelope structure
    add("truncated_inside_ciphertext", env[:-1], "malformed")
    add("truncated_inside_nonce", env[: env.index(f_ld(4, nonce)) + 5], "malformed")
    add("wire_type_mismatch_version_as_ld", f_ld(1, b"\x01") + env[2:], "malformed")
    add("wire_type_mismatch_ciphertext_as_varint", env_bytes(1, 1, kid, nonce) + f_varint(5, 7), "malformed")
    add("group_wire_type_unknown_field", env + bytes([(9 << 3) | 3]), "malformed")
    add("reserved_wire_type_6", env + bytes([(9 << 3) | 6, 0]), "malformed")
    add("field_number_zero", b"\x00\x00" + env, "malformed")
    add("varint_longer_than_10_bytes", b"\x08" + b"\x80" * 10 + b"\x00" + env[2:], "malformed")
    add("length_exceeds_input", env[:-len(ct) - 1] + varint(len(ct) + 50) + ct, "malformed")

    # absent / default fields fall through to normal checks
    add("empty_input", b"", "unsupportedVersion")
    add("version_absent", env_bytes(0, 1, kid, nonce, ct), "unsupportedVersion")
    add("version_2", env_bytes(2, 1, kid, nonce, ct), "unsupportedVersion")
    add("version_2_pow32_plus_1_not_truncated", f_varint(1, (1 << 32) + 1) + f_varint(2, 1) + f_fixed32(3, kid) + f_ld(4, nonce) + f_ld(5, ct), "unsupportedVersion")
    add("type_absent", env_bytes(1, 0, kid, nonce, ct), "unknownType")
    # Draft 9: type 4 is an event, so a text envelope with its type byte changed reaches GCM under an AAD of type 4
    add("type_4", env_bytes(1, 4, kid, nonce, ct), "authFailed")
    add("type_5", env_bytes(1, 5, kid, nonce, ct), "unknownType")
    add("type_4_key_id_mismatch_before_auth", env_bytes(1, 4, kid, nonce, ct), "keyIdMismatch", k=K2)
    add("type_4_ciphertext_16_bytes_too_short", env_bytes(1, 4, kid, nonce, bytes(16)), "ciphertextTooShort")
    add("type_pow32_plus_1_not_truncated", f_varint(1, 1) + f_varint(2, (1 << 32) + 1) + f_fixed32(3, kid) + f_ld(4, nonce) + f_ld(5, ct), "unknownType")
    add("nonce_absent", env_bytes(1, 1, kid, b"", ct), "badNonceLength")
    add("nonce_11_bytes", env_bytes(1, 1, kid, nonce[:11], ct), "badNonceLength")
    add("nonce_13_bytes", env_bytes(1, 1, kid, nonce + b"\x00", ct), "badNonceLength")
    add("key_id_different", env_bytes(1, 1, kid ^ 1, nonce, ct), "keyIdMismatch")
    add("key_id_absent", env_bytes(1, 1, 0, nonce, ct), "keyIdMismatch")
    add("ciphertext_absent", env_bytes(1, 1, kid, nonce, b""), "ciphertextTooShort")
    add("ciphertext_16_bytes", env_bytes(1, 1, kid, nonce, ct[:16]), "ciphertextTooShort")
    # 17 bytes is long enough to attempt GCM, so it fails authentication
    add("ciphertext_17_bytes_auth_fails", env_bytes(1, 1, kid, nonce, ct[:17]), "authFailed")

    # authentication failures
    def flip(b, i):
        return b[:i] + bytes([b[i] ^ 0x01]) + b[i + 1:]

    add("tag_last_byte_flipped", env_bytes(1, 1, kid, nonce, flip(ct, len(ct) - 1)), "authFailed")
    add("ciphertext_first_byte_flipped", env_bytes(1, 1, kid, nonce, flip(ct, 0)), "authFailed")
    add("nonce_byte_flipped", env_bytes(1, 1, kid, flip(nonce, 3), ct), "authFailed")
    add("type_header_changed_text_to_receipts", env_bytes(1, 2, kid, nonce, ct), "authFailed")
    add("wrong_from_node", env, "authFailed", f=fn ^ 0x100)
    add("wrong_from_node_zero", env, "authFailed", f=0)
    # another crew's key, with its key_id forged to match ours: only the GCM tag can reject it
    other = seal(K2, fn, "text", {"sent_at_ms": TS, "text": "hello"}, nonce)
    forged = env_bytes(1, 1, kid, nonce, other["ct"])
    add("wrong_key_forged_key_id", forged, "authFailed")
    add("wrong_key_honest_key_id", other["env"], "keyIdMismatch")

    # authenticated but bad bodies (roster bodies are sealed and opened with from_node == node_num, spec 10)
    def body_case(name, type_id, plaintext, code, f=fn):
        n_ = det(f"body/{name}", 12)
        e, _ = seal_raw_body(key, f, type_id, plaintext, n_)
        add(name, e, code, f=f)

    bad_utf8 = f_varint(1, TS) + f_ld(2, b"ok\xff\xfe")
    body_case("body_invalid_utf8_text", 1, bad_utf8, "malformedBody")
    body_case("body_invalid_utf8_uid", 3, f_varint(1, TS) + f_ld(2, b"\xc3\x28") + f_ld(3, b"n") + f_fixed32(4, 1), "malformedBody", f=1)
    body_case("body_truncated_text", 1, f_varint(1, TS) + tag(2, 2) + varint(10) + b"abc", "malformedBody")
    body_case("body_text_field_as_varint", 1, f_varint(1, TS) + f_varint(2, 5), "malformedBody")
    body_case("body_group_wire_type", 1, f_varint(1, TS) + f_ld(2, b"hi") + bytes([(9 << 3) | 3]), "malformedBody")
    body_case("body_timestamp_as_ld", 1, f_ld(1, b"\x01") + f_ld(2, b"hi"), "malformedBody")
    body_case("body_text_empty", 1, f_varint(1, TS), "invalidBody")
    body_case("body_text_empty_present", 1, f_varint(1, TS) + f_ld(2, b""), "invalidBody")
    body_case("body_text_161_bytes", 1, f_varint(1, TS) + f_ld(2, b"z" * (MAX_TEXT_BYTES + 1)), "invalidBody")
    body_case("body_ts_2pow42", 1, f_varint(1, 1 << 42) + f_ld(2, b"hi"), "invalidBody")
    body_case("body_ts_negative", 1, f_varint(1, (1 << 64) - 1) + f_ld(2, b"hi"), "invalidBody")
    body_case("body_receipts_zero_entries", 2, f_varint(1, TS), "invalidBody")
    body_case("body_receipts_11_entries", 2, f_varint(1, TS) + b"".join(f_ld(2, enc_receipt(R(i + 1, i + 1))) for i in range(11)), "invalidBody")
    body_case("body_roster_uid_empty", 3, f_varint(1, TS) + f_ld(3, b"n") + f_fixed32(4, 1), "invalidBody", f=1)
    body_case("body_roster_uid_65_bytes", 3, f_varint(1, TS) + f_ld(2, b"u" * 65) + f_ld(3, b"n") + f_fixed32(4, 1), "invalidBody", f=1)
    body_case("body_roster_name_empty", 3, f_varint(1, TS) + f_ld(2, b"u") + f_fixed32(4, 1), "invalidBody", f=1)
    body_case("body_roster_name_33_bytes", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n" * 33) + f_fixed32(4, 1), "invalidBody", f=1)
    # node_num 0 is sealed and opened with from_node 0 so the only fault is the node_num != 0 limit
    body_case("body_roster_node_num_zero", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n") + f_fixed32(4, 0), "invalidBody", f=0)
    body_case("body_roster_node_num_absent", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n"), "invalidBody", f=0)
    # empty plaintext: 16-byte ciphertext, too short before any GCM work
    e16, ct16 = seal_raw_body(key, fn, 1, b"", det("body/empty", 12))
    assert len(ct16) == 16
    add("body_empty_plaintext_is_ciphertext_too_short", e16, "ciphertextTooShort")
    return E


def gen_open_ok():
    """Receivers must accept any valid protobuf encoding (spec 3.2), not just canonical bytes."""
    key, fn = K1, 0x1234ABCD
    kid = key_id(key)
    out = []

    def case(name, env, type_name, msg_id, body, from_node=fn):
        out.append(
            {
                "name": name,
                "crew_key": hx(key),
                "from_node": from_node,
                "envelope": hx(env),
                "type": type_name,
                "msg_id": f"{msg_id:016x}",
                "body": body_json(type_name, body),
            }
        )

    nonce = det("open_ok/nonce", 12)
    msg_id = int.from_bytes(nonce[:8], "big")
    body = {"sent_at_ms": TS, "text": "tolerant reader"}
    s = seal(key, fn, "text", body, nonce)
    ct = s["ct"]
    a_type = TYPES["text"]
    case("canonical", s["env"], "text", msg_id, body)
    case("fields_reversed", f_ld(5, ct) + f_ld(4, nonce) + f_fixed32(3, kid) + f_varint(2, a_type) + f_varint(1, 1), "text", msg_id, body)
    case("fields_shuffled", f_fixed32(3, kid) + f_ld(5, ct) + f_varint(1, 1) + f_ld(4, nonce) + f_varint(2, a_type), "text", msg_id, body)
    case("non_minimal_varints_version_type", b"\x08\x81\x00" + b"\x10\x81\x80\x00" + f_fixed32(3, kid) + f_ld(4, nonce) + tag(5, 2) + varint(len(ct)) + ct, "text", msg_id, body)
    assert len(ct) < 128
    case("non_minimal_length_prefix", f_varint(1, 1) + f_varint(2, a_type) + f_fixed32(3, kid) + f_ld(4, nonce) + tag(5, 2) + bytes([len(ct) | 0x80, 0x00]) + ct, "text", msg_id, body)
    base = f_varint(1, 1) + f_varint(2, a_type) + f_fixed32(3, kid) + f_ld(4, nonce) + f_ld(5, ct)
    case("unknown_varint_field_appended", base + f_varint(15, 123456), "text", msg_id, body)
    case("unknown_fixed64_field_inserted", f_varint(1, 1) + f_fixed64(14, 0x0102030405060708) + f_varint(2, a_type) + f_fixed32(3, kid) + f_ld(4, nonce) + f_ld(5, ct), "text", msg_id, body)
    case("unknown_length_delimited_field", f_ld(9, b"future extension") + base, "text", msg_id, body)
    case("unknown_fixed32_field", base + f_fixed32(12, 0xCAFEBABE), "text", msg_id, body)
    case("unknown_field_number_over_15", base + f_varint(300, 1), "text", msg_id, body)
    case("duplicate_version_last_wins", f_varint(1, 9) + base, "text", msg_id, body)
    case("duplicate_nonce_last_wins", f_ld(4, bytes(12)) + base, "text", msg_id, body)

    # body-level tolerance: authenticated plaintext in non-canonical but valid encodings
    # (roster bodies are sealed and opened with from_node == node_num, spec 10)
    def body_case(name, type_name, plaintext, expected_body, n, from_node=fn):
        n_ = det(f"open_ok/{n}", 12)
        e, _ = seal_raw_body(key, from_node, TYPES[type_name], plaintext, n_)
        case(name, e, type_name, int.from_bytes(n_[:8], "big"), expected_body, from_node)

    tb = {"sent_at_ms": TS, "text": "hi"}
    body_case("body_fields_reversed", "text", f_ld(2, b"hi") + f_varint(1, TS), tb, "b1")
    body_case("body_unknown_field", "text", f_varint(1, TS) + f_ld(2, b"hi") + f_varint(9, 1) + f_fixed32(10, 5), tb, "b2")
    body_case("body_non_minimal_timestamp", "text", b"\x08" + (varint(TS)[:-1] + bytes([varint(TS)[-1] | 0x80]) + b"\x00") + f_ld(2, b"hi"), tb, "b3")
    body_case("body_duplicate_text_last_wins", "text", f_varint(1, TS) + f_ld(2, b"first") + f_ld(2, b"hi"), tb, "b4")
    body_case("body_timestamp_omitted_means_zero", "text", f_ld(2, b"hi"), {"sent_at_ms": 0, "text": "hi"}, "b5")
    rb = {"sent_at_ms": TS, "receipts": [R(5, 6), R(7, 8)]}
    body_case("body_receipts_non_canonical_entry_order_inside", "receipts",
              f_varint(1, TS) + f_ld(2, f_fixed64(2, 6) + f_fixed32(1, 5)) + f_ld(2, f_fixed32(1, 7) + f_fixed64(2, 8)), rb, "b6")
    body_case("body_receipts_unknown_field_in_entry", "receipts",
              f_varint(1, TS) + f_ld(2, f_fixed32(1, 5) + f_fixed64(2, 6) + f_varint(9, 1)) + f_ld(2, f_fixed32(1, 7) + f_fixed64(2, 8)), rb, "b7")
    body_case("body_receipts_zero_entry_empty_message", "receipts",
              f_varint(1, TS) + f_ld(2, b""), {"sent_at_ms": TS, "receipts": [R(0, 0)]}, "b8")
    body_case("body_roster_fields_shuffled", "roster_announce",
              f_fixed32(4, 9) + f_ld(3, b"Zoe") + f_varint(1, TS) + f_ld(2, b"uid-zoe"),
              {"sent_at_ms": TS, "uid": "uid-zoe", "display_name": "Zoe", "node_num": 9}, "b9", from_node=9)
    # "known" is per message (section 3.2 rule 5): roster's field number 4 is unknown in a TextBody
    # (3 was used until Draft 8, when TextBody gained reply_to = 3)
    body_case("body_text_roster_field_numbers_are_unknown", "text",
              f_varint(1, TS) + f_ld(2, b"hi") + f_ld(4, b"\xff") + f_varint(4, 5), tb, "b10")
    body_case("body_receipts_text_field_number_in_entry_is_unknown", "receipts",
              f_varint(1, TS) + f_ld(2, f_fixed32(1, 5) + f_fixed64(2, 6) + f_ld(3, b"\xff")) + f_ld(2, f_fixed32(1, 7) + f_fixed64(2, 8)), rb, "b11")
    return out


def gen_seal_errors():
    key, fn = K1, 0x1234ABCD
    nonce = det("seal_errors/nonce", 12)
    out = []

    def add(name, type_name, body, code, n=None, f=fn):
        out.append(
            {
                "name": name,
                "crew_key": hx(key),
                "from_node": f,
                "nonce": hx(nonce if n is None else n),
                "type": type_name,
                "body": body_json(type_name, body),
                "expect_error": code,
            }
        )

    T = lambda text, ts=TS: {"sent_at_ms": ts, "text": text}
    add("text_empty", "text", T(""), "invalidBody")
    add("text_161_bytes", "text", T("a" * (MAX_TEXT_BYTES + 1)), "invalidBody")
    add("text_180_bytes_draft3_cap", "text", T("a" * 180), "invalidBody")
    add("text_91_two_byte_chars_182_bytes", "text", T("é" * 91), "invalidBody")
    add("text_46_emoji_184_bytes", "text", T("\U0001F600" * 46), "invalidBody")
    add("text_negative_timestamp", "text", T("hi", -1), "invalidBody")
    add("text_timestamp_2pow42", "text", T("hi", 1 << 42), "invalidBody")
    add("receipts_empty_list", "receipts", {"sent_at_ms": TS, "receipts": []}, "invalidBody")
    add("receipts_11_entries", "receipts", {"sent_at_ms": TS, "receipts": [R(i + 1, i + 1) for i in range(11)]}, "invalidBody")
    # roster cases seal with from_node == node_num (spec 10, Draft 9) so each isolates its own limit
    add("roster_uid_empty", "roster_announce", {"sent_at_ms": TS, "uid": "", "display_name": "n", "node_num": 1}, "invalidBody", f=1)
    add("roster_uid_65_bytes", "roster_announce", {"sent_at_ms": TS, "uid": "u" * 65, "display_name": "n", "node_num": 1}, "invalidBody", f=1)
    add("roster_name_empty", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "", "node_num": 1}, "invalidBody", f=1)
    add("roster_name_33_bytes", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "n" * 33, "node_num": 1}, "invalidBody", f=1)
    add("roster_node_num_zero", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 0}, "invalidBody", f=0)
    add("seal_nonce_11_bytes", "text", T("hello"), "badNonceLength", nonce[:11])
    add("seal_nonce_13_bytes", "text", T("hello"), "badNonceLength", nonce + b"\x00")
    add("seal_nonce_empty", "text", T("hello"), "badNonceLength", b"")
    add("invalid_body_wins_over_bad_nonce", "text", T(""), "invalidBody", nonce[:11])
    return out


def gen_envelope():
    doc = {
        "format": 1,
        "seal_open": gen_seal_open(),
        "open_ok": gen_open_ok(),
        "open_errors": gen_open_errors(),
        "seal_errors": gen_seal_errors(),
    }
    add_review_envelope(doc)
    add_draft2_envelope(doc)
    add_chat_ui_envelope(doc)
    add_draft9_envelope(doc)
    assert_unique_names("envelope", [doc[k] for k in ("seal_open", "open_ok", "open_errors", "seal_errors")])
    verify_envelope(doc)
    return doc


# ---------------------------------------------------------------- qr.json

UNRESERVED = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")


def pct(name: str) -> str:
    return "".join(chr(b) if b in UNRESERVED else f"%{b:02X}" for b in name.encode())


def b64url(b: bytes) -> str:
    import base64

    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def qr(key, name, order=("v", "id", "k", "n")):
    vals = {"v": "1", "id": f"{key_id(key):08x}", "k": b64url(key), "n": pct(name)}
    return "festymesh://join?" + "&".join(f"{p}={vals[p]}" for p in order)


def gen_qr():
    names = [
        ("simple", K1, "Festy Crew"),
        ("one_char", K2, "A"),
        ("unicode", K3, "Café ☕ 日本"),
        ("reserved_chars", K1, "a+b%c&d=e#f/g?h"),
        ("tilde_dot_dash_underscore", K2, "keep-._~ok"),
        ("exactly_32_bytes", K3, "x" * 32),
        ("exactly_32_bytes_multibyte", K4, "é" * 16),
        ("emoji", K1, "\U0001F389 party"),
        ("all_zero_key", K4, "Zero"),
    ]
    encode, decode_ok = [], []
    for n, k, nm in names:
        s = qr(k, nm)
        encode.append({"name": n, "crew_key": hx(k), "crew_name": nm, "qr": s})
        decode_ok.append({"name": "decode_" + n, "qr": s, "crew_key": hx(k), "key_id": f"{key_id(k):08x}", "crew_name": nm})

    k, nm = K1, "Crew"
    base = qr(k, nm)
    kid = f"{key_id(k):08x}"
    ok = lambda n, s, name=nm, key=k: decode_ok.append({"name": n, "qr": s, "crew_key": hx(key), "key_id": f"{key_id(key):08x}", "crew_name": name})
    ok("params_reordered", qr(k, nm, ("n", "k", "id", "v")))
    ok("uppercase_key_id", base.replace(f"id={kid}", f"id={kid.upper()}"))
    ok("unknown_extra_param_ignored", base + "&x=1")
    ok("unknown_extra_param_first", base.replace("?", "?utm=zz&", 1))
    s = qr(K3, "é")
    decode_ok.append({"name": "lowercase_percent_escapes", "qr": s.replace("%C3%A9", "%c3%a9"), "crew_key": hx(K3), "key_id": f"{key_id(K3):08x}", "crew_name": "é"})
    ok("plus_is_literal_plus", base.replace("n=Crew", "n=a+b"), "a+b")
    ok("raw_space_in_name", base.replace("n=Crew", "n=my crew"), "my crew")
    ok("raw_non_ascii_in_name", base.replace("n=Crew", "n=Café"), "Café")
    ok("raw_slash_in_name", base.replace("n=Crew", "n=a/b"), "a/b")
    ok("c1_control_allowed", base.replace("n=Crew", "n=a%C2%85b"), "a\u0085b")
    # last base64url char with non-zero unused low bits decodes to the same key
    last = base[base.index("&k=") + 3 : base.index("&n=")][-1]
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    idx = alphabet.index(last)
    alt = alphabet[idx | 0x3] if (idx & 0x3) == 0 else None
    if alt:
        ok("k_nonzero_trailing_bits_accepted", base.replace(f"&k={b64url(k)}", f"&k={b64url(k)[:-1]}{alt}"))

    E = []
    e = lambda n, s, code: E.append({"name": n, "qr": s, "expect_error": code})
    kb = b64url(k)
    # scheme
    e("scheme_http", base.replace("festymesh", "https"), "badScheme")
    e("scheme_uppercase", base.replace("festymesh", "FESTYMESH"), "badScheme")
    e("host_other", base.replace("//join?", "//invite?"), "badScheme")
    e("leading_space", " " + base, "badScheme")
    e("no_question_mark", "festymesh://join", "badScheme")
    e("empty_string", "", "badScheme")
    e("path_after_join", base.replace("//join?", "//join/?"), "badScheme")
    # structure
    e("fragment", base + "#frag", "malformed")
    e("empty_query", "festymesh://join?", "malformed")
    e("trailing_ampersand", base + "&", "malformed")
    e("leading_ampersand", base.replace("?", "?&", 1), "malformed")
    e("item_without_equals", base + "&flag", "malformed")
    e("empty_param_name", base + "&=1", "malformed")
    e("duplicate_known_param", base + "&v=1", "malformed")
    e("duplicate_unknown_param", base + "&x=1&x=2", "malformed")
    e("fragment_beats_missing_field", "festymesh://join?v=1#x", "malformed")
    # missing
    for p in ("v", "id", "k", "n"):
        parts = [x for x in base[len("festymesh://join?"):].split("&") if not x.startswith(p + "=")]
        e(f"missing_{p}", "festymesh://join?" + "&".join(parts), "missingField")
    e("missing_n_beats_bad_k", f"festymesh://join?v=1&id={kid}&k=short", "missingField")
    # version
    e("version_2", base.replace("v=1", "v=2"), "unsupportedVersion")
    e("version_leading_zero", base.replace("v=1", "v=01"), "unsupportedVersion")
    e("version_empty", base.replace("v=1", "v="), "unsupportedVersion")
    e("version_percent_encoded_not_decoded", base.replace("v=1", "v=%31"), "unsupportedVersion")
    e("version_beats_bad_key", base.replace("v=1", "v=2").replace(kb, "short"), "unsupportedVersion")
    # key
    # a raw '=' inside a value fails the split step (spec 8), before any key check
    e("key_padded", base.replace(f"k={kb}", f"k={kb}="), "malformed")
    e("key_standard_alphabet_plus", base.replace(f"k={kb}", f"k={'+' + kb[1:]}"), "badKey")
    e("key_standard_alphabet_slash", base.replace(f"k={kb}", f"k={'/' + kb[1:]}"), "badKey")
    e("key_42_chars", base.replace(f"k={kb}", f"k={kb[:-1]}"), "badKey")
    e("key_44_chars", base.replace(f"k={kb}", f"k={kb}A"), "badKey")
    e("key_empty", base.replace(f"k={kb}", "k="), "badKey")
    e("key_invalid_char", base.replace(f"k={kb}", f"k={'!' + kb[1:]}"), "badKey")
    e("key_31_bytes", base.replace(f"k={kb}", f"k={b64url(k[:31])}"), "badKey")
    e("key_33_bytes", base.replace(f"k={kb}", f"k={b64url(k + b'x')}"), "badKey")
    e("bad_key_beats_bad_id", base.replace(f"k={kb}", "k=short").replace(f"id={kid}", "id=zz"), "badKey")
    # id
    e("id_wrong", base.replace(f"id={kid}", f"id={int(kid, 16) ^ 1:08x}"), "keyIdMismatch")
    e("id_7_digits", base.replace(f"id={kid}", f"id={kid[:-1]}"), "malformed")
    e("id_9_digits", base.replace(f"id={kid}", f"id={kid}0"), "malformed")
    e("id_not_hex", base.replace(f"id={kid}", "id=zzzzzzzz"), "malformed")
    e("id_empty", base.replace(f"id={kid}", "id="), "malformed")
    e("id_beats_bad_name", base.replace(f"id={kid}", f"id={int(kid, 16) ^ 1:08x}").replace("n=Crew", "n="), "keyIdMismatch")
    # name
    e("name_empty", base.replace("n=Crew", "n="), "badName")
    e("name_33_bytes", base.replace("n=Crew", "n=" + "x" * 33), "badName")
    e("name_17_two_byte_chars_34_bytes", base.replace("n=Crew", "n=" + pct("é" * 17)), "badName")
    e("name_nul", base.replace("n=Crew", "n=a%00b"), "badName")
    e("name_unit_separator", base.replace("n=Crew", "n=a%1Fb"), "badName")
    e("name_delete", base.replace("n=Crew", "n=a%7Fb"), "badName")
    e("name_newline", base.replace("n=Crew", "n=a%0Ab"), "badName")
    e("name_bad_escape_zz", base.replace("n=Crew", "n=a%zzb"), "badName")
    e("name_truncated_escape", base.replace("n=Crew", "n=abc%4"), "badName")
    e("name_lone_percent_end", base.replace("n=Crew", "n=abc%"), "badName")
    e("name_invalid_utf8_ff", base.replace("n=Crew", "n=a%FFb"), "badName")
    e("name_invalid_utf8_truncated_sequence", base.replace("n=Crew", "n=a%C3"), "badName")
    e("name_overlong_encoding", base.replace("n=Crew", "n=%C0%AF"), "badName")
    doc = {"format": 1, "encode": encode, "decode_ok": decode_ok, "decode_errors": E}
    add_review_qr(doc)
    add_draft2_qr(doc)
    assert_unique_names("qr", [doc[k] for k in ("encode", "decode_ok", "decode_errors")])
    verify_qr(doc)
    return doc


# ---------------------------------------------------------------- replay.json

NOW = 1_800_000_000_000


class Model:
    """Straight transcription of spec section 9, used only to cross-check my hand-written expectations."""

    def __init__(self, capacity):
        self.cap, self.entries, self.seq = capacity, {}, 0

    def check(self, from_node, msg_id, sent, now):
        for k in [k for k, (s, _) in self.entries.items() if s < now - MAX_AGE_MS]:
            del self.entries[k]
        if sent < now - MAX_AGE_MS:
            return "stale"
        if sent > now + MAX_FUTURE_MS:
            return "future"
        if (from_node, msg_id) in self.entries:
            return "duplicate"
        self.seq += 1
        self.entries[(from_node, msg_id)] = (sent, self.seq)
        while len(self.entries) > self.cap:
            victim = min(self.entries, key=lambda k: self.entries[k])
            del self.entries[victim]
        return "accept"


def gen_replay():
    scenarios = []

    def scenario(name, capacity, steps):
        """steps: (now, from_node, msg_id, sent, expect, expect_size), expectations written by hand."""
        m = Model(capacity)
        out = []
        for i, (now, fn, mid, sent, expect, size) in enumerate(steps):
            got = m.check(fn, mid, sent, now)
            assert got == expect, (name, i, got, expect)
            assert len(m.entries) == size, (name, i, len(m.entries), size)
            out.append({"now_ms": now, "from_node": fn, "msg_id": f"{mid:016x}", "sent_at_ms": sent, "expect": expect, "expect_size": size})
        scenarios.append({"name": name, "capacity": capacity, "steps": out})

    scenario("basic_accept_then_duplicate", 4096, [
        (NOW, 1, 100, NOW, "accept", 1),
        (NOW + 5, 1, 100, NOW, "duplicate", 1),
        (NOW + 6, 2, 100, NOW, "accept", 2),          # same msg_id, other sender
        (NOW + 7, 1, 101, NOW, "accept", 3),
        (NOW + 8, 1, 101, NOW + 3, "duplicate", 3),   # sent_at differs but identity is (from, msg_id)
        (NOW + 9, 2, 100, NOW, "duplicate", 3),
    ])
    scenario("freshness_boundaries", 4096, [
        (NOW, 1, 1, NOW - MAX_AGE_MS, "accept", 1),
        (NOW, 1, 2, NOW - MAX_AGE_MS - 1, "stale", 1),
        (NOW, 1, 3, NOW + MAX_FUTURE_MS, "accept", 2),
        (NOW, 1, 4, NOW + MAX_FUTURE_MS + 1, "future", 2),
        (NOW, 1, 5, 0, "stale", 2),
        (NOW, 1, 6, 1 << 30, "stale", 2),
    ])
    scenario("rejected_messages_are_not_remembered", 4096, [
        (NOW, 1, 7, NOW + MAX_FUTURE_MS + 1, "future", 0),
        (NOW + MAX_FUTURE_MS + 1, 1, 7, NOW + MAX_FUTURE_MS + 1, "accept", 1),  # now caught up: fine
    ])
    scenario("entries_expire_after_max_age", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + 1000, 1, 2, NOW + 1000, "accept", 2),
        (NOW + MAX_AGE_MS, 1, 1, NOW, "duplicate", 2),          # exactly max age: still remembered
        (NOW + MAX_AGE_MS + 1, 1, 1, NOW + MAX_AGE_MS + 1, "accept", 2),  # first entry expired, id reusable
        (NOW + MAX_AGE_MS + 1001, 1, 2, NOW + MAX_AGE_MS + 1001, "accept", 2),
    ])
    scenario("step1_runs_even_when_call_is_stale", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + MAX_AGE_MS + 1, 9, 9, NOW, "stale", 0),  # expiry happened, stale verdict, nothing stored
    ])
    scenario("step1_runs_even_when_call_is_future", 4096, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW + MAX_AGE_MS + 1, 9, 9, NOW + MAX_AGE_MS + 1 + MAX_FUTURE_MS + 1, "future", 0),
    ])
    scenario("capacity_evicts_smallest_sent_at", 2, [
        (NOW, 1, 1, NOW - 300, "accept", 1),
        (NOW, 1, 2, NOW - 200, "accept", 2),
        (NOW, 1, 3, NOW - 100, "accept", 2),   # evicts msg 1 (oldest sent_at)
        (NOW, 1, 2, NOW - 200, "duplicate", 2),
        (NOW, 1, 3, NOW - 100, "duplicate", 2),
        (NOW, 1, 1, NOW - 300, "accept", 2),   # forgotten; inserted then evicted again as the oldest
        (NOW, 1, 1, NOW - 300, "accept", 2),   # still forgotten
    ])
    scenario("capacity_ties_evict_oldest_insertion", 2, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW, 1, 2, NOW, "accept", 2),
        (NOW, 1, 3, NOW, "accept", 2),   # evicts 1 (same sent_at, earliest insertion)
        (NOW, 1, 2, NOW, "duplicate", 2),
        (NOW, 1, 3, NOW, "duplicate", 2),
        (NOW, 1, 1, NOW, "accept", 2),   # evicts 2 (earliest insertion among 2,3,1)
        (NOW, 1, 2, NOW, "accept", 2),   # evicts 3
        (NOW, 1, 1, NOW, "duplicate", 2),
    ])
    scenario("capacity_one", 1, [
        (NOW, 1, 1, NOW, "accept", 1),
        (NOW, 1, 1, NOW, "duplicate", 1),
        (NOW, 1, 2, NOW + 10, "accept", 1),   # newer wins the slot; 1 evicted
        (NOW, 1, 1, NOW, "accept", 1),        # 1 is older: inserted then evicted, 2 stays
        (NOW, 1, 2, NOW + 10, "duplicate", 1),
    ])
    scenario("extreme_ids", 4096, [
        (NOW, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, NOW, "accept", 1),
        (NOW, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF, NOW, "duplicate", 1),
        (NOW, 0, 0, NOW, "accept", 2),
        (NOW, 0, 0, NOW, "duplicate", 2),
        (NOW, 0, 0x8000000000000000, NOW, "accept", 3),
    ])
    add_review_replay(scenario)
    assert_unique_names("replay", [scenarios])
    return {"format": 1, "max_age_ms": MAX_AGE_MS, "max_future_ms": MAX_FUTURE_MS, "scenarios": scenarios}


# ---------------------------------------------------------------- review cases and Draft 2
# Cases adopted from the spec-conformance review (tools/validation_proposals/, names
# without the "proposal-" prefix) and cases pinning the Draft 2 decisions. Bytes are
# built here with this file's primitives; every expectation is written by hand from
# the spec and then checked against the oracle above.

FN = 0x1234ABCD
KID1_LE = struct.pack("<I", key_id(K1))
TEXT_BODY = {"sent_at_ms": TS, "text": "adversarial"}


def rv_nonce(name):
    return det("review-nonce/" + name, 12)


def fv(v):
    return f_varint(1, v)


def ft(t):
    return f_varint(2, t)


def fk(le):
    return tag(3, 5) + le


def fnc(n):
    return f_ld(4, n)


def fct(c):
    return f_ld(5, c)


def sealed_ct(name, type_id=1, pt=None, key=K1, from_node=FN, aad_override=None):
    """(nonce, ciphertext) for plaintext `pt` sealed honestly, or under an overridden AAD."""
    n = rv_nonce(name)
    if pt is None:
        pt = enc_text(TEXT_BODY)
    a = aad_override if aad_override is not None else aad(1, type_id, key_id(key), from_node)
    return n, AESGCM(envelope_key(key)).encrypt(n, pt, a)


class Collector:
    def __init__(self, doc):
        self.doc = doc

    def seal_open(self, name, key, from_node, type_name, body):
        c = mk_seal_open(name, key, from_node, type_name, body)
        self.doc["seal_open"].append(c)
        return c

    def ok(self, name, env, type_name, body, nonce, key=K1, from_node=FN):
        self.doc["open_ok"].append({"name": name, "crew_key": hx(key), "from_node": from_node, "envelope": hx(env),
                                    "type": type_name, "msg_id": f"{int.from_bytes(nonce[:8], 'big'):016x}",
                                    "body": body_json(type_name, body)})

    def body_ok(self, name, type_name, pt, body, key=K1, from_node=FN, env_suffix=b""):
        t = TYPES[type_name]
        n, ct = sealed_ct(name, type_id=t, pt=pt, key=key, from_node=from_node)
        kid = key_id(key)
        env = fv(1) + ft(t) + (fk(struct.pack("<I", kid)) if kid else b"") + fnc(n) + fct(ct) + env_suffix
        self.ok(name, env, type_name, body, n, key=key, from_node=from_node)

    def err(self, name, env, code, key=K1, from_node=FN):
        self.doc["open_errors"].append(err_case(name, key, from_node, env, code))

    def body_err(self, name, type_name, pt, code, from_node_seal=None, from_node=FN, open_key=K1):
        """Sealed under K1 and `from_node_seal` (default: `from_node`), opened with `open_key` and `from_node`."""
        t = TYPES[type_name]
        n, ct = sealed_ct(name, type_id=t, pt=pt, from_node=from_node if from_node_seal is None else from_node_seal)
        self.err(name, fv(1) + ft(t) + fk(KID1_LE) + fnc(n) + fct(ct), code, key=open_key, from_node=from_node)

    def seal_err(self, name, type_name, body, code, nonce=None, key=K1, from_node=FN):
        self.doc["seal_errors"].append({"name": name, "crew_key": hx(key), "from_node": from_node,
                                        "nonce": hx(rv_nonce(name) if nonce is None else nonce),
                                        "type": type_name, "body": body_json(type_name, body),
                                        "expect_error": code})


def add_review_envelope(doc):
    c = Collector(doc)
    T = lambda text, ts=TS: {"sent_at_ms": ts, "text": text}

    # seal_open
    chk = {}
    chk[212] = c.seal_open("text_160_bytes_ending_in_two_byte_char", K1, FN, "text", T("a" * 158 + "\u00e9"))
    c.seal_open("text_nul_bom_noncharacter_kept", K1, FN, "text", T("a\u0000\ufeff\uffff\U0010ffff"))
    c.seal_open("text_nfd_not_normalised", K1, FN, "text", T("Cafe\u0301"))
    c.seal_open("text_c0_controls_allowed_in_text", K1, FN, "text", T("\u0001\u001b[0m\u007f"))
    # Draft 9: sealed with from_node == node_num (spec 7 step 1); the plaintext is unchanged from Draft 8
    c.seal_open("roster_uid_64_and_name_32_bytes_multibyte", K1, 0x80000000, "roster_announce",
                {"sent_at_ms": TS, "uid": "\u00e9" * 32, "display_name": "\u65e5" * 10 + "xy", "node_num": 0x80000000})
    c.seal_open("receipts_ten_empty_entries", K1, FN, "receipts", {"sent_at_ms": TS, "receipts": [R(0, 0)] * 10})
    z4 = c.seal_open("key_id_with_two_leading_zero_bytes", KZ4, FN, "text", T("zero-padded key id"))
    c.seal_open("key_id_with_one_leading_zero_byte", KZ2, FN, "text", T("zero-padded key id"))
    c.seal_open("text_ts_2pow42_minus_1_max_text_212", K1, 0xFFFFFFFF, "text", T("\U0001F600" * 40, TS_MAX))
    c127 = c.seal_open("ciphertext_127_bytes_one_byte_length", K1, FN, "text", T("c" * 102))
    c128 = c.seal_open("ciphertext_128_bytes_two_byte_length", K1, FN, "text", T("c" * 103))
    assert chk[212]["envelope_length"] == MAX_VALID_ENVELOPE
    assert "1da33f0000" in z4["envelope"]
    assert c127["envelope_length"] == 152 and len(c127["ciphertext"]) // 2 == 127 and "2a7f" in c127["envelope"]
    assert c128["envelope_length"] == 154 and len(c128["ciphertext"]) // 2 == 128 and "2a8001" in c128["envelope"]

    # seal_errors
    c.seal_err("text_161_bytes_two_byte_char_straddles_limit", "text", T("a" * 159 + "\u00e9"), "invalidBody")
    c.seal_err("text_161_bytes_four_byte_char_straddles_limit", "text", T("a" * 157 + "\U0001F600"), "invalidBody")
    # roster seal errors use from_node == node_num (spec 10, Draft 9) so each isolates its own limit
    c.seal_err("roster_uid_65_bytes_multibyte", "roster_announce",
               {"sent_at_ms": TS, "uid": "\u00e9" * 32 + "x", "display_name": "n", "node_num": 1}, "invalidBody", from_node=1)
    c.seal_err("roster_name_33_bytes_multibyte", "roster_announce",
               {"sent_at_ms": TS, "uid": "u", "display_name": "x" * 31 + "\u00e9", "node_num": 1}, "invalidBody", from_node=1)
    c.seal_err("receipts_eleven_empty_entries", "receipts", {"sent_at_ms": TS, "receipts": [R(0, 0)] * 11}, "invalidBody")
    c.seal_err("roster_ts_negative", "roster_announce",
               {"sent_at_ms": -1, "uid": "u", "display_name": "n", "node_num": 1}, "invalidBody", from_node=1)
    c.seal_err("receipts_ts_2pow42", "receipts", {"sent_at_ms": 1 << 42, "receipts": [R(1, 1)]}, "invalidBody")
    c.seal_err("invalid_roster_wins_over_empty_nonce", "roster_announce",
               {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 0}, "invalidBody", nonce=b"", from_node=0)
    c.seal_err("seal_nonce_16_bytes", "text", TEXT_BODY, "badNonceLength", nonce=bytes(range(16)))

    # open_ok, envelope level
    NB, CB = sealed_ct("env_base")
    CANON = fv(1) + ft(1) + fk(KID1_LE) + fnc(NB) + fct(CB)
    c.ok("review_canonical_base", CANON, "text", TEXT_BODY, NB)
    n, ct = sealed_ct("ten_byte_varints")
    c.ok("ten_byte_varints_for_version_and_type",
         tag(1, 0) + vpad(1, 10) + tag(2, 0) + vpad(1, 10) + fk(KID1_LE) + fnc(n) + fct(ct), "text", TEXT_BODY, n)
    n, ct = sealed_ct("non_minimal_tags")
    c.ok("non_minimal_tag_varints",
         vpad(0x08, 2) + varint(1) + vpad(0x10, 3) + varint(1) + vpad(0x1D, 5) + KID1_LE + vpad(0x22, 2) + varint(12) + n
         + vpad(0x2A, 10) + varint(len(ct)) + ct, "text", TEXT_BODY, n)
    n, ct = sealed_ct("dup_type")
    c.ok("duplicate_type_last_wins_first_invalid", ft(4) + fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct), "text", TEXT_BODY, n)
    n, ct = sealed_ct("dup_key_id")
    c.ok("duplicate_key_id_last_wins_first_wrong",
         fv(1) + ft(1) + fk(bytes(4)) + fk(KID1_LE) + fnc(n) + fct(ct), "text", TEXT_BODY, n)
    n, ct = sealed_ct("dup_ct")
    c.ok("duplicate_ciphertext_last_wins_first_short",
         fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(b"\x01\x02") + fct(ct), "text", TEXT_BODY, n)
    n, ct = sealed_ct("unknown_max_field")
    c.ok("unknown_field_number_max_2pow29_minus_1",
         fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct) + varint(((1 << 29) - 1) << 3) + varint(7), "text", TEXT_BODY, n)
    n, ct = sealed_ct("unknown_u64max")
    c.ok("unknown_varint_value_2pow64_minus_1",
         fv(1) + ft(1) + tag(15, 0) + varint((1 << 64) - 1) + fk(KID1_LE) + fnc(n) + fct(ct), "text", TEXT_BODY, n)
    n, ct = sealed_ct("unknown_ld_bytes")
    c.ok("unknown_ld_field_with_invalid_utf8_and_zero_length",
         fv(1) + ft(1) + f_ld(6, b"\xff\xfe\xc0") + f_ld(7, b"") + fk(KID1_LE) + fnc(n) + fct(ct), "text", TEXT_BODY, n)
    # Open enforces no size limit of section 6: valid bodies padded with an unknown field.
    big_body = {"sent_at_ms": TS_MAX, "text": "z" * MAX_TEXT_BYTES}
    n, ct = sealed_ct("over_233", pt=enc_text(big_body))
    env = fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct)
    assert len(env) == MAX_VALID_ENVELOPE
    env_big = env + f_ld(15, bytes(30))
    assert len(env_big) == 244
    c.ok("envelope_244_bytes_open_does_not_enforce_size_limits", env_big, "text", big_body, n)
    for total in (214, 219, 220, 231, 232, 233, 234):
        n2, ct2 = sealed_ct(f"exact_{total}", pt=enc_text(big_body))
        e2 = fv(1) + ft(1) + fk(KID1_LE) + fnc(n2) + fct(ct2)
        padded = e2 + f_ld(15, bytes(total - len(e2) - 2))
        assert len(padded) == total
        c.ok(f"envelope_exactly_{total}_bytes", padded, "text", big_body, n2)
    n212, ct = sealed_ct("exact_212", pt=enc_text(big_body))
    e212 = fv(1) + ft(1) + fk(KID1_LE) + fnc(n212) + fct(ct)
    assert len(e212) == MAX_VALID_ENVELOPE

    # open_ok, body level
    hi = {"sent_at_ms": TS, "text": "hi"}
    c.body_ok("body_unknown_ld_field_with_invalid_utf8", "text", fv(TS) + f_ld(2, b"hi") + f_ld(4, b"\xff\xfe"), hi)
    c.body_ok("body_unknown_fixed64_field", "text", fv(TS) + tag(5, 1) + bytes(8) + f_ld(2, b"hi"), hi)
    # roster bytes without display_name: its field 3 is reply_to in a TextBody since Draft 8
    c.body_ok("body_roster_bytes_under_text_type", "text",
              fv(TS) + f_ld(2, b"uid-1") + f_fixed32(4, 7),
              {"sent_at_ms": TS, "text": "uid-1"})
    c.body_ok("body_receipts_sent_at_between_entries", "receipts",
              f_ld(2, tag(1, 5) + struct.pack("<I", 5)) + fv(TS) + f_ld(2, tag(2, 1) + struct.pack("<Q", 9)),
              {"sent_at_ms": TS, "receipts": [R(5, 0), R(0, 9)]})
    c.body_ok("body_duplicate_ts_last_wins_first_out_of_range", "text", fv(1 << 42) + f_ld(2, b"hi") + fv(TS), hi)
    # roster bodies are opened with from_node == the node_num they carry (spec 10, Draft 9)
    c.body_ok("body_duplicate_node_num_last_wins_first_zero", "roster_announce",
              fv(TS) + f_ld(2, b"u") + f_ld(3, b"n") + tag(4, 5) + bytes(4) + tag(4, 5) + struct.pack("<I", 5),
              {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 5}, from_node=5)
    c.body_ok("body_ts_ten_byte_non_minimal", "text", tag(1, 0) + vpad(TS, 10) + f_ld(2, b"hi"), hi)
    c.body_ok("body_explicit_zero_defaults", "roster_announce",
              fv(0) + f_ld(2, b"u") + f_ld(3, b"n") + tag(4, 5) + struct.pack("<I", 1),
              {"sent_at_ms": 0, "uid": "u", "display_name": "n", "node_num": 1}, from_node=1)
    c.body_ok("body_receipt_explicit_zero_fields", "receipts",
              fv(TS) + f_ld(2, tag(1, 5) + bytes(4) + tag(2, 1) + bytes(8)), {"sent_at_ms": TS, "receipts": [R(0, 0)]})
    c.body_ok("body_text_160_bytes_plus_unknown_padding", "text",
              fv(TS) + f_ld(2, b"q" * MAX_TEXT_BYTES) + f_ld(9, bytes(20)), {"sent_at_ms": TS, "text": "q" * MAX_TEXT_BYTES})

    # open_errors, envelope parse
    c.err("wire_type_4_end_group_unknown_field", CANON + bytes([0x7C]), "malformed")
    c.err("wire_type_7_unknown_field", CANON + bytes([0x7F]) + b"\x00", "malformed")
    c.err("wire_type_3_start_group_well_formed_group", CANON + bytes([0x7B]) + varint(8) + varint(1) + bytes([0x7C]), "malformed")
    c.err("field_number_zero_length_delimited", b"\x02\x00" + CANON, "malformed")
    c.err("truncated_tag_varint_at_end", CANON + b"\x80", "malformed")
    c.err("truncated_after_type_tag", fv(1) + bytes([0x10]), "malformed")
    c.err("truncated_inside_unknown_varint_value", CANON + tag(15, 0) + b"\xff", "malformed")
    c.err("truncated_inside_key_id", fv(1) + ft(1) + tag(3, 5) + KID1_LE[:2], "malformed")
    c.err("truncated_after_ciphertext_tag", fv(1) + ft(1) + fk(KID1_LE) + fnc(NB) + b"\x2a", "malformed")
    c.err("truncated_inside_two_byte_length", e212[: e212.rindex(b"\x2a" + varint(186)) + 2], "malformed")
    c.err("truncated_unknown_fixed64", CANON + tag(14, 1) + b"\x01\x02\x03", "malformed")
    c.err("truncated_unknown_fixed32", CANON + tag(12, 5) + b"\x01\x02", "malformed")
    c.err("length_varint_2pow64_minus_1", CANON + tag(9, 2) + varint((1 << 64) - 1), "malformed")
    n, ct = sealed_ct("len_pow32")
    c.err("ciphertext_length_2pow32_plus_actual_not_truncated",
          fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + tag(5, 2) + varint((1 << 32) + len(ct)) + ct, "malformed")
    c.err("nonce_length_2pow32_plus_12_not_truncated",
          fv(1) + ft(1) + fk(KID1_LE) + tag(4, 2) + varint((1 << 32) + 12) + n + fct(ct), "malformed")
    c.err("unknown_varint_11_bytes", CANON + tag(15, 0) + b"\x80" * 10 + b"\x00", "malformed")
    c.err("key_id_as_varint", fv(1) + ft(1) + tag(3, 0) + varint(key_id(K1)) + fnc(NB) + fct(CB), "malformed")
    c.err("key_id_as_fixed64", fv(1) + ft(1) + tag(3, 1) + KID1_LE + bytes(4) + fnc(NB) + fct(CB), "malformed")
    c.err("type_as_fixed32", fv(1) + tag(2, 5) + struct.pack("<I", 1) + fk(KID1_LE) + fnc(NB) + fct(CB), "malformed")
    c.err("nonce_as_fixed64", fv(1) + ft(1) + fk(KID1_LE) + tag(4, 1) + NB[:8] + fct(CB), "malformed")

    # open_errors, single field checks
    REST = fk(KID1_LE) + fnc(NB) + fct(CB)
    c.err("version_explicit_zero", fv(0) + ft(1) + REST, "unsupportedVersion")
    c.err("version_ten_byte_2pow63_plus_1", tag(1, 0) + varint((1 << 63) + 1) + ft(1) + REST, "unsupportedVersion")
    c.err("version_duplicate_last_invalid", CANON + fv(2), "unsupportedVersion")
    c.err("type_explicit_zero", fv(1) + ft(0) + REST, "unknownType")
    c.err("type_minus_one_as_ten_byte_varint", fv(1) + tag(2, 0) + varint((1 << 64) - 1) + REST, "unknownType")
    # Draft 9: a trailing type 4 is known (last wins) and reaches GCM under an AAD of type 4; type 5 keeps the intent
    c.err("type_duplicate_last_invalid", CANON + ft(4), "authFailed")
    c.err("type_duplicate_last_5", CANON + ft(5), "unknownType")
    c.err("nonce_present_empty", fv(1) + ft(1) + fk(KID1_LE) + fnc(b"") + fct(CB), "badNonceLength")
    c.err("nonce_duplicate_last_short", CANON + fnc(bytes(11)), "badNonceLength")
    c.err("key_id_explicit_zero", fv(1) + ft(1) + fk(bytes(4)) + fnc(NB) + fct(CB), "keyIdMismatch")
    c.err("key_id_written_big_endian", fv(1) + ft(1) + fk(struct.pack(">I", key_id(K1))) + fnc(NB) + fct(CB), "keyIdMismatch")
    c.err("key_id_duplicate_last_wrong", CANON + fk(struct.pack("<I", key_id(K2))), "keyIdMismatch")
    c.err("ciphertext_present_empty", fv(1) + ft(1) + fk(KID1_LE) + fnc(NB) + fct(b""), "ciphertextTooShort")
    c.err("ciphertext_duplicate_last_16_bytes", CANON + fct(bytes(16)), "ciphertextTooShort")
    n, ct = sealed_ct("aad_le", aad_override=bytes([1, 1]) + struct.pack("<II", key_id(K1), FN))
    c.err("aad_built_little_endian_by_sender", fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct), "authFailed")
    n, ct = sealed_ct("aad_hdr", aad_override=fv(1) + ft(1) + fk(KID1_LE))
    c.err("aad_built_from_serialized_header_bytes", fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct), "authFailed")
    n, ct = sealed_ct("aad_from0", from_node=0)
    c.err("sender_sealed_with_from_node_zero", fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct), "authFailed")

    # open_errors, check order
    c.err("order_version_beats_type", fv(2) + ft(4) + REST, "unsupportedVersion")
    c.err("order_version_beats_all_later_checks", fv(2) + ft(0) + fk(b"\0\0\0\1") + fnc(b"\0") + fct(b"\0"), "unsupportedVersion")
    # Draft 9: type 4 is known, so the 11-byte nonce is what fails; type 5 keeps the check-order intent
    c.err("order_type_beats_nonce", fv(1) + ft(4) + fk(KID1_LE) + fnc(bytes(11)) + fct(CB), "badNonceLength")
    c.err("order_type_5_beats_nonce", fv(1) + ft(5) + fk(KID1_LE) + fnc(bytes(11)) + fct(CB), "unknownType")
    c.err("order_type_beats_key_id_and_ciphertext", fv(1) + ft(9) + fnc(rv_nonce("x")) + fct(b"\0"), "unknownType")
    c.err("order_nonce_beats_key_id", fv(1) + ft(1) + fk(b"\0\0\0\1") + fnc(bytes(13)) + fct(CB), "badNonceLength")
    c.err("order_nonce_beats_ciphertext", fv(1) + ft(1) + fk(KID1_LE), "badNonceLength")
    c.err("order_key_id_beats_ciphertext_length", fv(1) + ft(2) + fnc(rv_nonce("y")) + fct(bytes(16)), "keyIdMismatch")
    c.err("order_wrong_key_honest_id_short_ciphertext",
          fv(1) + ft(1) + fk(struct.pack("<I", key_id(K2))) + fnc(rv_nonce("z")) + fct(b""), "keyIdMismatch")
    c.body_err("order_authFailed_beats_invalid_body", "text", fv(TS), "authFailed", from_node_seal=FN + 1)
    c.body_err("order_malformedBody_beats_invalidBody_161_bytes_bad_utf8", "text",
               fv(TS) + f_ld(2, b"a" * MAX_TEXT_BYTES + b"\xff"), "malformedBody")
    c.body_err("order_malformedBody_beats_ts_out_of_range", "text", fv(1 << 42) + f_ld(2, b"hi") + bytes([0x7B]), "malformedBody")

    # open_errors, bodies
    c.body_err("body_overlong_two_byte_slash", "text", fv(TS) + f_ld(2, b"a\xc0\xafb"), "malformedBody")
    c.body_err("body_overlong_three_byte_nul", "text", fv(TS) + f_ld(2, b"a\xe0\x80\x80b"), "malformedBody")
    c.body_err("body_utf16_surrogate_encoded", "text", fv(TS) + f_ld(2, b"a\xed\xa0\x80b"), "malformedBody")
    c.body_err("body_cesu8_surrogate_pair_emoji", "text", fv(TS) + f_ld(2, b"\xed\xa0\xbd\xed\xb8\x80"), "malformedBody")
    c.body_err("body_code_point_above_10ffff", "text", fv(TS) + f_ld(2, b"\xf4\x90\x80\x80"), "malformedBody")
    c.body_err("body_five_byte_sequence", "text", fv(TS) + f_ld(2, b"\xf8\x88\x80\x80\x80"), "malformedBody")
    c.body_err("body_truncated_utf8_at_end_of_text", "text", fv(TS) + f_ld(2, b"ok\xe4\xbd"), "malformedBody")
    c.body_err("body_lone_continuation_byte", "text", fv(TS) + f_ld(2, b"\x80"), "malformedBody")
    # roster open errors use from_node == the fixed32 node_num the body carries, 0 when it carries none (spec 10, Draft 9)
    c.body_err("body_invalid_utf8_display_name", "roster_announce",
               fv(TS) + f_ld(2, b"u") + f_ld(3, b"n\xff") + tag(4, 5) + struct.pack("<I", 1), "malformedBody", from_node=1)
    c.body_err("body_node_num_as_varint", "roster_announce", fv(TS) + f_ld(2, b"u") + f_ld(3, b"n") + tag(4, 0) + varint(1), "malformedBody", from_node=0)
    c.body_err("body_receipt_msg_id_as_varint", "receipts", fv(TS) + f_ld(2, tag(2, 0) + varint(1)), "malformedBody")
    c.body_err("body_receipt_from_node_as_fixed64", "receipts", fv(TS) + f_ld(2, tag(1, 1) + bytes(8)), "malformedBody")
    c.body_err("body_receipts_field_as_varint", "receipts", fv(TS) + tag(2, 0) + varint(1), "malformedBody")
    c.body_err("body_receipt_entry_truncated_inside", "receipts", fv(TS) + f_ld(2, tag(1, 5) + b"\x01\x00"), "malformedBody")
    c.body_err("body_receipt_entry_with_group", "receipts", fv(TS) + f_ld(2, tag(1, 5) + bytes(4) + bytes([0x7B])), "malformedBody")
    c.body_err("body_field_number_zero", "text", fv(TS) + f_ld(2, b"hi") + b"\x00\x00", "malformedBody")
    c.body_err("body_end_group_wire_type", "text", fv(TS) + f_ld(2, b"hi") + bytes([0x7C]), "malformedBody")
    c.body_err("body_varint_11_bytes", "text", tag(1, 0) + b"\x81" + b"\x80" * 9 + b"\x00" + f_ld(2, b"hi"), "malformedBody")
    c.body_err("body_text_bytes_under_receipts_type", "receipts", fv(TS) + f_ld(2, b"hello"), "malformedBody")
    c.body_err("body_text_bytes_under_roster_type", "roster_announce", fv(TS) + f_ld(2, b"hello"), "invalidBody", from_node=0)
    c.body_err("body_text_161_bytes_multibyte_tail", "text", fv(TS) + f_ld(2, b"a" * 159 + "\u00e9".encode()), "invalidBody")
    c.body_err("body_text_180_bytes_draft3_cap", "text", fv(TS) + f_ld(2, b"a" * 180), "invalidBody")
    c.body_err("body_uid_65_bytes_multibyte", "roster_announce",
               fv(TS) + f_ld(2, "\u00e9".encode() * 32 + b"x") + f_ld(3, b"n") + tag(4, 5) + struct.pack("<I", 1), "invalidBody", from_node=1)
    c.body_err("body_name_33_bytes_multibyte", "roster_announce",
               fv(TS) + f_ld(2, b"u") + f_ld(3, b"x" * 31 + "\u00e9".encode()) + tag(4, 5) + struct.pack("<I", 1), "invalidBody", from_node=1)
    c.body_err("body_duplicate_ts_last_out_of_range", "text", fv(TS) + f_ld(2, b"hi") + fv(1 << 42), "invalidBody")
    c.body_err("body_ts_int64_min", "text", tag(1, 0) + varint(1 << 63) + f_ld(2, b"hi"), "invalidBody")
    c.body_err("body_receipts_eleven_empty_entries", "receipts", fv(TS) + f_ld(2, b"") * 11, "invalidBody")
    c.body_err("body_roster_all_fields_absent", "roster_announce", b"\x48\x01", "invalidBody", from_node=0)


def add_draft2_envelope(doc):
    c = Collector(doc)
    NB, CB = sealed_ct("draft2_base")
    REST = fk(KID1_LE) + fnc(NB) + fct(CB)
    CANON = fv(1) + ft(1) + REST
    hi = {"sent_at_ms": TS, "text": "hi"}

    # keyId == 0 (spec 2): key_id is omitted on the wire and absent means 0.
    z = c.seal_open("text_key_id_zero", K0, FN, "text", {"sent_at_ms": TS, "text": "crew with keyId 0"})
    assert z["envelope"].startswith("0801100122") and z["aad"] == "010100000000" + f"{FN:08x}"
    n, ct = sealed_ct("key_id_zero_explicit", key=K0)
    c.ok("key_id_zero_explicit_field", fv(1) + ft(1) + fk(bytes(4)) + fnc(n) + fct(ct), "text", TEXT_BODY, n, key=K0)
    c.err("key_id_zero_crew_nonzero_field", fv(1) + ft(1) + fk(KID1_LE) + fnc(n) + fct(ct), "keyIdMismatch", key=K0)
    c.err("key_id_zero_envelope_to_other_crew", fv(1) + ft(1) + fnc(n) + fct(ct), "keyIdMismatch", key=K1)

    # version first (spec 3.3)
    c.err("version_2_then_truncated", fv(2) + ft(1) + b"\x22", "unsupportedVersion")
    c.err("version_2_then_group_wire_type", fv(2) + REST + bytes([0x7B]), "unsupportedVersion")
    c.err("version_2_then_field_number_2pow29", fv(2) + REST + varint((1 << 29) << 3) + varint(0), "unsupportedVersion")
    c.err("version_2_then_varint_overflow", fv(2) + tag(15, 0) + VARINT_OVERFLOW + REST, "unsupportedVersion")
    c.err("version_1_then_version_2_then_truncated", fv(1) + fv(2) + b"\x10", "unsupportedVersion")
    c.err("version_2_then_version_1_then_truncated", fv(2) + fv(1) + b"\x10", "malformed")
    c.err("unknown_field_then_version_2_then_truncated", f_varint(15, 1) + fv(2) + b"\x2a\x05", "unsupportedVersion")
    c.err("violation_before_version_2", b"\x00\x00" + fv(2) + REST, "malformed")
    c.err("version_as_ld_before_version_2", f_ld(1, b"\x02") + fv(2) + REST, "malformed")
    c.err("version_varint_overflow", tag(1, 0) + VARINT_OVERFLOW + ft(1) + REST, "malformed")

    # explicit decoding rules (spec 3.2): field number range, varint overflow
    c.err("field_number_2pow29", CANON + varint((1 << 29) << 3) + varint(0), "malformed")
    c.err("field_number_2pow32", CANON + varint((1 << 32) << 3) + varint(0), "malformed")
    c.err("tag_value_2pow64_minus_1", CANON + varint((1 << 64) - 1), "malformed")
    c.err("tag_varint_overflow", CANON + VARINT_OVERFLOW, "malformed")
    c.err("unknown_varint_value_overflow", CANON + tag(15, 0) + VARINT_OVERFLOW, "malformed")
    c.err("length_varint_overflow", CANON + tag(9, 2) + VARINT_OVERFLOW, "malformed")
    c.err("type_varint_overflow", fv(1) + tag(2, 0) + VARINT_OVERFLOW + REST, "malformed")
    c.body_ok("body_unknown_field_number_2pow29_minus_1", "text",
              fv(TS) + f_ld(2, b"hi") + varint(((1 << 29) - 1) << 3) + varint(1), hi)
    c.body_err("body_ts_varint_overflow", "text", tag(1, 0) + VARINT_OVERFLOW + f_ld(2, b"hi"), "malformedBody")
    c.body_err("body_field_number_2pow29", "text", fv(TS) + f_ld(2, b"hi") + varint((1 << 29) << 3) + varint(0), "malformedBody")
    c.body_err("body_receipt_entry_varint_overflow", "receipts", fv(TS) + f_ld(2, tag(9, 0) + VARINT_OVERFLOW), "malformedBody")
    c.body_err("body_receipt_entry_field_number_2pow29", "receipts",
               fv(TS) + f_ld(2, varint((1 << 29) << 3) + varint(0)), "malformedBody")
    # every occurrence of a known string field is UTF-8 checked, even one a later occurrence replaces
    c.body_err("body_duplicate_text_first_invalid_utf8", "text", fv(TS) + f_ld(2, b"\xff") + f_ld(2, b"hi"), "malformedBody")
    c.body_err("body_duplicate_uid_first_invalid_utf8", "roster_announce",
               fv(TS) + f_ld(2, b"\xc3") + f_ld(2, b"u") + f_ld(3, b"n") + f_fixed32(4, 1), "malformedBody", from_node=1)

    # receipts: a list on the wire, duplicates valid and kept in order (spec 5)
    c.seal_open("receipts_duplicate_entries", K1, FN, "receipts",
                {"sent_at_ms": TS, "receipts": [R(5, 6), R(5, 6), R(7, 8)]})
    c.body_ok("body_receipts_duplicate_entries_kept_in_order", "receipts",
              fv(TS) + f_ld(2, enc_receipt(R(7, 8))) + f_ld(2, enc_receipt(R(5, 6))) + f_ld(2, enc_receipt(R(7, 8))),
              {"sent_at_ms": TS, "receipts": [R(7, 8), R(5, 6), R(7, 8)]})
    c.body_err("body_receipts_eleven_entries_with_duplicates", "receipts",
               fv(TS) + f_ld(2, enc_receipt(R(5, 6))) * 11, "invalidBody")
    c.seal_err("seal_receipts_11_duplicate_entries", "receipts", {"sent_at_ms": TS, "receipts": [R(5, 6)] * 11}, "invalidBody")


def add_chat_ui_envelope(doc):
    """Draft 8 (P3-17): TextBody.reply_to = 3 and ReceiptsBody.reads = 3 (spec 3.2, 5, 6.2, 11)."""
    c = Collector(doc)
    ref = lambda r: f_ld(3, enc_receipt(r))  # a reply_to or reads entry on the wire
    A, B = R(0x0A0B0C0D, 0x0102030405060708), R(0x11223344, 0x8000000000000001)
    rid = lambda i: R(0x2000 + i, int.from_bytes(det(f"chatui/rid{i}", 8), "big"))
    hi = {"sent_at_ms": TS, "text": "hi"}

    # seal_open
    c.seal_open("text_reply", K1, FN, "text", {"sent_at_ms": TS, "text": "On my way", "reply_to": A})
    r144 = c.seal_open("text_reply_max_144", K2, FN, "text",
                       {"sent_at_ms": TS_MAX, "text": "0123456789" * 14 + "abcd",
                        "reply_to": R(0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF)})
    assert len(r144["body"]["text"].encode()) == MAX_REPLY_TEXT_BYTES
    assert r144["envelope_length"] == MAX_VALID_ENVELOPE and len(r144["body_plaintext"]) // 2 == 170
    z = c.seal_open("text_reply_zero_ref", K1, FN, "text", {"sent_at_ms": TS, "text": "zero ref", "reply_to": R(0, 0)})
    assert z["body_plaintext"].endswith("1a00")
    c.seal_open("receipts_with_reads", K1, FN, "receipts",
                {"sent_at_ms": TS, "receipts": [rid(0), rid(1)], "reads": [rid(2), rid(3)]})
    c.seal_open("reads_only", K3, FN, "receipts", {"sent_at_ms": TS, "receipts": [], "reads": [rid(4), rid(5), rid(6)]})
    m10 = c.seal_open("receipts_reads_mixed_10", K1, FN, "receipts",
                      {"sent_at_ms": TS_MAX, "receipts": [rid(i) for i in range(5)],
                       "reads": [rid(i) for i in range(5, 10)]})
    assert m10["envelope_length"] == 209

    # seal_errors
    c.seal_err("text_reply_145", "text", {"sent_at_ms": TS, "text": "x" * 145, "reply_to": A}, "invalidBody")
    c.seal_err("text_reply_empty_text", "text", {"sent_at_ms": TS, "text": "", "reply_to": A}, "invalidBody")
    c.seal_err("text_reply_145_bytes_two_byte_char_straddles_limit", "text",
               {"sent_at_ms": TS, "text": "a" * 143 + "\u00e9", "reply_to": A}, "invalidBody")
    c.seal_err("receipts_reads_11", "receipts",
               {"sent_at_ms": TS, "receipts": [rid(i) for i in range(6)], "reads": [rid(i) for i in range(6, 11)]},
               "invalidBody")
    c.seal_err("receipts_and_reads_empty", "receipts", {"sent_at_ms": TS, "receipts": [], "reads": []}, "invalidBody")

    # open_ok
    c.body_ok("body_reply_to_before_sent_at_ms", "text", ref(A) + fv(TS) + f_ld(2, b"hi"), dict(hi, reply_to=A))
    c.body_ok("body_reply_to_repeated_last_wins", "text", fv(TS) + ref(A) + f_ld(2, b"hi") + ref(B),
              dict(hi, reply_to=B))
    c.body_ok("body_reply_to_zero_ref_empty_message", "text", fv(TS) + f_ld(2, b"hi") + b"\x1a\x00",
              dict(hi, reply_to=R(0, 0)))
    c.body_ok("body_reads_interleaved_with_receipts", "receipts",
              ref(rid(0)) + f_ld(2, enc_receipt(rid(1))) + fv(TS) + ref(rid(2)) + f_ld(2, enc_receipt(rid(3))),
              {"sent_at_ms": TS, "receipts": [rid(1), rid(3)], "reads": [rid(0), rid(2)]})
    c.body_ok("body_same_pair_in_receipts_and_reads", "receipts",
              fv(TS) + f_ld(2, enc_receipt(A)) + ref(A),
              {"sent_at_ms": TS, "receipts": [A], "reads": [A]})
    c.body_ok("body_reads_only_entries", "receipts", fv(TS) + ref(A) + ref(B),
              {"sent_at_ms": TS, "receipts": [], "reads": [A, B]})
    c.body_ok("body_text_unknown_field_4", "text", fv(TS) + f_ld(2, b"hi") + f_varint(4, 7) + f_ld(4, b"\xff"), hi)
    c.body_ok("body_receipts_unknown_field_4", "receipts", fv(TS) + f_ld(2, enc_receipt(A)) + f_ld(4, b"\xff"),
              {"sent_at_ms": TS, "receipts": [A]})
    c.body_ok("body_reply_to_144_bytes", "text", fv(TS) + f_ld(2, b"q" * 144) + ref(A),
              {"sent_at_ms": TS, "text": "q" * 144, "reply_to": A})
    c.body_ok("body_reply_to_explicit_zero_fields", "text",
              fv(TS) + f_ld(2, b"hi") + f_ld(3, tag(1, 5) + bytes(4) + tag(2, 1) + bytes(8)),
              dict(hi, reply_to=R(0, 0)))

    # open_errors
    c.body_err("body_text_reply_145_bytes", "text", fv(TS) + f_ld(2, b"z" * 145) + ref(A), "invalidBody")
    c.body_err("body_text_reply_empty_text", "text", fv(TS) + ref(A), "invalidBody")
    c.body_err("body_text_reply_to_repeated_145_bytes", "text",
               fv(TS) + f_ld(2, b"z" * 145) + ref(A) + ref(B), "invalidBody")
    c.body_err("body_receipts_reads_mixed_11_entries", "receipts",
               fv(TS) + b"".join(f_ld(2, enc_receipt(rid(i))) for i in range(6)) + b"".join(ref(rid(i)) for i in range(6, 11)),
               "invalidBody")
    c.body_err("body_reads_eleven_entries", "receipts", fv(TS) + b"".join(ref(rid(i)) for i in range(11)), "invalidBody")
    c.body_err("body_receipts_and_reads_both_empty", "receipts", fv(TS), "invalidBody")
    c.body_err("body_reply_to_wire_type_0", "text", fv(TS) + f_ld(2, b"hi") + f_varint(3, 5), "malformedBody")
    c.body_err("body_reply_to_wire_type_5", "text", fv(TS) + f_ld(2, b"hi") + f_fixed32(3, 5), "malformedBody")
    c.body_err("body_reads_wire_type_0", "receipts", fv(TS) + f_ld(2, enc_receipt(A)) + f_varint(3, 5), "malformedBody")
    c.body_err("body_reads_entry_bad_inner_wire_type", "receipts",
               fv(TS) + f_ld(2, enc_receipt(A)) + f_ld(3, tag(1, 0) + varint(5)), "malformedBody")
    c.body_err("body_reply_to_entry_bad_inner_wire_type", "text",
               fv(TS) + f_ld(2, b"hi") + f_ld(3, tag(2, 5) + bytes(4)), "malformedBody")
    c.body_err("body_reply_to_truncated_inside_entry", "text",
               fv(TS) + f_ld(2, b"hi") + f_ld(3, tag(2, 1) + bytes(3)), "malformedBody")
    c.body_err("body_reply_to_repeated_first_malformed", "text",
               fv(TS) + f_ld(2, b"hi") + f_ld(3, b"\xff") + ref(A), "malformedBody")
    c.body_err("body_reads_entry_inner_garbage", "receipts",
               fv(TS) + f_ld(2, enc_receipt(A)) + f_ld(3, b"\xff\xfe"), "malformedBody")
    c.body_err("body_reply_145_bytes_invalid_utf8_is_malformed_first", "text",
               fv(TS) + f_ld(2, b"z" * 144 + b"\xff") + ref(A), "malformedBody")

    # from the spec adversary (.build-orch/spec-adversary-chat-ui): replace-not-merge, cross-draft bytes, boundaries
    c.seal_open("text_reply_144_zero_ref", K1, FN, "text", {"sent_at_ms": TS, "text": "q" * 144, "reply_to": R(0, 0)})
    c.seal_err("text_reply_zero_ref_145_bytes", "text", {"sent_at_ms": TS, "text": "x" * 145, "reply_to": R(0, 0)}, "invalidBody")
    c.seal_err("receipts_reads_11_same_pair_across_lists", "receipts",
               {"sent_at_ms": TS, "receipts": [A] * 6, "reads": [A] * 5}, "invalidBody")
    c.seal_err("reads_only_11", "receipts", {"sent_at_ms": TS, "receipts": [], "reads": [rid(i) for i in range(11)]},
               "invalidBody")
    c.seal_err("invalid_reply_body_wins_over_bad_nonce", "text",
               {"sent_at_ms": TS, "text": "x" * 145, "reply_to": A}, "invalidBody", nonce=b"")
    c.body_ok("body_reply_to_repeated_replaced_not_merged", "text",
              fv(TS) + f_ld(2, b"hi") + ref(A) + f_ld(3, f_fixed64(2, B["msg_id"])),
              dict(hi, reply_to=R(0, B["msg_id"])))
    c.body_ok("body_reply_to_full_then_empty_is_zero_ref", "text", fv(TS) + f_ld(2, b"hi") + ref(A) + b"\x1a\x00",
              dict(hi, reply_to=R(0, 0)))
    c.body_ok("body_receipt_entry_inner_field_repeated_last_wins", "receipts",
              fv(TS) + f_ld(2, f_fixed32(1, 5) + f_fixed32(1, 6) + f_fixed64(2, 7)), {"sent_at_ms": TS, "receipts": [R(6, 7)]})
    c.body_ok("body_reads_only_ten_empty_entries", "receipts", fv(TS) + b"\x1a\x00" * 10,
              {"sent_at_ms": TS, "receipts": [], "reads": [R(0, 0)] * 10})
    c.body_ok("body_reply_to_unknown_field_inside", "text", fv(TS) + f_ld(2, b"hi") + f_ld(3, enc_receipt(A) + f_varint(9, 1)),
              dict(hi, reply_to=A))
    c.body_err("body_roster_with_display_name_under_text_type", "text",
               enc_roster({"sent_at_ms": TS, "uid": "uid-1", "display_name": "Ava", "node_num": 7}), "malformedBody")
    c.body_err("body_text_field_3_invalid_utf8_bytes_now_malformed", "text",
               fv(TS) + f_ld(2, b"hi") + f_ld(3, b"\xff\xfe"), "malformedBody")
    c.body_err("body_text_reply_zero_ref_145_bytes", "text", fv(TS) + f_ld(2, b"z" * 145) + b"\x1a\x00", "invalidBody")
    c.body_err("body_receipts_reads_11_same_pair_across_lists", "receipts",
               fv(TS) + f_ld(2, enc_receipt(A)) * 6 + ref(A) * 5, "invalidBody")
    c.body_err("body_reply_to_wire_type_1", "text", fv(TS) + f_ld(2, b"hi") + f_fixed64(3, 5), "malformedBody")


def add_draft9_envelope(doc):
    """Draft 9: EventBody (type 4, spec 5, 6.2, 10) and the roster `node_num == fromNode` check (spec 7, 11).

    Case names and bodies largely follow the spec adversary's proposals (scratch folder spec-adversary-draft9);
    every expectation here is written by hand from the spec and then checked against the oracle above.
    """
    c = Collector(doc)
    E = lambda kind, ref="", code=0, eta_min=0, ts=TS: {"sent_at_ms": ts, "kind": kind, "ref": ref, "code": code, "eta_min": eta_min}
    PIN, POI = "pin:7f3a9c2e", "poi:stage-main"
    ref = lambda s: f_ld(3, s if isinstance(s, bytes) else s.encode())
    kind = lambda k: f_varint(2, k)
    code = lambda v: f_varint(4, v)
    eta = lambda v: f_varint(5, v)
    going = fv(TS) + kind(GOING) + ref("pin:abc")  # the canonical minimal GOING body used by the open cases

    # seal_open: one valid case per kind and field, the two worst cases of section 6.2, boundaries of `ref`
    c.seal_open("event_going_poi_eta", K1, FN, "event", E(GOING, POI, eta_min=30))
    c.seal_open("event_maybe_pin", K2, 0x0A0B0C0D, "event", E(MAYBE, PIN))
    c.seal_open("event_here", K3, 42, "event", E(HERE, PIN))
    c.seal_open("event_checked_in", K1, FN, "event", E(CHECKED_IN, "poi:gate-b"))
    c.seal_open("event_cleared", K2, 1, "event", E(CLEARED, PIN))
    c.seal_open("event_message_code_only", K1, FN, "event", E(MESSAGE, code=7))
    c.seal_open("event_message_with_ref", K3, FN, "event", E(MESSAGE, POI, code=12))
    c.seal_open("event_sharing_paused", K1, FN, "event", E(SHARING_PAUSED))
    c.seal_open("event_sharing_resumed", K4, 0xDEADBEEF, "event", E(SHARING_RESUMED))
    w151 = c.seal_open("event_going_ref96_eta1440", K1, FN, "event", E(GOING, "a" * MAX_REF_BYTES, eta_min=MAX_EVENT_ETA_MIN))
    w152 = c.seal_open("event_message_code65535_ref96", K1, FN, "event", E(MESSAGE, "r" * MAX_REF_BYTES, code=MAX_PREMADE_CODE))
    m96 = c.seal_open("event_ref_multibyte_96", K2, FN, "event", E(HERE, "é" * 48))
    # section 6.2: plaintext 110 / 111, ciphertext 126 / 127 (one-byte length), envelope 151 / 152
    assert (w151["envelope_length"], len(w151["body_plaintext"]) // 2, len(w151["ciphertext"]) // 2) == (151, 110, 126)
    assert (w152["envelope_length"], len(w152["body_plaintext"]) // 2, len(w152["ciphertext"]) // 2) == (152, 111, 127)
    assert w151["envelope"][46:50] == "2a7e" and w152["envelope"][46:50] == "2a7f"  # one-byte length at offset 23
    assert len(m96["body"]["ref"].encode()) == MAX_REF_BYTES and m96["envelope_length"] == 148
    # from the adversary: minimal bodies, eta_min and ref boundaries, key_id 0, maxima of from_node and sent_at_ms
    sizes = {}
    sizes[59] = c.seal_open("event_going_min", K1, FN, "event", E(GOING, "pin:abc"))
    sizes[61] = c.seal_open("event_going_with_eta", K1, FN, "event", E(GOING, "pin:abc", eta_min=30))
    c.seal_open("event_going_eta_1", K1, FN, "event", E(GOING, "pin:abc", eta_min=1))
    sizes[62] = c.seal_open("event_going_eta_1440", K1, FN, "event", E(GOING, "pin:abc", eta_min=MAX_EVENT_ETA_MIN))
    c.seal_open("event_message_ref_and_code_1", K1, FN, "event", E(MESSAGE, "pin:abc", code=1))
    sizes[43] = c.seal_open("event_sharing_paused_ts_zero_min", K1, FN, "event", E(SHARING_PAUSED, ts=0))
    assert sizes[43]["body_plaintext"] == "1007" and len(sizes[43]["ciphertext"]) // 2 == 18
    c.seal_open("event_maybe_ref_c1_control_allowed", K1, FN, "event", E(MAYBE, "a\u0085b"))
    c.seal_open("event_going_ref_space_and_tilde_boundary", K1, FN, "event", E(GOING, " ~"))
    sizes[148] = c.seal_open("event_here_ref_96_bytes_three_byte_chars", K1, FN, "event", E(HERE, "日" * 32))
    c.seal_open("event_checked_in_ref_bom_and_noncharacter_kept", K1, FN, "event", E(CHECKED_IN, "﻿x￿"))
    c.seal_open("event_cleared_ref_96_bytes_24_emoji", K1, FN, "event", E(CLEARED, "\U0001F600" * 24))
    c.seal_open("event_ts_max", K1, FN, "event", E(GOING, "pin:abc", ts=TS_MAX))
    sizes[54] = c.seal_open("event_going_key_id_zero", K0, FN, "event", E(GOING, "pin:abc"))
    sizes[50] = c.seal_open("event_sharing_paused_from_node_max_ts_max", K2, 0xFFFFFFFF, "event", E(SHARING_PAUSED, ts=TS_MAX))
    for n, case in sizes.items():
        assert case["envelope_length"] == n, (case["name"], case["envelope_length"], n)
    assert sizes[54]["envelope"].startswith("0801100422") and sizes[50]["aad"] == "0104010bbc67ffffffff"

    # seal_errors: section 5 limits and presence rules, kind 0 and 9, check order against the nonce, roster mismatch
    c.seal_err("event_kind_zero", "event", E(0, "pin:abc"), "invalidBody")
    c.seal_err("event_kind_9", "event", E(9, "pin:abc"), "invalidBody")
    c.seal_err("event_going_no_ref", "event", E(GOING), "invalidBody")
    c.seal_err("event_going_with_code", "event", E(GOING, "pin:abc", code=7), "invalidBody")
    c.seal_err("event_going_eta_1441", "event", E(GOING, "pin:abc", eta_min=MAX_EVENT_ETA_MIN + 1), "invalidBody")
    c.seal_err("event_ref_97_bytes", "event", E(GOING, "a" * 97), "invalidBody")
    c.seal_err("event_ref_97_bytes_multibyte_tail", "event", E(GOING, "a" * 95 + "é"), "invalidBody")
    c.seal_err("event_ref_33_three_byte_chars_99_bytes", "event", E(HERE, "日" * 33), "invalidBody")
    c.seal_err("event_ref_control_nul", "event", E(GOING, "pin:\u0000"), "invalidBody")
    c.seal_err("event_ref_control_tab", "event", E(GOING, "pin:\tabc"), "invalidBody")
    c.seal_err("event_ref_control_newline", "event", E(GOING, "pin:\nabc"), "invalidBody")
    c.seal_err("event_ref_control_unit_separator_u001f", "event", E(GOING, "pin:\u001fabc"), "invalidBody")
    c.seal_err("event_ref_control_del", "event", E(GOING, "pin:\u007f"), "invalidBody")
    c.seal_err("event_here_with_eta", "event", E(HERE, "pin:abc", eta_min=30), "invalidBody")
    c.seal_err("event_maybe_with_eta", "event", E(MAYBE, "pin:abc", eta_min=1), "invalidBody")
    c.seal_err("event_checked_in_with_code", "event", E(CHECKED_IN, "pin:abc", code=1), "invalidBody")
    c.seal_err("event_cleared_no_ref", "event", E(CLEARED), "invalidBody")
    c.seal_err("event_message_code_zero", "event", E(MESSAGE, "pin:abc"), "invalidBody")
    c.seal_err("event_message_no_code_no_ref", "event", E(MESSAGE), "invalidBody")
    c.seal_err("event_message_code_65536", "event", E(MESSAGE, code=MAX_PREMADE_CODE + 1), "invalidBody")
    c.seal_err("event_message_with_eta", "event", E(MESSAGE, code=7, eta_min=30), "invalidBody")
    c.seal_err("event_sharing_paused_with_ref", "event", E(SHARING_PAUSED, "a"), "invalidBody")
    c.seal_err("event_sharing_resumed_with_code", "event", E(SHARING_RESUMED, code=1), "invalidBody")
    c.seal_err("event_sharing_resumed_with_eta", "event", E(SHARING_RESUMED, eta_min=1), "invalidBody")
    c.seal_err("event_ts_2pow42", "event", E(SHARING_PAUSED, ts=1 << 42), "invalidBody")
    c.seal_err("event_ts_negative", "event", E(SHARING_PAUSED, ts=-1), "invalidBody")
    c.seal_err("event_invalid_body_wins_over_empty_nonce", "event", E(0, "pin:abc"), "invalidBody", nonce=b"")
    c.seal_err("event_eta_1441_wins_over_11_byte_nonce", "event", E(GOING, "pin:abc", eta_min=1441), "invalidBody",
               nonce=rv_nonce("event_eta_1441_wins_over_11_byte_nonce")[:11])
    c.seal_err("event_valid_body_11_byte_nonce", "event", E(GOING, "pin:abc"), "badNonceLength",
               nonce=rv_nonce("event_valid_body_11_byte_nonce")[:11])
    roster = lambda node_num, uid="u": {"sent_at_ms": TS, "uid": uid, "display_name": "n", "node_num": node_num}
    c.seal_err("roster_node_num_not_from_node", "roster_announce", roster(FN + 1), "invalidBody")
    c.seal_err("roster_node_num_differs_and_uid_65_bytes", "roster_announce", roster(1, "u" * 65), "invalidBody")
    c.seal_err("roster_node_num_differs_wins_over_empty_nonce", "roster_announce", roster(1), "invalidBody", nonce=b"")

    # open_ok (named body_* like every authenticated body-level case of this file): non-canonical event encodings (spec 3.2 rules 1, 6, 7; presence by value, spec 5)
    going_body = E(GOING, "pin:abc")
    c.body_ok("body_event_kind_non_minimal_varint", "event", fv(TS) + tag(2, 0) + vpad(GOING, 2) + ref("pin:abc"), going_body)
    c.body_ok("body_event_kind_ten_byte_varint", "event", fv(TS) + tag(2, 0) + vpad(HERE, 10) + ref("pin:abc"), E(HERE, "pin:abc"))
    c.body_ok("body_event_kind_first_zero_last_valid", "event", fv(TS) + kind(0) + kind(GOING) + ref("pin:abc"), going_body)
    c.body_ok("body_event_kind_repeated_last_wins_going", "event", fv(TS) + kind(SHARING_PAUSED) + kind(GOING) + ref("pin:abc"), going_body)
    c.body_ok("body_event_fields_reversed", "event", eta(30) + ref("pin:abc") + kind(GOING) + fv(TS), E(GOING, "pin:abc", eta_min=30))
    c.body_ok("body_event_fields_shuffled", "event", code(9) + fv(TS) + ref("pin:abc") + kind(MESSAGE), E(MESSAGE, "pin:abc", code=9))
    c.body_ok("body_event_ts_omitted_means_zero", "event", kind(GOING) + ref("pin:abc"), E(GOING, "pin:abc", ts=0))
    c.body_ok("body_event_ts_ten_byte_non_minimal", "event", tag(1, 0) + vpad(TS, 10) + kind(GOING) + ref("pin:abc"), going_body)
    c.body_ok("body_event_unknown_field_6_varint_skipped", "event", going + f_varint(6, 1), going_body)
    c.body_ok("body_event_unknown_ld_field_7_invalid_utf8_skipped", "event", going + f_ld(7, b"\xff"), going_body)
    c.body_ok("body_event_unknown_fixed_fields_skipped", "event", f_fixed64(9, 0x0102030405060708) + going + f_fixed32(10, 0xCAFEBABE), going_body)
    c.body_ok("body_event_going_explicit_zero_code_is_absent", "event", going + code(0), going_body)
    c.body_ok("body_event_here_explicit_zero_eta_min_is_absent", "event", fv(TS) + kind(HERE) + ref("pin:abc") + eta(0), E(HERE, "pin:abc"))
    c.body_ok("body_event_message_explicit_empty_ref_is_absent", "event", fv(TS) + kind(MESSAGE) + ref("") + code(7), E(MESSAGE, code=7))
    c.body_ok("body_event_sharing_paused_explicit_zero_fields", "event", fv(TS) + kind(SHARING_PAUSED) + ref("") + code(0) + eta(0),
              E(SHARING_PAUSED))
    # limits apply to the last occurrence (rule 7); UTF-8 is checked on every occurrence (rule 10, open_errors below)
    c.body_ok("body_event_ref_repeated_first_control_char_last_valid", "event", fv(TS) + kind(GOING) + ref("\x00") + ref("pin:abc"), going_body)
    c.body_ok("body_event_ref_repeated_first_97_bytes_last_96", "event", fv(TS) + kind(GOING) + ref("a" * 97) + ref("a" * 96),
              E(GOING, "a" * 96))
    c.body_ok("body_event_eta_min_repeated_first_1441_last_30", "event", going + eta(1441) + eta(30), E(GOING, "pin:abc", eta_min=30))
    c.body_ok("body_event_code_repeated_first_65536_last_7", "event", fv(TS) + kind(MESSAGE) + code(65536) + code(7), E(MESSAGE, code=7))
    c.body_ok("body_event_code_non_minimal_ten_byte_varint", "event", fv(TS) + kind(MESSAGE) + tag(4, 0) + vpad(7, 10), E(MESSAGE, code=7))
    # Open enforces no size limit (rule 12): a 59-byte event envelope padded to 262 with an unknown field 6
    c.body_ok("body_event_envelope_padded_over_212_bytes_opens", "event", going, going_body, env_suffix=f_ld(6, bytes(200)))
    assert len(doc["open_ok"][-1]["envelope"]) // 2 == 262
    c.body_ok("body_roster_node_num_last_occurrence_matches_from_node", "roster_announce",
              fv(TS) + f_ld(2, b"u") + f_ld(3, b"n") + f_fixed32(4, 10) + f_fixed32(4, FN), roster(FN))

    # open_errors: type 4 at the envelope checks, then every section 5 fault from the wire, malformed before invalid
    c.body_err("body_event_empty_body_ciphertext_16_bytes", "event", b"", "ciphertextTooShort")
    c.body_err("body_event_wrong_from_node", "event", going, "authFailed", from_node_seal=FN, from_node=FN + 1)
    c.body_err("body_event_key_id_mismatch", "event", going, "keyIdMismatch", open_key=K2)
    c.body_err("body_event_kind_absent", "event", fv(TS) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_explicit_zero", "event", fv(TS) + kind(0) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_9", "event", fv(TS) + kind(9) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_2pow32_plus_1_not_truncated_to_going", "event", fv(TS) + kind((1 << 32) + 1) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_minus_one_as_ten_byte_varint", "event", fv(TS) + kind((1 << 64) - 1) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_repeated_last_zero", "event", fv(TS) + kind(GOING) + kind(0) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_kind_repeated_last_wins_paused_with_ref", "event", going + kind(SHARING_PAUSED), "invalidBody")
    c.body_err("body_event_kind_as_fixed32", "event", fv(TS) + f_fixed32(2, 1) + ref("pin:abc"), "malformedBody")
    c.body_err("body_event_kind_as_length_delimited", "event", fv(TS) + f_ld(2, b"\x01") + ref("pin:abc"), "malformedBody")
    c.body_err("body_event_going_no_ref", "event", fv(TS) + kind(GOING), "invalidBody")
    c.body_err("body_event_going_empty_ref_present", "event", fv(TS) + kind(GOING) + ref(""), "invalidBody")
    c.body_err("body_event_going_ref_repeated_last_empty", "event", going + ref(""), "invalidBody")
    c.body_err("body_event_going_with_code", "event", going + code(7), "invalidBody")
    c.body_err("body_event_going_code_2pow32_not_truncated_to_zero", "event", going + code(1 << 32), "invalidBody")
    c.body_err("body_event_going_eta_1441", "event", going + eta(1441), "invalidBody")
    c.body_err("body_event_eta_min_2pow32_plus_100_not_truncated", "event", going + eta((1 << 32) + 100), "invalidBody")
    c.body_err("body_event_eta_min_ten_byte_max", "event", going + eta((1 << 64) - 1), "invalidBody")
    c.body_err("body_event_here_with_eta", "event", fv(TS) + kind(HERE) + ref("pin:abc") + eta(30), "invalidBody")
    c.body_err("body_event_message_no_code", "event", fv(TS) + kind(MESSAGE) + ref("pin:abc"), "invalidBody")
    c.body_err("body_event_message_code_explicit_zero", "event", fv(TS) + kind(MESSAGE) + ref("pin:abc") + code(0), "invalidBody")
    c.body_err("body_event_message_code_65536", "event", fv(TS) + kind(MESSAGE) + code(65536), "invalidBody")
    c.body_err("body_event_message_code_2pow32_plus_1_not_truncated", "event", fv(TS) + kind(MESSAGE) + code((1 << 32) + 1), "invalidBody")
    c.body_err("body_event_message_with_eta", "event", fv(TS) + kind(MESSAGE) + code(7) + eta(30), "invalidBody")
    c.body_err("body_event_sharing_paused_with_ref", "event", fv(TS) + kind(SHARING_PAUSED) + ref("a"), "invalidBody")
    c.body_err("body_event_sharing_resumed_with_code", "event", fv(TS) + kind(SHARING_RESUMED) + code(1), "invalidBody")
    c.body_err("body_event_sharing_resumed_with_eta", "event", fv(TS) + kind(SHARING_RESUMED) + eta(1), "invalidBody")
    c.body_err("body_event_ts_2pow42", "event", fv(1 << 42) + kind(SHARING_PAUSED), "invalidBody")
    c.body_err("body_event_ts_negative_ten_byte_varint", "event", fv((1 << 64) - 1) + kind(SHARING_PAUSED), "invalidBody")
    c.body_err("body_event_ref_97_bytes", "event", fv(TS) + kind(GOING) + ref("a" * 97), "invalidBody")
    c.body_err("body_event_ref_control_nul", "event", fv(TS) + kind(GOING) + ref("\x00"), "invalidBody")
    c.body_err("body_event_ref_control_tab", "event", fv(TS) + kind(GOING) + ref("a\tb"), "invalidBody")
    c.body_err("body_event_ref_control_newline", "event", fv(TS) + kind(GOING) + ref("a\nb"), "invalidBody")
    c.body_err("body_event_ref_control_unit_separator_u001f", "event", fv(TS) + kind(GOING) + ref("\x1f"), "invalidBody")
    c.body_err("body_event_ref_control_del", "event", fv(TS) + kind(GOING) + ref("\x7f"), "invalidBody")
    c.body_err("body_event_ref_invalid_utf8", "event", fv(TS) + kind(GOING) + ref(b"\xff"), "malformedBody")
    c.body_err("body_event_ref_overlong_utf8", "event", fv(TS) + kind(GOING) + ref(b"\xc0\xaf"), "malformedBody")
    c.body_err("body_event_ref_surrogate_utf8", "event", fv(TS) + kind(GOING) + ref(b"\xed\xa0\x80"), "malformedBody")
    c.body_err("body_event_ref_97_bytes_and_invalid_utf8_is_malformed", "event", fv(TS) + kind(GOING) + ref(b"a" * 96 + b"\xff"), "malformedBody")
    c.body_err("body_event_ref_control_char_and_invalid_utf8_is_malformed", "event", fv(TS) + kind(GOING) + ref(b"\x00\xff"), "malformedBody")
    c.body_err("body_event_kind_zero_and_invalid_utf8_ref_is_malformed", "event", fv(TS) + kind(0) + ref(b"\xff"), "malformedBody")
    c.body_err("body_event_sharing_paused_invalid_utf8_ref_is_malformed", "event", fv(TS) + kind(SHARING_PAUSED) + ref(b"\xff"), "malformedBody")
    c.body_err("body_event_ref_repeated_first_invalid_utf8_last_valid", "event", fv(TS) + kind(GOING) + ref(b"\xff") + ref("pin:abc"), "malformedBody")
    c.body_err("body_event_ref_as_varint", "event", fv(TS) + kind(GOING) + f_varint(3, 1), "malformedBody")
    c.body_err("body_event_code_as_length_delimited", "event", fv(TS) + kind(MESSAGE) + f_ld(4, b"\x07"), "malformedBody")
    c.body_err("body_event_eta_min_as_fixed64", "event", going + f_fixed64(5, 30), "malformedBody")
    c.body_err("body_event_truncated_inside_ref", "event", fv(TS) + kind(GOING) + tag(3, 2) + varint(7) + b"pin", "malformedBody")
    c.body_err("body_event_group_wire_type_unknown_field", "event", going + bytes([(6 << 3) | 3, (6 << 3) | 4]), "malformedBody")
    # "known" is per message (rule 5): the other bodies' field 2 is length-delimited, an event's is a varint
    c.body_err("body_text_bytes_under_event_type", "event", enc_text({"sent_at_ms": TS, "text": "Hello, crew!"}), "malformedBody")
    c.body_err("body_roster_bytes_under_event_type", "event", enc_roster(roster(FN)), "malformedBody")
    c.body_err("body_receipts_bytes_under_event_type", "event", fv(TS) + f_ld(2, b""), "malformedBody")
    c.body_err("body_event_bytes_under_text_type", "text", going, "malformedBody")
    c.body_err("body_event_bytes_under_receipts_type", "receipts", going, "malformedBody")
    c.body_err("body_event_bytes_under_roster_type", "roster_announce", going, "malformedBody", from_node=0)
    # roster check 9: node_num must equal the fromNode Open is given; encoding (check 7) is checked first
    c.body_err("body_roster_node_num_not_from_node", "roster_announce", enc_roster(roster(10)), "invalidBody")
    c.body_err("body_roster_node_num_differs_and_uid_65_bytes_open", "roster_announce", enc_roster(roster(10, "a" * 65)), "invalidBody")
    c.body_err("body_roster_node_num_differs_and_invalid_utf8_uid_is_malformed", "roster_announce",
               fv(TS) + f_ld(2, b"\xff") + f_ld(3, b"n") + f_fixed32(4, 10), "malformedBody")
    c.body_err("body_roster_node_num_repeated_last_differs_from_from_node", "roster_announce",
               fv(TS) + f_ld(2, b"u") + f_ld(3, b"n") + f_fixed32(4, FN) + f_fixed32(4, 10), "invalidBody")


def add_review_qr(doc):
    K1B = b64url(K1)
    base = f"festymesh://join?v=1&id={key_id(K1):08x}&k={K1B}&n="
    kz4b = b64url(KZ4)
    joined = lambda v="1", i=f"{key_id(K1):08x}", k=K1B, n="Crew": f"festymesh://join?v={v}&id={i}&k={k}&n={n}"

    def enc(name, key, crew_name, expect):
        assert qr(key, crew_name) == expect, name
        doc["encode"].append({"name": name, "crew_key": hx(key), "crew_name": crew_name, "qr": expect})

    def ok(name, s, key, crew_name):
        doc["decode_ok"].append({"name": name, "qr": s, "crew_key": hx(key), "key_id": f"{key_id(key):08x}", "crew_name": crew_name})

    def err(name, s, code):
        doc["decode_errors"].append({"name": name, "qr": s, "expect_error": code})

    enc("encode_space_only_name", K1, " ", base + "%20")
    enc("encode_nfd_name_not_normalised", K1, "Cafe\u0301", base + "Cafe%CC%81")
    enc("encode_sub_delims_always_escaped", K1, "a!*'()b", base + "a%21%2A%27%28%29b")
    enc("encode_c1_control_escaped", K1, "a\u0085b", base + "a%C2%85b")
    enc("encode_eight_emoji_32_bytes", K1, "\U0001F389" * 8, base + "%F0%9F%8E%89" * 8)
    enc("encode_key_id_zero_padded", KZ4, "Z", f"festymesh://join?v=1&id=00003fa3&k={kz4b}&n=Z")

    ok("id_mixed_case", joined(i="4FebEa63"), K1, "Crew")
    assert key_id(K1) == 0x4FEBEA63
    ok("id_zero_padded", f"festymesh://join?v=1&id=00003fa3&k={kz4b}&n=Z", KZ4, "Z")
    ok("unknown_param_empty_value", base + "Crew&x=", K1, "Crew")
    ok("name_single_space", base + "%20", K1, " ")
    ok("name_trailing_raw_space_not_trimmed", base + "Crew ", K1, "Crew ")
    ok("name_percent_25_not_double_decoded", base + "%2541", K1, "%41")
    ok("name_raw_question_mark", base + "a?b", K1, "a?b")
    ok("name_escaped_unreserved", base + "%41%62", K1, "Ab")
    ok("name_mixed_case_escape_digits", base + "%c3%A9%C3%a9", K1, "\u00e9\u00e9")
    ok("name_16_raw_two_byte_chars_32_bytes", base + "\u00e9" * 16, K1, "\u00e9" * 16)
    ok("name_raw_c1_control_allowed", base + "a\u0085b", K1, "a\u0085b")
    ok("name_nfd_preserved", base + "Cafe%CC%81", K1, "Cafe\u0301")
    ok("name_noncharacter_and_bom_allowed", base + "%EF%BB%BF%EF%BF%BF", K1, "\ufeff\uffff")

    err("host_uppercase", joined().replace("//join?", "//JOIN?"), "badScheme")
    err("hash_before_question_mark", joined().replace("join?", "join#?"), "badScheme")
    err("scheme_mixed_case", joined().replace("festymesh", "Festymesh"), "badScheme")
    err("double_question_mark", joined().replace("join?", "join??"), "missingField")
    err("param_name_uppercase_V", joined().replace("?v=", "?V="), "missingField")
    err("duplicate_unknown_beats_missing_field", "festymesh://join?x=1&x=2", "malformed")
    err("hash_beats_empty_items", base + "Cr#ew&&", "malformed")
    err("missing_field_beats_bad_version", f"festymesh://join?v=2&id={key_id(K1):08x}&k={K1B}", "missingField")
    err("version_1_0", joined(v="1.0"), "unsupportedVersion")
    err("version_plus_1", joined(v="+1"), "unsupportedVersion")
    err("version_trailing_space", joined(v="1 "), "unsupportedVersion")
    err("key_percent_escaped_char", joined(k="%41" + K1B[1:]), "badKey")
    err("key_trailing_space", joined(k=K1B + " "), "badKey")
    err("key_45_chars", joined(k=K1B + "AA"), "badKey")
    err("bad_key_beats_key_id_mismatch", joined(i="4febea62", k=K1B[:-1]), "badKey")
    err("id_plus_sign", joined(i="+febea63"), "malformed")
    err("id_0x_prefix", joined(i="0x4febea63"), "malformed")
    err("id_fullwidth_digit", joined(i="4febea6\uff13"), "malformed")
    err("id_arabic_indic_digit", joined(i="4febea6\u0663"), "malformed")
    err("id_malformed_beats_bad_name", joined(i="zz", n=""), "malformed")
    err("name_raw_tab", base + "a\tb", "badName")
    err("name_raw_nul", base + "a\u0000b", "badName")
    err("name_raw_delete", base + "a\u007fb", "badName")
    err("name_trailing_newline_from_scanner", base + "Crew\n", "badName")
    err("name_trailing_crlf", base + "Crew\r\n", "badName")
    err("name_escaped_cr", base + "a%0Db", "badName")
    err("name_surrogate_escape", base + "%ED%A0%80", "badName")
    err("name_cesu8_surrogate_pair", base + "%ED%A0%BD%ED%B8%80", "badName")
    err("name_code_point_above_10ffff", base + "%F4%90%80%80", "badName")
    err("name_overlong_three_byte", base + "%E0%80%AF", "badName")
    err("name_33_bytes_multibyte_tail", base + "x" * 31 + "%C3%A9", "badName")
    err("name_17_raw_two_byte_chars_34_bytes", base + "\u00e9" * 17, "badName")
    err("name_escape_with_plus_sign", base + "a%+1b", "badName")
    err("name_escape_with_space", base + "a% 1b", "badName")
    err("name_escape_non_ascii_hex_digit", base + "a%4\uff11b", "badName")


def add_draft2_qr(doc):
    K1B = b64url(K1)
    kid = f"{key_id(K1):08x}"
    base = f"festymesh://join?v=1&id={kid}&k={K1B}&n="

    def ok(name, s, key, crew_name):
        doc["decode_ok"].append({"name": name, "qr": s, "crew_key": hx(key), "key_id": f"{key_id(key):08x}", "crew_name": crew_name})

    def err(name, s, code):
        doc["decode_errors"].append({"name": name, "qr": s, "expect_error": code})

    z = qr(K0, "Zero id")
    assert "id=00000000&" in z
    doc["encode"].append({"name": "key_id_zero", "crew_key": hx(K0), "crew_name": "Zero id", "qr": z})
    eq = qr(K1, "a=b&c")
    assert eq.endswith("&n=a%3Db%26c")
    doc["encode"].append({"name": "name_with_equals_and_ampersand", "crew_key": hx(K1), "crew_name": "a=b&c", "qr": eq})
    ok("decode_key_id_zero", z, K0, "Zero id")
    ok("escaped_equals_in_name", base + "a%3Db", K1, "a=b")
    ok("escaped_ampersand_in_name", base + "a%26b", K1, "a&b")
    # names are compared as written, never decoded: these are unknown parameters
    ok("percent_encoded_param_name_is_unknown", base + "Crew&%76=2", K1, "Crew")
    ok("uppercase_param_name_is_unknown", base + "Crew&V=2", K1, "Crew")

    err("raw_equals_in_name", base + "a=b", "malformed")
    err("raw_equals_in_version", base.replace("v=1", "v==1") + "Crew", "malformed")
    err("raw_equals_in_id", base.replace(f"id={kid}", f"id={kid}=") + "Crew", "malformed")
    err("padded_key_two_equals", base.replace(f"k={K1B}", f"k={K1B}==") + "Crew", "malformed")
    err("raw_equals_beats_missing_field", "festymesh://join?k=a=b", "malformed")
    err("percent_encoded_v_is_not_v", base.replace("?v=1", "?%76=1") + "Crew", "missingField")
    err("key_id_zero_wrong_id", z.replace("id=00000000", "id=00000001"), "keyIdMismatch")


def add_review_replay(scenario):
    DAY, FUT, T0 = MAX_AGE_MS, MAX_FUTURE_MS, NOW
    scenario("replay_after_expiry_is_stale_not_accept", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 + DAY, 1, 1, T0, "duplicate", 1),
        (T0 + DAY + 1, 1, 1, T0, "stale", 0),
    ])
    scenario("stale_beats_duplicate", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0, 1, 1, T0 - DAY - 1, "stale", 1),
        (T0, 1, 1, T0, "duplicate", 1),
    ])
    scenario("clock_backwards_future_beats_duplicate", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 - FUT - 1, 1, 1, T0, "future", 1),
        (T0 - FUT, 1, 1, T0, "duplicate", 1),
        (T0 - 3 * DAY, 2, 2, T0 - 3 * DAY, "accept", 2),
    ])
    # accepted risk (spec 12): a forward clock jump empties the window
    scenario("clock_forward_jump_purges_then_replay_accepted", 4096, [
        (T0, 1, 1, T0, "accept", 1),
        (T0 + 2 * DAY, 2, 2, T0 + 2 * DAY, "accept", 1),
        (T0 + 60_000, 1, 1, T0, "accept", 2),
    ])
    scenario("duplicate_does_not_refresh_sent_at", 2, [
        (T0, 1, 1, T0 - 300, "accept", 1),
        (T0, 1, 2, T0 - 200, "accept", 2),
        (T0, 1, 1, T0 - 100, "duplicate", 2),
        (T0, 1, 3, T0 - 150, "accept", 2),
        (T0, 1, 2, T0 - 200, "duplicate", 2),
        (T0, 1, 1, T0 - 300, "accept", 2),
    ])
    scenario("duplicate_does_not_refresh_insertion_sequence", 2, [
        (T0, 1, 1, T0, "accept", 1),
        (T0, 1, 2, T0, "accept", 2),
        (T0, 1, 1, T0, "duplicate", 2),
        (T0, 1, 3, T0, "accept", 2),
        (T0, 1, 2, T0, "duplicate", 2),
        (T0, 1, 1, T0, "accept", 2),
    ])
    scenario("new_entry_tying_oldest_sent_at_evicts_older_insertion", 2, [
        (T0, 1, 1, T0 - 100, "accept", 1),
        (T0, 1, 2, T0, "accept", 2),
        (T0, 1, 3, T0 - 100, "accept", 2),
        (T0, 1, 3, T0 - 100, "duplicate", 2),
        (T0, 1, 2, T0, "duplicate", 2),
        (T0, 1, 1, T0 - 100, "accept", 2),
    ])
    scenario("now_near_epoch_no_unsigned_underflow", 4096, [
        (0, 1, 1, 0, "accept", 1),
        (0, 1, 2, FUT, "accept", 2),
        (0, 1, 3, FUT + 1, "future", 2),
        (1000, 1, 4, 0, "accept", 3),
        (DAY, 1, 5, 0, "accept", 4),
        (DAY + 1, 1, 6, 0, "stale", 1),
    ])
    scenario("same_msg_id_three_nodes_capacity_two", 2, [
        (T0, 1, 7, T0, "accept", 1),
        (T0, 2, 7, T0, "accept", 2),
        (T0, 3, 7, T0, "accept", 2),
        (T0, 2, 7, T0, "duplicate", 2),
        (T0, 1, 7, T0, "accept", 2),
    ])


# ---------------------------------------------------------------- node_config.json (spec 13)

# Planned fields per section, in the order of spec 13.3 (operations 4 to 8).
NC_SECTIONS = [
    ("set_config", "device", [("role", "CLIENT"), ("rebroadcast_mode", "ALL")]),
    ("set_config", "lora", [("region", "US"), ("use_preset", True), ("modem_preset", "LONG_FAST"),
                            ("hop_limit", 3), ("channel_num", 20)]),
    ("set_config", "position", [("gps_mode", "ENABLED"), ("gps_update_interval", 120),
                                ("position_broadcast_secs", 120), ("position_broadcast_smart_enabled", True),
                                ("broadcast_smart_minimum_distance", 25)]),
    ("set_config", "bluetooth", [("enabled", True), ("mode", "FIXED_PIN")]),
    ("set_module_config", "telemetry", [("environment_measurement_enabled", False),
                                        ("environment_screen_enabled", False),
                                        ("device_telemetry_enabled", True), ("device_update_interval", 1800)]),
]
NC_DEFAULT_PIN = 123_456  # the firmware's defaultBLEPin (NodeDB.cpp); refused as a crew PIN
NC_DEV_PIN = "development_keep_node_pin"
NC_REBOOT = {"op": "reboot", "seconds": 2}
# Proto3 defaults for the fields above (enum value 0 names), used for absent keys.
NC_DEFAULTS = {
    ("device", "role"): "CLIENT", ("device", "rebroadcast_mode"): "ALL",
    ("lora", "region"): "UNSET", ("lora", "modem_preset"): "LONG_FAST",
    ("position", "gps_mode"): "DISABLED", ("bluetooth", "mode"): "RANDOM_PIN",
}
NC_WS = " \t\n\v\f\r"


class NodeConfigError(Exception):
    pass


def nc_check_options(o):
    if NC_DEV_PIN in o:
        assert o[NC_DEV_PIN] is True, "the option is present only when on"
    if "ble_pin" not in o:
        if not o.get(NC_DEV_PIN, False):
            raise NodeConfigError("missingPin")
    else:
        pin = o["ble_pin"]
        if (not isinstance(pin, int) or isinstance(pin, bool) or not 100000 <= pin <= 999999
                or pin == NC_DEFAULT_PIN):
            raise NodeConfigError("badPin")
    has_long, has_short = "owner_long_name" in o, "owner_short_name" in o
    if has_long != has_short:
        raise NodeConfigError("badOwnerName")
    if has_long:
        for value, limit in ((o["owner_long_name"], 39), (o["owner_short_name"], 4)):
            b = value.encode("utf-8")
            if not 1 <= len(b) <= limit:
                raise NodeConfigError("badOwnerName")
            if all(c in NC_WS for c in value):
                raise NodeConfigError("badOwnerName")
            if any(ord(c) < 0x20 or ord(c) == 0x7F for c in value):
                raise NodeConfigError("badOwnerName")


def nc_crew_channel(key):
    return {"op": "set_channel", "index": 0, "role": "PRIMARY", "name": f"fm{key_id(key):08x}",
            "psk": hx(channel_psk(key)), "position_precision": 32,
            "uplink_enabled": False, "downlink_enabled": False}


def nc_sections(o):
    """(op, section, fields dict) for operations 4 to 9, PIN and owner applied."""
    out = []
    for op, section, fields in NC_SECTIONS:
        f = dict(fields)
        if section == "bluetooth" and "ble_pin" in o:
            f["fixed_pin"] = o["ble_pin"]
        out.append((op, section, f))
    if "owner_long_name" in o:
        out.append(("set_owner", "owner", {"long_name": o["owner_long_name"], "short_name": o["owner_short_name"]}))
    return out


def nc_plan(key, o):
    nc_check_options(o)
    steps = [nc_crew_channel(key), {"op": "remove_channels_above", "index": 0}, {"op": "begin_edit_settings"}]
    for op, section, f in nc_sections(o):
        steps.append({"op": op, "fields": f} if op == "set_owner" else {"op": op, "section": section, "fields": f})
    steps.append({"op": "commit_edit_settings"})
    return steps


def nc_diff(key, o, node):
    """Oracle for spec 13.4: (differs, writes)."""
    nc_check_options(o)
    chans = {c["index"]: c for c in node.get("channels", [])}
    want = nc_crew_channel(key)
    c0 = chans.get(0, {})
    differs = []
    for fld in ("role", "name", "psk", "position_precision", "uplink_enabled", "downlink_enabled"):
        if fld == "role":
            got = c0.get("role", "DISABLED")
        elif fld == "position_precision":
            got = c0.get("position_precision", 0) if c0.get("has_module_settings", False) else None
        elif fld in ("name", "psk"):
            got = c0.get(fld, "")
        else:
            got = c0.get(fld, False)
        if got != want[fld]:
            differs.append(f"channel[0].{fld}")
    extra = sorted(i for i, c in chans.items() if 1 <= i <= 7 and c.get("role", "DISABLED") != "DISABLED")
    differs += [f"channel[{i}].role" for i in extra]
    section_writes = []
    for op, section, f in nc_sections(o):
        if section == "owner":
            cur = node.get("owner", {})
        elif op == "set_config":
            cur = node.get("config", {}).get(section, {})
        else:
            cur = node.get("module_config", {}).get(section, {})
        bad = []
        for k, v in f.items():
            default = NC_DEFAULTS.get((section, k), "" if isinstance(v, str) else (False if isinstance(v, bool) else 0))
            if cur.get(k, default) != v:
                bad.append(f"{section}.{k}")
        differs += bad
        if bad:
            section_writes.append({"op": op, "fields": f} if op == "set_owner" else {"op": op, "section": section, "fields": f})
    writes = []
    if any(d.startswith("channel[0].") for d in differs):
        writes.append(want)
    writes += [{"op": "set_channel", "index": i, "role": "DISABLED"} for i in reversed(extra)]
    if section_writes:
        writes += [{"op": "begin_edit_settings"}] + section_writes + [{"op": "commit_edit_settings"}]
    return differs, writes


def nc_configured_node(key, pin=None, owner=None):
    """A node state that matches the plan exactly (plus unrelated fields the plan must ignore)."""
    ch = nc_crew_channel(key)
    node = {
        "channels": [{"index": 0, "role": "PRIMARY", "name": ch["name"], "psk": ch["psk"], "has_module_settings": True,
                      "position_precision": 32, "uplink_enabled": False, "downlink_enabled": False}],
        "config": {
            "device": {"role": "CLIENT", "rebroadcast_mode": "ALL"},
            "lora": {"region": "US", "use_preset": True, "modem_preset": "LONG_FAST", "hop_limit": 3, "channel_num": 20},
            "position": {"gps_mode": "ENABLED", "gps_update_interval": 120, "position_broadcast_secs": 120,
                         "position_broadcast_smart_enabled": True, "broadcast_smart_minimum_distance": 25},
            "bluetooth": {"enabled": True, "mode": "FIXED_PIN", "fixed_pin": pin if pin is not None else 123456},
        },
        "module_config": {"telemetry": {"environment_measurement_enabled": False, "environment_screen_enabled": False,
                                        "device_telemetry_enabled": True, "device_update_interval": 1800}},
        "owner": {"long_name": owner[0], "short_name": owner[1]} if owner else {"long_name": "Meshtastic cefe", "short_name": "cefe"},
    }
    return node


def nc_crew_match(key, node):
    """Spec 13.5: channel 0's name and PSK are this crew's (bytes) and its role is PRIMARY."""
    c0 = {c["index"]: c for c in node.get("channels", [])}.get(0, {})
    return (c0.get("name", "") == f"fm{key_id(key):08x}" and c0.get("psk", "") == hx(channel_psk(key))
            and c0.get("role", "DISABLED") == "PRIMARY")


def nc_complete(node):
    """The node with all 8 channel slots explicit (a missing slot becomes DISABLED), so the
    `send_gate` cases do not depend on how an implementation treats a slot the dump lacks."""
    import copy
    node = copy.deepcopy(node)
    have = {c["index"] for c in node.get("channels", [])}
    node.setdefault("channels", [])
    node["channels"] += [{"index": i, "role": "DISABLED"} for i in range(8) if i not in have]
    node["channels"].sort(key=lambda c: c["index"])
    return node


def nc_send_gate(key, node, packet, node_restarting=False):
    """Spec 13.5, refusal order: the send gate (notConfiguredForCrew), then the crew-channel rule
    (notCrewChannel), then the direct-packet rule (extraChannelEnabled), then nodeRestarting (only
    with `node_restarting`, and it refuses every packet the first three let through). `packet` =
    {portnum, to, channel} with `to` one of broadcast / own / other. Returns the refusal or None."""
    assert isinstance(node_restarting, bool)
    private_app = packet["portnum"] == 256
    direct = packet["to"] == "other"
    matches = nc_crew_match(key, node)
    if not matches and (private_app or direct):
        return "notConfiguredForCrew"
    if matches and private_app and packet["channel"] != 0:
        return "notCrewChannel"
    if direct:
        have = {c["index"]: c for c in node.get("channels", [])}
        for i in range(1, 8):
            if i not in have or have[i].get("role", "DISABLED") != "DISABLED":
                return "extraChannelEnabled"
    if node_restarting:
        return "nodeRestarting"
    return None


def nc_is_sos_channel(ch):
    """Spec 13.6 step 1: the SOS channel is role SECONDARY, name bytes 4c6f6e6746617374, psk bytes 01,
    position precision 0 (no module_settings counts as 0). Other fields do not count."""
    precision = ch.get("position_precision", 0) if ch.get("has_module_settings", False) else 0
    return (ch.get("role", "DISABLED") == "SECONDARY"
            and ch.get("name", "").encode("utf-8") == bytes.fromhex("4c6f6e6746617374")
            and bytes.fromhex(ch.get("psk", "")) == b"\x01"
            and precision == 0)


def nc_sos_precondition(node):
    """Spec 13.6 step 1 on a complete dump: 'ok' or 'extraChannelsPresent'. The crew match is not used."""
    chans = node["channels"]
    assert sorted(c["index"] for c in chans) == list(range(8)), "a precondition case lists all 8 slots"
    enabled = [c for c in chans if c["index"] >= 1 and c.get("role", "DISABLED") != "DISABLED"]
    if not enabled:
        return "ok"
    if len(enabled) == 1 and enabled[0]["index"] == 1 and nc_is_sos_channel(enabled[0]):
        return "ok"
    return "extraChannelsPresent"


def nc_connect(key, node):
    """Spec 13.5: (crew_match, writes on connect)."""
    if not nc_crew_match(key, node):
        return False, []
    chans = {c["index"]: c for c in node.get("channels", [])}
    extra = sorted(i for i, c in chans.items() if 1 <= i <= 7 and c.get("role", "DISABLED") != "DISABLED")
    return True, [{"op": "set_channel", "index": i, "role": "DISABLED"} for i in reversed(extra)]


def nc_abort(writes, fail_at, outcome=None):
    """Spec 13.4: what is sent when write `fail_at` fails. `outcome` "unknown" (the commit was handed
    over and not answered in time) gives the same `sent`; it is refused anywhere but at the commit."""
    if outcome is not None:
        if outcome != "unknown":
            raise ValueError(f"outcome must be 'unknown', got {outcome!r}")
        if writes[fail_at]["op"] != "commit_edit_settings":
            raise ValueError("outcome is only allowed with fail_at at the commit's index")
    sent = list(writes[: fail_at + 1])
    ops = [w["op"] for w in writes]
    if "begin_edit_settings" in ops and fail_at >= ops.index("begin_edit_settings"):
        sent.append(dict(NC_REBOOT))
    assert sent.count({"op": "commit_edit_settings"}) <= (1 if writes[fail_at]["op"] == "commit_edit_settings" else 0)
    return sent


COMMIT_WAIT_MS = 10_000  # spec 13.4, "The commit"


def nc_commit_outcome(answer, link_lost_at_ms):
    """Spec 13.4, "The commit": delivered when `res` is 0 and the answer came at most 10 000 ms
    after the hand-over and, if the link was lost, not after the loss; failed for a non-zero `res`
    under the same time conditions; unknown otherwise."""
    if answer is None:
        return "unknown"
    in_time = answer["at_ms"] <= COMMIT_WAIT_MS and (link_lost_at_ms is None or answer["at_ms"] <= link_lost_at_ms)
    if not in_time:
        return "unknown"
    return "delivered" if answer["res"] == 0 else "failed"


def nc_with_planned_telemetry(node):
    """Phase 2b review nodes predate the device telemetry fields: give them the planned values
    (when absent) so each case keeps testing what it was written for."""
    import copy
    node = copy.deepcopy(node)
    t = node.setdefault("module_config", {}).setdefault("telemetry", {})
    t.setdefault("device_telemetry_enabled", True)
    t.setdefault("device_update_interval", 1800)
    return node


def nc_public_channel(index, name, precision):
    return {"index": index, "role": "PRIMARY" if index == 0 else "SECONDARY", "name": name, "psk": "01",
            "has_module_settings": True, "position_precision": precision,
            "uplink_enabled": False, "downlink_enabled": False}


def nc_review_cases(k1_psk):
    """Inputs proposed by the Phase 2b exit review (meshkit-spec-adversary), all with crew key K1.
    Expected outputs come from nc_plan / nc_diff; the listed differs and error codes are asserted."""
    return {'plan': [('owner_long_39_bytes_nfd_kept',
               {'owner_long_name': 'ééééééééééééé', 'owner_short_name': 'é'}),
              ('owner_non_ascii_whitespace_only_allowed',
               {'owner_long_name': '\xa0', 'owner_short_name': '\u3000'}),
              ('owner_nel_only_allowed', {'owner_long_name': '\x85', 'owner_short_name': '\x85'}),
              ('owner_long_39_bytes_4byte_tail',
               {'owner_long_name': 'LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL😀', 'owner_short_name': 'A'}),
              ('owner_bom_and_noncharacter_kept',
               {'owner_long_name': '\ufeffA\uffff', 'owner_short_name': '\ufeff'}),
              ('owner_space_with_one_visible_char', {'owner_long_name': '   x   ', 'owner_short_name': ' x '})],
     'plan_errors': [('pin_uint32_wrap', {'ble_pin': 4_295_072_007}, 'badPin'),
                     ('pin_negative_wrap', {'ble_pin': -4_294_862_585}, 'badPin'),
                     ('pin_one_below_min_with_valid_owner',
                      {'ble_pin': 99_999, 'owner_long_name': 'A', 'owner_short_name': 'A'},
                      'badPin'),
                     ('owner_long_40_bytes_nfd',
                      {'owner_long_name': 'ééééééééééééée', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_short_5_bytes_combining',
                      {'owner_long_name': 'A', 'owner_short_name': 'ABĆ'},
                      'badOwnerName'),
                     ('owner_long_40_bytes_4byte_tail',
                      {'owner_long_name': 'LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL😀', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_unit_separator',
                      {'owner_long_name': 'A\x1f', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_single_space',
                      {'owner_long_name': ' ', 'owner_short_name': 'A'},
                      'badOwnerName'),
                     ('owner_long_all_ascii_whitespace',
                      {'owner_long_name': ' \t\n\x0b\x0c\r', 'owner_short_name': 'A'},
                      'badOwnerName')],
     'diff': [('channel0_no_module_settings_precision_32',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': False,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_has_module_settings_absent_precision_32',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_module_settings_present_precision_absent',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].position_precision']),
              ('channel0_missing_crew_primary_at_1',
               {},
               {'channels': [{'index': 1,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].role',
                'channel[0].name',
                'channel[0].psk',
                'channel[0].position_precision',
                'channel[1].role']),
              ('all_seven_extras',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False},
                             {'index': 1, 'role': 'SECONDARY', 'name': 'c1', 'psk': '01'},
                             {'index': 2, 'role': 'SECONDARY', 'name': 'c2', 'psk': '01'},
                             {'index': 3, 'role': 'SECONDARY', 'name': 'c3', 'psk': '01'},
                             {'index': 4, 'role': 'SECONDARY', 'name': 'c4', 'psk': '01'},
                             {'index': 5, 'role': 'SECONDARY', 'name': 'c5', 'psk': '01'},
                             {'index': 6, 'role': 'SECONDARY', 'name': 'c6', 'psk': '01'},
                             {'index': 7, 'role': 'SECONDARY', 'name': 'c7', 'psk': '01'}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[1].role',
                'channel[2].role',
                'channel[3].role',
                'channel[4].role',
                'channel[5].role',
                'channel[6].role',
                'channel[7].role']),
              ('dump_channels_unordered_second_primary',
               {},
               {'channels': [{'index': 6, 'role': 'SECONDARY', 'name': 'b', 'psk': '01'},
                             {'index': 3, 'role': 'PRIMARY', 'name': 'a', 'psk': '01'},
                             {'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[3].role', 'channel[6].role']),
              ('owner_absent_owner_given',
               {'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}}},
               ['owner.long_name', 'owner.short_name']),
              ('owner_absent_owner_not_given',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}}},
               []),
              ('owner_short_name_differs_only',
               {'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Crew tracker A', 'short_name': 'FST'}},
               ['owner.short_name']),
              ('unplanned_sections_and_channel_keys_ignored',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False,
                              'is_muted': True,
                              'id': 7}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456},
                           'display': {'screen_on_secs': 60},
                           'power': {'is_power_saving': True},
                           'security': {'private_key': "11" * 32,
                                        'is_managed': False}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False},
                                  'mqtt': {'enabled': True}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               []),
              ('absent_enum_fields_are_value_0',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {},
                           'lora': {'region': 'US', 'use_preset': True, 'hop_limit': 3, 'channel_num': 20},
                           'position': {'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['position.gps_mode']),
              ('readback_after_empty_state_writes',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN'}}},
               []),
              ('channel0_psk_empty',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': '',
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].psk']),
              ('channel0_name_trailing_nul',
               {},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63\x00',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].name']),
              ('bluetooth_no_pin_mode_pin_matches',
               {'ble_pin': 104_711},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': False,
                              'downlink_enabled': False}],
                'config': {'device': {'role': 'CLIENT', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 3,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 25},
                           'bluetooth': {'enabled': True, 'mode': 'NO_PIN', 'fixed_pin': 104_711}},
                'module_config': {'telemetry': {'environment_measurement_enabled': False,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['bluetooth.mode']),
              ('every_operation_differs',
               {'ble_pin': 104_711, 'owner_long_name': 'Crew tracker A', 'owner_short_name': 'FSTA'},
               {'channels': [{'index': 0,
                              'role': 'PRIMARY',
                              'name': 'fm4febea63',
                              'psk': k1_psk,
                              'has_module_settings': True,
                              'position_precision': 32,
                              'uplink_enabled': True,
                              'downlink_enabled': False},
                             {'index': 4, 'role': 'SECONDARY', 'name': 'z', 'psk': '01'}],
                'config': {'device': {'role': 'ROUTER', 'rebroadcast_mode': 'ALL'},
                           'lora': {'region': 'US',
                                    'use_preset': True,
                                    'modem_preset': 'LONG_FAST',
                                    'hop_limit': 4,
                                    'channel_num': 20},
                           'position': {'gps_mode': 'ENABLED',
                                        'gps_update_interval': 120,
                                        'position_broadcast_secs': 120,
                                        'position_broadcast_smart_enabled': True,
                                        'broadcast_smart_minimum_distance': 100},
                           'bluetooth': {'enabled': False, 'mode': 'FIXED_PIN', 'fixed_pin': 123_456}},
                'module_config': {'telemetry': {'environment_measurement_enabled': True,
                                                'environment_screen_enabled': False}},
                'owner': {'long_name': 'Meshtastic cefe', 'short_name': 'cefe'}},
               ['channel[0].uplink_enabled',
                'channel[4].role',
                'device.role',
                'lora.hop_limit',
                'position.broadcast_smart_minimum_distance',
                'bluetooth.enabled',
                'bluetooth.fixed_pin',
                'telemetry.environment_measurement_enabled',
                'owner.long_name',
                'owner.short_name'])]}


def gen_node_config():
    import copy

    doc = {"format": 1, "layout": "crew-only", "plan": [], "plan_errors": [], "diff": [], "connect": [],
           "transaction_abort": [], "send_gate": [], "commit_outcome": [], "sos": {}, "sos_precondition": []}
    pin_a = 100000 + 4711
    owner_utf8 = "Zo\u00eb's \u2764 tracker"  # 2-byte and 3-byte sequences

    def with_pin_rule(o, default_pin=None):
        o = dict(o)
        if "ble_pin" not in o and NC_DEV_PIN not in o:
            if default_pin is not None:
                o["ble_pin"] = default_pin
            else:
                o[NC_DEV_PIN] = True
        return o

    def plan(name, key, o):
        o = with_pin_rule(o)
        doc["plan"].append({"name": name, "crew_key": hx(key), "options": o, "steps": nc_plan(key, o)})

    plan("development_option_no_pin", K1, {})
    plan("development_option_no_pin_other_key", K3, {})
    plan("key_id_zero", K0, {})
    plan("key_id_leading_zeros", KZ4, {})
    plan("ble_pin", K1, {"ble_pin": pin_a})
    plan("ble_pin_minimum", K1, {"ble_pin": 100_000})
    plan("ble_pin_maximum", K2, {"ble_pin": 999_999})
    plan("owner", K1, {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"})
    plan("ble_pin_and_owner", K2, {"ble_pin": pin_a, "owner_long_name": "Crew tracker B", "owner_short_name": "FSTB"})
    long39 = "L" * 38 + "x"
    plan("owner_limits_ascii", K1, {"owner_long_name": long39, "owner_short_name": "ABCD"})
    plan("owner_limits_utf8", K1, {"owner_long_name": "\u00e9" * 19 + "e", "owner_short_name": "\U0001F600"})
    plan("owner_multibyte", K3, {"owner_long_name": owner_utf8, "owner_short_name": "Zo\u00eb"})
    plan("owner_leading_space_kept", K1, {"owner_long_name": " A", "owner_short_name": "B "})
    plan("owner_c1_control_allowed", K1, {"owner_long_name": "A\u0085B", "owner_short_name": "AB"})
    plan("ble_pin_with_development_option_uses_pin", K1, {"ble_pin": pin_a, NC_DEV_PIN: True})
    plan("ble_pin_123457", K1, {"ble_pin": 123_457})
    plan("ble_pin_123455", K1, {"ble_pin": 123_455})
    for c in doc["plan"]:
        assert c["steps"][0]["name"] == f"fm{key_id(bytes.fromhex(c['crew_key'])):08x}"
    assert doc["plan"][2]["steps"][0]["name"] == "fm00000000"

    def err(name, o, code, key=K1):
        # Errors after the PIN check get a valid PIN, so they test what they name.
        if code != "missingPin":
            o = with_pin_rule(o, default_pin=pin_a)
        try:
            nc_plan(key, o)
        except NodeConfigError as e:
            assert str(e) == code, (name, str(e))
        else:
            raise AssertionError(name)
        doc["plan_errors"].append({"name": name, "crew_key": hx(key), "options": o, "expect_error": code})

    err("pin_missing", {}, "missingPin")
    err("pin_missing_with_valid_owner", {"owner_long_name": "A", "owner_short_name": "A"}, "missingPin")
    err("pin_missing_checked_before_owner", {"owner_long_name": "", "owner_short_name": ""}, "missingPin")
    err("pin_firmware_default_123456", {"ble_pin": 123_456}, "badPin")
    err("pin_firmware_default_with_development_option", {"ble_pin": 123_456, NC_DEV_PIN: True}, "badPin")
    err("pin_five_digits", {"ble_pin": 99999}, "badPin")
    err("pin_seven_digits", {"ble_pin": 1000000}, "badPin")
    err("pin_zero", {"ble_pin": 0}, "badPin")
    err("pin_negative", {"ble_pin": -123456}, "badPin")
    err("pin_leading_zero_value", {"ble_pin": 12345}, "badPin")
    err("pin_checked_before_owner", {"ble_pin": 5, "owner_long_name": "", "owner_short_name": ""}, "badPin")
    for pin in (99999, 1000000, 0):
        err(f"pin_{pin}_with_development_option", {"ble_pin": pin, NC_DEV_PIN: True}, "badPin")
    err("pin_bad_before_owner_with_development_option", {"ble_pin": 123_456, NC_DEV_PIN: True, "owner_long_name": "A"}, "badPin")
    err("owner_long_only_with_development_option", {NC_DEV_PIN: True, "owner_long_name": "A"}, "badOwnerName")
    err("owner_short_only_with_development_option", {NC_DEV_PIN: True, "owner_short_name": "A"}, "badOwnerName")
    err("owner_whitespace_with_development_option", {NC_DEV_PIN: True, "owner_long_name": "  ", "owner_short_name": "A"},
        "badOwnerName")
    err("pin_int64_max", {"ble_pin": (1 << 63) - 1}, "badPin")
    err("pin_int64_min", {"ble_pin": -(1 << 63)}, "badPin")
    err("pin_123456_plus_2pow32", {"ble_pin": 123_456 + (1 << 32)}, "badPin")
    err("owner_long_only", {"owner_long_name": "A"}, "badOwnerName")
    err("owner_short_only", {"owner_short_name": "A"}, "badOwnerName")
    err("owner_long_empty", {"owner_long_name": "", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_empty", {"owner_long_name": "A", "owner_short_name": ""}, "badOwnerName")
    err("owner_long_40_bytes", {"owner_long_name": "L" * 40, "owner_short_name": "A"}, "badOwnerName")
    err("owner_long_40_bytes_utf8", {"owner_long_name": "\u00e9" * 20, "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_5_bytes", {"owner_long_name": "A", "owner_short_name": "ABCDE"}, "badOwnerName")
    err("owner_short_5_bytes_utf8", {"owner_long_name": "A", "owner_short_name": "a\U0001F600"}, "badOwnerName")
    err("owner_long_whitespace_only", {"owner_long_name": " \t ", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_whitespace_only", {"owner_long_name": "A", "owner_short_name": "  "}, "badOwnerName")
    err("owner_long_control", {"owner_long_name": "A\u0007B", "owner_short_name": "A"}, "badOwnerName")
    err("owner_long_del", {"owner_long_name": "A\u007f", "owner_short_name": "A"}, "badOwnerName")
    err("owner_short_newline", {"owner_long_name": "A", "owner_short_name": "A\n"}, "badOwnerName")
    err("owner_short_nul", {"owner_long_name": "A", "owner_short_name": "A\u0000"}, "badOwnerName")

    def diff(name, node, o=None, key=K1, expect_differs=None):
        o = with_pin_rule(o or {})
        d, w = nc_diff(key, o, node)
        if expect_differs is not None:
            assert d == expect_differs, (name, d)
        doc["diff"].append({"name": name, "crew_key": hx(key), "options": o, "node": node, "differs": d, "writes": w})

    good = nc_configured_node(K1)
    diff("configured_nothing_to_write", good, expect_differs=[])
    diff("configured_with_pin_option_matching", nc_configured_node(K1, pin=pin_a), {"ble_pin": pin_a}, expect_differs=[])
    diff("configured_pin_not_given_any_pin_ok", nc_configured_node(K1, pin=999_999), expect_differs=[])
    n = nc_configured_node(K1, pin=123_456)
    diff("pin_differs", n, {"ble_pin": pin_a}, expect_differs=["bluetooth.fixed_pin"])
    diff("configured_owner_matching", nc_configured_node(K1, owner=("Crew tracker A", "FSTA")),
         {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"}, expect_differs=[])
    diff("owner_long_name_differs", nc_configured_node(K1, owner=("Crew tracker", "FSTA")),
         {"owner_long_name": "Crew tracker A", "owner_short_name": "FSTA"}, expect_differs=["owner.long_name"])
    diff("owner_not_given_any_owner_ok", nc_configured_node(K1, owner=("Anything", "ANY")), expect_differs=[])

    # Factory T1000-E after region US (docs/hardware.md step 3 defaults).
    factory = {
        "channels": [{"index": 0, "role": "PRIMARY", "name": "", "psk": "01", "has_module_settings": True,
                      "position_precision": 13}],
        "config": {
            "device": {"role": "CLIENT", "rebroadcast_mode": "ALL"},
            "lora": {"region": "US", "use_preset": True, "modem_preset": "LONG_FAST", "hop_limit": 3, "channel_num": 0},
            "position": {"gps_mode": "ENABLED", "gps_update_interval": 120, "position_broadcast_secs": 3600,
                         "position_broadcast_smart_enabled": True, "broadcast_smart_minimum_distance": 100},
            "bluetooth": {"enabled": True, "mode": "FIXED_PIN", "fixed_pin": 123_456},
        },
        "module_config": {"telemetry": {"device_update_interval": 2_147_483_647}},
        "owner": {"long_name": "Meshtastic cefe", "short_name": "cefe"},
    }
    diff("factory_t1000e_region_us", factory, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
        "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance",
        "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    diff("factory_t1000e_with_pin", factory, {"ble_pin": pin_a}, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
        "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance",
        "bluetooth.fixed_pin", "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    f2 = copy.deepcopy(factory)
    f2["config"]["lora"]["region"] = "UNSET"
    diff("factory_region_unset", f2, {"ble_pin": pin_a, "owner_long_name": "FSTA", "owner_short_name": "FSTA"})
    diff("empty_state_everything_differs", {})
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 3600
    diff("firmware_coerced_interval_3600", n, expect_differs=["position.position_broadcast_secs"])
    # A node set up before P3-18 (plan value 600 s): only the broadcast interval differs.
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 600
    diff("configured_before_p3_18_broadcast_600", n, expect_differs=["position.position_broadcast_secs"])
    w = doc["diff"][-1]["writes"]
    assert [x["op"] for x in w] == ["begin_edit_settings", "set_config", "commit_edit_settings"]
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    diff("sos_channel_left_over", n, expect_differs=["channel[1].role"])
    n = copy.deepcopy(good)
    n["channels"] += [nc_public_channel(1, "LongFast", 0), nc_public_channel(2, "x", 0),
                      {"index": 3, "role": "DISABLED"}, nc_public_channel(5, "y", 13)]
    diff("extra_channels_removed_highest_first", n, expect_differs=["channel[1].role", "channel[2].role", "channel[5].role"])
    assert [w["index"] for w in doc["diff"][-1]["writes"]] == [5, 2, 1]
    n = copy.deepcopy(good)
    n["channels"].append({"index": 7, "role": "SECONDARY"})
    diff("extra_channel_at_index_7_without_settings", n, expect_differs=["channel[7].role"])
    n = copy.deepcopy(good)
    n["channels"].append({"index": 4, "role": "DISABLED", "name": "old", "psk": "01"})
    diff("disabled_channel_with_settings_ignored", n, expect_differs=[])
    # Phase 0 layouts that crew-only supersedes.
    crew = {k: v for k, v in good["channels"][0].items()}
    n = copy.deepcopy(good)
    n["channels"] = [nc_public_channel(0, "", 0), dict(crew, index=1, role="SECONDARY")]
    diff("old_layout_secondary", n, expect_differs=[
        "channel[0].name", "channel[0].psk", "channel[0].position_precision", "channel[1].role"])
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    diff("old_layout_primary", n, expect_differs=["channel[1].role"])
    # Channel 0 details.
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    diff("crew_channel_psk_is_raw_crew_key_draft1", n, expect_differs=["channel[0].psk"])
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(channel_psk(K1)[:16])
    diff("crew_channel_psk_aes128_prefix", n, expect_differs=["channel[0].psk"])
    n = copy.deepcopy(good)
    n["channels"][0]["has_module_settings"] = False
    n["channels"][0]["position_precision"] = 0
    diff("crew_channel_without_module_settings", n, expect_differs=["channel[0].position_precision"])
    n = copy.deepcopy(good)
    n["channels"][0]["position_precision"] = 31
    diff("crew_channel_precision_31", n, expect_differs=["channel[0].position_precision"])
    n = copy.deepcopy(good)
    n["channels"][0]["uplink_enabled"] = True
    n["channels"][0]["downlink_enabled"] = True
    diff("crew_channel_mqtt_flags", n, expect_differs=["channel[0].uplink_enabled", "channel[0].downlink_enabled"])
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "SECONDARY"
    diff("crew_channel_role_secondary", n, expect_differs=["channel[0].role"])
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    diff("crew_channel_disabled", n, expect_differs=["channel[0].role"])
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = "FM" + n["channels"][0]["name"][2:]
    diff("crew_channel_name_case_differs", n, expect_differs=["channel[0].name"])
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    diff("other_crew_on_channel_0", n, expect_differs=["channel[0].name", "channel[0].psk"])
    # Config sections.
    n = copy.deepcopy(good)
    n["config"]["device"]["role"] = "CLIENT_MUTE"
    n["module_config"]["telemetry"]["environment_screen_enabled"] = True
    diff("device_role_and_telemetry", n, expect_differs=["device.role", "telemetry.environment_screen_enabled"])
    n = copy.deepcopy(good)
    n["config"]["device"]["rebroadcast_mode"] = "LOCAL_ONLY"
    diff("rebroadcast_local_only", n, expect_differs=["device.rebroadcast_mode"])
    n = copy.deepcopy(good)
    n["config"]["lora"] = {"region": "US", "use_preset": False, "modem_preset": "LONG_FAST", "hop_limit": 7, "channel_num": 20}
    diff("lora_custom_and_hops", n, expect_differs=["lora.use_preset", "lora.hop_limit"])
    n = copy.deepcopy(good)
    n["config"]["lora"]["modem_preset"] = "MEDIUM_FAST"
    n["config"]["lora"]["region"] = "EU_868"
    diff("lora_other_region_and_preset", n, expect_differs=["lora.region", "lora.modem_preset"])
    n = copy.deepcopy(good)
    del n["config"]["lora"]["modem_preset"]
    diff("lora_absent_preset_is_long_fast", n, expect_differs=[])
    n = copy.deepcopy(good)
    n["config"]["position"]["gps_mode"] = "NOT_PRESENT"
    n["config"]["position"]["position_broadcast_smart_enabled"] = False
    n["config"]["position"]["gps_update_interval"] = 30
    diff("position_three_fields", n, expect_differs=[
        "position.gps_mode", "position.gps_update_interval", "position.position_broadcast_smart_enabled"])
    n = copy.deepcopy(good)
    n["config"]["bluetooth"] = {"enabled": False, "mode": "RANDOM_PIN", "fixed_pin": pin_a}
    diff("bluetooth_off_random_pin", n, {"ble_pin": pin_a}, expect_differs=["bluetooth.enabled", "bluetooth.mode"])
    n = copy.deepcopy(good)
    del n["config"]["bluetooth"]
    diff("bluetooth_section_absent", n, expect_differs=["bluetooth.enabled", "bluetooth.mode"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"] = {"environment_measurement_enabled": True, "environment_screen_enabled": False,
                                       "device_telemetry_enabled": True, "device_update_interval": 1800}
    diff("telemetry_environment_on", n, expect_differs=["telemetry.environment_measurement_enabled"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"]["device_telemetry_enabled"] = False
    n["module_config"]["telemetry"]["device_update_interval"] = 2_147_483_647
    diff("device_telemetry_factory_never", n, {"ble_pin": 123_457},
         expect_differs=["bluetooth.fixed_pin", "telemetry.device_telemetry_enabled", "telemetry.device_update_interval"])
    n = copy.deepcopy(good)
    n["module_config"]["telemetry"]["device_update_interval"] = 900
    diff("device_telemetry_interval_900", n, expect_differs=["telemetry.device_update_interval"])
    n = copy.deepcopy(good)
    del n["module_config"]["telemetry"]["device_update_interval"]
    diff("device_telemetry_interval_absent_is_zero", n, expect_differs=["telemetry.device_update_interval"])
    diff("configured_with_pin_but_node_has_default_pin", nc_configured_node(K1), {"ble_pin": pin_a},
         expect_differs=["bluetooth.fixed_pin"])
    n = copy.deepcopy(good)
    n["config"]["lora"]["tx_power"] = 30
    n["config"]["device"]["node_info_broadcast_secs"] = 10800
    n["config"]["position"]["broadcast_smart_minimum_interval_secs"] = 30
    diff("unplanned_fields_ignored", n, expect_differs=[])
    n = copy.deepcopy(good)
    n["owner"] = {"long_name": "\u00c5sa", "short_name": "A\u030asa"[:2]}
    diff("owner_bytes_compared_not_normalised",
         n, {"owner_long_name": "A\u030asa", "owner_short_name": "A\u030a"}, expect_differs=["owner.long_name"])
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    n["channels"].append(nc_public_channel(2, "LongFast", 0))
    n["config"]["position"]["position_broadcast_secs"] = 900
    diff("channel_removal_and_transaction", n)
    w = doc["diff"][-1]["writes"]
    assert [x["op"] for x in w] == ["set_channel", "set_channel", "begin_edit_settings", "set_config", "commit_edit_settings"]

    # Readbacks are the same computation: every plan applied to its state reads back clean.
    for c in doc["diff"]:
        assert c["writes"] == [] or c["differs"], c["name"]

    review = nc_review_cases(hx(channel_psk(K1)))
    for name, o in review["plan"]:
        plan(name, K1, o)
    for name, o, code in review["plan_errors"]:
        err(name, o, code)
    for name, o, node, expect in review["diff"]:
        diff(name, nc_with_planned_telemetry(node), o, expect_differs=expect)

    n = copy.deepcopy(good)
    n["config"]["bluetooth"] = {"enabled": True, "mode": "NO_PIN", "fixed_pin": 0}
    diff("development_option_keeps_stored_pin_zero", n, {NC_DEV_PIN: True}, expect_differs=["bluetooth.mode"])

    # Spec 13.5: removal on connect only on this crew's node.
    def connect(name, node, key=K1, expect_match=None):
        match, writes = nc_connect(key, node)
        if expect_match is not None:
            assert match == expect_match, name
        doc["connect"].append({"name": name, "crew_key": hx(key), "node": node, "crew_match": match, "writes": writes})

    connect("crew_node_nothing_to_remove", good, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("crew_node_sos_channel_left_over", n, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"] += [nc_public_channel(1, "LongFast", 0), nc_public_channel(2, "x", 0),
                      {"index": 3, "role": "DISABLED", "name": "old", "psk": "01"}, nc_public_channel(5, "y", 13),
                      {"index": 7, "role": "SECONDARY"}]
    connect("crew_node_extras_removed_highest_first", n, expect_match=True)
    assert [w["index"] for w in doc["connect"][-1]["writes"]] == [7, 5, 2, 1]
    n = copy.deepcopy(n)
    n["channels"][0]["role"] = "SECONDARY"
    n["channels"][0]["position_precision"] = 0
    n["config"] = {}
    connect("crew_match_role_secondary_does_not_match", n, expect_match=False)
    n = copy.deepcopy(n)
    n["channels"][0]["role"] = "PRIMARY"
    connect("crew_match_ignores_other_settings", n, expect_match=True)
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("slot0_disabled_with_crew_name_and_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0].pop("role")
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("slot0_role_absent_with_crew_name_and_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    n["channels"].append(nc_public_channel(1, "private", 0))
    connect("other_crew_node_untouched", n, expect_match=False)
    connect("other_crew_node_is_that_crews", n, key=K2, expect_match=True)
    f3 = copy.deepcopy(factory)
    f3["channels"].append(nc_public_channel(1, "family", 0))
    connect("factory_node_untouched", f3, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(K1)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("name_matches_psk_is_raw_crew_key", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = "FM" + n["channels"][0]["name"][2:]
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("psk_matches_name_case_differs", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"][0]["psk"] = hx(channel_psk(K1)[:16])
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("psk_prefix_only", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"] = [nc_public_channel(1, "LongFast", 0), dict(good["channels"][0], index=2, role="SECONDARY")]
    connect("crew_channel_not_at_index_0", n, expect_match=False)
    connect("empty_state", {}, expect_match=False)
    connect("key_id_zero_crew_node", nc_configured_node(K0), key=K0, expect_match=True)
    n = nc_configured_node(K0)
    n["channels"].append(nc_public_channel(4, "LongFast", 0))
    connect("key_id_zero_crew_node_with_extra", n, key=K0, expect_match=True)
    # Phase 2c spec adversary: near misses of the name and PSK compare as bytes.
    def near_miss(name, field, value, key=K1):
        n = copy.deepcopy(nc_configured_node(key))
        n["channels"][0][field] = value
        n["channels"].append(nc_public_channel(1, "LongFast", 0))
        connect(name, n, key=key, expect_match=False)

    crew_name = f"fm{key_id(K1):08x}"
    near_miss("name_trailing_nul", "name", crew_name + "\u0000")
    upper_key = next(k for k in (K1, K2, K3) if f"{key_id(k):08x}" != f"{key_id(k):08X}")
    near_miss("name_key_id_hex_uppercase", "name", "fm" + f"{key_id(upper_key):08X}", key=upper_key)
    near_miss("name_without_fm_prefix", "name", crew_name[2:])
    near_miss("psk_crew_psk_plus_one_byte", "psk", hx(channel_psk(K1)) + "00")
    near_miss("psk_is_envelope_key", "psk", hx(envelope_key(K1)))
    near_miss("psk_empty", "psk", "")
    near_miss("psk_default_01", "psk", "01")
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    connect("other_crew_name_this_crew_psk", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"] = [{"index": 0, "role": "PRIMARY"}, nc_public_channel(1, "LongFast", 0)]
    connect("slot0_role_only_no_settings", n, expect_match=False)
    n = copy.deepcopy(good)
    n["channels"].append(dict(nc_public_channel(3, "x", 0), role="PRIMARY"))
    connect("second_primary_at_index_3_removed", n, expect_match=True)
    assert [w["index"] for w in doc["connect"][-1]["writes"]] == [3]

    # Spec 13.4: a failed write inside the transaction is discarded by a reboot, never committed.
    def abort(name, node, o=None, key=K1, fail_ats=None):
        o = with_pin_rule(o or {})
        _, writes = nc_diff(key, o, node)
        assert writes, name
        for fail_at in (range(len(writes)) if fail_ats is None else fail_ats):
            doc["transaction_abort"].append({
                "name": f"{name}_fail_at_{fail_at}", "crew_key": hx(key), "options": o, "node": node,
                "fail_at": fail_at, "sent": nc_abort(writes, fail_at)})

    n = copy.deepcopy(factory)
    n["channels"].append(nc_public_channel(2, "LongFast", 0))
    abort("factory_with_extra_channel", n, {"ble_pin": pin_a, "owner_long_name": "FSTA", "owner_short_name": "FSTA"})
    n = copy.deepcopy(good)
    n["config"]["position"]["position_broadcast_secs"] = 3600
    abort("only_transaction", n)
    abort("only_channel_writes", copy.deepcopy(doc["connect"][2]["node"]), fail_ats=[0, 1])
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    n["module_config"]["telemetry"]["device_update_interval"] = 900
    abort("crew_node_removal_then_telemetry", n, {NC_DEV_PIN: True})
    abort("pin_only_differs", copy.deepcopy(good), {"ble_pin": 104711})  # check-secrets: allow
    for c in doc["transaction_abort"]:
        sent_ops = [w["op"] for w in c["sent"]]
        assert "commit_edit_settings" not in sent_ops[:-2] or sent_ops[-2] == "commit_edit_settings", c["name"]

    # Draft 7 (spec 13.4, "The commit"): a commit handed over and not answered in time is not a failure
    # of the write, but the client treats it as one: the same `sent`. One duplicate of every case
    # whose failing write is the commit, with "outcome":"unknown".
    failed_commit = [c for c in doc["transaction_abort"]
                     if nc_diff(bytes.fromhex(c["crew_key"]), c["options"], c["node"])[1][c["fail_at"]]["op"]
                     == "commit_edit_settings"]
    assert len(failed_commit) >= 4, len(failed_commit)
    for c in failed_commit:
        writes = nc_diff(bytes.fromhex(c["crew_key"]), c["options"], c["node"])[1]
        assert c["name"].endswith(f"_fail_at_{c['fail_at']}") and c["fail_at"] == len(writes) - 1, c["name"]
        unknown = dict(copy.deepcopy(c), name=c["name"][: -len(f"_fail_at_{c['fail_at']}")] + "_commit_unknown",
                       outcome="unknown", sent=nc_abort(writes, c["fail_at"], outcome="unknown"))
        assert unknown["sent"] == c["sent"], c["name"]
        doc["transaction_abort"].append(unknown)
    # The generator refuses `outcome` anywhere but at the commit (and any value but "unknown").
    for bad_at, bad_outcome in ((0, "unknown"), (len(writes) - 2, "unknown"), (len(writes) - 1, "failed"),
                                (len(writes) - 1, "delivered")):
        try:
            nc_abort(writes, bad_at, outcome=bad_outcome)
        except ValueError:
            pass
        else:
            raise AssertionError(f"nc_abort accepted outcome {bad_outcome!r} at {bad_at}")

    # Spec 13.5 send gate: PRIVATE_APP and direct packets need the crew match; own-node packets
    # and the SOS text never do; the extra-channel rule for direct packets still applies.
    packets = {
        "envelope_broadcast_ch0": {"portnum": 256, "to": "broadcast", "channel": 0},
        "envelope_broadcast_ch1": {"portnum": 256, "to": "broadcast", "channel": 1},
        "private_app_direct": {"portnum": 256, "to": "other", "channel": 0},
        "private_app_to_own_node": {"portnum": 256, "to": "own", "channel": 0},
        "position_request_direct": {"portnum": 3, "to": "other", "channel": 0},
        "text_direct": {"portnum": 1, "to": "other", "channel": 0},
        "sos_text_broadcast_ch1": {"portnum": 1, "to": "broadcast", "channel": 1},
        "admin_to_own_node": {"portnum": 6, "to": "own", "channel": 0},
    }

    def gate(name, node, packet_name, key=K1, expect=None, complete=True, restarting=None):
        """`restarting` None leaves `node_restarting` out of the case (it means false); True or False writes it."""
        node = {"channels": (nc_complete(node) if complete else node).get("channels", [])}  # only channels matter here
        packet = packets[packet_name]
        refusal = nc_send_gate(key, node, packet, bool(restarting))
        assert refusal == expect, (name, packet_name, refusal, expect)
        case = {"name": f"{name}__{packet_name}", "crew_key": hx(key), "node": node, "packet": packet}
        if restarting is not None:
            case["node_restarting"] = restarting
        case["refusal"] = refusal
        doc["send_gate"].append(case)

    gate_nodes = {}
    gate_nodes["crew_node"] = copy.deepcopy(good)
    gate_nodes["factory_node"] = copy.deepcopy(factory)
    n = copy.deepcopy(good)
    n["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    n["channels"][0]["psk"] = hx(channel_psk(K2))
    gate_nodes["other_crew_node"] = n
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "DISABLED"
    gate_nodes["slot0_disabled_crew_name_and_psk"] = n
    n = copy.deepcopy(good)
    n["channels"][0]["role"] = "SECONDARY"
    gate_nodes["slot0_secondary_crew_name_and_psk"] = n
    gate_nodes["empty_node"] = {}
    for node_name, expect_ok in (("crew_node", True), ("factory_node", False), ("other_crew_node", False),
                                 ("slot0_disabled_crew_name_and_psk", False),
                                 ("slot0_secondary_crew_name_and_psk", False), ("empty_node", False)):
        for packet_name in packets:
            gated = packets[packet_name]["portnum"] == 256 or packets[packet_name]["to"] == "other"
            # Draft 6 crew-channel rule: PRIVATE_APP on a channel other than 0 on a matching node.
            wrong_channel = packets[packet_name]["portnum"] == 256 and packets[packet_name]["channel"] != 0
            gate(node_name, gate_nodes[node_name], packet_name,
                 expect=("notConfiguredForCrew" if gated and not expect_ok
                         else "notCrewChannel" if wrong_channel and expect_ok else None))
    # An enabled extra channel (an SOS in progress or a leftover): direct packets are refused
    # for that reason on a crew node, and for the crew gate first on any other node.
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("crew_node_with_sos_channel", n, "private_app_direct", expect="extraChannelEnabled")
    gate("crew_node_with_sos_channel", n, "position_request_direct", expect="extraChannelEnabled")
    gate("crew_node_with_sos_channel", n, "envelope_broadcast_ch0")
    gate("crew_node_with_sos_channel", n, "sos_text_broadcast_ch1")
    gate("crew_node_with_sos_channel", n, "admin_to_own_node")
    f4 = copy.deepcopy(factory)
    f4["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("factory_node_with_extra_channel", f4, "text_direct", expect="notConfiguredForCrew")
    # Draft 6 crew-channel rule (spec 13.5): a PRIVATE_APP packet on a channel other than 0 is refused on a
    # crew node whatever its `to`; it comes after the send gate and before the direct-packet rule.
    for ch in (1, 2, 7):
        packets[f"envelope_broadcast_ch{ch}"] = {"portnum": 256, "to": "broadcast", "channel": ch}
        packets[f"private_app_to_own_node_ch{ch}"] = {"portnum": 256, "to": "own", "channel": ch}
        packets[f"private_app_direct_ch{ch}"] = {"portnum": 256, "to": "other", "channel": ch}
    packets["position_broadcast_ch1"] = {"portnum": 3, "to": "broadcast", "channel": 1}
    packets["admin_to_own_node_ch1"] = {"portnum": 6, "to": "own", "channel": 1}
    packets["text_direct_ch1"] = {"portnum": 1, "to": "other", "channel": 1}
    packets["portnum_255_broadcast_ch1"] = {"portnum": 255, "to": "broadcast", "channel": 1}
    packets["portnum_257_broadcast_ch1"] = {"portnum": 257, "to": "broadcast", "channel": 1}
    for ch in (2, 7):
        gate("crew_node", good, f"envelope_broadcast_ch{ch}", expect="notCrewChannel")
    for ch in (1, 2, 7):
        gate("crew_node", good, f"private_app_to_own_node_ch{ch}", expect="notCrewChannel")
        gate("crew_node", good, f"private_app_direct_ch{ch}", expect="notCrewChannel")
    n = copy.deepcopy(good)
    n["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("crew_node_with_sos_channel", n, "envelope_broadcast_ch1", expect="notCrewChannel")
    gate("crew_node_with_sos_channel", n, "private_app_to_own_node_ch1", expect="notCrewChannel")
    # notCrewChannel wins over extraChannelEnabled for a direct PRIVATE_APP packet.
    gate("crew_node_with_sos_channel", n, "private_app_direct_ch1", expect="notCrewChannel")
    gate("crew_node_with_sos_channel", n, "private_app_direct_ch7", expect="notCrewChannel")
    # Not covered by the rule: other ports on channel 1 (null, or the direct-packet rule).
    for packet_name in ("position_broadcast_ch1", "admin_to_own_node_ch1", "text_direct_ch1",
                        "portnum_255_broadcast_ch1", "portnum_257_broadcast_ch1"):
        gate("crew_node", good, packet_name)
        gate("crew_node_with_sos_channel", n, packet_name,
             expect="extraChannelEnabled" if packets[packet_name]["to"] == "other" else None)
    # On a node whose crew match does not hold, the send gate comes first.
    gate("factory_node", factory, "private_app_direct_ch1", expect="notConfiguredForCrew")
    f5 = copy.deepcopy(factory)
    f5["channels"].append(nc_public_channel(1, "LongFast", 0))
    gate("factory_node_with_sos_channel", f5, "envelope_broadcast_ch1", expect="notConfiguredForCrew")
    gate("other_crew_node", gate_nodes["other_crew_node"], "private_app_to_own_node_ch1", expect="notConfiguredForCrew")
    # A slot the dump did not carry counts as enabled for the direct-packet rule (spec 13.5).
    gate("crew_node_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "text_direct",
         expect="extraChannelEnabled", complete=False)
    gate("crew_node_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "envelope_broadcast_ch0", complete=False)
    # A crew key with key id 0 matches its own node only.
    gate("key_id_zero_crew_node", nc_configured_node(K0), "envelope_broadcast_ch0", key=K0)
    gate("key_id_zero_key_on_k1_node", good, "envelope_broadcast_ch0", key=K0, expect="notConfiguredForCrew")
    gate("key_id_zero_crew_node", nc_configured_node(K0), "envelope_broadcast_ch1", key=K0, expect="notCrewChannel")
    gate("key_id_zero_key_on_k1_node", good, "envelope_broadcast_ch1", key=K0, expect="notConfiguredForCrew")

    # Phase 2c live-session spec adversary: 17 more cases whose results follow from the text of 13.5.
    with open(os.path.join(os.path.dirname(__file__), "..", "validation_proposals", "send_gate_current_text.json")) as f:
        for c in json.load(f)["send_gate"]:
            assert nc_send_gate(bytes.fromhex(c["crew_key"]), c["node"], c["packet"]) == c["refusal"], c["name"]
            doc["send_gate"].append(c)

    # Draft 7 (spec 13.4/13.5): while the node is restarting every packet other than the discard reboot is
    # refused with nodeRestarting, the packets the send gate exempts included, but only after the other three
    # reasons. `node_restarting` false or absent changes nothing.
    def restarting_expect(match, packet, extra_enabled):
        private_app, direct = packet["portnum"] == 256, packet["to"] == "other"
        if not match and (private_app or direct):
            return "notConfiguredForCrew"
        if match and private_app and packet["channel"] != 0:
            return "notCrewChannel"
        if direct and extra_enabled:
            return "extraChannelEnabled"
        return "nodeRestarting"

    sos_on_crew = copy.deepcopy(good)
    sos_on_crew["channels"].append(nc_public_channel(1, "LongFast", 0))
    sos_on_factory = copy.deepcopy(factory)
    sos_on_factory["channels"].append(nc_public_channel(1, "LongFast", 0))
    for node_name, node, match, extra in (
            ("restarting_crew_node", good, True, False), ("restarting_factory_node", factory, False, False),
            ("restarting_other_crew_node", gate_nodes["other_crew_node"], False, False),
            ("restarting_slot0_secondary_crew_name_and_psk", gate_nodes["slot0_secondary_crew_name_and_psk"], False, False),
            ("restarting_empty_node", {}, False, False),
            ("restarting_crew_node_with_sos_channel", sos_on_crew, True, True),
            ("restarting_factory_node_with_sos_channel", sos_on_factory, False, True)):
        for packet_name, packet in packets.items():
            gate(node_name, node, packet_name, expect=restarting_expect(match, packet, extra), restarting=True)
    # The exempt packets, named: admin to the own node, the SOS text (TEXT_MESSAGE_APP broadcast on channel 1),
    # PRIVATE_APP on channel 0 of a crew node, a position request. Each is allowed without the flag.
    for packet_name in ("admin_to_own_node", "sos_text_broadcast_ch1", "envelope_broadcast_ch0",
                        "private_app_to_own_node", "position_request_direct"):
        gate("exempt_crew_node", good, packet_name, expect=None)
        gate("exempt_crew_node_restarting_false", good, packet_name, expect=None, restarting=False)
    for packet_name in ("admin_to_own_node", "sos_text_broadcast_ch1", "envelope_broadcast_ch0",
                        "private_app_to_own_node", "position_request_direct"):
        gate("exempt_crew_node_restarting", good, packet_name, expect="nodeRestarting", restarting=True)
    gate("exempt_factory_node", factory, "admin_to_own_node", expect=None)
    gate("exempt_factory_node", factory, "sos_text_broadcast_ch1", expect=None)
    gate("exempt_factory_node_restarting", factory, "admin_to_own_node", expect="nodeRestarting", restarting=True)
    gate("exempt_factory_node_restarting", factory, "sos_text_broadcast_ch1", expect="nodeRestarting", restarting=True)
    # An explicit false keeps every result (a refusing and an allowed packet on a crew and a factory node).
    gate("restarting_false", good, "envelope_broadcast_ch1", expect="notCrewChannel", restarting=False)
    gate("restarting_false", factory, "envelope_broadcast_ch0", expect="notConfiguredForCrew", restarting=False)
    gate("restarting_false", sos_on_crew, "position_request_direct", expect="extraChannelEnabled", restarting=False)
    gate("restarting_false", good, "text_direct", expect=None, restarting=False)
    gate("restarting_false", factory, "admin_to_own_node", expect=None, restarting=False)
    # Precedence, one case each (the order is crew match, crew channel, extra channel, restarting).
    gate("precedence", factory, "envelope_broadcast_ch0", expect="notConfiguredForCrew", restarting=True)
    gate("precedence", good, "envelope_broadcast_ch1", expect="notCrewChannel", restarting=True)
    gate("precedence", sos_on_crew, "private_app_direct_ch1", expect="notCrewChannel", restarting=True)
    gate("precedence", sos_on_crew, "position_request_direct", expect="extraChannelEnabled", restarting=True)
    gate("precedence", sos_on_factory, "text_direct", expect="notConfiguredForCrew", restarting=True)
    gate("precedence_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "position_request_direct",
         expect="extraChannelEnabled", complete=False, restarting=True)
    gate("precedence_slot_3_missing", {**copy.deepcopy(good), "channels": [good["channels"][0]] + [
        {"index": i, "role": "DISABLED"} for i in (1, 2, 4, 5, 6, 7)]}, "admin_to_own_node",
         expect="nodeRestarting", complete=False, restarting=True)
    gate("key_id_zero_crew_node_restarting", nc_configured_node(K0), "envelope_broadcast_ch0", key=K0,
         expect="nodeRestarting", restarting=True)
    gate("key_id_zero_key_on_k1_node_restarting", good, "envelope_broadcast_ch0", key=K0,
         expect="notConfiguredForCrew", restarting=True)

    # Spec 13.4, "The commit": the outcome of a handed-over commit from its answer and the link loss, in ms
    # from the hand-over. Delivered or failed needs the answer at most 10 000 ms after the hand-over and, if
    # the link was lost, not after the loss; everything else is unknown.
    def commit(name, answer_at, res, lost, expect):
        answer = None if answer_at is None else {"at_ms": answer_at, "res": res}
        got = nc_commit_outcome(answer, lost)
        assert got == expect, (name, got, expect)
        doc["commit_outcome"].append({"name": name, "answer": answer, "link_lost_at_ms": lost, "outcome": got})

    commit("res0_at_0", 0, 0, None, "delivered")
    commit("res0_at_1", 1, 0, None, "delivered")
    commit("res0_at_5000", 5000, 0, None, "delivered")
    commit("res0_at_9999", 9999, 0, None, "delivered")
    commit("res0_at_10000", 10000, 0, None, "delivered")
    commit("res0_at_10001", 10001, 0, None, "unknown")
    commit("res0_at_60000", 60000, 0, None, "unknown")
    commit("res1_at_0", 0, 1, None, "failed")
    commit("res1_at_5000", 5000, 1, None, "failed")
    commit("res3_at_9999", 9999, 3, None, "failed")
    commit("res3_at_10000", 10000, 3, None, "failed")
    commit("res7_at_10000", 10000, 7, None, "failed")
    commit("res7_at_10001", 10001, 7, None, "unknown")
    commit("res1_at_10001", 10001, 1, None, "unknown")
    commit("no_answer_no_loss", None, None, None, "unknown")
    commit("no_answer_loss_at_0", None, None, 0, "unknown")
    commit("no_answer_loss_at_300", None, None, 300, "unknown")
    commit("no_answer_loss_at_10000", None, None, 10000, "unknown")
    commit("no_answer_loss_at_20000", None, None, 20000, "unknown")
    commit("res0_at_4000_loss_at_4000", 4000, 0, 4000, "delivered")
    commit("res0_at_4001_loss_at_4000", 4001, 0, 4000, "unknown")
    commit("res0_at_3999_loss_at_4000", 3999, 0, 4000, "delivered")
    commit("res0_at_3000_loss_at_3500", 3000, 0, 3500, "delivered")
    commit("res0_at_0_loss_at_0", 0, 0, 0, "delivered")
    commit("res0_at_1_loss_at_0", 1, 0, 0, "unknown")
    commit("res1_at_3000_loss_at_2999", 3000, 1, 2999, "unknown")
    commit("res1_at_3000_loss_at_3000", 3000, 1, 3000, "failed")
    commit("res3_at_3000_loss_at_3001", 3000, 3, 3001, "failed")
    commit("res7_at_4001_loss_at_4000", 4001, 7, 4000, "unknown")
    commit("res0_at_10000_loss_at_10000", 10000, 0, 10000, "delivered")
    commit("res0_at_10000_loss_at_9999", 10000, 0, 9999, "unknown")
    commit("res0_at_10000_loss_at_10001", 10000, 0, 10001, "delivered")
    commit("res0_at_10001_loss_at_10001", 10001, 0, 10001, "unknown")
    commit("res0_at_5000_loss_at_30000", 5000, 0, 30000, "delivered")
    commit("res1_at_10000_loss_at_10000", 10000, 1, 10000, "failed")
    commit("res1_at_10001_loss_at_20000", 10001, 1, 20000, "unknown")
    commit("res0_at_10001_loss_at_20000", 10001, 0, 20000, "unknown")
    commit("res0_at_0_loss_at_20000", 0, 0, 20000, "delivered")

    # Spec 13.6 step 1 (Draft 6): the precondition on a complete dump (all 8 slots). The crew match is not used.
    def sos_ch(**over):
        ch = {"index": 1, "role": "SECONDARY", "name": "LongFast", "psk": "01", "has_module_settings": True,
              "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False}
        ch.update(over)
        for k in [k for k, v in over.items() if v is None]:  # None drops the key (protobuf default)
            del ch[k]
        return ch

    def sos_node(base, *extra):
        """`base`'s slot 0 plus the given channels at their indices; every other slot DISABLED."""
        chans = [copy.deepcopy(base["channels"][0])] + [copy.deepcopy(c) for c in extra]
        have = {c["index"] for c in chans}
        chans += [{"index": i, "role": "DISABLED"} for i in range(1, 8) if i not in have]
        chans.sort(key=lambda c: c["index"])
        return {"channels": chans}

    def sos_pre(name, node, expect, key=K1):
        got = nc_sos_precondition(node)
        assert got == expect, (name, got, expect)
        doc["sos_precondition"].append({"name": name, "crew_key": hx(key), "node": node, "precondition": expect})

    OK, EXTRA = "ok", "extraChannelsPresent"
    other_crew = copy.deepcopy(good)
    other_crew["channels"][0]["name"] = f"fm{key_id(K2):08x}"
    other_crew["channels"][0]["psk"] = hx(channel_psk(K2))
    slot0_disabled = copy.deepcopy(good)
    slot0_disabled["channels"][0]["role"] = "DISABLED"
    slot0_secondary = copy.deepcopy(good)
    slot0_secondary["channels"][0]["role"] = "SECONDARY"
    sos_pre("crew_node_all_disabled", sos_node(good), OK)
    sos_pre("factory_node_all_disabled", sos_node(factory), OK)
    sos_pre("other_crew_node_all_disabled", sos_node(other_crew), OK)
    sos_pre("factory_node_sos_channel_at_1", sos_node(factory, sos_ch()), OK)
    # The exception holds on any node, a crew node included (the crew match does not change the result).
    sos_pre("crew_node_sos_channel_at_1", sos_node(good, sos_ch()), OK)
    sos_pre("other_crew_node_sos_channel_at_1", sos_node(other_crew, sos_ch()), OK)
    sos_pre("slot0_disabled_crew_name_and_psk_sos_channel_at_1", sos_node(slot0_disabled, sos_ch()), OK)
    sos_pre("slot0_secondary_crew_name_and_psk_sos_channel_at_1", sos_node(slot0_secondary, sos_ch()), OK)
    sos_pre("key_id_zero_crew_node_sos_channel_at_1", sos_node(nc_configured_node(K0), sos_ch()), OK, key=K0)
    sos_pre("key_id_zero_key_on_k1_node_sos_channel_at_1", sos_node(good, sos_ch()), OK, key=K0)  # check-secrets: allow (a vector case name that looks like base64, not a key)
    sos_pre("empty_slot_0_sos_channel_at_1", sos_node({"channels": [{"index": 0, "role": "DISABLED"}]}, sos_ch()), OK)
    # Each field of the SOS channel different, one at a time, on a factory node and on a crew node.
    for label, base in (("factory", factory), ("crew_node", good)):
        def variant(suffix, expect, **over):
            sos_pre(f"{label}_sos_{suffix}", sos_node(base, sos_ch(**over)), expect)

        variant("name_lowercase", EXTRA, name="longfast")
        variant("name_trailing_space", EXTRA, name="LongFast ")
        variant("name_trailing_nul", EXTRA, name="LongFast\u0000")
        variant("name_extra_char", EXTRA, name="LongFast2")
        variant("name_empty", EXTRA, name="")
        variant("name_absent", EXTRA, name=None)
        variant("psk_empty", EXTRA, psk="")
        variant("psk_absent", EXTRA, psk=None)
        variant("psk_expanded_default_key_16_bytes", EXTRA, psk="d4f1bb3a20290759f0bcffabcf4e6901")
        variant("psk_2_bytes_0100", EXTRA, psk="0100")
        variant("psk_2_bytes_0101", EXTRA, psk="0101")
        variant("psk_02", EXTRA, psk="02")
        variant("role_primary", EXTRA, role="PRIMARY")
        variant("role_disabled_with_sos_values", OK, role="DISABLED")
        variant("role_absent_with_sos_values", OK, role=None)
        variant("precision_32", EXTRA, position_precision=32)
        variant("precision_13", EXTRA, position_precision=13)
        variant("module_settings_present_precision_absent", OK, position_precision=None)
        variant("no_module_settings", OK, has_module_settings=False, position_precision=None)
        variant("no_module_settings_stale_precision_32", OK, has_module_settings=False, position_precision=32)
        variant("module_settings_flag_absent_stale_precision_32", OK, has_module_settings=None, position_precision=32)
        variant("uplink_true", OK, uplink_enabled=True)
        variant("downlink_true", OK, downlink_enabled=True)
        variant("uplink_and_downlink_absent", OK, uplink_enabled=None, downlink_enabled=None)
    # Where the SOS channel sits, and what else is enabled.
    for i in (2, 3, 7):
        sos_pre(f"factory_sos_channel_at_{i}_only", sos_node(factory, sos_ch(index=i)), EXTRA)
    sos_pre("crew_node_sos_channel_at_2_only", sos_node(good, sos_ch(index=2)), EXTRA)
    sos_pre("factory_sos_at_1_and_at_2", sos_node(factory, sos_ch(), sos_ch(index=2)), EXTRA)
    sos_pre("factory_sos_at_1_plus_extra_at_3", sos_node(factory, sos_ch(), nc_public_channel(3, "private", 0)), EXTRA)
    sos_pre("factory_sos_at_1_plus_role_only_secondary_at_7", sos_node(factory, sos_ch(), {"index": 7, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_sos_at_1_plus_primary_at_4", sos_node(good, sos_ch(), dict(nc_public_channel(4, "x", 0), role="PRIMARY")), EXTRA)
    sos_pre("factory_sos_at_1_plus_sos_values_disabled_at_2", sos_node(factory, sos_ch(), sos_ch(index=2, role="DISABLED")), OK)
    sos_pre("factory_other_secondary_at_1", sos_node(factory, nc_public_channel(1, "private", 0)), EXTRA)
    sos_pre("factory_other_secondary_with_psk_at_1", sos_node(factory, sos_ch(name="family", psk=hx(channel_psk(K2)))), EXTRA)
    sos_pre("crew_node_other_secondary_at_1", sos_node(good, nc_public_channel(1, "private", 0)), EXTRA)
    sos_pre("crew_node_role_only_secondary_at_1", sos_node(good, {"index": 1, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_role_only_secondary_at_7", sos_node(good, {"index": 7, "role": "SECONDARY"}), EXTRA)
    sos_pre("crew_node_sos_values_disabled_at_1", sos_node(good, sos_ch(role="DISABLED")), OK)
    names = [c["name"] for c in doc["sos_precondition"]]
    assert len(names) == len(set(names))

    doc["sos"] = {
        "add": {"op": "set_channel", "index": 1, "role": "SECONDARY", "name": "LongFast", "psk": "01",
                "position_precision": 0, "uplink_enabled": False, "downlink_enabled": False},
        "remove": {"op": "set_channel", "index": 1, "role": "DISABLED"},
    }
    names = [c["name"] for k in ("plan", "plan_errors", "diff", "connect", "transaction_abort", "send_gate", "commit_outcome", "sos_precondition") for c in doc[k]]
    assert len(names) == len(set(names))
    return doc


# ---------------------------------------------------------------- main


def main():
    ap = argparse.ArgumentParser()
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    ap.add_argument("--out", default=os.path.join(root, "spec", "vectors"))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    files = {
        "crew_key.json": gen_crew_key(),
        "envelope.json": gen_envelope(),
        "qr.json": gen_qr(),
        "replay.json": gen_replay(),
        "node_config.json": gen_node_config(),
    }
    assert_unique_names("crew_key", [files["crew_key.json"]["cases"]])
    for name, doc in files.items():
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as f:
            json.dump(doc, f, indent=1, ensure_ascii=False)
            f.write("\n")
    env = files["envelope.json"]
    print(
        f"crew_key {len(files['crew_key.json']['cases'])}, "
        f"envelope seal_open {len(env['seal_open'])} open_ok {len(env['open_ok'])} "
        f"open_errors {len(env['open_errors'])} seal_errors {len(env['seal_errors'])}, "
        f"qr encode {len(files['qr.json']['encode'])} ok {len(files['qr.json']['decode_ok'])} "
        f"err {len(files['qr.json']['decode_errors'])}, replay {len(files['replay.json']['scenarios'])} scenarios, "
        f"node_config plan {len(files['node_config.json']['plan'])} errors {len(files['node_config.json']['plan_errors'])} "
        f"diff {len(files['node_config.json']['diff'])} connect {len(files['node_config.json']['connect'])} "
        f"transaction_abort {len(files['node_config.json']['transaction_abort'])} "
        f"send_gate {len(files['node_config.json']['send_gate'])} "
        f"commit_outcome {len(files['node_config.json']['commit_outcome'])} "
        f"sos_precondition {len(files['node_config.json']['sos_precondition'])}"
    )


if __name__ == "__main__":
    main()
