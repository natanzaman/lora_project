import struct
import unittest
from unittest import mock

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from festy_mesh import envelope as E
from festy_mesh.crew import CrewKey, hkdf_sha256
from festy_mesh.envelope import EnvelopeError, open_envelope, seal

RAW = bytes(range(32))
KEY = CrewKey(RAW)
OTHER = CrewKey(bytes(range(1, 33)))
NODE = 0xAABBCCDD
NONCE = bytes.fromhex("0102030405060708090a0b0c")
SENT = 1_700_000_000_000


# ---- test-local protobuf builders (independent of festy_mesh.protobuf_min) --------

def varint(n: int) -> bytes:
    n &= (1 << 64) - 1
    out = b""
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def fvar(field: int, n: int) -> bytes:
    return varint(field << 3) + varint(n)


def fld(field: int, data: bytes) -> bytes:
    return varint(field << 3 | 2) + varint(len(data)) + data


def f32(field: int, n: int) -> bytes:
    return varint(field << 3 | 5) + struct.pack("<I", n)


def f64(field: int, n: int) -> bytes:
    return varint(field << 3 | 1) + struct.pack("<Q", n)


def aad(version: int, type_id: int, key_id: int, node: int) -> bytes:
    return bytes([version, type_id]) + struct.pack(">II", key_id, node)


def raw_envelope(plaintext: bytes, *, type_id: int = 1, key: CrewKey = KEY, node: int = NODE,
                 nonce: bytes = NONCE, enc_key: bytes | None = None) -> bytes:
    """Authentic envelope around arbitrary plaintext (to reach checks 8 and 9)."""
    ct = AESGCM(enc_key or key.envelope_key).encrypt(nonce, plaintext, aad(1, type_id, key.key_id, node))
    return fvar(1, 1) + fvar(2, type_id) + f32(3, key.key_id) + fld(4, nonce) + fld(5, ct)


def code(fn) -> str:
    try:
        fn()
    except EnvelopeError as e:
        return e.code
    return "OK"


def op(data: bytes, key: CrewKey = KEY, node: int = NODE) -> str:
    return code(lambda: open_envelope(key, node, data))


def text_body(text: str = "hello", sent: int = SENT) -> dict:
    return {"sent_at_ms": sent, "text": text}


def receipts_body(n: int = 2) -> dict:
    return {"sent_at_ms": SENT, "receipts": [{"from_node": 0x10000000 + i, "msg_id": 0x1122334455667788 + i} for i in range(n)]}


ROSTER = {"sent_at_ms": SENT, "uid": "uid-1", "display_name": "Alice", "node_num": NODE}  # spec 7: node_num == fromNode
EVENT = {"sent_at_ms": SENT, "kind": 1, "ref": "pin:42", "eta_min": 15}
VALID = seal(KEY, NODE, "text", text_body(), NONCE)


class ByteExactTests(unittest.TestCase):
    def test_hand_assembled_text_envelope(self) -> None:
        envelope_key = hkdf_sha256(RAW, b"", b"festy-mesh/v1/envelope-key", 32)
        key_id = hkdf_sha256(RAW, b"", b"festy-mesh/v1/key-id", 4)
        sent = SENT  # 1_700_000_000_000 = 0x18BCFE56800 -> varint computed by hand below
        v = bytearray()
        n = sent
        while n >= 0x80:
            v.append((n & 0x7F) | 0x80)
            n >>= 7
        v.append(n)
        self.assertEqual(len(v), 6)
        plaintext = b"\x08" + bytes(v) + b"\x12\x05hello"
        the_aad = b"\x01\x01" + key_id + NODE.to_bytes(4, "big")
        self.assertEqual(len(the_aad), 10)
        ct = AESGCM(envelope_key).encrypt(NONCE, plaintext, the_aad)
        expected = b"\x08\x01\x10\x01\x1d" + key_id[::-1] + b"\x22\x0c" + NONCE + b"\x2a" + bytes([len(ct)]) + ct
        self.assertEqual(seal(KEY, NODE, "text", text_body(), NONCE), expected)
        self.assertEqual(len(expected), 24 + 1 + len(ct))
        detail = E.seal_detailed(KEY, NODE, "text", text_body(), NONCE)
        self.assertEqual(detail["body_plaintext"], plaintext)
        self.assertEqual(detail["aad"], the_aad)
        self.assertEqual(detail["ciphertext"], ct)
        self.assertEqual(detail["msg_id"], 0x0102030405060708)

    def test_hand_assembled_roster_and_receipts(self) -> None:
        pt = (fvar(1, SENT) + fld(2, b"uid-1") + fld(3, b"Alice") + b"\x25" + struct.pack("<I", NODE))
        self.assertEqual(E.encode_body("roster_announce", ROSTER), pt)
        r = receipts_body(2)
        pt = fvar(1, SENT)
        for x in r["receipts"]:
            pt += fld(2, b"\x0d" + struct.pack("<I", x["from_node"]) + b"\x11" + struct.pack("<Q", x["msg_id"]))
        self.assertEqual(E.encode_body("receipts", r), pt)

    def test_zero_values_omitted(self) -> None:
        self.assertEqual(E.encode_body("text", text_body("x", 0)), b"\x12\x01x")
        r = {"sent_at_ms": 0, "receipts": [{"from_node": 0, "msg_id": 0}, {"from_node": 5, "msg_id": 0}]}
        self.assertEqual(E.encode_body("receipts", r), b"\x12\x00" + b"\x12\x05\x0d\x05\x00\x00\x00")

    def test_key_id_zero_omitted(self) -> None:
        k = CrewKey(RAW)
        k._key_id = 0  # a real key with keyId 0 has probability 2^-32
        env = seal(k, NODE, "text", text_body(), NONCE)
        self.assertEqual(env[:2], b"\x08\x01")
        self.assertEqual(env[2:4], b"\x10\x01")
        self.assertEqual(env[4:6], b"\x22\x0c")  # no 0x1d field
        self.assertEqual(env[18], 0x2A)
        ct_len = env[19]  # one-byte length varint
        self.assertEqual(len(env), 19 + 1 + ct_len)  # spec 3.1: 19 + length varint + ciphertext
        self.assertEqual(open_envelope(k, NODE, env)[0], "text")
        # explicit zero key_id field is also accepted by decoders
        explicit = b"\x08\x01\x10\x01\x1d\x00\x00\x00\x00" + env[4:]
        self.assertEqual(open_envelope(k, NODE, explicit)[0], "text")

    def test_large_ciphertext_uses_two_byte_length(self) -> None:
        env = seal(KEY, NODE, "text", text_body("a" * 160), NONCE)
        self.assertEqual(env[23], 0x2A)
        self.assertEqual(env[24] & 0x80, 0x80)
        self.assertEqual(((env[24] & 0x7F) | (env[25] << 7)), len(env) - 26)

    def test_random_nonce_by_default(self) -> None:
        a = E.seal_detailed(KEY, NODE, "text", text_body())
        b = E.seal_detailed(KEY, NODE, "text", text_body())
        self.assertEqual(len(a["nonce"]), 12)
        self.assertNotEqual(a["nonce"], b["nonce"])


class RoundTripTests(unittest.TestCase):
    def test_all_types(self) -> None:
        for t, body in (("text", text_body("héllo 😀")), ("receipts", receipts_body(10)), ("roster_announce", ROSTER),
                        ("event", EVENT)):
            env = seal(KEY, NODE, t, body)
            got_t, msg_id, got = open_envelope(KEY, NODE, env)
            self.assertEqual((got_t, got), (t, body))
            self.assertEqual(msg_id, int.from_bytes(env[11:19], "big"))  # nonce starts at offset 11

    def test_msg_id_is_be_of_nonce(self) -> None:
        _, msg_id, _ = open_envelope(KEY, NODE, VALID)
        self.assertEqual(msg_id, 0x0102030405060708)

    def test_zero_sent_at_and_zero_receipt_round_trip(self) -> None:
        body = {"sent_at_ms": 0, "receipts": [{"from_node": 0, "msg_id": 0}]}
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "receipts", body))[2], body)

    def test_receipt_order_preserved(self) -> None:
        body = receipts_body(5)
        body["receipts"].reverse()
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "receipts", body))[2], body)

    def test_every_byte_flip_fails(self) -> None:
        for t, body in (("text", text_body()), ("receipts", receipts_body(3)), ("roster_announce", ROSTER),
                        ("event", EVENT)):
            env = seal(KEY, NODE, t, body, NONCE)
            for i in range(len(env)):
                for mask in (0x01, 0x80, 0xFF):
                    bad = bytearray(env)
                    bad[i] ^= mask
                    with self.assertRaises(EnvelopeError, msg=f"{t} byte {i} mask {mask:#x}"):
                        open_envelope(KEY, NODE, bytes(bad))

    def test_truncations_fail(self) -> None:
        for n in range(len(VALID)):
            with self.assertRaises(EnvelopeError):
                open_envelope(KEY, NODE, VALID[:n])


