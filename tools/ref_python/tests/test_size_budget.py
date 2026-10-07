import random
import unittest

from festy_mesh.crew import CrewKey
from festy_mesh.envelope import (
    BROADCAST_NODE,
    EnvelopeError,
    MAX_BROADCAST_PAYLOAD,
    MAX_DIRECT_PAYLOAD,
    MAX_TORADIO_PAYLOAD,
    open_envelope,
    seal,
    validate_send_payload_size,
)

KEY = CrewKey(bytes(range(32)))
NODE = 0xFFFFFFFF
MAX_SENT = (1 << 42) - 1  # 6-byte varint, the worst case


def rcpts(n: int) -> list[dict]:
    return [{"from_node": 0xFFFFFFFF - i, "msg_id": (1 << 64) - 1 - i} for i in range(n)]


class SizeBudgetTests(unittest.TestCase):
    def test_spec_section_6_maxima(self) -> None:
        text = seal(KEY, NODE, "text", {"sent_at_ms": MAX_SENT, "text": "a" * 160})
        self.assertEqual(len(text), 212)
        receipts = seal(KEY, NODE, "receipts", {"sent_at_ms": MAX_SENT, "receipts": rcpts(10)})
        self.assertEqual(len(receipts), 209)
        roster = seal(KEY, NODE, "roster_announce", {
            "sent_at_ms": MAX_SENT, "uid": "u" * 64, "display_name": "n" * 32, "node_num": 0xFFFFFFFF})
        self.assertEqual(len(roster), 154)

    def test_multibyte_text_up_to_160_bytes(self) -> None:
        for ch in ("é", "€", "😀"):  # 2, 3, 4 bytes in UTF-8
            unit = len(ch.encode())
            text = ch * (160 // unit) + ("a" * (160 % unit))
            self.assertEqual(len(text.encode()), 160)
            env = seal(KEY, NODE, "text", {"sent_at_ms": MAX_SENT, "text": text})
            self.assertLessEqual(len(env), 212)
            self.assertEqual(open_envelope(KEY, NODE, env)[2]["text"], text)

    def test_text_160_and_161_byte_boundaries(self) -> None:
        seal(KEY, NODE, "text", {"sent_at_ms": MAX_SENT, "text": "a" * 160})
        with self.assertRaises(EnvelopeError) as cm:
            seal(KEY, NODE, "text", {"sent_at_ms": MAX_SENT, "text": "a" * 161})
        self.assertEqual(cm.exception.code, "invalidBody")

    def test_send_limits_section_6_3(self) -> None:
        own = 0x01020304
        validate_send_payload_size(MAX_BROADCAST_PAYLOAD, BROADCAST_NODE, own)
        with self.assertRaises(ValueError):
            validate_send_payload_size(MAX_BROADCAST_PAYLOAD + 1, BROADCAST_NODE, own)

        direct = 0x11111111
        validate_send_payload_size(MAX_DIRECT_PAYLOAD, direct, own)
        with self.assertRaises(ValueError):
            validate_send_payload_size(MAX_DIRECT_PAYLOAD + 1, direct, own)

        validate_send_payload_size(MAX_TORADIO_PAYLOAD, own, own)
        with self.assertRaises(ValueError):
            validate_send_payload_size(MAX_TORADIO_PAYLOAD + 1, own, own)

    def test_randomized_valid_bodies(self) -> None:
        rng = random.Random(1234)
        alphabet = ["a", "Z", " ", "é", "ß", "€", "日", "😀", "\u0000", "\x7f", "\u202e"]

        def rtext(limit: int) -> str:
            out, size = [], 0
            for _ in range(rng.randint(1, limit)):
                ch = rng.choice(alphabet)
                n = len(ch.encode())
                if size + n > limit:
                    break
                out.append(ch)
                size += n
            return "".join(out) or "a"

        for _ in range(500):
            sent = rng.choice((0, rng.randrange(1 << 42), MAX_SENT, rng.randrange(1 << 20)))
            kind = rng.choice(("text", "receipts", "roster_announce"))
            if kind == "text":
                body = {"sent_at_ms": sent, "text": rtext(160)}
            elif kind == "receipts":
                body = {"sent_at_ms": sent, "receipts": [
                    {"from_node": rng.choice((0, rng.randrange(1 << 32))),
                     "msg_id": rng.choice((0, rng.randrange(1 << 64)))}
                    for _ in range(rng.randint(1, 10))]}
            else:
                body = {"sent_at_ms": sent, "uid": rtext(64), "display_name": rtext(32),
                        "node_num": rng.randrange(1, 1 << 32)}
            key = CrewKey(rng.randbytes(32))
            node = rng.randrange(1 << 32)
            nonce = rng.randbytes(12)
            env = seal(key, node, kind, body, nonce)
            self.assertLessEqual(len(env), 212)
            got_kind, msg_id, got = open_envelope(key, node, env)
            self.assertEqual((got_kind, got), (kind, body))
            self.assertEqual(msg_id, int.from_bytes(nonce[:8], "big"))


if __name__ == "__main__":
    unittest.main()
