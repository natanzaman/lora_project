"""Produces qr.json (spec 3: crew QR payload encode/decode), incl. review and Draft 2 cases.
"""
from .common import *  # noqa: F401,F403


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


