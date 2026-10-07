"""Write /tmp/meshkit-validation/vector-proposals/*.json (only new cases).

Every open_errors case is diagnosed: each check of spec section 7 is evaluated
independently (assuming earlier fields repaired) so that single-reason cases
fail exactly one check, and order cases fail several with the intended one first.
"""
import hashlib
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(__file__))
import mk  # noqa: E402
from mk import enc_varint as V, enc_varint_padded as VP, enc_tag as T, enc_ld as LD  # noqa: E402

OUT = "/tmp/meshkit-validation/vector-proposals"
H = bytes.fromhex
K1 = H("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
K2 = H("fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0efeeedecebeae9e8e7e6e5e4e3e2e1e0")
KZ4 = H("d6cd8f11a4e6d004281dc63d0860d7ebf9342f347847e784363d9421e5238072")  # keyId 00003fa3
KZ2 = H("0bcd94260265a05c2614fa8b4cac4bdc4f70309b8a9de5626392ec2940e1db58")  # keyId 0040da74
FN = 305441741  # 0x1234abcd
TS = 1790000000123
EK1, KID1 = mk.derive(K1)
KID1_LE = struct.pack("<I", KID1)
_, KID2 = mk.derive(K2)

CHECKS = ["malformed", "unsupportedVersion", "unknownType", "badNonceLength", "keyIdMismatch",
          "ciphertextTooShort", "authFailed", "malformedBody", "invalidBody"]


def nonce_for(name):
    return hashlib.sha256(b"proposal-nonce:" + name.encode()).digest()[:12]


def P(name):
    return "proposal-" + name


def fv(v):
    return T(1, 0) + V(v)


def ft(t):
    return T(2, 0) + V(t)


def fk(kid_le):
    return T(3, 5) + kid_le


def fn(n):
    return LD(4, n)


def fc(c):
    return LD(5, c)


def sealed_ct(name, type_num=1, pt=None, key=K1, from_node=FN, aad_override=None):
    """Return (nonce, ct) for plaintext pt sealed correctly (or with an AAD override)."""
    n = nonce_for(name)
    if pt is None:
        pt = mk.enc_body("text", {"sent_at_ms": TS, "text": "adversarial"})
    ek, kid = mk.derive(key)
    a = aad_override if aad_override is not None else mk.aad(1, type_num, kid, from_node)
    return n, mk.AESGCM(ek).encrypt(n, pt, a)


def diagnose(crew_key, from_node, env):
    """Set of section-7 checks that fail when evaluated independently."""
    fails = set()
    try:
        d = mk.take(mk.parse_fields(env), {1: (0, False), 2: (0, False), 3: (5, False), 4: (2, False), 5: (2, False)})
    except mk.Malformed:
        return {"malformed"}
    ek, kid = mk.derive(crew_key)
    if d.get(1, 0) != 1:
        fails.add("unsupportedVersion")
    t = d.get(2, 0)
    if t not in (1, 2, 3):
        fails.add("unknownType")
    nonce = d.get(4, b"")
    if len(nonce) != 12:
        fails.add("badNonceLength")
    ekid = struct.unpack("<I", d[3])[0] if 3 in d else 0
    if ekid != kid:
        fails.add("keyIdMismatch")
    ct = d.get(5, b"")
    if len(ct) < 17:
        fails.add("ciphertextTooShort")
    if t in (1, 2, 3) and len(nonce) == 12 and len(ct) >= 17:
        try:
            pt = mk.AESGCM(ek).decrypt(nonce, ct, mk.aad(1, t, kid, from_node))
        except mk.InvalidTag:
            fails.add("authFailed")
        else:
            tn = mk.TYPE_NAMES[t]
            try:
                body = mk.dec_body(tn, pt)
                if not mk.check_body(tn, body):
                    fails.add("invalidBody")
            except mk.Malformed:
                fails.add("malformedBody")
    return fails


envelope = {"format": 1, "seal_open": [], "open_ok": [], "open_errors": [], "seal_errors": []}
report = []


def add_seal_open(name, key, from_node, type_, body):
    nonce = nonce_for(name)
    parts = mk.seal(key, from_node, type_, body, nonce, return_parts=True)
    t, mid, b2, _ = mk.open_(key, from_node, parts["envelope"])
    assert (t, b2) == (type_, json.loads(json.dumps(body))), (name, b2)
    envelope["seal_open"].append({
        "name": P(name), "crew_key": key.hex(), "from_node": from_node, "nonce": nonce.hex(), "type": type_,
        "body": body, "msg_id": mid, "body_plaintext": parts["body_plaintext"].hex(), "aad": parts["aad"].hex(),
        "ciphertext": parts["ciphertext"].hex(), "envelope": parts["envelope"].hex(),
        "envelope_length": len(parts["envelope"])})


def add_open_ok(name, env, type_, body, key=K1, from_node=FN):
    t, mid, b2, _ = mk.open_(key, from_node, env)
    assert (t, b2) == (type_, body), (name, t, b2)
    envelope["open_ok"].append({"name": P(name), "crew_key": key.hex(), "from_node": from_node,
                                "envelope": env.hex(), "type": type_, "msg_id": mid, "body": body})


def add_open_err(name, env, expect, *, order=False, key=K1, from_node=FN):
    try:
        mk.open_(key, from_node, env)
        raise AssertionError(name + " opened")
    except mk.SpecError as e:
        assert e.code == expect, (name, e.code, expect)
    fails = diagnose(key, from_node, env)
    first = min(fails, key=CHECKS.index)
    assert first == expect, (name, fails)
    if order:
        assert len(fails) >= 2, (name, fails)
    else:
        assert fails == {expect}, (name, fails)
    report.append("%-60s %-20s fails=%s" % (P(name), expect, sorted(fails, key=CHECKS.index)))
    envelope["open_errors"].append({"name": P(name), "crew_key": key.hex(), "from_node": from_node,
                                    "envelope": env.hex(), "expect_error": expect})


def add_seal_err(name, type_, body, expect, nonce=None, key=K1, from_node=FN):
    nonce = nonce_for(name) if nonce is None else nonce
    try:
        mk.seal(key, from_node, type_, body, nonce)
        raise AssertionError(name + " sealed")
    except mk.SpecError as e:
        assert e.code == expect, (name, e.code)
    envelope["seal_errors"].append({"name": P(name), "crew_key": key.hex(), "from_node": from_node,
                                    "nonce": nonce.hex(), "type": type_, "body": body, "expect_error": expect})


TEXT_BODY = {"sent_at_ms": TS, "text": "adversarial"}

# ------------------------------------------------------------------ seal_open
add_seal_open("text_180_bytes_ending_in_two_byte_char", K1, FN, "text", {"sent_at_ms": TS, "text": "a" * 178 + "\u00e9"})
add_seal_open("text_nul_bom_noncharacter_kept", K1, FN, "text", {"sent_at_ms": TS, "text": "a\u0000\ufeff\uffff\U0010ffff"})
add_seal_open("text_nfd_not_normalised", K1, FN, "text", {"sent_at_ms": TS, "text": "Cafe\u0301"})
add_seal_open("text_c0_controls_allowed_in_text", K1, FN, "text", {"sent_at_ms": TS, "text": "\u0001\u001b[0m\u007f"})
add_seal_open("roster_uid_64_and_name_32_bytes_multibyte", K1, FN, "roster_announce",
              {"sent_at_ms": TS, "uid": "\u00e9" * 32, "display_name": "\u65e5" * 10 + "xy", "node_num": 0x80000000})
add_seal_open("receipts_ten_empty_entries", K1, FN, "receipts",
              {"sent_at_ms": TS, "receipts": [{"from_node": 0, "msg_id": "0000000000000000"}] * 10})
add_seal_open("key_id_with_two_leading_zero_bytes", KZ4, FN, "text", {"sent_at_ms": TS, "text": "zero-padded key id"})
add_seal_open("key_id_with_one_leading_zero_byte", KZ2, FN, "text", {"sent_at_ms": TS, "text": "zero-padded key id"})
add_seal_open("text_ts_2pow42_minus_1_max_text_232", K1, 0xFFFFFFFF, "text", {"sent_at_ms": (1 << 42) - 1, "text": "\U0001F600" * 45})
add_seal_open("ciphertext_127_bytes_one_byte_length", K1, FN, "text", {"sent_at_ms": TS, "text": "c" * 102})
add_seal_open("ciphertext_128_bytes_two_byte_length", K1, FN, "text", {"sent_at_ms": TS, "text": "c" * 103})
for so in envelope["seal_open"]:
    if so["name"] == P("ciphertext_127_bytes_one_byte_length"):
        assert so["envelope_length"] == 152 and len(so["ciphertext"]) // 2 == 127 and "2a7f" in so["envelope"]
    if so["name"] == P("ciphertext_128_bytes_two_byte_length"):
        assert so["envelope_length"] == 154 and len(so["ciphertext"]) // 2 == 128 and "2a8001" in so["envelope"]
    if so["name"] in (P("text_180_bytes_ending_in_two_byte_char"), P("text_ts_2pow42_minus_1_max_text_232")):
        assert so["envelope_length"] == 232, so["envelope_length"]
    if so["name"] == P("key_id_with_two_leading_zero_bytes"):
        assert "1da33f0000" in so["envelope"]

# ------------------------------------------------------------------ seal_errors
add_seal_err("text_181_bytes_two_byte_char_straddles_limit", "text", {"sent_at_ms": TS, "text": "a" * 179 + "\u00e9"}, "invalidBody")
add_seal_err("text_181_bytes_four_byte_char_straddles_limit", "text", {"sent_at_ms": TS, "text": "a" * 177 + "\U0001F600"}, "invalidBody")
add_seal_err("roster_uid_65_bytes_multibyte", "roster_announce",
             {"sent_at_ms": TS, "uid": "\u00e9" * 32 + "x", "display_name": "n", "node_num": 1}, "invalidBody")
add_seal_err("roster_name_33_bytes_multibyte", "roster_announce",
             {"sent_at_ms": TS, "uid": "u", "display_name": "x" * 31 + "\u00e9", "node_num": 1}, "invalidBody")
add_seal_err("receipts_eleven_empty_entries", "receipts",
             {"sent_at_ms": TS, "receipts": [{"from_node": 0, "msg_id": "0000000000000000"}] * 11}, "invalidBody")
add_seal_err("roster_ts_negative", "roster_announce",
             {"sent_at_ms": -1, "uid": "u", "display_name": "n", "node_num": 1}, "invalidBody")
add_seal_err("receipts_ts_2pow42", "receipts",
             {"sent_at_ms": 1 << 42, "receipts": [{"from_node": 1, "msg_id": "0000000000000001"}]}, "invalidBody")
add_seal_err("invalid_roster_wins_over_empty_nonce", "roster_announce",
             {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 0}, "invalidBody", nonce=b"")
add_seal_err("nonce_16_bytes", "text", TEXT_BODY, "badNonceLength", nonce=bytes(range(16)))

# ------------------------------------------------------------------ open_ok, envelope level
NB, CB = sealed_ct("env_base")
CANON = fv(1) + ft(1) + fk(KID1_LE) + fn(NB) + fc(CB)
HDR_NO_KID = fv(1) + ft(1)
add_open_ok("canonical_base_for_env_cases", CANON, "text", TEXT_BODY)

n, ct = sealed_ct("ten_byte_varints")
add_open_ok("ten_byte_varints_for_version_and_type",
            T(1, 0) + VP(1, 10) + T(2, 0) + VP(1, 10) + fk(KID1_LE) + fn(n) + fc(ct), "text", TEXT_BODY)

n, ct = sealed_ct("non_minimal_tags")
add_open_ok("non_minimal_tag_varints",
            VP(0x08, 2) + V(1) + VP(0x10, 3) + V(1) + VP(0x1d, 5) + KID1_LE + VP(0x22, 2) + V(12) + n
            + VP(0x2a, 10) + V(len(ct)) + ct, "text", TEXT_BODY)

n, ct = sealed_ct("dup_type")
add_open_ok("duplicate_type_last_wins_first_invalid", ft(4) + fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct), "text", TEXT_BODY)

