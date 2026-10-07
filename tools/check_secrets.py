#!/usr/bin/env python3
"""Scan tracked files for anything that looks like a crew key, channel PSK or BLE PIN.

    python3 tools/check_secrets.py [--self-test]

Run from anywhere inside the repo. Exit code 0 when nothing is found. Published
test material is allowed: every 32-byte value that appears in `spec/vectors/`
or `tools/validation_proposals/` JSON (crew keys and their derived keys), in hex
and base64url form. A line that
contains `check-secrets: allow` is skipped, so an intentional public value
(for example a documented firmware default) needs a visible marker.
"""

from __future__ import annotations

import base64
import binascii
import json
import re
import subprocess
import sys
from pathlib import Path

ALLOW_MARKER = "check-secrets: allow"
# Vectors are the allowlist source; MeshProto is generated from upstream protobufs.
SKIP_PREFIXES = ("spec/vectors/", "Sources/MeshProto/")

_HEX64 = re.compile(r"(?<![0-9A-Fa-f])[0-9A-Fa-f]{64}(?![0-9A-Fa-f])")
_B64_32 = re.compile(r"(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{43}={0,1}(?![A-Za-z0-9+/_=-])")
_KEY_CONTEXT = re.compile(r"key|psk|secret|crew", re.IGNORECASE)
_INVITE = re.compile(r"festymesh://join\?[^\s\"'<>)]*")
_INVITE_K = re.compile(r"[?&]k=([A-Za-z0-9_+/-]+)")
_CHANNEL_URL = re.compile(r"meshtastic\.org/e/[^\s\"'<>)]*#[A-Za-z0-9_-]{16,}", re.IGNORECASE)
_PSK_VALUE = re.compile(
    r"psk[\"'\s]*[:=\s][\s\"']*(base64:[A-Za-z0-9+/_=-]{16,}|0x[0-9A-Fa-f]{32,})", re.IGNORECASE)
_PIN = re.compile(
    r"(fixed_?pin|ble_?pin|bluetooth[._ ]?pin|pairing[._ ]?pin|\bpin\b)[\"'\s]*[:=\s][\s\"']*\d{6}\b",
    re.IGNORECASE)


def _b64_bytes(token: str) -> bytes | None:
    t = token.rstrip("=").replace("-", "+").replace("_", "/")
    try:
        return base64.b64decode(t + "=" * (-len(t) % 4), validate=True)
    except (binascii.Error, ValueError):
        return None


def _allowed_values(root: Path) -> set[bytes]:
    """Every 32-byte value published in the vectors (keys, derived keys)."""
    allowed: set[bytes] = set()

    def walk(node: object) -> None:
        if isinstance(node, dict):
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)
        elif isinstance(node, str):
            for m in _HEX64.finditer(node):
                allowed.add(bytes.fromhex(m.group(0)))
            for m in _INVITE_K.finditer(node):
                raw = _b64_bytes(m.group(1))
                if raw is not None:
                    allowed.add(raw)

    sources = sorted((root / "spec" / "vectors").glob("*.json"))
    # Review proposals carry test keys of their own (SHA-256 of a public label);
    # the folder is still scanned, it only adds to the allowlist.
    sources += sorted((root / "tools" / "validation_proposals").rglob("*.json"))
    for path in sources:
        walk(json.loads(path.read_text(encoding="utf-8")))
    return allowed


def scan_text(text: str, allowed: set[bytes]) -> list[tuple[int, str]]:
    """(line number, reason) for every suspicious line."""
    hits: list[tuple[int, str]] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        if ALLOW_MARKER in line:
            continue
        for m in _INVITE.finditer(line):
            k = _INVITE_K.search(m.group(0))
            raw = _b64_bytes(k.group(1)) if k else None
            if raw is not None and len(raw) == 32 and raw not in allowed:
                hits.append((lineno, "crew invite URI with a key not in spec/vectors"))
        if _CHANNEL_URL.search(line):
            hits.append((lineno, "Meshtastic channel URL (carries channel PSKs)"))
        if _PSK_VALUE.search(line):
            hits.append((lineno, "explicit channel PSK value"))
        if _PIN.search(line):
            hits.append((lineno, "6-digit BLE PIN"))
        if _KEY_CONTEXT.search(line):
            for m in _HEX64.finditer(line):
                if bytes.fromhex(m.group(0)) not in allowed:
                    hits.append((lineno, "32-byte hex value next to a key word"))
            for m in _B64_32.finditer(line):
                # Random 32 bytes almost always contain a digit or symbol; identifiers do not.
                if re.fullmatch(r"[A-Za-z_-]+", m.group(0)):
                    continue
                raw = _b64_bytes(m.group(0))
                if raw is not None and len(raw) == 32 and raw not in allowed:
                    hits.append((lineno, "32-byte base64 value next to a key word"))
    return hits