class OpenErrorTableTests(unittest.TestCase):
    def test_1_malformed(self) -> None:
        cases = {
            "truncated tail": VALID[:-1],
            "truncated in nonce": VALID[:12],
            "version wrong wire type": b"\x0a\x01\x01" + VALID[2:],
            "type wrong wire type": b"\x08\x01\x12\x01\x01" + VALID[4:],
            "key_id as varint": b"\x08\x01\x10\x01\x18\x05" + VALID[9:],
            "nonce as varint": b"\x08\x01\x10\x01\x20\x05",
            "ciphertext as fixed32": b"\x08\x01\x10\x01\x2d\x00\x00\x00\x00",
            "huge length": b"\x08\x01\x10\x01\x22\xff\xff\xff\x7f",
            "varint truncated": b"\x08\x81",
            "varint 11 bytes": b"\x08" + b"\xff" * 10 + b"\x01",
            "field zero": b"\x00\x01",
            "group start": b"\x0b",
            "group end unknown": b"\x0c",
            "wire type 6": b"\x7e",
            "wire type 7": b"\x7f",
            "truncated fixed64 unknown": b"\x41\x00\x00",
            "truncated fixed32 unknown": b"\x3d\x00",
        }
        for label, data in cases.items():
            self.assertEqual(op(data), "malformed", label)

    def test_2_unsupported_version(self) -> None:
        self.assertEqual(op(b"\x08\x02" + VALID[2:]), "unsupportedVersion")
        self.assertEqual(op(b"\x08\x00" + VALID[2:]), "unsupportedVersion")
        self.assertEqual(op(VALID[2:]), "unsupportedVersion")  # absent version == 0
        self.assertEqual(op(b""), "unsupportedVersion")
        # version is judged before anything else is looked at
        self.assertEqual(op(b"\x08\x02\x10\x09\x22\x01\x00"), "unsupportedVersion")

    def test_3_unknown_type(self) -> None:
        for t in (0, 5, 6, 255, 1 << 40):
            data = b"\x08\x01" + fvar(2, t) + VALID[4:]
            self.assertEqual(op(data), "unknownType", t)
        # type 4 is known in Draft 9: these bytes reach GCM under an AAD with type 4
        self.assertEqual(op(b"\x08\x01" + fvar(2, 4) + VALID[4:]), "authFailed")
        # the check-order intent: type 5 beats a bad nonce, and a repeated type takes the last
        self.assertEqual(op(b"\x08\x01" + fvar(2, 5) + VALID[4:9] + fld(4, bytes(5)) + VALID[23:]), "unknownType")
        self.assertEqual(op(b"\x08\x01" + fvar(2, 1) + fvar(2, 5) + VALID[4:]), "unknownType")
        self.assertEqual(op(b"\x08\x01" + fvar(2, 5) + fvar(2, 1) + VALID[4:]), "OK")
        self.assertEqual(op(b"\x08\x01" + VALID[4:]), "unknownType")  # absent type
        self.assertEqual(op(b"\x08\x01" + fvar(2, -1) + VALID[4:]), "unknownType")

    def test_4_bad_nonce_length(self) -> None:
        head = VALID[:9]
        ct = fld(5, bytes(40))
        for n in (0, 11, 13, 16):
            self.assertEqual(op(head + fld(4, bytes(n)) + ct), "badNonceLength", n)
        self.assertEqual(op(head + ct), "badNonceLength")
        # before keyIdMismatch
        wrong_id = b"\x08\x01\x10\x01\x1d\x01\x02\x03\x04"
        self.assertEqual(op(wrong_id + fld(4, bytes(5)) + ct), "badNonceLength")

    def test_5_key_id_mismatch(self) -> None:
        self.assertEqual(op(VALID, key=OTHER), "keyIdMismatch")
        wrong = VALID[:5] + bytes([VALID[5] ^ 1]) + VALID[6:]
        self.assertEqual(op(wrong), "keyIdMismatch")
        no_id = VALID[:4] + VALID[9:]
        self.assertEqual(op(no_id), "keyIdMismatch")
        # before ciphertextTooShort
        short = VALID[:5] + bytes([VALID[5] ^ 1]) + VALID[6:23] + b"\x2a\x01\x00"
        self.assertEqual(op(short), "keyIdMismatch")

    def test_6_ciphertext_too_short(self) -> None:
        head = VALID[:23]
        for n in (0, 1, 15, 16):
            self.assertEqual(op(head + fld(5, bytes(n))), "ciphertextTooShort", n)
        self.assertEqual(op(head), "ciphertextTooShort")  # absent ciphertext
        self.assertEqual(op(head + fld(5, bytes(17))), "authFailed")  # 17 is long enough

    def test_7_auth_failed(self) -> None:
        self.assertEqual(op(VALID, node=NODE ^ 1), "authFailed")  # wrong from_node
        for n in (0, 1, 0xFFFFFFFF):
            self.assertEqual(op(VALID, node=n), "authFailed")
        # same key_id, different envelope key
        forged = raw_envelope(b"\x12\x01x", enc_key=OTHER.envelope_key)
        self.assertEqual(op(forged), "authFailed")
        # type swapped in the header without re-encrypting
        swapped = raw_envelope(b"\x12\x01x", type_id=1).replace(b"\x10\x01", b"\x10\x03", 1)
        self.assertEqual(op(swapped), "authFailed")
        # key_id substituted by the right value but tag from another aad
        self.assertEqual(op(raw_envelope(b"\x12\x01x", node=NODE + 1)), "authFailed")

    def test_8_malformed_body(self) -> None:
        cases = {
            "invalid utf8 text": (1, fvar(1, SENT) + fld(2, b"\xff\xfe")),
            "truncated utf8": (1, fld(2, b"abc\xc3")),
            "overlong utf8": (1, fld(2, b"\xc0\x80")),
            "surrogate utf8": (1, fld(2, b"\xed\xa0\x80")),
            "invalid utf8 uid": (3, fvar(1, SENT) + fld(2, b"\xff") + fld(3, b"x") + f32(4, 1)),
            "invalid utf8 name": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"\x80") + f32(4, 1)),
            "truncated body": (1, b"\x12\x05ab"),
            "sent_at wrong wire type": (1, fld(1, b"\x01") + fld(2, b"x")),
            "text wrong wire type": (1, fvar(1, SENT) + fvar(2, 5)),
            "node_num wrong wire type": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"n") + fvar(4, 5)),
            "receipt wrong wire type": (2, fvar(2, 5)),
            "receipt entry truncated": (2, fld(2, b"\x0d\x01")),
            "receipt from_node wire type": (2, fld(2, fvar(1, 5))),
            "receipt msg_id wire type": (2, fld(2, f32(2, 5))),
            "receipt entry not fixed64": (2, fld(2, b"\x11\x00\x00")),
            "varint truncated": (1, b"\x08\x80"),
        }
        for label, (t, pt) in cases.items():
            self.assertEqual(op(raw_envelope(pt, type_id=t)), "malformedBody", label)

    def test_9_invalid_body(self) -> None:
        rcpt = fld(2, f32(1, 1) + f64(2, 2))
        cases = {
            "empty text": (1, fvar(1, SENT)),
            "text 161 bytes": (1, fvar(1, SENT) + fld(2, b"a" * 161)),
            "0 receipts": (2, fvar(1, SENT)),
            "11 receipts": (2, fvar(1, SENT) + rcpt * 11),
            "empty uid": (3, fvar(1, SENT) + fld(3, b"n") + f32(4, 1)),
            "65-byte uid": (3, fvar(1, SENT) + fld(2, b"u" * 65) + fld(3, b"n") + f32(4, 1)),
            "empty name": (3, fvar(1, SENT) + fld(2, b"u") + f32(4, 1)),
            "33-byte name": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"n" * 33) + f32(4, 1)),
            "node_num 0": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"n")),
            "node_num explicit 0": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"n") + f32(4, 0)),
            "node_num not from_node": (3, fvar(1, SENT) + fld(2, b"u") + fld(3, b"n") + f32(4, NODE ^ 1)),
            "negative sent_at_ms": (1, fvar(1, -1) + fld(2, b"x")),
            "sent_at_ms 2**42": (1, fvar(1, 1 << 42) + fld(2, b"x")),
            "sent_at_ms 2**63": (1, fvar(1, 1 << 63) + fld(2, b"x")),
            "roster sent_at 2**42": (3, fvar(1, 1 << 42) + fld(2, b"u") + fld(3, b"n") + f32(4, 1)),
            "receipts sent_at 2**42": (2, fvar(1, 1 << 42) + rcpt),
        }
        for label, (t, pt) in cases.items():
            self.assertEqual(op(raw_envelope(pt, type_id=t)), "invalidBody", label)

    def test_limits_accepted_at_boundary(self) -> None:
        rcpt = fld(2, f32(1, 1) + f64(2, 2))
        ok = {
            "text 160": (1, fvar(1, SENT) + fld(2, b"a" * 160)),
            "text 1": (1, fld(2, b"a")),
            "10 receipts": (2, fvar(1, SENT) + rcpt * 10),
            "sent_at 2**42-1": (1, fvar(1, (1 << 42) - 1) + fld(2, b"x")),
            "uid 64 name 32": (3, fvar(1, SENT) + fld(2, b"u" * 64) + fld(3, b"n" * 32) + f32(4, NODE)),
        }
        for label, (t, pt) in ok.items():
            self.assertEqual(op(raw_envelope(pt, type_id=t)), "OK", label)

    def test_body_not_checked_in_char_count(self) -> None:
        # 61 three-byte chars = 183 bytes: too long although only 61 characters
        pt = fld(2, ("€" * 61).encode())
        self.assertEqual(op(raw_envelope(pt)), "invalidBody")