n, ct = sealed_ct("dup_key_id")
add_open_ok("duplicate_key_id_last_wins_first_wrong",
            fv(1) + ft(1) + fk(b"\0\0\0\0") + fk(KID1_LE) + fn(n) + fc(ct), "text", TEXT_BODY)

n, ct = sealed_ct("dup_ct")
add_open_ok("duplicate_ciphertext_last_wins_first_short",
            fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(b"\x01\x02") + fc(ct), "text", TEXT_BODY)

n, ct = sealed_ct("unknown_max_field")
add_open_ok("unknown_field_number_max_2pow29_minus_1",
            CANON[:0] + fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct) + V(((1 << 29) - 1) << 3) + V(7), "text", TEXT_BODY)

n, ct = sealed_ct("unknown_u64max")
add_open_ok("unknown_varint_value_2pow64_minus_1",
            fv(1) + ft(1) + T(15, 0) + V((1 << 64) - 1) + fk(KID1_LE) + fn(n) + fc(ct), "text", TEXT_BODY)

n, ct = sealed_ct("unknown_ld_bytes")
add_open_ok("unknown_ld_field_with_invalid_utf8_and_zero_length",
            fv(1) + ft(1) + LD(6, b"\xff\xfe\xc0") + LD(7, b"") + fk(KID1_LE) + fn(n) + fc(ct), "text", TEXT_BODY)

