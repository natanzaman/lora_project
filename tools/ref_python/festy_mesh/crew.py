"""Crew key and the values derived from it (spec section 2)."""

from __future__ import annotations

import hashlib
import hmac
import os

INFO_ENVELOPE_KEY = b"festy-mesh/v1/envelope-key"
INFO_KEY_ID = b"festy-mesh/v1/key-id"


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


class CrewKey:
    """32-byte crew key plus everything derived from it."""

    __slots__ = ("_key", "_envelope_key", "_key_id")

    def __init__(self, key_bytes: bytes) -> None:
        if not isinstance(key_bytes, (bytes, bytearray)) or len(key_bytes) != 32:
            raise ValueError("crew key must be exactly 32 bytes")
        self._key = bytes(key_bytes)
        self._envelope_key = hkdf_sha256(self._key, b"", INFO_ENVELOPE_KEY, 32)
        # keyId = uint32 read big-endian from the first HKDF output
        self._key_id = int.from_bytes(hkdf_sha256(self._key, b"", INFO_KEY_ID, 4), "big")

    @classmethod
    def generate(cls) -> "CrewKey":
        return cls(os.urandom(32))

    @property
    def key_bytes(self) -> bytes:
        return self._key

    @property
    def psk(self) -> bytes:
        """Meshtastic channel PSK: the crew key itself."""
        return self._key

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