class SealErrorTests(unittest.TestCase):
    def seal_code(self, t: str, body, nonce=NONCE) -> str:
        return code(lambda: seal(KEY, NODE, t, body, nonce))

    def test_invalid_bodies(self) -> None:
        rc = {"from_node": 1, "msg_id": 2}
        bad = [
            ("text", text_body("")),
            ("text", text_body("a" * 161)),
            ("text", text_body("€" * 61)),
            ("text", text_body("x", -1)),
            ("text", text_body("x", 1 << 42)),
            ("text", {"sent_at_ms": SENT}),
            ("text", {"sent_at_ms": SENT, "text": 5}),
            ("text", {"sent_at_ms": True, "text": "x"}),
            ("text", text_body("\ud800")),
            ("text", None),
            ("receipts", {"sent_at_ms": SENT, "receipts": []}),
            ("receipts", {"sent_at_ms": SENT, "receipts": [rc] * 11}),
            ("receipts", {"sent_at_ms": SENT, "receipts": [{"from_node": 1 << 32, "msg_id": 2}]}),
            ("receipts", {"sent_at_ms": SENT, "receipts": [{"from_node": 1, "msg_id": 1 << 64}]}),
            ("receipts", {"sent_at_ms": SENT, "receipts": [{"from_node": -1, "msg_id": 1}]}),
            ("roster_announce", dict(ROSTER, uid="")),
            ("roster_announce", dict(ROSTER, uid="u" * 65)),
            ("roster_announce", dict(ROSTER, display_name="")),
            ("roster_announce", dict(ROSTER, display_name="n" * 33)),
            ("roster_announce", dict(ROSTER, display_name="é" * 17)),
            ("roster_announce", dict(ROSTER, node_num=0)),
            ("roster_announce", dict(ROSTER, node_num=1 << 32)),
            ("roster_announce", dict(ROSTER, sent_at_ms=1 << 42)),
            ("roster_announce", dict(ROSTER, node_num=NODE ^ 1)),
        ]
        for t, body in bad:
            self.assertEqual(self.seal_code(t, body), "invalidBody", (t, body))

    def test_boundaries_accepted(self) -> None:
        for t, body in (("text", text_body("a" * 160, (1 << 42) - 1)), ("text", text_body("a", 0)),
                        ("roster_announce", dict(ROSTER, uid="u" * 64, display_name="n" * 32))):
            self.assertEqual(self.seal_code(t, body), "OK")

    def test_bad_nonce_length(self) -> None:
        for n in (0, 8, 11, 13, 16):
            self.assertEqual(self.seal_code("text", text_body(), bytes(n)), "badNonceLength")

    def test_payload_too_large_guard(self) -> None:
        with mock.patch.object(E, "MAX_ENVELOPE_BYTES", 100):
            self.assertEqual(self.seal_code("text", text_body("a" * 100)), "payloadTooLarge")
            self.assertEqual(self.seal_code("text", text_body("a")), "OK")

    def test_unknown_type_name(self) -> None:
        self.assertEqual(self.seal_code("position", text_body()), "unknownType")

    def test_bad_from_node(self) -> None:
        for n in (-1, 1 << 32):
            with self.assertRaises(ValueError):
                seal(KEY, n, "text", text_body())


class AadTests(unittest.TestCase):
    def test_layout(self) -> None:
        self.assertEqual(E.build_aad(1, 2, 0xA1B2C3D4, 0x01020304).hex(), "0102a1b2c3d401020304")

    def test_from_node_bound(self) -> None:
        env = seal(KEY, 7, "text", text_body())
        self.assertEqual(op(env, node=7), "OK")
        self.assertEqual(op(env, node=8), "authFailed")


class ToleranceTests(unittest.TestCase):
    """Spec 3.2: decoders accept non-canonical but valid protobuf."""

    @staticmethod
    def parts(plaintext: bytes = b"\x08\x01\x12\x01x") -> dict:
        ct = AESGCM(KEY.envelope_key).encrypt(NONCE, plaintext, aad(1, 1, KEY.key_id, NODE))
        return {"version": fvar(1, 1), "type": fvar(2, 1), "key_id": f32(3, KEY.key_id),
                "nonce": fld(4, NONCE), "ciphertext": fld(5, ct)}

    def test_reordered_fields(self) -> None:
        p = self.parts()
        data = p["ciphertext"] + p["nonce"] + p["key_id"] + p["type"] + p["version"]
        self.assertEqual(op(data), "OK")
        data = p["nonce"] + p["version"] + p["ciphertext"] + p["key_id"] + p["type"]
        self.assertEqual(op(data), "OK")

    def test_unknown_fields_of_every_wire_type(self) -> None:
        p = self.parts()
        base = p["version"] + p["type"] + p["key_id"] + p["nonce"] + p["ciphertext"]
        extras = {
            "varint": fvar(15, 300),
            "fixed64": f64(9, 0x0102030405060708),
            "length-delimited": fld(6, b"unknown"),
            "empty length-delimited": fld(7, b""),
            "fixed32": f32(100, 7),
            "big field number": fvar(2**28, 1),
        }
        for label, extra in extras.items():
            self.assertEqual(op(extra + base), "OK", f"prefix {label}")
            self.assertEqual(op(base + extra), "OK", f"suffix {label}")
            self.assertEqual(op(p["version"] + extra + p["type"] + p["key_id"] + extra
                                + p["nonce"] + p["ciphertext"] + extra), "OK", f"interleaved {label}")
        self.assertEqual(op(base + b"".join(extras.values())), "OK")

    def test_non_minimal_varints(self) -> None:
        p = self.parts()
        ct = AESGCM(KEY.envelope_key).encrypt(NONCE, b"\x08\x01\x12\x01x", aad(1, 1, KEY.key_id, NODE))
        data = (b"\x08\x81\x00" + b"\x10\x81\x80\x00" + p["key_id"] + b"\x22\x8c\x00" + NONCE
                + b"\x2a" + bytes([(len(ct) & 0x7F) | 0x80, len(ct) >> 7]) + ct)
        self.assertEqual(op(data), "OK")
        # 10-byte encoding of 1
        data = b"\x08" + b"\x81" + b"\x80" * 8 + b"\x00" + p["type"] + p["key_id"] + p["nonce"] + p["ciphertext"]
        self.assertEqual(op(data), "OK")

    def test_repeated_singular_last_wins(self) -> None:
        p = self.parts()
        rest = p["type"] + p["key_id"] + p["nonce"] + p["ciphertext"]
        self.assertEqual(op(fvar(1, 2) + p["version"] + rest), "OK")
        self.assertEqual(op(p["version"] + fvar(1, 2) + rest), "unsupportedVersion")
        self.assertEqual(op(f32(3, 1) + p["version"] + p["type"] + p["key_id"] + p["nonce"] + p["ciphertext"]), "OK")

    def test_explicit_default_values(self) -> None:
        p = self.parts()
        self.assertEqual(op(p["version"] + p["type"] + p["key_id"] + p["nonce"] + p["ciphertext"]
                            + fvar(15, 0)), "OK")

    def test_body_reordered_unknown_and_non_minimal(self) -> None:
        for t, pt, expected in (
            (1, fld(2, b"hi") + fvar(1, 5), {"sent_at_ms": 5, "text": "hi"}),
            (1, fvar(1, 5) + fvar(9, 1) + fld(2, b"hi") + f64(10, 1) + f32(11, 2) + fld(12, b"z"),
             {"sent_at_ms": 5, "text": "hi"}),
            (1, b"\x08\x85\x80\x00" + fld(2, b"hi"), {"sent_at_ms": 5, "text": "hi"}),
            (1, fld(2, b"old") + fvar(1, 5) + fld(2, b"hi"), {"sent_at_ms": 5, "text": "hi"}),  # last wins
            (1, fvar(1, 0) + fld(2, b"hi"), {"sent_at_ms": 0, "text": "hi"}),
            (3, f32(4, NODE) + fld(3, b"N") + fld(2, b"U") + fvar(1, 5),
             {"sent_at_ms": 5, "uid": "U", "display_name": "N", "node_num": NODE}),
            (2, fld(2, f64(2, 7) + f32(1, 3) + fvar(9, 1)) + fvar(1, 5),
             {"sent_at_ms": 5, "receipts": [{"from_node": 3, "msg_id": 7}]}),
            (2, fld(2, b"") + fvar(1, 5), {"sent_at_ms": 5, "receipts": [{"from_node": 0, "msg_id": 0}]}),
        ):
            self.assertEqual(open_envelope(KEY, NODE, raw_envelope(pt, type_id=t))[2], expected, pt.hex())


def tag(field: int, wt: int) -> bytes:
    return varint(field << 3 | wt)


def body_of(pt: bytes, t: int = 1):
    """Open an authentic envelope around plaintext pt; the body or the error code."""
    try:
        return open_envelope(KEY, NODE, raw_envelope(pt, type_id=t))[2]
    except EnvelopeError as e:
        return e.code


REST = VALID[2:]  # VALID without its leading version field