big_body = {"sent_at_ms": (1 << 42) - 1, "text": "z" * 180}
n, ct = sealed_ct("over_233", pt=mk.enc_body("text", big_body))
env = fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct)
assert len(env) == 232
env_big = env + LD(15, b"\x00" * 10)
assert len(env_big) == 244
add_open_ok("envelope_244_bytes_open_does_not_enforce_233", env_big, "text", big_body)
# 233 = 231-byte envelope (179-byte text) + a 2-byte unknown field; 234 = 232 + 2.
b179 = {"sent_at_ms": (1 << 42) - 1, "text": "z" * 179}
n, ct = sealed_ct("exact_233", pt=mk.enc_body("text", b179))
e231 = fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct)
assert len(e231) == 231
add_open_ok("envelope_exactly_233_bytes", e231 + T(15, 0) + V(0), "text", b179)
n, ct = sealed_ct("exact_234", pt=mk.enc_body("text", big_body))
e232 = fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct)
add_open_ok("envelope_exactly_234_bytes", e232 + T(15, 0) + V(0), "text", big_body)

# ------------------------------------------------------------------ open_ok, body level
def body_ok(name, type_name, pt, body, extra_env=b""):
    tnum = mk.TYPES[type_name]
    n, ct = sealed_ct(name, type_num=tnum, pt=pt)
    add_open_ok(name, fv(1) + ft(tnum) + fk(KID1_LE) + fn(n) + fc(ct) + extra_env, type_name, body)