# Capture frames (`RecordingTransport`): FromRadio / ToRadio protobufs, Meshtastic v2.8.1
# field numbers. Secrets must arrive zeroed (`CaptureRedaction`).
def _fields(buf: bytes) -> list[tuple[int, int, object]] | None:
    """(field number, wire type, value) or None if `buf` is not a protobuf message."""
    out, pos = [], 0

    def varint() -> int:
        nonlocal pos
        result = shift = 0
        while True:
            if pos >= len(buf) or shift > 63:
                raise ValueError
            b = buf[pos]
            pos += 1
            result |= (b & 0x7F) << shift
            if not b & 0x80:
                return result
            shift += 7

    try:
        while pos < len(buf):
            tag = varint()
            number, wt = tag >> 3, tag & 7
            if number == 0:
                return None
            if wt == 0:
                out.append((number, wt, varint()))
            elif wt == 1 or wt == 5:
                n = 8 if wt == 1 else 4
                if pos + n > len(buf):
                    return None
                out.append((number, wt, int.from_bytes(buf[pos:pos + n], "little")))
                pos += n
            elif wt == 2:
                n = varint()
                if pos + n > len(buf):
                    return None
                out.append((number, wt, buf[pos:pos + n]))
                pos += n
            else:
                return None
    except ValueError:
        return None
    return out


def _sub(buf: bytes, number: int) -> list[bytes]:
    return [v for n, wt, v in (_fields(buf) or []) if n == number and wt == 2]  # type: ignore[misc]


def _channel_secrets(channel: bytes) -> list[str]:
    hits = []
    for settings in _sub(channel, 2):
        for psk in _sub(settings, 2):
            if len(psk) > 1 and any(psk):
                hits.append(f"channel PSK ({len(psk)} bytes)")
    return hits


def _config_secrets(config: bytes) -> list[str]:
    hits = []
    for bt in _sub(config, 7):
        if any(n == 3 and wt == 0 and v for n, wt, v in (_fields(bt) or [])):
            hits.append("BLE fixed PIN")
    for sec in _sub(config, 8):
        if any(any(k) for k in _sub(sec, 2)):
            hits.append("node private key")
    return hits


def _admin_secrets(packet: bytes) -> list[str]:
    hits = []
    for data in _sub(packet, 4):
        fields = _fields(data) or []
        if not any(n == 1 and wt == 0 and v == 6 for n, wt, v in fields):  # ADMIN_APP
            continue
        for admin in _sub(data, 2):
            for ch in _sub(admin, 2) + _sub(admin, 33):  # get_channel_response, set_channel
                hits += _channel_secrets(ch)
            for cfg in _sub(admin, 6) + _sub(admin, 34):  # get_config_response, set_config
                hits += _config_secrets(cfg)
    return hits


def scan_capture(data: bytes, direction: str) -> list[str]:
    """Unredacted secrets in one capture frame (`from` = FromRadio, `to` = ToRadio)."""
    if direction == "from":
        hits = []
        for ch in _sub(data, 10):
            hits += _channel_secrets(ch)
        for cfg in _sub(data, 5):
            hits += _config_secrets(cfg)
        for packet in _sub(data, 2):
            hits += _admin_secrets(packet)
        return hits
    return [h for packet in _sub(data, 1) for h in _admin_secrets(packet)]


_CAPTURE_NAME = re.compile(r"-(from|to)\.bin$")


def tracked_files(root: Path) -> list[str]:
    """Tracked regular files; submodules (gitlinks, mode 160000) are skipped."""
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-s", "-z"],
                         check=True, capture_output=True).stdout.decode()
    files = []
    for entry in out.split("\0"):
        if not entry:
            continue
        meta, path = entry.split("\t", 1)
        if meta.split()[0] == "160000" or path.startswith(SKIP_PREFIXES):
            continue
        files.append(path)
    return files