class VersionFirstTests(unittest.TestCase):
    """Spec 3.3: the four-step version procedure."""

    def test_step2_last_version_not_1_wins_over_violation(self) -> None:
        cases = {
            "v2 truncated": b"\x08\x02" + REST[:5],
            "v2 then group": b"\x08\x02\x0b",
            "v2 then end group": b"\x08\x02\x0c",
            "v2 then wire type 6": b"\x08\x02\x0e",
            "v2 then wire type 7": b"\x08\x02\x0f",
            "v2 then field 0": b"\x08\x02\x00\x00",
            "v2 then field 2^29": b"\x08\x02" + varint(1 << 32) + b"\x00",
            "v2 then type as length": b"\x08\x02\x12\x01\x01",
            "v2 then varint overflow": b"\x08\x02\x10" + b"\xff" * 10,
            "v2 then huge length": b"\x08\x02\x22\xff\xff\xff\xff\x0f",
            "v0 explicit then violation": b"\x08\x00\x0b",
            "v1 then v2 then violation": b"\x08\x01\x08\x02\x0b",
            "v 2^32+1 then violation": fvar(1, (1 << 32) + 1) + b"\x0b",
            "v max u64 then violation": b"\x08" + b"\xff" * 9 + b"\x01" + b"\x0b",
            "v2 after valid prefix then violation": b"\x10\x01\x08\x02\x7f",
        }
        for label, data in cases.items():
            self.assertEqual(op(data), "unsupportedVersion", label)

    def test_step3_violation_without_bad_version_is_malformed(self) -> None:
        cases = {
            "garbage before version": b"\x0b\x08\x02",
            "violation then v2": b"\x0f\x08\x02",
            "v1 then violation": b"\x08\x01\x0b",
            "v2 then v1 then violation": b"\x08\x02\x08\x01\x0b",
            "version as length": b"\x0a\x01\x02" + REST,
            "version as fixed32": b"\x0d\x02\x00\x00\x00" + REST,
            "version varint overflow": b"\x08" + b"\xff" * 9 + b"\x02" + REST,
            "version varint 11 bytes": b"\x08" + b"\x80" * 10 + b"\x00" + REST,
            "version truncated": b"\x08\x82",
            "no version then violation": REST + b"\x0b",
            "valid v1 envelope truncated": VALID[:-3],
        }
        for label, data in cases.items():
            self.assertEqual(op(data), "malformed", label)

    def test_step4_full_parse_version_not_1(self) -> None:
        self.assertEqual(op(b""), "unsupportedVersion")
        self.assertEqual(op(REST), "unsupportedVersion")
        self.assertEqual(op(fvar(15, 1)), "unsupportedVersion")
        self.assertEqual(op(fvar(1, 0) + REST), "unsupportedVersion")
        self.assertEqual(op(fvar(1, 2) + REST), "unsupportedVersion")

    def test_full_64_bit_version_compare(self) -> None:
        for v in ((1 << 32) + 1, (1 << 8) + 1, (1 << 64) - 1, 1 << 63, 257):
            self.assertEqual(op(fvar(1, v) + REST), "unsupportedVersion", hex(v))
        # a non-minimal encoding of 1 is still 1
        self.assertEqual(op(b"\x08\x81\x80\x80\x80\x80\x80\x80\x80\x80\x00" + REST), "OK")

    def test_last_version_wins(self) -> None:
        self.assertEqual(op(fvar(1, 2) + fvar(1, 1) + REST), "OK")
        self.assertEqual(op(fvar(1, 1) + REST + fvar(1, 2)), "unsupportedVersion")

    def test_version_before_other_checks(self) -> None:
        # bad type, bad nonce, wrong key id, short ciphertext: version still reported first
        self.assertEqual(op(b"\x08\x02\x10\x09\x1d\x00\x00\x00\x01\x22\x01\x00\x2a\x00"), "unsupportedVersion")


class DecodingRuleTests(unittest.TestCase):
    """Spec 3.2 applied to the envelope (violation = malformed)."""

    def test_unknown_field_number_range(self) -> None:
        top = (1 << 29) - 1
        self.assertEqual(op(VALID + fvar(top, 1)), "OK")
        self.assertEqual(op(VALID + fld(top, b"x")), "OK")
        self.assertEqual(op(VALID + varint(1 << 32) + b"\x00"), "malformed")
        self.assertEqual(op(VALID + varint((1 << 29) << 3 | 2) + b"\x00"), "malformed")
        self.assertEqual(op(VALID + b"\x00"), "malformed")
        self.assertEqual(op(VALID + b"\x02\x00"), "malformed")  # field 0, wire type 2

    def test_groups_and_reserved_wire_types_rejected_for_known_and_unknown(self) -> None:
        for wt in (3, 4, 6, 7):
            for field in (2, 3, 4, 5, 6, 1000):
                self.assertEqual(op(VALID + tag(field, wt) + bytes(8)), "malformed", (field, wt))

    def test_unknown_fields_skipped_uninspected(self) -> None:
        self.assertEqual(op(VALID + fld(6, b"\xff\xfe\xc0\x80")), "OK")
        self.assertEqual(op(fld(9, b"\x0b\x0f\x00") + VALID), "OK")  # garbage protobuf inside
        self.assertEqual(op(VALID + fvar(7, (1 << 64) - 1)), "OK")
        self.assertEqual(op(VALID + fvar(7, 0) + varint(7 << 3) + b"\xff" * 9 + b"\x02"), "malformed")

    def test_wrong_wire_type_for_known_field(self) -> None:
        for field, wt in ((1, 1), (1, 5), (2, 2), (2, 5), (3, 0), (3, 1), (3, 2), (4, 0), (4, 5), (5, 0), (5, 1)):
            self.assertEqual(op(VALID + tag(field, wt) + bytes(8)), "malformed", (field, wt))

    def test_full_64_bit_type_compare(self) -> None:
        for t in ((1 << 32) + 1, (1 << 32) + 2, (1 << 8) + 1, (1 << 64) - 1, (1 << 63) + 3):
            self.assertEqual(op(b"\x08\x01" + fvar(2, t) + VALID[4:]), "unknownType", hex(t))

    def test_last_wins_for_singular_envelope_fields(self) -> None:
        self.assertEqual(op(VALID + fld(4, bytes(5))), "badNonceLength")
        self.assertEqual(op(fld(4, bytes(5)) + VALID), "OK")
        self.assertEqual(op(VALID + f32(3, KEY.key_id ^ 1)), "keyIdMismatch")
        self.assertEqual(op(VALID + fld(5, bytes(3))), "ciphertextTooShort")
        self.assertEqual(op(VALID + fvar(2, 9)), "unknownType")

    def test_open_does_not_enforce_section_6_limits(self) -> None:
        big = VALID + fld(99, bytes(300))
        self.assertGreater(len(big), 244)
        self.assertEqual(op(big), "OK")


class BodyDecodingRuleTests(unittest.TestCase):
    """Spec 3.2 applied to bodies (violation = malformedBody)."""

    def test_body_varint_overflow(self) -> None:
        self.assertEqual(body_of(b"\x08" + b"\xff" * 9 + b"\x02" + fld(2, b"x")), "malformedBody")
        self.assertEqual(body_of(b"\x08" + b"\x80" * 10 + b"\x00" + fld(2, b"x")), "malformedBody")
        self.assertEqual(body_of(fld(2, b"x") + varint(9 << 3) + b"\xff" * 10), "malformedBody")

    def test_body_field_number_range(self) -> None:
        self.assertEqual(body_of(fld(2, b"x") + fvar((1 << 29) - 1, 1)), {"sent_at_ms": 0, "text": "x"})
        self.assertEqual(body_of(fld(2, b"x") + varint(1 << 32) + b"\x00"), "malformedBody")
        self.assertEqual(body_of(fld(2, b"x") + b"\x00\x00"), "malformedBody")

    def test_body_bad_wire_types(self) -> None:
        for t, base in ((1, fld(2, b"x")), (2, fld(2, b"")), (3, fld(2, b"u") + fld(3, b"n") + f32(4, 1))):
            for wt in (3, 4, 6, 7):
                for field in (1, 2, 9):
                    self.assertEqual(body_of(base + tag(field, wt) + bytes(8), t), "malformedBody", (t, field, wt))

    def test_known_fields_are_per_message(self) -> None:
        # in TextBody, field 4 is unknown (skipped); field 3 is reply_to and must be a Receipt
        self.assertEqual(body_of(fld(2, b"x") + fvar(4, 1) + fld(5, b"\xff")), {"sent_at_ms": 0, "text": "x"})
        self.assertEqual(body_of(fld(2, b"x") + fld(3, b"\xff")), "malformedBody")
        self.assertEqual(body_of(fld(2, b"x") + fvar(3, 1)), "malformedBody")
        # in RosterAnnounceBody they are known
        roster = fld(2, b"u") + fld(3, b"n") + f32(4, 1)
        self.assertEqual(body_of(roster + fld(3, b"\xff"), 3), "malformedBody")
        self.assertEqual(body_of(roster + fvar(4, 1), 3), "malformedBody")
        self.assertEqual(body_of(roster + fvar(3, 1), 3), "malformedBody")

    def test_unknown_body_field_with_invalid_utf8_skipped(self) -> None:
        self.assertEqual(body_of(fld(2, b"hi") + fld(7, b"\xff\xc0\x80\xed\xa0\x80")), {"sent_at_ms": 0, "text": "hi"})

    def test_every_string_occurrence_validated(self) -> None:
        self.assertEqual(body_of(fld(2, b"\xff") + fld(2, b"ok")), "malformedBody")
        self.assertEqual(body_of(fld(2, b"ok") + fld(2, b"\xc3")), "malformedBody")
        tail = f32(4, 1)
        self.assertEqual(body_of(fld(2, b"\x80") + fld(2, b"u") + fld(3, b"n") + tail, 3), "malformedBody")
        self.assertEqual(body_of(fld(2, b"u") + fld(3, b"\xed\xa0\x80") + fld(3, b"n") + tail, 3), "malformedBody")
        # replaced occurrences that are valid: last wins
        self.assertEqual(body_of(fld(2, b"old") + fld(2, b"new")), {"sent_at_ms": 0, "text": "new"})

    def test_rfc3629_utf8(self) -> None:
        bad = (b"\xc0\xaf", b"\xe0\x80\xaf", b"\xf0\x80\x80\xaf",   # overlong
               b"\xed\xa0\x80", b"\xed\xbf\xbf",                    # surrogates
               b"\xf4\x90\x80\x80", b"\xf5\x80\x80\x80", b"\xff",  # above U+10FFFF / invalid lead
               b"\x80", b"a\xbfb", b"\xe2\x82")                     # stray / truncated
        for b in bad:
            self.assertEqual(body_of(fld(2, b)), "malformedBody", b.hex())

    def test_bom_and_noncharacters_kept(self) -> None:
        for s in ("\ufeffhi", "\ufeff", "a\uffffb", "\U0010ffff", "\ufdd0"):
            self.assertEqual(body_of(fld(2, s.encode("utf-8"))), {"sent_at_ms": 0, "text": s}, repr(s))
            env = seal(KEY, NODE, "text", text_body(s))
            self.assertEqual(open_envelope(KEY, NODE, env)[2]["text"], s)
        roster = {"sent_at_ms": SENT, "uid": "\ufeffu", "display_name": "\ufeffn", "node_num": NODE}
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "roster_announce", roster))[2], roster)

    def test_malformed_body_before_invalid_body(self) -> None:
        self.assertEqual(body_of(fld(2, b"a" * 161 + b"\xff")), "malformedBody")
        self.assertEqual(body_of(fvar(1, 1 << 42) + fld(2, b"\xff")), "malformedBody")

    def test_sent_at_ms_unsigned_64(self) -> None:
        for v in (-1, -(1 << 63), (1 << 64) - 1, 1 << 63, 1 << 42):
            self.assertEqual(body_of(fvar(1, v) + fld(2, b"x")), "invalidBody", v)
        self.assertEqual(body_of(fvar(1, 1 << 42) + fvar(1, 5) + fld(2, b"x")), {"sent_at_ms": 5, "text": "x"})
        self.assertEqual(body_of(fvar(1, 5) + fvar(1, -1) + fld(2, b"x")), "invalidBody")

    def test_receipt_entries_under_same_rules(self) -> None:
        ok = {"sent_at_ms": 0, "receipts": [{"from_node": 3, "msg_id": 7}]}
        self.assertEqual(body_of(fld(2, f32(1, 3) + f64(2, 7) + fld(5, b"\xff")), 2), ok)
        self.assertEqual(body_of(fld(2, f32(1, 9) + f64(2, 7) + f32(1, 3)), 2), ok)  # last wins
        self.assertEqual(body_of(fld(2, f32(1, 3) + f64(2, 7) + fvar((1 << 29) - 1, 1)), 2), ok)
        for label, entry in {
            "group": f32(1, 3) + tag(3, 3),
            "end group": tag(9, 4),
            "wire type 6": tag(1, 6) + bytes(4),
            "wire type 7": tag(2, 7) + bytes(8),
            "field 0": b"\x00\x00",
            "field 2^29": varint(1 << 32) + b"\x00",
            "varint overflow": tag(9, 0) + b"\xff" * 9 + b"\x02",
            "from_node as varint": fvar(1, 3),
            "msg_id as fixed32": f32(2, 7),
            "msg_id as length": fld(2, bytes(8)),
            "truncated fixed64": b"\x11" + bytes(7),
            "length past entry": fld(9, b"ab")[:-1],
        }.items():
            self.assertEqual(body_of(fld(2, entry), 2), "malformedBody", label)
        # a broken entry anywhere breaks the body, even after valid ones
        self.assertEqual(body_of(fld(2, f32(1, 3)) * 3 + fld(2, b"\x0b"), 2), "malformedBody")

    def test_receipt_full_64_bit_msg_id(self) -> None:
        mid = 0xFFFFFFFFFFFFFFFF
        self.assertEqual(body_of(fld(2, f64(2, mid)), 2),
                         {"sent_at_ms": 0, "receipts": [{"from_node": 0, "msg_id": mid}]})


