"""Review, Draft 2, chat UI and Draft 9 cases added to envelope.json (spec 5, 6, 7).

Cases adopted from the spec-conformance review; every expectation is written by hand from the spec.
"""
from .common import *  # noqa: F401,F403
from .envelope_base import *  # noqa: F401,F403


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


