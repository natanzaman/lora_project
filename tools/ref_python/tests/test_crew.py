import unittest

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from festy_mesh.crew import CrewKey, hkdf_sha256


class HkdfTests(unittest.TestCase):
    def test_rfc5869_case_3(self) -> None:
        # RFC 5869 Appendix A.3: empty salt, empty info
        ikm = bytes.fromhex("0b" * 22)
        okm = hkdf_sha256(ikm, b"", b"", 42)
        self.assertEqual(
            okm.hex(),
            "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"
            "9d201395faa4b61a96c8",
        )

    def test_rfc5869_case_1(self) -> None:
        okm = hkdf_sha256(bytes.fromhex("0b" * 22), bytes.fromhex("000102030405060708090a0b0c"),
                          bytes.fromhex("f0f1f2f3f4f5f6f7f8f9"), 42)
        self.assertEqual(
            okm.hex(),
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"
            "34007208d5b887185865",
        )

    def test_matches_cryptography_hkdf(self) -> None:
        key = bytes(range(32))
        for info, n in ((b"festy-mesh/v1/envelope-key", 32), (b"festy-mesh/v1/key-id", 4)):
            ref = HKDF(algorithm=hashes.SHA256(), length=n, salt=None, info=info).derive(key)
            self.assertEqual(hkdf_sha256(key, b"", info, n), ref)

    def test_empty_salt_equals_32_zero_bytes(self) -> None:
        self.assertEqual(hkdf_sha256(b"k" * 32, b"", b"i", 32),
                         hkdf_sha256(b"k" * 32, bytes(32), b"i", 32))


class CrewKeyTests(unittest.TestCase):
    def test_rejects_wrong_length(self) -> None:
        for n in (0, 16, 31, 33, 64):
            with self.assertRaises(ValueError):
                CrewKey(bytes(n))

    def test_derivations_follow_spec(self) -> None:
        raw = bytes(range(32))
        k = CrewKey(raw)
        self.assertEqual(k.envelope_key, hkdf_sha256(raw, b"", b"festy-mesh/v1/envelope-key", 32))
        kid = hkdf_sha256(raw, b"", b"festy-mesh/v1/key-id", 4)
        self.assertEqual(k.key_id, int.from_bytes(kid, "big"))
        self.assertEqual(k.key_id_hex, kid.hex())
        self.assertEqual(len(k.key_id_hex), 8)
        self.assertEqual(k.channel_name, "fm" + kid.hex())
        self.assertEqual(len(k.channel_name), 10)
        self.assertEqual(k.psk, raw)

    def test_deterministic_and_distinct(self) -> None:
        a, b = CrewKey(bytes(32)), CrewKey(bytes(32))
        self.assertEqual((a.key_id, a.envelope_key), (b.key_id, b.envelope_key))
        c = CrewKey(bytes([1]) + bytes(31))
        self.assertNotEqual(a.envelope_key, c.envelope_key)
        self.assertNotEqual(a.envelope_key, a.psk)

    def test_generate(self) -> None:
        a, b = CrewKey.generate(), CrewKey.generate()
        self.assertEqual(len(a.psk), 32)
        self.assertNotEqual(a.psk, b.psk)

    def test_repr_redacts_key(self) -> None:
        k = CrewKey(bytes(range(32)))
        for text in (repr(k), str(k)):
            self.assertNotIn(bytes(range(32)).hex(), text)
            self.assertNotIn(str(list(range(32))), text)
            self.assertIn("redacted", text)


if __name__ == "__main__":
    unittest.main()
