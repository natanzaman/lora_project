import unittest

from festy_mesh import channel as ch
from festy_mesh.crew import CrewKey
from festy_mesh.protobuf_min import encode_bytes_field, encode_varint, encode_varint_field

LONGFAST_KEY = bytes.fromhex("d4f1bb3a20290759f0bcffabcf4e6901")


def key(n: int) -> CrewKey:
    return CrewKey(bytes([n]) * 32)


def data(portnum: int, payload: bytes = b"") -> bytes:
    return encode_varint_field(1, portnum) + encode_bytes_field(2, payload)


def crypt(k: CrewKey, packet_id: int, from_node: int, plaintext: bytes) -> bytes:
    return ch.ctr_crypt(k.channel_psk, packet_id, from_node, plaintext)


class HashTests(unittest.TestCase):
    def test_xor_basics(self) -> None:
        self.assertEqual(ch.xor_bytes(b""), 0)
        self.assertEqual(ch.xor_bytes(bytes([1, 2, 4])), 7)
        self.assertEqual(ch.channel_hash(b"", b""), 0)
        self.assertEqual(ch.channel_hash(b"\xff", b""), 255)
        self.assertEqual(ch.channel_hash(b"\xff", b"\x0f"), 0xF0)

    def test_longfast_cross_check(self) -> None:
        self.assertEqual(ch.channel_hash(b"LongFast", LONGFAST_KEY), 8)

    def test_no_substitution_of_empty_name_or_short_key(self) -> None:
        # a 1-byte PSK is hashed as given, never expanded
        self.assertEqual(ch.channel_hash(b"", b"\x01"), 1)

    def test_key_hash_uses_fm_name_and_channel_psk(self) -> None:
        k = key(7)
        expected = ch.xor_bytes(b"fm" + k.key_id_hex.encode()) ^ ch.xor_bytes(k.channel_psk)
        self.assertEqual(ch.key_channel_hash(k), expected)
        self.assertEqual(len(k.channel_name), 10)


class CipherTests(unittest.TestCase):
    def test_counter_block_layout(self) -> None:
        self.assertEqual(ch.counter_block(0x01020304, 0x0A0B0C0D).hex(),
                         "0403020100000000" + "0d0c0b0a" + "00000000")
        self.assertEqual(ch.counter_block(0xFFFFFFFF, 0xFFFFFFFF).hex(), "ffffffff00000000ffffffff00000000")

    def test_matches_manual_ecb_ctr(self) -> None:
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
        psk = bytes(range(32))
        pt = bytes(range(239))
        ecb = Cipher(algorithms.AES(psk), modes.ECB()).encryptor()
        block0 = ch.counter_block(0x12345678, 0x9ABCDEF0)
        ks = b""
        for i in range(15):
            blk = block0[:12] + i.to_bytes(4, "big")
            ks += ecb.update(blk)
        expected = bytes(a ^ b for a, b in zip(pt, ks))
        self.assertEqual(ch.ctr_crypt(psk, 0x12345678, 0x9ABCDEF0, pt), expected)

    def test_roundtrip_lengths(self) -> None:
        psk = key(1).channel_psk
        for n in (0, 1, 16, 17, 239):
            pt = bytes((i * 7) & 0xFF for i in range(n))
            ct = ch.ctr_crypt(psk, 0xFFFFFFFF, 0xFFFFFFFF, pt)
            self.assertEqual(len(ct), n)
            self.assertEqual(ch.ctr_crypt(psk, 0xFFFFFFFF, 0xFFFFFFFF, ct), pt)

    def test_id_and_from_both_matter(self) -> None:
        psk = key(1).channel_psk
        a = ch.ctr_crypt(psk, 1, 2, bytes(16))
        self.assertNotEqual(a, ch.ctr_crypt(psk, 2, 1, bytes(16)))
        self.assertNotEqual(a, ch.ctr_crypt(psk, 1, 3, bytes(16)))

    def test_bad_inputs(self) -> None:
        with self.assertRaises(ValueError):
            ch.ctr_crypt(bytes(16), 1, 1, b"")
        with self.assertRaises(ValueError):
            ch.ctr_crypt(bytes(32), 1 << 32, 1, b"")