class ReceiptDuplicateTests(unittest.TestCase):
    """Spec 5: entries are a list on the wire; duplicates are valid and counted."""

    A = {"from_node": 1, "msg_id": 2}
    B = {"from_node": 3, "msg_id": 4}
    Z = {"from_node": 0, "msg_id": 0}

    @staticmethod
    def entry(r: dict) -> bytes:
        content = (f32(1, r["from_node"]) if r["from_node"] else b"") + (f64(2, r["msg_id"]) if r["msg_id"] else b"")
        return fld(2, content)

    def test_open_keeps_duplicates_in_wire_order(self) -> None:
        order = [self.A, self.B, self.A, self.A, self.Z, self.B, self.Z]
        pt = fvar(1, SENT) + b"".join(self.entry(r) for r in order)
        self.assertEqual(body_of(pt, 2), {"sent_at_ms": SENT, "receipts": order})

    def test_duplicates_count_toward_limit(self) -> None:
        self.assertEqual(body_of(self.entry(self.A) * 10, 2), {"sent_at_ms": 0, "receipts": [self.A] * 10})
        self.assertEqual(body_of(self.entry(self.A) * 11, 2), "invalidBody")
        self.assertEqual(body_of(b"\x12\x00" * 11, 2), "invalidBody")
        self.assertEqual(body_of((self.entry(self.A) + self.entry(self.B)) * 5 + self.entry(self.B), 2), "invalidBody")

    def test_seal_accepts_duplicates_and_keeps_order(self) -> None:
        body = {"sent_at_ms": SENT, "receipts": [self.B, self.A, self.B, self.Z, self.Z]}
        detail = E.seal_detailed(KEY, NODE, "receipts", body, NONCE)
        self.assertEqual(detail["body_plaintext"],
                         fvar(1, SENT) + b"".join(self.entry(r) for r in body["receipts"]))
        self.assertEqual(open_envelope(KEY, NODE, detail["envelope"])[2], body)

    def test_seal_counts_duplicates(self) -> None:
        self.assertEqual(code(lambda: seal(KEY, NODE, "receipts", {"sent_at_ms": SENT, "receipts": [self.A] * 10})), "OK")
        self.assertEqual(code(lambda: seal(KEY, NODE, "receipts", {"sent_at_ms": SENT, "receipts": [self.A] * 11})),
                         "invalidBody")


class ReplyAndReadsTests(unittest.TestCase):
    REF = {"from_node": 0x0A0B0C0D, "msg_id": 0x0102030405060708}
    ZERO = {"from_node": 0, "msg_id": 0}

    @staticmethod
    def entry(field: int, r: dict) -> bytes:
        c = (f32(1, r["from_node"]) if r["from_node"] else b"") + (f64(2, r["msg_id"]) if r["msg_id"] else b"")
        return fld(field, c)

    def test_reply_encoding_and_roundtrip(self) -> None:
        body = {"sent_at_ms": SENT, "text": "hi", "reply_to": self.REF}
        pt = E.encode_body("text", body)
        self.assertEqual(pt, fvar(1, SENT) + fld(2, b"hi") + self.entry(3, self.REF))
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "text", body))[2], body)

    def test_zero_reply_is_present(self) -> None:
        body = {"sent_at_ms": 0, "text": "hi", "reply_to": self.ZERO}
        self.assertEqual(E.encode_body("text", body), fld(2, b"hi") + b"\x1a\x00")
        self.assertEqual(body_of(fld(2, b"hi") + b"\x1a\x00"), body)

    def test_reply_text_cap(self) -> None:
        ok = {"sent_at_ms": SENT, "text": "a" * 144, "reply_to": self.REF}
        self.assertEqual(len(seal(KEY, NODE, "text", ok)), 212)
        for t in ("a" * 145, "a" * 143 + "\u00e9", ""):
            self.assertEqual(code(lambda: seal(KEY, NODE, "text", dict(ok, text=t))), "invalidBody")
        self.assertEqual(code(lambda: seal(KEY, NODE, "text", {"sent_at_ms": SENT, "text": "a" * 160})), "OK")
        self.assertEqual(body_of(fld(2, b"a" * 145) + self.entry(3, self.REF)), "invalidBody")

    def test_reply_last_wins_not_merged_and_replaced_validated(self) -> None:
        full = self.entry(3, self.REF)
        only_node = self.entry(3, {"from_node": 7, "msg_id": 0})
        self.assertEqual(body_of(fld(2, b"x") + full + only_node)["reply_to"], {"from_node": 7, "msg_id": 0})
        self.assertEqual(body_of(fld(2, b"x") + full + b"\x1a\x00")["reply_to"], self.ZERO)
        bad = fld(3, fvar(1, 1))  # wrong wire type for from_node inside the replaced occurrence
        self.assertEqual(body_of(fld(2, b"x") + bad + full), "malformedBody")

    def test_reads_encoding_order_and_roundtrip(self) -> None:
        a = {"from_node": 1, "msg_id": 2}
        body = {"sent_at_ms": SENT, "receipts": [a], "reads": [self.REF, a]}
        pt = E.encode_body("receipts", body)
        self.assertEqual(pt, fvar(1, SENT) + self.entry(2, a) + self.entry(3, self.REF) + self.entry(3, a))
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "receipts", body))[2], body)

    def test_reads_only_and_empty_reads(self) -> None:
        self.assertEqual(body_of(self.entry(3, self.REF), 2), {"sent_at_ms": 0, "receipts": [], "reads": [self.REF]})
        e = E.encode_body("receipts", {"sent_at_ms": 0, "receipts": [], "reads": [self.REF]})
        self.assertEqual(e, self.entry(3, self.REF))
        self.assertEqual(E.encode_body("receipts", {"sent_at_ms": 0, "receipts": [self.REF], "reads": []}),
                         self.entry(2, self.REF))
        self.assertEqual(body_of(self.entry(2, self.REF), 2), {"sent_at_ms": 0, "receipts": [self.REF]})

    def test_total_limit_across_lists(self) -> None:
        for n in range(0, 11):
            body = {"sent_at_ms": SENT, "receipts": [self.REF] * (10 - n if n < 10 else 0), "reads": [self.REF] * n}
            self.assertEqual(code(lambda: seal(KEY, NODE, "receipts", body)), "OK", n)
            self.assertLessEqual(len(seal(KEY, NODE, "receipts", body)), 212)
        over = {"sent_at_ms": SENT, "receipts": [self.REF] * 5, "reads": [self.REF] * 6}
        self.assertEqual(code(lambda: seal(KEY, NODE, "receipts", over)), "invalidBody")
        self.assertEqual(code(lambda: seal(KEY, NODE, "receipts", {"sent_at_ms": SENT, "receipts": [], "reads": []})),
                         "invalidBody")
        wire = self.entry(2, self.REF) * 5 + self.entry(3, self.REF) * 6
        self.assertEqual(body_of(wire, 2), "invalidBody")

    def test_reads_bad_wire_type_and_entry(self) -> None:
        self.assertEqual(body_of(self.entry(2, self.REF) + fvar(3, 1), 2), "malformedBody")
        self.assertEqual(body_of(self.entry(2, self.REF) + fld(3, fvar(1, 1)), 2), "malformedBody")


