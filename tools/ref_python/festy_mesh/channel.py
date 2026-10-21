"""Channel layer decryption (spec section 15) and key selection with the node
registry (sections 15.4, 16.1, 16.3). Pure functions, no I/O.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable, Sequence

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

from .crew import CrewKey
from .protobuf_min import ProtoError, WT_FIXED32, WT_LEN, WT_VARINT, iter_fields

U32 = (1 << 32) - 1


# ---- 15.1 channel hash ----------------------------------------------------------

def xor_bytes(b: bytes) -> int:
    """X(b): xor of all bytes, 0 for the empty string."""
    x = 0
    for v in b:
        x ^= v
    return x


def channel_hash(name: bytes, psk: bytes) -> int:
    """X(name) xor X(psk). Never substitutes a preset name or expands a short PSK."""
    return xor_bytes(bytes(name)) ^ xor_bytes(bytes(psk))


def key_channel_hash(key: CrewKey) -> int:
    """Channel hash of a key of section 2: name `fm<keyId>` (10 ASCII bytes), its channelPSK."""
    return channel_hash(key.channel_name.encode("ascii"), key.channel_psk)


# ---- 15.2 cipher ----------------------------------------------------------------

def counter_block(packet_id: int, from_node: int) -> bytes:
    """packet id as u64 LE (bytes 0-7), from as u32 LE (8-11), 4 zero bytes (12-15)."""
    if not 0 <= packet_id <= U32:
        raise ValueError("packet id must fit 32 bits")
    if not 0 <= from_node <= U32:
        raise ValueError("from must fit 32 bits")
    return packet_id.to_bytes(8, "little") + from_node.to_bytes(4, "little") + bytes(4)


def ctr_crypt(psk: bytes, packet_id: int, from_node: int, data: bytes) -> bytes:
    """AES-256-CTR (128-bit big-endian counter); encryption and decryption are the same."""
    if len(psk) != 32:
        raise ValueError("channel psk must be 32 bytes")
    c =Cipher(algorithms.AES(bytes(psk)), modes.CTR(counter_block(packet_id, from_node))).encryptor()
    return c.update(bytes(data)) + c.finalize()


# ---- 15.3 valid plaintext -------------------------------------------------------

@dataclass(frozen=True)
class DataFields:
    portnum: int  # full 64-bit value of the last occurrence; 0 if absent (never 0 when valid)
    payload: bytes  # last occurrence; empty if absent


# meshtastic.Data in the pinned schema (spec 15.3 rule 2)
_DATA_WIRE_TYPES = {1: WT_VARINT, 2: WT_LEN, 3: WT_VARINT, 4: WT_FIXED32, 5: WT_FIXED32,
                    6: WT_FIXED32, 7: WT_FIXED32, 8: WT_FIXED32, 9: WT_VARINT}


def parse_data(plaintext: bytes) -> DataFields | None:
    """Return the decoded fields when `plaintext` is a valid Data (spec 15.3), else None."""
    if len(plaintext) == 0:
        return None
    portnum = 0
    payload = b""
    try:
        for field, wt, value in iter_fields(bytes(plaintext)):
            expected = _DATA_WIRE_TYPES.get(field)
            if expected is not None and wt != expected:
                return None
            if field == 1:
                portnum = value  # type: ignore[assignment]
            elif field == 2:
                payload = value  # type: ignore[assignment]
    except ProtoError:
        return None
    if portnum == 0:
        return None
    return DataFields(portnum, payload)


def is_valid_data(plaintext: bytes) -> bool:
    return parse_data(plaintext) is not None


# ---- 15.4 key selection, 16.1 / 16.3 registry -----------------------------------

@dataclass(frozen=True)
class KeyringEntry:
    owner: str  # uid, compared as UTF-8 bytes (no normalisation)
    key: CrewKey


@dataclass(frozen=True)
class Selection:
    result: str  # "ok" | "noKey" | "unboundNode"
    owner: str | None = None
    plaintext: bytes | None = None


def registered_owner(registry: Iterable[tuple[int, str]], node_num: int) -> str | None:
    """The person a node number is registered to (16.3): the single owner it is listed
    under; a node listed under two different persons is registered to none."""
    owners = {o.encode("utf-8") for n, o in registry if n == node_num}
    if len(owners) != 1:
        return None
    return next(iter(owners)).decode("utf-8")


def select_key(keyring: Sequence[KeyringEntry], registry: Sequence[tuple[int, str]],
               from_node: int, packet_id: int, channel: int, encrypted: bytes) -> Selection:
    """Spec 15.4: candidates by channel hash, valid Data, bound to the owner by the registry.

    The result does not depend on the order of `keyring` or `registry`.
    """
    seen: set[bytes] = set()
    for e in keyring:
        ob = e.owner.encode("utf-8")
        if ob in seen:
            raise ValueError("keyring holds at most one key per person")
        seen.add(ob)

    registered = registered_owner(registry, from_node)
    registered_b = registered.encode("utf-8") if registered is not None else None

    any_valid = False
    ok: list[tuple[bytes, KeyringEntry, bytes]] = []
    for e in keyring:
        # the full channel value is compared: above 255 matches nothing
        if channel != key_channel_hash(e.key):
            continue
        plaintext = ctr_crypt(e.key.channel_psk, packet_id, from_node, encrypted)
        if not is_valid_data(plaintext):
            continue
        any_valid = True
        if registered_b is not None and e.owner.encode("utf-8") == registered_b:
            ok.append((registered_b, e, plaintext))
    if ok:
        # at most one can exist for well-formed input; sort so even malformed input is order independent
        _, e, plaintext = sorted(ok, key=lambda t: t[0])[0]
        return Selection("ok", e.owner, plaintext)
    return Selection("unboundNode" if any_valid else "noKey")
