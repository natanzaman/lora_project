"""Produces person.json (spec 8.1: friend invite encode/decode).

The oracle below is a direct reading of sections 8 and 8.1 (check order of the table, `friend` scheme,
`u` and `n` rules); every declared expectation is checked against it before the file is written.
Case inventory: the adversary's proposal (.build-orch/adversary-d1/proposed_person.json), re-derived.
"""
from .common import *  # noqa: F401,F403
from .qr import b64url, pct

PREFIX = "festymesh://friend?"
B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
HEX = "0123456789abcdefABCDEF"


def invite(key, uid, name, order=("v", "id", "k", "u", "n")):
    vals = {"v": "1", "id": f"{key_id(key):08x}", "k": b64url(key), "u": pct(uid), "n": pct(name)}
    return PREFIX + "&".join(f"{p}={vals[p]}" for p in order)


def _unb64(s):
    """Unpadded base64url to exactly 32 bytes; unused low bits of the last character are ignored."""
    if len(s) != 43 or any(c not in B64 for c in s):
        return None
    bits = 0
    for c in s:
        bits = (bits << 6) | B64.index(c)
    bits >>= 2  # 43 * 6 = 258 bits; 2 unused
    return bits.to_bytes(32, "big")


def _pct_decode(s):
    """Percent-decode the UTF-8 bytes of s (`+` literal); None on a bad escape."""
    raw, out, i = s.encode("utf-8"), bytearray(), 0
    while i < len(raw):
        if raw[i] == 0x25:
            h = raw[i + 1 : i + 3]
            if len(h) != 2 or any(chr(c) not in HEX for c in h):
                return None
            out.append(int(h.decode(), 16))
            i += 3
        else:
            out.append(raw[i])
            i += 1
    return bytes(out)


def _text(s, lo, hi):
    """Decoded value -> str, or None when out of length, invalid UTF-8 or holding a control character."""
    b = _pct_decode(s)
    if b is None or not lo <= len(b) <= hi:
        return None
    try:
        t = b.decode("utf-8")  # strict: no overlongs, surrogates, > U+10FFFF
    except UnicodeDecodeError:
        return None
    if any(ord(c) <= 0x1F or ord(c) == 0x7F for c in t):
        return None
    return t


def oracle_friend(s):
    """-> (key, key_id, uid, display_name) or an error string (spec 8 table with the 8.1 changes)."""
    if not s.startswith(PREFIX):
        return "badScheme"
    rest = s[len(PREFIX):]
    if "#" in s:
        return "malformed"
    params = {}
    for item in rest.split("&"):
        if item.count("=") != 1 or item.startswith("="):
            return "malformed"
        name, value = item.split("=")
        if name in params:
            return "malformed"
        params[name] = value
    if any(p not in params for p in ("v", "id", "k", "u", "n")):
        return "missingField"
    if params["v"] != "1":
        return "unsupportedVersion"
    key = _unb64(params["k"])
    if key is None:
        return "badKey"
    idv = params["id"]
    if len(idv) != 8 or any(c not in HEX for c in idv):
        return "malformed"
    if int(idv, 16) != key_id(key):
        return "keyIdMismatch"
    name = _text(params["n"], 1, 32)
    if name is None:
        return "badName"
    uid = _text(params["u"], 1, 64)
    if uid is None:
        return "badUid"
    return key, key_id(key), uid, name


