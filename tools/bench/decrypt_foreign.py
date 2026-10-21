#!/usr/bin/env python3
"""Bench tool for design D (docs/per-person-broadcast.md section 3): decrypt, on the
"phone" side, packets a node handed over without decrypting them.

The node forwards every broadcast it hears, decoded or not, with the ciphertext
intact (firmware v2.7.26 RoutingModule.cpp, Router.cpp). Meshtastic's channel
layer is AES-CTR under the channel PSK with nonce = packet id (u64 LE) + from
node (u32 LE) + 4 zero bytes (CryptoEngine.cpp initNonce), so a client holding
the PSK can decrypt what the node could not.

Reads a `meshctl record` capture directory. Never prints a key, PSK or
coordinates: positions are reported as "has lat/lng" and their precision only.

Run from the repo root:
  tools/ref_python/.venv/bin/python tools/bench/decrypt_foreign.py CAPTURE_DIR --key-file keyB [--key-file keyC]
  tools/ref_python/.venv/bin/python tools/bench/decrypt_foreign.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ref_python"))

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes  # noqa: E402

from festy_mesh.crew import CrewKey  # noqa: E402
from festy_mesh.envelope import EnvelopeError, open_envelope, seal  # noqa: E402
from festy_mesh.protobuf_min import (  # noqa: E402
    WT_FIXED32, WT_LEN, WT_VARINT, ProtoError, encode_bytes_field, encode_fixed32_field,
    encode_tag, encode_varint, encode_varint_field, iter_fields,
)
from festy_mesh.qr import decode_invite  # noqa: E402

PORTS = {1: "TEXT_MESSAGE_APP", 3: "POSITION_APP", 4: "NODEINFO_APP", 5: "ROUTING_APP",
         67: "TELEMETRY_APP", 256: "PRIVATE_APP"}


def load_key(path: str) -> CrewKey:
    """A 64-hex key or a festymesh:// invite, as configure-node.sh accepts."""
    text = Path(path).read_text().strip()
    if text.startswith("festymesh://"):
        return decode_invite(text)[0]
    return CrewKey(bytes.fromhex(text))


def channel_hash(key: CrewKey) -> int:
    """Channels::generateHash: xor of the name bytes, then xor of the PSK bytes."""
    h = 0
    for b in key.channel_name.encode() + key.channel_psk:
        h ^= b
    return h


def channel_crypt(psk: bytes, packet_id: int, from_node: int, data: bytes) -> bytes:
    """AES-CTR is its own inverse, so this both encrypts and decrypts."""
    nonce = packet_id.to_bytes(8, "little") + from_node.to_bytes(4, "little") + bytes(4)
    c = Cipher(algorithms.AES(psk), modes.CTR(nonce)).encryptor()
    return c.update(data) + c.finalize()


def fields(buf: bytes) -> dict[int, list]:
    out: dict[int, list] = {}
    for f, _wt, v in iter_fields(buf):
        out.setdefault(f, []).append(v)
    return out


def parse_data(plain: bytes) -> tuple[int, bytes] | None:
    """meshtastic.Data -> (portnum, payload); None when it does not parse (wrong key), like the firmware."""
    try:
        d = fields(plain)
    except ProtoError:
        return None
    port = d.get(1, [0])[0]
    if not isinstance(port, int) or port == 0:
        return None
    payload = d.get(2, [b""])[0]
    return port, payload if isinstance(payload, bytes) else b""


def describe(port: int, payload: bytes, key: CrewKey, from_node: int) -> str:
    if port == 3:
        try:
            p = fields(payload)
        except ProtoError:
            return "position (unparseable)"
        has = 1 in p and 2 in p
        return f"position has_lat_lng={has} precision_bits={p.get(23, [0])[0]}"
    if port == 256:
        try:
            type_name, msg_id, body = open_envelope(key, from_node, payload)
        except EnvelopeError as e:
            return f"envelope NOT opened ({e.code})"
        extra = f" text={body['text']!r}" if type_name == "text" else ""
        return f"envelope opened type={type_name} msg_id={msg_id:016x}{extra}"
    return f"{len(payload)} bytes"