def self_test() -> int:
    key = bytes(range(32))
    other = bytes(range(1, 33))
    b64 = base64.urlsafe_b64encode(other).decode().rstrip("=")
    allowed = {key}
    must_hit = {
        "invite": f"festymesh://join?v=1&id=00000000&k={b64}&n=x",
        "channel url": "https://meshtastic.org/e/#CgMSAQESBggBQANIAQ",  # check-secrets: allow
        "psk base64": "meshtastic --ch-set psk base64:AAECAwQFBgcICQoLDA0ODw== --ch-index 1",  # check-secrets: allow
        "psk hex": "psk: 0x000102030405060708090a0b0c0d0e0f",  # check-secrets: allow
        "pin": "meshtastic --set bluetooth.fixed_pin 482913",  # check-secrets: allow
        "hex key": f'let crewKey = "{other.hex()}"',
        "b64 key": f"PSK={base64.b64encode(other).decode()}",
    }
    must_pass = {
        "allowed invite": "festymesh://join?v=1&id=00000000&k="
                          + base64.urlsafe_b64encode(key).decode().rstrip("=") + "&n=x",
        "allowed hex": f'crew_key = "{key.hex()}"',
        "marker": "meshtastic --set bluetooth.fixed_pin 123456  # check-secrets: allow",
        "psk random": "meshtastic --ch-set psk random --ch-index 1",
        "hash without key word": f'"originHash" : "{other.hex()}"',
        "prose": "BLE PIN pairing; crew key from QR",
        "long identifier": "func testWatchCrewPeerReadsTextsAndSendsReceipts() async throws {",
        "snake identifier": '"name": "key_id_with_two_leading_zero_bytes_aaaaaaaa",',
    }
    failures = [f"missed: {n}" for n, t in must_hit.items() if not scan_text(t, allowed)]
    failures += [f"false positive: {n}" for n, t in must_pass.items() if scan_text(t, allowed)]

    def varint(n: int) -> bytes:
        out = bytearray()
        while True:
            out.append((n & 0x7F) | (0x80 if n > 0x7F else 0))
            n >>= 7
            if not n:
                return bytes(out)

    def ld(number: int, payload: bytes) -> bytes:
        return varint(number << 3 | 2) + varint(len(payload)) + payload

    channel = ld(2, ld(2, other) + ld(3, b"crew"))            # Channel.settings{psk, name}
    from_channel = ld(10, channel)                            # FromRadio.channel
    from_pin = ld(5, ld(7, bytes([0x08, 1, 0x18, 0x61])))     # Config.bluetooth{enabled, fixed_pin 97}
    admin_set = ld(1, ld(4, bytes([0x08, 6]) + ld(2, ld(33, channel))))  # ToRadio admin set_channel
    redacted = ld(10, ld(2, ld(2, bytes(32)) + ld(3, b"crew")))
    default_psk = ld(10, ld(2, ld(2, b"\x01")))
    for name, frame, direction in (("capture psk", from_channel, "from"), ("capture pin", from_pin, "from"),
                                   ("capture admin", admin_set, "to")):
        if not scan_capture(frame, direction):
            failures.append(f"missed: {name}")
    for name, frame in (("redacted capture", redacted), ("default psk", default_psk), ("garbage", b"\xff\xff")):
        if scan_capture(frame, "from"):
            failures.append(f"false positive: {name}")
    for f in failures:
        print(f"SELF-TEST FAIL {f}")
    print("check_secrets self-test:", "FAIL" if failures else "OK")
    return 1 if failures else 0


def main() -> int:
    if "--self-test" in sys.argv[1:]:
        return self_test()
    root = Path(subprocess.run(["git", "rev-parse", "--show-toplevel"], check=True,
                               capture_output=True, text=True).stdout.strip())
    allowed = _allowed_values(root)
    findings = 0
    files = tracked_files(root)
    for rel in files:
        path = root / rel
        try:
            data = path.read_bytes()
        except OSError:
            continue  # deleted in the working tree
        capture = _CAPTURE_NAME.search(rel)
        if capture:
            for reason in scan_capture(data, capture.group(1)):
                print(f"SECRET? {rel}: unredacted {reason} in a capture frame")
                findings += 1
            continue
        if b"\0" in data:
            continue  # binary
        for lineno, reason in scan_text(data.decode("utf-8", errors="replace"), allowed):
            print(f"SECRET? {rel}:{lineno}: {reason}")
            findings += 1
    print(f"check_secrets: {len(files)} tracked files, {findings} finding(s)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
