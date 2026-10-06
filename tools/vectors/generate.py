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
MAX_FUTURE_MS = 600_000
TYPES = {"text": 1, "receipts": 2, "roster_announce": 3}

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


def key_id(key: bytes) -> int:
    return int.from_bytes(hkdf(key, "festy-mesh/v1/key-id", 4), "big")


def hx(b: bytes) -> str:
    return b.hex()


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
    return (f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b"") + f_ld(2, b["text"].encode())


def enc_receipt(r):
    return (f_fixed32(1, r["from_node"]) if r["from_node"] else b"") + (
        f_fixed64(2, r["msg_id"]) if r["msg_id"] else b""
    )


def enc_receipts(b):
    out = f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b""
    for r in b["receipts"]:
        out += f_ld(2, enc_receipt(r))
    return out


def enc_roster(b):
    return (
        (f_varint(1, b["sent_at_ms"]) if b["sent_at_ms"] else b"")
        + f_ld(2, b["uid"].encode())
        + f_ld(3, b["display_name"].encode())
        + f_fixed32(4, b["node_num"])
    )


ENC = {"text": enc_text, "receipts": enc_receipts, "roster_announce": enc_roster}


def body_json(type_name, b):
    """Vector JSON form of a body (msg_id as 16 hex digits)."""
    if type_name == "receipts":
        return {
            "sent_at_ms": b["sent_at_ms"],
            "receipts": [{"from_node": r["from_node"], "msg_id": f"{r['msg_id']:016x}"} for r in b["receipts"]],
        }
    return dict(b)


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


# ---------------------------------------------------------------- keys

K1 = bytes(range(32))
K2 = bytes(0xFF - i for i in range(32))
K3 = det("key3", 32)
K4 = bytes(32)  # all zero: legal, if silly
KEYS = [K1, K2, K3, K4]

# ---------------------------------------------------------------- crew_key.json


def gen_crew_key():
    cases = []
    for i, k in enumerate(KEYS, 1):
        cases.append(
            {
                "name": f"key{i}",
                "crew_key": hx(k),
                "key_id": f"{key_id(k):08x}",
                "envelope_key": hx(envelope_key(k)),
                "channel_name": f"fm{key_id(k):08x}",
            }
        )
    for i in range(5, 9):
        k = det(f"crewkey{i}", 32)
        cases.append(
            {
                "name": f"random{i}",
                "crew_key": hx(k),
                "key_id": f"{key_id(k):08x}",
                "envelope_key": hx(envelope_key(k)),
                "channel_name": f"fm{key_id(k):08x}",
            }
        )
    return {"format": 1, "cases": cases}


# ---------------------------------------------------------------- envelope.json

TS = 1_790_000_000_123  # 2026-09, 6-byte varint
TS_MAX = (1 << 42) - 1


