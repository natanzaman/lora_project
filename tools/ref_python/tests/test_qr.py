import unittest

from festy_mesh.crew import CrewKey
from festy_mesh.qr import InviteError, decode_invite, encode_invite

RAW = bytes(range(32))
KEY = CrewKey(RAW)
K = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"  # base64url, no padding, of bytes 0..31
ID = KEY.key_id_hex
BASE = f"festymesh://join?v=1&id={ID}&k={K}&n=Crew"


def code_of(s: str) -> str:
    try:
        decode_invite(s)
    except InviteError as e:
        return e.code
    return "OK"


class QrEncodeTests(unittest.TestCase):
    def test_exact_encoding(self) -> None:
        self.assertEqual(encode_invite(KEY, "Crew"), BASE)
        self.assertEqual(len(K), 43)

    def test_percent_encoding_rules(self) -> None:
        self.assertEqual(encode_invite(KEY, "a b+c%d").split("&n=")[1], "a%20b%2Bc%25d")
        self.assertEqual(encode_invite(KEY, "A-z.0_9~").split("&n=")[1], "A-z.0_9~")
        self.assertEqual(encode_invite(KEY, "é").split("&n=")[1], "%C3%A9")  # uppercase hex
        self.assertEqual(encode_invite(KEY, "😀").split("&n=")[1], "%F0%9F%98%80")

    def test_parameter_order_and_no_trailer(self) -> None:
        s = encode_invite(KEY, "x")
        self.assertTrue(s.startswith("festymesh://join?v=1&id="))
        self.assertTrue(s.endswith("&n=x"))
        self.assertNotIn("=", K)

    def test_round_trip_awkward_names(self) -> None:
        for name in ("Crew 1", "a+b", "100%", "%41", "Ünï cödé", "日本語の名前", "😀 party", "a&b=c#d", "x" * 32):
            key, got = decode_invite(encode_invite(KEY, name))
            self.assertEqual(got, name)
            self.assertEqual(key.key_bytes, RAW)
            self.assertEqual(key.key_id, KEY.key_id)

    def test_encode_rejects_bad_names(self) -> None:
        for name in ("", "x" * 33, "é" * 17, "a\nb", "a\x00", "\x7f", "\ud800"):
            with self.assertRaises(InviteError) as cm:
                encode_invite(KEY, name)
            self.assertEqual(cm.exception.code, "badName")
        encode_invite(KEY, "é" * 16)  # exactly 32 bytes


