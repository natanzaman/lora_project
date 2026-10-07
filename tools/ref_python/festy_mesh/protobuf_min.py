"""Minimal hand-written protobuf wire codec: varint, fixed32, fixed64, length-delimited.

Deliberately tiny and dependency free so a Kotlin port can follow it line by line.
"""

from __future__ import annotations

from typing import Iterator

WT_VARINT = 0
WT_FIXED64 = 1
WT_LEN = 2
WT_FIXED32 = 5

_U64_MASK = (1 << 64) - 1


class ProtoError(Exception):
    """Wire data is not parseable (truncation, bad length, unsupported wire type)."""


# ---- encoding ---------------------------------------------------------------

def encode_varint(value: int) -> bytes:
    """Minimal varint. Negative values use 64-bit two's complement (protobuf int64)."""
    if value < 0:
        value &= _U64_MASK
    if value > _U64_MASK:
        raise ValueError("varint out of 64-bit range")
    out = bytearray()
    while True:
        low = value & 0x7F
        value >>= 7
        if value:
            out.append(low | 0x80)
        else:
            out.append(low)
            return bytes(out)


def encode_tag(field: int, wire_type: int) -> bytes:
    return encode_varint((field << 3) | wire_type)


def encode_varint_field(field: int, value: int) -> bytes:
    return encode_tag(field, WT_VARINT) + encode_varint(value)


def encode_fixed32_field(field: int, value: int) -> bytes:
    return encode_tag(field, WT_FIXED32) + value.to_bytes(4, "little")


def encode_fixed64_field(field: int, value: int) -> bytes:
    return encode_tag(field, WT_FIXED64) + value.to_bytes(8, "little")


def encode_bytes_field(field: int, data: bytes) -> bytes:
    return encode_tag(field, WT_LEN) + encode_varint(len(data)) + data


# ---- decoding ---------------------------------------------------------------

def decode_varint(buf: bytes, pos: int) -> tuple[int, int]:
    """Read one varint (non-minimal forms accepted). Returns (value, new_pos).

    Spec 3.2 rule 1: at most 10 bytes and at most 2^64 - 1, so a 10th byte above
    0x01 is an error (it either continues or sets bits beyond 64). Many protobuf
    runtimes silently drop those bits; this reader must not.
    """
    result = 0
    for i in range(10):
        if pos >= len(buf):
            raise ProtoError("truncated varint")
        b = buf[pos]
        pos += 1
        if i == 9 and b > 0x01:
            raise ProtoError("varint longer than 10 bytes or above 2^64 - 1")
        result |= (b & 0x7F) << (7 * i)
        if not b & 0x80:
            return result, pos
    raise ProtoError("varint longer than 10 bytes")  # unreachable: the 10th byte always ends or fails


def iter_fields(buf: bytes) -> Iterator[tuple[int, int, int | bytes]]:
    """Yield (field_number, wire_type, value) in wire order.

    value is an int for varint/fixed32/fixed64 (fixed are read little-endian)
    and bytes for length-delimited. Groups (wire types 3, 4) and the reserved
    wire types 6, 7 are rejected, as are field numbers outside 1..2^29 - 1
    (so any tag value of 2^32 or more). Fields before the first error are
    yielded, which the envelope's version-first rule (spec 3.3) relies on.
    """
    pos = 0
    n = len(buf)
    while pos < n:
        tag, pos = decode_varint(buf, pos)
        field, wt = tag >> 3, tag & 7
        if field == 0 or field >= (1 << 29):
            raise ProtoError("bad field number")
        if wt == WT_VARINT:
            value, pos = decode_varint(buf, pos)
            yield field, wt, value
        elif wt == WT_FIXED64:
            if pos + 8 > n:
                raise ProtoError("truncated fixed64")
            yield field, wt, int.from_bytes(buf[pos:pos + 8], "little")
            pos += 8
        elif wt == WT_FIXED32:
            if pos + 4 > n:
                raise ProtoError("truncated fixed32")
            yield field, wt, int.from_bytes(buf[pos:pos + 4], "little")
            pos += 4
        elif wt == WT_LEN:
            length, pos = decode_varint(buf, pos)
            if length > n - pos:
                raise ProtoError("length exceeds buffer")
            yield field, wt, bytes(buf[pos:pos + length])
            pos += length
        else:
            raise ProtoError(f"unsupported wire type {wt}")