# ---- Draft 9: events (type 4) and the roster node_num rule ------------------------

def ev_pt(kind: int = 0, ref: bytes = b"", code: int = 0, eta: int = 0, sent: int = SENT) -> bytes:
    """Test-local canonical event plaintext (zero/empty fields omitted)."""
    pt = fvar(1, sent) if sent else b""
    if kind:
        pt += fvar(2, kind)
    if ref:
        pt += fld(3, ref)
    if code:
        pt += fvar(4, code)
    if eta:
        pt += fvar(5, eta)
    return pt


def ev_open(pt: bytes):
    return body_of(pt, 4)


def ev_seal(body) -> str:
    return code(lambda: seal(KEY, NODE, "event", body, NONCE))


GOING, MAYBE, HERE, CHECKED_IN, CLEARED, MESSAGE, SHARING_PAUSED, SHARING_RESUMED = range(1, 9)


class EventPresenceTests(unittest.TestCase):
    """Spec 5 presence table, every kind against every combination of ref/code/eta_min."""

    # Written out from the spec table, independently of the implementation's own table.
    TABLE = {
        GOING: ("required", "absent", "optional"),
        MAYBE: ("required", "absent", "absent"),
        HERE: ("required", "absent", "absent"),
        CHECKED_IN: ("required", "absent", "absent"),
        CLEARED: ("required", "absent", "absent"),
        MESSAGE: ("optional", "required", "absent"),
        SHARING_PAUSED: ("absent", "absent", "absent"),
        SHARING_RESUMED: ("absent", "absent", "absent"),
    }

    @staticmethod
    def conforms(rules, present) -> bool:
        return all(not (r == "required" and not p) and not (r == "absent" and p) for r, p in zip(rules, present))

    def test_every_kind_every_combination_seal_and_open(self) -> None:
        for kind, rules in self.TABLE.items():
            for mask in range(8):
                has_ref, has_code, has_eta = bool(mask & 1), bool(mask & 2), bool(mask & 4)
                want = "OK" if self.conforms(rules, (has_ref, has_code, has_eta)) else "invalidBody"
                body = {"sent_at_ms": SENT, "kind": kind}
                if has_ref:
                    body["ref"] = "poi:7"
                if has_code:
                    body["code"] = 3
                if has_eta:
                    body["eta_min"] = 30
                self.assertEqual(ev_seal(body), want, body)
                pt = ev_pt(kind, b"poi:7" if has_ref else b"", 3 if has_code else 0, 30 if has_eta else 0)
                got = ev_open(pt)
                if want == "OK":
                    self.assertEqual(got, body, body)
                else:
                    self.assertEqual(got, "invalidBody", body)

    def test_spec_listed_cases(self) -> None:
        # the Draft 9 cases of spec 10, on Seal (dict) and on Open (wire)
        cases = {
            "kind 0 (absent)": ({"sent_at_ms": SENT, "kind": 0, "ref": "r"}, ev_pt(0, b"r")),
            "kind 9": ({"sent_at_ms": SENT, "kind": 9, "ref": "r"}, ev_pt(9, b"r")),
            "GOING without ref": ({"sent_at_ms": SENT, "kind": GOING}, ev_pt(GOING)),
            "ref 97 bytes": ({"sent_at_ms": SENT, "kind": GOING, "ref": "r" * 97}, ev_pt(GOING, b"r" * 97)),
            "ref control char": ({"sent_at_ms": SENT, "kind": GOING, "ref": "a\tb"}, ev_pt(GOING, b"a\tb")),
            "code on GOING": ({"sent_at_ms": SENT, "kind": GOING, "ref": "r", "code": 1}, ev_pt(GOING, b"r", 1)),
            "MESSAGE without code": ({"sent_at_ms": SENT, "kind": MESSAGE, "ref": "r", "code": 0}, ev_pt(MESSAGE, b"r")),
            "code 65536": ({"sent_at_ms": SENT, "kind": MESSAGE, "code": 65536}, ev_pt(MESSAGE, code=65536)),
            "eta_min on HERE": ({"sent_at_ms": SENT, "kind": HERE, "ref": "r", "eta_min": 1}, ev_pt(HERE, b"r", eta=1)),
            "eta_min 1441": ({"sent_at_ms": SENT, "kind": GOING, "ref": "r", "eta_min": 1441}, ev_pt(GOING, b"r", eta=1441)),
            "sent_at_ms 2**42": ({"sent_at_ms": 1 << 42, "kind": GOING, "ref": "r"}, ev_pt(GOING, b"r", sent=1 << 42)),
            "ref on SHARING_PAUSED": ({"sent_at_ms": SENT, "kind": SHARING_PAUSED, "ref": "r"}, ev_pt(SHARING_PAUSED, b"r")),
            "code on SHARING_RESUMED": ({"sent_at_ms": SENT, "kind": SHARING_RESUMED, "code": 1}, ev_pt(SHARING_RESUMED, code=1)),
            "eta_min on MESSAGE": ({"sent_at_ms": SENT, "kind": MESSAGE, "code": 1, "eta_min": 1}, ev_pt(MESSAGE, code=1, eta=1)),
        }
        for label, (body, pt) in cases.items():
            self.assertEqual(ev_seal(body), "invalidBody", f"seal {label}")
            self.assertEqual(ev_open(pt), "invalidBody", f"open {label}")

    def test_limits_accepted_at_boundary(self) -> None:
        ok = {
            "ref 96": ({"sent_at_ms": SENT, "kind": MAYBE, "ref": "r" * 96}, ev_pt(MAYBE, b"r" * 96)),
            "ref 1": ({"sent_at_ms": SENT, "kind": CLEARED, "ref": "r"}, ev_pt(CLEARED, b"r")),
            "code 1": ({"sent_at_ms": SENT, "kind": MESSAGE, "code": 1}, ev_pt(MESSAGE, code=1)),
            "code 65535": ({"sent_at_ms": SENT, "kind": MESSAGE, "code": 65535}, ev_pt(MESSAGE, code=65535)),
            "eta 1": ({"sent_at_ms": SENT, "kind": GOING, "ref": "r", "eta_min": 1}, ev_pt(GOING, b"r", eta=1)),
            "eta 1440": ({"sent_at_ms": SENT, "kind": GOING, "ref": "r", "eta_min": 1440}, ev_pt(GOING, b"r", eta=1440)),
            "sent_at 0": ({"sent_at_ms": 0, "kind": HERE, "ref": "r"}, ev_pt(HERE, b"r", sent=0)),
            "sent_at 2**42-1": ({"sent_at_ms": (1 << 42) - 1, "kind": HERE, "ref": "r"}, ev_pt(HERE, b"r", sent=(1 << 42) - 1)),
            "C1 control in ref": ({"sent_at_ms": SENT, "kind": HERE, "ref": "a\u0085b"}, ev_pt(HERE, "a\u0085b".encode())),
            "ref with BOM and U+FFFF": ({"sent_at_ms": SENT, "kind": HERE, "ref": "﻿￿"}, ev_pt(HERE, "﻿￿".encode())),
        }
        for label, (body, pt) in ok.items():
            self.assertEqual(ev_seal(body), "OK", f"seal {label}")
            self.assertEqual(ev_open(pt), body, f"open {label}")

    def test_control_characters_in_ref(self) -> None:
        for cp in (0x00, 0x01, 0x0A, 0x1F, 0x7F):
            body = {"sent_at_ms": SENT, "kind": GOING, "ref": f"a{chr(cp)}b"}
            self.assertEqual(ev_seal(body), "invalidBody", hex(cp))
            self.assertEqual(ev_open(ev_pt(GOING, body["ref"].encode())), "invalidBody", hex(cp))
        # length is in bytes: 32 three-byte characters are 96 bytes, 33 are 99
        self.assertEqual(ev_seal({"sent_at_ms": SENT, "kind": GOING, "ref": "€" * 32}), "OK")
        self.assertEqual(ev_seal({"sent_at_ms": SENT, "kind": GOING, "ref": "€" * 33}), "invalidBody")
        self.assertEqual(ev_open(ev_pt(GOING, "€".encode() * 33)), "invalidBody")

    def test_full_64_bit_compare_on_wire(self) -> None:
        # rule 9 of 3.2: never truncated to 32 bits (2^32 + 1 would otherwise read as 1)
        self.assertEqual(ev_open(ev_pt((1 << 32) + 1, b"r")), "invalidBody")
        self.assertEqual(ev_open(ev_pt((1 << 32) + 6, b"r", code=1)), "invalidBody")
        self.assertEqual(ev_open(ev_pt(MESSAGE, code=(1 << 32) + 1)), "invalidBody")
        self.assertEqual(ev_open(ev_pt(GOING, b"r", eta=(1 << 32) + 1)), "invalidBody")
        self.assertEqual(ev_open(ev_pt(GOING, b"r", eta=(1 << 64) - 1)), "invalidBody")
        self.assertEqual(ev_open(ev_pt((1 << 64) - 1, b"r")), "invalidBody")
        # the same values given to Seal
        for body in ({"sent_at_ms": SENT, "kind": (1 << 32) + 1, "ref": "r"},
                     {"sent_at_ms": SENT, "kind": MESSAGE, "code": (1 << 32) + 1},
                     {"sent_at_ms": SENT, "kind": GOING, "ref": "r", "eta_min": (1 << 32) + 1},
                     {"sent_at_ms": SENT, "kind": -1, "ref": "r"},
                     {"sent_at_ms": SENT, "kind": MESSAGE, "code": -1},
                     {"sent_at_ms": SENT, "kind": GOING, "ref": "r", "eta_min": -1},
                     {"sent_at_ms": SENT, "kind": True, "ref": "r"},
                     {"sent_at_ms": SENT, "kind": GOING, "ref": 5},
                     {"sent_at_ms": SENT, "kind": GOING, "ref": b"r"},
                     {"sent_at_ms": SENT, "kind": "GOING", "ref": "r"},
                     {"sent_at_ms": SENT, "ref": "r"}):
            self.assertEqual(ev_seal(body), "invalidBody", body)

    def test_presence_by_value_on_seal(self) -> None:
        # None, "" and 0 are all the absent field and encode to nothing
        for body in ({"sent_at_ms": SENT, "kind": GOING, "ref": "r", "code": 0, "eta_min": None},
                     {"sent_at_ms": SENT, "kind": GOING, "ref": "r", "code": None, "eta_min": 0},
                     {"sent_at_ms": SENT, "kind": SHARING_PAUSED, "ref": "", "code": 0, "eta_min": 0},
                     {"sent_at_ms": SENT, "kind": SHARING_PAUSED, "ref": None}):
            self.assertEqual(ev_seal(body), "OK", body)
        self.assertEqual(E.encode_body("event", {"sent_at_ms": SENT, "kind": GOING, "ref": "r", "code": 0}),
                         ev_pt(GOING, b"r"))
        self.assertEqual(E.encode_body("event", {"sent_at_ms": 0, "kind": SHARING_PAUSED, "ref": ""}), b"\x10\x07")
        self.assertEqual(ev_seal({"sent_at_ms": SENT, "kind": MESSAGE, "ref": "", "code": 0}), "invalidBody")