class ValidDataTests(unittest.TestCase):
    def fields(self, hexstr: str):
        return ch.parse_data(bytes.fromhex(hexstr))

    def test_minimal_valid(self) -> None:
        f = self.fields("0801")
        self.assertEqual((f.portnum, f.payload), (1, b""))

    def test_empty_and_portnum_zero_invalid(self) -> None:
        self.assertIsNone(self.fields(""))
        self.assertIsNone(self.fields("0800"))
        self.assertIsNone(self.fields("1203616263"))  # payload only, portnum absent

    def test_last_portnum_wins_both_orders(self) -> None:
        self.assertEqual(self.fields("08010802").portnum, 2)
        self.assertIsNone(self.fields("08020800"))
        self.assertEqual(self.fields("08000801").portnum, 1)

    def test_portnum_full_64_bits(self) -> None:
        self.assertEqual(self.fields("0881808080 10".replace(" ", "")).portnum, (1 << 32) + 1)
        big = (1 << 53) + 5
        self.assertEqual(ch.parse_data(encode_varint_field(1, big)).portnum, big)

    def test_last_payload_wins_and_unknown_skipped(self) -> None:
        f = self.fields("0801" + "1201aa" + "1201bb" + "5a02ffff")
        self.assertEqual(f.payload, b"\xbb")

    def test_wrong_wire_types(self) -> None:
        for h in ("0801" + "10" + "05",       # payload as varint
                  "0801" + "20" + "05",       # dest as varint
                  "0a01aa",                    # portnum as LEN
                  "0801" + "1d00000000",      # want_response (3) as fixed32
                  "0801" + "4a00",            # bitfield (9) as LEN
                  "0801" + "2500"):           # dest right wire type but truncated
            self.assertIsNone(self.fields(h), h)
        self.assertIsNotNone(self.fields("0801" + "2500000000"))  # dest as fixed32 is fine

    def test_protobuf_violations(self) -> None:
        for h in ("0801" + "1205aa",           # truncated value
                  "0801" + "1b",               # group start (field 3 wt 3)
                  "0801" + "5b",               # group (unknown field) wt 3
                  "0801" + "00" + "00",        # field number 0
                  "0801" + "80",               # trailing partial tag
                  "0801" + "ff" * 10 + "01",   # overlong tag varint
                  "0801" + "5e00",             # wire type 6
                  "08" + "ff" * 10 + "01"):    # 11-byte varint
            self.assertIsNone(self.fields(h), h)

    def test_unknown_field_content_not_inspected(self) -> None:
        self.assertIsNotNone(self.fields("0801" + "5a02ffff"))

    def test_varint_over_64_bits_invalid(self) -> None:
        self.assertIsNone(ch.parse_data(b"\x08" + b"\xff" * 9 + b"\x02"))
        self.assertIsNotNone(ch.parse_data(b"\x08" + b"\xff" * 9 + b"\x01"))