body_ok("body_unknown_ld_field_with_invalid_utf8", "text",
        fv(TS) + LD(2, b"hi") + LD(3, b"\xff\xfe"), {"sent_at_ms": TS, "text": "hi"})
body_ok("body_unknown_fixed64_field", "text",
        fv(TS) + T(5, 1) + bytes(8) + LD(2, b"hi"), {"sent_at_ms": TS, "text": "hi"})
body_ok("body_roster_bytes_under_text_type", "text",
        mk.enc_body("roster_announce", {"sent_at_ms": TS, "uid": "uid-1", "display_name": "Ava", "node_num": 7}),
        {"sent_at_ms": TS, "text": "uid-1"})
body_ok("body_receipts_sent_at_between_entries", "receipts",
        LD(2, T(1, 5) + struct.pack("<I", 5)) + fv(TS) + LD(2, T(2, 1) + struct.pack("<Q", 9)),
        {"sent_at_ms": TS, "receipts": [{"from_node": 5, "msg_id": "0000000000000000"},
                                        {"from_node": 0, "msg_id": "0000000000000009"}]})
body_ok("body_duplicate_ts_last_wins_first_out_of_range", "text",
        fv(1 << 42) + LD(2, b"hi") + fv(TS), {"sent_at_ms": TS, "text": "hi"})
body_ok("body_duplicate_node_num_last_wins_first_zero", "roster_announce",
        fv(TS) + LD(2, b"u") + LD(3, b"n") + T(4, 5) + bytes(4) + T(4, 5) + struct.pack("<I", 5),
        {"sent_at_ms": TS, "uid": "u", "display_name": "n", "node_num": 5})
body_ok("body_ts_ten_byte_non_minimal", "text",
        T(1, 0) + VP(TS, 10) + LD(2, b"hi"), {"sent_at_ms": TS, "text": "hi"})
body_ok("body_explicit_zero_defaults", "roster_announce",
        fv(0) + LD(2, b"u") + LD(3, b"n") + T(4, 5) + struct.pack("<I", 1),
        {"sent_at_ms": 0, "uid": "u", "display_name": "n", "node_num": 1})
body_ok("body_receipt_explicit_zero_fields", "receipts",
        fv(TS) + LD(2, T(1, 5) + bytes(4) + T(2, 1) + bytes(8)),
        {"sent_at_ms": TS, "receipts": [{"from_node": 0, "msg_id": "0000000000000000"}]})
body_ok("body_text_180_bytes_plus_unknown_padding", "text",
        fv(TS) + LD(2, b"q" * 180) + LD(9, b"\x00" * 20), {"sent_at_ms": TS, "text": "q" * 180})

# ------------------------------------------------------------------ open_errors, envelope parse
add_open_err("wire_type_4_end_group_unknown_field", CANON + bytes([0x7c]), "malformed")
add_open_err("wire_type_7_unknown_field", CANON + bytes([0x7f]) + b"\x00", "malformed")
add_open_err("wire_type_3_start_group_well_formed_group", CANON + bytes([0x7b]) + V(8) + V(1) + bytes([0x7c]), "malformed")
add_open_err("field_number_zero_length_delimited", b"\x02\x00" + CANON, "malformed")
add_open_err("truncated_tag_varint_at_end", CANON + b"\x80", "malformed")
add_open_err("truncated_after_type_tag", fv(1) + bytes([0x10]), "malformed")
add_open_err("truncated_inside_unknown_varint_value", CANON + T(15, 0) + b"\xff", "malformed")
add_open_err("truncated_inside_key_id", fv(1) + ft(1) + T(3, 5) + KID1_LE[:2], "malformed")
add_open_err("truncated_after_ciphertext_tag", HDR_NO_KID + fk(KID1_LE) + fn(NB) + b"\x2a", "malformed")
add_open_err("truncated_inside_two_byte_length", e232[:e232.rindex(b"\x2a" + V(206)) + 2], "malformed")
add_open_err("truncated_unknown_fixed64", CANON + T(14, 1) + b"\x01\x02\x03", "malformed")
add_open_err("truncated_unknown_fixed32", CANON + T(12, 5) + b"\x01\x02", "malformed")
add_open_err("length_varint_2pow64_minus_1", CANON + T(9, 2) + V((1 << 64) - 1), "malformed")
n, ct = sealed_ct("len_pow32")
add_open_err("ciphertext_length_2pow32_plus_actual_not_truncated",
             fv(1) + ft(1) + fk(KID1_LE) + fn(n) + T(5, 2) + V((1 << 32) + len(ct)) + ct, "malformed")