class EventRefErrorClassTests(unittest.TestCase):
    """Spec 5: invalid UTF-8 in ref is malformedBody (encoding), a control character or a bad
    length is invalidBody (limit); on Open encoding is checked first, on Seal everything is invalidBody."""

    def test_open_invalid_utf8_is_malformed_body(self) -> None:
        for raw in (b"\xff", b"a\xc3", b"\xc0\x80", b"\xed\xa0\x80", b"\xf4\x90\x80\x80", b"\x80"):
            self.assertEqual(ev_open(ev_pt(GOING, raw)), "malformedBody", raw.hex())

    def test_open_limit_faults_are_invalid_body(self) -> None:
        self.assertEqual(ev_open(ev_pt(GOING, b"a\x00b")), "invalidBody")
        self.assertEqual(ev_open(ev_pt(GOING, b"\x7f")), "invalidBody")
        self.assertEqual(ev_open(ev_pt(GOING, b"r" * 97)), "invalidBody")

    def test_open_both_faults_is_malformed_body(self) -> None:
        # encoding before limits (spec 7, checks 7 and 8)
        self.assertEqual(ev_open(ev_pt(GOING, b"\x01\xff")), "malformedBody")
        self.assertEqual(ev_open(ev_pt(GOING, b"\xff" + b"a" * 96)), "malformedBody")  # 97 bytes and invalid
        self.assertEqual(ev_open(ev_pt(GOING, b"\xff" * 97)), "malformedBody")
        # ...and before every other limit of the body, kind 0 and 9 included
        self.assertEqual(ev_open(ev_pt(0, b"\xff")), "malformedBody")
        self.assertEqual(ev_open(ev_pt(9, b"\xff", code=65536, eta=1441)), "malformedBody")
        self.assertEqual(ev_open(ev_pt(SHARING_PAUSED, b"\xff")), "malformedBody")
        # a replaced occurrence is still checked (rule 10), even one replaced by the empty field
        self.assertEqual(ev_open(ev_pt(GOING, b"\xff") + fld(3, b"ok")), "malformedBody")
        self.assertEqual(ev_open(ev_pt(SHARING_PAUSED, b"\xff") + fld(3, b"")), "malformedBody")

    def test_seal_every_fault_is_invalid_body(self) -> None:
        for ref in ("\ud800", "a\udfffb", "\ud800\x01", "a\x01b", "r" * 97, "\x7f", ""):
            self.assertEqual(ev_seal({"sent_at_ms": SENT, "kind": GOING, "ref": ref}), "invalidBody", repr(ref))
        # ...and before the nonce check (step 1 before step 2)
        self.assertEqual(code(lambda: seal(KEY, NODE, "event", {"sent_at_ms": SENT, "kind": GOING, "ref": "\ud800"}, b"")),
                         "invalidBody")
        self.assertEqual(code(lambda: seal(KEY, NODE, "event", {"sent_at_ms": SENT, "kind": GOING, "ref": "r"}, b"")),
                         "badNonceLength")


class EventRoundTripTests(unittest.TestCase):
    BODIES = {
        GOING: {"sent_at_ms": SENT, "kind": GOING, "ref": "pin:1", "eta_min": 1440},
        MAYBE: {"sent_at_ms": SENT, "kind": MAYBE, "ref": "poi:café"},
        HERE: {"sent_at_ms": 0, "kind": HERE, "ref": "r" * 96},
        CHECKED_IN: {"sent_at_ms": (1 << 42) - 1, "kind": CHECKED_IN, "ref": "😀"},
        CLEARED: {"sent_at_ms": SENT, "kind": CLEARED, "ref": "x"},
        MESSAGE: {"sent_at_ms": SENT, "kind": MESSAGE, "ref": "pin:1", "code": 65535},
        SHARING_PAUSED: {"sent_at_ms": SENT, "kind": SHARING_PAUSED},
        SHARING_RESUMED: {"sent_at_ms": 1, "kind": SHARING_RESUMED},
    }

    def test_each_kind_round_trips(self) -> None:
        for kind, body in self.BODIES.items():
            env = seal(KEY, NODE, "event", body, NONCE)
            t, msg_id, got = open_envelope(KEY, NODE, env)
            self.assertEqual((t, msg_id, got), ("event", 0x0102030405060708, body), kind)
            self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "event", E.EventBody.from_dict(body)))[2], body)
            self.assertEqual(E.EventBody.decode(E.encode_body("event", body)), E.EventBody.from_dict(body))
            self.assertEqual(E.EventBody.from_dict(body).as_dict(), body)
        # a GOING without eta_min and a MESSAGE without ref are the other valid shapes
        for body in ({"sent_at_ms": SENT, "kind": GOING, "ref": "r"}, {"sent_at_ms": SENT, "kind": MESSAGE, "code": 1}):
            self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "event", body))[2], body)

    def test_canonical_bytes(self) -> None:
        self.assertEqual(E.encode_body("event", self.BODIES[GOING]), fvar(1, SENT) + b"\x10\x01" + fld(3, b"pin:1") + b"\x28\xa0\x0b")
        self.assertEqual(E.encode_body("event", self.BODIES[MESSAGE]), fvar(1, SENT) + b"\x10\x06" + fld(3, b"pin:1") + b"\x20\xff\xff\x03")
        self.assertEqual(E.encode_body("event", self.BODIES[SHARING_PAUSED]), fvar(1, SENT) + b"\x10\x07")
        self.assertEqual(E.encode_body("event", {"sent_at_ms": 0, "kind": SHARING_RESUMED}), b"\x10\x08")
        d = E.seal_detailed(KEY, NODE, "event", self.BODIES[GOING], NONCE)
        self.assertEqual(d["aad"], aad(1, 4, KEY.key_id, NODE))
        self.assertEqual(d["envelope"][:4], b"\x08\x01\x10\x04")

    def test_dataclass_api(self) -> None:
        e = E.EventBody(SENT, GOING, "r")
        self.assertEqual(e.as_dict(), {"sent_at_ms": SENT, "kind": GOING, "ref": "r"})
        self.assertEqual(E.EventBody(SENT, SHARING_PAUSED, "", 0, 0).as_dict(), {"sent_at_ms": SENT, "kind": SHARING_PAUSED})
        self.assertEqual(E.EventBody(SENT, MESSAGE, None, 7, None).encode(), fvar(1, SENT) + b"\x10\x06\x20\x07")
        self.assertEqual(E.EventBody.decode(b"\x10\x06\x20\x07"), E.EventBody(0, MESSAGE, None, 7, None))
        for bad in (E.EventBody(SENT, GOING), E.EventBody(SENT, 0, "r"), E.EventBody(SENT, 9, "r"),
                    E.EventBody(SENT, MESSAGE, "r"), E.EventBody(SENT, GOING, "r", 1), E.EventBody(SENT, HERE, "r", 0, 1)):
            self.assertEqual(code(bad.validate), "invalidBody", bad)
            self.assertEqual(code(bad.encode), "invalidBody", bad)
        self.assertEqual(code(lambda: E.EventBody.decode(fld(3, b"\xff"))), "malformedBody")
        self.assertEqual(code(lambda: E.EventBody.decode(b"\x10\x09")), "invalidBody")
        self.assertEqual(E.EVENT_KINDS["GOING"], 1)
        self.assertEqual(E.EVENT_KINDS["SHARING_RESUMED"], 8)
        self.assertEqual((E.MAX_REF_BYTES, E.MAX_PREMADE_CODE, E.MAX_EVENT_ETA_MIN), (96, 65535, 1440))


