import unittest

from festy_mesh import friend, qr
from festy_mesh.crew import CrewKey
from festy_mesh.friend import FriendInviteError, decode_invite, encode_invite

RAW = bytes(range(32))
KEY = CrewKey(RAW)
K = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
ID = KEY.key_id_hex
BASE = f"festymesh://friend?v=1&id={ID}&k={K}&u=ann&n=Ann"


def code_of(s: str) -> str:
    try:
        decode_invite(s)
    except FriendInviteError as e:
        return e.code
    return "OK"


class FriendEncodeTests(unittest.TestCase):
    def test_exact_encoding(self) -> None:
        self.assertEqual(encode_invite(KEY, "ann", "Ann"), BASE)

    def test_percent_encoding(self) -> None:
        s = encode_invite(KEY, "a b&c=é", "N+😀")
        self.assertTrue(s.endswith("&u=a%20b%26c%3D%C3%A9&n=N%2B%F0%9F%98%80"), s)

    def test_limits(self) -> None:
        encode_invite(KEY, "u" * 64, "n" * 32)
        for uid, name, code in (("u" * 65, "n", "badUid"), ("", "n", "badUid"), ("a\n", "n", "badUid"),
                                ("u", "n" * 33, "badName"), ("u", "", "badName"), ("u", "\x7f", "badName")):
            with self.assertRaises(FriendInviteError) as cm:
                encode_invite(KEY, uid, name)
            self.assertEqual(cm.exception.code, code)

    def test_roundtrip(self) -> None:
        key, uid, name = decode_invite(encode_invite(KEY, "ü ñ/?", "Zoë 😀"))
        self.assertEqual((key, uid, name), (KEY, "ü ñ/?", "Zoë 😀"))


class FriendDecodeTests(unittest.TestCase):
    def test_ok(self) -> None:
        key, uid, name = decode_invite(BASE)
        self.assertEqual((key, uid, name), (KEY, "ann", "Ann"))

    def test_params_reordered_uppercase_id_plus_unknown(self) -> None:
        s = f"festymesh://friend?n=A%2BB+C&x=1&u=bob&k={K}&id={ID.upper()}&v=1"
        key, uid, name = decode_invite(s)
        self.assertEqual((uid, name), ("bob", "A+B+C"))

    def test_schemes_are_exclusive(self) -> None:
        self.assertEqual(code_of(BASE.replace("friend", "join")), "badScheme")
        self.assertEqual(code_of(f"festymesh://join?v=1&id={ID}&k={K}&n=Crew"), "badScheme")
        with self.assertRaises(qr.InviteError) as cm:
            qr.decode_invite(BASE)
        self.assertEqual(cm.exception.code, "badScheme")
        self.assertEqual(code_of("festymesh://friend?"), "malformed")
        self.assertEqual(code_of("festymesh://friends?v=1"), "badScheme")

    def test_missing_fields(self) -> None:
        for drop in ("v", "id", "k", "u", "n"):
            parts = [p for p in BASE.split("?")[1].split("&") if not p.startswith(drop + "=")]
            self.assertEqual(code_of(PREFIX + "&".join(parts)), "missingField", drop)

    def test_structure_errors(self) -> None:
        for s in (BASE + "#f", BASE + "&", BASE + "&x", BASE + "&=1", BASE + "&u=bob", BASE + "&x=1&x=2",
                  BASE + "&n=a=b"):
            self.assertEqual(code_of(s), "malformed", s)

    def test_u_errors(self) -> None:
        pre = BASE.rsplit("&u=", 1)[0]
        for u in ("", "a" * 65, "a%00b", "a%7F", "a%", "a%zz", "%FF", "%C3", "a\x01b"):
            self.assertEqual(code_of(f"{pre}&u={u}&n=Ann"), "badUid", repr(u))
        self.assertEqual(code_of(f"{pre}&u={'a' * 64}&n=Ann"), "OK")

    def test_check_order(self) -> None:
        pre = BASE.rsplit("&u=", 1)[0]
        self.assertEqual(code_of(f"{pre}&u=%00&n=%00"), "badName")  # name before uid
        self.assertEqual(code_of(f"{pre}&u=%00&n=Ann"), "badUid")
        # version, key, id come before both
        self.assertEqual(code_of(BASE.replace("v=1", "v=2").replace("u=ann", "u=")), "unsupportedVersion")
        self.assertEqual(code_of(BASE.replace(K, K[:-1]).replace("u=ann", "u=")), "badKey")
        self.assertEqual(code_of(BASE.replace(ID, "00000000" if ID != "00000000" else "00000001").replace("u=ann", "u=")),
                         "keyIdMismatch")

    def test_id_not_hex_is_malformed(self) -> None:
        self.assertEqual(code_of(BASE.replace(ID, "zzzzzzzz")), "malformed")
        self.assertEqual(code_of(BASE.replace(ID, ID[:7])), "malformed")

    def test_param_names_exact(self) -> None:
        self.assertEqual(code_of(BASE.replace("&u=", "&%75=")), "missingField")
        self.assertEqual(code_of(BASE.replace("&u=", "&U=")), "missingField")


PREFIX = friend.PREFIX

if __name__ == "__main__":
    unittest.main()