add_open_err("nonce_length_2pow32_plus_12_not_truncated",
             fv(1) + ft(1) + fk(KID1_LE) + T(4, 2) + V((1 << 32) + 12) + n + fc(ct), "malformed")
add_open_err("unknown_varint_11_bytes", CANON + T(15, 0) + b"\x80" * 10 + b"\x00", "malformed")
add_open_err("key_id_as_varint", HDR_NO_KID + T(3, 0) + V(KID1) + fn(NB) + fc(CB), "malformed")
add_open_err("key_id_as_fixed64", HDR_NO_KID + T(3, 1) + KID1_LE + bytes(4) + fn(NB) + fc(CB), "malformed")
add_open_err("type_as_fixed32", fv(1) + T(2, 5) + struct.pack("<I", 1) + fk(KID1_LE) + fn(NB) + fc(CB), "malformed")
add_open_err("nonce_as_fixed64", HDR_NO_KID + fk(KID1_LE) + T(4, 1) + NB[:8] + fc(CB), "malformed")

# ------------------------------------------------------------------ open_errors, single field checks
REST = fk(KID1_LE) + fn(NB) + fc(CB)  # after version and type
add_open_err("version_explicit_zero", fv(0) + ft(1) + REST, "unsupportedVersion")
add_open_err("version_ten_byte_2pow63_plus_1", T(1, 0) + V((1 << 63) + 1) + ft(1) + REST, "unsupportedVersion")
add_open_err("version_duplicate_last_invalid", CANON + fv(2), "unsupportedVersion")
add_open_err("type_explicit_zero", fv(1) + ft(0) + REST, "unknownType")
add_open_err("type_minus_one_as_ten_byte_varint", fv(1) + T(2, 0) + V((1 << 64) - 1) + REST, "unknownType")
add_open_err("type_duplicate_last_invalid", CANON + ft(4), "unknownType")
add_open_err("nonce_present_empty", HDR_NO_KID + fk(KID1_LE) + fn(b"") + fc(CB), "badNonceLength")
add_open_err("nonce_duplicate_last_short", CANON + fn(b"\x00" * 11), "badNonceLength")
add_open_err("key_id_explicit_zero", HDR_NO_KID + fk(b"\0\0\0\0") + fn(NB) + fc(CB), "keyIdMismatch")
add_open_err("key_id_written_big_endian", HDR_NO_KID + fk(struct.pack(">I", KID1)) + fn(NB) + fc(CB), "keyIdMismatch")
add_open_err("key_id_duplicate_last_wrong", CANON + fk(struct.pack("<I", KID2)), "keyIdMismatch")
add_open_err("ciphertext_present_empty", HDR_NO_KID + fk(KID1_LE) + fn(NB) + fc(b""), "ciphertextTooShort")
add_open_err("ciphertext_duplicate_last_16_bytes", CANON + fc(b"\x00" * 16), "ciphertextTooShort")
n, ct = sealed_ct("aad_le", aad_override=bytes([1, 1]) + struct.pack("<II", KID1, FN))
add_open_err("aad_built_little_endian_by_sender", fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct), "authFailed")
n, ct = sealed_ct("aad_hdr", aad_override=fv(1) + ft(1) + fk(KID1_LE))
add_open_err("aad_built_from_serialized_header_bytes", fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct), "authFailed")
n, ct = sealed_ct("aad_from0", from_node=0)
add_open_err("sender_sealed_with_from_node_zero", fv(1) + ft(1) + fk(KID1_LE) + fn(n) + fc(ct), "authFailed")

# ------------------------------------------------------------------ open_errors, check order
add_open_err("order_version_beats_type", fv(2) + ft(4) + REST, "unsupportedVersion", order=True)
add_open_err("order_version_beats_all_later_checks", fv(2) + ft(0) + fk(b"\0\0\0\1") + fn(b"\0") + fc(b"\0"),
             "unsupportedVersion", order=True)
add_open_err("order_type_beats_nonce", fv(1) + ft(4) + fk(KID1_LE) + fn(b"\0" * 11) + fc(CB), "unknownType", order=True)
add_open_err("order_type_beats_key_id_and_ciphertext", fv(1) + ft(9) + fn(nonce_for("x")) + fc(b"\0"), "unknownType", order=True)
add_open_err("order_nonce_beats_key_id", fv(1) + ft(1) + fk(b"\0\0\0\1") + fn(b"\0" * 13) + fc(CB), "badNonceLength", order=True)
add_open_err("order_nonce_beats_ciphertext", fv(1) + ft(1) + fk(KID1_LE), "badNonceLength", order=True)
add_open_err("order_key_id_beats_ciphertext_length", fv(1) + ft(2) + fn(nonce_for("y")) + fc(b"\0" * 16), "keyIdMismatch", order=True)
add_open_err("order_wrong_key_honest_id_short_ciphertext", fv(1) + ft(1) + fk(struct.pack("<I", KID2)) + fn(nonce_for("z")) + fc(b""),
             "keyIdMismatch", order=True)