class QrDecodeTests(unittest.TestCase):
    def test_ok(self) -> None:
        key, name = decode_invite(BASE)
        self.assertEqual((key.key_bytes, name), (RAW, "Crew"))

    def test_bad_scheme(self) -> None:
        for s in ("", "festymesh://join", "FESTYMESH://join?v=1", " " + BASE, "http://join?v=1",
                  "festymesh://join/?v=1", "festymesh://joinx?v=1", "festymesh:join?v=1"):
            self.assertEqual(code_of(s), "badScheme", s)

    def test_fragment_is_malformed(self) -> None:
        self.assertEqual(code_of(BASE + "#frag"), "malformed")
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=Cr%23ew#")), "malformed")
        self.assertEqual(code_of("festymesh://join?#"), "malformed")

    def test_malformed_items(self) -> None:
        self.assertEqual(code_of("festymesh://join?"), "malformed")
        self.assertEqual(code_of(BASE + "&"), "malformed")
        self.assertEqual(code_of(BASE + "&flag"), "malformed")
        self.assertEqual(code_of(BASE + "&=x"), "malformed")
        self.assertEqual(code_of(BASE + "&n=Other"), "malformed")  # duplicate param
        self.assertEqual(code_of(BASE + "&z=1&z=2"), "malformed")  # duplicate unknown param
        self.assertEqual(code_of(BASE.replace("&", "&&", 1)), "malformed")

    def test_missing_field(self) -> None:
        for drop in ("v=1&", f"id={ID}&", f"k={K}&", "&n=Crew"):
            self.assertEqual(code_of(BASE.replace(drop, "")), "missingField", drop)
        self.assertEqual(code_of("festymesh://join?a=b"), "missingField")

    def test_unsupported_version(self) -> None:
        for v in ("2", "0", "", "01", "1 ", "%31"):
            self.assertEqual(code_of(BASE.replace("v=1", f"v={v}")), "unsupportedVersion", v)

    def test_bad_key(self) -> None:
        bad = {
            "standard alphabet +": K[:10] + "+" + K[11:],
            "standard alphabet /": K[:10] + "/" + K[11:],
            "short": K[:-1],
            "long": K + "A",
            "empty": "",
            "space": K[:10] + " " + K[11:],
            "64 chars": "A" * 64,
        }
        for label, k in bad.items():
            self.assertEqual(code_of(BASE.replace(K, k)), "badKey", label)
        # padding is a raw '=' in the value: the split step fails first
        self.assertEqual(code_of(BASE.replace(K, K + "=")), "malformed")

    def test_key_id(self) -> None:
        self.assertEqual(code_of(BASE.replace(ID, ID.upper())), "OK")
        wrong = f"{(KEY.key_id + 1) & 0xFFFFFFFF:08x}"
        self.assertEqual(code_of(BASE.replace(ID, wrong)), "keyIdMismatch")
        self.assertEqual(code_of(BASE.replace(ID, ID[:7])), "malformed")  # 7 digits
        self.assertEqual(code_of(BASE.replace(ID, ID + "0")), "malformed")  # 9 digits
        self.assertEqual(code_of(BASE.replace(ID, "zzzzzzzz")), "malformed")
        self.assertEqual(code_of(BASE.replace(ID, "")), "malformed")
        self.assertEqual(code_of(BASE.replace(ID, "+" + ID[1:])), "malformed")
        self.assertEqual(code_of(BASE.replace(ID, "_" + ID[1:])), "malformed")
        self.assertEqual(code_of(BASE.replace(ID, " " + ID[1:])), "malformed")

    def test_plus_is_literal(self) -> None:
        _, name = decode_invite(BASE.replace("n=Crew", "n=a+b"))
        self.assertEqual(name, "a+b")

    def test_percent_decoding(self) -> None:
        _, name = decode_invite(BASE.replace("n=Crew", "n=%c3%A9%2b%20"))
        self.assertEqual(name, "é+ ")

    def test_bad_names(self) -> None:
        for label, n in {
            "empty": "",
            "33 bytes": "x" * 33,
            "33 bytes encoded": "%41" * 33,
            "control": "a%0Ab",
            "nul": "%00",
            "del": "%7F",
            "bad escape": "%zz",
            "truncated escape": "ab%4",
            "lone percent": "%",
            "invalid utf8": "%FF",
            "truncated utf8": "%C3",
            "overlong": "%C0%80",
            "surrogate": "%ED%A0%80",
            "raw newline": "a\nb",
        }.items():
            self.assertEqual(code_of(BASE.replace("n=Crew", f"n={n}")), "badName", label)
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=" + "x" * 32)), "OK")
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=" + "%C3%A9" * 16)), "OK")

    def test_extra_unknown_param_ignored(self) -> None:
        self.assertEqual(code_of(BASE + "&future=1"), "OK")
        self.assertEqual(code_of(BASE.replace("v=1", "x=1&v=1")), "OK")

    def test_param_order_free(self) -> None:
        s = f"festymesh://join?n=Crew&k={K}&id={ID}&v=1"
        self.assertEqual(code_of(s), "OK")

    def test_check_order(self) -> None:
        # table order: version, key, id, name
        s = f"festymesh://join?v=2&id=zz&k=bad&n="
        self.assertEqual(code_of(s), "unsupportedVersion")
        s = f"festymesh://join?v=1&id=zz&k=bad&n="
        self.assertEqual(code_of(s), "badKey")
        s = f"festymesh://join?v=1&id=zz&k={K}&n="
        self.assertEqual(code_of(s), "malformed")