def mk_seal_open(name, key, from_node, type_name, body):
    nonce = det("nonce/" + name, 12)
    s = seal(key, from_node, type_name, body, nonce)
    msg_id = int.from_bytes(nonce[:8], "big")
    assert len(s["env"]) <= 233, name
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
    c.append(mk_seal_open("text_from_node_zero", K1, 0, "text", T(TS, "from_node 0 is legal for the AAD")))
    c.append(mk_seal_open("text_unicode_mixed", K2, 0xDEADBEEF, "text", T(TS, "Café ☕ 你好 мир \U0001F389")))
    c.append(mk_seal_open("text_max_180_ascii", K1, 0x1234ABCD, "text", T(TS, ("0123456789" * 18))))
    assert len(("0123456789" * 18).encode()) == 180
    c.append(mk_seal_open("text_max_180_two_byte", K2, 99, "text", T(TS, "é" * 90)))
    c.append(mk_seal_open("text_max_180_three_byte", K3, 99, "text", T(TS, "你" * 60)))
    c.append(mk_seal_open("text_max_180_four_byte", K4, 99, "text", T(TS, "\U0001F600" * 45)))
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
    add("type_4", env_bytes(1, 4, kid, nonce, ct), "unknownType")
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

    # authenticated but bad bodies
    def body_case(name, type_id, plaintext, code, n=0):
        n_ = det(f"body/{name}", 12)
        e, _ = seal_raw_body(key, fn, type_id, plaintext, n_)
        add(name, e, code)

    bad_utf8 = f_varint(1, TS) + f_ld(2, b"ok\xff\xfe")
    body_case("body_invalid_utf8_text", 1, bad_utf8, "malformedBody")
    body_case("body_invalid_utf8_uid", 3, f_varint(1, TS) + f_ld(2, b"\xc3\x28") + f_ld(3, b"n") + f_fixed32(4, 1), "malformedBody")
    body_case("body_truncated_text", 1, f_varint(1, TS) + tag(2, 2) + varint(10) + b"abc", "malformedBody")
    body_case("body_text_field_as_varint", 1, f_varint(1, TS) + f_varint(2, 5), "malformedBody")
    body_case("body_group_wire_type", 1, f_varint(1, TS) + f_ld(2, b"hi") + bytes([(9 << 3) | 3]), "malformedBody")
    body_case("body_timestamp_as_ld", 1, f_ld(1, b"\x01") + f_ld(2, b"hi"), "malformedBody")
    body_case("body_text_empty", 1, f_varint(1, TS), "invalidBody")
    body_case("body_text_empty_present", 1, f_varint(1, TS) + f_ld(2, b""), "invalidBody")
    body_case("body_text_181_bytes", 1, f_varint(1, TS) + f_ld(2, b"z" * 181), "invalidBody")
    body_case("body_ts_2pow42", 1, f_varint(1, 1 << 42) + f_ld(2, b"hi"), "invalidBody")
    body_case("body_ts_negative", 1, f_varint(1, (1 << 64) - 1) + f_ld(2, b"hi"), "invalidBody")
    body_case("body_receipts_zero_entries", 2, f_varint(1, TS), "invalidBody")
    body_case("body_receipts_11_entries", 2, f_varint(1, TS) + b"".join(f_ld(2, enc_receipt(R(i + 1, i + 1))) for i in range(11)), "invalidBody")
    body_case("body_roster_uid_empty", 3, f_varint(1, TS) + f_ld(3, b"n") + f_fixed32(4, 1), "invalidBody")
    body_case("body_roster_uid_65_bytes", 3, f_varint(1, TS) + f_ld(2, b"u" * 65) + f_ld(3, b"n") + f_fixed32(4, 1), "invalidBody")
    body_case("body_roster_name_empty", 3, f_varint(1, TS) + f_ld(2, b"u") + f_fixed32(4, 1), "invalidBody")
    body_case("body_roster_name_33_bytes", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n" * 33) + f_fixed32(4, 1), "invalidBody")
    body_case("body_roster_node_num_zero", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n") + f_fixed32(4, 0), "invalidBody")
    body_case("body_roster_node_num_absent", 3, f_varint(1, TS) + f_ld(2, b"u") + f_ld(3, b"n"), "invalidBody")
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

    def case(name, env, type_name, msg_id, body):
        out.append(
            {
                "name": name,
                "crew_key": hx(key),
                "from_node": fn,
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
    def body_case(name, type_name, plaintext, expected_body, n):
        n_ = det(f"open_ok/{n}", 12)
        e, _ = seal_raw_body(key, fn, TYPES[type_name], plaintext, n_)
        case(name, e, type_name, int.from_bytes(n_[:8], "big"), expected_body)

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
              {"sent_at_ms": TS, "uid": "uid-zoe", "display_name": "Zoe", "node_num": 9}, "b9")
    return out


def gen_seal_errors():
    key, fn = K1, 0x1234ABCD
    nonce = det("seal_errors/nonce", 12)
    out = []

    def add(name, type_name, body, code, n=None):
        out.append(
            {
                "name": name,
                "crew_key": hx(key),
                "from_node": fn,
                "nonce": hx(nonce if n is None else n),
                "type": type_name,
                "body": body_json(type_name, body),
                "expect_error": code,
            }
        )

    T = lambda text, ts=TS: {"sent_at_ms": ts, "text": text}
    add("text_empty", "text", T(""), "invalidBody")
    add("text_181_bytes", "text", T("a" * 181), "invalidBody")
    add("text_91_two_byte_chars_182_bytes", "text", T("é" * 91), "invalidBody")
    add("text_46_emoji_184_bytes", "text", T("\U0001F600" * 46), "invalidBody")
    add("text_negative_timestamp", "text", T("hi", -1), "invalidBody")
    add("text_timestamp_2pow42", "text", T("hi", 1 << 42), "invalidBody")
    add("receipts_empty_list", "receipts", {"sent_at_ms": TS, "receipts": []}, "invalidBody")
    add("receipts_11_entries", "receipts", {"sent_at_ms": TS, "receipts": [R(i + 1, i + 1) for i in range(11)]}, "invalidBody")
    add("roster_uid_empty", "roster_announce", {"sent_at_ms": TS, "uid": "", "display_name": "n", "node_num": 1}, "invalidBody")
    add("roster_uid_65_bytes", "roster_announce", {"sent_at_ms": TS, "uid": "u" * 65, "display_name": "n", "node_num": 1}, "invalidBody")
    add("roster_name_empty", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "", "node_num": 1}, "invalidBody")
    add("roster_name_33_bytes", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "n" * 33, "node_num": 1}, "invalidBody")
    add("roster_node_num_zero", "roster_announce", {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 0}, "invalidBody")
    add("nonce_11_bytes", "text", T("hello"), "badNonceLength", nonce[:11])
    add("nonce_13_bytes", "text", T("hello"), "badNonceLength", nonce + b"\x00")
    add("nonce_empty", "text", T("hello"), "badNonceLength", b"")
    add("invalid_body_wins_over_bad_nonce", "text", T(""), "invalidBody", nonce[:11])
    return out


def gen_envelope():
    return {
        "format": 1,
        "seal_open": gen_seal_open(),
        "open_ok": gen_open_ok(),
        "open_errors": gen_open_errors(),
        "seal_errors": gen_seal_errors(),
    }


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
        decode_ok.append({"name": n, "qr": s, "crew_key": hx(k), "key_id": f"{key_id(k):08x}", "crew_name": nm})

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
    e("key_padded", base.replace(f"k={kb}", f"k={kb}="), "badKey")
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
    return {"format": 1, "encode": encode, "decode_ok": decode_ok, "decode_errors": E}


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
    return {"format": 1, "max_age_ms": MAX_AGE_MS, "max_future_ms": MAX_FUTURE_MS, "scenarios": scenarios}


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
    }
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
        f"err {len(files['qr.json']['decode_errors'])}, replay {len(files['replay.json']['scenarios'])} scenarios"
    )


if __name__ == "__main__":
    main()