class EventDecodingRuleTests(unittest.TestCase):
    """Spec 3.2 applied to the event body."""

    def test_non_canonical_accepted(self) -> None:
        want = {"sent_at_ms": 5, "kind": GOING, "ref": "r", "eta_min": 9}
        cases = {
            "fields out of order": fvar(5, 9) + fld(3, b"r") + fvar(2, GOING) + fvar(1, 5),
            "repeated kind, last wins": fvar(1, 5) + fvar(2, MESSAGE) + fld(3, b"r") + fvar(5, 9) + fvar(2, GOING),
            "repeated ref, last wins": fvar(1, 5) + fvar(2, GOING) + fld(3, b"old") + fvar(5, 9) + fld(3, b"r"),
            "non-minimal varints": b"\x08\x85\x80\x00" + b"\x10\x81\x80\x80\x00" + b"\x1a\x81\x00r" + b"\x28\x89\x00",
            "unknown fields": fvar(1, 5) + fvar(6, 1) + fvar(2, GOING) + fld(7, b"\xff") + fld(3, b"r") + f64(8, 1) + fvar(5, 9) + f32(99, 2),
            "explicit zero code": fvar(1, 5) + fvar(2, GOING) + fld(3, b"r") + fvar(4, 0) + fvar(5, 9),
            "code replaced by zero": fvar(1, 5) + fvar(2, GOING) + fld(3, b"r") + fvar(4, 3) + fvar(5, 9) + fvar(4, 0),
            "10-byte varint of kind": fvar(1, 5) + b"\x10\x81" + b"\x80" * 8 + b"\x00" + fld(3, b"r") + fvar(5, 9),
        }
        for label, pt in cases.items():
            self.assertEqual(ev_open(pt), want, label)
        # an empty ref on the wire is the absent field
        self.assertEqual(ev_open(fvar(2, SHARING_PAUSED) + fld(3, b"")), {"sent_at_ms": 0, "kind": SHARING_PAUSED})
        self.assertEqual(ev_open(fvar(2, GOING) + fld(3, b"r") + fld(3, b"")), "invalidBody")  # replaced by absent

    def test_known_fields_and_wire_types(self) -> None:
        base = fvar(2, GOING) + fld(3, b"r")
        bad = {
            "kind as length": fld(2, b"\x01") + fld(3, b"r"),
            "kind as fixed32": f32(2, 1) + fld(3, b"r"),
            "ref as varint": fvar(2, GOING) + fvar(3, 1),
            "ref as fixed64": fvar(2, GOING) + f64(3, 1),
            "code as length": base + fld(4, b"\x01"),
            "code as fixed32": base + f32(4, 1),
            "eta as length": base + fld(5, b"\x01"),
            "eta as fixed64": base + f64(5, 1),
            "sent_at as length": fld(1, b"\x01") + base,
            "truncated ref": base + b"\x1a\x05ab",
            "truncated kind varint": b"\x10\x81",
            "varint overflow": base + b"\x28" + b"\xff" * 9 + b"\x02",
            "field 0": base + b"\x00\x00",
            "field 2^29": base + varint(1 << 32) + b"\x00",
        }
        for label, pt in bad.items():
            self.assertEqual(ev_open(pt), "malformedBody", label)
        for wt in (3, 4, 6, 7):
            for field in (1, 2, 3, 4, 5, 9):
                self.assertEqual(ev_open(base + tag(field, wt) + bytes(8)), "malformedBody", (field, wt))
        # fields 2, 4 and 5 are varints only in an event: in a text they are unknown or reply_to
        self.assertEqual(body_of(fld(2, b"x") + fvar(4, 1) + fvar(5, 1)), {"sent_at_ms": 0, "text": "x"})
        self.assertEqual(body_of(fld(2, b"u") + fld(3, b"n") + f32(4, NODE) + fvar(5, 1), 3),
                         {"sent_at_ms": 0, "uid": "u", "display_name": "n", "node_num": NODE})
        self.assertEqual(body_of(fld(2, b"u") + fld(3, b"n") + f32(4, NODE) + fvar(2, 1), 3), "malformedBody")

    def test_type_4_envelope_checks(self) -> None:
        env = seal(KEY, NODE, "event", EVENT, NONCE)
        self.assertEqual(op(env, node=NODE ^ 1), "authFailed")
        self.assertEqual(op(env, key=OTHER), "keyIdMismatch")
        self.assertEqual(op(env.replace(b"\x10\x04", b"\x10\x01", 1)), "authFailed")
        self.assertEqual(op(env.replace(b"\x10\x04", b"\x10\x05", 1)), "unknownType")
        # a Draft 8 text re-labelled as an event is authFailed, not a decoding error
        self.assertEqual(op(VALID.replace(b"\x10\x01", b"\x10\x04", 1)), "authFailed")


class EventSizeTests(unittest.TestCase):
    """Spec 6.2 rows for events, from this encoder."""

    MAX_SENT = (1 << 42) - 1

    def test_going_worst_case_151(self) -> None:
        d = E.seal_detailed(KEY, NODE, "event", {"sent_at_ms": self.MAX_SENT, "kind": GOING, "ref": "r" * 96, "eta_min": 1440}, NONCE)
        self.assertEqual(len(d["body_plaintext"]), 110)
        self.assertEqual(len(d["ciphertext"]), 126)
        self.assertEqual(len(d["envelope"]), 151)
        self.assertEqual(d["envelope"][23:25], b"\x2a\x7e")  # one-byte length varint

    def test_message_worst_case_152(self) -> None:
        d = E.seal_detailed(KEY, NODE, "event", {"sent_at_ms": self.MAX_SENT, "kind": MESSAGE, "ref": "r" * 96, "code": 65535}, NONCE)
        self.assertEqual(len(d["body_plaintext"]), 111)
        self.assertEqual(len(d["ciphertext"]), 127)
        self.assertEqual(len(d["envelope"]), 152)

    def test_invalid_upper_bound_156(self) -> None:
        body = {"sent_at_ms": self.MAX_SENT, "kind": 8, "ref": "r" * 96, "code": 65535, "eta_min": 1440}
        self.assertEqual(ev_seal(body), "invalidBody")  # no kind carries all three
        pt = E._opt_varint(1, self.MAX_SENT) + E._encode_event_fields(body)
        self.assertEqual(len(pt), 114)
        ct = AESGCM(KEY.envelope_key).encrypt(NONCE, pt, E.build_aad(1, 4, KEY.key_id, NODE))
        self.assertEqual(len(ct), 130)
        env = E.encode_envelope(4, KEY.key_id, NONCE, ct)
        self.assertEqual(len(env), 156)
        self.assertEqual(env[23:26], b"\x2a\x82\x01")  # two-byte length varint
        self.assertEqual(op(env), "invalidBody")  # Open accepts the size, the body fails section 5


class RosterNodeRuleTests(unittest.TestCase):
    """Spec 7 step 1 and check 9: node_num must equal fromNode on Seal and on Open."""

    def test_seal(self) -> None:
        self.assertEqual(code(lambda: seal(KEY, NODE, "roster_announce", ROSTER, NONCE)), "OK")
        for n in (NODE ^ 1, 1, 0xFFFFFFFF, NODE + 1):
            self.assertEqual(code(lambda: seal(KEY, NODE, "roster_announce", dict(ROSTER, node_num=n), NONCE)),
                             "invalidBody", n)
            self.assertEqual(code(lambda: seal(KEY, n, "roster_announce", ROSTER, NONCE)), "invalidBody", n)
        self.assertEqual(code(lambda: seal(KEY, 7, "roster_announce", dict(ROSTER, node_num=7), NONCE)), "OK")
        # step 1 before the nonce check (step 2)
        self.assertEqual(code(lambda: seal(KEY, NODE, "roster_announce", dict(ROSTER, node_num=NODE ^ 1), b"")),
                         "invalidBody")
        self.assertEqual(code(lambda: seal(KEY, NODE, "roster_announce", ROSTER, b"")), "badNonceLength")

    def test_open(self) -> None:
        pt = fvar(1, SENT) + fld(2, b"u") + fld(3, b"n")
        self.assertEqual(body_of(pt + f32(4, NODE), 3), {"sent_at_ms": SENT, "uid": "u", "display_name": "n", "node_num": NODE})
        for n in (NODE ^ 1, 1, 0xFFFFFFFF):
            self.assertEqual(body_of(pt + f32(4, n), 3), "invalidBody", n)
        # an authentic envelope sealed by node 7 that claims node 7 opens for node 7 only
        env = seal(KEY, 7, "roster_announce", dict(ROSTER, node_num=7))
        self.assertEqual(op(env, node=7), "OK")
        self.assertEqual(op(env, node=8), "authFailed")  # check 6 comes first: no body is seen
        # malformedBody and the other section 5 limits come before (or with) the node check
        self.assertEqual(body_of(pt + f32(4, NODE ^ 1) + fld(3, b"\xff"), 3), "malformedBody")
        self.assertEqual(body_of(fld(2, b"u") + fld(3, b"n") + f32(4, 0), 3), "invalidBody")

    def test_other_types_ignore_from_node_body_fields(self) -> None:
        # only a roster body carries node_num; a receipt's from_node is not checked against fromNode
        body = {"sent_at_ms": SENT, "receipts": [{"from_node": NODE ^ 1, "msg_id": 1}]}
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "receipts", body))[2], body)
        text = {"sent_at_ms": SENT, "text": "x", "reply_to": {"from_node": NODE ^ 1, "msg_id": 1}}
        self.assertEqual(open_envelope(KEY, NODE, seal(KEY, NODE, "text", text))[2], text)


if __name__ == "__main__":
    unittest.main()