def packets(capture: Path):
    """Yield (seq, MeshPacket fields) for every FromRadio.packet in the capture."""
    for line in (capture / "index.jsonl").read_text().splitlines():
        entry = json.loads(line)
        if entry.get("dir") != "from" or not entry.get("file"):
            continue
        fr = fields((capture / entry["file"]).read_bytes())
        for pkt in fr.get(2, []):
            yield entry["seq"], fields(pkt)


def run(capture: Path, keys: list[CrewKey], show_strangers: bool) -> Counter:
    by_hash: dict[int, list[CrewKey]] = {}
    for k in keys:
        by_hash.setdefault(channel_hash(k), []).append(k)
    counts: Counter = Counter()
    for seq, mp in packets(capture):
        frm, pid, ch = mp.get(1, [0])[0], mp.get(6, [0])[0], mp.get(3, [0])[0]
        if 5 not in mp:
            counts["decoded by the node"] += 1
            continue
        enc = mp[5][0]
        hit = None
        for k in by_hash.get(ch, []):
            data = parse_data(channel_crypt(k.channel_psk, pid, frm, enc))
            if data:
                hit = (k, data)
                break
        if hit is None:
            counts["undecoded, no key"] += 1
            if show_strangers:
                print(f"{seq:06d} !{frm:08x} id={pid:08x} hash={ch} undecoded, no key")
            continue
        k, (port, payload) = hit
        name = PORTS.get(port, str(port))
        counts[f"decrypted {name}"] += 1
        what = describe(port, payload, k, frm)
        if "NOT opened" in what:
            counts["envelope failures"] += 1
        print(f"{seq:06d} !{frm:08x} id={pid:08x} key={k.key_id_hex} {name}: {what}")
    return counts


def _packet(frm: int, pid: int, ch: int, enc: bytes) -> bytes:
    mp = (encode_fixed32_field(1, frm) + encode_fixed32_field(2, 0xFFFFFFFF)
          + encode_varint_field(3, ch) + encode_bytes_field(5, enc) + encode_fixed32_field(6, pid))
    return encode_bytes_field(2, mp)  # FromRadio.packet


def self_test() -> int:
    """Round trip a synthetic capture: B's position and envelope decrypt, a stranger's packet does not."""
    import tempfile
    b, stranger = CrewKey.generate(), CrewKey.generate()
    frm = 0x1234ABCD
    pos = (encode_tag(1, WT_FIXED32) + (10).to_bytes(4, "little") + encode_tag(2, WT_FIXED32)
           + (20).to_bytes(4, "little") + encode_varint_field(23, 32))
    env = seal(b, frm, "text", {"sent_at_ms": 1_700_000_000_000, "text": "bench d 1/5"})
    frames = []
    for pid, port, payload, key in ((1, 3, pos, b), (2, 256, env, b), (3, 3, pos, stranger)):
        plain = encode_varint_field(1, port) + encode_bytes_field(2, payload)
        frames.append(_packet(frm, pid, channel_hash(key), channel_crypt(key.channel_psk, pid, frm, plain)))
    assert encode_tag(1, WT_VARINT) == encode_varint(8) and WT_LEN == 2
    with tempfile.TemporaryDirectory() as d:
        cap = Path(d)
        with open(cap / "index.jsonl", "w") as idx:
            for i, fr in enumerate(frames, 1):
                name = f"{i:06d}-from.bin"
                (cap / name).write_bytes(fr)
                idx.write(json.dumps({"seq": i, "dir": "from", "file": name, "bytes": len(fr)}) + "\n")
        counts = run(cap, [b], show_strangers=True)
    want = {"decrypted POSITION_APP": 1, "decrypted PRIVATE_APP": 1, "undecoded, no key": 1}
    ok = dict(counts) == want
    print("self-test", "PASS" if ok else f"FAIL {dict(counts)}")
    return 0 if ok else 1


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("capture", nargs="?", type=Path)
    ap.add_argument("--key-file", action="append", default=[], help="64-hex key or festymesh:// invite (repeatable)")
    ap.add_argument("--show-strangers", action="store_true", help="also list undecoded packets no key opens")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if not a.capture or not a.key_file:
        ap.error("need CAPTURE_DIR and at least one --key-file")
    counts = run(a.capture, [load_key(p) for p in a.key_file], a.show_strangers)
    print("summary:", ", ".join(f"{k} {v}" for k, v in sorted(counts.items())) or "no packets")
    return 1 if counts["envelope failures"] else 0


if __name__ == "__main__":
    sys.exit(main())