class QrSplitRuleTests(unittest.TestCase):
    """Spec 8 (Draft 2): exactly one '=' per item, names never percent-decoded."""

    def test_raw_equals_in_value_is_malformed(self) -> None:
        for s in (
            BASE.replace("n=Crew", "n=a=b"),
            BASE.replace("n=Crew", "n=Crew="),
            BASE.replace("n=Crew", "n==Crew"),
            BASE.replace("v=1", "v==1"),
            BASE.replace("v=1", "v=1="),
            BASE + "&future=a=b",             # unknown parameters too
            BASE + "&x==",
        ):
            self.assertEqual(code_of(s), "malformed", s)

    def test_split_runs_before_missing_field_and_later_checks(self) -> None:
        self.assertEqual(code_of("festymesh://join?v=2=3"), "malformed")
        self.assertEqual(code_of("festymesh://join?a=b=c"), "malformed")
        self.assertEqual(code_of(f"festymesh://join?v=2&id=zz&k=bad&n=a=b"), "malformed")

    def test_escaped_equals_in_name_decodes(self) -> None:
        _, name = decode_invite(BASE.replace("n=Crew", "n=a%3Db%3d"))
        self.assertEqual(name, "a=b=")

    def test_encoder_escapes_equals(self) -> None:
        s = encode_invite(KEY, "a=b")
        self.assertTrue(s.endswith("&n=a%3Db"))
        self.assertEqual(s.count("="), 4)  # one per parameter
        self.assertEqual(decode_invite(s)[1], "a=b")

    def test_names_never_percent_decoded(self) -> None:
        # %76 is an unknown parameter named "%76", not "v"
        no_v = f"festymesh://join?%76=1&id={ID}&k={K}&n=Crew"
        self.assertEqual(code_of(no_v), "missingField")
        self.assertEqual(code_of(BASE + "&%76=2"), "OK")
        self.assertEqual(code_of(BASE.replace("n=Crew", "%6E=Crew")), "missingField")
        # an encoded name may duplicate nothing: "%76" and "v" are different names
        self.assertEqual(code_of(BASE.replace("v=1", "%76=1&v=1")), "OK")

    def test_names_case_sensitive(self) -> None:
        self.assertEqual(code_of(BASE.replace("v=1", "V=1")), "missingField")
        self.assertEqual(code_of(BASE.replace("n=Crew", "N=Crew")), "missingField")
        self.assertEqual(code_of(BASE + "&V=2"), "OK")

    def test_values_of_v_id_k_compared_as_written(self) -> None:
        self.assertEqual(code_of(BASE.replace("v=1", "v=%31")), "unsupportedVersion")
        self.assertEqual(code_of(BASE.replace(K, K[:-1] + "%" + f"{ord(K[-1]):02X}")), "badKey")
        self.assertEqual(code_of(BASE.replace(ID, "%" + f"{ord(ID[0]):02X}" + ID[1:])), "malformed")

    def test_raw_characters_accepted_in_name(self) -> None:
        for raw, want in ((" ", " "), ("/", "/"), ("?", "?"), ("é", "é"), ("a b/c?d", "a b/c?d")):
            _, name = decode_invite(BASE.replace("n=Crew", f"n={raw}"))
            self.assertEqual(name, want)

    def test_c1_controls_allowed_c0_and_del_rejected(self) -> None:
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=%C2%80%C2%9F")), "OK")
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=%1F")), "badName")
        self.assertEqual(code_of(BASE.replace("n=Crew", "n=%7f")), "badName")

    def test_nonzero_trailing_key_bits_accepted(self) -> None:
        # the 43rd char carries 2 unused low bits: '8' is 60 (1111_00); '9', '-', '_' are 61..63
        self.assertEqual(K[-1], "8")
        for last in "9-_":
            key, _ = decode_invite(BASE.replace(K, K[:-1] + last))
            self.assertEqual(key.key_bytes, RAW, last)

    def test_bom_and_noncharacter_name_kept(self) -> None:
        for name in ("\ufeffCrew", "a\uffffb"):
            key, got = decode_invite(encode_invite(KEY, name))
            self.assertEqual(got.encode("utf-8"), name.encode("utf-8"))


if __name__ == "__main__":
    unittest.main()
