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
            self.assertEqual(key.psk, RAW)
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
        self.assertEqual((key.psk, name), (RAW, "Crew"))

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
            "padded": K + "=",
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


if __name__ == "__main__":
    unittest.main()
