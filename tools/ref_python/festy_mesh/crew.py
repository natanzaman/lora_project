"""Crew key and the values derived from it (spec section 2).

The crew key itself is never a key for anything: the node gets only channel_psk,
the phones encrypt envelopes with envelope_key.

    python -c "from festy_mesh.crew import channel_psk; print(channel_psk(bytes.fromhex('<64 hex>')).hex())"
"""

from __future__ import annotations

import hashlib
import hmac
import os

INFO_CHANNEL_PSK = b"festy-mesh/v1/channel-psk"
INFO_ENVELOPE_KEY = b"festy-mesh/v1/envelope-key"
INFO_KEY_ID = b"festy-mesh/v1/key-id"
CREW_KEY_LEN = 32


def hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    """RFC 5869 HKDF-SHA256, written out by hand (stdlib hmac only).

    An empty salt means HashLen zero bytes, per RFC 5869 section 2.2.
    """
    hash_len = hashlib.sha256().digest_size
    if length > 255 * hash_len:
        raise ValueError("HKDF output too long")
    prk = hmac.new(salt if salt else bytes(hash_len), ikm, hashlib.sha256).digest()
    okm = b""
    block = b""
    counter = 1
    while len(okm) < length:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
        okm += block
        counter += 1
    return okm[:length]


def _check_key(crew_key_bytes: bytes) -> bytes:
    if not isinstance(crew_key_bytes, (bytes, bytearray)) or len(crew_key_bytes) != CREW_KEY_LEN:
        raise ValueError("crew key must be exactly 32 bytes")
    return bytes(crew_key_bytes)


def channel_psk(crew_key_bytes: bytes) -> bytes:
    """32-byte Meshtastic crew channel PSK (ChannelSettings.psk): the only key a node receives."""
    return hkdf_sha256(_check_key(crew_key_bytes), b"", INFO_CHANNEL_PSK, 32)


def envelope_key(crew_key_bytes: bytes) -> bytes:
    """32-byte AES-256-GCM key for envelopes."""
    return hkdf_sha256(_check_key(crew_key_bytes), b"", INFO_ENVELOPE_KEY, 32)


def key_id(crew_key_bytes: bytes) -> int:
    """uint32 read big-endian from 4 HKDF bytes."""
    return int.from_bytes(hkdf_sha256(_check_key(crew_key_bytes), b"", INFO_KEY_ID, 4), "big")


class CrewKey:
    """32-byte crew key plus everything derived from it."""

    __slots__ = ("_key", "_channel_psk", "_envelope_key", "_key_id")

    def __init__(self, key_bytes: bytes) -> None:
        self._key = _check_key(key_bytes)
        self._channel_psk = channel_psk(self._key)
        self._envelope_key = envelope_key(self._key)
        self._key_id = key_id(self._key)

    @classmethod
    def generate(cls) -> "CrewKey":
        return cls(os.urandom(CREW_KEY_LEN))

    @property
    def key_bytes(self) -> bytes:
        """The raw crew key: for the QR only, never for the node (spec 2, 12)."""
        return self._key

    @property
    def channel_psk(self) -> bytes:
        return self._channel_psk

    @property
    def envelope_key(self) -> bytes:
        return self._envelope_key

    @property
    def key_id(self) -> int:
        return self._key_id

    @property
    def key_id_hex(self) -> str:
        return f"{self._key_id:08x}"

    @property
    def channel_name(self) -> str:
        return "fm" + self.key_id_hex

    def __eq__(self, other: object) -> bool:
        return isinstance(other, CrewKey) and hmac.compare_digest(self._key, other._key)

    def __hash__(self) -> int:
        return hash(self._key)

    def __repr__(self) -> str:
        # never print key material
        return f"CrewKey(key_id={self.key_id_hex}, key=<redacted>)"

    __str__ = __repr__