def body_err(name, type_name, pt, expect, order=False, from_node_seal=FN):
    tnum = mk.TYPES[type_name]
    n, ct = sealed_ct(name, type_num=tnum, pt=pt, from_node=from_node_seal)
    add_open_err(name, fv(1) + ft(tnum) + fk(KID1_LE) + fn(n) + fc(ct), expect, order=order)


body_err("order_authFailed_beats_invalid_body", "text", fv(TS), "authFailed", order=False, from_node_seal=FN + 1)
body_err("order_malformedBody_beats_invalidBody_181_bytes_bad_utf8", "text", fv(TS) + LD(2, b"a" * 180 + b"\xff"), "malformedBody")
body_err("order_malformedBody_beats_ts_out_of_range", "text", fv(1 << 42) + LD(2, b"hi") + bytes([0x7b]), "malformedBody")

# ------------------------------------------------------------------ open_errors, bodies
body_err("body_overlong_two_byte_slash", "text", fv(TS) + LD(2, b"a\xc0\xafb"), "malformedBody")
body_err("body_overlong_three_byte_nul", "text", fv(TS) + LD(2, b"a\xe0\x80\x80b"), "malformedBody")
body_err("body_utf16_surrogate_encoded", "text", fv(TS) + LD(2, b"a\xed\xa0\x80b"), "malformedBody")
body_err("body_cesu8_surrogate_pair_emoji", "text", fv(TS) + LD(2, b"\xed\xa0\xbd\xed\xb8\x80"), "malformedBody")
body_err("body_code_point_above_10ffff", "text", fv(TS) + LD(2, b"\xf4\x90\x80\x80"), "malformedBody")
body_err("body_five_byte_sequence", "text", fv(TS) + LD(2, b"\xf8\x88\x80\x80\x80"), "malformedBody")
body_err("body_truncated_utf8_at_end_of_text", "text", fv(TS) + LD(2, b"ok\xe4\xbd"), "malformedBody")
body_err("body_lone_continuation_byte", "text", fv(TS) + LD(2, b"\x80"), "malformedBody")
body_err("body_invalid_utf8_display_name", "roster_announce",
         fv(TS) + LD(2, b"u") + LD(3, b"n\xff") + T(4, 5) + struct.pack("<I", 1), "malformedBody")
body_err("body_node_num_as_varint", "roster_announce", fv(TS) + LD(2, b"u") + LD(3, b"n") + T(4, 0) + V(1), "malformedBody")
body_err("body_receipt_msg_id_as_varint", "receipts", fv(TS) + LD(2, T(2, 0) + V(1)), "malformedBody")
body_err("body_receipt_from_node_as_fixed64", "receipts", fv(TS) + LD(2, T(1, 1) + bytes(8)), "malformedBody")
body_err("body_receipts_field_as_varint", "receipts", fv(TS) + T(2, 0) + V(1), "malformedBody")
body_err("body_receipt_entry_truncated_inside", "receipts", fv(TS) + LD(2, T(1, 5) + b"\x01\x00"), "malformedBody")
body_err("body_receipt_entry_with_group", "receipts", fv(TS) + LD(2, T(1, 5) + bytes(4) + bytes([0x7b])), "malformedBody")
body_err("body_field_number_zero", "text", fv(TS) + LD(2, b"hi") + b"\x00\x00", "malformedBody")
body_err("body_end_group_wire_type", "text", fv(TS) + LD(2, b"hi") + bytes([0x7c]), "malformedBody")
body_err("body_varint_11_bytes", "text", T(1, 0) + b"\x81" + b"\x80" * 9 + b"\x00" + LD(2, b"hi"), "malformedBody")
body_err("body_text_bytes_under_receipts_type", "receipts", fv(TS) + LD(2, b"hello"), "malformedBody")
body_err("body_text_bytes_under_roster_type", "roster_announce", fv(TS) + LD(2, b"hello"), "invalidBody")
body_err("body_text_181_bytes_multibyte_tail", "text", fv(TS) + LD(2, b"a" * 179 + "\u00e9".encode()), "invalidBody")
body_err("body_uid_65_bytes_multibyte", "roster_announce",
         fv(TS) + LD(2, "\u00e9".encode() * 32 + b"x") + LD(3, b"n") + T(4, 5) + struct.pack("<I", 1), "invalidBody")
body_err("body_name_33_bytes_multibyte", "roster_announce",
         fv(TS) + LD(2, b"u") + LD(3, b"x" * 31 + "\u00e9".encode()) + T(4, 5) + struct.pack("<I", 1), "invalidBody")