def gen_person():
    doc = {"format": 1, "encode": [], "decode_ok": [], "decode_errors": []}
    KB = {k: b64url(k) for k in (K1, K2, K0, K4)}
    kid1 = f"{key_id(K1):08x}"
    b1 = KB[K1]
    base = f"{PREFIX}v=1&id={kid1}&k={b1}&u=uid-alice&n=Alice"

    def enc(name, key, uid, display):
        s = invite(key, uid, display)
        doc["encode"].append({"name": name, "key": hx(key), "uid": uid, "display_name": display, "invite": s})
        # the encoded form must decode back to its inputs
        assert oracle_friend(s) == (key, key_id(key), uid, display), name
        ok("decode_" + name, s, key, uid, display)
        return s

    def ok(name, s, key, uid, display):
        doc["decode_ok"].append({"name": name, "invite": s, "key": hx(key), "key_id": f"{key_id(key):08x}", "uid": uid, "display_name": display})
        assert oracle_friend(s) == (key, key_id(key), uid, display), name

    def err(name, s, code):
        doc["decode_errors"].append({"name": name, "invite": s, "expect_error": code})
        assert oracle_friend(s) == code, (name, oracle_friend(s), code)

    # ---- encode (each also becomes a decode_ok case)
    assert enc("simple", K1, "uid-alice", "Alice") == base
    enc("uid_reserved_chars_escaped", K2, "a b+c=d&e/f?g#h%", "Bob")
    enc("uid_unreserved_kept", K1, "Ab9-._~", "x")
    enc("uid_64_bytes_name_32_bytes", K4, "0123456789abcdef" * 4, "ABCDEFGHIJKLMNOPQRSTUVWXYZ012345")
    enc("unicode_uid_and_name", K2, "é", "Café ☕")
    enc("key_id_zero", K0, "z", "Zero id")
    enc("uid_c1_control_escaped", K1, "a\u0085b", "C1")
    enc("uid_64_bytes_two_byte_chars", K1, "é" * 32, "Alice")
    enc("name_32_bytes_multibyte", K3, "uid-3", "é" * 16)
    enc("uid_emoji", K3, "\U0001F389", "\U0001F389" * 8)
    enc("uid_equal_to_display_name", K1, "Alice", "Alice")
    enc("uid_percent_and_plus", K1, "100%+1", "p")
    enc("uid_single_space", K1, " ", "s")
    enc("uid_nfd_not_normalised", K1, "Café", "n")
    assert invite(K1, "uid-alice", "Alice", ("n", "u", "k", "id", "v")) != base

    # ---- decode_ok (non-canonical but valid)
    ok("params_reordered", invite(K1, "uid-alice", "Alice", ("n", "u", "k", "id", "v")), K1, "uid-alice", "Alice")
    ok("uppercase_key_id", base.replace(f"id={kid1}", f"id={kid1.upper()}"), K1, "uid-alice", "Alice")
    ok("unknown_param_ignored", base + "&x=1", K1, "uid-alice", "Alice")
    ok("unknown_param_first", base.replace("?", "?utm=zz&", 1), K1, "uid-alice", "Alice")
    ok("uppercase_U_is_unknown", base.replace("&u=uid-alice", "&u=uid-alice&U=other"), K1, "uid-alice", "Alice")
    ok("unknown_param_empty_value", base + "&x=", K1, "uid-alice", "Alice")
    ok("percent_encoded_param_name_is_unknown", base + "&%76=2", K1, "uid-alice", "Alice")
    ok("uid_lowercase_escape", base.replace("u=uid-alice", "u=a%2bb"), K1, "a+b", "Alice")
    ok("uid_lowercase_utf8_escape", base.replace("u=uid-alice", "u=%c3%a9"), K1, "é", "Alice")
    ok("uid_plus_is_literal_plus", base.replace("u=uid-alice", "u=a+b"), K1, "a+b", "Alice")
    ok("uid_raw_space", base.replace("u=uid-alice", "u=a b"), K1, "a b", "Alice")
    ok("uid_raw_non_ascii", base.replace("u=uid-alice", "u=é"), K1, "é", "Alice")
    ok("uid_raw_slash_and_question_mark", base.replace("u=uid-alice", "u=a/b?c"), K1, "a/b?c", "Alice")
    ok("uid_c1_control_allowed", base.replace("u=uid-alice", "u=%C2%85"), K1, "\u0085", "Alice")
    ok("uid_noncharacter_allowed", base.replace("u=uid-alice", "u=%EF%BF%BF"), K1, "￿", "Alice")
    ok("uid_leading_bom_kept", base.replace("u=uid-alice", "u=%EF%BB%BFx"), K1, "﻿x", "Alice")
    ok("uid_percent_25_not_double_decoded", base.replace("u=uid-alice", "u=%2541"), K1, "%41", "Alice")
    ok("uid_escaped_unreserved", base.replace("u=uid-alice", "u=%41%62"), K1, "Ab", "Alice")
    ok("uid_64_bytes_raw_two_byte_chars", base.replace("u=uid-alice", "u=" + "é" * 32), K1, "é" * 32, "Alice")
    ok("uid_case_preserved", base.replace("u=uid-alice", "u=UID-Alice"), K1, "UID-Alice", "Alice")
    ok("name_trailing_raw_space_not_trimmed", base.replace("n=Alice", "n=Alice "), K1, "uid-alice", "Alice ")
    ok("uid_trailing_raw_space_not_trimmed", base.replace("u=uid-alice", "u=uid-alice "), K1, "uid-alice ", "Alice")
    # last base64url character with non-zero unused low bits decodes to the same key (spec 8)
    idx = B64.index(b1[-1])
    assert idx & 3 == 0
    ok("k_nonzero_trailing_bits_accepted", base.replace(f"k={b1}", f"k={b1[:-1]}{B64[idx | 3]}"), K1, "uid-alice", "Alice")

    # ---- decode_errors
    crew = f"festymesh://join?v=1&id={kid1}&k={b1}&n=Crew"
    err("crew_invite_is_bad_scheme", crew, "badScheme")
    err("crew_invite_with_u_is_bad_scheme", f"festymesh://join?v=1&id={kid1}&k={b1}&u=uid-alice&n=Alice", "badScheme")
    err("scheme_friends_plural", base.replace("//friend?", "//friends?"), "badScheme")
    err("scheme_http", base.replace("festymesh", "https"), "badScheme")
    err("scheme_uppercase", base.replace("festymesh", "FESTYMESH"), "badScheme")
    err("scheme_no_question_mark", "festymesh://friend", "badScheme")
    err("authority_uppercase", base.replace("//friend?", "//FRIEND?"), "badScheme")
    err("path_after_friend", base.replace("//friend?", "//friend/?"), "badScheme")
    err("leading_space", " " + base, "badScheme")
    err("empty_string", "", "badScheme")
    err("bad_scheme_beats_fragment", crew + "#x", "badScheme")
    err("missing_u", f"{PREFIX}v=1&id={kid1}&k={b1}&n=Alice", "missingField")
    err("missing_n", f"{PREFIX}v=1&id={kid1}&k={b1}&u=uid-alice", "missingField")
    err("missing_v", f"{PREFIX}id={kid1}&k={b1}&u=uid-alice&n=Alice", "missingField")
    err("missing_id", f"{PREFIX}v=1&k={b1}&u=uid-alice&n=Alice", "missingField")
    err("missing_k", f"{PREFIX}v=1&id={kid1}&u=uid-alice&n=Alice", "missingField")
    err("percent_encoded_u_name_is_not_u", f"{PREFIX}v=1&id={kid1}&k={b1}&%75=uid-alice&n=Alice", "missingField")
    err("uppercase_U_alone_is_not_u", f"{PREFIX}v=1&id={kid1}&k={b1}&U=uid-alice&n=Alice", "missingField")
    err("missing_u_beats_bad_version", f"{PREFIX}v=2&id={kid1}&k={b1}&n=Alice", "missingField")
    err("missing_n_beats_bad_uid", f"{PREFIX}v=1&id={kid1}&k={b1}&u=", "missingField")
    err("fragment", base + "#frag", "malformed")
    err("fragment_beats_missing_u", f"{PREFIX}v=1&id={kid1}&k={b1}&n=Alice#x", "malformed")
    err("duplicate_u", base.replace("&n=Alice", "&u=uid-alice&n=Alice"), "malformed")
    err("duplicate_u_different_value", base.replace("&n=Alice", "&u=uid-bob&n=Alice"), "malformed")
    err("duplicate_n", base + "&n=Alice", "malformed")
    err("duplicate_unknown_param", base + "&x=1&x=2", "malformed")
    err("raw_equals_in_u", base.replace("u=uid-alice", "u=a=b"), "malformed")
    err("trailing_ampersand", base + "&", "malformed")
    err("empty_query", PREFIX, "malformed")
    err("item_without_equals", base + "&flag", "malformed")
    err("empty_param_name", base + "&=1", "malformed")
    err("duplicate_beats_bad_version", base.replace("v=1", "v=2") + "&u=x", "malformed")
    err("version_2", base.replace("v=1", "v=2"), "unsupportedVersion")
    err("version_leading_zero", base.replace("v=1", "v=01"), "unsupportedVersion")
    err("version_beats_bad_key", base.replace("v=1", "v=2").replace(b1, "short"), "unsupportedVersion")
    err("bad_key_short", base.replace(b1, "AAAA"), "badKey")
    err("bad_key_beats_bad_uid", f"{PREFIX}v=1&id={kid1}&k=AAAA&u=&n=Alice", "badKey")
    err("bad_key_beats_bad_name_and_uid", f"{PREFIX}v=1&id={kid1}&k=AAAA&u=&n=", "badKey")
    err("bad_key_standard_alphabet_plus", base.replace(b1, "+" + b1[1:]), "badKey")
    err("bad_key_padded_is_malformed", base.replace(f"k={b1}", f"k={b1}="), "malformed")
    err("key_id_mismatch", base.replace(f"id={kid1}", f"id={int(kid1, 16) ^ 1:08x}"), "keyIdMismatch")
    err("key_id_mismatch_beats_bad_uid", f"{PREFIX}v=1&id=00000000&k={b1}&u=&n=Alice", "keyIdMismatch")
    err("key_id_mismatch_beats_bad_name", f"{PREFIX}v=1&id=00000000&k={b1}&u=uid-alice&n=", "keyIdMismatch")
    err("id_malformed_beats_bad_uid", f"{PREFIX}v=1&id=xyz&k={b1}&u=&n=Alice", "malformed")
    err("id_7_digits", base.replace(f"id={kid1}", f"id={kid1[:-1]}"), "malformed")
    err("key_id_zero_wrong_id", invite(K0, "z", "Zero").replace("id=00000000", "id=00000001"), "keyIdMismatch")
    err("bad_name_beats_bad_uid", f"{PREFIX}v=1&id={kid1}&k={b1}&u=&n=", "badName")
    err("bad_name_beats_bad_uid_control", f"{PREFIX}v=1&id={kid1}&k={b1}&u=a%00b&n=%00", "badName")
    err("name_empty", base.replace("n=Alice", "n="), "badName")
    err("display_name_33_bytes", base.replace("n=Alice", "n=" + "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456"), "badName")
    err("display_name_17_two_byte_chars", base.replace("n=Alice", "n=" + pct("é" * 17)), "badName")
    err("name_nul", base.replace("n=Alice", "n=a%00b"), "badName")
    err("name_bad_escape", base.replace("n=Alice", "n=a%ZZ"), "badName")
    err("name_invalid_utf8", base.replace("n=Alice", "n=%FF"), "badName")
    err("uid_empty", base.replace("u=uid-alice", "u="), "badUid")
    err("uid_65_bytes", base.replace("u=uid-alice", "u=" + "0123456789abcdef" * 4 + "x"), "badUid")
    err("uid_33_two_byte_chars_66_bytes", base.replace("u=uid-alice", "u=" + pct("é" * 33)), "badUid")
    err("uid_65_bytes_raw_two_byte_tail", base.replace("u=uid-alice", "u=" + "x" * 63 + "é"), "badUid")
    err("uid_escaped_nul", base.replace("u=uid-alice", "u=a%00b"), "badUid")
    err("uid_raw_tab", base.replace("u=uid-alice", "u=a\tb"), "badUid")
    err("uid_raw_nul", base.replace("u=uid-alice", "u=a\u0000b"), "badUid")
    err("uid_escaped_unit_separator", base.replace("u=uid-alice", "u=a%1Fb"), "badUid")
    err("uid_escaped_delete", base.replace("u=uid-alice", "u=a%7Fb"), "badUid")
    err("uid_raw_delete", base.replace("u=uid-alice", "u=a\u007fb"), "badUid")
    err("uid_trailing_escaped_newline", base.replace("u=uid-alice", "u=uid-alice%0A"), "badUid")
    err("uid_trailing_raw_newline", base.replace("u=uid-alice", "u=uid-alice\n"), "badUid")
    err("uid_bad_escape_zz", base.replace("u=uid-alice", "u=a%ZZ"), "badUid")
    err("uid_truncated_escape", base.replace("u=uid-alice", "u=a%4"), "badUid")
    err("uid_lone_percent_end_before_n_moved", f"{PREFIX}v=1&id={kid1}&k={b1}&n=Alice&u=a%", "badUid")
    err("uid_escape_with_plus_sign", base.replace("u=uid-alice", "u=a%+1b"), "badUid")
    err("uid_escape_with_space", base.replace("u=uid-alice", "u=a% 1b"), "badUid")
    err("uid_invalid_utf8_ff", base.replace("u=uid-alice", "u=%FF"), "badUid")
    err("uid_overlong_encoding", base.replace("u=uid-alice", "u=%C0%AF"), "badUid")
    err("uid_surrogate_escape", base.replace("u=uid-alice", "u=%ED%A0%80"), "badUid")
    err("uid_above_10ffff", base.replace("u=uid-alice", "u=%F4%90%80%80"), "badUid")
    err("uid_truncated_sequence", base.replace("u=uid-alice", "u=%E2%98"), "badUid")

    assert_unique_names("person", [doc[k] for k in ("encode", "decode_ok", "decode_errors")])
    return doc
