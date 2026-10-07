import unittest

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from festy_mesh.crew import CrewKey, channel_psk, envelope_key, hkdf_sha256, key_id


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
        self.assertEqual(k.channel_psk, hkdf_sha256(raw, b"", b"festy-mesh/v1/channel-psk", 32))
        self.assertEqual(k.key_bytes, raw)

    def test_deterministic_and_distinct(self) -> None:
        a, b = CrewKey(bytes(32)), CrewKey(bytes(32))
        self.assertEqual((a.key_id, a.envelope_key, a.channel_psk), (b.key_id, b.envelope_key, b.channel_psk))
        c = CrewKey(bytes([1]) + bytes(31))
        self.assertNotEqual(a.envelope_key, c.envelope_key)
        self.assertNotEqual(a.channel_psk, c.channel_psk)

    def test_generate(self) -> None:
        a, b = CrewKey.generate(), CrewKey.generate()
        self.assertEqual(len(a.key_bytes), 32)
        self.assertNotEqual(a.key_bytes, b.key_bytes)
        self.assertNotEqual(a.channel_psk, b.channel_psk)

    def test_repr_redacts_key(self) -> None:
        k = CrewKey(bytes(range(32)))
        for text in (repr(k), str(k)):
            self.assertNotIn(bytes(range(32)).hex(), text)
            self.assertNotIn(str(list(range(32))), text)
            self.assertIn("redacted", text)


class ChannelPskTests(unittest.TestCase):
    """Spec 2/12: the node gets channelPSK, never the crew key."""

    KEYS = (bytes(32), bytes(range(32)), b"\xff" * 32, bytes([1]) + bytes(31))

    def test_matches_cryptography_hkdf(self) -> None:
        for raw in self.KEYS:
            ref = HKDF(algorithm=hashes.SHA256(), length=32, salt=None,
                       info=b"festy-mesh/v1/channel-psk").derive(raw)
            self.assertEqual(channel_psk(raw), ref)
            self.assertEqual(CrewKey(raw).channel_psk, ref)

    def test_psk_is_32_bytes(self) -> None:
        # 32 bytes selects AES-256 in ChannelSettings.psk
        for raw in self.KEYS:
            self.assertEqual(len(channel_psk(raw)), 32)

    def test_differs_from_crew_key_and_envelope_key(self) -> None:
        for raw in self.KEYS:
            k = CrewKey(raw)
            self.assertNotEqual(k.channel_psk, raw)
            self.assertNotEqual(k.channel_psk, k.envelope_key)
            self.assertNotEqual(k.envelope_key, raw)

    def test_module_functions_match_properties(self) -> None:
        raw = bytes(range(32))
        k = CrewKey(raw)
        self.assertEqual(channel_psk(raw), k.channel_psk)
        self.assertEqual(envelope_key(raw), k.envelope_key)
        self.assertEqual(key_id(raw), k.key_id)
        self.assertEqual(channel_psk(bytearray(raw)), k.channel_psk)

    def test_rejects_wrong_length(self) -> None:
        for bad in (b"", bytes(31), bytes(33), "00" * 32, None):
            with self.assertRaises(ValueError):
                channel_psk(bad)  # type: ignore[arg-type]

    def test_no_raw_key_psk_accessor(self) -> None:
        # the Draft 1 `psk` property returned the crew key itself; it must be gone
        self.assertFalse(hasattr(CrewKey(bytes(32)), "psk"))

    def test_shell_one_liner(self) -> None:
        # the documented `python -c` usage, as a shell script would run it
        import subprocess
        import sys
        from pathlib import Path
        raw = bytes(range(32))
        out = subprocess.run(
            [sys.executable, "-c",
             f"from festy_mesh.crew import channel_psk; print(channel_psk(bytes.fromhex('{raw.hex()}')).hex())"],
            cwd=Path(__file__).resolve().parent.parent, capture_output=True, text=True, check=True,
        ).stdout.strip()
        self.assertEqual(out, channel_psk(raw).hex())


if __name__ == "__main__":
    unittest.main()