body_err("body_duplicate_ts_last_out_of_range", "text", fv(TS) + LD(2, b"hi") + fv(1 << 42), "invalidBody")
body_err("body_ts_int64_min", "text", T(1, 0) + V(1 << 63) + LD(2, b"hi"), "invalidBody")
body_err("body_receipts_eleven_empty_entries", "receipts", fv(TS) + LD(2, b"") * 11, "invalidBody")
body_err("body_roster_all_fields_absent", "roster_announce", b"\x48\x01", "invalidBody")

with open(os.path.join(OUT, "envelope.json"), "w") as f:
    json.dump(envelope, f, indent=1, ensure_ascii=False)
    f.write("\n")

# ------------------------------------------------------------------ crew_key
crew = {"format": 1, "cases": []}
for name, key in (("key_id_two_leading_zero_bytes", KZ4), ("key_id_one_leading_zero_byte", KZ2)):
    ek, kid = mk.derive(key)
    crew["cases"].append({"name": P(name), "crew_key": key.hex(), "key_id": "%08x" % kid,
                          "envelope_key": ek.hex(), "channel_name": mk.channel_name(kid)})
with open(os.path.join(OUT, "crew_key.json"), "w") as f:
    json.dump(crew, f, indent=1, ensure_ascii=False)
    f.write("\n")

# ------------------------------------------------------------------ qr
qr = {"format": 1, "encode": [], "decode_ok": [], "decode_errors": []}
K1B = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
BASE = "festymesh://join?v=1&id=4febea63&k=" + K1B + "&n="


def enc(name, key, crew_name, expect_qr):
    got = mk.qr_encode(key, crew_name)
    assert got == expect_qr, (name, got)
    qr["encode"].append({"name": P(name), "crew_key": key.hex(), "crew_name": crew_name, "qr": got})


def dok(name, q, key, crew_name):
    k, kid, nm = mk.qr_decode(q)
    assert k == key and nm.encode() == crew_name.encode(), (name, nm)
    qr["decode_ok"].append({"name": P(name), "qr": q, "crew_key": key.hex(), "key_id": "%08x" % kid, "crew_name": crew_name})


def derr(name, q, expect):
    try:
        mk.qr_decode(q)
        raise AssertionError(name)
    except mk.SpecError as e:
        assert e.code == expect, (name, e.code, expect)
    qr["decode_errors"].append({"name": P(name), "qr": q, "expect_error": expect})


enc("encode_space_only_name", K1, " ", BASE + "%20")
enc("encode_nfd_name_not_normalised", K1, "Cafe\u0301", BASE + "Cafe%CC%81")
enc("encode_sub_delims_always_escaped", K1, "a!*'()b", BASE + "a%21%2A%27%28%29b")
enc("encode_c1_control_escaped", K1, "a\u0085b", BASE + "a%C2%85b")
enc("encode_eight_emoji_32_bytes", K1, "\U0001F389" * 8, BASE + "%F0%9F%8E%89" * 8)
kz4b = mk.base64.urlsafe_b64encode(KZ4).decode().rstrip("=")
assert len(kz4b) == 43
enc("encode_key_id_zero_padded", KZ4, "Z", "festymesh://join?v=1&id=00003fa3&k=" + kz4b + "&n=Z")

dok("id_mixed_case", "festymesh://join?v=1&id=4FebEa63&k=" + K1B + "&n=Crew", K1, "Crew")
dok("id_zero_padded", "festymesh://join?v=1&id=00003fa3&k=" + kz4b + "&n=Z", KZ4, "Z")
dok("unknown_param_empty_value", BASE + "Crew&x=", K1, "Crew")
dok("name_single_space", BASE + "%20", K1, " ")
dok("name_trailing_raw_space_not_trimmed", BASE + "Crew ", K1, "Crew ")
dok("name_percent_25_not_double_decoded", BASE + "%2541", K1, "%41")
dok("name_raw_question_mark", BASE + "a?b", K1, "a?b")
dok("name_escaped_unreserved", BASE + "%41%62", K1, "Ab")
dok("name_mixed_case_escape_digits", BASE + "%c3%A9%C3%a9", K1, "\u00e9\u00e9")
dok("name_16_raw_two_byte_chars_32_bytes", BASE + "\u00e9" * 16, K1, "\u00e9" * 16)
dok("name_raw_c1_control_allowed", BASE + "a\u0085b", K1, "a\u0085b")
dok("name_nfd_preserved", BASE + "Cafe%CC%81", K1, "Cafe\u0301")
dok("name_noncharacter_and_bom_allowed", BASE + "%EF%BB%BF%EF%BF%BF", K1, "\ufeff\uffff")

