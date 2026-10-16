"""Core cases of envelope.json (spec 6: seal_open, open_ok, open_errors, seal_errors).
"""
from .common import *  # noqa: F401,F403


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