class SelectTests(unittest.TestCase):
    A, B, C = key(1), key(2), key(3)
    PLAIN = data(256, b"x" * 40)

    def pkt(self, k: CrewKey, from_node: int = 100, packet_id: int = 5, plain: bytes | None = None):
        return crypt(k, packet_id, from_node, self.PLAIN if plain is None else plain)

    def select(self, ring, reg, enc, channel=None, from_node=100, packet_id=5):
        chan = ch.key_channel_hash(self.A) if channel is None else channel
        return ch.select_key([ch.KeyringEntry(o, k) for o, k in ring], reg, from_node, packet_id, chan, enc)

    def test_ok(self) -> None:
        r = self.select([("ann", self.A)], [(100, "ann")], self.pkt(self.A))
        self.assertEqual((r.result, r.owner, r.plaintext), ("ok", "ann", self.PLAIN))

    def test_no_candidate_is_nokey(self) -> None:
        r = self.select([("ann", self.A)], [(100, "ann")], self.pkt(self.A), channel=(ch.key_channel_hash(self.A) + 1) % 256)
        self.assertEqual(r.result, "noKey")
        self.assertIsNone(r.owner)

    def test_channel_above_255_matches_nothing(self) -> None:
        h = ch.key_channel_hash(self.A)
        r = self.select([("ann", self.A)], [(100, "ann")], self.pkt(self.A), channel=h + 256)
        self.assertEqual(r.result, "noKey")

    def test_wrong_key_same_hash_invalid_data_is_nokey(self) -> None:
        # a packet that is not Data under the candidate key
        enc = bytes(range(1, 30))
        r = self.select([("ann", self.A)], [(100, "ann")], enc)
        self.assertIn(r.result, ("noKey", "unboundNode"))
        if ch.is_valid_data(crypt(self.A, 5, 100, enc)):
            self.skipTest("fixture happened to decrypt to valid Data")
        self.assertEqual(r.result, "noKey")

    def test_portnum_zero_is_nokey(self) -> None:
        enc = self.pkt(self.A, plain=data(0, b"abc"))
        self.assertEqual(self.select([("ann", self.A)], [(100, "ann")], enc).result, "noKey")

    def test_unregistered_and_misregistered_are_unbound(self) -> None:
        enc = self.pkt(self.A)
        for reg in ([], [(101, "ann")], [(100, "bob")], [(100, "ann"), (100, "bob")]):
            r = self.select([("ann", self.A), ("bob", self.B)], reg, enc)
            self.assertEqual(r.result, "unboundNode", reg)

    def test_same_owner_listed_twice_is_one_person(self) -> None:
        r = self.select([("ann", self.A)], [(100, "ann"), (100, "ann")], self.pkt(self.A))
        self.assertEqual(r.result, "ok")

    def test_owner_compared_as_bytes(self) -> None:
        r = self.select([("Ann", self.A)], [(100, "ann")], self.pkt(self.A))
        self.assertEqual(r.result, "unboundNode")

    def find_colliding(self) -> CrewKey:
        h = ch.key_channel_hash(self.A)
        for n in range(4, 256):
            for m in range(0, 256):
                k = CrewKey(bytes([n, m]) + bytes(30))
                if k != self.A and ch.key_channel_hash(k) == h:
                    return k
        raise AssertionError("no collision")

    def test_collision_first_key_invalid_second_ok_any_order(self) -> None:
        other = self.find_colliding()
        enc = self.pkt(self.A)
        if ch.is_valid_data(crypt(other, 5, 100, self.PLAIN and enc)):
            self.skipTest("fixture collision decrypts to valid Data")
        for ring in ([("x", other), ("ann", self.A)], [("ann", self.A), ("x", other)]):
            r = self.select(ring, [(100, "ann")], enc)
            self.assertEqual((r.result, r.owner), ("ok", "ann"))

    def test_collision_both_valid_binding_decides(self) -> None:
        other = self.find_colliding()
        h = ch.key_channel_hash(self.A)
        plain = bytes.fromhex("0801")
        found = None
        for pid in range(200000):
            enc = crypt(self.A, pid, 100, plain)
            if ch.is_valid_data(crypt(other, pid, 100, enc)):
                found = pid, enc
                break
        self.assertIsNotNone(found)
        pid, enc = found
        for ring in ([("a", self.A), ("o", other)], [("o", other), ("a", self.A)]):
            for who, expect in (("a", self.A), ("o", other)):
                r = ch.select_key([ch.KeyringEntry(o, k) for o, k in ring], [(100, who)], 100, pid, h, enc)
                self.assertEqual((r.result, r.owner), ("ok", who))
                self.assertEqual(r.plaintext, crypt(expect, pid, 100, enc))
            r = ch.select_key([ch.KeyringEntry(o, k) for o, k in ring], [(100, "a"), (100, "o")], 100, pid, h, enc)
            self.assertEqual(r.result, "unboundNode")

    def test_duplicate_owner_in_keyring_rejected(self) -> None:
        with self.assertRaises(ValueError):
            self.select([("ann", self.A), ("ann", self.B)], [], self.pkt(self.A))

    def test_empty_encrypted_is_nokey(self) -> None:
        self.assertEqual(self.select([("ann", self.A)], [(100, "ann")], b"").result, "noKey")


if __name__ == "__main__":
    unittest.main()