derr("host_uppercase", "festymesh://JOIN?v=1&id=4febea63&k=" + K1B + "&n=Crew", "badScheme")
derr("hash_before_question_mark", "festymesh://join#?v=1&id=4febea63&k=" + K1B + "&n=Crew", "badScheme")
derr("scheme_mixed_case", "Festymesh://join?v=1&id=4febea63&k=" + K1B + "&n=Crew", "badScheme")
derr("double_question_mark", "festymesh://join??v=1&id=4febea63&k=" + K1B + "&n=Crew", "missingField")
derr("param_name_uppercase_V", "festymesh://join?V=1&id=4febea63&k=" + K1B + "&n=Crew", "missingField")
derr("duplicate_unknown_beats_missing_field", "festymesh://join?x=1&x=2", "malformed")
derr("hash_beats_empty_items", BASE + "Cr#ew&&", "malformed")
derr("missing_field_beats_bad_version", "festymesh://join?v=2&id=4febea63&k=" + K1B, "missingField")
derr("version_1_0", "festymesh://join?v=1.0&id=4febea63&k=" + K1B + "&n=Crew", "unsupportedVersion")
derr("version_plus_1", "festymesh://join?v=+1&id=4febea63&k=" + K1B + "&n=Crew", "unsupportedVersion")
derr("version_trailing_space", "festymesh://join?v=1 &id=4febea63&k=" + K1B + "&n=Crew", "unsupportedVersion")
derr("key_percent_escaped_char", "festymesh://join?v=1&id=4febea63&k=%41" + K1B[1:] + "&n=Crew", "badKey")
derr("key_trailing_space", "festymesh://join?v=1&id=4febea63&k=" + K1B + " &n=Crew", "badKey")
derr("key_45_chars", "festymesh://join?v=1&id=4febea63&k=" + K1B + "AA&n=Crew", "badKey")
derr("bad_key_beats_key_id_mismatch", "festymesh://join?v=1&id=4febea62&k=" + K1B[:-1] + "&n=Crew", "badKey")
derr("id_plus_sign", "festymesh://join?v=1&id=+febea63&k=" + K1B + "&n=Crew", "malformed")
derr("id_0x_prefix", "festymesh://join?v=1&id=0x4febea63&k=" + K1B + "&n=Crew", "malformed")
derr("id_fullwidth_digit", "festymesh://join?v=1&id=4febea6\uff13&k=" + K1B + "&n=Crew", "malformed")
derr("id_arabic_indic_digit", "festymesh://join?v=1&id=4febea6\u0663&k=" + K1B + "&n=Crew", "malformed")
derr("id_malformed_beats_bad_name", "festymesh://join?v=1&id=zz&k=" + K1B + "&n=", "malformed")
derr("name_raw_tab", BASE + "a\tb", "badName")
derr("name_raw_nul", BASE + "a\u0000b", "badName")
derr("name_raw_delete", BASE + "a\u007fb", "badName")
derr("name_trailing_newline_from_scanner", BASE + "Crew\n", "badName")
derr("name_trailing_crlf", BASE + "Crew\r\n", "badName")
derr("name_escaped_cr", BASE + "a%0Db", "badName")
derr("name_surrogate_escape", BASE + "%ED%A0%80", "badName")
derr("name_cesu8_surrogate_pair", BASE + "%ED%A0%BD%ED%B8%80", "badName")
derr("name_code_point_above_10ffff", BASE + "%F4%90%80%80", "badName")
derr("name_overlong_three_byte", BASE + "%E0%80%AF", "badName")
derr("name_33_bytes_multibyte_tail", BASE + "x" * 31 + "%C3%A9", "badName")
derr("name_17_raw_two_byte_chars_34_bytes", BASE + "\u00e9" * 17, "badName")
derr("name_escape_with_plus_sign", BASE + "a%+1b", "badName")
derr("name_escape_with_space", BASE + "a% 1b", "badName")
derr("name_escape_non_ascii_hex_digit", BASE + "a%4\uff11b", "badName")

with open(os.path.join(OUT, "qr.json"), "w") as f:
    json.dump(qr, f, indent=1, ensure_ascii=False)
    f.write("\n")

# ------------------------------------------------------------------ replay
DAY, FUT = 86_400_000, 600_000
T0 = 1_800_000_000_000
scen = []


def scenario(name, cap, steps):
    w = mk.Window(cap)
    out = []
    for now, node, msg, sent, expect, size in steps:
        v = w.check(node, msg, sent, now)
        assert (v, len(w.entries)) == (expect, size), (name, now, node, msg, v, len(w.entries))
        out.append({"now_ms": now, "from_node": node, "msg_id": "%016x" % msg, "sent_at_ms": sent,
                    "expect": expect, "expect_size": size})
    scen.append({"name": P(name), "capacity": cap, "steps": out})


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
with open(os.path.join(OUT, "replay.json"), "w") as f:
    json.dump({"format": 1, "max_age_ms": DAY, "max_future_ms": FUT, "scenarios": scen}, f, indent=1, ensure_ascii=False)
    f.write("\n")

print("\n".join(report))
print({k: len(v) for k, v in envelope.items() if k != "format"}, "qr", {k: len(v) for k, v in qr.items() if k != "format"},
      "replay", len(scen), "crew", len(crew["cases"]))
